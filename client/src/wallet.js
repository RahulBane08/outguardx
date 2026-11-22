// EIP-1193 wallet sends (design v1 + v2 + v3, runs/s27/design-wallet.txt). A browser wallet picks nonce + fees, shows a prompt, and answers only
// after approval (or never). So wallet transactions are NOT signed here: this module keeps an INTENT LEDGER and never prompts on its own.
//   gesture   every wallet method needs a single-use id minted by adapter.gesture() in a click handler (R1)
//   gate      one open intent per player, checked AND written under the same Web Lock as the raw signer (X3/V4), durable before the prompt (V3)
//   resolve   a read-only pass (background lane): hash follow-up, nonce-indexed search, finality (X5), consumed transition (X7). It never prompts.
// Intent status: PROMPTING -> SENT(hash) -> MATCHED (tx found + receipt, waiting for finality) -> MINED | REVERTED (final).
//                REJECTED (4001/4100: nothing was sent) | UNKNOWN | WRONG_TX | SUPERSEDED-by-resend (flag) | CONSUMED (X7).
import { PENDING } from './decode.js';

const lc = (a) => String(a ?? '').toLowerCase();
const hex = (n) => '0x' + BigInt(n).toString(16);
const H32 = /^0x[0-9a-fA-F]{64}$/;
/** statuses that block ANY new wallet request */
export const OPEN = ['PROMPTING', 'SENT', 'UNKNOWN', 'WRONG_TX'];
/** where a tx may still be hiding / unsettled (resolution looks at these) */
const WATCH = ['PROMPTING', 'SENT', 'UNKNOWN', 'WRONG_TX', 'MATCHED'];
export const LOOKUPS_PER_PASS = 8;

export function createWallet(d) {
  const { eip1193, provider, storage, tx, chainId, kernel, E, now = () => Date.now(), sleep = (ms) => new Promise((r) => setTimeout(r, ms)) } = d;
  const bg = d.bg || provider;                                         // background reads (a provider on the background lane of the shared limiter)
  const player = d.player;
  const walletTimeoutMs = d.walletTimeoutMs ?? 600_000;
  const receiptTimeoutMs = d.receiptTimeoutMs ?? 90_000;
  const pollMs = d.pollMs ?? 1000;
  const gestureTtlMs = d.gestureTtlMs ?? 60_000;
  const leaseTtlMs = d.leaseTtlMs ?? 120_000;
  const identityGuards = !!d.identityGuards;                           // true once the contract batch (X4) exists: enables resend + the X7 transition
  const lookupsPerPass = d.lookupsPerPass ?? LOOKUPS_PER_PASS;
  const key = `ogx:wi:${chainId}:${lc(kernel)}:${lc(player)}`;
  const rpc = (p) => (m, params = []) => p.send(m, params);
  const fgRpc = rpc(provider), bgRpc = rpc(bg);

  // ------------------------------------------------------------ generation / gestures / staleness
  let generation = 0;                  // X6: a monotonic counter, bumped on EVERY chainChanged / accountsChanged / disconnect (away-and-back still invalidates)
  let stale = false;                   // the wallet moved to another account (or disconnected): wallet methods refuse
  let connected = false;
  let prompting = false;               // this instance is awaiting a wallet answer
  let seq = 0;
  const gestures = new Map();
  const listeners = [];
  function listen(ev, fn) { if (typeof eip1193.on === 'function') { eip1193.on(ev, fn); listeners.push([ev, fn]); } }
  listen('chainChanged', () => { generation++; });
  listen('accountsChanged', (accs) => {
    generation++;
    // "the wallet now has no account, or its first account is not our player" -> this adapter is stale
    if (!Array.isArray(accs) || !accs.length || lc(accs[0]) !== lc(player)) stale = true;
  });
  listen('disconnect', () => { generation++; stale = true; connected = false; });

  function mintGesture() {
    const id = `g${++seq}-${Math.random().toString(36).slice(2)}`;
    gestures.set(id, { gen: generation, at: now() });
    return id;
  }
  /** consume a gesture id: it must exist, be unused, fresh, and from the CURRENT generation */
  function useGesture(id) {
    const g = typeof id === 'string' ? gestures.get(id) : undefined;
    gestures.delete(id);                                                     // single use, even when refused
    // "there is no such id (never minted, or already used)" -> refuse
    if (!g) throw E('gesture_required');
    // "the id is older than gestureTtlMs" -> refuse (not a click that just happened)
    if (now() - g.at > gestureTtlMs) throw E('gesture_required');
    // "the id was minted in an earlier generation than the current one" -> refuse (chain or account changed since the click)
    if (g.gen !== generation) throw E('wallet_stale');
  }

  // ------------------------------------------------------------ intent ledger (durable, written and read back)
  const bad = (why) => E('storage_unavailable', `The wallet request record cannot be kept (${why}). Nothing was sent.`);
  function load() {
    let raw;
    try { raw = storage.getItem(key); } catch { throw bad('read failed'); }
    if (raw === null || raw === undefined) return { v: 1, intents: [], cursor: null };
    try { const doc = JSON.parse(raw); if (!doc || !Array.isArray(doc.intents)) throw new Error('shape'); return doc; } catch { throw bad('unreadable'); }
  }
  function save(doc) {
    const s = JSON.stringify(doc);
    try { storage.setItem(key, s); } catch { throw bad('write failed'); }
    let back; try { back = storage.getItem(key); } catch { back = null; }
    // "what comes back is not what we wrote" -> the record is not durable: no prompt may follow
    if (back !== s) throw bad('the write did not stick');
  }
  /** read-modify-write of ONE intent by id (no await inside: atomic in this realm); a late callback can only touch its own id */
  function patch(id, fields) {
    const doc = load();
    const r = doc.intents.find((x) => x.id === id);
    if (!r) return null;
    Object.assign(r, fields);
    save(doc);
    return r;
  }
  const byHash = (doc, h, exceptId) => doc.intents.find((x) => x.id !== exceptId && x.hash && lc(x.hash) === lc(h));
  /** the gate: a new wallet request is refused while any non-superseded intent is open (or MATCHED and of the same kind) */
  function assertGate(doc, kind, ignoreId) {
    const blocking = doc.intents.filter((i) => i.id !== ignoreId && !i.superseded && (OPEN.includes(i.status) || (i.status === 'MATCHED' && i.kind === kind)));
    // "any open intent exists" -> refuse (wallet_pending)
    if (blocking.length) { const e = E('wallet_pending', `A wallet request (${blocking[0].kind}, ${blocking[0].status}) is still open.`); e.intent = blocking[0].id; throw e; }
  }

  // ------------------------------------------------------------ wallet-side checks (R3 / R4)
  async function walletChain() { return Number(BigInt(await eip1193.request({ method: 'eth_chainId' }))); }
  async function assertChain() {
    let cid; try { cid = await walletChain(); } catch { throw E('wrong_chain', 'The wallet did not tell its network.'); }
    // "the wallet's chain is not ours (196)" -> refuse, no prompt, no switch (the switch is its own click)
    if (cid !== chainId) { const e = E('wrong_chain'); e.state = 'needs_switch_click'; throw e; }
  }
  async function assertAccount() {
    const accs = await eip1193.request({ method: 'eth_accounts' });
    // "the wallet's first account is not the player" -> refuse
    if (!Array.isArray(accs) || lc(accs[0]) !== lc(player)) { stale = true; throw E('account_changed'); }
  }

  // ------------------------------------------------------------ identity of a tx (what the wallet must have sent)
  function matches(t, rec) {
    if (!t) return false;
    if (lc(t.from) !== lc(rec.player) || lc(t.to) !== lc(rec.to)) return false;
    if (lc(t.input ?? t.data) !== lc(rec.data)) return false;
    if (BigInt(t.value ?? 0) !== BigInt(rec.value)) return false;
    // "the tx names a chain and it is not ours" -> not the tx we asked for
    if (t.chainId !== undefined && t.chainId !== null && Number(BigInt(t.chainId)) !== chainId) return false;
    return true;
  }
  async function getFinalized() {
    try {
      const b = await bgRpc('eth_getBlockByNumber', ['finalized', false]);
      return b && b.hash ? { number: Number(BigInt(b.number)), hash: b.hash } : null;
    } catch { return null; }
  }

  // ------------------------------------------------------------ send (one prompt per click)
  /**
   * o: {kind, to, data, value, gas, gesture, extra, checks?, supersedes?}  ->  {intent, status, ok, state}
   * checks() runs inside the lock, before the intent is written: the caller's preflight eth_call and live-run re-read (R5/R7).
   */
  async function send(o) {
    useGesture(o.gesture);
    // "the wallet was left (disconnect, other account)" -> refuse before touching anything
    if (stale || !connected) throw E(stale ? 'account_changed' : 'wallet_unavailable');
    const gen = generation;
    return tx.withSigner({ address: player }, async (ctx) => {
      await assertChain();
      await assertAccount();
      // "the generation moved while we checked" -> refuse (chain or account changed under the click)
      if (gen !== generation) throw E('wallet_stale');
      if (o.checks) await o.checks();
      if (gen !== generation) throw E('wallet_stale');
      const head = Number(BigInt(await fgRpc('eth_blockNumber')));
      const n0 = Number(BigInt(await fgRpc('eth_getTransactionCount', [player, hex(head)])));
      // gate + write: atomic under the lock (no await between the read, the check and the write)
      const doc = load();
      let sup = null;
      if (o.supersedes) {
        sup = doc.intents.find((i) => i.id === o.supersedes);
        if (!sup || sup.status !== 'UNKNOWN') throw E('wallet_pending', 'Only an UNKNOWN request can be sent again.');
        // "a W2/W3 resend while the on-chain guards do not exist" -> refused (a late duplicate could act on a later state)
        if ((sup.kind === 'W2' || sup.kind === 'W3') && !identityGuards) throw E('wallet_pending', 'Sending this again is disabled until the contract guards exist.');
        // "a W1/W3 resend without the 'may pay twice' confirm" -> refused
        if ((sup.kind === 'W1' || sup.kind === 'W3') && o.confirm !== true) throw E('wallet_pending', 'Sending this again may pay twice: confirm first.');
      }
      assertGate(doc, o.kind, sup?.id);
      const rec = {
        id: `wi-${now()}-${++seq}-${Math.random().toString(36).slice(2, 8)}`, kind: o.kind, to: o.to, data: o.data, value: String(o.value ?? 0n), gas: String(o.gas),
        player, chainId, kernel, createdAt: now(), n0, block0: head, status: 'PROMPTING', gen, ...(o.extra || {}),
      };
      if (sup) { sup.superseded = true; rec.supersedes = sup.id; }
      doc.intents.push(rec);
      save(doc);                                                              // V3: durable + read back BEFORE the prompt
      // last look before the prompt (R3/R4): nothing was sent yet, so a failure here is a definite REJECTED
      try {
        if (gen !== generation) throw E('wallet_stale');
        await assertAccount();
        if (gen !== generation) throw E('wallet_stale');
      } catch (e) { patch(rec.id, { status: 'REJECTED', note: e.code }); throw e; }
      return prompt(ctx, rec);
    });
  }

  async function prompt(ctx, rec) {
    prompting = true;
    const ka = setInterval(() => { try { ctx.lease.refresh(); } catch { /* lease lost: the next write fences us */ } }, Math.max(1000, Math.floor(leaseTtlMs / 3)));
    if (typeof ka.unref === 'function') ka.unref();
    let timer;
    try {
      const req = Promise.resolve(eip1193.request({ method: 'eth_sendTransaction', params: [{ from: player, to: rec.to, data: rec.data, value: hex(rec.value), gas: hex(rec.gas) }] }));
      const timeout = new Promise((_, rej) => { timer = setTimeout(() => rej({ timeout: true }), walletTimeoutMs); });
      // a late answer (after our timeout) may only update ITS OWN intent
      req.then((h) => lateAnswer(rec.id, h), () => {});
      let hash;
      try { hash = await Promise.race([req, timeout]); } catch (e) {
        if (e && e.timeout) { patch(rec.id, { status: 'UNKNOWN', note: 'wallet_timeout' }); return out(rec.id, 'unknown'); }
        // "the wallet says 4001 (rejected) or 4100 (unauthorized)" -> it definitely sent nothing
        if (e && (e.code === 4001 || e.code === 4100 || e.code === 'ACTION_REJECTED')) { patch(rec.id, { status: 'REJECTED', note: String(e.code) }); return out(rec.id, 'rejected'); }
        // any other error (-32603, transport) is ambiguous: the prompt may still be approved
        patch(rec.id, { status: 'UNKNOWN', note: `wallet_error ${e?.code ?? ''}` });
        return out(rec.id, 'unknown');
      }
      // "the answer is not a 32-byte hash" -> we cannot follow it
      if (typeof hash !== 'string' || !H32.test(hash)) { patch(rec.id, { status: 'WRONG_TX', note: 'bad_hash' }); return out(rec.id, 'wrong_tx'); }
      const dup = byHash(load(), hash, rec.id);
      // "another intent already owns this hash" -> one attribution per hash
      if (dup) { patch(rec.id, { status: 'WRONG_TX', hash, note: 'hash_already_attributed' }); return out(rec.id, 'wrong_tx'); }
      patch(rec.id, { status: 'SENT', hash, sentAt: now() });
      return await verifySent(rec.id);
    } finally { clearTimeout(timer); clearInterval(ka); prompting = false; }
  }
  function lateAnswer(id, h) {
    const r = load().intents.find((x) => x.id === id);
    // "the intent is UNKNOWN (we timed out) and the hash is well formed and unowned" -> it becomes SENT(hash); resolution verifies it
    if (r && r.status === 'UNKNOWN' && !r.hash && typeof h === 'string' && H32.test(h) && !byHash(load(), h, id)) patch(id, { status: 'SENT', hash: h, sentAt: now() });
  }
  const out = (id, state) => {
    const intent = load().intents.find((x) => x.id === id);
    return { intent, status: intent.status, state, ok: intent.ok };
  };

  /** after a hash came back: it must be a tx on OUR rpc with the identity we asked for (V5 last line); polls until mined or receiptTimeoutMs */
  async function verifySent(id) {
    const deadline = now() + receiptTimeoutMs;
    for (;;) {
      const rec = load().intents.find((x) => x.id === id);
      const st = await followHash(rec, fgRpc);
      if (st === 'matched') return out(id, 'matched');
      if (st === 'wrong') return out(id, 'wrong_tx');
      // "no mined tx with that hash by the deadline" -> UNKNOWN (maybe never broadcast, maybe another chain)
      if (now() >= deadline) { patch(id, { status: 'UNKNOWN', note: 'hash_not_found' }); return out(id, 'unknown'); }
      await sleep(pollMs);
    }
  }
  /** one look at a hash: 'matched' | 'wrong' | 'pending' (not found / not mined yet) */
  async function followHash(rec, R) {
    const t = await R('eth_getTransactionByHash', [rec.hash]);
    if (!t) return 'pending';
    // "the tx at that hash is not (from, to, data, value, chain) of the intent" -> WRONG_TX: never accepted
    if (!matches(t, rec)) { patch(rec.id, { status: 'WRONG_TX', note: 'tx_mismatch' }); return 'wrong'; }
    if (t.blockNumber === null || t.blockNumber === undefined) return 'pending';
    const r = await R('eth_getTransactionReceipt', [rec.hash]);
    if (!r) return 'pending';
    // "the receipt names another block than the tx" -> inconsistent read, try again later
    if (lc(r.blockHash) !== lc(t.blockHash)) return 'pending';
    patch(rec.id, { status: 'MATCHED', blockNumber: Number(BigInt(t.blockNumber)), blockHash: t.blockHash, ok: r.status === '0x1' || r.status === 1, gasUsed: String(r.gasUsed ?? '0x0'), logs: r.logs || [] });
    return 'matched';
  }

  // ------------------------------------------------------------ resolution (reads only, never a prompt)
  /** one pass: follow hashes, search by nonce (<= lookupsPerPass nonces), settle at finality, consumed transition. Skips while a prompt is open. */
  async function resolve() {
    // "this instance is awaiting the wallet right now" -> do not touch its intent
    if (prompting) return { skipped: 'prompt_open' };
    try { return await tx.withSigner({ address: player }, () => pass()); } catch (e) {
      if (e && e.code === 'busy_tab') return { skipped: 'busy_tab' };
      throw e;
    }
  }
  async function pass() {
    const open = () => load().intents.filter((i) => WATCH.includes(i.status)).sort((a, b) => a.createdAt - b.createdAt);
    if (!open().length) return { watched: 0 };
    // "an intent is still PROMPTING but this instance is not prompting (a reload, a lost tab)" -> UNKNOWN: the wallet may still hold the prompt
    for (const r of open()) if (r.status === 'PROMPTING') patch(r.id, { status: 'UNKNOWN', note: 'reload' });
    for (const rec of open()) {
      if (!rec.hash) continue;
      // follow a recorded hash (an UNKNOWN whose hash appeared, a SENT one, a MATCHED one that moved)
      if (rec.status !== 'MATCHED') await followHash(rec, bgRpc);
    }
    const seeking = open().filter((r) => r.status !== 'MATCHED');
    if (seeking.length) await locate(seeking);
    for (const rec of open().filter((r) => r.status === 'MATCHED')) await finalize(rec);
    if (identityGuards) await consumed(open().filter((r) => r.status !== 'MATCHED'));
    return { watched: open().length, intents: load().intents.map((i) => ({ id: i.id, status: i.status })) };
  }

  const countAt = async (b) => Number(BigInt(await bgRpc('eth_getTransactionCount', [player, hex(b)])));

  /** nonce-indexed search (V5/X5): for nonce k, the first block whose count exceeds k holds it. Persisted cursor, anchored to a finalized block. */
  async function locate(seeking) {
    const head = Number(BigInt(await bgRpc('eth_blockNumber')));
    const fin = await getFinalized();
    const doc0 = load();
    let cursor = doc0.cursor;
    // "the cursor's anchor block now has another hash" -> history under the cursor changed: roll the cursor back and rescan
    if (cursor && cursor.anchorHash) {
      const blk = await bgRpc('eth_getBlockByNumber', [hex(cursor.anchorNumber), false]);
      if (!blk || lc(blk.hash) !== lc(cursor.anchorHash)) cursor = null;
    }
    const first = seeking.reduce((m, r) => (r.n0 < m.n0 ? r : m), seeking[0]);
    if (!cursor) cursor = { next: first.n0, low: first.block0, anchorNumber: null, anchorHash: null };
    const nonceNow = await countAt(head);                                      // pinned at `head` for the whole pass
    let lookups = 0;
    for (let k = Math.max(cursor.next, first.n0); k < nonceNow && lookups < lookupsPerPass; k++) {
      lookups++;
      const f = await findNonce(k, cursor.low, head, first.block0);
      // "no tx of ours with that nonce at the located block" -> the chain moved under us: stop, next pass retries
      if (!f) break;
      for (const rec of seeking) {
        if (rec.n0 > k || rec.hash && rec.status !== 'UNKNOWN') continue;
        const cur = load();
        const mine = cur.intents.find((x) => x.id === rec.id);
        // "this intent is already settled or taken, or this hash belongs to another intent" -> skip (one attribution per hash)
        if (!mine || !WATCH.includes(mine.status) || mine.status === 'MATCHED' || byHash(cur, f.tx.hash, rec.id)) continue;
        if (!matches(f.tx, mine)) continue;
        const r = await bgRpc('eth_getTransactionReceipt', [f.tx.hash]);
        if (!r || lc(r.blockHash) !== lc(f.blockHash)) continue;
        patch(rec.id, { status: 'MATCHED', hash: f.tx.hash, blockNumber: f.blockNumber, blockHash: f.blockHash, ok: r.status === '0x1' || r.status === 1, gasUsed: String(r.gasUsed ?? '0x0'), logs: r.logs || [] });
        break;
      }
      // only history at or below the finalized block moves the cursor
      if (fin && f.blockNumber <= fin.number) cursor = { next: k + 1, low: f.blockNumber - 1, anchorNumber: fin.number, anchorHash: fin.hash };
    }
    const doc = load(); doc.cursor = cursor; save(doc);
  }
  async function findNonce(k, low, head, fallbackLow) {
    let lo = low;
    // "the count at the lower bound already exceeds k" -> the bound is wrong (reorg / bad cursor): use the intent's block, then 0
    if ((await countAt(lo)) > k) { lo = fallbackLow; if ((await countAt(lo)) > k) lo = 0; }
    let hi = head;
    while (hi - lo > 1) { const mid = Math.floor((lo + hi) / 2); if ((await countAt(mid)) > k) hi = mid; else lo = mid; }
    const blk = await bgRpc('eth_getBlockByNumber', [hex(hi), true]);
    if (!blk) return null;
    const t = (blk.transactions || []).find((x) => lc(x.from) === lc(player) && Number(BigInt(x.nonce)) === k);
    return t ? { blockNumber: hi, blockHash: blk.hash, tx: t } : null;
  }

  /** MATCHED -> MINED / REVERTED only when the tx sits in the FINALIZED canonical history (X5) */
  async function finalize(rec) {
    const fin = await getFinalized();
    if (!fin) return;
    // "the tx's block is above the finalized block" -> not final: stays MATCHED
    if (rec.blockNumber > fin.number) return;
    const blk = await bgRpc('eth_getBlockByNumber', [hex(rec.blockNumber), false]);
    // "the canonical block at that height is not the block the receipt named" -> reorged: forget the match, search again, keep the gate
    if (!blk || lc(blk.hash) !== lc(rec.blockHash)) { patch(rec.id, { status: 'UNKNOWN', hash: null, blockNumber: null, blockHash: null, note: 'reorged' }); const doc = load(); doc.cursor = null; save(doc); return; }
    const t = await bgRpc('eth_getTransactionByHash', [rec.hash]);
    // "the tx is no longer that tx in that block" -> same as a reorg
    if (!matches(t, rec) || lc(t.blockHash) !== lc(rec.blockHash)) { patch(rec.id, { status: 'UNKNOWN', hash: null, blockNumber: null, blockHash: null, note: 'reorged' }); const doc = load(); doc.cursor = null; save(doc); return; }
    const fin2 = await getFinalized();
    // "the finalized anchor is not the same chain as before" -> read again next pass
    if (!fin2 || fin2.number < fin.number) return;
    const anchor = await bgRpc('eth_getBlockByNumber', [hex(fin.number), false]);
    if (!anchor || lc(anchor.hash) !== lc(fin.hash)) return;
    patch(rec.id, { status: rec.ok ? 'MINED' : 'REVERTED', settledAt: now() });
  }

  /** X7: an intent whose identity is proven CONSUMED at the finalized block by another tx stops blocking (kept for audit). Needs the on-chain guards. */
  async function consumed(list) {
    const fin = await getFinalized();
    if (!fin) return;
    for (const rec of list) {
      if (rec.kind !== 'W2' && rec.kind !== 'W3') continue;
      const s = await d.readRun(fin.number);
      // W2: "the run id at the finalized block is above the one this start was meant to follow" -> another start consumed the slot
      // W3: "at the finalized block the run is no longer PENDING for the run this pay was meant for" -> another pay (or the end) consumed it
      const gone = rec.kind === 'W2' ? s.run.runId > rec.prevRunId : !(s.run.status === PENDING && s.rescueRunId === rec.expectedRunId);
      if (gone) patch(rec.id, { status: 'CONSUMED', settledAt: now() });
    }
  }

  // ------------------------------------------------------------ UI state machine (V6)
  async function flowState() {
    if (!connected) return { state: 'idle', reason: 'not_connected' };
    if (stale) return { state: 'stale' };
    let cid; try { cid = await walletChain(); } catch { cid = null; }
    if (cid !== chainId) return { state: 'needs_switch_click' };
    const intents = load().intents;
    const live = intents.filter((i) => !i.superseded && OPEN.includes(i.status));
    const fund = await d.fundState();
    const s = await d.readRun('latest');
    const run = s.run;
    if (live.length) {
      const i = live[live.length - 1];
      if (i.status === 'PROMPTING' || i.status === 'SENT') return { state: 'wallet_pending', kind: i.kind, intent: i.id };
      // an UNKNOWN / WRONG_TX request does not block the game when its effect is already on chain
      const done = (i.kind === 'W1' && fund.balance >= fund.need) || (i.kind === 'W2' && run.started && run.status === 0) || (i.kind === 'W3' && run.status !== PENDING);
      if (!done) return { state: i.status === 'WRONG_TX' ? 'wrong_tx' : 'unknown', kind: i.kind, intent: i.id };
    }
    const last = intents[intents.length - 1];
    // "the latest request was refused by the user in the wallet (4001 / 4100), not by a pre-prompt check" -> rejected
    if (last && last.status === 'REJECTED' && (last.note === '4001' || last.note === '4100' || last.note === 'ACTION_REJECTED')) return { state: 'rejected', kind: last.kind, intent: last.id };
    if (last && last.status === 'REVERTED') return { state: 'reverted', kind: last.kind, intent: last.id };
    if (run.started && run.status === 0) return { state: 'started' };
    if (fund.balance < fund.need) return { state: 'needs_fund_click' };
    if (last && last.kind === 'W1' && (last.status === 'MATCHED' || last.status === 'MINED')) return { state: 'funded' };
    return { state: 'needs_start_click' };
  }

  /** R6/X1: send an UNKNOWN request again with its ORIGINAL identity (to, data, value, gas, run bindings) - never re-read */
  function resend(id, { gesture, confirm } = {}) {
    const old = load().intents.find((i) => i.id === id);
    if (!old) throw E('wallet_pending', 'No such wallet request.');
    const extra = {};
    for (const f of ['expectedRunId', 'key', 'expiry', 'prevRunId', 'editionId', 'pm', 'price']) if (old[f] !== undefined) extra[f] = old[f];
    return send({ kind: old.kind, to: old.to, data: old.data, value: BigInt(old.value), gas: BigInt(old.gas), gesture, confirm, supersedes: id, extra });
  }

  async function switchChain(gesture) {
    useGesture(gesture);
    if (stale || !connected) throw E(stale ? 'account_changed' : 'wallet_unavailable');
    try { await eip1193.request({ method: 'wallet_switchEthereumChain', params: [{ chainId: hex(chainId) }] }); }
    catch (e) {
      if (e && (e.code === 4001 || e.code === 4100)) throw E('user_rejected');
      throw E('wrong_chain', 'The wallet could not switch to X Layer.');
    }
    // the wallet fires chainChanged itself; a wallet that does not is re-read here
    if ((await walletChain()) !== chainId) throw E('wrong_chain');
    return { chainId };
  }

  return {
    gesture: mintGesture, send, resend, resolve, flowState, switchChain, intents: () => load().intents, generation: () => generation,
    markConnected() { connected = true; stale = false; },
    isStale: () => stale, isConnected: () => connected, isPrompting: () => prompting,
    dispose() { if (typeof eip1193.removeListener === 'function') for (const [ev, fn] of listeners) eip1193.removeListener(ev, fn); },
    _key: key,
  };
}

// EIP-1193 wallet sends (design v1 + v2 + v3, runs/s27/design-wallet.txt). A browser wallet picks nonce + fees, shows a prompt, and answers only
// after approval (or never). So wallet transactions are NOT signed here: this module keeps an INTENT LEDGER and never prompts on its own.
//   gesture   every wallet method needs a single-use id minted by adapter.gesture() in a click handler (R1)
//   gate      one open intent per player, checked AND written under the same Web Lock as the raw signer (X3/V4), durable before the prompt (V3)
//   resolve   a read-only pass (background lane): hash follow-up, nonce-indexed search, finality (X5), consumed transition (X7). It never prompts.
// Intent status: PROMPTING -> SENT(hash) -> MATCHED (tx found + receipt, waiting for finality) -> MINED | REVERTED (final).
//                REJECTED (4001/4100: nothing was sent) | UNKNOWN | WRONG_TX | SUPERSEDED-by-resend (flag) | CONSUMED (X7).
import { Interface } from 'ethers';
import { PENDING } from './decode.js';
import { ABI } from './abi.generated.js';

const kIface = new Interface(ABI.Kernel);
const LATE_RETRY_MS = 1000;                    // lateAnswer: 5 tries 1 s apart (~4 s) for a busy signer lock, independent of pollMs (Codex 891e7195)
const WALK_PER_PASS = 32;                      // default by-hash block reads per pass for the ancestry walk (background lane); the game passes walkPerPass

const lc = (a) => String(a ?? '').toLowerCase();
const hex = (n) => '0x' + BigInt(n).toString(16);
const H32 = /^0x[0-9a-fA-F]{64}$/;
/** statuses that block ANY new wallet request */
export const OPEN = ['PROMPTING', 'SENT', 'UNKNOWN', 'WRONG_TX'];
/** where a tx may still be hiding / unsettled (resolution looks at these) */
// DISMISSED (user, an UNKNOWN the wallet no longer shows) does not block, but stays watched: a late match is still recorded as MATCHED
const WATCH = ['PROMPTING', 'SENT', 'UNKNOWN', 'WRONG_TX', 'MATCHED', 'DISMISSED'];
export const LOOKUPS_PER_PASS = 8;
/**
 * Cross-kind table (Codex r65 ruling). A new request of kind K is checked against every earlier intent I:
 *   - OPEN I (PROMPTING / SENT / UNKNOWN / WRONG_TX), superseded or not: blocks every K.
 *   - MATCHED I whose receipt REVERTED (ok === false): blocks every K until it settles.
 *   - MATCHED I that succeeded: blocks K === I.kind, and every other K except the pairs below (and W2 -> W3 for the run W2 started, see blocks()).
 *   - everything else (REJECTED, MINED, REVERTED-final, CONSUMED): never blocks.
 * Allowed after an unfinal successful match: W1 -> W2 (the funded key may start its run; the adapter also re-reads the live balance first) and W1 -> W3 (a fund transfer
 * has no bearing on a rescue payment, and the offer would expire before the fund is final).
 */
export const CROSS_OK = { W1: ['W2', 'W3'], W2: [], W3: [], W4: [], W5: [] };
/** one more explicit pair (r68-2): a successful unfinal W2 -> W3 when the rescue offer is for the run that W2 started (rescue lasts ~200 blocks, finality ~1,300) */
/** kinds a resend (R6) may repeat: W1 only. W2/W3 need the contract guards (not wired); W4/W5 are unbound (X4) and are never resent */
const RESENDABLE = ['W1'];

/** single-use gesture ids (R1), shared by the adapter (connect() needs one before any wallet object exists) and the wallet */
export function createGestures({ E, now = () => Date.now(), ttlMs = 60_000 }) {
  const map = new Map(); let seq = 0;
  return {
    mint(gen) { const id = `g${++seq}-${Math.random().toString(36).slice(2)}`; map.set(id, { gen, at: now() }); return id; },
    /** consume `id` (single use, even when refused); it must exist, be fresh, and belong to generation `gen` */
    use(id, gen) {
      const g = typeof id === 'string' ? map.get(id) : undefined;
      map.delete(id);
      // "there is no such id (never minted, or already used)" -> refuse
      if (!g) throw E('gesture_required');
      this.assertFresh(g, gen);
      return g;
    },
    /** the id is not older than the ttl and was minted in the CURRENT generation (re-run right before the prompt) */
    assertFresh(g, gen) {
      // "the id is older than the ttl" -> not a click that just happened
      if (now() - g.at > ttlMs) throw E('gesture_required');
      // "the id was minted in an earlier generation than the current one" -> the chain or account changed since the click
      if (g.gen !== gen) throw E('wallet_stale');
    },
  };
}

export function createWallet(d) {
  const { eip1193, provider, storage, tx, chainId, kernel, E, now = () => Date.now(), sleep = (ms) => new Promise((r) => setTimeout(r, ms)) } = d;
  const bg = d.bg || provider;                                         // background reads (a provider on the background lane of the shared limiter)
  const player = d.player;
  const walletTimeoutMs = d.walletTimeoutMs ?? 600_000;
  const receiptTimeoutMs = d.receiptTimeoutMs ?? 90_000;
  const pollMs = d.pollMs ?? 1000;
  const gestureTtlMs = d.gestureTtlMs ?? 60_000;
  const leaseTtlMs = d.leaseTtlMs ?? 120_000;
  const feeQuoteMs = d.feeQuoteMs ?? 4_000;
  const identityGuards = !!d.identityGuards;                           // the contract batch (X4) is not wired: only unit tests may switch this on
  // "guards requested outside a unit test" -> bad_config: the client still encodes legacy calldata, so a guarded retry would be unprotected
  if (identityGuards && !d.guardsForTests) throw E('bad_config', 'identityGuards needs the guarded contract ABI, which is not wired yet.');
  const lookupsPerPass = d.lookupsPerPass ?? LOOKUPS_PER_PASS;
  const walkPerPass = d.walkPerPass ?? WALK_PER_PASS;
  // anchorGap: a new walk anchors at min(settle head, tx height + anchorGap), read BY NUMBER at or below the settle head (the same check finalize()
  // re-runs on every anchor), so the walk costs <= anchorGap reads instead of one read per block since the tx. Default Infinity = anchor at the head.
  // Residual (Codex 2e2574cd): a near anchor is tied to the tagged head only by height (by-number read <= the head), not by hash ancestry,
  // so it assumes the RPC's numbered reads and its `safe` tag show one chain (one endpoint, not a split-view load balancer).
  const anchorGap = d.anchorGap ?? Infinity;
  // unlockOnReceipt (1 Dec): a MATCHED intent (receipt in hand) stops blocking new requests and the gate; it is still watched to MINED / REVERTED,
  // and a match that disappears goes back to UNKNOWN, which blocks again. Default false = the old rule (blocks until the settle tag).
  const unlockOnReceipt = d.unlockOnReceipt === true;
  // "the gap is not a whole number >= 0 (or Infinity)" -> refuse at construction: a negative gap would anchor below the tx
  if (!(anchorGap === Infinity || (Number.isSafeInteger(anchorGap) && anchorGap >= 0))) throw new Error('anchorGap must be a non-negative integer or Infinity');
  // keyed by chain + signer, NOT kernel: one account's nonce and its open requests span every deployment (X3)
  const key = `ogx:wi:${chainId}:${lc(player)}`;
  const rpc = (p) => (m, params = []) => p.send(m, params);
  const fgRpc = rpc(provider), bgRpc = rpc(bg);

  // ------------------------------------------------------------ generation / gestures / staleness
  let generation = 0;                  // X6: a monotonic counter, bumped on EVERY chainChanged / accountsChanged / disconnect (away-and-back still invalidates)
  let stale = false;                   // the wallet moved to another account (or disconnected): wallet methods refuse
  let connected = false;
  let prompting = false;               // this instance is awaiting a wallet answer
  let seq = 0;
  const listeners = [];
  function listen(ev, fn) { if (typeof eip1193.on === 'function') { eip1193.on(ev, fn); listeners.push([ev, fn]); } }
  listen('chainChanged', () => { generation++; });
  listen('accountsChanged', (accs) => {
    generation++;
    // "the wallet now has no account, or its first account is not our player" -> this adapter is stale
    if (!Array.isArray(accs) || !accs.length || lc(accs[0]) !== lc(player)) stale = true;
  });
  listen('disconnect', () => { generation++; stale = true; connected = false; });

  const gestures = d.gestures || createGestures({ E, now, ttlMs: gestureTtlMs });
  const mintGesture = () => gestures.mint(generation);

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
    r.rev = (r.rev || 0) + 1;                                      // every write bumps the record's revision
    save(doc);
    return r;
  }
  /** the (kernel, runId) a W2 established, read from its own RunStarted log (so reload / reconcile recover it too); {} for other kinds */
  function startedOf(rec, logs) {
    if (rec.kind !== 'W2') return {};
    for (const l of logs || []) {
      // "a log of this kernel that parses as RunStarted for our player" -> the run this start created
      if (lc(l.address) !== lc(rec.kernel)) continue;
      let p; try { p = kIface.parseLog({ topics: l.topics, data: l.data }); } catch { continue; }
      if (p && p.name === 'RunStarted' && lc(p.args.player) === lc(rec.player)) return { started: { kernel: lc(rec.kernel), runId: Number(p.args.runId) } };
    }
    return {};
  }
  const byHash = (doc, h, exceptId) => doc.intents.find((x) => x.id !== exceptId && x.hash && lc(x.hash) === lc(h));
  /** does intent `i` stop a new request of `kind`? (table at CROSS_OK) */
  function blocks(i, kind, expectedRunId) {
    if (OPEN.includes(i.status)) return true;
    if (i.status !== 'MATCHED') return false;
    // "the game unlocks on the receipt" -> a matched request no longer blocks (the watch re-blocks it if the match is forgotten)
    if (unlockOnReceipt) return false;
    // "the unfinal match reverted" -> blocks every kind
    if (i.ok === false) return true;
    // "a W2 that started run R on THIS kernel, and this W3 pays the rescue of run R of this kernel" -> does not block (the offer would expire before W2 is final)
    if (i.kind === 'W2' && kind === 'W3' && i.started && lc(i.started.kernel) === lc(kernel) && i.started.runId === expectedRunId) return false;
    // "same kind, or a pair outside the table" -> blocks
    return i.kind === kind || !(CROSS_OK[i.kind] || []).includes(kind);
  }
  /** the gate: refuse while an earlier intent blocks. A W1 top-up over still-live UNKNOWN W1 transfers goes through only with confirm (may pay twice). */
  function assertGate(doc, kind, { ignoreId, confirm, expectedRunId } = {}) {
    const live = doc.intents.filter((i) => i.id !== ignoreId && blocks(i, kind, expectedRunId));
    if (!live.length) return;
    const onlyLiveTransfers = kind === 'W1' && live.some((i) => i.status === 'UNKNOWN') && live.every((i) => i.kind === 'W1' && (i.status === 'UNKNOWN' || (i.status === 'MATCHED' && i.ok !== false)));
    // "every blocker is a fund transfer (one at least still UNKNOWN) and the click carries the may-pay-twice confirm" -> allowed (an explicit extra top-up)
    if (onlyLiveTransfers && confirm === true) return;
    const e = E('wallet_pending', `A wallet request (${live[0].kind}, ${live[0].status}) is still open.${onlyLiveTransfers ? ' Sending again may pay twice: confirm first.' : ''}`);
    e.intent = live[0].id; e.live = live.map((i) => ({ id: i.id, kind: i.kind, status: i.status, value: i.value, sent: !!i.hash })); e.needsConfirm = onlyLiveTransfers;
    throw e;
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
  // The settlement tag (Rahul, 1 Dec 2026): X Layer's `finalized` trails the head by ~1,560 blocks (~26 min) and every wallet action (next run's
  // start, the refund) waited for it. `safe` (~92 blocks) = the batch is posted to L1: a reorg past it needs an L1 reorg. All proofs below are unchanged;
  // only the anchor tag moves. Tests may pass settleTag: 'finalized'.
  const settleTag = d.settleTag || 'safe';
  async function getFinalized(tag = settleTag) {
    try {
      const b = await bgRpc('eth_getBlockByNumber', [tag, false]);
      return b && b.hash ? { number: Number(BigInt(b.number)), hash: b.hash } : null;
    } catch { return null; }
  }

  // ------------------------------------------------------------ send (one prompt per click)
  /**
   * o: {kind, to, data, value, gas, gesture, extra, checks?, supersedes?}  ->  {intent, status, ok, state}
   * checks() runs inside the lock, before the intent is written: the caller's preflight eth_call and live-run re-read (R5/R7).
   */
  async function send(o) {
    const g = gestures.use(o.gesture, generation);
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
      const fee = await suggestFees();
      if (gen !== generation) throw E('wallet_stale');
      const head = Number(BigInt(await fgRpc('eth_blockNumber')));
      const n0 = Number(BigInt(await fgRpc('eth_getTransactionCount', [player, hex(head)])));
      // the caller's last look AFTER the fee / nonce reads, right before the intent is written and the prompt opens (move run: Codex ad45a336 F3b)
      if (o.lastLook) { await o.lastLook(); if (gen !== generation) throw E('wallet_stale'); }
      // gate + write: atomic under the lock (no await between the read, the check and the write)
      const doc = load();
      let sup = null;
      if (o.supersedes) {
        sup = doc.intents.find((i) => i.id === o.supersedes);
        if (!sup || sup.status !== 'UNKNOWN') throw E('wallet_pending', 'Only an UNKNOWN request can be sent again.');
        // "a kind that is not W1, or W2/W3 without the on-chain guards" -> refused (a late duplicate could act on a later state; W4/W5 are unbound)
        if (!RESENDABLE.includes(sup.kind) && !((sup.kind === 'W2' || sup.kind === 'W3') && identityGuards)) throw E('wallet_pending', 'Sending this again is disabled until the contract guards exist.');
        // "a W1/W3 resend without the 'may pay twice' confirm" -> refused
        if ((sup.kind === 'W1' || sup.kind === 'W3') && o.confirm !== true) throw E('wallet_pending', 'Sending this again may pay twice: confirm first.');
      }
      assertGate(doc, o.kind, { ignoreId: sup?.id, confirm: o.confirm, expectedRunId: o.extra?.expectedRunId });
      // "unlocked on the receipt, and this click was made before the last same-kind request got its receipt" -> a queued double click: refuse it
      // (resends too: two clicks on "send again" for one stuck request, Codex 261b85ef)
      if (unlockOnReceipt) {
        const dup = doc.intents.find((i) => i.kind === o.kind && i.matchedAt != null && g.at <= i.matchedAt);
        if (dup) throw E('wallet_pending', 'That request was already sent. Click again to send another.');
      }
      const rec = {
        id: `wi-${now()}-${++seq}-${Math.random().toString(36).slice(2, 8)}`, kind: o.kind, to: o.to, data: o.data, value: String(o.value ?? 0n), gas: String(o.gas),
        player, chainId, kernel, createdAt: now(), n0, block0: head, status: 'PROMPTING', gen, rev: 1, ...(fee || {}), ...(o.extra || {}),
      };
      if (sup) { sup.superseded = true; sup.rev = (sup.rev || 0) + 1; rec.supersedes = sup.id; }
      doc.intents.push(rec);
      save(doc);                                                              // V3: durable + read back BEFORE the prompt
      // last look before the prompt (R3/R4): nothing was sent yet, so a failure here is a definite REJECTED
      try {
        await assertAccount();
        gestures.assertFresh(g, generation);                                   // expiry AND generation, after every await above
      } catch (e) { patch(rec.id, { status: 'REJECTED', note: e.code }); unsupersede(rec); throw e; }
      const res = await prompt(ctx, rec);
      // "the resend was refused in the wallet" -> nothing new is live: the original is not superseded
      if (res.status === 'REJECTED') unsupersede(rec);
      return res;
    });
  }

  /** The fee the page suggests to the wallet: the same EIP-1559 quote the session key uses (2 x base fee + 0.001 gwei tip, capped at 0.5 gwei).
   *  Without it MetaMask prices X Layer at its own "market" ~1.5-2 gwei (~100x the 0.02 gwei base fee) and reserves gasLimit x that fee
   *  up front, so a fresh invited wallet holding the 0.001 OKB starter could not approve Start (playtest 2 Dec: $0.20 shown, 0.00086 OKB held).
   *  Any failure (no base fee, fee_spike, RPC error) returns null: the wallet then prices the request itself, as before. */
  async function suggestFees() {
    if (!tx || typeof tx.fees !== 'function') return null;
    let timer;
    try {
      // a slow quote must not hold the signer lock: 4 s, then the wallet prices the request itself (Codex f82fdb8a)
      const late = new Promise((_, rej) => { timer = setTimeout(() => rej(new Error('fee_quote_timeout')), feeQuoteMs); });
      const f = await Promise.race([tx.fees(), late]);
      return { maxFee: String(f.maxFeePerGas), tip: String(f.maxPriorityFeePerGas) };
    } catch { return null; } finally { clearTimeout(timer); }
  }

  function unsupersede(rec) { if (rec.supersedes) patch(rec.supersedes, { superseded: false }); }

  async function prompt(ctx, rec) {
    prompting = true;
    const ka = setInterval(() => { try { ctx.lease.refresh(); } catch { /* lease lost: the next write fences us */ } }, Math.max(1000, Math.floor(leaseTtlMs / 3)));
    if (typeof ka.unref === 'function') ka.unref();
    let timer; let timedOut = false;
    try {
      const req = Promise.resolve(eip1193.request({ method: 'eth_sendTransaction', params: [{ from: player, to: rec.to, data: rec.data, value: hex(rec.value), gas: hex(rec.gas),
        ...(rec.maxFee ? { maxFeePerGas: hex(rec.maxFee), maxPriorityFeePerGas: hex(rec.tip) } : {}) }] }));
      const timeout = new Promise((_, rej) => { timer = setTimeout(() => rej({ timeout: true }), walletTimeoutMs); });
      // a late answer (after our timeout) may only update ITS OWN intent
      req.then((h) => { if (timedOut) lateAnswer(rec.id, h); }, () => {});
      let hash;
      try { hash = await Promise.race([req, timeout]); } catch (e) {
        if (e && e.timeout) { timedOut = true; patch(rec.id, { status: 'UNKNOWN', note: 'wallet_timeout' }); return out(rec.id, 'unknown'); }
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
  /** a wallet answer after our timeout: recorded under the SAME signer lock, and only on its own intent */
  async function lateAnswer(id, h) {
    for (let i = 0; i < 5; i++) {
      try {
        await tx.withSigner({ address: player }, async () => {
          const r = load().intents.find((x) => x.id === id);
          // "the intent is UNKNOWN (we timed out) and the hash is well formed and unowned" -> it becomes SENT(hash); resolution verifies it
          if (r && (r.status === 'UNKNOWN' || r.status === 'DISMISSED') && !r.hash && typeof h === 'string' && H32.test(h) && !byHash(load(), h, id)) patch(id, { status: 'SENT', hash: h, sentAt: now() });
        });
        return;
      } catch (e) { if (!e || e.code !== 'busy_tab') return; await sleep(d.lateRetryMs ?? LATE_RETRY_MS); }
    }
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
      if (st.fields) patch(id, st.fields);                                       // the click holds the signer lock already
      if (st.code === 'matched') return out(id, 'matched');
      if (st.code === 'wrong') return out(id, 'wrong_tx');
      // "no mined tx with that hash by the deadline" -> UNKNOWN (maybe never broadcast, maybe another chain)
      if (now() >= deadline) { patch(id, { status: 'UNKNOWN', note: 'hash_not_found' }); return out(id, 'unknown'); }
      await sleep(pollMs);
    }
  }
  /** one look at a hash -> {code: 'matched' | 'wrong' | 'pending', fields?}: the ledger change is RETURNED, the caller applies it (no write, no lock here) */
  async function followHash(rec, R) {
    const t = await R('eth_getTransactionByHash', [rec.hash]);
    if (!t) return { code: 'pending' };
    // "the tx at that hash is not (from, to, data, value, chain) of the intent" -> WRONG_TX: never accepted
    if (!matches(t, rec)) return { code: 'wrong', fields: { status: 'WRONG_TX', note: 'tx_mismatch' } };
    if (t.blockNumber === null || t.blockNumber === undefined) return { code: 'pending' };
    const r = await R('eth_getTransactionReceipt', [rec.hash]);
    if (!r) return { code: 'pending' };
    // "the receipt names another block than the tx" -> inconsistent read, try again later
    if (lc(r.blockHash) !== lc(t.blockHash)) return { code: 'pending' };
    return { code: 'matched', fields: { status: 'MATCHED', matchedAt: now(), blockNumber: Number(BigInt(t.blockNumber)), blockHash: t.blockHash, ok: r.status === '0x1' || r.status === 1, gasUsed: String(r.gasUsed ?? '0x0'), logs: r.logs || [], ...startedOf(rec, r.logs) } };
  }

  // ------------------------------------------------------------ resolution (reads only, never a prompt)
  /** one pass: follow hashes, search by nonce (<= lookupsPerPass nonces), settle at finality, consumed transition. Skips while a prompt is open. */
  async function resolve() {
    // "this instance is awaiting the wallet right now" -> do not touch its intent
    if (prompting) return { skipped: 'prompt_open' };
    try {
      // 1) a PROMPTING record with no live prompt in this instance (a reload, a lost tab) -> UNKNOWN: the wallet may still hold it (a locked step, no RPC)
      await applyActions(load().intents.filter((r) => r.status === 'PROMPTING').map((r) => act(r, { status: 'UNKNOWN', note: 'reload' })), null);
      // 2) the ancestry walk and ALL other evidence are gathered with NO signer lock; only revalidated patches take it (applyActions)
      const budget = { reads: walkPerPass };                      // ONE read budget per pass, shared by the finality walks and the cursor-proof walk
      await walkAll(budget);
      return await pass(budget);
    } catch (e) {
      if (e && e.code === 'busy_tab') return { skipped: 'busy_tab' };
      throw e;
    }
  }
  /** a ledger change gathered from chain evidence: it applies only while the record is still in the state we read it in */
  const act = (rec, fields, extra = {}) => ({ id: rec.id, expect: { rev: rec.rev || 0, status: rec.status, hash: rec.hash ?? null, blockHash: rec.blockHash ?? null }, fields, ...extra });
  /** the locked step: re-read each record, apply the actions whose record did not change, then the cursor if it did not change either */
  async function applyActions(actions, cursorUpd) {
    if (!actions.length && !cursorUpd) return;
    await tx.withSigner({ address: player }, async () => {
      const doc = load(); let reset = false;
      for (const a of actions) {
        const r = doc.intents.find((x) => x.id === a.id);
        // "the record is gone, or ANY write touched it since the evidence was gathered (its revision moved), or its status / hash / block differ" -> drop this change
        if (!r || (r.rev || 0) !== a.expect.rev || r.status !== a.expect.status || (r.hash ?? null) !== a.expect.hash || (r.blockHash ?? null) !== a.expect.blockHash) continue;
        // "this change gives the intent a hash another intent already owns" -> drop it (one attribution per hash)
        if (a.fields.hash && byHash(doc, a.fields.hash, a.id)) continue;
        Object.assign(r, a.fields);
        r.rev = (r.rev || 0) + 1;
        a.committed = true;
        if (a.resetCursor) { doc.cursor = null; reset = true; }
      }
      // "the cursor is not the one this pass started from, or a reorg reset it" -> keep the stored one
      if (cursorUpd && !reset && JSON.stringify(doc.cursor || null) === JSON.stringify(cursorUpd.before || null)) {
        // advance only up to the first nonce whose classification did NOT commit (a dropped match leaves the cursor there: it is rescanned)
        let after = cursorUpd.base;
        for (const step of cursorUpd.steps) {
          // a match step needs its match committed; a negative step needs its block proven on the finalized chain
          if (step.dep ? !step.dep.committed : step.proven !== true) break;
          after = step.after;
        }
        // completed proofs are kept (only those above the new cursor floor), so a later pass never redoes one
        const keep = (cursorUpd.proofs || []).filter((p) => after.low === undefined || p.blockNumber > after.low);
        doc.cursor = { ...after, ...(cursorUpd.pw ? { pw: cursorUpd.pw } : {}), ...(keep.length ? { proofs: keep } : {}) };
      }
      save(doc);
    });
  }
  async function pass(budget) {
    const open = () => load().intents.filter((i) => WATCH.includes(i.status)).sort((a, b) => a.createdAt - b.createdAt);
    const snap = open();
    if (!snap.length) return { watched: 0 };
    const actions = []; const taken = new Set();
    for (const rec of snap) {
      if (!rec.hash || rec.status === 'MATCHED') continue;
      // follow a recorded hash (an UNKNOWN whose hash appeared, a SENT one)
      const f = await followHash(rec, bgRpc);
      if (f.fields) { actions.push(act(rec, f.fields)); taken.add(rec.id); if (f.fields.hash) taken.add(f.fields.hash); }
    }
    const seeking = snap.filter((r) => r.status !== 'MATCHED' && !taken.has(r.id));
    let cursorUpd = null;
    if (seeking.length) cursorUpd = await locate(seeking, actions, budget);
    for (const rec of snap.filter((r) => r.status === 'MATCHED')) await finalize(rec, actions);
    if (identityGuards) await consumed(snap.filter((r) => r.status !== 'MATCHED' && !taken.has(r.id)), actions);
    await applyActions(actions, cursorUpd);
    return { watched: open().length, intents: load().intents.map((i) => ({ id: i.id, status: i.status })) };
  }

  const countAt = async (b) => Number(BigInt(await bgRpc('eth_getTransactionCount', [player, hex(b)])));

  /** nonce-indexed search (V5/X5): for nonce k, the first block whose count exceeds k holds it. Persisted cursor, anchored to a finalized block. */
  async function locate(seeking, actions, budget) {
    const head = Number(BigInt(await bgRpc('eth_blockNumber')));
    const fin = await getFinalized('finalized');   // the persisted search cursor stays anchored to FINALIZED (Codex 77bc54c7); only settlement uses settleTag
    const cursorBefore = load().cursor;
    let cursor = cursorBefore;
    const claimed = new Set();                                                  // hashes this pass already attributed
    // "the cursor's anchor block now has another hash" -> history under the cursor changed: roll the cursor back and rescan
    if (cursor && cursor.anchorHash) {
      const blk = await bgRpc('eth_getBlockByNumber', [hex(cursor.anchorNumber), false]);
      if (!blk || lc(blk.hash) !== lc(cursor.anchorHash)) cursor = null;
    }
    const first = seeking.reduce((m, r) => (r.n0 < m.n0 ? r : m), seeking[0]);
    if (!cursor) cursor = { next: first.n0, low: first.block0, anchorNumber: null, anchorHash: null };
    const startCursor = cursor;
    const nonceNow = await countAt(head);                                      // pinned at `head` for the whole pass
    let lookups = 0; let blocked = false; const steps = [];
    for (let k = Math.max(cursor.next, first.n0); k < nonceNow && lookups < lookupsPerPass; k++) {
      lookups++;
      const f = await findNonce(k, cursor.low, head, first.block0);
      // "no tx of ours with that nonce at the located block" -> the chain moved under us: stop, next pass retries
      if (!f) break;
      let classified = true; let matchAct = null;
      for (const rec of seeking) {
        if (rec.n0 > k || rec.hash && rec.status !== 'UNKNOWN') continue;
        const cur = load();
        const mine = cur.intents.find((x) => x.id === rec.id);
        // "this intent is already settled or taken, or this hash belongs to another intent (stored, or attributed earlier in this pass)" -> skip
        if (!mine || !WATCH.includes(mine.status) || mine.status === 'MATCHED' || byHash(cur, f.tx.hash, rec.id) || claimed.has(lc(f.tx.hash)) || actions.some((x) => x.id === rec.id)) continue;
        if (!matches(f.tx, mine)) continue;
        const r = await bgRpc('eth_getTransactionReceipt', [f.tx.hash]);
        // "the tx matches an intent but its receipt is not readable / consistent yet" -> this nonce is NOT classified: the cursor must not pass it
        if (!r || lc(r.blockHash) !== lc(f.blockHash)) { classified = false; continue; }
        claimed.add(lc(f.tx.hash));
        actions.push(matchAct = act(mine, { status: 'MATCHED', matchedAt: now(), hash: f.tx.hash, blockNumber: f.blockNumber, blockHash: f.blockHash, ok: r.status === '0x1' || r.status === 1, gasUsed: String(r.gasUsed ?? '0x0'), logs: r.logs || [], ...startedOf(mine, r.logs) }));
        break;
      }
      // "an earlier nonce is still unclassified" -> nothing after it may move the cursor either
      if (!classified) blocked = true;
      // only classified history at or below the finalized block moves the cursor
      if (!blocked && fin && f.blockNumber <= fin.number) { cursor = { next: k + 1, low: f.blockNumber - 1, anchorNumber: fin.number, anchorHash: fin.hash }; steps.push({ after: cursor, dep: matchAct, nonce: k, blockNumber: f.blockNumber, blockHash: f.blockHash }); }
    }
    // NEGATIVE classifications (the nonce was used by a tx that matches no intent) move the cursor only once the block holding that competitor tx is proven
    // to be on the finalized chain. Proofs are made in NONCE order (earliest unresolved first), each completed proof is PERSISTED with the cursor
    // ({nonce, blockNumber, blockHash = the canonical hash at that height, anchor}), and the walk resumes downward only when the next step is not above the
    // current position (otherwise it restarts from the anchor for that step alone).
    let pw = startCursor.pw || null;
    let proofs = (startCursor.proofs || []).slice();
    const negatives = steps.filter((st) => !st.dep);
    if (negatives.length && fin) {
      const fresh = () => ({ fhash: fin.hash, fheight: fin.number, hash: fin.hash, height: fin.number });
      const goodAnchor = new Map();
      const anchorOk = async (fh, fn) => {
        if (!goodAnchor.has(fh)) {
          // "the anchor is above the finalized head, or its height now has another hash" -> everything proved against it is void
          const a = fn <= fin.number ? await bgRpc('eth_getBlockByNumber', [hex(fn), false]) : null;
          goodAnchor.set(fh, !!a && lc(a.hash) === lc(fh));
        }
        return goodAnchor.get(fh);
      };
      if (pw && !(await anchorOk(pw.fhash, pw.fheight))) pw = null;
      const kept = [];
      for (const p of proofs) if (await anchorOk(p.fhash, p.fheight)) kept.push(p);
      proofs = kept;
      proof: for (const st of negatives) {                                       // steps are in nonce order
        const have = proofs.find((p) => p.blockNumber === st.blockNumber);
        // "this height was already proven on the finalized chain" -> compare, no walk
        if (have) { st.proven = lc(have.blockHash) === lc(st.blockHash); continue; }
        // "the walk is already below this height (or there is none)" -> start again from the anchor for this step alone
        if (!pw || pw.height < st.blockNumber) pw = fresh();
        while (pw.height > st.blockNumber) {
          // "the shared budget of this pass is spent" -> this block (and every later one) stays unproven, retry next pass
          if (budget.reads <= 0) break proof;
          const blk = await bgRpc('eth_getBlockByHash', [pw.hash, false]);
          budget.reads--;
          // "the node does not know this block, or it is not the block at the height we expect" -> no proof now
          if (!blk || lc(blk.hash) !== lc(pw.hash) || Number(BigInt(blk.number)) !== pw.height) break proof;
          pw = { ...pw, hash: blk.parentHash, height: pw.height - 1 };
        }
        // "the finalized chain has another block at that height than the one the competitor tx was read from" -> proven false: discarded (k is located again)
        st.proven = lc(pw.hash) === lc(st.blockHash);
        proofs.push({ nonce: st.nonce, blockNumber: st.blockNumber, blockHash: pw.hash, fhash: pw.fhash, fheight: pw.fheight });
      }
    }
    return { before: cursorBefore ?? null, base: startCursor, steps, pw, proofs };      // applied under the lock only if the stored cursor is still `before`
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
  async function finalize(rec, actions) {
    const fin = await getFinalized();
    if (!fin) return;
    // "the tx's block is above the finalized block" -> not final: stays MATCHED
    if (rec.blockNumber > fin.number) return;
    // Finality evidence (Codex r70/r73). Residual: we trust the node's own `finalized` tag; no more is proven than "this node's finalized chain".
    const walk = rec.walk;
    // "no finished walk down to the tx's height yet" -> not settled, the next pass continues
    if (!walk || walk.height !== rec.blockNumber) return;
    // ANCHOR RE-CHECK on EVERY settlement (not only while stepping): the saved anchor must still be at or below the finalized head and be the block at its height (read after F)
    const anchor = walk.fheight <= fin.number ? await bgRpc('eth_getBlockByNumber', [hex(walk.fheight), false]) : null;
    // "the anchor is above the finalized head, or its height now has another hash" -> the proof is void: drop it, the walk restarts
    if (!anchor || lc(anchor.hash) !== lc(walk.fhash)) { actions.push(act(rec, { walk: null })); return; }
    const t0 = await bgRpc('eth_getTransactionByHash', [rec.hash]);
    // "the tx is no longer that tx" -> reorged: forget the match, search again, keep the gate
    if (!matches(t0, rec) || lc(t0.blockHash) !== lc(rec.blockHash)) { actions.push(forgetAct(rec)); return; }
    const nonce = Number(BigInt(t0.nonce));
    // "the hash at the tx's height is not the receipt's block" -> the finalized chain does not contain our block: forget the match, search again
    if (lc(walk.hash) !== lc(rec.blockHash)) { actions.push(forgetAct(rec)); return; }
    // as an extra condition: the nonce is consumed in the exact anchor block (EIP-1898)
    const nFin = Number(BigInt(await bgRpc('eth_getTransactionCount', [player, { blockHash: walk.fhash }])));
    // "the anchor block has not consumed this nonce" -> not settled
    if (nFin <= nonce) return;
    // a fresh receipt: the same tx, block and height, with an explicit status (the cached one is not trusted)
    const r = await bgRpc('eth_getTransactionReceipt', [rec.hash]);
    // "no receipt, or it names another tx / block / height" -> not settled, try again next pass
    if (!r || lc(r.transactionHash) !== lc(rec.hash) || lc(r.blockHash) !== lc(rec.blockHash) || Number(BigInt(r.blockNumber)) !== rec.blockNumber) return;
    // "the status is neither 1 nor 0" -> not settled
    const okNow = r.status === '0x1' || r.status === 1 ? true : r.status === '0x0' || r.status === 0 ? false : null;
    if (okNow === null) return;
    actions.push(act(rec, { status: okNow ? 'MINED' : 'REVERTED', ok: okNow, settledAt: now(), walk: null }));
  }
  const forgetAct = (rec) => act(rec, { status: 'UNKNOWN', hash: null, blockNumber: null, blockHash: null, walk: null, started: null, note: 'reorged' }, { resetCursor: true });

  /** advance every eligible MATCHED intent's ancestry walk, oldest first, sharing ONE read budget. No signer lock is held during the reads. */
  async function walkAll(budget) {
    const fin = await getFinalized();
    if (!fin) return;
    const recs = load().intents.filter((i) => i.status === 'MATCHED' && i.blockNumber <= fin.number).sort((a, b) => a.createdAt - b.createdAt);
    for (const rec of recs) {
      // "the shared budget of this pass is spent" -> the remaining intents wait for the next pass
      if (budget.reads <= 0) break;
      let walk = rec.walk || null;
      if (walk) {
        // "the saved anchor is above the current finalized head, or the block at its height now has another hash" -> the anchor is invalid: restart.
        // Otherwise keep the ORIGINAL anchor even though the finalized head moved on (read after F).
        const a = walk.fheight <= fin.number ? await bgRpc('eth_getBlockByNumber', [hex(walk.fheight), false]) : null;
        if (!a || lc(a.hash) !== lc(walk.fhash)) walk = null;
        // "the walk still has more than anchorGap blocks to go" (an old head-anchored walk) -> restart it from a near anchor
        else if (walk.height - rec.blockNumber > anchorGap) walk = null;
      }
      if (!walk) {
        const top = Math.min(fin.number, rec.blockNumber + anchorGap);
        if (top === fin.number) walk = { fhash: fin.hash, fheight: fin.number, hash: fin.hash, height: fin.number };
        else {
          const nb = await bgRpc('eth_getBlockByNumber', [hex(top), false]);
          budget.reads--;
          // "the node has no block at that height, or names another height" -> no anchor this pass
          if (!nb || nb.number == null || typeof nb.hash !== 'string' || Number(BigInt(nb.number)) !== top) continue;
          walk = { fhash: nb.hash, fheight: top, hash: nb.hash, height: top };
        }
      }
      const before = rec.walk || null;
      while (walk.height > rec.blockNumber && budget.reads > 0) {
        const blk = await bgRpc('eth_getBlockByHash', [walk.hash, false]);
        budget.reads--;
        // "the node does not know this block, or it is not the block at the height we expect" -> no proof: keep the position
        if (!blk || lc(blk.hash) !== lc(walk.hash) || Number(BigInt(blk.number)) !== walk.height) break;
        walk = { ...walk, hash: blk.parentHash, height: walk.height - 1 };
      }
      await commitWalk(rec, before, walk);
    }
  }
  /** the only locked step of a walk: re-read the record, skip if it changed while we were reading */
  async function commitWalk(rec, before, walk) {
    try {
      await tx.withSigner({ address: player }, async () => {
        const cur = load().intents.find((x) => x.id === rec.id);
        // "the intent is not the same MATCHED match any more, or its walk moved" -> drop our update
        if (!cur || cur.status !== 'MATCHED' || cur.hash !== rec.hash || cur.blockHash !== rec.blockHash || JSON.stringify(cur.walk || null) !== JSON.stringify(before)) return;
        patch(rec.id, { walk });
      });
    } catch (e) { if (!e || e.code !== 'busy_tab') throw e; }      // another tab holds the signer: this pass skips the update
  }
  /** X7: an intent whose identity is proven CONSUMED at the finalized block by another tx stops blocking (kept for audit). Needs the on-chain guards. */
  async function consumed(list, actions) {
    const fin = await getFinalized();
    if (!fin) return;
    for (const rec of list) {
      // "not a start/pay of THIS kernel" -> not ours to judge with this kernel's state
      if ((rec.kind !== 'W2' && rec.kind !== 'W3') || lc(rec.kernel) !== lc(kernel)) continue;
      const s = await d.readRun(fin.number);
      // W2: "the run id at the finalized block is above the one this start was meant to follow" -> another start consumed the slot
      // W3: "at the finalized block the run is no longer PENDING for the run this pay was meant for" -> another pay (or the end) consumed it
      const gone = rec.kind === 'W2' ? s.run.runId > rec.prevRunId : !(s.run.status === PENDING && s.rescueRunId === rec.expectedRunId);
      if (gone) actions.push(act(rec, { status: 'CONSUMED', settledAt: now() }));
    }
  }

  // ------------------------------------------------------------ UI state machine (V6)
  async function flowState() {
    if (!connected) return { state: 'idle', reason: 'not_connected' };
    if (stale) return { state: 'stale' };
    let cid; try { cid = await walletChain(); } catch { cid = null; }
    if (cid !== chainId) return { state: 'needs_switch_click' };
    const intents = load().intents;
    const live = intents.filter((i) => OPEN.includes(i.status));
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
    // "no derived game key on this device yet" -> the Unlock click comes before fund / start / play
    if (fund.locked) return { state: 'needs_unlock' };
    if (run.started && run.status === 0) return { state: 'started' };
    if (fund.balance < fund.need) return { state: 'needs_fund_click' };
    if (last && last.kind === 'W1' && (last.status === 'MATCHED' || last.status === 'MINED')) return { state: 'funded' };
    return { state: 'needs_start_click' };
  }

  /** run fn under the signer lock with NO open intent (checked inside the lock): sweeps and other signer-wide work. Lock order: this gate, then any key lock. */
  function withGate(fn) {
    return tx.withSigner({ address: player }, async (ctx) => {
      const live = load().intents.filter((i) => OPEN.includes(i.status) || (i.status === 'MATCHED' && !unlockOnReceipt));
      // "any intent is open, or matched and not yet final" -> its effect is not settled: refuse
      if (live.length) { const e = E('wallet_pending', `A wallet request (${live[0].kind}, ${live[0].status}) is still open.`); e.intent = live[0].id; throw e; }
      return fn(ctx);
    });
  }

  /** R6/X1: send an UNKNOWN request again with its ORIGINAL identity (to, data, value, gas, run bindings) - never re-read */
  function resend(id, { gesture, confirm } = {}) {
    const old = load().intents.find((i) => i.id === id);
    if (!old) throw E('wallet_pending', 'No such wallet request.');
    const extra = {};
    for (const f of ['expectedRunId', 'key', 'expiry', 'prevRunId', 'editionId', 'pm', 'price']) if (old[f] !== undefined) extra[f] = old[f];
    return send({ kind: old.kind, to: old.to, data: old.data, value: BigInt(old.value), gas: BigInt(old.gas), gesture, confirm, supersedes: id, extra });
  }

  /** R8 (product check 28 Nov): leave an UNKNOWN request the wallet no longer shows (rejected after a reload: nothing on chain can ever
   *  settle it, and OPEN blocks every kind). Own click + confirm. It stays in WATCH, so if the transaction appears after all it is matched
   *  and blocks again; a late start / pay of the old state reverts on chain (Kernel / Bribes expected-identity args), a late top-up only
   *  over-funds the session key (sweepKeys returns it). */
  async function dismiss(id, { gesture, confirm } = {}) {
    gestures.use(gesture, generation);
    if (confirm !== true) throw E('wallet_pending', 'Dismiss only after checking the wallet shows no pending request: confirm first.');
    return tx.withSigner({ address: player }, async () => {
      const r = load().intents.find((i) => i.id === id);
      if (!r || r.status !== 'UNKNOWN') throw E('wallet_pending', 'Only an UNKNOWN request can be dismissed.');
      // "a transaction hash is known" -> it WAS broadcast and may still land: never clear it, resolution settles it (Codex r-1e8ed598 H)
      if (r.hash) throw E('wallet_pending', 'This request was sent; wait for it to settle instead of clearing it.');
      patch(id, { status: 'DISMISSED', note: 'user', dismissedAt: now() });
      return { dismissed: id };
    });
  }

  /** eth_signTypedData_v4 for the derived game key (scope s35 §3.3): its own click; account / chain / generation checked before the request,
   *  after it, and the caller checks the generation again before any write. Returns the raw signature (a CREDENTIAL: never store or log it). */
  async function signTypedData(gesture, typed) {
    const g = gestures.use(gesture, generation);
    if (stale || !connected) throw E(stale ? 'account_changed' : 'wallet_unavailable');
    if (prompting) throw E('wallet_pending');
    const gen = generation;
    await assertChain();
    await assertAccount();
    if (gen !== generation) throw E('wallet_stale');
    gestures.assertFresh(g, generation);
    let sig;
    prompting = true;
    try { sig = await eip1193.request({ method: 'eth_signTypedData_v4', params: [player, JSON.stringify(typed)] }); }
    catch (e) {
      // "the wallet says 4001 / 4100 (rejected)" -> nothing changes; anything else (no v4 support, internal error) -> this wallet cannot make the key
      if (e && (e.code === 4001 || e.code === 4100 || e.code === 'ACTION_REJECTED')) throw E('user_rejected');
      if (stale) throw E('account_changed');
      // only the numeric code is shown: wallet error text is not echoed into the page (Codex 4ee73199 F6)
      throw E('key_unsupported_wallet', `This wallet could not sign the game key request${Number.isInteger(e?.code) ? ` (code ${e.code})` : ''}.`);
    } finally { prompting = false; }
    // "the account or chain moved while the prompt was open" -> discard the answer
    await assertAccount();
    await assertChain();
    if (gen !== generation) throw E('wallet_stale');
    return sig;
  }

  async function switchChain(gesture) {
    gestures.use(gesture, generation);
    if (stale || !connected) throw E(stale ? 'account_changed' : 'wallet_unavailable');
    const chain = { chainId: hex(chainId) };
    const pending = () => E('wallet_pending', 'Still waiting for the wallet to respond.');
    const failure = (e, action) => {
      if (e?.code === 4001 || e?.code === 4100 || e?.code === 'ACTION_REJECTED') return E('user_rejected');
      if (e?.code === -32002 || e?.code === 'wallet_pending') return pending();
      if (e?.code === 'account_changed') return E('account_changed');
      return E('wrong_chain', `The wallet could not ${action}.`);
    };
    async function request(method, params) {
      if (stale) throw E('account_changed');
      // Bound each request. Once its wait ends, a late response cannot trigger another prompt from this click.
      let timer;
      const timeout = new Promise((_, reject) => { timer = setTimeout(() => reject(pending()), 15_000); });
      try { return await Promise.race([eip1193.request({ method, ...(params ? { params } : {}) }), timeout]); }
      finally { clearTimeout(timer); }
    }
    const switchNetwork = () => request('wallet_switchEthereumChain', [chain]);
    async function readChain() {
      try { return Number(BigInt(await request('eth_chainId'))); }
      catch (e) { throw failure(e, 'confirm its network'); }
    }
    try { await switchNetwork(); }
    catch (e) {
      const error = failure(e, 'switch to X Layer');
      const original = e?.data?.originalError;
      // Unknown network: some wallets keep only the wording or wrap the provider error.
      const unknown = [e, original].some((cause) => String(cause?.code) === '4902'
        || /\bunrecognized chain id\b/i.test(String(cause?.message ?? cause ?? '')));
      if (error.code !== 'wrong_chain' || !unknown || !d.addChain) throw error;
      try { await request('wallet_addEthereumChain', [{ ...d.addChain, ...chain }]); }
      catch (e2) { throw failure(e2, 'add X Layer'); }
      if ((await readChain()) === chainId) return { chainId };
      // Some wallets add the network without switching. Ask for the switch once more.
      try { await switchNetwork(); }
      catch (e2) { throw failure(e2, 'switch to X Layer'); }
    }
    if ((await readChain()) !== chainId) throw E('wrong_chain', 'The wallet is still on another network.');
    return { chainId };
  }

  return {
    gesture: mintGesture, send, resend, dismiss, withGate, resolve, flowState, switchChain, signTypedData, intents: () => load().intents, generation: () => generation,
    markConnected() { connected = true; stale = false; },
    isStale: () => stale, isConnected: () => connected, isPrompting: () => prompting,
    dispose() { if (typeof eip1193.removeListener === 'function') for (const [ev, fn] of listeners) eip1193.removeListener(ev, fn); },
    _key: key,
  };
}

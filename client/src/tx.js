// Signer queue + durable transaction manager.
// Rules (Codex r30 Q5): every transaction is SIGNED and PERSISTED (raw bytes, hash, nonce, args) BEFORE it is sent. A timeout is an UNKNOWN
// status, not a failure: the next call finds the record and reconciles it (receipt / mempool / rebroadcast the identical bytes / explicitly
// replace the same nonce) instead of sending a second transaction. One queue per signer (promise chain) and one lease per signer across tabs.
import { Transaction } from 'ethers';
import { GameError, MESSAGES, isNetworkError, isRejected } from './errors.js';
import { TxLedger, Lease } from './store.js';
import { dropUndefined, MIN_POLL_MS } from './config.js';

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
/** a {competitor} verdict only when the evidence block is at most this many blocks below the anchored head (ancestry is walked by hash) */
export const ANCESTRY_MAX = 128;
/** by-hash block reads per scanNonce call (the rest of the walk resumes on the next poll via rec.walk) */
export const WALK_PER_CALL = 32;
const bump = (v, pct) => (v * BigInt(100 + pct) + 99n) / 100n;

/** window / document / a (shared/service) worker: storage there can be shared by other tabs -> Web Locks are required */
export const browserLike = () => typeof globalThis.window !== 'undefined' || typeof globalThis.document !== 'undefined'
  || typeof globalThis.WorkerGlobalScope !== 'undefined' || typeof globalThis.importScripts === 'function';

/** a logical action (ledger key) whose tx reverted this many times is never signed again automatically */
export const MAX_REVERTED = 2;

export class CrashError extends Error { constructor(point) { super('simulated crash at ' + point); this.crash = true; this.point = point; } }

export class TxManager {
  /**
   * @param o {provider, chainId, kernel, storage, GameError, owner, leaseTtlMs, pollMs, receiptTimeoutMs, rebroadcastRounds, replaceBumpPct,
   *           tipWei, gasPriceBps, maxFeeCeilingWei, faults, now}
   */
  constructor(o) {
    Object.assign(this, { pollMs: MIN_POLL_MS, receiptTimeoutMs: 90_000, rebroadcastRounds: 2, replaceBumpPct: 30, tipWei: 1_000_000n, gasPriceBps: 12000, maxFeeCeilingWei: 500_000_000n,
      leaseTtlMs: 120_000, dropConfirmBlocks: 3, scanBack: 259_200, faults: {}, now: () => Date.now() }, dropUndefined(o));   // an explicit undefined must not erase a default
    // Web Locks (browser): real cross-tab mutual exclusion. Injected for tests; null in node.
    this.locks = o.locks !== undefined ? o.locks : (globalThis.navigator?.locks ?? null);
    this.browser = o.browser !== undefined ? o.browser : browserLike();
    this.singleProcess = !!o.singleProcess;
    this.GE = o.GameError || GameError;
    this.queues = new Map();
    this.dead = false;
  }
  err(code, message, retry) { return new this.GE(code, message || MESSAGES[code] || code, retry); }
  fault(point, rec) { const f = this.faults[point]; if (f) { const r = f(rec); if (r === 'crash') { this.dead = true; throw new CrashError(point); } } }

  ledger(signerAddr) { return new TxLedger(this.storage, this.chainId, this.kernel, signerAddr); }

  /** Run fn(ctx) exclusively for one signer: in-process promise queue + Web Lock (when the browser has one) + fenced cross-tab lease. */
  withSigner(signer, fn) {
    const addr = signer.address.toLowerCase();
    const prev = this.queues.get(addr) || Promise.resolve();
    const body = async () => {
      if (this.dead) throw this.err('busy_tab', 'adapter instance halted');
      const lease = new Lease(this.storage, `${this.chainId}:${addr}`, this.owner, this.leaseTtlMs, this.now, this.GE);
      if (!lease.tryAcquire()) throw this.err('busy_tab');
      let crashed = false;
      try { return await fn(this.ctx(signer, lease)); } catch (e) { if (e && e.crash) crashed = true; throw e; } finally { if (!crashed) lease.release(); }
    };
    const run = prev.catch(() => {}).then(() => {
      if (!this.locks) {
        // fail closed (Codex r33): without Web Locks the storage lease is only safe for storage no other process/tab can touch
        if (this.browser || !(this.storage.processLocal || this.singleProcess))
          throw this.err('busy_tab', 'This browser has no Web Locks: cannot guarantee a single tab per signer, so nothing is sent.');
        return body();
      }
      // scoped to chain + signer (NOT kernel): one account's nonce spans every deployment
      return this.locks.request(`ogx:${this.chainId}:${addr}`, { mode: 'exclusive', ifAvailable: true }, (lock) => {
        if (!lock) throw this.err('busy_tab');
        return body();
      });
    });
    this.queues.set(addr, run.catch(() => {}));
    return run;
  }

  ctx(signer, lease) {
    const m = this;
    const ledger = this.ledger(signer.address);
    ledger.fence = () => lease.assertHeld();
    return {
      signer, ledger, lease,
      send: (spec) => m.sendNoWaitIn(signer, ledger, lease, spec).then((rec) => m.settle(signer, ledger, lease, rec)),
      sendNoWait: (spec) => m.sendNoWaitIn(signer, ledger, lease, spec),
      settle: (rec) => m.settle(signer, ledger, lease, rec),
      resume: () => m.resumeAll(signer, ledger, lease),
    };
  }

  /** EIP-1559 quote from the LATEST BLOCK's base fee: maxFee = 2 x baseFee + our own tip (the RPC's eth_gasPrice is not used when the block has a
   *  base fee: it folds in the node's SUGGESTED tip, e.g. anvil's 1 gwei, which overstated fees ~2,000x on the fork). A block without a base fee
   *  (or a failed block read) falls back to eth_gasPrice x gasPriceBps. Either quote above maxFeeCeilingWei (0.5 gwei; X Layer sits at 0.02) is refused with fee_spike:
   *  a faulty or hostile RPC cannot price a transaction or size a session-key top-up from an absurd fee. Malformed quantities are refused too.
   *  Replacements bump a quote that passed by replaceBumpPct (30%) for at most rebroadcastRounds (2): 0.5 gwei can reach 0.845 gwei (bounded). */
  async fees() {
    // RPC quantities must be non-negative hex strings ("0x..."): BigInt('') / BigInt(false) are 0n and a number may be negative (Codex r-920815e5)
    const qty = (v) => (typeof v === 'string' && /^0x[0-9a-fA-F]{1,64}$/.test(v) ? BigInt(v) : null);
    let blk = null;
    try { blk = await this.provider.send('eth_getBlockByNumber', ['latest', false]); } catch (e) { blk = null; }   // unavailable -> fallback below
    let maxFee;
    if (blk && blk.baseFeePerGas != null) {
      const bf = qty(blk.baseFeePerGas);
      if (bf === null) throw this.err('fee_spike');   // a base fee that is present but malformed: refuse, never guess
      maxFee = 2n * bf + BigInt(this.tipWei);
    } else {
      const gp = qty(await this.provider.send('eth_gasPrice', []));
      if (gp === null || gp === 0n) throw this.err('fee_spike');   // malformed or zero fallback quote: refuse
      maxFee = (gp * BigInt(this.gasPriceBps)) / 10000n;
    }
    if (maxFee > BigInt(this.maxFeeCeilingWei)) throw this.err('fee_spike');
    const tip = this.tipWei < maxFee ? this.tipWei : maxFee;
    return { maxFeePerGas: maxFee, maxPriorityFeePerGas: tip };
  }

  async balanceOf(addr) { return BigInt(await this.provider.send('eth_getBalance', [addr, 'latest'])); }

  /** Rebroadcast every unresolved record in nonce order (their raw bytes are already persisted). Does not wait. */
  async resumeAll(signer, ledger, lease) {
    for (const rec of ledger.unresolved()) await this.broadcast(ledger, rec, signer, lease);
  }

  /** spec: {key, kind, to, data, gasLimit, value?, runId, turn, guard?, args, needWei?, beforeSign?: async () => boolean} -> persisted+broadcast record (not yet confirmed) */
  async sendNoWaitIn(signer, ledger, lease, spec) {
    lease.refresh();
    const prior = ledger.byKey(spec.key);
    if (prior && (prior.state === 'signed' || prior.state === 'sent')) {
      // "the rebroadcast of an already persisted tx failed on the network" (e.g. a 20 s timeout while it may have landed) -> go on to settle(),
      // which looks for the receipt; throwing here would loop retries that never check it (Codex 19beee98)
      try { await this.broadcast(ledger, prior, signer, lease); } catch (e) { if (e?.code !== 'network') throw e; }
      return prior;
    }
    if (prior && prior.state === 'mined' && prior.receipt.status === 1) return prior;
    // "this same action already reverted on chain MAX_REVERTED times" -> sign nothing: a retry loop on a reverting step would burn the key's gas
    // (each think reverting costs up to its ~11-16M gas limit). The caller re-reads state; a NEW turn/run is a new key and is not blocked.
    // counts on-chain REVERTS of this action only (a dropped or replaced signature does not count; Codex 19beee98)
    const reverts = prior && prior.state === 'mined' && prior.receipt.status !== 1 ? (prior.reverts || 0) + 1 : (prior?.reverts || 0);
    if (prior && prior.state === 'mined' && prior.receipt.status !== 1 && reverts >= MAX_REVERTED)
      throw this.err('tx_failed', `This step already failed ${reverts} times on chain; nothing more was sent.`);
    // a record already reported UNKNOWN (tx_unknown) blocks every NEW logical send until it is resolved (Codex r31 b)
    for (const rec of ledger.unresolved()) {
      if (!rec.unknown) continue;
      const hit = await this.receiptOf(rec);
      if (hit && !hit.unknown) { this.markMined(ledger, rec, hit); continue; }
      throw this.err('tx_unknown', MESSAGES.tx_unknown, () => this.retrySettle(signer, rec.seq));
    }
    // earlier unresolved records go out first (their nonces are below ours)
    for (const rec of ledger.unresolved()) await this.broadcast(ledger, rec, signer, lease);
    const fees = await this.fees();
    const need = (spec.needWei ?? BigInt(spec.needGas ?? spec.gasLimit) * fees.maxFeePerGas) + BigInt(spec.value || 0);
    const bal = await this.balanceOf(signer.address);
    if (bal < need) throw this.err('no_funds', `${MESSAGES.no_funds} (need ${need} wei, have ${bal})`);
    const open = ledger.unresolved();
    const local = open.length ? Math.max(...open.map((r) => r.nonce)) + 1 : 0;
    const chainNonce = Number(await this.provider.send('eth_getTransactionCount', [signer.address, 'pending']).then(BigInt));
    const nonce = Math.max(local, chainNonce);
    const fromBlock = await this.provider.getBlockNumber().catch(() => null);   // where a block scan for this nonce starts (r33)
    const txReq = { type: 2, chainId: this.chainId, nonce, to: spec.to, data: spec.data, value: BigInt(spec.value || 0), gasLimit: BigInt(spec.gasLimit), ...fees };
    // caller's last word, AFTER every fee / balance / nonce RPC and immediately BEFORE signing: false or a throw -> nothing is signed or persisted (C6d)
    if (spec.beforeSign && (await spec.beforeSign()) === false) throw this.err('run_changed', 'The run changed before signing: nothing was signed.');
    let raw;
    lease.assertHeld();                                   // fenced: a tab that lost the lease never signs
    try { raw = await signer.wallet.signTransaction(txReq); } catch (e) { throw this.mapSendError(e); }
    lease.assertHeld();                                   // signing can take long (wallet popup): re-check before any write or send
    const hash = Transaction.from(raw).hash;
    const rec = {
      seq: ledger.nextSeq(), key: spec.key, kind: spec.kind, signer: signer.address, nonce, hash, hashes: [hash], raws: [raw], to: spec.to,
      gasLimit: String(spec.gasLimit), maxFee: String(fees.maxFeePerGas), maxPriority: String(fees.maxPriorityFeePerGas), value: String(spec.value || 0), data: spec.data,
      runId: spec.runId ?? null, turn: spec.turn ?? null, guard: spec.guard ?? null,
      domain: { chainId: this.chainId, kernel: this.kernel, editionId: spec.editionId ?? null }, args: spec.args || {},
      state: 'signed', attempts: (prior?.attempts || 0) + 1, reverts, createdAt: this.now(), rounds: 0, fromBlock,
    };
    ledger.upsert(rec);                                   // PERSIST BEFORE SENDING
    this.fault('afterSign', rec);                         // test hook: simulate a kill between sign and send
    await this.broadcast(ledger, rec, signer, lease);
    return rec;
  }

  mapSendError(e) {
    if (e instanceof this.GE || e?.crash) return e;
    if (isRejected(e)) return this.err('user_rejected');
    if (/insufficient funds/i.test(String(e?.message))) return this.err('no_funds');
    return this.err('network');
  }

  async broadcast(ledger, rec, signer, lease) {
    this.fault('beforeSend', rec);
    if (lease) lease.assertHeld();                        // fenced: never send after losing the lease
    const raw = rec.raws[rec.raws.length - 1];
    try {
      await this.provider.send('eth_sendRawTransaction', [raw]);
    } catch (e) {
      const msg = String(e?.message || '') + ' ' + String(e?.info?.error?.message || '') + String(e?.error?.message || '');
      if (/already known|known transaction|already imported|AlreadyKnown/i.test(msg)) { /* identical bytes are already in the pool: fine */ }
      else if (/nonce too low|NonceTooLow/i.test(msg)) {
        // the nonce is consumed: either our own tx (mined already) or something else took it. settle() decides by receipt.
      } else if (/underpriced|replacement/i.test(msg)) {
        await this.replace(ledger, rec, signer, lease);
        return;
      } else if (/insufficient funds/i.test(msg)) { throw this.err('no_funds'); }
      else throw this.mapSendError(e);
    }
    if (rec.state === 'signed') { rec.state = 'sent'; ledger.upsert(rec); }
    this.fault('afterSend', rec);
  }

  /** Explicitly replace the SAME nonce with a higher fee (the old hash stays in rec.hashes: either one may be the one that lands). */
  async replace(ledger, rec, signer, lease) {
    const sg = signer;
    if (!sg) throw this.err('tx_unknown');
    // "this nonce was already replaced rebroadcastRounds times" -> stop: every replacement raises fee AND tip by 30%, compounding without a cap
    if (rec.hashes.length > this.rebroadcastRounds) throw this.unknownErr(sg, ledger, rec);
    if (lease) lease.assertHeld();
    const maxFee = bump(BigInt(rec.maxFee), this.replaceBumpPct);
    const tip = bump(BigInt(rec.maxPriority), this.replaceBumpPct);
    const raw = await sg.wallet.signTransaction({ type: 2, chainId: this.chainId, nonce: rec.nonce, to: rec.to, data: rec.data, value: BigInt(rec.value),
      gasLimit: BigInt(rec.gasLimit), maxFeePerGas: maxFee, maxPriorityFeePerGas: tip < maxFee ? tip : maxFee });
    if (lease) lease.assertHeld();                        // re-check after the (async) signature
    const hash = Transaction.from(raw).hash;
    rec.hashes.push(hash); rec.raws.push(raw); rec.maxFee = String(maxFee); rec.maxPriority = String(tip); rec.state = 'signed';
    ledger.upsert(rec);                                   // persisted before the replacement goes out
    if (lease) lease.assertHeld();
    await this.provider.send('eth_sendRawTransaction', [raw]).catch((e) => { if (!/already known|known transaction/i.test(String(e?.message))) throw this.mapSendError(e); });
    rec.state = 'sent'; ledger.upsert(rec);
  }

  /** -> {r, hash} | {unknown: true} (some receipt call FAILED, so absence is not proven) | null (every hash cleanly has no receipt) */
  async receiptOf(rec) {
    let failed = false;
    for (const h of [...rec.hashes].reverse()) {
      let r;
      try { r = await this.provider.getTransactionReceipt(h); } catch { failed = true; continue; }
      if (r) return { r, hash: h };
    }
    return failed ? { unknown: true } : null;
  }

  markMined(ledger, rec, hit) {
    rec.state = 'mined'; rec.hash = hit.hash; delete rec.unknown; delete rec.walk;
    rec.receipt = { blockNumber: Number(hit.r.blockNumber), status: Number(hit.r.status), gasUsed: String(hit.r.gasUsed), index: hit.r.index };
    ledger.upsert(rec);
    return rec;
  }

  unknownErr(signer, ledger, rec) {
    rec.unknown = true; ledger.upsert(rec);
    return this.err('tx_unknown', MESSAGES.tx_unknown, () => this.retrySettle(signer, rec.seq));
  }

  /** retry() of a tx_unknown: re-enter the signer queue + lease, reload the DURABLE record (another tab may have settled it), then settle. */
  retrySettle(signer, seq) {
    return this.withSigner(signer, (ctx) => {
      const rec = ctx.ledger.bySeq(seq);
      if (!rec) throw this.err('tx_unknown');
      if (rec.state === 'mined') return rec;
      if (rec.state === 'dropped') throw this.err('tx_failed', 'The transaction was replaced by another one with the same nonce.');
      return ctx.settle(rec);
    });
  }

  /**
   * Evidence for a consumed nonce (Codex r33/r34, S26 C4/C4b): binary search on eth_getTransactionCount instead of a block-by-block scan.
   * Question: "has nonce N of the signer been consumed by the anchored head H, and in which block?"  Stateless per call except ownBlock and rec.walk.
   *  1 anchor: head H + its hash, read once.   2 count(H) <= N -> not consumed (pending).   3 lo = fromBlock (else H - scanBack, cap documented at scanBack);
   *  count(lo) > N -> widen lo downwards (doubling, <= 12 steps, genesis stops) else UNKNOWN.   4 smallest b with count(b) > N (count is monotone on one chain).
   *  5 read block b (full txs) ONCE: (sender, N) ours -> own, another hash -> candidate competitor, absent -> UNKNOWN.
   *  6 ANCESTRY (r46-r48): a competitor verdict needs positive proof that b is an ancestor of the anchored head. Walk parentHash BY HASH
   *    (eth_getBlockByHash) from the anchor down to height b; each step: non-null, response.hash == requested hash, number == expected height; at height b the
   *    walked hash must equal b's hash. Only when H - b <= ANCESTRY_MAX (else {unknown:'deep: ancestry not provable'}). At most WALK_PER_CALL by-hash reads per
   *    call; progress is saved in rec.walk and resumed only while the same (b, bHash) evidence is found again and the saved anchor is still canonical;
   *    until complete -> {unknown:'walking'} (settle keeps polling, nothing is marked UNKNOWN).
   *  7 canonical re-check after the walk: the walk anchor's hash (by number) and b's hash (by number and by hash) must still be the walked values, else UNKNOWN.
   *  Every hash used as evidence must be 0x + 64 hex (lowercased before comparing); any failed / malformed read -> UNKNOWN; never competitor without 5+6+7.
   * -> {own, hash} | {competitor, block, head} (head = the walk anchor: settle measures the depth rule from it) | {pending: true} | {unknown: reason}.
   * An earlier own sighting (ownBlock <= H) is re-verified first (1 read): our tx still in that block -> own (a changed block hash is refreshed and persisted, F4);
   * our tx gone from a readable block -> forgotten; a failed/null read -> the hint is skipped this round (record kept). ownBlock > H is skipped (record kept) (F3).
   * ~log2(window)+4 reads per call (259,200-block window: <= 25) + <= WALK_PER_CALL walk reads.
   */
  async scanNonce(signer, ledger, rec, head) {
    const me = signer.address.toLowerCase();
    const N = BigInt(rec.nonce);
    const HEX = /^0x[0-9a-fA-F]+$/;
    const HASH = /^0x[0-9a-f]{64}$/i;
    const tag = (n) => '0x' + n.toString(16);
    const bad = (why) => { throw Object.assign(new Error(why), { scanUnknown: why }); };
    const hash32 = (x, what) => { if (typeof x !== 'string' || !HASH.test(x)) bad(what); return x.toLowerCase(); };
    const height = (x) => (typeof x === 'string' && HEX.test(x) ? Number(BigInt(x)) : -1);
    const count = async (n) => { const x = await this.provider.send('eth_getTransactionCount', [signer.address, tag(n)]); if (typeof x !== 'string' || !HEX.test(x)) bad('count@' + n); return BigInt(x); };
    const block = async (n, full) => {
      const b = await this.provider.send('eth_getBlockByNumber', [tag(n), full]);
      if (!b || typeof b !== 'object' || height(b.number) !== n) bad('block@' + n);
      const hash = hash32(b.hash, 'block@' + n);
      if (full && !Array.isArray(b.transactions)) bad('txs@' + n);
      return { ...b, hash };
    };
    const mineOf = (b) => b.transactions.find((t) => t && typeof t === 'object' && String(t.from).toLowerCase() === me && HEX.test(String(t.nonce)) && BigInt(t.nonce) === N);
    const ours = (h) => rec.hashes.some((x) => x.toLowerCase() === h);
    let hintStale = false, dirty = false;
    const clearWalk = () => { if (rec.walk !== undefined) { delete rec.walk; dirty = true; } };
    const saveWalk = (w) => { rec.walk = w; dirty = true; };
    // ancestry proof: walk parentHash by hash from the anchor down to b (resumable). -> the walk anchor height, or throws (bad) / returns {unknown:'walking'|'deep...'}
    const prove = async (head0, anchor, b, bHash) => {
      let w = rec.walk;
      const valid = w && typeof w === 'object' && w.b === b && w.bHash === bHash && Number.isInteger(w.anchorHeight) && Number.isInteger(w.cursorHeight)
        && w.cursorHeight >= b && w.cursorHeight <= w.anchorHeight && w.anchorHeight <= head0 && HASH.test(String(w.anchorHash)) && HASH.test(String(w.cursorHash));
      if (valid && w.anchorHeight !== head0) { if ((await block(w.anchorHeight, false)).hash !== w.anchorHash) w = null; }   // saved anchor still canonical?
      else if (valid && w.anchorHash !== anchor) w = null;
      if (!valid) w = null;
      if (!w) {
        if (head0 - b > ANCESTRY_MAX) { clearWalk(); return { unknown: 'deep: ancestry not provable' }; }
        w = { anchorHash: anchor, anchorHeight: head0, cursorHash: anchor, cursorHeight: head0, b, bHash };
      }
      let reads = 0;
      try {
        while (w.cursorHeight > w.b) {
          if (reads >= WALK_PER_CALL) { saveWalk(w); return { unknown: 'walking' }; }
          reads++;
          const r = await this.provider.send('eth_getBlockByHash', [w.cursorHash, false]);
          if (!r || typeof r !== 'object') bad('walk null@' + w.cursorHash);
          if (hash32(r.hash, 'walk hash') !== w.cursorHash) bad('walk hash mismatch');
          if (height(r.number) !== w.cursorHeight) bad('walk height');
          w.cursorHash = hash32(r.parentHash, 'walk parentHash'); w.cursorHeight -= 1;
        }
      } catch (e) { if (e && e.scanUnknown) clearWalk(); else saveWalk(w); throw e; }   // bad data discards the progress; a transient failure keeps the verified steps
      if (w.cursorHash !== w.bHash) { clearWalk(); bad('ancestry mismatch at ' + b); }
      if (reads >= WALK_PER_CALL) { saveWalk(w); return { unknown: 'walking' }; }   // the step 7 by-hash read of b must fit in the per-call budget too
      return { anchorHeight: w.anchorHeight, anchorHash: w.anchorHash };
    };
    const found = async () => {
      if (rec.ownBlock !== undefined && rec.ownBlock !== null && rec.ownBlock <= head) {   // earlier own sighting: re-verify (F3: above the head -> skipped)
        try {
          const ob = await block(rec.ownBlock, true);
          const t = mineOf(ob);
          if (t && ours(String(t.hash).toLowerCase())) {
            const same = ob.hash === String(rec.ownBlockHash || '').toLowerCase();
            return same ? { own: rec.ownBlock, hash: String(t.hash).toLowerCase() } : { own: rec.ownBlock, hash: String(t.hash).toLowerCase(), blockHash: ob.hash };   // F4
          }
          hintStale = true;                                                              // readable block without our tx: reorged away, forget it
        } catch { /* failed / null / malformed hint read: discard the hint for this round only */ }
      }
      const anchor = (await block(head, false)).hash;                                  // 1 anchor
      if ((await count(head)) <= N) return { pending: true };                         // 2 "count(H) <= N" = nonce N not consumed yet
      let hi = head;
      let lo = Math.min(head, rec.fromBlock ?? Math.max(0, head - this.scanBack));    // 3 lower end, capped at scanBack when the send block is unknown
      let step = 64, widened = 0;
      while ((await count(lo)) > N) {                                                  // consumed already at lo: the answer is further back
        if (lo === 0 || widened++ >= 12) bad('count(lo) > N, cannot widen');
        hi = lo; lo = Math.max(0, lo - step); step *= 2;                              // (count(old lo) > N, so old lo is a valid hi)
      }
      while (hi - lo > 1) {                                                            // 4 invariant: count(lo) <= N < count(hi)
        const mid = lo + Math.floor((hi - lo) / 2);
        if ((await count(mid)) > N) hi = mid; else lo = mid;
      }
      const b = await block(hi, true);                                                 // 5 evidence
      const t = mineOf(b);
      if (!t) bad('tx missing in block ' + hi);
      const th = hash32(t.hash, 'tx hash');
      if (ours(th)) {
        if ((await block(head, false)).hash !== anchor) bad('head reorged');          // canonical re-check
        if ((await block(hi, false)).hash !== b.hash) bad('block ' + hi + ' reorged');
        return { own: hi, hash: th, blockHash: b.hash };
      }
      const pr = await prove(head, anchor, hi, b.hash);                                // 6 ancestry (a competitor needs it)
      if (pr.unknown) return pr;
      if ((await block(pr.anchorHeight, false)).hash !== pr.anchorHash) bad('head reorged');   // 7 re-check after the walk
      if ((await block(hi, false)).hash !== b.hash) bad('block ' + hi + ' reorged');
      const again = await this.provider.send('eth_getBlockByHash', [b.hash, false]);
      if (!again || typeof again !== 'object' || String(again.hash).toLowerCase() !== b.hash || height(again.number) !== hi) bad('block ' + hi + ' reorged');
      clearWalk();
      return { competitor: th, block: hi, head: pr.anchorHeight };
    };
    let ev;
    try { ev = await found(); } catch (e) { ev = { unknown: e?.scanUnknown || 'read failed' }; }
    if (ev.own !== undefined && ev.blockHash) { rec.ownBlock = ev.own; rec.ownBlockHash = ev.blockHash; dirty = true; }
    else if (hintStale && !ev.unknown && ev.own === undefined && rec.ownBlock !== undefined && rec.ownBlock !== null) { delete rec.ownBlock; delete rec.ownBlockHash; dirty = true; }
    if (ev.pending || ev.own !== undefined) clearWalk();                               // no competitor candidate any more: the saved walk is moot
    if (dirty) ledger.upsert(rec);
    return ev;
  }

  /**
   * Wait for the receipt of rec. Timeout = UNKNOWN: reconcile (rebroadcast identical bytes, then replace), finally throw tx_unknown (record stays).
   * DROPPED (Codex r31 b / r33) only on EVIDENCE: a different transaction with our (sender, nonce) found in a canonical block that has
   * dropConfirmBlocks confirmations. Absence of a receipt is never evidence (index lag, RPC failure): the record stays UNKNOWN.
   */
  async settle(signer, ledger, lease, rec) {
    let consumed = false;
    for (let round = 0; ; round++) {
      const deadline = this.now() + this.receiptTimeoutMs;
      while (this.now() < deadline) {
        lease.refresh();
        const hit = await this.receiptOf(rec);
        if (hit && !hit.unknown) {
          this.fault('afterReceipt', rec);
          return this.markMined(ledger, rec, hit);
        }
        if (hit === null) {                                  // clean absence: is the nonce consumed? by what?
          const latestNonce = await this.provider.send('eth_getTransactionCount', [signer.address, 'latest']).then((x) => Number(BigInt(x))).catch(() => -1);
          if (latestNonce > rec.nonce) {
            consumed = true;
            const head = await this.provider.getBlockNumber().catch(() => null);
            if (head !== null) {
              const ev = await this.scanNonce(signer, ledger, rec, head);                     // {own}: ours is mined, keep polling its receipt
              if (ev?.competitor) {
                if ((ev.head ?? head) - ev.block >= this.dropConfirmBlocks) {   // depth from the walk anchor; {unknown:'walking'} etc. fall through: keep polling, rec.unknown untouched
                  rec.state = 'dropped'; rec.competitor = { hash: ev.competitor, block: ev.block }; delete rec.unknown; ledger.upsert(rec);
                  throw this.err('tx_failed', `The transaction was replaced by another one with the same nonce (${ev.competitor}).`);
                }
              }
            }
          }
        }
        await sleep(this.pollMs);
      }
      // ---- timeout: UNKNOWN. reconcile (never re-send or replace a nonce that is already consumed).
      rec.rounds = round + 1; ledger.upsert(rec);
      if (round >= this.rebroadcastRounds) throw this.unknownErr(signer, ledger, rec);
      if (consumed) continue;                                // never re-send or replace a nonce that is already consumed
      const inPool = await this.provider.getTransaction(rec.hashes[rec.hashes.length - 1]).catch(() => null);
      if (!inPool) { lease.assertHeld(); await this.provider.send('eth_sendRawTransaction', [rec.raws[rec.raws.length - 1]]).catch(() => {}); }   // identical bytes
      else if (round === this.rebroadcastRounds - 1) await this.replace(ledger, rec, signer, lease);                                          // last try: same nonce, higher fee
    }
  }
}

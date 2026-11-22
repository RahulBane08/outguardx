// Signer queue + durable transaction manager.
// Rules (Codex r30 Q5): every transaction is SIGNED and PERSISTED (raw bytes, hash, nonce, args) BEFORE it is sent. A timeout is an UNKNOWN
// status, not a failure: the next call finds the record and reconciles it (receipt / mempool / rebroadcast the identical bytes / explicitly
// replace the same nonce) instead of sending a second transaction. One queue per signer (promise chain) and one lease per signer across tabs.
import { Transaction } from 'ethers';
import { GameError, MESSAGES, isNetworkError, isRejected } from './errors.js';
import { TxLedger, Lease } from './store.js';

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const bump = (v, pct) => (v * BigInt(100 + pct) + 99n) / 100n;

export class CrashError extends Error { constructor(point) { super('simulated crash at ' + point); this.crash = true; this.point = point; } }

export class TxManager {
  /**
   * @param o {provider, chainId, kernel, storage, GameError, owner, leaseTtlMs, pollMs, receiptTimeoutMs, rebroadcastRounds, replaceBumpPct,
   *           tipWei, gasPriceBps, faults, now}
   */
  constructor(o) {
    Object.assign(this, { pollMs: 400, receiptTimeoutMs: 90_000, rebroadcastRounds: 2, replaceBumpPct: 30, tipWei: 1_000_000n, gasPriceBps: 12000,
      leaseTtlMs: 120_000, dropConfirmBlocks: 3, faults: {}, now: () => Date.now() }, o);
    // Web Locks (browser): real cross-tab mutual exclusion. Injected for tests; null in node.
    this.locks = o.locks !== undefined ? o.locks : (globalThis.navigator?.locks ?? null);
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
      if (!this.locks) return body();
      return this.locks.request(`ogx:${this.chainId}:${this.kernel.toLowerCase()}:${addr}`, { mode: 'exclusive', ifAvailable: true }, (lock) => {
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
    return {
      signer, ledger, lease,
      send: (spec) => m.sendNoWaitIn(signer, ledger, lease, spec).then((rec) => m.settle(signer, ledger, lease, rec)),
      sendNoWait: (spec) => m.sendNoWaitIn(signer, ledger, lease, spec),
      settle: (rec) => m.settle(signer, ledger, lease, rec),
      resume: () => m.resumeAll(signer, ledger, lease),
    };
  }

  async fees() {
    const gp = BigInt(await this.provider.send('eth_gasPrice', []));
    const maxFee = (gp * BigInt(this.gasPriceBps)) / 10000n;
    const tip = this.tipWei < maxFee ? this.tipWei : maxFee;
    return { maxFeePerGas: maxFee, maxPriorityFeePerGas: tip };
  }

  async balanceOf(addr) { return BigInt(await this.provider.send('eth_getBalance', [addr, 'latest'])); }

  /** Rebroadcast every unresolved record in nonce order (their raw bytes are already persisted). Does not wait. */
  async resumeAll(signer, ledger, lease) {
    for (const rec of ledger.unresolved()) await this.broadcast(ledger, rec, signer, lease);
  }

  /** spec: {key, kind, to, data, gasLimit, value?, runId, turn, guard?, args, needWei?} -> persisted+broadcast record (not yet confirmed) */
  async sendNoWaitIn(signer, ledger, lease, spec) {
    lease.refresh();
    const prior = ledger.byKey(spec.key);
    if (prior && (prior.state === 'signed' || prior.state === 'sent')) { await this.broadcast(ledger, prior, signer, lease); return prior; }
    if (prior && prior.state === 'mined' && prior.receipt.status === 1) return prior;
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
    const txReq = { type: 2, chainId: this.chainId, nonce, to: spec.to, data: spec.data, value: BigInt(spec.value || 0), gasLimit: BigInt(spec.gasLimit), ...fees };
    let raw;
    lease.assertHeld();                                   // fenced: a tab that lost the lease never signs
    try { raw = await signer.wallet.signTransaction(txReq); } catch (e) { throw this.mapSendError(e); }
    const hash = Transaction.from(raw).hash;
    const rec = {
      seq: ledger.nextSeq(), key: spec.key, kind: spec.kind, signer: signer.address, nonce, hash, hashes: [hash], raws: [raw], to: spec.to,
      gasLimit: String(spec.gasLimit), maxFee: String(fees.maxFeePerGas), maxPriority: String(fees.maxPriorityFeePerGas), value: String(spec.value || 0), data: spec.data,
      runId: spec.runId ?? null, turn: spec.turn ?? null, guard: spec.guard ?? null,
      domain: { chainId: this.chainId, kernel: this.kernel, editionId: spec.editionId ?? null }, args: spec.args || {},
      state: 'signed', attempts: (prior?.attempts || 0) + 1, createdAt: this.now(), rounds: 0,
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
    if (lease) lease.assertHeld();
    const maxFee = bump(BigInt(rec.maxFee), this.replaceBumpPct);
    const tip = bump(BigInt(rec.maxPriority), this.replaceBumpPct);
    const raw = await sg.wallet.signTransaction({ type: 2, chainId: this.chainId, nonce: rec.nonce, to: rec.to, data: rec.data, value: BigInt(rec.value),
      gasLimit: BigInt(rec.gasLimit), maxFeePerGas: maxFee, maxPriorityFeePerGas: tip < maxFee ? tip : maxFee });
    const hash = Transaction.from(raw).hash;
    rec.hashes.push(hash); rec.raws.push(raw); rec.maxFee = String(maxFee); rec.maxPriority = String(tip); rec.state = 'signed';
    ledger.upsert(rec);                                   // persisted before the replacement goes out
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
    rec.state = 'mined'; rec.hash = hit.hash; delete rec.unknown;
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
   * Wait for the receipt of rec. Timeout = UNKNOWN: reconcile (rebroadcast identical bytes, then replace), finally throw tx_unknown (record stays).
   * DROPPED (Codex r31 b) only on evidence: the nonce is consumed on chain AND every receipt call for every hash of the record SUCCEEDED with
   * "no receipt" for dropConfirmBlocks blocks after the nonce was first seen consumed. An RPC failure is never evidence (stays UNKNOWN).
   */
  async settle(signer, ledger, lease, rec) {
    let consumedAt = null;
    for (let round = 0; ; round++) {
      const deadline = this.now() + this.receiptTimeoutMs;
      while (this.now() < deadline) {
        lease.refresh();
        const hit = await this.receiptOf(rec);
        if (hit && !hit.unknown) {
          this.fault('afterReceipt', rec);
          return this.markMined(ledger, rec, hit);
        }
        if (hit === null) {                                  // clean absence: is the nonce consumed by something else?
          const latestNonce = await this.provider.send('eth_getTransactionCount', [signer.address, 'latest']).then((x) => Number(BigInt(x))).catch(() => -1);
          if (latestNonce > rec.nonce) {
            const blk = await this.provider.getBlockNumber().catch(() => null);
            if (blk !== null) {
              if (consumedAt === null) consumedAt = blk;
              else if (blk - consumedAt >= this.dropConfirmBlocks) {
                const again = await this.receiptOf(rec);
                if (again && !again.unknown) return this.markMined(ledger, rec, again);
                if (again === null) {
                  rec.state = 'dropped'; delete rec.unknown; ledger.upsert(rec);
                  throw this.err('tx_failed', 'The transaction was replaced by another one with the same nonce.');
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
      if (consumedAt !== null) continue;
      const inPool = await this.provider.getTransaction(rec.hashes[rec.hashes.length - 1]).catch(() => null);
      if (!inPool) { lease.assertHeld(); await this.provider.send('eth_sendRawTransaction', [rec.raws[rec.raws.length - 1]]).catch(() => {}); }   // identical bytes
      else if (round === this.rebroadcastRounds - 1) await this.replace(ledger, rec, signer, lease);                                          // last try: same nonce, higher fee
    }
  }
}

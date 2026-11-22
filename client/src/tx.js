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
      leaseTtlMs: 120_000, faults: {}, now: () => Date.now() }, o);
    this.GE = o.GameError || GameError;
    this.queues = new Map();
    this.dead = false;
  }
  err(code, message, retry) { return new this.GE(code, message || MESSAGES[code] || code, retry); }
  fault(point, rec) { const f = this.faults[point]; if (f) { const r = f(rec); if (r === 'crash') { this.dead = true; throw new CrashError(point); } } }

  ledger(signerAddr) { return new TxLedger(this.storage, this.chainId, this.kernel, signerAddr); }

  /** Run fn(ctx) exclusively for one signer: in-process promise queue + cross-tab lease. */
  withSigner(signer, fn) {
    const addr = signer.address.toLowerCase();
    const prev = this.queues.get(addr) || Promise.resolve();
    const run = prev.catch(() => {}).then(async () => {
      if (this.dead) throw this.err('busy_tab', 'adapter instance halted');
      const lease = new Lease(this.storage, `${this.chainId}:${addr}`, this.owner, this.leaseTtlMs, this.now);
      if (!lease.tryAcquire()) throw this.err('busy_tab');
      let crashed = false;
      try { return await fn(this.ctx(signer, lease)); } catch (e) { if (e && e.crash) crashed = true; throw e; } finally { if (!crashed) lease.release(); }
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
    for (const rec of ledger.unresolved()) await this.broadcast(ledger, rec, signer);
  }

  /** spec: {key, kind, to, data, gasLimit, value?, runId, turn, guard?, args, needWei?} -> persisted+broadcast record (not yet confirmed) */
  async sendNoWaitIn(signer, ledger, lease, spec) {
    lease.refresh();
    const prior = ledger.byKey(spec.key);
    if (prior && (prior.state === 'signed' || prior.state === 'sent')) { await this.broadcast(ledger, prior, signer); return prior; }
    if (prior && prior.state === 'mined' && prior.receipt.status === 1) return prior;
    // earlier unresolved records go out first (their nonces are below ours)
    for (const rec of ledger.unresolved()) await this.broadcast(ledger, rec, signer);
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
    await this.broadcast(ledger, rec, signer);
    return rec;
  }

  mapSendError(e) {
    if (e instanceof this.GE || e?.crash) return e;
    if (isRejected(e)) return this.err('user_rejected');
    if (/insufficient funds/i.test(String(e?.message))) return this.err('no_funds');
    return this.err('network');
  }

  async broadcast(ledger, rec, signer) {
    this.fault('beforeSend', rec);
    const raw = rec.raws[rec.raws.length - 1];
    try {
      await this.provider.send('eth_sendRawTransaction', [raw]);
    } catch (e) {
      const msg = String(e?.message || '') + ' ' + String(e?.info?.error?.message || '') + String(e?.error?.message || '');
      if (/already known|known transaction|already imported|AlreadyKnown/i.test(msg)) { /* identical bytes are already in the pool: fine */ }
      else if (/nonce too low|NonceTooLow/i.test(msg)) {
        // the nonce is consumed: either our own tx (mined already) or something else took it. settle() decides by receipt.
      } else if (/underpriced|replacement/i.test(msg)) {
        await this.replace(ledger, rec, signer);
        return;
      } else if (/insufficient funds/i.test(msg)) { throw this.err('no_funds'); }
      else throw this.mapSendError(e);
    }
    if (rec.state === 'signed') { rec.state = 'sent'; ledger.upsert(rec); }
    this.fault('afterSend', rec);
  }

  /** Explicitly replace the SAME nonce with a higher fee (the old hash stays in rec.hashes: either one may be the one that lands). */
  async replace(ledger, rec, signer) {
    const sg = signer;
    if (!sg) throw this.err('tx_unknown');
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

  async receiptOf(rec) {
    for (const h of [...rec.hashes].reverse()) {
      const r = await this.provider.getTransactionReceipt(h).catch(() => null);
      if (r) return { r, hash: h };
    }
    return null;
  }

  /** Wait for the receipt of rec. Timeout = UNKNOWN: reconcile (rebroadcast identical bytes, then replace), finally throw tx_unknown (record stays). */
  async settle(signer, ledger, lease, rec) {
    for (let round = 0; ; round++) {
      const deadline = this.now() + this.receiptTimeoutMs;
      while (this.now() < deadline) {
        lease.refresh();
        let hit;
        try { hit = await this.receiptOf(rec); } catch (e) { throw this.mapSendError(e); }
        if (hit) {
          this.fault('afterReceipt', rec);
          rec.state = 'mined'; rec.hash = hit.hash;
          rec.receipt = { blockNumber: Number(hit.r.blockNumber), status: Number(hit.r.status), gasUsed: String(hit.r.gasUsed), index: hit.r.index };
          ledger.upsert(rec);
          return rec;
        }
        const latestNonce = Number(await this.provider.send('eth_getTransactionCount', [signer.address, 'latest']).then(BigInt).catch(() => -1n));
        if (latestNonce > rec.nonce) {                       // nonce consumed but none of our hashes has a receipt (yet): give the index one more poll
          const again = await this.receiptOf(rec).catch(() => null);
          if (!again) { rec.state = 'dropped'; ledger.upsert(rec); throw this.err('tx_failed', 'The transaction was replaced by another one with the same nonce.'); }
          continue;
        }
        await sleep(this.pollMs);
      }
      // ---- timeout: UNKNOWN. reconcile.
      rec.rounds = round + 1; ledger.upsert(rec);
      const inPool = await this.provider.getTransaction(rec.hashes[rec.hashes.length - 1]).catch(() => null);
      if (round >= this.rebroadcastRounds) {
        throw this.err('tx_unknown', MESSAGES.tx_unknown, () => this.settle(signer, ledger, lease, rec));
      }
      if (!inPool) await this.provider.send('eth_sendRawTransaction', [rec.raws[rec.raws.length - 1]]).catch(() => {});   // identical bytes
      else if (round === this.rebroadcastRounds - 1) await this.replace(ledger, rec, signer);                              // last try: same nonce, higher fee
    }
  }
}

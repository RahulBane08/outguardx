// Pluggable storage (localStorage-compatible: getItem/setItem/removeItem) + the durable tx ledger + the one-queue-per-signer lease.
export function memoryStorage() {
  const m = new Map();
  return {
    getItem: (k) => (m.has(k) ? m.get(k) : null),
    setItem: (k, v) => void m.set(k, String(v)),
    removeItem: (k) => void m.delete(k),
    _dump: () => new Map(m),
    processLocal: true,          // lives in this JS process only (single-threaded: a synchronous read+write is atomic)
  };
}

const MAX_RESOLVED = 60; // keep this many finished records per signer (receipts are re-readable from chain, this is just the audit trail)

/** Durable ledger of every transaction this client signed. One JSON blob per (chain, kernel, signer): read-modify-write under the signer lease. */
export class TxLedger {
  constructor(storage, chainId, kernel, signer) {
    this.storage = storage;
    this.key = `ogx:txs:${chainId}:${kernel.toLowerCase()}:${signer.toLowerCase()}`;
  }
  load() {
    try {
      const raw = this.storage.getItem(this.key);
      return raw ? JSON.parse(raw) : [];
    } catch { return []; }
  }
  save(list) {
    const open = list.filter((r) => r.state === 'signed' || r.state === 'sent');
    const done = list.filter((r) => !(r.state === 'signed' || r.state === 'sent')).slice(-MAX_RESOLVED);
    const out = [...done, ...open].sort((a, b) => a.seq - b.seq);
    this.storage.setItem(this.key, JSON.stringify(out));
    return out;
  }
  byKey(key) {
    const l = this.load();
    for (let i = l.length - 1; i >= 0; i--) if (l[i].key === key) return l[i];
    return null;
  }
  unresolved() { return this.load().filter((r) => r.state === 'signed' || r.state === 'sent').sort((a, b) => a.nonce - b.nonce); }
  upsert(rec) {
    if (this.fence) this.fence();                         // Codex r33: a tab that lost the signer lease never writes the ledger
    const l = this.load();
    const i = l.findIndex((r) => r.seq === rec.seq);
    if (i >= 0) l[i] = rec; else l.push(rec);
    this.save(l);
  }
  bySeq(seq) { return this.load().find((r) => r.seq === seq) || null; }
  nextSeq() { const l = this.load(); return l.length ? Math.max(...l.map((r) => r.seq)) + 1 : 1; }
}

/**
 * Lease in storage: one queue per signer across tabs sharing the storage. Expires after ttlMs without a refresh (a dead tab).
 * FENCED (Codex r31 a): every acquire writes a fresh token and re-reads it; refresh/assertHeld/release act only while (owner, token) still
 * match and the lease has not expired, so a stalled tab can never reclaim a successor's lease. localStorage read/write is not atomic across
 * tabs: the TxManager also takes a Web Lock when the browser has one, and calls assertHeld() right before every sign and every send.
 */
let tokenCounter = 0;
export class Lease {
  constructor(storage, name, owner, ttlMs, now = () => Date.now(), GE = null) {
    this.storage = storage; this.key = `ogx:lock:${name}`; this.owner = owner; this.ttl = ttlMs; this.now = now; this.held = false; this.token = null; this.GE = GE;
  }
  _read() { try { const r = this.storage.getItem(this.key); return r ? JSON.parse(r) : null; } catch { return null; } }
  // ours = same owner AND same token. Expiry is NOT checked here: an expired lease nobody took is still ours (a successor always writes a new
  // owner/token, and that is what fences us). Expiry only decides whether ANOTHER tab may take it (tryAcquire).
  _mine(cur) { return !!cur && cur.owner === this.owner && cur.token === this.token; }
  _lost() {
    this.held = false;
    const msg = 'Another tab is already playing with this session key.';
    if (this.GE) return new this.GE('busy_tab', msg);
    return Object.assign(new Error(msg), { code: 'busy_tab' });
  }
  tryAcquire() {
    const cur = this._read();
    if (cur && cur.owner !== this.owner && cur.until > this.now()) return false;
    const token = `${this.owner}:${this.now()}:${++tokenCounter}:${Math.random().toString(36).slice(2)}`;
    this.storage.setItem(this.key, JSON.stringify({ owner: this.owner, token, until: this.now() + this.ttl }));
    this.token = token;
    if (!this._mine(this._read())) { this.held = false; return false; }     // write-then-verify: someone else wrote in between
    this.held = true;
    return true;
  }
  /** throws busy_tab unless this instance still owns the lease (owner + token) */
  assertHeld() { if (!this.held || !this._mine(this._read())) throw this._lost(); }
  refresh() {
    this.assertHeld();
    this.storage.setItem(this.key, JSON.stringify({ owner: this.owner, token: this.token, until: this.now() + this.ttl }));
  }
  release() {
    const cur = this._read();
    if (cur && cur.owner === this.owner && cur.token === this.token) this.storage.removeItem(this.key);
    this.held = false;
  }
}

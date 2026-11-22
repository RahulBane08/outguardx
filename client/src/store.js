// Pluggable storage (localStorage-compatible: getItem/setItem/removeItem) + the durable tx ledger + the one-queue-per-signer lease.
export function memoryStorage() {
  const m = new Map();
  return {
    getItem: (k) => (m.has(k) ? m.get(k) : null),
    setItem: (k, v) => void m.set(k, String(v)),
    removeItem: (k) => void m.delete(k),
    _dump: () => new Map(m),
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
    const l = this.load();
    const i = l.findIndex((r) => r.seq === rec.seq);
    if (i >= 0) l[i] = rec; else l.push(rec);
    this.save(l);
  }
  nextSeq() { const l = this.load(); return l.length ? Math.max(...l.map((r) => r.seq)) + 1 : 1; }
}

/** Lease in storage: one queue per signer across tabs sharing the storage. Expires after ttlMs without a refresh (a dead tab). */
export class Lease {
  constructor(storage, name, owner, ttlMs, now = () => Date.now()) {
    this.storage = storage; this.key = `ogx:lock:${name}`; this.owner = owner; this.ttl = ttlMs; this.now = now; this.held = false;
  }
  _read() { try { const r = this.storage.getItem(this.key); return r ? JSON.parse(r) : null; } catch { return null; } }
  tryAcquire() {
    const cur = this._read();
    if (cur && cur.owner !== this.owner && cur.until > this.now()) return false;
    this.storage.setItem(this.key, JSON.stringify({ owner: this.owner, until: this.now() + this.ttl }));
    this.held = true;
    return true;
  }
  refresh() { if (this.held) this.storage.setItem(this.key, JSON.stringify({ owner: this.owner, until: this.now() + this.ttl })); }
  release() {
    const cur = this._read();
    if (cur && cur.owner === this.owner) this.storage.removeItem(this.key);
    this.held = false;
  }
}

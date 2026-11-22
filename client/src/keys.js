// Session-key list for wallet mode (design v3 V3 + X2).
//   ogx:sks:<chain>:<player> = JSON list of {address, pk, createdAt, boundRunId?}. Keys are NEVER overwritten; funded keys stay until swept.
//   Creation / migration run under the Web Lock ogx:<chain>:<player>:key and every write is read back before the key is handed out: if the
//   browser cannot keep a key durably the wallet mode refuses (storage_unavailable) BEFORE any prompt that could fund it.
import { Wallet } from 'ethers';
import { browserLike } from './tx.js';

export function createKeyStore({ storage, chainId, player, locks, browser, singleProcess = false, E, now = () => Date.now() }) {
  const pl = String(player).toLowerCase();
  const listKey = `ogx:sks:${chainId}:${pl}`;
  const legacyKey = `ogx:sk:${chainId}:${pl}`;
  const isBrowser = browser !== undefined ? browser : browserLike();
  const lc = (a) => String(a).toLowerCase();
  const fail = (why) => E('storage_unavailable', `Wallet mode needs durable storage for the session key (${why}). Nothing was sent.`);

  function read() {
    let raw;
    try { raw = storage.getItem(listKey); } catch { throw fail('read failed'); }
    if (raw === null || raw === undefined) return [];
    try {
      const v = JSON.parse(raw);
      // "the stored value is not a list" -> refuse (never overwrite something we cannot read)
      if (!Array.isArray(v)) throw new Error('not a list');
      return v;
    } catch { throw fail('the stored key list is unreadable'); }
  }
  /** write then read back: only a list that comes back byte-identical counts as written */
  function writeVerified(list) {
    const s = JSON.stringify(list);
    try { storage.setItem(listKey, s); } catch { throw fail('write failed'); }
    let back; try { back = storage.getItem(listKey); } catch { back = null; }
    // "what we read back is not what we wrote" -> the key is not durable
    if (back !== s) throw fail('the write did not stick');
    return list;
  }
  async function locked(fn) {
    if (!locks) {
      // "no Web Locks and (a browser, or storage another process can touch)" -> two tabs could both create a key: refuse
      if (isBrowser || !(storage.processLocal || singleProcess)) throw fail('no Web Locks: two tabs could create two keys');
      return fn();
    }
    return locks.request(`ogx:${chainId}:${pl}:key`, { mode: 'exclusive' }, () => fn());
  }
  function migrate(list) {
    let legacy = null;
    try { legacy = storage.getItem(legacyKey); } catch { legacy = null; }
    if (!legacy) return false;
    let w; try { w = new Wallet(legacy); } catch { return false; }
    // "the old key's address is not in the list yet" -> import it (same pk); the old item stays for rollback
    if (list.some((e) => lc(e.address) === lc(w.address))) return false;
    list.push({ address: w.address, pk: legacy, createdAt: now(), migrated: true });
    return true;
  }
  const newEntry = () => { const w = Wallet.createRandom(); return { address: w.address, pk: w.privateKey, createdAt: now() }; };

  return {
    storage, listKey,
    list: () => read(),
    /** durable list: migrate ogx:sk:*, create one key if there is none; returns the list */
    async ensure() {
      return locked(async () => {
        const list = read();
        const changed = migrate(list);
        // "the list is empty" -> create the first key
        if (!list.length) { list.push(newEntry()); return writeVerified(list); }
        return changed ? writeVerified(list) : list;
      });
    },
    /** add one more key (an extra, unbound one); returns the entry */
    async addKey() {
      return locked(async () => { const list = read(); const e = newEntry(); list.push(e); writeVerified(list); return e; });
    },
    /** the key to use now: the one bound on chain to the active run (boundAddr) if we hold it, else the newest key; null when there is none */
    current(boundAddr) {
      const list = read();
      if (!list.length) return null;
      // "the on-chain key of the active run is one of ours" -> that one, not the newest
      if (boundAddr) { const hit = list.find((e) => lc(e.address) === lc(boundAddr)); if (hit) return hit; }
      return list[list.length - 1];
    },
    async bind(address, runId) {
      return locked(async () => {
        const list = read();
        const e = list.find((x) => lc(x.address) === lc(address));
        if (!e) return null;
        e.boundRunId = runId;
        writeVerified(list);
        return e;
      });
    },
  };
}

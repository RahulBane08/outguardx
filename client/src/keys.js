// Session-key list for wallet mode (design v3 V3 + X2).
//   ogx:sks:<chain>:<player> = JSON list of {address, pk, createdAt, boundRunId?}. Keys are NEVER overwritten; funded keys stay until swept.
//   Derived keys (scope s35, option A): {address, pk, saltSecret, check, createdAt, derived: true, keyVersion}. No random key is ever created:
//   a key that is not derived is LEGACY (finish its bound run, sweep only). ogx:dk:<chain>:<player>:v<ver> = the address a passed gate derived.
//   Creation / migration run under the Web Lock ogx:<chain>:<player>:key and every write is read back before the key is handed out: if the
//   browser cannot keep a key durably the wallet mode refuses (storage_unavailable) BEFORE any prompt that could fund it.
import { Wallet } from 'ethers';
import { browserLike } from './tx.js';
import { checkOf, KEY_VERSION } from './derive.js';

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
  const anchorKey = (v) => `ogx:dk:${chainId}:${pl}:v${v}`;
  /** a derived entry counts only if its pk gives its address AND its check matches (else it is ignored, never deleted: it may hold OKB) */
  function validDerived(e, v = KEY_VERSION) {
    if (!e || e.derived !== true || e.keyVersion !== v) return false;
    try { return lc(new Wallet(e.pk).address) === lc(e.address) && e.check === checkOf({ pk: e.pk, saltSecret: e.saltSecret, player: pl, keyVersion: v }); } catch { return false; }
  }
  const readAnchor = (v) => { try { return storage.getItem(anchorKey(v)) || null; } catch { return null; } };
  // "a local anchor exists and names another address" -> no entry counts (the gate re-runs and refuses with key_mismatch; Codex 4ee73199 F1)
  const derivedOf = (list, v = KEY_VERSION) => {
    const e = list.find((x) => validDerived(x, v));
    const a = readAnchor(v);
    return e && (!a || lc(a) === lc(e.address)) ? e : null;
  };

  return {
    storage, listKey,
    list: () => read(),
    /** durable list: migrate ogx:sk:* (a legacy key). Never creates a key: the only new key is a derived one (putDerived). */
    async ensure() {
      return locked(async () => {
        const list = read();
        return migrate(list) ? writeVerified(list) : list;
      });
    },
    /** the key to use now: the one bound on chain to the active run (boundAddr) if we hold it, else the valid derived key; null otherwise.
     *  A legacy key is never picked for a new run. */
    current(boundAddr) {
      const list = read();
      // "the on-chain key of the active run is one of ours" -> that one (derived or legacy), until the run ends
      if (boundAddr) { const hit = list.find((e) => lc(e.address) === lc(boundAddr)); if (hit) return hit; }
      return derivedOf(list);
    },
    /** the validated derived entry of this version, or null (a cache miss: the gate must run) */
    derived: (v = KEY_VERSION) => derivedOf(read(), v),
    /** true only for a VALID derived entry with this address (funding / start / claim targets) */
    isDerived(address, v = KEY_VERSION) { const e = derivedOf(read(), v); return !!e && lc(e.address) === lc(address); },
    /** the address a passed gate derived on this device (the local anchor), or null */
    anchor: (v = KEY_VERSION) => readAnchor(v),
    /** store a key that PASSED the gate: the entry (an entry with the same address is refreshed: same address = same pk, nothing is lost) and the anchor */
    async putDerived(d) {
      return locked(async () => {
        const v = d.keyVersion;
        const e = { address: d.address, pk: d.pk, saltSecret: d.saltSecret, check: d.check, createdAt: now(), derived: true, keyVersion: v };
        // "the entry would not validate" -> never store it (a caller bug, not a wallet problem)
        if (!validDerived(e, v)) throw fail('the derived key did not validate');
        const list = read();
        const i = list.findIndex((x) => lc(x.address) === lc(e.address));
        if (i >= 0) list[i] = { ...list[i], ...e, createdAt: list[i].createdAt ?? e.createdAt }; else list.push(e);
        writeVerified(list);
        try { storage.setItem(anchorKey(v), e.address); } catch { throw fail('anchor write failed'); }
        if (readAnchor(v) !== e.address) throw fail('the anchor write did not stick');
        return derivedOf(read(), v);
      });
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

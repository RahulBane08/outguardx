// Shared RPC rate limiter (pure, no ethers). Measured public X Layer RPC: 7 req/s per IP, so we stay at <= 6 req/s COMBINED over every tab.
//  - memoryCoordinator: sliding window (no more than `rate` calls in ANY windowMs span; stricter than a token bucket, which allows a burst of
//    rate + rate*seconds). Node, tests, and the fallback when a browser has no Web Locks / BroadcastChannel.
//  - storeCoordinator (tabs with localStorage): the window lives in localStorage, read-decide-written under a Web Lock (navigator.locks): exact.
//  - browserCoordinator (workers, no localStorage): the same window, every tab takes the Web Lock and announces its slot on a BroadcastChannel;
//    each tab adds the others' announcements. BEST EFFORT: delivery is not ordered against lock hand-over (holdMs narrows the race).
//  - createLimiter: run(fn, cost) = wait for a slot, call fn, and retry with jittered exponential backoff when the server says "slow down"
//    (HTTP 429, JSON-RPC -32014 / -32005). Bounded: after maxAttempts the last error is thrown.
export const MAX_RPS = 6;
export const RATE_LIMIT_CODES = [-32014, -32005];

/** true for an HTTP 429 or a JSON-RPC rate-limit code, wherever ethers / the wrapper hid it */
export function isRateLimited(e) {
  if (!e) return false;
  const codes = [e.rpcCode, e.code, e.error?.code, e.info?.error?.code];
  if (codes.some((x) => typeof x === 'number' && RATE_LIMIT_CODES.includes(x))) return true;
  const http = [e.status, e.statusCode, e.response?.statusCode, e.info?.response?.statusCode];
  if (http.some((x) => x === 429)) return true;
  return /^429\b/.test(String(e.info?.responseStatus || ''));
}

export function memoryCoordinator({ rate = MAX_RPS, windowMs = 1000, now = () => Date.now() } = {}) {
  let stamps = [];
  return {
    /** 0 = slot taken (recorded); >0 = ms to wait before asking again (nothing recorded). A batch of n counts n. */
    reserve(cost = 1) {
      const n = Math.min(Math.max(1, cost | 0), rate);
      const t = now();
      stamps = stamps.filter((s) => t - s < windowMs).sort((a, b) => a - b);        // a stamp counts while it is younger than windowMs
      if (stamps.length + n <= rate) { for (let i = 0; i < n; i++) stamps.push(t); return 0; }
      const k = stamps.length + n - rate;                                           // this many of the oldest stamps must expire first
      return Math.max(1, stamps[k - 1] + windowMs - t);
    },
    /** stamps announced by another tab */
    add(list) { stamps.push(...list); },
    stamps: () => stamps.slice(),
  };
}

/** Exact cross-tab limiter: the window lives in a SYNCHRONOUS shared store (localStorage) and is read-decide-written inside a Web Lock, so no
 *  message timing is involved. store = { get(): string|null, set(string) }. A store failure falls back to this tab's own memory window. */
export function storeCoordinator({ locks, store, rate = MAX_RPS, windowMs = 1000, now = () => Date.now(), name = 'ogx:rpc' }) {
  const fallback = memoryCoordinator({ rate, windowMs, now });
  return {
    reserve(cost = 1) {
      return locks.request(name + ':lock', async () => {
        let list;
        try { list = JSON.parse(store.get() || '[]'); if (!Array.isArray(list)) list = []; } catch { return fallback.reserve(cost); }
        const w = memoryCoordinator({ rate, windowMs, now });
        w.add(list.filter((x) => typeof x === 'number'));
        const wait = w.reserve(cost);
        if (wait === 0) { try { store.set(JSON.stringify(w.stamps().filter((x) => now() - x < windowMs))); } catch { /* the next reservation sees an older window */ } }
        return wait;
      });
    },
  };
}

export function browserCoordinator({ locks, channelFactory, rate = MAX_RPS, windowMs = 1000, now = () => Date.now(), sleep, holdMs = 5, name = 'ogx:rpc' }) {
  const local = memoryCoordinator({ rate, windowMs, now });
  const ch = channelFactory(name + ':ch');
  ch.onmessage = (m) => { if (Array.isArray(m?.data?.stamps)) local.add(m.data.stamps); };
  return {
    reserve(cost = 1) {
      return locks.request(name + ':lock', async () => {
        const w = local.reserve(cost);
        if (w === 0) {
          const n = Math.min(Math.max(1, cost | 0), rate);
          ch.postMessage({ stamps: Array(n).fill(now()) });
          await sleep(holdMs);               // keep the lock a moment so the announcement lands before the next tab reads its window
        }
        return w;
      });
    },
  };
}

/** the best coordinator this environment offers */
export function defaultCoordinator(opts = {}) {
  const nav = globalThis.navigator;
  let ls = null; try { ls = globalThis.localStorage || null; } catch { ls = null; }
  if (nav?.locks && ls) return storeCoordinator({ locks: nav.locks, store: { get: () => ls.getItem('ogx:rpc:window'), set: (v) => ls.setItem('ogx:rpc:window', v) }, ...opts });
  if (nav?.locks && typeof globalThis.BroadcastChannel === 'function') {
    return browserCoordinator({ locks: nav.locks, channelFactory: (n) => new globalThis.BroadcastChannel(n), sleep: (ms) => new Promise((r) => setTimeout(r, ms)), ...opts });
  }
  return memoryCoordinator(opts);
}

export function createLimiter({
  coordinator, rate = MAX_RPS, windowMs = 1000, now = () => Date.now(), sleep = (ms) => new Promise((r) => setTimeout(r, ms)), random = Math.random,
  maxAttempts = 4, baseMs = 400, capMs = 8000, isRetryable = isRateLimited,
} = {}) {
  const coord = coordinator || memoryCoordinator({ rate, windowMs, now });
  async function acquire(cost) {
    for (let w = await coord.reserve(cost); w > 0; w = await coord.reserve(cost)) await sleep(w);
  }
  /** wait after failed attempt number `attempt` (1-based): equal jitter in [exp/2, exp], exp = min(capMs, baseMs * 2^(attempt-1)) */
  const backoff = (attempt) => { const exp = Math.min(capMs, baseMs * 2 ** (attempt - 1)); return exp / 2 + random() * (exp / 2); };
  async function run(fn, cost = 1) {
    for (let attempt = 1; ; attempt++) {
      await acquire(cost);                                   // every attempt, retries included, spends a slot
      try { return await fn(); } catch (e) {
        if (!isRetryable(e) || attempt >= maxAttempts) throw e;      // give up when this was the last allowed attempt
        await sleep(backoff(attempt));
      }
    }
  }
  return { run, backoff, maxAttempts };
}

let shared = null;
/** one limiter per JS realm (tab/worker); tabs are tied together by the coordinator */
export function sharedLimiter() { return shared || (shared = createLimiter({ coordinator: defaultCoordinator() })); }

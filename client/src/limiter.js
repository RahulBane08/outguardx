// Shared RPC rate limiter (pure, no ethers). The game shares ONE window of PUBLIC_RPS (24) req/s COMBINED over every tab (see PUBLIC_RPS).
//  - memoryCoordinator: sliding window (no more than `rate` calls in ANY windowMs span; stricter than a token bucket, which allows a burst of
//    rate + rate*seconds). Node, tests, and the fallback when a browser has no Web Locks / BroadcastChannel.
//  - storeCoordinator (tabs with localStorage): the window lives in localStorage, read-decide-written under a Web Lock (navigator.locks): exact
//    while the store works; on any store failure the tab goes DEGRADED (3 req/s, best effort, 30 s) - see its comment.
//  - browserCoordinator (workers, no localStorage): the same window, every tab takes the Web Lock and announces its slot on a BroadcastChannel;
//    each tab adds the others' announcements. BEST EFFORT: delivery is not ordered against lock hand-over (holdMs narrows the race).
//  - createLimiter: run(fn, cost) = wait for a slot, call fn, and retry with jittered exponential backoff when the server says "slow down"
//    (HTTP 429, JSON-RPC -32014 / -32005). Bounded: after maxAttempts the last error is thrown.
export const MAX_RPS = 6;   // the limiter's DEFAULT window (unit tests pin the mechanism at 6) and the largest batch one call may carry
/** the rate the game's shared limiter actually runs at. Measured 1 Dec 2026 on mainnet: rpc.xlayer.tech and xlayerrpc.okx.com each answered
 *  40 parallel calls in < 0.5 s with 0 errors (OKX docs: 100 req/s per IP). 24/s keeps a 4x margin; a 429 / -32014 still backs off. Was 6 (an old 7/s reading). */
export const PUBLIC_RPS = 24;
/** the background lane (wallet resolution scans, receipt polls): at most 2 of the 6 req/s, and only while no foreground call is waiting */
export const BG_RPS = 2;   // the mechanism default the unit tests pin
/** the game's background lane: 8 of the 24 req/s. Wallet settlement walks back block by block (one read per block) from the settlement anchor to the
 *  tx; at 2/s an hours-old request took ~25 min to clear and blocked Start run / refund (playtest 1 Dec). */
export const PUBLIC_BG_RPS = 8;
const FG_YIELD_MS = 25;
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

export function memoryCoordinator({ rate = MAX_RPS, bgRate = BG_RPS, windowMs = 1000, now = () => Date.now() } = {}) {
  let entries = [];                                  // {t, b}: b = taken by the background lane
  const norm = (x) => (typeof x === 'number' ? { t: x, b: false } : { t: x.t, b: !!x.b });
  return {
    /** 0 = slot taken (recorded); >0 = ms to wait before asking again (nothing recorded). A batch of n counts n. lane 'bg' also obeys BG_RPS across everyone sharing this window. */
    reserve(cost = 1, lane = 'fg') {
      const n = Math.max(1, cost | 0);
      // "a batch bigger than this window's whole budget can never be admitted honestly" -> refuse it (Codex r51; the adapter sends 1-call requests)
      if (n > rate) throw new Error(`rpc batch of ${n} exceeds the ${rate} requests/s budget`);
      const t = now();
      entries = entries.filter((e) => t - e.t < windowMs).sort((x, y) => x.t - y.t);        // a stamp counts while it is younger than windowMs
      let wait = 0;
      if (entries.length + n > rate) wait = Math.max(1, entries[entries.length + n - rate - 1].t + windowMs - t);   // this many of the oldest must expire first
      if (lane === 'bg') {
        // "a background batch bigger than the lane's whole share" -> refuse it clearly (Codex 891e7195: it indexed below 0 and threw a TypeError)
        if (n > bgRate) throw new Error(`background batch of ${n} exceeds the ${bgRate} requests/s background budget`);
        const bgs = entries.filter((e) => e.b);
        // "the background lane already holds its share of this window (all tabs together)" -> wait for its oldest stamp to expire
        if (bgs.length + n > bgRate) wait = Math.max(wait, bgs[bgs.length + n - bgRate - 1].t + windowMs - t);
      }
      if (wait > 0) return wait;
      for (let i = 0; i < n; i++) entries.push({ t, b: lane === 'bg' });
      return 0;
    },
    /** stamps announced by another tab (numbers = foreground, {t, b:1} = background) */
    add(list) { entries.push(...list.map(norm)); },
    stamps: () => entries.map((e) => e.t),
    entries: () => entries.map((e) => (e.b ? { t: e.t, b: 1 } : e.t)),
  };
}

/** Exact cross-tab limiter: the window lives in a SYNCHRONOUS shared store (localStorage) and is read-decide-written inside a Web Lock, so no
 *  message timing is involved. store = { get(): string|null, set(string) }.
 *  DEGRADED MODE (Codex r44/r45 F1): ANY store read or write failure, or a missing store, puts THIS tab into degraded mode for degradeMs (30 s).
 *  It then uses its own memory window at floor(rate/2) = 3 req/s, SEEDED with this tab's recent reservations (including the reservation whose write
 *  just failed), so it cannot regrant at once. After degradeMs it tries the shared store again; one clean read + write leaves degraded mode.
 *  Degraded is a BEST-EFFORT AVAILABILITY policy, not a cap: one healthy tab (6/s) plus one degraded tab (3/s) can reach 9/s and pass the 7/s server
 *  cap. The 429 / -32014 backoff in createLimiter is the backstop. */
export function storeCoordinator({ locks, store, rate = MAX_RPS, bgRate = BG_RPS, windowMs = 1000, now = () => Date.now(), name = 'ogx:rpc', degradeMs = 30_000 }) {
  const degradedRate = Math.max(1, Math.floor(rate / 2));
  let degradedUntil = 0;                 // 0 = healthy; else the time the shared store is tried again
  let fallback = null;
  let mine = [];                          // this tab's recent reservations (stamps), kept to seed the degraded window
  const costOf = (cost) => Math.min(Math.max(1, cost | 0), rate);
  function degrade(t, extra = []) {
    degradedUntil = t + degradeMs;
    fallback = memoryCoordinator({ rate: degradedRate, bgRate: Math.max(1, Math.min(bgRate, Math.floor(degradedRate / 3))), windowMs, now });
    fallback.add([...mine, ...extra]);
    return fallback;
  }
  return {
    isDegraded: () => degradedUntil !== 0 && now() < degradedUntil,
    reserve(cost = 1, lane = 'fg') {
      return locks.request(name + ':lock', async () => {
        const t = now();
        if (degradedUntil !== 0 && t < degradedUntil) return fallback.reserve(cost, lane);     // still inside the 30 s: shared store is not touched
        degradedUntil = 0;                                                                // the 30 s passed (or never degraded): try the shared store
        let list;
        try {
          const raw = store.get();                                                        // a missing store throws here too
          list = JSON.parse(raw || '[]'); if (!Array.isArray(list)) list = [];
          list = list.filter((x) => typeof x === 'number' || (x && typeof x.t === 'number'));
        } catch { return degrade(t).reserve(cost, lane); }
        const w = memoryCoordinator({ rate, bgRate, windowMs, now });
        w.add(list);
        // recovery (Codex r49): this tab's grants from the degraded window are not in the shared store yet -> carry them over ONCE, so the
        // first shared second after recovery does not add a fresh 6 on top of the degraded 3 (they are written below for the other tabs too)
        let carried = [];
        if (fallback) { carried = fallback.stamps().filter((x) => t - x < windowMs); w.add(carried); mine = mine.concat(carried); fallback = null; }
        const wait = w.reserve(cost, lane);
        if (wait === 0 || carried.length) {                                               // a grant, or carried stamps the other tabs must see
          const n = wait === 0 ? costOf(cost) : 0;
          mine = mine.filter((x) => t - x < windowMs).concat(Array(n).fill(t));
          try { store.set(JSON.stringify(w.entries().filter((x) => t - (typeof x === 'number' ? x : x.t) < windowMs))); }
          catch { degrade(t); }                                                           // the granted slot is already in `mine`, hence in the seed
        }
        return wait;
      });
    },
  };
}

export function browserCoordinator({ locks, channelFactory, rate = MAX_RPS, bgRate = BG_RPS, windowMs = 1000, now = () => Date.now(), sleep, holdMs = 5, name = 'ogx:rpc' }) {
  const local = memoryCoordinator({ rate, bgRate, windowMs, now });
  const ch = channelFactory(name + ':ch');
  ch.onmessage = (m) => { if (Array.isArray(m?.data?.stamps)) local.add(m.data.stamps); };
  return {
    reserve(cost = 1, lane = 'fg') {
      return locks.request(name + ':lock', async () => {
        const w = local.reserve(cost, lane);
        if (w === 0) {
          const n = Math.min(Math.max(1, cost | 0), rate);
          ch.postMessage({ stamps: Array(n).fill(lane === 'bg' ? { t: now(), b: 1 } : now()) });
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
  // a browser context (Web Locks) WITHOUT a usable localStorage: no exact shared window -> DEGRADED 3/s per tab (Codex r50), never the full-rate
  // memory or best-effort BroadcastChannel path. browserCoordinator stays exported for an explicit opt-in only.
  if (nav?.locks) return storeCoordinator({ locks: nav.locks, store: { get: () => { throw new Error('no localStorage'); }, set: () => { throw new Error('no localStorage'); } }, ...opts });
  // a browser (window/document) with neither: no shared window at all -> the same degraded 3/s per tab (Codex r51)
  if (typeof globalThis.window !== 'undefined' || typeof globalThis.document !== 'undefined') { const r = Math.max(1, Math.floor((opts.rate ?? MAX_RPS) / 2)); return memoryCoordinator({ ...opts, rate: r, bgRate: Math.max(1, Math.min(opts.bgRate ?? BG_RPS, Math.floor(r / 3))) }); }
  return memoryCoordinator(opts);                     // node / tests: one process, one window
}

export function createLimiter({
  coordinator, rate = MAX_RPS, bgRate = BG_RPS, windowMs = 1000, now = () => Date.now(), sleep = (ms) => new Promise((r) => setTimeout(r, ms)), random = Math.random,
  maxAttempts = 4, baseMs = 400, capMs = 8000, isRetryable = isRateLimited,
} = {}) {
  const coord = coordinator || memoryCoordinator({ rate, bgRate, windowMs, now });
  let fgWaiting = 0;
  async function acquireFg(cost) {
    fgWaiting++;
    try { for (let w = await coord.reserve(cost); w > 0; w = await coord.reserve(cost)) await sleep(w); } finally { fgWaiting--; }
  }
  let bgChain = Promise.resolve();      // this tab's background acquisitions go one at a time
  function acquireBg(cost) {
    const mine = bgChain.then(() => acquireBgOne(cost));
    bgChain = mine.catch(() => {});
    return mine;
  }
  async function acquireBgOne(cost) {
    if (cost > bgRate) throw new Error(`background batch of ${cost} exceeds the ${bgRate} requests/s background budget`);
    for (;;) {
      // "a foreground call of THIS tab is waiting for a slot" -> the background call steps aside
      if (fgWaiting > 0) { await sleep(FG_YIELD_MS); continue; }
      // the 2/s background share is kept in the SHARED window (coordinator, lane 'bg'), so it holds across tabs; a tab can never take the other 4/s
      const w = await coord.reserve(cost, 'bg');
      if (w > 0) { await sleep(w); continue; }
      return;
    }
  }
  /** wait after failed attempt number `attempt` (1-based): equal jitter in [exp/2, exp], exp = min(capMs, baseMs * 2^(attempt-1)) */
  const backoff = (attempt) => { const exp = Math.min(capMs, baseMs * 2 ** (attempt - 1)); return exp / 2 + random() * (exp / 2); };
  async function run(fn, cost = 1, lane = 'fg') {
    for (let attempt = 1; ; attempt++) {
      await (lane === 'bg' ? acquireBg(cost) : acquireFg(cost));                                   // every attempt, retries included, spends a slot
      try { return await fn(); } catch (e) {
        if (!isRetryable(e) || attempt >= maxAttempts) throw e;      // give up when this was the last allowed attempt
        await sleep(backoff(attempt));
      }
    }
  }
  /** a facade with the same run(fn, cost) whose calls use the background lane (pass it as the limiter of a second LimitedProvider) */
  const lane = (name) => ({ run: (fn, cost = 1) => run(fn, cost, name === 'bg' ? 'bg' : 'fg') });
  return { run, backoff, maxAttempts, lane };
}

let shared = null;
/** one limiter per JS realm (tab/worker); tabs are tied together by the coordinator */
export function sharedLimiter() { return shared || (shared = createLimiter({ rate: PUBLIC_RPS, bgRate: PUBLIC_BG_RPS, coordinator: defaultCoordinator({ rate: PUBLIC_RPS, bgRate: PUBLIC_BG_RPS }) })); }

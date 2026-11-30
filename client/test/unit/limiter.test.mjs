// C3 item 4: shared limiter, backoff, retry cap. Virtual clock (no real waiting): timers fire only when everything else is idle.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createLimiter, memoryCoordinator, browserCoordinator, storeCoordinator, defaultCoordinator, isRateLimited, MAX_RPS, PUBLIC_RPS, sharedLimiter } from '../../src/limiter.js';

function clock() {
  let t = 1_000_000; const timers = [];
  const c = {
    now: () => t,
    sleep: (ms) => new Promise((resolve) => { timers.push({ at: t + Math.max(0, ms), resolve }); }),
    /** drive the virtual clock until all promises settle */
    async run(...ps) {
      let done = false; const all = Promise.all(ps); all.then(() => { done = true; }, () => { done = true; });
      while (!done) {
        await new Promise((r) => setImmediate(r));
        if (done) break;
        if (timers.length) { timers.sort((a, b) => a.at - b.at); const x = timers.shift(); t = Math.max(t, x.at); x.resolve(); }
      }
      return all;
    },
  };
  return c;
}
const maxPerWindow = (stamps, windowMs = 1000) => { let best = 0; for (const s of stamps) best = Math.max(best, stamps.filter((x) => x >= s && x < s + windowMs).length); return best; };

test('MAX_RPS is 6 (the mechanism default the tests below pin)', () => assert.equal(MAX_RPS, 6));
test('PUBLIC_RPS is 24 (mainnet burst test 1 Dec: 40 parallel calls, 0 errors; 4x margin under OKX 100/s)', () => assert.equal(PUBLIC_RPS, 24));
test('the game\'s shared limiter runs at PUBLIC_RPS: 24 calls start at once, the 25th waits for the next window (real clock)', async () => {
  const lim = sharedLimiter(); const t0 = Date.now(); const starts = [];
  await Promise.all(Array.from({ length: 25 }, () => lim.run(async () => { starts.push(Date.now() - t0); })));
  starts.sort((a, b) => a - b);
  assert.ok(starts[23] < 300, 'call 24 started at ' + starts[23]);
  assert.ok(starts[24] >= 900, 'call 25 started at ' + starts[24]);
});

test('one tab: 40 calls over the window never exceed 6 in any 1000 ms span, and the whole run takes >= 6 s (a 6/s pace, not a burst)', async () => {
  const k = clock(); const stamps = [];
  const lim = createLimiter({ now: k.now, sleep: k.sleep, random: () => 0 });
  const t0 = k.now();
  await k.run(...Array.from({ length: 40 }, () => lim.run(async () => { stamps.push(k.now()); })));
  assert.equal(stamps.length, 40);
  assert.equal(maxPerWindow(stamps), 6);
  assert.ok(k.now() - t0 >= 6000, 'elapsed ' + (k.now() - t0));      // 40 calls at 6/s: calls 37-40 start at t0+6000
});

test('cap over a 3 s window: calls 1-6 at t0, 7-12 at t0+1000 ... never more than 18 in 3 s', async () => {
  const k = clock(); const stamps = [];
  const lim = createLimiter({ now: k.now, sleep: k.sleep, random: () => 0 });
  const t0 = k.now();
  await k.run(...Array.from({ length: 30 }, () => lim.run(async () => { stamps.push(k.now() - t0); })));
  assert.equal(stamps.filter((x) => x < 3000).length, 18);
});

test('two tabs sharing one coordinator never exceed 6/s combined', async () => {
  const k = clock(); const stamps = [];
  const coord = memoryCoordinator({ now: k.now });
  const mk = () => createLimiter({ coordinator: coord, now: k.now, sleep: k.sleep, random: () => 0 });
  const [a, b] = [mk(), mk()];
  const call = (l) => l.run(async () => { stamps.push(k.now()); });
  await k.run(...Array.from({ length: 30 }, () => call(a)), ...Array.from({ length: 30 }, () => call(b)));
  assert.equal(stamps.length, 60);
  assert.equal(maxPerWindow(stamps), 6);
});

/** two "tabs" in one process: shared fake Web Lock + fake BroadcastChannel hub (delivery is async, like the real one) */
function fakeBrowser(k) {
  let chain = Promise.resolve();
  const locks = { request: (_name, fn) => { const run = chain.then(fn); chain = run.catch(() => {}); return run; } };
  const members = [];
  const channelFactory = () => {
    const ch = { onmessage: null, postMessage(data) { for (const o of members) if (o !== ch) queueMicrotask(() => setImmediate(() => o.onmessage?.({ data }))); } };
    members.push(ch); return ch;
  };
  return { locks, channelFactory };
}

test('two browser tabs (Web Lock + shared localStorage window) share the budget: never more than 6 in any 1000 ms', async () => {
  const k = clock(); const stamps = []; const env = fakeBrowser(k);
  let raw = null; const store = { get: () => raw, set: (v) => { raw = v; } };      // one shared store, NO messages between the tabs
  const mk = () => createLimiter({ coordinator: storeCoordinator({ locks: env.locks, store, now: k.now }), now: k.now, sleep: k.sleep, random: () => 0 });
  const [a, b] = [mk(), mk()];
  const call = (l) => l.run(async () => { stamps.push(k.now()); });
  await k.run(...Array.from({ length: 30 }, () => call(a)), ...Array.from({ length: 30 }, () => call(b)));
  assert.equal(stamps.length, 60);
  assert.equal(maxPerWindow(stamps), 6);
});

test('store failure (get throws) -> degraded: the tab\'s own window at floor(6/2) = 3/s (C3b F1; was 6)', async () => {
  const k = clock(); const stamps = []; const env = fakeBrowser(k);
  const lim = createLimiter({ coordinator: storeCoordinator({ locks: env.locks, store: { get: () => { throw new Error('denied'); }, set() {} }, now: k.now }), now: k.now, sleep: k.sleep, random: () => 0 });
  await k.run(...Array.from({ length: 20 }, () => lim.run(async () => { stamps.push(k.now()); })));
  assert.equal(maxPerWindow(stamps), 3);
});

test('two browser tabs (Web Lock + BroadcastChannel only, best effort) stay under the server cap of 7/s', async () => {
  const k = clock(); const stamps = []; const env = fakeBrowser(k);
  const mk = () => createLimiter({ coordinator: browserCoordinator({ ...env, now: k.now, sleep: k.sleep }), now: k.now, sleep: k.sleep, random: () => 0 });
  const [a, b] = [mk(), mk()];
  const call = (l) => l.run(async () => { stamps.push(k.now()); });
  await k.run(...Array.from({ length: 24 }, () => call(a)), ...Array.from({ length: 24 }, () => call(b)));
  assert.equal(stamps.length, 48);
  assert.ok(maxPerWindow(stamps) <= 7, 'max per 1000 ms: ' + maxPerWindow(stamps));
});

test('a batch of 3 counts as 3 calls (cost); a batch bigger than the cap is REFUSED (Codex r51; was clamped), never sent', async () => {
  const k = clock(); const stamps = [];
  const lim = createLimiter({ now: k.now, sleep: k.sleep, random: () => 0 });
  const t0 = k.now();
  await k.run(lim.run(async () => stamps.push(k.now() - t0), 3), lim.run(async () => stamps.push(k.now() - t0), 3), lim.run(async () => stamps.push(k.now() - t0), 3));
  assert.deepEqual(stamps, [0, 0, 1000]);                    // 3 + 3 = 6 fit in the first second, the third batch waits
  let ran = false;
  await assert.rejects(lim.run(async () => { ran = true; }, 10), /exceeds the 6 requests\/s budget/);   // 10 > 6: refused before running
  assert.equal(ran, false);
});

const e429 = () => Object.assign(new Error('x'), { info: { responseStatus: '429 Too Many Requests' } });
const e32014 = () => Object.assign(new Error('x'), { rpcCode: -32014 });

test('isRateLimited: HTTP 429 and codes -32014 / -32005 yes; other errors no', () => {
  assert.equal(isRateLimited(e429()), true);
  assert.equal(isRateLimited({ response: { statusCode: 429 } }), true);
  assert.equal(isRateLimited(e32014()), true);
  assert.equal(isRateLimited({ error: { code: -32005 } }), true);
  assert.equal(isRateLimited({ info: { error: { code: -32014 } } }), true);
  assert.equal(isRateLimited(new Error('boom')), false);
  assert.equal(isRateLimited({ response: { statusCode: 500 } }), false);
  assert.equal(isRateLimited({ error: { code: -32000 } }), false);
  assert.equal(isRateLimited(null), false);
});

for (const [label, mkErr] of [['HTTP 429', e429], ['JSON-RPC -32014', e32014]]) {
  test(`${label}: backoff with jitter within [exp/2, exp] (exp = 400, 800, 1600 ...), then success`, async () => {
    for (const [rnd, f] of [[0, 0.5], [1, 1], [0.5, 0.75]]) {
      const k = clock(); const waits = []; let n = 0;
      const sleep = (ms) => { waits.push(ms); return k.sleep(ms); };
      const lim = createLimiter({ now: k.now, sleep, random: () => rnd, maxAttempts: 5 });
      const out = await k.run(lim.run(async () => { if (++n <= 3) throw mkErr(); return 'ok'; }));
      assert.deepEqual(out, ['ok']);
      assert.equal(n, 4);
      assert.deepEqual(waits, [400 * f, 800 * f, 1600 * f]);
    }
  });

  test(`${label}: gives up after maxAttempts (exactly that many calls) and throws the error`, async () => {
    const k = clock(); let n = 0;
    const lim = createLimiter({ now: k.now, sleep: k.sleep, random: () => 0.5, maxAttempts: 4 });
    await assert.rejects(k.run(lim.run(async () => { n++; throw mkErr(); })), (e) => isRateLimited(e));
    assert.equal(n, 4);
  });
}

test('backoff is capped at capMs; every retry spends a rate slot (retries cannot burst past 6/s)', async () => {
  const k = clock(); const waits = [];
  const lim = createLimiter({ now: k.now, sleep: (ms) => { waits.push(ms); return k.sleep(ms); }, random: () => 1, maxAttempts: 9, baseMs: 400, capMs: 1000 });
  await assert.rejects(k.run(lim.run(async () => { throw e429(); })));
  assert.ok(Math.max(...waits) <= 1000, 'waits ' + waits);
  assert.equal(waits.filter((w) => w === 1000).length, 6);     // attempts 3..8 are capped
});

test('a non-rate-limit error is thrown at once (no retry)', async () => {
  const k = clock(); let n = 0;
  const lim = createLimiter({ now: k.now, sleep: k.sleep });
  await assert.rejects(k.run(lim.run(async () => { n++; throw new Error('revert'); })), /revert/);
  assert.equal(n, 1);
});

// ------------------------------------------------------------------ C3b F1: storeCoordinator DEGRADED mode (best-effort availability, 3 req/s per tab for 30 s)
const timesOf = (stamps, from = 0) => stamps.filter((x) => x >= from);

test('F1 write fails on two tabs (r44 probe shape): each tab <= 3 in ANY 1000 ms (was 12 at t0), all 12 calls still complete', async () => {
  const k = clock(); const env = fakeBrowser(k); const per = [[], []];
  const store = { get: () => null, set: () => { throw new Error('quota'); } };
  const tabs = [0, 1].map(() => createLimiter({ coordinator: storeCoordinator({ locks: env.locks, store, now: k.now }), now: k.now, sleep: k.sleep, random: () => 0 }));
  const t0 = k.now();
  await k.run(...tabs.flatMap((l, i) => Array.from({ length: 6 }, () => l.run(async () => { per[i].push(k.now() - t0); }))));
  for (const s of per) { assert.equal(s.length, 6); assert.equal(maxPerWindow(s), 3); }
  assert.deepEqual(per[0], [0, 0, 0, 1000, 1000, 1000]);          // 1 healthy-granted (write failed) + 2 seeded-window grants, then the next second
});

test('F1 a tab that sent 6 then loses storage gets 0 more in that window (seeded with its own reservations), then 3/s', async () => {
  const k = clock(); const env = fakeBrowser(k); const stamps = [];
  let broken = false; let raw = null;
  const store = { get: () => { if (broken) throw new Error('denied'); return raw; }, set: (v) => { if (broken) throw new Error('denied'); raw = v; } };
  const lim = createLimiter({ coordinator: storeCoordinator({ locks: env.locks, store, now: k.now }), now: k.now, sleep: k.sleep, random: () => 0 });
  const t0 = k.now();
  await k.run(...Array.from({ length: 6 }, () => lim.run(async () => { stamps.push(k.now() - t0); })));
  assert.deepEqual(stamps, [0, 0, 0, 0, 0, 0]);
  broken = true;
  await k.run(...Array.from({ length: 6 }, () => lim.run(async () => { stamps.push(k.now() - t0); })));
  assert.equal(timesOf(stamps.slice(6)).filter((x) => x < 1000).length, 0, 'no grant inside the window of the first 6');
  assert.deepEqual(stamps.slice(6), [1000, 1000, 1000, 2000, 2000, 2000]);
  assert.equal(maxPerWindow(stamps), 6);
});

test('F1 mixed: one healthy tab (6/s) + one degraded tab (3/s): each keeps its own rate; combined may reach 9 > 7 (documented best-effort, 429 backoff is the backstop)', async () => {
  const k = clock(); const env = fakeBrowser(k); const healthy = [], degraded = [];
  let raw = null;
  const good = { get: () => raw, set: (v) => { raw = v; } };
  const bad = { get: () => { throw new Error('denied'); }, set() {} };
  const mk = (store) => createLimiter({ coordinator: storeCoordinator({ locks: env.locks, store, now: k.now }), now: k.now, sleep: k.sleep, random: () => 0 });
  const [h, d] = [mk(good), mk(bad)];
  await k.run(...Array.from({ length: 12 }, () => h.run(async () => { healthy.push(k.now()); })), ...Array.from({ length: 12 }, () => d.run(async () => { degraded.push(k.now()); })));
  assert.equal(maxPerWindow(healthy), 6);
  assert.equal(maxPerWindow(degraded), 3);
  assert.equal(maxPerWindow([...healthy, ...degraded]), 9);
});

test('F1 recovery: degraded for exactly 30 s without touching the store, then the shared store is retried and 6/s returns', () => {
  let t = 1_000_000; let gets = 0; let broken = true; let raw = null;
  const store = { get: () => { gets++; if (broken) throw new Error('denied'); return raw; }, set: (v) => { raw = v; } };
  const locks = { request: (_n, fn) => fn() };
  const co = storeCoordinator({ locks, store, now: () => t });
  return (async () => {
    assert.equal(await co.reserve(1), 0);                       // read fails -> degraded until t0 + 30000
    assert.equal(co.isDegraded(), true);
    const g0 = gets;
    t += 29_999;
    await co.reserve(1);
    assert.equal(co.isDegraded(), true, 'still degraded 1 ms before the 30 s are over');
    assert.equal(gets, g0, 'the store is not touched while degraded');
    t += 1;                                                     // exactly 30 000 ms after entering
    broken = true;
    await co.reserve(1);                                        // retry fails -> degraded again for another 30 s
    assert.equal(co.isDegraded(), true);
    assert.ok(gets > g0, 'the shared store was retried at 30 s');
    t += 30_000; broken = false;
    assert.equal(await co.reserve(1), 0);                       // retry succeeds -> shared mode
    assert.equal(co.isDegraded(), false);
    const grants = []; for (let i = 0; i < 6; i++) grants.push(await co.reserve(1));
    assert.deepEqual(grants.slice(0, 5), [0, 0, 0, 0, 0]);      // 1 + 5 = 6 slots in this second: the shared 6/s window (degraded would stop at 3)
    assert.ok(grants[5] > 0);                                   // the 7th in the window waits
  })();
});

test('F1 a missing store (undefined) degrades the tab instead of throwing out of reserve', async () => {
  const k = clock(); const env = fakeBrowser(k); const stamps = [];
  const lim = createLimiter({ coordinator: storeCoordinator({ locks: env.locks, store: undefined, now: k.now }), now: k.now, sleep: k.sleep, random: () => 0 });
  await k.run(...Array.from({ length: 9 }, () => lim.run(async () => { stamps.push(k.now()); })));
  assert.equal(stamps.length, 9); assert.equal(maxPerWindow(stamps), 3);
});

test('F1 recovery boundary (Codex r49 probe): grants made while degraded carry into the shared window, so recovery never adds a fresh 6 on top (<= 6 in any 1000 ms)', async () => {
  let t = 1_000_000; let broken = true; let raw = null;
  const store = { get: () => { if (broken) throw new Error('offline storage'); return raw; }, set: (v) => { raw = v; } };
  const locks = { request: (_n, fn) => fn() };
  const co = storeCoordinator({ locks, store, now: () => t });
  assert.equal(await co.reserve(1), 0);                         // degraded at t0
  t += 29_999;
  const before = []; for (let i = 0; i < 3; i++) before.push(await co.reserve(1));
  broken = false; t += 1;                                       // 30 s over: the shared store is back
  const after = []; for (let i = 0; i < 6; i++) after.push(await co.reserve(1));
  const granted = [...before, ...after].filter((w) => w === 0).length;
  assert.deepEqual(before, [0, 0, 0], 'degraded tab grants 3 in its window');
  assert.equal(granted, 6, 'in 1 ms: 3 degraded + at most 3 more after recovery = 6, never 9');
  const shared = JSON.parse(raw); assert.ok(shared.length >= 6, 'the degraded grants were written to the shared window for other tabs');
});

test('F1 recovery when the shared window is already full: the carried degraded stamps are still written for the other tabs (no grant)', async () => {
  let t = 2_000_000; let broken = true; let raw = null;
  const store = { get: () => { if (broken) throw new Error('offline storage'); return raw; }, set: (v) => { raw = v; } };
  const locks = { request: (_n, fn) => fn() };
  const co = storeCoordinator({ locks, store, now: () => t });
  assert.equal(await co.reserve(1), 0);                         // degraded at t0
  t += 29_999;
  for (let i = 0; i < 3; i++) assert.equal(await co.reserve(1), 0);
  raw = JSON.stringify(Array(6).fill(t));                       // another tab filled the shared second meanwhile
  broken = false; t += 1;
  assert.ok((await co.reserve(1)) > 0, 'full shared window: this call waits');
  const shared = JSON.parse(raw);
  assert.equal(shared.length, 9, '6 from the other tab + this tab\'s 3 carried degraded grants are now visible to every tab');
});

test('defaultCoordinator (Codex r50): a browser context with Web Locks but NO localStorage runs DEGRADED (3 per 1000 ms), not full-rate memory / BroadcastChannel', async () => {
  const navD = Object.getOwnPropertyDescriptor(globalThis, 'navigator');
  const lsD = Object.getOwnPropertyDescriptor(globalThis, 'localStorage');
  Object.defineProperty(globalThis, 'navigator', { value: { locks: { request: (_n, fn) => fn() } }, configurable: true, writable: true });
  Object.defineProperty(globalThis, 'localStorage', { get() { throw new Error('SecurityError'); }, configurable: true });
  try {
    let t = 5_000_000;
    const co = defaultCoordinator({ now: () => t });
    const w = []; for (let i = 0; i < 4; i++) w.push(await co.reserve(1));
    assert.deepEqual(w.slice(0, 3), [0, 0, 0]);
    assert.ok(w[3] > 0, 'the 4th call in the same second waits (degraded 3/s)');
  } finally {
    if (navD) Object.defineProperty(globalThis, 'navigator', navD); else delete globalThis.navigator;
    if (lsD) Object.defineProperty(globalThis, 'localStorage', lsD); else delete globalThis.localStorage;
  }
});

test('Codex r51: a batch above the ACTIVE budget is refused (degraded 3/s: a 6-call batch throws, never granted); healthy 6/s still takes 6', async () => {
  const deg = memoryCoordinator({ rate: 3, now: () => 7_000_000 });
  assert.throws(() => deg.reserve(6), /exceeds the 3 requests\/s budget/);
  assert.equal(deg.reserve(3), 0);
  const ok = memoryCoordinator({ rate: 6, now: () => 7_000_000 });
  assert.equal(ok.reserve(6), 0);
  let t = 8_000_000; const store = { get: () => { throw new Error('denied'); }, set: () => {} };
  const co = storeCoordinator({ locks: { request: (_n, fn) => fn() }, store, now: () => t });
  await assert.rejects(co.reserve(6), /exceeds the 3 requests\/s budget/, 'degraded store coordinator refuses the 6-call batch');
});

test('Codex r51: a browser (window/document) with NEITHER Web Locks NOR localStorage runs at 3 per 1000 ms, not the full-rate memory window', () => {
  const navD = Object.getOwnPropertyDescriptor(globalThis, 'navigator');
  const lsD = Object.getOwnPropertyDescriptor(globalThis, 'localStorage');
  const hadWin = 'window' in globalThis;
  Object.defineProperty(globalThis, 'navigator', { value: {}, configurable: true, writable: true });
  Object.defineProperty(globalThis, 'localStorage', { get() { throw new Error('SecurityError'); }, configurable: true });
  if (!hadWin) globalThis.window = {};
  try {
    const co = defaultCoordinator({ now: () => 9_000_000 });
    const w = []; for (let i = 0; i < 4; i++) w.push(co.reserve(1));
    assert.deepEqual(w.slice(0, 3), [0, 0, 0]);
    assert.ok(w[3] > 0, '4th in the same second waits');
  } finally {
    if (navD) Object.defineProperty(globalThis, 'navigator', navD); else delete globalThis.navigator;
    if (lsD) Object.defineProperty(globalThis, 'localStorage', lsD); else delete globalThis.localStorage;
    if (!hadWin) delete globalThis.window;
  }
});

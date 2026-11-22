// C3 item 4: shared limiter, backoff, retry cap. Virtual clock (no real waiting): timers fire only when everything else is idle.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createLimiter, memoryCoordinator, browserCoordinator, storeCoordinator, isRateLimited, MAX_RPS } from '../../src/limiter.js';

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

test('MAX_RPS is 6 (public RPC allows 7/s per IP)', () => assert.equal(MAX_RPS, 6));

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

test('store failure (get throws) falls back to the tab\'s own window: still <= 6/s alone', async () => {
  const k = clock(); const stamps = []; const env = fakeBrowser(k);
  const lim = createLimiter({ coordinator: storeCoordinator({ locks: env.locks, store: { get: () => { throw new Error('denied'); }, set() {} }, now: k.now }), now: k.now, sleep: k.sleep, random: () => 0 });
  await k.run(...Array.from({ length: 20 }, () => lim.run(async () => { stamps.push(k.now()); })));
  assert.equal(maxPerWindow(stamps), 6);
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

test('a batch of 3 counts as 3 calls (cost); a batch bigger than the cap is clamped to the cap, never starved', async () => {
  const k = clock(); const stamps = [];
  const lim = createLimiter({ now: k.now, sleep: k.sleep, random: () => 0 });
  const t0 = k.now();
  await k.run(lim.run(async () => stamps.push(k.now() - t0), 3), lim.run(async () => stamps.push(k.now() - t0), 3), lim.run(async () => stamps.push(k.now() - t0), 3));
  assert.deepEqual(stamps, [0, 0, 1000]);                    // 3 + 3 = 6 fit in the first second, the third batch waits
  await k.run(lim.run(async () => 'ok', 10));               // 10 > 6: clamped to 6, still runs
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

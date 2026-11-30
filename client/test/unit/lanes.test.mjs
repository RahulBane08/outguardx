// W1 X8/V8: the background lane of the shared limiter. Foreground first; background never above 2 of the 6 req/s. Virtual clock.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createLimiter, MAX_RPS, BG_RPS, PUBLIC_BG_RPS, sharedLimiter, storeCoordinator } from '../../src/limiter.js';

function clock() {
  let t = 1_000_000; const timers = [];
  return {
    now: () => t,
    sleep: (ms) => new Promise((resolve) => { timers.push({ at: t + Math.max(0, ms), resolve }); }),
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
}
const maxPerWindow = (stamps, w = 1000) => { let best = 0; for (const s of stamps) best = Math.max(best, stamps.filter((x) => x >= s && x < s + w).length); return best; };

test('BG_RPS is 2 of the 6 req/s', () => { assert.equal(BG_RPS, 2); assert.equal(MAX_RPS, 6); });
test('PUBLIC_BG_RPS is 8 (the game: 8 of 24 req/s for settlement walks)', () => assert.equal(PUBLIC_BG_RPS, 8));
test('a limiter with bgRate 8: 30 backlogged background calls run 8 per second (virtual clock)', async () => {
  const k = clock(); const stamps = [];
  const bg = createLimiter({ rate: 24, bgRate: 8, now: k.now, sleep: k.sleep, random: () => 0 }).lane('bg');
  await k.run(...Array.from({ length: 30 }, () => bg.run(async () => { stamps.push(k.now()); })));
  assert.equal(maxPerWindow(stamps), 8);
});
test('bgRate also sets the background batch ceiling: a batch of 5 runs at bgRate 8, is refused at the default 2', async () => {
  const k = clock(); let ran = 0;
  await k.run(createLimiter({ rate: 24, bgRate: 8, now: k.now, sleep: k.sleep }).lane('bg').run(async () => { ran++; }, 5));
  assert.equal(ran, 1);
  await assert.rejects(createLimiter({ now: k.now, sleep: k.sleep }).lane('bg').run(async () => {}, 5), /exceeds the 2 requests\/s background budget/);
});
test('storeCoordinator honours bgRate across tabs (shared window): 8 bg grants, the 9th waits', async () => {
  let v = null; const store = { get: () => v, set: (x) => { v = x; } }; const locks = { request: async (_n, fn) => fn() };
  let t = 5000; const co = storeCoordinator({ locks, store, rate: 24, bgRate: 8, now: () => t });
  const g = []; for (let i = 0; i < 9; i++) g.push(await co.reserve(1, 'bg'));
  assert.deepEqual(g.slice(0, 8), [0, 0, 0, 0, 0, 0, 0, 0]); assert.ok(g[8] > 0, 'the 9th bg call must wait');
});
test('the game\'s shared limiter runs its background lane at PUBLIC_BG_RPS: 8 start at once, the 9th waits (real clock)', async () => {
  const bg = sharedLimiter().lane('bg'); const t0 = Date.now(); const starts = [];
  await Promise.all(Array.from({ length: 9 }, () => bg.run(async () => { starts.push(Date.now() - t0); })));
  starts.sort((a, b) => a - b);
  assert.ok(starts[7] < 300, 'bg call 8 started at ' + starts[7]);
  assert.ok(starts[8] >= 900, 'bg call 9 started at ' + starts[8]);
});

test('X8: 30 backlogged background calls never exceed 2 per second', async () => {
  const k = clock(); const stamps = [];
  const bg = createLimiter({ now: k.now, sleep: k.sleep, random: () => 0 }).lane('bg');
  await k.run(...Array.from({ length: 30 }, () => bg.run(async () => { stamps.push(k.now()); })));
  assert.equal(stamps.length, 30);
  assert.ok(maxPerWindow(stamps) <= 2, 'max per 1 s window ' + maxPerWindow(stamps));
});

test('X8: foreground makes progress through a backlogged scan: all 12 foreground calls finish before the backlog does, and the combined rate stays <= 6/s', async () => {
  const k = clock(); const fgDone = [], bgDone = [], all = [];
  const lim = createLimiter({ now: k.now, sleep: k.sleep, random: () => 0 });
  const bg = lim.lane('bg');
  const ps = [];
  for (let i = 0; i < 20; i++) ps.push(bg.run(async () => { bgDone.push(k.now()); all.push(k.now()); }));
  for (let i = 0; i < 12; i++) ps.push(lim.run(async () => { fgDone.push(k.now()); all.push(k.now()); }));
  await k.run(...ps);
  assert.equal(fgDone.length, 12);
  assert.ok(Math.max(...fgDone) < Math.max(...bgDone), 'foreground finished first');
  assert.ok(maxPerWindow(all) <= MAX_RPS, 'combined ' + maxPerWindow(all));
  assert.ok(maxPerWindow(bgDone) <= 2);
});

test('a background batch larger than the lane budget is refused', async () => {
  const lim = createLimiter({ random: () => 0 });
  await assert.rejects(() => lim.lane('bg').run(async () => 1, 3), /background/);
});

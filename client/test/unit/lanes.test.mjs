// W1 X8/V8: the background lane of the shared limiter. Foreground first; background never above 2 of the 6 req/s. Virtual clock.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createLimiter, MAX_RPS, BG_RPS } from '../../src/limiter.js';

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

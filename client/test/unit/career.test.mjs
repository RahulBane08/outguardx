// C3 item 1 + 5: career() = ONE Lens.careerView eth_call; one block per screen read.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { chainAdapter } from '../../src/index.js';
import { mockChain, cfg, ADDR } from './_mock.mjs';

const chainWith = (view, head = 1234) => mockChain({ head, handlers: { careerView: () => [view.runs ?? 0n, view.escapes ?? 0n, view.best ?? 255n, view.moves ?? [0n, 0n, 0n, 0n]] } });
const career = async (view) => { const p = chainWith(view); const a = chainAdapter(cfg(p)); return { out: await a.career(), p }; };
const m = (A, R, S, H) => [BigInt(A), BigInt(R), BigInt(S), BigInt(H)];     // careerView moves are indexed A,R,S,H

test('item 1: career makes exactly ONE eth_call (careerView) pinned to the head block, no getLogs', async () => {
  const { out, p } = await career({ runs: 3n, escapes: 1n, best: 9n, moves: m(4, 1, 0, 0) });
  assert.equal(p.calls.length, 1);
  assert.equal(p.calls[0].name, 'careerView');
  assert.equal(p.calls[0].blockTag, 1234);
  assert.equal(p.other.filter((x) => x.m === 'getLogs').length, 0);
  assert.equal(out.block, 1234);
  assert.deepEqual(Object.keys(out), ['runs', 'escapes', 'best', 'habit']);     // block is non-enumerable: the UI shape is unchanged
});

test('item 1: runs and escapes pass through; best 255 and 0 -> null, real values kept', async () => {
  assert.equal((await career({ runs: 7n, escapes: 2n, best: 5n, moves: m(1, 0, 0, 0) })).out.runs, 7);
  assert.equal((await career({ runs: 7n, escapes: 2n, best: 5n, moves: m(1, 0, 0, 0) })).out.escapes, 2);
  for (const [best, want] of [[255n, null], [0n, null], [1n, 1], [24n, 24], [254n, 254]]) {
    assert.equal((await career({ best })).out.best, want, `best ${best}`);
  }
});

test('item 1: habit = the most played move; ties keep the earlier of A,S,R,H', async () => {
  const cases = [
    [m(5, 0, 0, 0), 'A'], [m(0, 5, 0, 0), 'R'], [m(0, 0, 5, 0), 'S'], [m(0, 0, 0, 5), 'H'],
    [m(5, 5, 0, 0), 'A'], [m(5, 0, 5, 0), 'A'], [m(5, 0, 0, 5), 'A'],       // A wins every tie it is in
    [m(0, 5, 5, 0), 'S'],                                                     // S before R (this is what A,S,R,H vs A,R,S,H decides)
    [m(0, 5, 0, 5), 'R'], [m(0, 0, 5, 5), 'S'],
    [m(3, 3, 3, 3), 'A'], [m(0, 4, 4, 4), 'S'], [m(1, 2, 3, 4), 'H'], [m(4, 3, 2, 1), 'A'],
  ];
  for (const [moves, want] of cases) assert.equal((await career({ runs: 1n, moves })).out.habit, want, `moves ${moves}`);
});

test('item 1: all-zero moves -> habit null (even with runs > 0)', async () => {
  assert.equal((await career({ runs: 4n, moves: m(0, 0, 0, 0) })).out.habit, null);
});

test('item 1: devLogScan=false (default) never calls getLogs; devLogScan=true does (so the check can tell)', async () => {
  const off = mockChain({ head: 250, handlers: { engine: () => [ADDR.engine] } });
  await chainAdapter(cfg(off)).career();
  assert.equal(off.other.filter((x) => x.m === 'getLogs').length, 0);
  const on = mockChain({ head: 250, handlers: { engine: () => [ADDR.engine] } });
  const r = await chainAdapter(cfg(on, { devLogScan: true, deployBlock: 0, logChunk: 100 })).career();
  assert.equal(on.other.filter((x) => x.m === 'getLogs').length, 3);        // blocks 0-99, 100-199, 200-250
  assert.deepEqual(r, { runs: 0, escapes: 0, best: null, habit: null });
});

test('item 5: run() = one block: the head is resolved once and engine/playerView/playMode/shownGuard/briefing all carry it', async () => {
  const p = mockChain({
    head: 777,
    handlers: {
      engine: () => [ADDR.engine],
      playerView: (z) => { z[0].run.runId = 1n; z[0].run.status = 0n; return z; },      // an active run -> run() also reads the briefing
    },
  });
  const out = await chainAdapter(cfg(p)).run();
  assert.ok(p.calls.length >= 5, 'engine, playerView, playMode, shownGuard, briefing: ' + p.calls.map((x) => x.name));
  assert.deepEqual([...new Set(p.calls.map((x) => x.blockTag))], [777]);
  assert.equal(p.other.filter((x) => x.m === 'getBlockNumber').length, 1);
  assert.equal(out.block, 777);
  assert.ok(p.calls.some((x) => x.name === 'briefing'));
});

test('item 5: health() = one block: getBlock once, getCode x3 and every contract read carry that block', async () => {
  const p = mockChain({ head: 4242, handlers: { isOpen: () => [true], getEdition: (z) => { z[0].brainsSetId = 7n; z[0].open = true; return z; }, isSetOpen: () => [true], isRetired: () => [false] } });
  const h = await chainAdapter(cfg(p, { editionId: 1 })).health();
  assert.equal(h.ok, true);
  assert.equal(h.details.block, 4242);
  assert.equal(p.other.filter((x) => x.m === 'getBlock').length, 1);
  assert.deepEqual(p.other.filter((x) => x.m === 'getCode').map((x) => x.tag), [4242, 4242, 4242]);
  assert.deepEqual(p.calls.map((x) => x.name).sort(), ['getEdition', 'isOpen', 'isRetired', 'isSetOpen']);
  assert.deepEqual([...new Set(p.calls.map((x) => x.blockTag))], [4242]);
});

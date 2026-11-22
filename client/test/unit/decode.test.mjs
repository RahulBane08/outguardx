import { test } from 'node:test';
import assert from 'node:assert/strict';
import { unpackDetail, buildEvent, lives, runInfo, STATUS } from '../../src/decode.js';

// independent re-implementation of OutguardEngine._pack (the layout in the event comment)
function pack({ turn, pm, shown, stunNew, catchers, near, rand, placed, planned, topFinal, rolls }) {
  let p = BigInt(turn) | (BigInt(pm) << 8n) | (BigInt(shown) << 10n);
  stunNew.forEach((b, g) => { if (b) p |= 1n << BigInt(12 + g); });
  catchers.forEach((g) => { p |= 1n << BigInt(15 + g); });
  if (near) p |= 1n << 19n;
  rand.forEach((b, g) => { if (b) p |= 1n << BigInt(20 + g); });
  placed.forEach((r, g) => { p |= BigInt(r) << BigInt(24 + 8 * g); });
  planned.forEach((r, g) => { p |= BigInt(r) << BigInt(56 + 8 * g); });
  topFinal.forEach((t, g) => { p |= BigInt(t) << BigInt(80 + 2 * g); });
  rolls.forEach((r, g) => { p |= BigInt(r) << BigInt(86 + 17 * g); });
  return p;
}
const D = { turn: 5, pm: 2, shown: 3, stunNew: [false, true, false], catchers: [0, 3], near: true, rand: [true, false, false, true], placed: [6, 255, 3, 5],
  planned: [6, 255, 1], topFinal: [0, 2, 3], rolls: [65536, 123, 65535] };

test('unpackDetail reads every TurnDetail field', () => {
  const d = unpackDetail(pack(D));
  assert.deepEqual(d, { turn: 5, playMode: 2, shown: 3, stunNew: D.stunNew, catchers: [0, 3], near: true, randPlaced: D.rand, placed: D.placed, planned: D.planned, topFinal: D.topFinal, rolls: D.rolls });
});

const run = (o = {}) => ({ room: 0, hist: 15, turn: 0, catches: 0, alert: 0, lock: 0, stun: 0, pos: [8, 5, 3], status: 0, opening: 0, started: true, committed: false, commitBlock: 0, runId: 1, brainsSet: 1, ...o });
const view = (o = {}, r = {}) => ({ run: run(r), playMode: 0, shown: 3, ...o });
const tr = (o = {}) => ({ runId: 1, turn: 0, move: 0, status: 0, room: 1, catches: 0, alert: 0, ...o });

test('dest is the attempted destination, not TurnResolved.room (a capture sends the run to the Cell)', () => {
  const { event } = buildEvent({ pre: view({}, { room: 3 }), post: view({}, { room: 0, catches: 1 }), tr: tr({ move: 0, room: 0, catches: 1 }), detail: null, preBrief: { top: [0, 0, 0] } });
  assert.equal(event.dest, 6);          // Engine Room + A = West Stairs
  assert.equal(event.caught, true);
});

test('stairs: first A keeps the room (phase-aware), second A reaches the gate', () => {
  const e1 = buildEvent({ pre: view({}, { room: 6, opening: 0 }), post: view({}, { room: 6, opening: 1 }), tr: tr({ room: 6 }), detail: null, preBrief: { top: [0, 0, 0] } }).event;
  assert.equal(e1.dest, 6); assert.equal(e1.opening, 1);
  const e2 = buildEvent({ pre: view({}, { room: 6, opening: 1 }), post: view({}, { room: 8, status: 1 }), tr: tr({ room: 8, status: 1 }), detail: null, preBrief: { top: [0, 0, 0] } }).event;
  assert.equal(e2.dest, 8); assert.equal(e2.status, 'escaped');
});

test('Easy: not-caught turn: catchers/swap are exactly empty, near needs the briefing (UNAVAILABLE without it), rolls NOT_APPLICABLE, never null/defaults', () => {
  const { event, unavailable } = buildEvent({ pre: view({}, { room: 3 }), post: view({}, { room: 6, pos: [5, 7, 4] }), tr: tr({ room: 6 }), detail: null, preBrief: { top: [0, 2, 1] } });
  assert.equal(event.near, 'unavailable'); assert.ok(unavailable.includes('event.near'));
  assert.equal(event.rolls, 'not_applicable'); assert.ok(!unavailable.includes('event.rolls'));
  assert.deepEqual(event.catchers, []); assert.deepEqual(event.swap, []);
  assert.deepEqual(event.pos, { 0: 5, 1: 7, 2: 4 });
  assert.deepEqual(event.top_final, [0, 2, 1]);
  assert.deepEqual(event.T_final, [dest(3, 0), dest(3, 2), dest(3, 1)]);
  assert.deepEqual(event.T_final, [6, 5, 1]);
});
import { dest } from '../../src/map.js';

test('Easy: a non-terminal capture relocates G2, so pos.1 is unavailable (not the home room)', () => {
  const { event, unavailable } = buildEvent({ pre: view({}, { room: 3 }), post: view({}, { room: 0, catches: 1, pos: [5, 5, 4] }), tr: tr({ room: 0, catches: 1 }), detail: null, preBrief: { top: [0, 0, 0] } });
  assert.ok(!('1' in event.pos)); assert.ok(unavailable.includes('event.pos.1'));
  assert.deepEqual(Object.keys(event.pos), ['0', '2']);
});
test('Easy: a terminal capture does not relocate G2 (position kept)', () => {
  const { event } = buildEvent({ pre: view({}, { room: 3, catches: 2 }), post: view({}, { room: 3, catches: 3, status: 2, pos: [5, 7, 4] }), tr: tr({ room: 3, catches: 3, status: 2 }), detail: null, preBrief: { top: [0, 0, 0] } });
  assert.equal(event.pos[1], 7);
});
test('Easy: a guard stunned before the turn is absent from pos (as in the sim)', () => {
  const { event } = buildEvent({ pre: view({}, { room: 3, stun: 0b100 }), post: view({}, { pos: [5, 7, 4] }), tr: tr(), detail: null, preBrief: { top: [0, 0, 0] } });
  assert.deepEqual(Object.keys(event.pos), ['0', '1']);
});
test('Easy in lockdown: G1b position unavailable', () => {
  const { unavailable } = buildEvent({ pre: view({}, { alert: 3 }), post: view({}, { alert: 3 }), tr: tr({ alert: 3 }), detail: null, preBrief: { top: [0, 0, 0] } });
  assert.ok(unavailable.includes('event.pos.3'));
});

test('Medium / Hard: exact facts from TurnDetail (catchers incl. G1b, rolls only where rolled, placed rooms, final top moves)', () => {
  const detail = unpackDetail(pack(D));
  const { event, unavailable } = buildEvent({ pre: view({ playMode: 2 }, { room: 3 }), post: view({ playMode: 2 }, { room: 0, catches: 1 }), tr: tr({ room: 0, catches: 1 }), detail, preBrief: null });
  assert.deepEqual(event.catchers, [0, 3]);
  assert.equal(event.near, true);
  assert.deepEqual(event.rolls, { 1: 123, 2: 65535 });
  assert.deepEqual(event.pos, { 0: 6, 2: 3, 3: 5 });
  assert.deepEqual(event.top_final, [0, 2, 3]);
  assert.deepEqual(event.stunned, [false, true, false]);
  assert.equal(event.shown, null);
  assert.deepEqual(unavailable, []);
  assert.deepEqual(event.swap, []);
});

test('lockdown_started only on the turn alert reaches 3', () => {
  const mk = (pa, ta) => buildEvent({ pre: view({}, { alert: pa }), post: view({}, { alert: ta }), tr: tr({ alert: ta }), detail: null, preBrief: { top: [0, 0, 0] } }).event.lockdown_started;
  assert.equal(mk(2, 3), true); assert.equal(mk(3, 3), false); assert.equal(mk(1, 2), false);
});

test('lives are clamped at 0 (a rescued run keeps its catches, the next catch makes 4)', () => {
  assert.equal(lives(0), 3); assert.equal(lives(3), 0); assert.equal(lives(4), 0); assert.equal(lives(6), 0);
  assert.equal(runInfo({ run: run({ status: 4, catches: 3 }) }).status, 'rescue_pending');
  assert.equal(runInfo({ run: run({ runId: 0 }) }), null);
  assert.deepEqual(STATUS, ['active', 'escaped', 'caught', 'timeout', 'rescue_pending']);
});

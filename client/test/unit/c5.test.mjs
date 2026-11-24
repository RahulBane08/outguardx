// C5: TurnResolved is the truth + runId guard; SWAP / Easy catchers / Easy near derived client-side and checked against the sim vectors.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { Interface, Wallet } from 'ethers';
import { chainAdapter } from '../../src/index.js';
import { ABI } from '../../src/abi.generated.js';
import { memoryStorage, TxLedger } from '../../src/store.js';
import { mockChain, cfg, ADDR } from './_mock.mjs';
import { buildEvent, swapGuards, catcherGuards, UNAVAILABLE, NOT_APPLICABLE, UNKNOWN_ROOM } from '../../src/decode.js';

const VEC = new URL('../../../contracts/test/vectors/', import.meta.url);
const load = (f) => JSON.parse(readFileSync(new URL(f, VEC), 'utf8'));
const maskOf = (a) => a.reduce((m, g) => m | (1 << g), 0);
const run = (o = {}) => ({ room: 0, hist: 15, turn: 0, catches: 0, alert: 0, lock: 0, stun: 0, pos: [8, 5, 3], status: 0, opening: 0, started: true, committed: false, commitBlock: 0, runId: 1, brainsSet: 1, ...o });
const view = (o = {}, r = {}) => ({ run: run(r), playMode: 0, shown: 3, ...o });
const tr = (o = {}) => ({ runId: 1, turn: 0, move: 0, status: 0, room: 1, catches: 0, alert: 0, ...o });
const NUMS = ['easy', 'medium', 'hard'];

// ------------------------------------------------------------------ item 1: TurnResolved is the truth, runId guard
test('status and catches come from TurnResolved, not from the post state', () => {
  const { event } = buildEvent({ pre: view({}, { room: 3 }), post: view({}, { room: 3, status: 0, catches: 0 }), tr: tr({ move: 3, status: 3, catches: 0 }), detail: null, preBrief: { top: [0, 0, 0] } });
  assert.equal(event.status, 'timeout');            // post.run.status says active (0): the log wins
  const c = buildEvent({ pre: view({}, { room: 3 }), post: view({}, { room: 3, catches: 0 }), tr: tr({ move: 0, catches: 1, status: 4 }), detail: null, preBrief: { top: [0, 0, 0] } }).event;
  assert.equal(c.caught, true); assert.equal(c.catches, 1); assert.equal(c.status, 'rescue_pending');
});

test('runId guard, same run: post-derived fields are read from post (Easy)', () => {
  const { event, unavailable } = buildEvent({ pre: view({}, { room: 3 }), post: view({}, { room: 6, opening: 1, stun: 0b010, pos: [5, 7, 4] }), tr: tr({ room: 6 }), detail: null, preBrief: { top: [0, 0, 0], confident: [false, false, false] } });
  assert.equal(event.opening, 1); assert.deepEqual(event.stunned, [false, true, false]); assert.deepEqual(event.pos, { 0: 5, 1: 7, 2: 4 });
  assert.ok(!unavailable.includes('event.opening'));
});

test('runId guard, other run in the post state (Easy): every post-derived field is the UNAVAILABLE marker and the other run is not decoded', () => {
  const other = view({}, { runId: 2, room: 0, opening: 1, stun: 0b111, pos: [1, 2, 3] });
  const { event, unavailable } = buildEvent({ pre: view({}, { room: 3 }), post: other, tr: tr({ runId: 1, room: 6 }), detail: null, preBrief: { top: [0, 0, 0], confident: [false, false, false] } });
  for (const k of ['opening', 'stunned', 'pos']) { assert.equal(event[k], UNAVAILABLE, k); assert.ok(unavailable.includes('event.' + k), k); }
  assert.notDeepEqual(event.pos, { 0: 1, 1: 2, 2: 3 });
  assert.equal(event.status, 'active'); assert.equal(event.from, 3);        // log + pre facts are still exact
});

test('runId guard, other run (Medium/Hard): only opening is post-derived; the TurnDetail facts stay', () => {
  const detail = { turn: 0, playMode: 2, shown: 3, stunNew: [false, true, false], catchers: [0], near: false, randPlaced: [], placed: [6, 255, 3, 255], planned: [], topFinal: [0, 0, 0], rolls: [65536, 65536, 65536] };
  const { event, unavailable } = buildEvent({ pre: view({ playMode: 2 }, { room: 3 }), post: view({ playMode: 2 }, { runId: 9, opening: 1 }), tr: tr({ runId: 1 }), detail, preBrief: null });
  assert.equal(event.opening, UNAVAILABLE); assert.deepEqual(unavailable, ['event.opening']);
  assert.deepEqual(event.stunned, [false, true, false]); assert.deepEqual(event.pos, { 0: 6, 2: 3 });
});

const kIface = new Interface(ABI.Kernel);
function revealSetup({ postRunId = 1, status = 0, catches = 0, offer = false, playMode = 0 } = {}) {
  const BLOCK = 1000, storage = memoryStorage(), sk = Wallet.createRandom();
  let views = 0;
  const p = mockChain({ head: BLOCK, handlers: { engine: () => [ADDR.engine], playMode: () => [playMode], playerView: (out) => { views++; out[0].run.runId = views === 2 ? postRunId : 1; out[0].run.status = 0; return out; } } });
  const log = kIface.encodeEventLog('TurnResolved', [ADDR.player, 1, 0, 0, status, 2, catches, 0, 123n]);
  p.logs = [{ address: ADDR.kernel, topics: log.topics, data: log.data }];
  if (offer) { const o = kIface.encodeEventLog('RescueOffered', [ADDR.player, 1, 0, catches]); p.logs.unshift({ address: ADDR.kernel, topics: o.topics, data: o.data }); }
  p.getTransactionReceipt = async () => ({ blockNumber: BLOCK, status: 1, gasUsed: 1n, logs: p.logs });
  const a = chainAdapter(cfg(p, { unlimitedProvider: true, storage, sessionKeyPk: sk.privateKey, autoPrep: true }));
  const salt = '0x' + '5a'.repeat(32);
  new TxLedger(storage, 196, ADDR.kernel, sk.address).upsert({ seq: 1, nonce: 0, key: `reveal|${salt}`, kind: 'reveal', state: 'mined', hash: '0x' + 'ab'.repeat(32), hashes: [], receipt: { status: 1, blockNumber: BLOCK, gasUsed: '1' } });
  return { a, p, salt, views: () => views };
}
test('finishReveal: post run != TurnResolved run -> run/briefing UNAVAILABLE, no further state read, no prep of the other run', async () => {
  const { a, p, salt, views } = revealSetup({ postRunId: 2 });
  const out = await a.reveal(ADDR.player, 'A', salt);
  assert.equal(out.run, UNAVAILABLE); assert.equal(out.briefing, UNAVAILABLE);
  assert.ok(out.unavailable.includes('run') && out.unavailable.includes('briefing'));
  assert.equal(out.event.opening, UNAVAILABLE);
  assert.equal(views(), 2, 'only pre + post were read; the live (other) run was never decoded');
  assert.equal(p.other.filter((x) => /send/.test(x.m)).length, 0);
});
test('finishReveal: same run -> the normal tail (state read after the event)', async () => {
  const { a, salt, views } = revealSetup({ postRunId: 1 });
  const out = await a.reveal(ADDR.player, 'A', salt);
  assert.equal(out.run.runId, 1); assert.ok(views() >= 3);
});

// ------------------------------------------------------------------ item 2: swap hand cases
test('swap: the three conditions, with numbers (player Engine Room 3 -> West Stairs 6)', () => {
  const g = (o) => swapGuards({ preRoom: 3, dest: 6, prePos: [6, 5, 1], placed: [3, 3, 3], ...o }).guards;
  assert.deepEqual(g({}), [0], 'G1 stood on 6 and moved to 3: swap');
  assert.deepEqual(g({ placed: [4, 3, 3] }), [], 'G1 went elsewhere: no swap');
  assert.deepEqual(g({ prePos: [7, 5, 1] }), [], 'nobody stood on the destination');
  assert.deepEqual(g({ placed: [null, 3, 3] }), [], 'a stunned (unplaced) guard does not swap');
});
test('swap needs the player to change room (dest != pre.room): a guard already in the player\'s room is not a swap', () => {
  assert.deepEqual(swapGuards({ preRoom: 3, dest: 3, prePos: [3, 5, 1], placed: [3, 5, 1] }).guards, []);
});
test('swap never names G1b (index 3), even with a lying 4th entry', () => {
  assert.deepEqual(swapGuards({ preRoom: 3, dest: 6, prePos: [0, 0, 0, 6], placed: [null, null, null, 3] }).guards, []);
});
test('swap: an unknown placement is reported as unknown only when the two cheap conditions already hold', () => {
  const s = swapGuards({ preRoom: 3, dest: 6, prePos: [6, 5, 6], placed: [UNKNOWN_ROOM, UNKNOWN_ROOM, 3] });
  assert.deepEqual(s, { guards: [2], unknown: [0] });     // G2 was not on 6: provably no swap
});

// ------------------------------------------------------------------ item 3: Easy facts hand cases
const easy = (pr, po, t, b) => buildEvent({ pre: view({}, pr), post: view({}, po), tr: tr(t), detail: null, preBrief: b ?? { top: [0, 0, 0], confident: [false, false, false] } });
test('Easy near: not caught, G1 confident, move == G1 top, G1 placed', () => {
  const b = { top: [2, 0, 0], confident: [true, false, false] };
  assert.equal(easy({ room: 3 }, {}, { move: 2 }, b).event.near, true);
  assert.equal(easy({ room: 3 }, {}, { move: 0 }, b).event.near, false, 'move != top');
  assert.equal(easy({ room: 3 }, {}, { move: 2 }, { ...b, confident: [false, false, false] }).event.near, false, 'not confident');
  assert.equal(easy({ room: 3, stun: 1 }, {}, { move: 2 }, b).event.near, false, 'G1 stunned = not placed');
  assert.equal(easy({ room: 3 }, { catches: 1 }, { move: 2, catches: 1 }, b).event.near, false, 'caught');
});
test('Easy near without the briefing: UNAVAILABLE and listed (never a guess)', () => {
  const r = buildEvent({ pre: view({}, { room: 3 }), post: view({}, {}), tr: tr({ move: 2 }), detail: null, preBrief: null });
  assert.equal(r.event.near, UNAVAILABLE); assert.ok(r.unavailable.includes('event.near'));
});
test('Easy rolls is NOT_APPLICABLE (listed apart from unavailable); Medium/Hard rolls stay objects', () => {
  const r = easy({ room: 3 }, {}, {});
  assert.equal(r.event.rolls, NOT_APPLICABLE); assert.deepEqual(r.notApplicable, ['event.rolls']); assert.ok(!r.unavailable.includes('event.rolls'));
});
test('Easy swap after a NON-terminal catch: G2 unavailable only if G2 could have swapped; a terminal catch keeps it exact', () => {
  // G2 stood on the destination 6 (could have swapped), caught, catches 1 < 3: G2 post pos is its home -> unknown
  const a = easy({ room: 3, pos: [8, 6, 3] }, { catches: 1, pos: [5, 7, 4] }, { catches: 1 });
  assert.equal(a.event.swap, UNAVAILABLE); assert.ok(a.unavailable.includes('event.swap')); assert.equal(a.event.catchers, UNAVAILABLE);
  // G2 elsewhere: provably not a swap guard, swap stays exact
  const b = easy({ room: 3, pos: [8, 5, 3] }, { catches: 1, pos: [6, 7, 4] }, { catches: 1 });
  assert.deepEqual(b.event.swap, []);
  // terminal catch (3rd): G2 not relocated, its post position is its placement: G2 left 6 for 3 = swap
  const c = easy({ room: 3, catches: 2, pos: [8, 6, 3] }, { catches: 3, pos: [5, 3, 4] }, { catches: 3, status: 2 });
  assert.deepEqual(c.event.swap, [1]); assert.deepEqual(c.event.catchers, [1]);
});
test('Easy lockdown + caught: catchers UNAVAILABLE (G1b placement is not stored); swap unaffected', () => {
  const r = easy({ room: 3, alert: 3, pos: [6, 5, 1] }, { catches: 1, alert: 3, pos: [3, 7, 4] }, { catches: 1, alert: 3 });
  assert.equal(r.event.catchers, UNAVAILABLE); assert.deepEqual(r.event.swap, [0]);
});

// ------------------------------------------------------------------ item 4: sim vectors, every row
const unpackState = (a) => ({ room: a[0], catches: a[3], alert: a[4], stun: a[6] | (a[7] << 1) | (a[8] << 2), pos: [a[9], a[10], a[11]], status: a[14], opening: a[15] });
function rowInputs(v) {
  const e = v.events, sb = unpackState(v.state_before), sa = unpackState(v.state_after);
  const placed = [0, 1, 2, 3].map((g) => (e[43 + 3 * g] ? e[43 + 3 * g + 1] : null));
  const lock = [11, 12, 13].map((i) => e[i]);
  return { e, sb, sa, placed, top: [e[11], e[12], e[13]], confident: [e[21], e[22], e[23]].map(Boolean), dest: e[4], lock };
}
function collect() {
  const rows = [];
  const r1 = load('rules.json').vectors.filter((v) => !v.illegal && v.events);
  r1.forEach((v) => rows.push({ src: 'rules.json', mode: 0, map: v.map, id: v.id, v }));
  load('modes_rules.json').vectors.forEach((v) => rows.push({ src: 'modes_rules.json', mode: v.mode, map: 0, id: v.id, v }));
  return rows;
}
const ROWS = collect();
const stats = {};
const stat = (k, m, f) => { stats[k] ??= { easy: 0, medium: 0, hard: 0 }; stats[k][NUMS[m]] += f; };

test('VECTORS A: swap_mask and catchers_mask from (pre, dest, placed) match EVERY row exactly, per mode (oracle placements, all maps)', () => {
  let swapPos = 0;
  for (const r of ROWS) {
    const { e, sb, placed, dest } = rowInputs(r.v);
    const c = catcherGuards({ preRoom: sb.room, dest, prePos: sb.pos, placed, move: r.v.move });
    const label = `${r.src}#${r.id} mode ${r.mode}`;
    assert.deepEqual(c.unknown, [], label);
    assert.equal(maskOf(c.swap.guards), e[9], `${label} swap_mask`);
    assert.equal(maskOf(c.guards), e[8], `${label} catchers_mask`);
    stat('rows', r.mode, 1); if (e[9]) { stat('swapPositive', r.mode, 1); swapPos++; } if (e[8]) stat('caughtRows', r.mode, 1);
  }
  assert.ok(swapPos > 0);
});

test('VECTORS B: end-to-end buildEvent from (pre, post, TurnResolved, TurnDetail | briefing) matches every house row', () => {
  let exactEasy = 0, unavSwap = 0, unavCatch = 0, nearChecked = 0, nearPos = 0, swapPosMH = 0, swapPosEasy = 0, swapPosEasyExact = 0, houseRows = 0, g2PostIsPlaced = 0;
  for (const r of ROWS) {
    if (r.map !== 0) continue;
    houseRows++;
    const v = r.v, { e, sb, sa, placed, top, confident } = rowInputs(v);
    const label = `${r.src}#${r.id} mode ${r.mode}`;
    const mkRun = (s) => ({ ...run(), room: s.room, catches: s.catches, alert: s.alert, stun: s.stun, pos: s.pos, status: s.status, opening: s.opening });
    const pre = { run: { ...mkRun(sb), turn: v.state_before[2] }, playMode: r.mode, shown: 3 }, post = { run: { ...mkRun(sa), opening: sa.opening }, playMode: r.mode, shown: 3 };
    const t = { runId: 1, turn: v.state_before[2], move: v.move, status: sa.status, room: sa.room, catches: sa.catches, alert: sa.alert };
    let detail = null, preBrief = { top, confident };
    if (r.mode !== 0) {
      detail = { turn: 0, playMode: r.mode, shown: 3, stunNew: [e[5], e[6], e[7]].map(Boolean), catchers: [0, 1, 2, 3].filter((g) => (e[8] >> g) & 1), near: !!e[1], randPlaced: [], placed: [0, 1, 2, 3].map((g) => (e[43 + 3 * g] ? e[43 + 3 * g + 1] : 255)), planned: [], topFinal: v.top_final, rolls: v.rolls };
      preBrief = null;
    }
    const { event, unavailable } = buildEvent({ pre, post, tr: t, detail, preBrief });
    assert.equal(event.dest, e[4], `${label} dest`);
    assert.equal(event.caught, !!e[0], `${label} caught`);
    assert.equal(event.status, ['active', 'escaped', 'caught', 'timeout'][sa.status], `${label} status`);
    const truthSwap = e[9], truthCatch = e[8];
    if (r.mode !== 0) {
      assert.equal(maskOf(event.swap), truthSwap, `${label} swap`);
      assert.equal(maskOf(catcherGuards({ preRoom: sb.room, dest: e[4], prePos: sb.pos, move: v.move, placed: detail.placed.map((x) => (x === 255 ? null : x)) }).guards), truthCatch, `${label} catchers (derived == chain)`);
      assert.deepEqual(unavailable, [], label);
      if (truthSwap) swapPosMH++;
      continue;
    }
    // ---- Easy: only what the chain shows
    assert.equal(event.rolls, NOT_APPLICABLE);
    assert.equal(typeof event.near, 'boolean', `${label} near known (briefing given)`);
    assert.equal(event.near, !!e[1], `${label} near`); nearChecked++; if (e[1]) nearPos++;
    if (truthSwap) swapPosEasy++;
    // hypotheses behind the derivation, checked against the sim: placed == post pos for guards not stunned and not relocated; stunned = not placed
    for (let g = 0; g < 3; g++) {
      assert.equal(placed[g] === null, !!((sb.stun >> g) & 1), `${label} G${g + 1} placed iff not stunned before`);
      const relocated = g === 1 && e[0] && sa.catches < 3;
      if (placed[g] !== null && !relocated) { assert.equal(sa.pos[g], placed[g], `${label} post pos == placement G${g + 1}`); }
      if (placed[g] !== null && relocated) g2PostIsPlaced += sa.pos[1] === placed[1] ? 1 : 0;
    }
    assert.equal(!!e[27 + 4 * 3], sb.alert === 3, `${label} G1b planned iff alert 3`);
    if (event.swap === UNAVAILABLE) {
      unavSwap++;
      assert.ok(e[0] && sa.catches < 3 && !((sb.stun >> 1) & 1) && sb.pos[1] === e[4] && e[4] !== sb.room, `${label} swap unavailable only for the relocated-G2 case`);
    } else { assert.equal(maskOf(event.swap), truthSwap, `${label} swap`); if (truthSwap) swapPosEasyExact++; }
    if (event.catchers === UNAVAILABLE) {
      unavCatch++;
      assert.ok(e[0] && (sb.alert === 3 || (sa.catches < 3 && !((sb.stun >> 1) & 1))), `${label} catchers unavailable only for lockdown / relocated G2`);
    } else { assert.equal(maskOf(event.catchers), truthCatch, `${label} catchers`); exactEasy++; }
  }
  console.log(`# C5 vectors: ${ROWS.length} rows total (house ${houseRows}); per mode ${JSON.stringify(stats.rows)}; caught rows ${JSON.stringify(stats.caughtRows)}; swap-positive ${JSON.stringify(stats.swapPositive)}`);
  console.log(`# Easy: near checked ${nearChecked} (near=true ${nearPos}); catchers exact ${exactEasy}, unavailable ${unavCatch}; swap-positive ${swapPosEasy} (exact ${swapPosEasyExact}), swap unavailable ${unavSwap}; Medium/Hard swap-positive ${swapPosMH}`);
  assert.ok(nearChecked >= 100 && nearPos > 0 && swapPosMH > 0 && swapPosEasyExact > 0 && unavSwap >= 0);
});

// ------------------------------------------------------------------ C5b (Codex r53)
const NO_DETAIL = null;
const evOf = (o) => buildEvent({ pre: view({}, { room: 3 }), post: view({}, { room: 3 }), tr: tr({ move: 3, catches: 1, status: 2 }), detail: NO_DETAIL, preBrief: { top: [0, 0, 0], confident: [false, false, false] }, ...o });

// F1 --- the reveal event's status is rescue_pending when the receipt holds RescueOffered for THIS run and THIS (pre-move) turn
test('F1: RescueOffered for this run/turn + post PENDING -> event rescue_pending (TurnResolved says caught)', () => {
  const { event } = evOf({ post: view({}, { room: 3, status: 4, catches: 1 }), offered: { runId: 1, turn: 0, catches: 1 } });
  assert.equal(event.status, 'rescue_pending'); assert.equal(event.caught, true);
});
test('F1: offer + same-block payRescue (post ACTIVE, same runId) -> event still rescue_pending', () => {
  const { event } = evOf({ post: view({}, { room: 3, status: 0, catches: 1 }), offered: { runId: 1, turn: 0, catches: 1 } });
  assert.equal(event.status, 'rescue_pending');
});
test('F1: terminal catch (no offer) -> caught; an offer for another run or turn does not count', () => {
  assert.equal(evOf({ offered: null }).event.status, 'caught');
  assert.equal(evOf({ offered: { runId: 2, turn: 0, catches: 1 } }).event.status, 'caught');
  assert.equal(evOf({ offered: { runId: 1, turn: 5, catches: 1 } }).event.status, 'caught');
});
test('F1 (adapter): offer log + same-block pay -> event rescue_pending while the tail run is active', async () => {
  const { a, salt } = revealSetup({ postRunId: 1, status: 2, catches: 1, offer: true });
  const out = await a.reveal(ADDR.player, 'A', salt);
  assert.equal(out.event.status, 'rescue_pending'); assert.equal(out.run.status, 'active');
});

// F2 --- the pre snapshot must be THIS turn of THIS run
test('F2: matching pre (runId + turn) -> exact from/caught/swap', () => {
  const { event, unavailable } = evOf({ pre: view({}, { room: 3, turn: 0, runId: 1 }) });
  assert.equal(event.from, 3); assert.equal(event.caught, true); assert.deepEqual(event.swap, []); assert.ok(!unavailable.includes('event.swap'));
});
for (const [name, pre] of [['wrong pre runId', { runId: 0, turn: 0 }], ['wrong pre turn', { runId: 1, turn: 1 }]]) {
  test(`F2: ${name} -> pre-derived fields UNAVAILABLE, no concrete values`, () => {
    const { event, unavailable } = evOf({ pre: view({}, { room: 3, ...pre }) });
    for (const k of ['from', 'caught', 'swap', 'near', 'dest']) { assert.equal(event[k], UNAVAILABLE, k); assert.ok(unavailable.includes('event.' + k), k); }
    assert.equal(event.catches, 1); assert.equal(event.status, 'caught');      // log facts stay exact
  });
}
test('F2: wrong pre turn, Medium/Hard: TurnDetail facts stay, pre-derived swap is UNAVAILABLE', () => {
  const detail = { turn: 0, playMode: 1, shown: 3, stunNew: [false, false, false], catchers: [0], near: false, randPlaced: [], placed: [3, 255, 255, 255], planned: [], topFinal: [0, 0, 0], rolls: [65536, 65536, 65536] };
  const { event } = buildEvent({ pre: view({ playMode: 1 }, { room: 3, turn: 2 }), post: view({ playMode: 1 }, { room: 3 }), tr: tr({ move: 3, catches: 1, status: 2 }), detail, preBrief: null });
  assert.deepEqual(event.catchers, [0]); assert.equal(event.swap, UNAVAILABLE); assert.equal(event.from, UNAVAILABLE);
});

// F3 --- cold replay: the Engine address is resolved BEFORE the receipt logs are parsed
const eIface = new Interface(ABI.Engine);
const packDetail = ({ playMode, catchers = [], placed = [0, 0, 0, 0] }) => {
  let p = BigInt(playMode) << 8n;
  for (const g of catchers) p |= 1n << BigInt(15 + g);
  placed.forEach((x, g) => { p |= BigInt(x) << BigInt(24 + 8 * g); });
  for (let g = 0; g < 3; g++) p |= 65536n << BigInt(86 + 17 * g);   // no rolls (sentinel)
  return p;
};
function coldSetup({ playMode, engineFails = false }) {
  const base = revealSetup({ postRunId: 1, status: 2, catches: 1, playMode });
  const { p } = base;
  const d = eIface.encodeEventLog('TurnDetail', [ADDR.player, 1, packDetail({ playMode, catchers: [0], placed: [6, 255, 255, 255] })]);
  p.logs.push({ address: ADDR.engine, topics: d.topics, data: d.data });
  // the FIRST kernel.engine() read fails (the pinned resolve before parsing); later reads work, so only the missing TurnDetail can show
  if (engineFails) { const real = p.call; let failed = false; p.call = async (tx) => { if (!failed && String(tx.to).toLowerCase() === ADDR.kernel && tx.data.startsWith(kIface.getFunction('engine').selector)) { failed = true; throw new Error('rpc down'); } return real.call(p, tx); }; }
  return base;
}
test('F3: fresh adapter, stored mined MEDIUM reveal, no prior state read -> TurnDetail decoded', async () => {
  const { a, salt } = coldSetup({ playMode: 1 });
  const out = await a.reveal(ADDR.player, 'A', salt);
  assert.equal(out.decodeError, undefined);
  assert.deepEqual(out.event.catchers, [0]); assert.deepEqual(out.event.pos, { 0: 6 });
  assert.notEqual(out.event.rolls, NOT_APPLICABLE);
});
test('F3: engine read fails on a Medium run -> detail-derived fields UNAVAILABLE, never Easy semantics', async () => {
  const { a, salt } = coldSetup({ playMode: 1, engineFails: true });
  const out = await a.reveal(ADDR.player, 'A', salt);
  assert.ok(out.event, 'an event is still built'); assert.equal(out.decodeError, undefined);
  for (const k of ['catchers', 'near', 'rolls', 'pos', 'stunned']) assert.equal(out.event[k], UNAVAILABLE, k);
});
test('F3: Medium/Hard run without a TurnDetail -> detail-derived fields UNAVAILABLE (buildEvent)', () => {
  const { event, unavailable } = buildEvent({ pre: view({ playMode: 2 }, { room: 3 }), post: view({ playMode: 2 }, { room: 3 }), tr: tr({ move: 3, catches: 1, status: 2 }), detail: null, preBrief: null });
  for (const k of ['catchers', 'near', 'rolls', 'pos', 'stunned', 'swap', 'top_final', 'T_final']) { assert.equal(event[k], UNAVAILABLE, k); assert.ok(unavailable.includes('event.' + k), k); }   // r54: top/T use the marker too, never null
});

// Headless run: spawns sim/ui_fake_server.py, plays easy/medium/hard through createGame + fakeAdapter.
import { spawn } from 'node:child_process';
import net from 'node:net';
import assert from 'node:assert/strict';
import { fileURLToPath } from 'node:url';
import path from 'node:path';
import { createGame, keccak256, toHex, commitHash, GameError } from '../chain.js';
import { fakeAdapter } from '../adapters/fake.js';
import { devPlayerKey, isLoopback, ANVIL_KEY_2, realAdapter } from '../adapters/real.js';
import { idxs, markerView, fieldText, roomText, guessView, cardLines, gateAction, weiText, nextStep, liveStep, guarded, guardPlanText, reachableGuards, typicalTurnRange, streakText, boardRank, bribeStreakLine, endStreakLine } from '../format.js';

const simDir = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../sim');
const freePort = () => new Promise((res) => { const s = net.createServer().listen(0, '127.0.0.1', () => { const p = s.address().port; s.close(() => res(p)); }); });
const memStorage = () => { const m = new Map(); return { getItem: (k) => (m.has(k) ? m.get(k) : null), setItem: (k, v) => m.set(k, String(v)), removeItem: (k) => m.delete(k), keys: () => [...m.keys()] }; };

// ---- S34 streak / board text (format.js): the Kernel's board rule, the bribe revenue line, the end line
{
  const P = '0x' + '5a'.repeat(20), Q = '0x' + '0b'.repeat(20);
  const ent = (scores, who = {}) => ({ entries: scores.map((sc, i) => ({ rank: i + 1, player: who[i] || '0x' + String(i + 1).padStart(40, 'f'), score: sc })) });
  assert.equal(streakText(255), '255+'); assert.equal(streakText(254), '254');
  // ties: behind every other entry >= score
  assert.deepEqual(boardRank(ent([9, 7, 7]), P, 7, 0), { listed: null, wouldBe: 4 });
  assert.deepEqual(boardRank(ent([9, 7, 7]), P, 8, 0), { listed: null, wouldBe: 2 });
  // full board: equal to the last = off; above it = rank 10
  const full = ent([10, 9, 8, 7, 6, 5, 4, 3, 2, 1]);
  assert.deepEqual(boardRank(full, P, 1, 0), { listed: null, wouldBe: null });
  assert.deepEqual(boardRank(full, P, 2, 0), { listed: null, wouldBe: 10 });
  // not a new best: never "would be"; listed (case-insensitive address) is reported, the player's own entry is not counted ahead
  assert.deepEqual(boardRank(ent([9, 4], { 1: P.toUpperCase().replace('0X', '0x') }), P, 5, 5), { listed: 2, wouldBe: null });
  assert.deepEqual(boardRank(ent([9, 4], { 1: P }), P, 5, 4), { listed: 2, wouldBe: 2 });
  assert.deepEqual(boardRank(ent([9, 4], { 0: P }), P, 10, 9), { listed: 1, wouldBe: 1 });
  // reads from different blocks (board newer than the streak): the player's own entry is never counted ahead of them
  assert.deepEqual(boardRank(ent([9, 6], { 1: P }), P, 5, 4), { listed: 2, wouldBe: 2 });
  // bribe line: none without a streak; rank only when listed or when the next escape gets on
  assert.equal(bribeStreakLine('easy', 0, '0.0001', full, P, 0), null);
  assert.equal(bribeStreakLine('hard', 3, '0.0002', full, P, 5), 'Your 3-win Hard streak ends here. Pay 0.0002 OKB to keep it alive.');
  assert.equal(bribeStreakLine('hard', 3, '0.0002', ent([9, 2]), P, 3), 'Your 3-win Hard streak ends here. Pay 0.0002 OKB to keep it alive (next escape: #2 on the Hard board).');
  assert.equal(bribeStreakLine('easy', 4, '0.0001', ent([9, 7, 4], { 2: P }), P, 4), 'Your 4-win Easy streak ends here. Pay 0.0001 OKB to keep it alive (#3 on the Easy board).');   // the next escape keeps #3
  assert.equal(bribeStreakLine('easy', 4, '0.0001', ent([9, 4, 4], { 1: Q, 2: P }), P, 4), 'Your 4-win Easy streak ends here. Pay 0.0001 OKB to keep it alive (next escape: #2 on the Easy board).');
  assert.equal(bribeStreakLine('easy', 2, '0.0001', ent([9, 7, 6], { 1: P }), P, 7), 'Your 2-win Easy streak ends here. Pay 0.0001 OKB to keep it alive (#2 on the Easy board).');
  assert.equal(bribeStreakLine('medium', 255, '1', full, P, 255), 'Your 255+-win Medium streak ends here. Pay 1 OKB to keep it alive.');
  assert.equal(endStreakLine('easy', { cur: 3, best: 5 }, ent([9, 5], { 1: P }), P), 'Easy streak 3 · best 5 · #2 on the board');
  assert.equal(endStreakLine('hard', { cur: 0, best: 2 }, ent([9]), P), 'Hard streak 0 · best 2');
  assert.equal(endStreakLine('hard', null, ent([9]), P), null);
  // Codex r-f5bab3da: an unreadable board gives no rank (never "#1"); hostile rows are ignored, never thrown on
  assert.deepEqual(boardRank({}, P, 5, 0), { listed: null, wouldBe: null });
  assert.deepEqual(boardRank(null, P, 5, 0), { listed: null, wouldBe: null });
  assert.equal(bribeStreakLine('easy', 3, '1', {}, P, 3), 'Your 3-win Easy streak ends here. Pay 1 OKB to keep it alive.');
  assert.deepEqual(boardRank({ entries: [null, 7, { rank: 1, player: Q, score: 9 }] }, P, 5, 0), { listed: null, wouldBe: 2 });
  assert.equal(endStreakLine('easy', { cur: 1, best: 1 }, { entries: [null] }, P), 'Easy streak 1 · best 1');
  void Q;
  console.log('S34 streak / board text ok');
}

// keccak vectors
assert.equal(toHex(keccak256(new Uint8Array(0))), '0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470');
assert.equal(toHex(keccak256(new TextEncoder().encode('abc'))), '0x4e03657aea45a94fc7d47ba826c8d667c0d1e6e33a64a036ec44f58fa12d6c45');
assert.equal(toHex(keccak256(new Uint8Array(200).fill(0x61))).length, 66);   // multi-block path runs
console.log('keccak vectors ok');

// ---- markers are strings, never numbers or rooms (format.js is what app.js renders through)
{
  const names = ['Cell', 'Hall', 'Kitchen', 'Engine Room', 'Yard', 'Office', 'West Stairs', 'East Stairs', 'West Gate', 'East Gate'];
  assert.deepEqual(markerView('unavailable'), { text: '-', title: 'not recorded on chain' });
  assert.deepEqual(markerView('not_applicable'), { text: 'n/a' });
  assert.equal(markerView(3), null);
  assert.equal(fieldText('unavailable'), '-'); assert.equal(fieldText('not_applicable'), 'n/a'); assert.equal(fieldText(0), '0');
  assert.deepEqual(idxs('unavailable'), []); assert.deepEqual(idxs('not_applicable'), []);
  assert.deepEqual(idxs([false, true, true]), [1, 2]); assert.deepEqual(idxs([0, 2]), [0, 2]); assert.deepEqual(idxs(null), []); assert.deepEqual(idxs(1), [1]);
  assert.equal(roomText(names, 'unavailable'), '-'); assert.equal(roomText(names, 'not_applicable'), 'n/a'); assert.equal(roomText(names, 4), 'Yard'); assert.equal(roomText(names, 77), '?');
  // marker fields on a card: no "G..", no number, a "-" with the tooltip
  const L = cardLines({ caught: true, catchers: 'unavailable', stunned: 'unavailable' }, { lives: 2, status: 'active' });
  assert.deepEqual(L.map((l) => l.t), ['Caught by a guard. Back to the Cell, 2 lives left', 'Stunned: -']);
  assert.ok(L.every((l) => l.title === 'not recorded on chain'));
  assert.deepEqual(cardLines({ caught: false, catchers: [], stunned: [false, true, false] }, { status: 'active' }).map((l) => l.t), ['Clean move', 'G2 stunned']);
  assert.deepEqual(cardLines({ caught: true, catchers: [0, 2] }, { lives: 1 }).map((l) => l.t), ['Caught by G1 and G3. Back to the Cell, 1 life left']);
  assert.equal(guardPlanText({ stun: 2, pos: [0, 1, 2] }, 1, null, names), 'Stunned · skips this turn');
  assert.equal(guardPlanText({ stun: 2, pos: [0, 1, 2] }, 0, null, names), 'Cell · next move hidden');
  assert.equal(guardPlanText({ pos: [0, 1, 2] }, 2, { room: 2, num: 3, den: 4 }, names), 'Plans to stay · 75% placement');
  assert.deepEqual(reachableGuards({ pos: [4, 5, 6], stun: 2 }, 5), [0, 2]);
  assert.equal(cardLines({ move: 'H', dest: 0, caught: false, pos: {0: 0} }, { lives: 2 }, names, 0)[1].t,
    'A guard entered while you held.');
  assert.equal(cardLines({}, { status: 'escaped', room: 9 }, names)[0].t, 'Escaped through the East Gate');
  assert.equal(typicalTurnRange([2, 3, 4]), null);
  assert.deepEqual(typicalTurnRange([10, 18, 3, 7, 11, 12, 9, 14, 20, 8]), [8, 14]);
  const capture = { caught: true, catchers: [1], dest: 1 };
  const active = { lives: 2, status: 'active' };
  assert.equal(cardLines({ ...capture, swap: [] }, active, ['Cell', 'Hall'])[0].t,
    'Caught in the Hall by G2. Back to the Cell, 2 lives left');
  assert.equal(cardLines({ ...capture, swap: [1] }, active, ['Cell', 'Hall'])[0].t,
    'Caught crossing paths by G2. Back to the Cell, 2 lives left');
  assert.equal(cardLines({}, { status: 'escaped' })[0].t, 'Michael reached the gate');
  for (const stairs of [6, 7]) {
    assert.equal(gateAction(stairs, 0, 'A'), 'Open gate');
    assert.equal(gateAction(stairs, 1, 'A'), 'Exit through the gate');
    assert.equal(gateAction(stairs, 1, 'S'), null);
    assert.equal(gateAction(stairs, 'unavailable', 'A'), null);
  }
  assert.equal(gateAction(5, 0, 'A'), null);
  assert.deepEqual(cardLines({ opening: 1 }, { status: 'active' }), [{ t: 'Gate open. Advance again to escape.' }]);
  assert.deepEqual(cardLines({ opening: 'unavailable' }, { status: 'active' }), [{ t: 'Move resolved' }]);
  // top_final holds MOVE ids (0..3 = A/R/S/H); the room a hidden guard picked is T_final
  const E = { top_final: [0, 1, 3], T_final: [5, 6, 7] };
  assert.equal(guessView(E, 0, names).text, '→ Office'); assert.equal(guessView(E, 1, names).text, '→ West Stairs'); assert.equal(guessView(E, 2, names).text, '→ East Stairs');
  assert.deepEqual(guessView({ T_final: 'unavailable', top_final: 'unavailable' }, 0, names), { text: '→ -', title: 'not recorded on chain' });
  assert.deepEqual(guessView({ T_final: ['unavailable', 2, 3] }, 0, names), { text: '→ -', title: 'not recorded on chain' });
  assert.equal(guessView({ top_final: [0, 1, 2] }, 0, names), null);   // move ids alone never become a room
  assert.equal(weiText('50000000000000000'), '0.05'); assert.equal(weiText('3000000000000000000'), '3'); assert.equal(weiText('x'), '?');
  console.log('markers + T_final/top_final formatter ok');
}
// ---- wallet stub: the dev identity needs ?dev=1 AND a loopback rpc, otherwise null (Start shows "Connect wallet", disabled)
assert.equal(devPlayerKey('?dev=1', 'http://127.0.0.1:8545'), ANVIL_KEY_2);
assert.equal(devPlayerKey('?dev=1', 'http://localhost:8545'), ANVIL_KEY_2);
assert.equal(devPlayerKey('?dev=1', 'https://rpc.xlayer.tech'), null);
assert.equal(devPlayerKey('?dev=1', 'http://127.0.0.1.evil.com:8545'), null);
assert.equal(devPlayerKey('', 'http://127.0.0.1:8545'), null);
assert.equal(devPlayerKey('?dev=0', 'http://127.0.0.1:8545'), null);
assert.equal(isLoopback('not a url'), false);
console.log('dev gate ok');
// ---- createGame on an adapter with commitHash + ensureReady (the real shape): it hashes through the adapter and never calls think()
{
  const log = [];
  const mem = memStorage();
  const stub = {
    commitHash: async (p, r, t, m, s) => { log.push('hash'); return '0x' + 'cd'.repeat(32); },
    commit: async (p, h) => { log.push('commit:' + h.slice(0, 6)); return { commitBlock: 1 }; },
    ensureReady: async () => { log.push('ready'); return { ok: true, readyMask: 7 }; },
    think: async () => { throw new Error('think() must not be called on the real path'); },
    reveal: async () => { log.push('reveal'); return { ok: true, revealed: true, decodeError: { code: 'network' }, retryDecode: async () => ({ event: {}, run: { turn: 1 }, briefing: null }) }; },
    startRun: async () => ({ runId: 1, briefing: { turn: 0, legal: [{ move: 'A' }] } }),
  };
  const phases = [];
  const g = createGame({ adapter: stub, storage: mem, player: '0x' + '11'.repeat(20), onPhase: (e) => phases.push(e) });
  await g.startRun('easy');
  const res = await g.play('A');
  assert.deepEqual(log, ['hash', 'commit:0xcdcd', 'ready', 'reveal']);
  assert.ok(res.decodeError && typeof res.retryDecode === 'function', 'decode failure is a result, not an error');
  assert.equal(mem.keys().filter((k) => k.startsWith('ogx:salt:')).length, 0, 'mined reveal: salt cleared, never re-revealed');
  assert.ok(phases.some((e) => e.phase === 'thinking' && e.ready && e.ready.every(Boolean)), 'readyMask 7 -> Guards 3/3');
  const r2 = await res.retryDecode();
  assert.ok(r2.event && r2.run.turn === 1);
  assert.equal(log.filter((x) => x === 'reveal').length, 1);
  console.log('createGame real-shape (commitHash, ensureReady, decodeError) ok');
}

// ---- U1b tests (code review r63)
{
  const PL = '0x' + '22'.repeat(20);
  const fakeFactory = (seen) => (cfg) => { seen.cfg = cfg; return { _identity: () => ({ player: cfg.playerKey ? '0xDEV' : cfg.player, sessionKey: '0xS' }), health: async () => ({ ok: true }) }; };
  // 4: ANY browser-supplied key needs ?dev=1 AND a loopback rpc (the factory itself, not just the helper)
  for (const [search, rpc, key, want] of [
    ['', 'https://rpc.xlayer.tech', ANVIL_KEY_2, 'stub'], ['', 'http://127.0.0.1:8545', ANVIL_KEY_2, 'stub'], ['?dev=1', 'https://rpc.xlayer.tech', ANVIL_KEY_2, 'stub'],
    ['?dev=1', 'http://127.0.0.1:8545', ANVIL_KEY_2, 'dev'], ['?dev=1', 'http://127.0.0.1:8545', undefined, 'dev'],
  ]) {
    const seen = {};
    const a = await realAdapter({ rpcUrl: rpc, search, playerKey: key }, { chainAdapter: fakeFactory(seen) });
    assert.equal(a.wallet, want, `${search} ${rpc} key=${!!key}`);
    if (want === 'stub') assert.ok(!seen.cfg.playerKey, 'a stub identity never carries a key');
  }
  { const seen = {}; const a = await realAdapter({ rpcUrl: 'https://rpc.xlayer.tech', search: '' }, { chainAdapter: fakeFactory(seen), testPlayerKey: '0x' + '33'.repeat(32) }); assert.equal(a.wallet, 'dev'); assert.equal(seen.cfg.playerKey, '0x' + '33'.repeat(32)); }
  {
    const values = new Map();
    const storage = {
      getItem: key => values.get(key) ?? null,
      setItem: (key, value) => values.set(key, value),
      removeItem: key => values.delete(key),
    };
    const local = { rpcUrl: 'http://127.0.0.1:8545', search: '?dev=1', storage };
    const seen = {};
    const open = async instanceId => {
      await realAdapter(local, {
        chainAdapter: fakeFactory(seen),
        fetchRpc: async (_, request) => {
          assert.equal(JSON.parse(request.body).method, 'anvil_metadata');
          return { ok: true, json: async () => ({ result: { instanceId } }) };
        },
      });
      return seen.cfg.storage;
    };
    storage.setItem('pending', 'unscoped transaction');
    (await open('first')).setItem('pending', 'first fork transaction');
    assert.equal((await open('first')).getItem('pending'), 'first fork transaction');
    assert.equal((await open('second')).getItem('pending'), null);
    assert.equal(storage.getItem('pending'), 'unscoped transaction');
    await realAdapter({ ...local, rpcUrl: 'https://rpc.xlayer.tech' }, {
      chainAdapter: fakeFactory(seen),
      fetchRpc: async () => assert.fail('mainnet must never request Anvil metadata'),
    });
    assert.equal(seen.cfg.storage, storage);
  }
  // Injected wallets connect on demand and use a fresh click token for each wallet request.
  {
    const calls = [];
    const injectedWallet = { request() { throw new Error('adapter must delegate prompts to the client'); } };
    let sequence = 0;
    const a = await realAdapter({ injectedWallet, bribes: PL, rpcUrl: 'https://rpc.xlayer.tech' }, {
      chainAdapter: (cfg) => {
        assert.equal(cfg.walletProvider, injectedWallet);
        assert.equal(cfg.playerKey, undefined);
        return {
          gesture: () => ++sequence,
          connect: async (gesture) => { calls.push(['connect', gesture]); return { player: PL }; },
          fund: async (gesture, opts) => { calls.push(['fund', gesture, opts.mode]); },
          startRun: async (who, mode, set, opts) => { calls.push(['start', who, mode, set, opts.gesture]); return { briefing: {} }; },
          payRescue: async (who, runId, opts) => { calls.push(['pay', who, runId, opts]); },
          forfeit: async (who, runId, turn, opts) => { calls.push(['forfeit', who, runId, turn, opts.gesture]); },
        };
      },
    });
    const offer = { runId: 4, deadline: 900, price: '100' };
    assert.equal(a.player, null);
    assert.equal(a.canPayRescue, false);
    await assert.rejects(() => a.payRescue(PL, offer), (error) => error.code === 'user_rejected');
    assert.deepEqual(calls, []);
    await a.connect();
    assert.equal(a.player, PL);
    assert.equal(a.canPayRescue, true);
    await a.fund('hard');
    await a.startRun(PL, 'hard', 0);
    await a.payRescue(PL, offer);
    await a.forfeit(PL, 4, 8);
    assert.deepEqual(calls, [
      ['connect', 1], ['fund', 2, 'hard'], ['start', PL, 'hard', 0, 3],
      ['pay', PL, 4, { expectedOffer: offer, gesture: 4 }], ['forfeit', PL, 4, 8, 5],
    ]);
    console.log('injected wallet: explicit connect, fund, start, pay and forfeit gestures');
  }
  // 2: what to do after a reveal: an ACTIVE run with no briefing is a prep problem, never a game over
  assert.equal(nextStep({ status: 'active' }, { status: 'active' }), 'render');
  assert.equal(nextStep({ status: 'active' }, null), 'prep');
  assert.equal(nextStep({ status: 'rescue_pending' }, null), 'rescue');
  for (const st of ['escaped', 'caught', 'timeout']) assert.equal(nextStep({ status: st }, null), 'end');
  assert.equal(nextStep({ status: 'weird' }, null), 'reload');
  // 6: unknown facts are never affirmative
  const clean = (E) => cardLines(E, { status: 'active' }).map((l) => l.t);
  assert.deepEqual(clean({ caught: false, catchers: [], stunned: [] }), ['Clean move']);
  assert.ok(!clean({ caught: false, catchers: 'unavailable', stunned: [] }).includes('Clean move'));
  assert.ok(!clean({ caught: false, catchers: [], stunned: 'unavailable' }).includes('Clean move'));
  assert.ok(!clean({}).includes('Clean move'));
  const dl = cardLines({ caught: false, catchers: [], stunned: [], dest: 'unavailable' }, { status: 'active' });
  assert.ok(dl.some((l) => l.t === 'Moved to: -' && l.title === 'not recorded on chain'));
  assert.ok(!dl.some((l) => l.t === 'Clean move'));
  // 1/2/3/5 on createGame
  const mem = () => memStorage();
  const base = (o = {}) => ({
    commitHash: async () => '0x' + 'cd'.repeat(32), commit: async () => ({ commitBlock: 1 }), ensureReady: async () => ({ ok: true, readyMask: 7 }),
    reveal: async () => ({ event: {}, run: { turn: 1, status: 'active' }, briefing: null }),
    startRun: async () => ({ runId: 1, briefing: { turn: 0, runId: 1, legal: [{ move: 'A' }] } }), ...o,
  });
  // 1: active run, briefing null, commit sent, forecasts missing -> recover resumes from the durable seal (never null)
  {
    const log = [];
    const a = base({
      run: async () => ({ briefing: null, run: { runId: 7, turn: 3, status: 'active' } }),
      sealedMove: async () => ({ runId: 7, turn: 3, move: 'S', salt: '0x' + 'ab'.repeat(32) }),
      reveal: async (p, mv, salt) => { log.push(['reveal', mv, salt]); return { event: { move: mv }, run: { turn: 4, status: 'active' }, briefing: null }; },
      ensureReady: async () => { log.push('ready'); return { ok: true, readyMask: 7 }; },
    });
    const g = createGame({ adapter: a, storage: mem(), player: PL, backoffMs: 1 });
    const r = await g.recover();
    assert.ok(r && r.event.move === 'S', 'recover resumes without a briefing');
    assert.deepEqual(log, ['ready', ['reveal', 'S', '0x' + 'ab'.repeat(32)]]);
    // no seal and nothing committed -> nothing to resume (the UI then retries prep, it never starts over)
    const g2 = createGame({ adapter: { ...a, sealedMove: async () => null }, storage: mem(), player: PL, backoffMs: 1 });
    assert.equal(await g2.recover(), null);
    // a seal of ANOTHER turn is not this turn's
    const g3 = createGame({ adapter: { ...a, sealedMove: async () => ({ runId: 7, turn: 2, move: 'S', salt: '0x' + 'ab'.repeat(32) }) }, storage: mem(), player: PL, backoffMs: 1 });
    assert.equal(await g3.recover(), null);
  }
  // 2: startRun mined but prep failed -> null briefing, no throw; prepare() retries prep and reloads the briefing
  {
    let prepOk = false;
    const a = base({
      startRun: async () => ({ runId: 1, briefing: null, run: { runId: 1, turn: 0, status: 'active' } }),
      ensureReady: async () => { if (!prepOk) throw new GameError('chip_busy', 'x'); return { ok: true, readyMask: 7 }; },
      run: async () => ({ briefing: prepOk ? { turn: 0, runId: 1, status: 'active', legal: [] } : null, run: { runId: 1, turn: 0, status: 'active' } }),
    });
    const g = createGame({ adapter: a, storage: mem(), player: PL, backoffMs: 1 });
    assert.equal(await g.startRun('easy'), null);
    await assert.rejects(g.prepare());
    prepOk = true;
    const B = await g.prepare();
    assert.equal(B.turn, 0);
  }
  // 3: a mined reveal is latched before best-effort cleanup: removeItem throws -> one reveal call, a result, no retry that re-reveals
  {
    let reveals = 0;
    const st = mem(); const rm = st.removeItem; st.removeItem = () => { throw new Error('quota'); };
    const a = base({ reveal: async () => { reveals++; return { event: {}, run: { turn: 1, status: 'active' }, briefing: null }; } });
    const g = createGame({ adapter: a, storage: st, player: PL, backoffMs: 1 });
    await g.startRun('easy');
    const res = await g.play('A');
    assert.ok(res && res.event);
    assert.equal(reveals, 1);
  }
  // 5: declineRescue is bound to the displayed offer's run
  {
    const calls = [];
    const a = base({ rescueOffer: async () => ({ offer: true, runId: 9, expired: false }), declineRescue: async () => { calls.push('decline'); return { run: { status: 'caught' } }; } });
    const g = createGame({ adapter: a, storage: mem(), player: PL });
    await assert.rejects(g.declineRescue(8), (e) => e.code === 'rescue_stale');
    assert.deepEqual(calls, []);
    await assert.rejects(g.declineRescue(9), (e) => e.code === 'rescue_stale');   // S34: no displayed offer named -> refused
    assert.deepEqual(calls, []);
    assert.equal((await g.declineRescue(9, { runId: 9 })).run.status, 'caught');
  }
  // S34: the displayed offer's deadline is part of the binding (same run, a later offer = stale) and reaches the adapter
  {
    const got = [];
    const a = base({ rescueOffer: async () => ({ offer: true, runId: 9, deadline: 1500, expired: false }), declineRescue: async (p, id, off) => { got.push([id, off && off.deadline]); return { run: { status: 'caught' } }; } });
    const g = createGame({ adapter: a, storage: mem(), player: PL });
    await assert.rejects(g.declineRescue(9, { runId: 9, deadline: 1200 }), (e) => e.code === 'rescue_stale');
    assert.deepEqual(got, []);
    await g.declineRescue(9, { runId: 9, deadline: 1500 });
    assert.deepEqual(got, [[9, 1500]]);
  }
  // U1c-1: a committed real turn recovers from the client's canonical seal FIRST; a conflicting UI salt cache is ignored (and reported)
  {
    const SALT_A = '0x' + 'ab'.repeat(32), SALT_S = '0x' + 'cd'.repeat(32);
    const hashed = [], revealed = [];
    const a = base({
      run: async () => ({ briefing: null, run: { runId: 7, turn: 3, status: 'active', committed: true } }),
      sealedMove: async () => ({ runId: 7, turn: 3, move: 'A', salt: SALT_A }),
      commitHash: async (p, r, t, m, s) => { hashed.push([m, s]); return '0x' + 'ee'.repeat(32); },
      reveal: async (p, m, s) => { revealed.push([m, s]); return { event: {}, run: { turn: 4, status: 'active' }, briefing: null }; },
    });
    const st = mem(); st.setItem(`ogx:salt:${PL}:7:3`, JSON.stringify({ move: 'S', salt: SALT_S }));   // tab B overwrote the shared UI cache
    const g = createGame({ adapter: a, storage: st, player: PL, backoffMs: 1 });
    await g.recover();
    assert.deepEqual(hashed, [['A', SALT_A]], 'hash the CANONICAL sealed move, not the UI cache');
    assert.deepEqual(revealed, [['A', SALT_A]]);
    assert.ok(g.debug && g.debug.conflict && g.debug.conflict.cache.move === 'S', 'the ignored cache is reported');
    // no seal, no matching cache, view says committed -> explicit seal_missing, nothing hashed or sent
    const hashed2 = [];
    const g2 = createGame({ adapter: { ...a, sealedMove: async () => null, commitHash: async () => { hashed2.push(1); return '0x'; } }, storage: mem(), player: PL, backoffMs: 1 });
    await assert.rejects(g2.recover(), (e) => e.code === 'seal_missing');
    assert.deepEqual(hashed2, []);
    // no seal but a cache and NOT committed (commit never sent): the cache is the fallback
    const hashed3 = [];
    const st3 = mem(); st3.setItem(`ogx:salt:${PL}:7:3`, JSON.stringify({ move: 'S', salt: SALT_S }));
    const g3 = createGame({ adapter: { ...a, run: async () => ({ briefing: null, run: { runId: 7, turn: 3, status: 'active' } }), sealedMove: async () => null, commitHash: async (p, r, t, m) => { hashed3.push(m); return '0x' + 'ee'.repeat(32); } }, storage: st3, player: PL, backoffMs: 1 });
    await g3.recover();
    assert.deepEqual(hashed3, ['S']);
  }
  // U1c-2: one live-state dispatcher
  assert.equal(liveStep({ run: null, briefing: null }), 'start');
  assert.equal(liveStep({ run: { status: 'active' }, briefing: { status: 'active' } }), 'run');
  assert.equal(liveStep({ run: { status: 'active' }, briefing: null }), 'prep');
  assert.equal(liveStep({ run: { status: 'rescue_pending' }, briefing: null }), 'rescue');
  assert.equal(liveStep({ run: { status: 'caught' }, briefing: null }), 'end');
  // U1c-3: declineRescue hands the displayed run id to the adapter (the signing boundary re-checks it)
  {
    let got;
    const a = base({ rescueOffer: async () => ({ offer: true, runId: 9, expired: false }), declineRescue: async (p, id) => { got = id; return { run: { status: 'caught' } }; } });
    await createGame({ adapter: a, storage: mem(), player: PL }).declineRescue(9, { runId: 9 });
    assert.equal(got, 9);
  }
  // U1d-1: a malformed UI cache is a cache MISS: the canonical seal is read first and wins
  {
    const SALT_A = '0x' + 'ab'.repeat(32), calls = [];
    const a = base({
      run: async () => ({ briefing: null, run: { runId: 7, turn: 3, status: 'active', committed: true } }),
      sealedMove: async () => { calls.push('seal'); return { runId: 7, turn: 3, move: 'A', salt: SALT_A }; },
      reveal: async (p, m, s) => { calls.push(['reveal', m]); return { event: {}, run: { turn: 4, status: 'active' }, briefing: null }; },
    });
    for (const bad of ['{not json', 'null', '"x"', '{"move":1}']) {
      calls.length = 0;
      const st = mem(); st.setItem(`ogx:salt:${PL}:7:3`, bad);
      await createGame({ adapter: a, storage: st, player: PL, backoffMs: 1 }).recover();
      assert.deepEqual(calls, ['seal', ['reveal', 'A']], 'cache ' + bad);
    }
    const thrower = { getItem() { throw new Error('storage gone'); }, setItem() {}, removeItem() {} };
    calls.length = 0;
    await createGame({ adapter: a, storage: thrower, player: PL, backoffMs: 1 }).recover();
    assert.deepEqual(calls, ['seal', ['reveal', 'A']]);
    // U1d-2: committed + no seal: an unverified cache is NEVER hashed
    const hashed = [];
    const st = mem(); st.setItem(`ogx:salt:${PL}:7:3`, JSON.stringify({ move: 'S', salt: '0x' + 'cd'.repeat(32) }));
    const g = createGame({ adapter: { ...a, sealedMove: async () => null, commitHash: async () => { hashed.push(1); return '0x'; } }, storage: st, player: PL, backoffMs: 1 });
    await assert.rejects(g.recover(), (e) => e.code === 'seal_missing');
    assert.deepEqual(hashed, []);
  }
  // U1d-2b: REAL-shaped: the real client adapter (mock chain) reports committed, and recovery then raises seal_missing (no stub-supplied field)
  {
    const { chainAdapter } = await import('../../client/src/index.js');
    const { mockChain, cfg, ADDR } = await import('../../client/test/unit/_mock.mjs');
    const { memoryStorage } = await import('../../client/src/store.js');
    const p = mockChain({ head: 1001, handlers: { engine: () => [ADDR.engine], playerView: (z) => { z[0].run.runId = 1n; z[0].run.status = 0n; z[0].run.committed = true; return z; } } });
    const real = await realAdapter({ ...cfg(p, { unlimitedProvider: true, storage: memoryStorage() }), search: '' }, { chainAdapter });
    assert.equal((await real.run(real.player)).run.committed, true, 'the real run view carries committed');
    const g = createGame({ adapter: real, storage: mem(), player: real.player, backoffMs: 1 });
    await assert.rejects(g.recover(), (e) => e.code === 'seal_missing');
  }
  // U1d-3: a failed live read is routed to the visible read-only retry, never swallowed
  {
    let failed = null;
    await guarded(async () => { throw new Error('rpc down'); }, (e) => { failed = e; });
    assert.equal(failed.message, 'rpc down');
    let ok = false; await guarded(async () => {}, () => { ok = true; }); assert.equal(ok, false);
  }
  // U1e: the Forfeit button forwards the (runId, turn) that produced the seal_missing warning
  {
    let got = null;
    const a = base({ run: async () => ({ briefing: null, run: { runId: 7, turn: 3, status: 'active', committed: true } }), sealedMove: async () => null, forfeit: async (p, rid, t) => { got = [rid, t]; return { run: { status: 'caught' } }; } });
    const g = createGame({ adapter: a, storage: mem(), player: PL, backoffMs: 1 });
    let warn; await g.recover().catch((e) => { warn = e; });
    assert.equal(warn.code, 'seal_missing'); assert.deepEqual([warn.runId, warn.turn], [7, 3]);
    await g.forfeit(warn.runId, warn.turn);
    assert.deepEqual(got, [7, 3]);
  }
  console.log('U1b: gate factory, nextStep, unknown facts, recover/prepare/latch/decline-binding ok');
}
const port = await freePort();
const srv = spawn('uv', ['run', '--no-project', '--with', 'pycryptodome', 'python', 'ui_fake_server.py', String(port)], { cwd: simDir, stdio: ['ignore', 'pipe', 'inherit'] });
let code = 1;
try {
  const base = `http://127.0.0.1:${port}`;
  for (let i = 0; i < 100; i++) {
    try { if ((await fetch(base + '/health')).ok) break; } catch {}
    if (i === 99) throw new Error('server did not start');
    await new Promise((r) => setTimeout(r, 200));
  }
  const adapter = fakeAdapter(base);
  assert.deepEqual(await adapter.health(), { ok: true, reason: 0 });
  let n = 0;
  for (const mode of ['easy', 'medium', 'hard']) {
    const player = '0x' + (0xbeef00 + ++n).toString(16).padStart(40, '0');
    const storage = memStorage();
    const phases = [];
    const game = createGame({ adapter, storage, player, onPhase: (p) => phases.push(p.phase) });
    const m = await game.map();
    assert.equal(m.rooms.length, 10);
    let b = await game.startRun(mode);
    assert.equal(b.mode, mode);
    let last, turns = 0;
    while (b) {
      const mv = b.legal[Math.floor(Math.random() * b.legal.length)].move;
      last = await game.play(mv);       // server 400s bad_reveal if h != keccak(abi.encode(...))
      assert.equal(storage.keys().filter((k) => k.startsWith('ogx:salt:')).length, 0, 'salt cleared');
      b = last.briefing;
      assert.ok(++turns <= 24);
    }
    assert.ok(['escaped', 'caught', 'timeout'].includes(last.run.status));
    assert.ok(last.run.turn <= 24);
    assert.deepEqual(phases.slice(0, 2), ['committing', 'thinking']);
    assert.ok(phases.includes('revealing') && phases.at(-1) === 'resolved');
    const c = await game.career();
    assert.equal(c.runs, 1);
    // S34: the streak of this mode follows the run's end; the board lists the player iff it escaped
    const sv = await game.streaks();
    assert.deepEqual(sv[mode], last.run.status === 'escaped' ? { cur: 1, best: 1 } : { cur: 0, best: 0 });
    assert.equal(sv.lastMode, mode);
    const lb = await game.leaderboard(mode);
    assert.equal(lb.entries.some((e) => e.player === player), last.run.status === 'escaped');
    console.log(`${mode}: ${last.run.status} after ${last.run.turn} turns`);
  }

  // forced think failures: chip_busy is a think that reverted ON CHAIN (gas spent), so it is never resent automatically (product check
  // r-0dab0071 #5): the first failure surfaces at once with a working retry(), and only the user's retry sends again
  {
    const player = '0x' + (0xbeef00 + ++n).toString(16).padStart(40, '0');
    const storage = memStorage();
    const game = createGame({ adapter, storage, player, backoffMs: 5 });
    let b = await game.startRun('easy');
    adapter.failNext(1);
    let e1;
    try { await game.play(b.legal[0].move); } catch (e) { e1 = e; }
    assert.ok(e1 instanceof GameError && e1.code === 'chip_busy' && typeof e1.retry === 'function', 'no automatic resend of a failed think');
    let r = await e1.retry();                   // the user's click
    assert.ok(r.event && r.run);
    b = r.briefing;
    adapter.failNext(1000);
    let err;
    try { await game.play(b.legal[0].move); } catch (e) { err = e; }
    assert.ok(err instanceof GameError && err.code === 'chip_busy' && typeof err.retry === 'function');
    assert.equal(storage.keys().filter((k) => k.startsWith('ogx:salt:')).length, 1, 'salt kept while failed');
    adapter.failNext(0);
    r = await err.retry();
    assert.ok(r.event && r.run);
    assert.equal(storage.keys().filter((k) => k.startsWith('ogx:salt:')).length, 0);
    // recover: salt stored mid-turn, fresh game object resumes
    b = r.briefing;
    if (b) {
      const g2 = createGame({ adapter, storage, player, backoffMs: 5 });
      assert.equal(await g2.recover(), null);
      const salt = '0x' + 'ab'.repeat(32), mv = b.legal[0].move;
      storage.setItem(`ogx:salt:${player}:${b.runId}:${b.turn}`, JSON.stringify({ move: mv, salt }));
      await adapter.commit(player, commitHash(player, b.runId, b.turn, mv, salt));
      const rr = await g2.recover();
      assert.ok(rr && rr.event.move === mv);
    }
    console.log('think retry + retry() + recover ok');
  }
  code = 0;
} catch (e) {
  console.error(e);
} finally {
  srv.kill();
  process.exit(code);
}

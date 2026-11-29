// T2: a full run in Easy, Medium and Hard on a chips edition: startRun (+ thinks) -> commit -> reveal ... until terminal.
// Every response is shape-checked against the fake server's golden shapes; fields the chain cannot give are null AND listed in `unavailable`.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Contract } from 'ethers';
import { ABI } from '../../src/abi.generated.js';
import { unpackDetail, buildEvent } from '../../src/decode.js';
import { dest3, legalMask } from '../../src/map.js';
import { STACK, provider, newPlayer, adapterFor, rng, pickMove, playTurn, checkShape } from '../helpers.mjs';

const kernel = new Contract(STACK.kernel, ABI.Kernel, provider);
const nope = (name, v, o) => { const e = checkShape(name, v, o); assert.deepEqual(e, [], `${name}: ${e.join('; ')}`); };

async function runMode(mode, seed, policy) {
  const p = await newPlayer('t2-' + mode + policy);
  const a = adapterFor(p, { debug: true });
  const who = p.player.address;
  const r = rng(seed);
  nope('health', await a.health(), { allowExtra: true });
  nope('map', await a.map());
  const c0 = await a.career(who);
  nope('career', c0, { unavailable: ['best', 'habit'] });
  assert.deepEqual(await a.run(who), { briefing: null, run: null });

  const st = await a.startRun(who, mode, 0);
  assert.equal(st.prep.ok, true);
  nope('startRun.briefing', st.briefing);
  assert.equal(st.briefing.mode, mode);
  assert.equal(st.briefing.turn, 0); assert.equal(st.briefing.lives, 3);
  assert.equal(st.runId, st.briefing.runId);
  assert.equal(st.playMode, ['easy', 'medium', 'hard'].indexOf(mode), 'RunMode event decoded');
  assert.equal(await kernel.runEdition(who), 1n);
  // a run in progress is visible through run() (page reload) and costs no gas
  const live = await a.run(who);
  nope('run.briefing', live.briefing); nope('run.run', live.run);
  assert.deepEqual(live.briefing, st.briefing);

  let B = st.briefing, turns = 0, last = null, sawUnavail = new Set();
  let paid = 0;
  const stats = { paid: 0, caught: 0, detailTurns: 0, easyPosChecked: 0, tfChecked: 0 };
  while (B) {
    assert.equal(B.alertMax, 2);
    assert.ok(B.alert <= B.alertMax);
    assert.equal(B.lockdown, false);
    assert.deepEqual(B.guardNames, ['G1', 'G2', 'G3']);
    assert.ok(B.arrows.every(([g]) => g < 3));
    // legal-move list equals the Kernel's own mask
    const mask = Number(await kernel.legalMoves(who));
    assert.equal(B.mask, mask, 'briefing.mask == Kernel.legalMoves');
    assert.deepEqual(B.legal.map((m) => m.move).sort(), ['A', 'H', 'R', 'S'].filter((l) => (mask >> { A: 0, R: 1, S: 2, H: 3 }[l]) & 1).sort());
    const mv = pickMove(B, r, policy);
    const { c, thinks, res } = await playTurn(a, who, B, mv, r);
    assert.ok(c.commitBlock > 0);
    nope('commit', c, { allowExtra: true });
    thinks.forEach((x, g) => { nope('think', x, { allowExtra: true }); assert.equal(x.g, g); assert.equal(x.ready, true); });
    nope('reveal.event', res.event, { unavailable: [...res.unavailable, ...(res.notApplicable || [])].map((u) => u.replace(/^event\./, '')) });
    nope('reveal.run', res.run);
    if (res.briefing) nope('reveal.briefing', res.briefing);
    res.unavailable.forEach((u) => sawUnavail.add(u));
    // TurnResolved cross-check (independent read of the same receipt logs through the provider)
    const rc = await provider.getTransactionReceipt(res.tx.hash);
    const tr = rc.logs.map((l) => { try { return kernel.interface.parseLog(l); } catch { return null; } }).find((x) => x?.name === 'TurnResolved');
    assert.equal(res.event.catches, Number(tr.args.catches)); assert.equal(res.event.alert, Number(tr.args.alert));
    assert.equal(res.event.move, mv);
    assert.equal(res.run.turn, B.turn + 1);
    assert.ok(res.run.lives >= 0 && res.run.lives <= 3);
    assert.equal(res.event.from, B.room);
    assert.equal(res.event.dest, dest3(B.room, mv, B.opening));
    if (!res.event.caught) assert.equal(res.event.dest, Number(tr.args.room), 'no capture: TurnResolved.room == attempted destination');
    else { if (res.run.status === 'active') assert.equal(Number(tr.args.room), 0, 'non-terminal capture: back to the Cell'); stats.caught++; }
    assert.equal(res.event.caught, res.event.catches > B.catches);
    assert.equal(res.event.lockdown_started, false);
    assert.ok(!Array.isArray(res.event.catchers) || res.event.catchers.every(g => g < 3));
    // mode-specific unavailable contract
    if (mode === 'easy') {
      assert.equal(res.event.rolls, 'not_applicable'); assert.deepEqual(res.notApplicable, ['event.rolls']);
      for (const k of ['near', 'catchers', 'swap']) assert.ok(res.event[k] === 'unavailable' ? res.unavailable.includes('event.' + k) : !res.unavailable.includes('event.' + k), k);
      // T_final derived phase-aware must equal what the Easy briefing showed for T (all guards are visible in Easy)
      assert.deepEqual(res.event.top_final, B.top);
      assert.deepEqual(res.event.T_final, B.T, 'derived T_final == Lens T of the same turn (Easy shows everything)');
      stats.tfChecked++;
    } else {
      assert.deepEqual(res.unavailable, []);
      assert.ok(Array.isArray(res.event.catchers));
      assert.equal(typeof res.event.rolls, 'object');
      // validate the Easy-style derivation (post-turn positions) against TurnDetail where it claims exactness
      const d = res.debug;
      // C5b: a Medium/Hard pre-snapshot with no TurnDetail is 'unavailable' on purpose (never Easy semantics); this check applies the Easy derivation deliberately, so force playMode 0
      const easy = buildEvent({ pre: { ...d.pre, playMode: 0 }, post: d.post, tr: d.tr, detail: null, preBrief: { top: [0, 0, 0] } });
      for (const [g, room] of Object.entries(easy.event.pos)) assert.equal(res.event.pos[g], room, `derived pos[${g}] == TurnDetail placed`);
      assert.deepEqual(easy.event.stunned, res.event.stunned, 'post-turn stun mask == TurnDetail stunNew');
      stats.easyPosChecked++;
      for (const [g, room] of Object.entries(res.event.pos)) assert.ok(room <= 9, 'room id');
      stats.detailTurns++;
    }
    if (res.run.status === 'rescue_pending') {
      assert.ok(res.rescue && res.rescue.offer && res.briefing === null);
      if (policy !== 'aggressive') {                       // pay the bribe and play on: the run can then end by escape / timeout too
        const pr = await a.payRescue(who, res.rescue.runId);
        assert.equal(pr.run.status, 'active'); assert.equal(pr.run.room, 0); assert.equal(pr.run.lives, 0);
        assert.equal(pr.prep.ok, true); nope('reveal.briefing', pr.briefing);
        paid++; last = pr.run; B = pr.briefing; turns++; continue;
      }
      const shown = await a.rescueOffer(who);   // S34: a decline names the displayed offer (run + deadline)
      const dec = await a.declineRescue(who, shown.runId, { expectedOffer: shown });
      assert.equal(dec.run.status, 'caught');
      last = dec.run; B = null; turns++; break;
    }
    last = res.run; B = res.briefing; turns++;
    assert.ok(turns <= 24 + paid, 'run must end within 24 turns');
  }
  stats.paid = paid;
  assert.ok(['escaped', 'caught', 'timeout'].includes(last.status), last.status);
  assert.ok(turns >= 3);
  const c1 = await a.career(who);
  assert.equal(c1.runs, c0.runs + 1);
  nope('career', c1, { unavailable: ['best', 'habit'] });
  assert.ok(['A', 'S', 'R', 'H'].includes(c1.habit));
  if (last.status === 'escaped') assert.equal(c1.escapes, 1);
  // after the end: no briefing, run() still reports the final state
  const fin = await a.run(who);
  assert.equal(fin.briefing, null); assert.equal(fin.run.status, last.status);
  return { turns, last, stats, sawUnavail: [...sawUnavail] };
}

const seen = new Set();
for (const [mode, seed] of [['easy', 11], ['medium', 22], ['hard', 33]]) {
  for (const policy of ['cautious', 'random', 'aggressive']) {
    test(`T2 ${mode}/${policy}: full run to a terminal status, every response matches the fake shape`, async () => {
      const out = await runMode(mode, seed + policy.length, policy);
      seen.add(`${mode}:${out.last.status}`);
      console.log(`# ${mode}/${policy}: ${out.turns} turns -> ${out.last.status}; checks ${JSON.stringify(out.stats)}; unavailable ${JSON.stringify(out.sawUnavail)}`);
    });
  }
}
test('T2 coverage: the runs ended in more than one terminal status (so escape / timeout / caught paths are all exercised)', () => {
  console.log('# terminal statuses seen: ' + [...seen].join(', '));
  assert.ok(new Set([...seen].map((x) => x.split(':')[1])).size >= 2, [...seen].join());
});

test('T2 startRun refuses while a run is active (run_active) and rejects a foreign player (bad_player)', async () => {
  const p = await newPlayer('t2-guard');
  const a = adapterFor(p);
  await a.startRun(p.player.address, 'easy', 0);
  await assert.rejects(a.startRun(p.player.address, 'easy', 0), (e) => e.code === 'run_active');
  await assert.rejects(a.run('0x' + '12'.repeat(20)), (e) => e.code === 'bad_player');
  await assert.rejects(a.startRun(p.player.address, 'nightmare', 0), (e) => e.code === 'bad_mode');
  await assert.rejects(a.think(p.player.address, 3), (e) => e.code === 'bad_chip');
  await assert.rejects(a.commit(p.player.address, '0x12'), (e) => e.code === 'bad_commit');
});

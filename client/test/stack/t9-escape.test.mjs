// T9 (opt-in: ESCAPE=1): one REAL escape on the fork. Seeded Easy runs with the cautious policy (rescues paid) until a run ends
// 'escaped' (cap ESCAPE_MAX runs). Checks the escaping event, run() after the end and career() escapes/best on chain.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { newPlayer, adapterFor, rng, pickMove, playTurn } from '../helpers.mjs';

const MAX = Number(process.env.ESCAPE_MAX || 30);

test('T9 a real escape on chain (Easy, cautious policy, rescues paid)', { skip: process.env.ESCAPE !== '1' }, async () => {
  const p = await newPlayer('t9');
  const a = adapterFor(p);
  const who = p.player.address;
  let escaped = null, runs = 0;
  const ends = [];
  for (let k = 0; k < MAX && !escaped; k++) {
    const r = rng(9000 + k);
    let B = (await a.startRun(who, 'easy', 0)).briefing;
    runs++;
    let last = null, turns = 0, lastEvent = null;
    for (let guard = 0; guard < 40 && B; guard++) {
      const mv = pickMove(B, r, 'cautious');
      const { res } = await playTurn(a, who, B, mv, r);
      turns++; lastEvent = res.event; last = res.run;
      if (res.run.status === 'rescue_pending') { const pr = await a.payRescue(who, res.rescue.runId); last = pr.run; B = pr.briefing; continue; }
      B = res.briefing;
    }
    ends.push(last.status);
    if (last.status === 'escaped') escaped = { turns, last, lastEvent, run: k };
  }
  console.log('T9 run ends:', ends.join(','));
  assert.ok(escaped, `no escape in ${runs} seeded Easy runs`);
  assert.equal(escaped.lastEvent.status, 'escaped');
  assert.ok([8, 9].includes(escaped.lastEvent.dest), `escape destination is an exit room (8/9), got ${escaped.lastEvent.dest}`);
  const fin = await a.run(who);
  assert.equal(fin.briefing, null); assert.equal(fin.run.status, 'escaped');
  const c = await a.career(who);
  assert.equal(c.runs, runs);
  assert.equal(c.escapes, 1);
  assert.equal(typeof c.best, 'number');
  assert.ok(c.best >= 3 && c.best <= 40, `best ${c.best}`);
  console.log(`T9 escaped in run ${escaped.run + 1}/${runs}, ${escaped.turns} turns, career best ${c.best}`);
});

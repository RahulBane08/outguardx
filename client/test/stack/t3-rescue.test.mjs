// T3: rescue path. A run is driven to PENDING (3rd catch, edition rescuePolicy 1): offer / pay / decline, lives never negative,
// nothing is ever auto-declined, stale quotes are refused, a bricked run cannot happen (a new run starts after the decline).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Contract } from 'ethers';
import { ABI } from '../../src/abi.generated.js';
import { STACK, provider, newPlayer, adapterFor, rng, pickMove, playTurn } from '../helpers.mjs';

const kernel = new Contract(STACK.kernel, ABI.Kernel, provider);
const bribes = new Contract(STACK.bribes, ABI.Bribes, provider);

async function driveToPending(a, who, B, r, seen) {
  for (let i = 0; i < 24 && B; i++) {
    assert.equal(B.alertMax, 2);
    assert.equal(B.lockdown, false);
    assert.ok(B.alert <= 2);
    assert.ok(B.arrows.every(([g]) => g < 3));
    const { res } = await playTurn(a, who, B, pickMove(B, r, 'aggressive'), r);
    seen.push(res.run);
    if (res.run.status === 'rescue_pending') return res;
    B = res.briefing;
  }
  throw new Error('no rescue offer within 24 turns');
}

test('T3 rescue: offer -> stale pay refused -> pay -> doubled price -> decline; lives never negative; run never bricked', async () => {
  const p = await newPlayer('t3');
  const a = adapterFor(p);
  const who = p.player.address;
  const seen = [];
  const base = await bribes.basePrice();
  const st = await a.startRun(who, 'easy', 0);
  const r = rng(303);

  // ---- first offer
  let res = await driveToPending(a, who, st.briefing, r, seen);
  assert.equal(res.briefing, null);
  assert.equal(res.run.catches, 3);
  const off = await a.rescueOffer(who);
  assert.equal(off.offer, true);
  assert.equal(off.runId, res.run.runId);
  assert.equal(BigInt(off.price), await bribes.price(who));
  assert.equal(BigInt(off.price), base, 'first bribe = base price');
  assert.equal(off.deadline, Number(await kernel.pendingUntil(who)));
  assert.ok(off.blocksLeft > 150 && off.blocksLeft <= 200, 'blocksLeft ' + off.blocksLeft);
  assert.deepEqual(res.rescue, { ...off, blocksLeft: res.rescue.blocksLeft });
  const view = await a.run(who);
  assert.equal(view.run.status, 'rescue_pending'); assert.equal(view.briefing, null); assert.ok(view.rescue.offer);
  // a pending run takes no new start, commit or think, and nothing was auto-declined
  await assert.rejects(a.startRun(who, 'easy', 0), (e) => e.code === 'run_pending');
  await assert.rejects(a.commit(who, '0x' + '11'.repeat(32)), (e) => e.code === 'run_pending');
  await assert.rejects(a.ensureReady(who), (e) => e.code === 'run_pending');
  assert.equal((await a.run(who)).run.status, 'rescue_pending', 'still pending: no auto-decline');

  // ---- a stale quote (wrong run id) is refused before any transaction
  const bal0 = await provider.getBalance(STACK.bribes);
  await assert.rejects(a.payRescue(who, off.runId + 1), (e) => e.code === 'rescue_stale');
  assert.equal(await provider.getBalance(STACK.bribes), bal0);

  // ---- pay
  const pr = await a.payRescue(who, off.runId);
  assert.equal(pr.paid.price, off.price);
  assert.equal(pr.run.status, 'active'); assert.equal(pr.run.room, 0); assert.equal(pr.run.catches, 3); assert.equal(pr.run.lives, 0);
  assert.equal(pr.run.alert, res.run.alert, "bribe keeps Alert");
  assert.equal(pr.prep.ok, true); assert.ok(pr.briefing && pr.briefing.status === 'active' && pr.briefing.room === 0);
  assert.equal(await bribes.used(who, off.runId), 1n);
  assert.equal(await provider.getBalance(STACK.bribes), bal0 + BigInt(off.price));
  assert.equal((await a.rescueOffer(who)).offer, false);
  await assert.rejects(a.payRescue(who, off.runId), (e) => e.code === 'rescue_closed');
  await assert.rejects(a.declineRescue(who), (e) => e.code === 'rescue_closed');

  // ---- play on: the next catch offers again, price doubled, catches 4 but lives stay 0 (never negative)
  res = await driveToPending(a, who, pr.briefing, r, seen);
  assert.ok(res.run.catches >= 4, 'catches keep counting after a rescue: ' + res.run.catches);
  assert.equal(res.run.lives, 0);
  const off2 = await a.rescueOffer(who);
  assert.equal(BigInt(off2.price), base * 2n, 'price doubles per bribe');
  assert.equal(BigInt(off2.price), await bribes.price(who));

  // ---- decline (session key signs it): run ends CAUGHT, nothing refunded, nothing bricked
  const shown = await a.rescueOffer(who);   // S34: a decline names the displayed offer (run + deadline)
  const dec = await a.declineRescue(who, shown.runId, { expectedOffer: shown });
  assert.equal(dec.run.status, 'caught'); assert.equal(dec.briefing, null);
  assert.equal(await kernel.pendingUntil(who), 0n);
  assert.equal(await bribes.used(who, off.runId), 1n, 'declining pays nothing');
  assert.equal((await a.rescueOffer(who)).offer, false);
  for (const run of seen) assert.ok(run.lives >= 0 && run.lives <= 3, `lives out of range: ${JSON.stringify(run)}`);
  const again = await a.startRun(who, 'medium', 0);
  assert.equal(again.runId, off.runId + 1);
  assert.equal(again.run.status, 'active');
});

test('T3 an offer left to expire is finalised by the next startRun (never a brick); the adapter does not auto-decline', async () => {
  const p = await newPlayer('t3b');
  const a = adapterFor(p);
  const who = p.player.address;
  const st = await a.startRun(who, 'easy', 0);
  const res = await driveToPending(a, who, st.briefing, rng(7), []);
  const off = await a.rescueOffer(who);
  await assert.rejects(a.startRun(who, 'easy', 0), (e) => e.code === 'run_pending');
  // 200 blocks later the window is over: a decline needs no key and startRun finalises it itself
  await provider.send('anvil_mine', ['0x' + (off.blocksLeft + 1).toString(16)]);
  const exp = await a.rescueOffer(who);
  assert.equal(exp.expired, true);
  const next = await a.startRun(who, 'easy', 0);
  assert.equal(next.runId, off.runId + 1);
  assert.equal(next.run.status, 'active');
  assert.equal(res.run.status, 'rescue_pending');
});

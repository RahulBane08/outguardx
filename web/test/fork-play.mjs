// fork-play: createGame + realAdapter (web/) against the local anvil fork stack (client/test/stack runner). Public anvil/throwaway keys only, no funds.
//   REPO=<repo> bash <repo>/client/test/run.sh ../web/test/fork-play.mjs     (through runs/s21/tools/safe-run.sh)
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { memoryStorage } from '../../client/src/index.js';
import { createLimiter, memoryCoordinator } from '../../client/src/limiter.js';
import { STACK, FORK_BLOCK, RPC, Wallet, mine, newPlayer, rng, pickMove } from '../../client/test/helpers.mjs';
import { createGame, GameError } from '../chain.js';
import { realAdapter, ANVIL_KEY_2 } from '../adapters/real.js';
import { isMarker } from '../format.js';

test('anvil public key #2 is the dev identity', () => {
  assert.equal(new Wallet(ANVIL_KEY_2).address, '0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC');
});

async function setup(label) {
  const p = await newPlayer(label);
  const adapter = await realAdapter({
    rpcUrl: RPC, chainId: 196, kernel: STACK.kernel, brains: STACK.brains, lens: STACK.lens, bribes: STACK.bribes, editionId: 1,
    sessionKeyPk: p.session.privateKey, storage: memoryStorage(), deployBlock: FORK_BLOCK,
    devMine: mine, pollMs: 50, allowFastPoll: true /* TEST-ONLY */, receiptTimeoutMs: 20_000, owner: 'tab-' + Math.random().toString(36).slice(2),
    limiter: createLimiter({ coordinator: memoryCoordinator({ rate: 10_000 }) }),   // TEST-ONLY fast limiter, as client/test/helpers.mjs
    maxFundWei: 10n ** 20n,   // TEST-ONLY, as client/test/helpers.mjs: the fork runs at 0.05 gwei (stack.sh), 2.5x mainnet, so the 0.5 OKB cap refused with fee_spike
  }, { testPlayerKey: p.player.privateKey });   // test-only identity seam (the page needs ?dev=1 + loopback)
  const phases = [];
  const game = createGame({ adapter, storage: memoryStorage(), player: adapter.player, onPhase: (e) => phases.push(e), backoffMs: 5 });
  assert.equal(adapter.player, p.player.address);
  return { p, adapter, game, phases };
}
// every string inside an event is a marker, never a number-like or room-like value
function strings(x, path, out) {
  if (typeof x === 'string') out.push([path, x]);
  else if (Array.isArray(x)) x.forEach((v, i) => strings(v, `${path}[${i}]`, out));
  else if (x && typeof x === 'object') for (const [k, v] of Object.entries(x)) strings(v, `${path}.${k}`, out);
  return out;
}

test('one Medium run to its end: real commit / ensureReady / reveal, every reveal accepted, markers stay strings', async () => {
  const { game, phases } = await setup('fp-medium');
  const r = rng(2701);
  const m = await game.map();
  assert.equal(m.rooms.length, 10);
  let B = await game.startRun('medium');
  assert.equal(B.mode, 'medium'); assert.equal(B.turn, 0);
  let turns = 0, last, markers = new Set();
  while (B && B.status === 'active') {
    const res = await game.play(pickMove(B, r, 'cautious'));   // a reveal with a wrong hash would revert (bad_reveal / no_commit): reaching here = the Kernel accepted it
    assert.ok(!res.decodeError, 'no decode failure expected');
    assert.equal(typeof res.event, 'object');
    for (const [path, v] of strings(res.event, 'event', [])) {
      if (['event.mode', 'event.move', 'event.status'].includes(path)) continue;   // the only legitimately textual fields (mode name, move letter, status word)
      assert.ok(isMarker(v), `${path} = ${v}: any other string in an event must be a marker`); markers.add(v);
    }
    assert.ok(!Number.isNaN(res.run.turn));
    last = res; B = res.briefing;
    assert.ok(++turns <= 24);
  }
  if (last.run.status === 'rescue_pending') {   // 3rd catch: the run waits for a decision; the session key declines
    assert.ok(last.rescue && last.rescue.offer);
    const shown = await game.rescueOffer();
    last = { run: (await game.declineRescue(shown.runId, shown)).run };
  }
  assert.ok(['escaped', 'caught', 'timeout'].includes(last.run.status), last.run.status);
  assert.equal(await game.pending(), null);
  assert.ok(phases.some((e) => e.phase === 'thinking' && e.ready && e.ready.every(Boolean)), 'Guards 3/3 reported');
  assert.ok(phases.filter((e) => e.phase === 'committing').length === turns);
  const c = await game.career();
  assert.equal(c.runs, 1);
  console.log(`medium: ${last.run.status} after ${turns} turns; markers seen: ${[...markers].join(',') || 'none'}`);
});

test('rescue: a stale quote is refused, confirmed payment resumes the run, and a later offer can be declined', async () => {
  const { adapter, game } = await setup('fp-rescue');
  const r = rng(303);
  let B = await game.startRun('easy');
  let res;
  for (let i = 0; i < 24 && B; i++) {
    res = await game.play(pickMove(B, r, 'aggressive'));
    if (res.run.status === 'rescue_pending') break;
    B = res.briefing;
  }
  assert.equal(res.run.status, 'rescue_pending');
  assert.equal(res.briefing, null);
  assert.ok(res.rescue && res.rescue.offer && res.rescue.blocksLeft > 0 && !res.rescue.expired);
  const off = await game.rescueOffer();
  assert.equal(off.offer, true); assert.equal(typeof off.price, 'string');
  const pend = await game.pending();
  assert.equal(pend.run.status, 'rescue_pending'); assert.equal(pend.rescue.runId, off.runId);
  assert.equal(adapter.canPayRescue, true);
  for (const stale of [
    { ...off, price: String(BigInt(off.price) - 1n) },
    { ...off, deadline: off.deadline - 1 },
  ]) {
    await assert.rejects(adapter.payRescue(adapter.player, stale), (e) => e instanceof GameError && e.code === 'rescue_stale');
  }
  assert.equal((await game.pending()).run.status, 'rescue_pending', 'nothing auto-paid or auto-declined');
  const paid = await adapter.payRescue(adapter.player, off);
  assert.equal(paid.paid.price, off.price);
  assert.equal(paid.run.runId, off.runId);
  assert.equal(paid.run.status, 'active');
  assert.equal((await game.rescueOffer()).offer, false);
  B = (await game.live()).briefing;
  for (let i = 0; i < 24 && B; i++) {
    res = await game.play(pickMove(B, r, 'aggressive'));
    if (res.run.status === 'rescue_pending') break;
    B = res.briefing;
  }
  assert.equal(res.run.status, 'rescue_pending');
  assert.equal(BigInt(res.rescue.price), 2n * BigInt(off.price));
  const shown = await game.rescueOffer();
  const dec = await game.declineRescue(shown.runId, shown);
  assert.equal(dec.run.status, 'caught'); assert.equal(dec.briefing, null);
  assert.equal(await game.pending(), null);
  assert.equal((await game.rescueOffer()).offer, false);
  console.log('rescue: pending -> paid -> active -> pending -> declined -> caught');
});

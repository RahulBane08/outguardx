// T5: think pipeline. Three thinks are submitted sequentially BY NONCE without waiting for receipts; a failed next-turn think never turns the
// preceding (successful) reveal into a failure; run() never spends gas.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Contract, parseEther } from 'ethers';
import { ABI } from '../../src/abi.generated.js';
import { STACK, provider, newPlayer, adapterFor, rng, randSalt, mine, setBalance } from '../helpers.mjs';

const kernel = new Contract(STACK.kernel, ABI.Kernel, provider);
const brains = new Contract(STACK.brains, ABI.Brains, provider);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const nonceOf = async (addr, tag = 'latest') => Number(BigInt(await provider.send('eth_getTransactionCount', [addr, tag])));

test('T5a ensureReady: 3 thinks sit in the pool with consecutive nonces BEFORE any is mined (no wait per receipt); then all confirm', async () => {
  const p = await newPlayer('t5a');
  const a = adapterFor(p, { autoPrep: false, receiptTimeoutMs: 20_000 });
  const who = p.player.address;
  const st = await a.startRun(who, 'easy', 0);
  assert.equal(st.briefing, null); assert.equal(st.prep.skipped, true, 'autoPrep off: start does not spend think gas');
  assert.equal((await a.run(who)).briefing, null);
  assert.equal((await a.run(who)).prep.needed, true, 'run() reports "needs ensureReady" and sends nothing');
  const sk = a._identity().sessionKey;
  const n0 = await nonceOf(sk);
  assert.equal(await nonceOf(sk, 'pending'), n0, 'run() sent nothing');
  await provider.send('evm_setAutomine', [false]);
  try {
    const pending = a.ensureReady(who);
    let status;
    for (let i = 0; i < 100; i++) { status = await provider.send('txpool_status', []); if (Number(status.pending) >= 3) break; await sleep(50); }
    assert.equal(Number(status.pending), 3, 'all three thinks are in the pool while NO block has been mined');
    const content = await provider.send('txpool_content', []);
    const mine_ = Object.values(content.pending[sk.toLowerCase()] || content.pending[sk] || {});
    assert.deepEqual(mine_.map((t) => Number(t.nonce)).sort(), [n0, n0 + 1, n0 + 2], 'consecutive nonces');
    assert.equal(await nonceOf(sk), n0, 'still nothing mined');
    await mine(1);
    const r = await pending;
    assert.equal(r.ok, true); assert.equal(r.readyMask, 7); assert.deepEqual(r.thought, [0, 1, 2]);
    const fc = (await brains.forecasts(who)).f;
    for (const x of r.results) {           // the Thought event of each receipt equals the cache the Kernel will read
      assert.equal(x.thought.guard, x.g); assert.equal(x.thought.top, Number(fc.top[x.g])); assert.equal(x.thought.second, Number(fc.second[x.g])); assert.equal(x.thought.conf, Number(fc.conf[x.g]));
    }
    r.gasLimits.forEach((g) => assert.ok(BigInt(g) > 11_640_000n && BigInt(g) < 16_000_000n, 'think limit ' + g));
  } finally { await provider.send('evm_setAutomine', [true]); }
  assert.equal(await nonceOf(sk), n0 + 3);
  assert.equal(Number((await brains.forecasts(who)).readyMask), 7);
  // idempotent: nothing missing -> no transaction at all
  const again = await a.ensureReady(who);
  assert.deepEqual(again.thought, []); assert.equal(await nonceOf(sk), n0 + 3);
  // and now the briefing exists
  assert.equal((await a.run(who)).briefing.status, 'active');
});

test('T5b think(g) is idempotent after ensureReady, and never re-sends a mined-revert (it re-reads the ready mask first)', async () => {
  const p = await newPlayer('t5b');
  const a = adapterFor(p);
  const who = p.player.address;
  await a.startRun(who, 'medium', 0);
  const sk = a._identity().sessionKey;
  const n0 = await nonceOf(sk);
  for (const g of [0, 1, 2]) assert.deepEqual(await a.think(who, g), { g, ready: true });
  assert.equal(await nonceOf(sk), n0, 'no think was sent: all three were cached');
});

test('T5c a failed NEXT-turn think does not turn the successful reveal into a failure: result + prep status, and the retry works', async () => {
  const p = await newPlayer('t5c');
  const a = adapterFor(p);
  const who = p.player.address;
  const st = await a.startRun(who, 'easy', 0);
  const sk = a._identity().sessionKey;
  const B = st.briefing, mv = B.legal[0].move, salt = randSalt(rng(9));
  await a.commit(who, await a.commitHash(who, B.runId, B.turn, mv, salt));
  // the key can pay for the reveal (500k gas) but not for the 11.6M-gas think limit of the next turn, at the client's LIVE quote
  // (2 x baseFee + 1e6 tip since S34; a fixed 0.01 OKB assumed anvil's inflated 1 gwei eth_gasPrice and now pays both)
  const mf = 2n * BigInt((await provider.send('eth_getBlockByNumber', ['latest', false])).baseFeePerGas) + 1_000_000n;
  await setBalance(sk, 2_000_000n * mf);   // 4x the reveal limit, 1/6 of one think limit
  const n0 = await nonceOf(sk);
  const res = await a.reveal(who, mv, salt);                    // MUST NOT throw
  assert.equal(res.event.from, B.room); assert.equal(res.run.turn, B.turn + 1);
  assert.equal(res.prep.ok, false); assert.equal(res.prep.code, 'no_funds');
  assert.equal(res.briefing, null, 'no briefing without the thinks (NotReady), reported honestly');
  assert.equal(await nonceOf(sk), n0 + 1, 'exactly one tx: the reveal; the thinks were never sent');
  assert.equal(Number((await kernel.getRun(who)).turn), B.turn + 1);
  // retrying the reveal call (what a UI would do on any error) does not send a second reveal
  const again = await a.reveal(who, mv, salt);
  assert.equal(again.tx.hash, res.tx.hash); assert.equal(await nonceOf(sk), n0 + 1);
  // fund the key and prepare explicitly
  await setBalance(sk, parseEther('10'));
  const r = await a.run(who);
  assert.equal(r.briefing, null); assert.equal(r.prep.needed, true);
  const rd = await a.ensureReady(who);
  assert.equal(rd.readyMask, 7);
  assert.equal((await a.run(who)).briefing.turn, B.turn + 1);
});

test('T5d think gas limits are explicit, measured-minimum + margin, under 16M', async () => {
  const p = await newPlayer('t5d');
  const a = adapterFor(p);
  const g = a._gas;
  for (const pm of [0, 1, 2]) assert.ok(g.THINK_MEASURED_MAX[pm] >= 11_643_811n && g.THINK_MEASURED_MAX[pm] + g.THINK_EXTRA < g.THINK_CAP);
  assert.equal(g.REVEAL, 500_000n); assert.ok(g.THINK_CAP < 16_000_000n);
  // used gas of a real think is far under the limit (results-s6f: <= 9.75M)
  const who = p.player.address;
  const st = await a.startRun(who, 'hard', 0);
  const rc = await provider.getTransactionReceipt((await a._tx.ledger(a._identity().sessionKey).load()).find((x) => x.kind === 'think').hash);
  assert.ok(rc.gasUsed < 9_800_000n && rc.gasUsed > 9_000_000n, 'think used ' + rc.gasUsed);
  assert.ok(BigInt((await a._tx.ledger(a._identity().sessionKey).load()).find((x) => x.kind === 'think').gasLimit) > rc.gasUsed);
  void st;
});

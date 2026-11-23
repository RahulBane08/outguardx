// H7: every entry point sends the identity the player SAW (expected runId / turn / used), read from the state before the tx.
// Each test decodes the calldata that reached the wallet (W2-W5) or the raw signed tx of the session key (think, forfeit).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Transaction } from 'ethers';
import { ABI } from '../../src/abi.generated.js';
import { Interface } from 'ethers';
import { ADDR } from './_mock.mjs';
import { kIface, bribesIface, rig, fundKey } from './wallet-rig.mjs';

const bIface = new Interface(ABI.Brains);
const rawData = (r, i = 0) => Transaction.from(r.st.raw[i]).data;

test('H7 startRun (wallet): the 5th arg is the previous run the player saw (3), not 0 and not the next run', async () => {
  const r = rig(); await r.a.connect(r.a.gesture()); fundKey(r);
  r.st.runId = 3; r.st.started = true; r.st.status = 1;                 // run 3 ended CAUGHT
  await r.a.startRun(undefined, 'easy', 0, { gesture: r.a.gesture() });
  const args = kIface.decodeFunctionData('startRun(address,uint40,uint16,uint8,uint32)', r.eip.sendCalls[0].data);
  assert.equal(Number(args[4]), 3);
});

test('H7 startRun (wallet): a never-started player sends 0', async () => {
  const r = rig(); await r.a.connect(r.a.gesture()); fundKey(r);
  await r.a.startRun(undefined, 'easy', 0, { gesture: r.a.gesture() });
  const args = kIface.decodeFunctionData('startRun(address,uint40,uint16,uint8,uint32)', r.eip.sendCalls[0].data);
  assert.equal(Number(args[4]), 0);
});

test('H7 pay (wallet): runId and used come from the quote the player saw (price 400 = base 100 << 2 -> used 2)', async () => {
  const r = rig(); await r.a.connect(r.a.gesture());
  r.st.runId = 2; r.st.started = true; r.st.status = 4; r.st.rescueRunId = 2; r.st.rescuePrice = 400n; r.st.basePrice = 100n;
  await r.a.payRescue(undefined, 2, { gesture: r.a.gesture() });
  const args = bribesIface.decodeFunctionData('pay', r.eip.sendCalls[0].data);
  assert.equal(Number(args[1]), 2);
  assert.equal(Number(args[2]), 2);
});

test('H7 pay (wallet): the first bribe (price = base) sends used 0', async () => {
  const r = rig(); await r.a.connect(r.a.gesture());
  r.st.runId = 2; r.st.started = true; r.st.status = 4; r.st.rescueRunId = 2; r.st.rescuePrice = 100n; r.st.basePrice = 100n;
  await r.a.payRescue(undefined, 2, { gesture: r.a.gesture() });
  assert.equal(Number(bribesIface.decodeFunctionData('pay', r.eip.sendCalls[0].data)[2]), 0);
});

test('H7 forfeit (wallet): carries the run read for the prompt (4)', async () => {
  const r = rig(); await r.a.connect(r.a.gesture());
  r.st.runId = 4; r.st.started = true; r.st.status = 0; r.st.committed = true;
  await r.a.forfeit(undefined, { gesture: r.a.gesture() });
  const args = kIface.decodeFunctionData('forfeit', r.eip.sendCalls[0].data);
  assert.equal(Number(args[1]), 4);
});

test('H7 forfeit (session key): names the run the caller was warned about, signed raw', async () => {
  const r = rig(); await r.a.connect(r.a.gesture()); fundKey(r);
  r.st.runId = 4; r.st.started = true; r.st.status = 0; r.st.committed = true; r.st.turn = 6;
  await assert.rejects(() => r.a.forfeit(undefined, 4, 6, {}), () => true);   // the probe stops at broadcast
  const args = kIface.decodeFunctionData('forfeit', rawData(r));
  assert.equal(Number(args[1]), 4);
});

test('H7 abandonRetired (wallet): carries the run the player saw (4)', async () => {
  const r = rig(); await r.a.connect(r.a.gesture());
  r.st.runId = 4; r.st.started = true; r.st.status = 0; r.st.committed = true;
  r.st.revertFrom = { from: (await import('./wallet-rig.mjs')).keyOf(r), name: 'KeyExpired' };
  await r.a.abandonRetired(undefined, { gesture: r.a.gesture() });
  const args = kIface.decodeFunctionData('abandonRetired', r.eip.sendCalls[0].data);
  assert.equal(Number(args[1]), 4);
});

test('H7 think (session key): calldata carries the seen run and turn', async () => {
  const r = rig(); await r.a.connect(r.a.gesture()); fundKey(r);
  r.st.runId = 5; r.st.started = true; r.st.status = 0; r.st.turn = 7;
  await assert.rejects(() => r.a.think(undefined, 1), () => true);            // the probe stops at broadcast
  const d = rawData(r);
  const args = bIface.decodeFunctionData('think', d);
  assert.equal(Number(args[1]), 1); assert.equal(Number(args[2]), 5); assert.equal(Number(args[3]), 7);
});

test('H7 forfeit (wallet): the run changing between fallback reads blocks the wallet prompt', async () => {
  const r = rig(); await r.a.connect(r.a.gesture());
  r.st.runId = 4; r.st.started = true; r.st.committed = true; r.st.turn = 6;
  const call = r.p.call;
  const viewSelector = new Interface(ABI.Lens).getFunction('playerView').selector;
  let reads = 0;
  r.p.call = async (tx) => {
    if (tx.to === ADDR.lens && tx.data.startsWith(viewSelector) && ++reads === 2) r.st.runId = 5;
    return call(tx);
  };
  await assert.rejects(() => r.a.forfeit(undefined, 4, 6, { gesture: r.a.gesture() }), { code: 'run_changed' });
  assert.equal(r.eip.sendCalls.length, 0);
});

for (const [field, identity] of [['run', [3, 6]], ['turn', [4, 5]]]) {
  test(`H7 forfeit (wallet): stale ${field} stops before the fallback reads state`, async () => {
    const r = rig(); await r.a.connect(r.a.gesture());
    r.st.runId = 4; r.st.started = true; r.st.committed = true; r.st.turn = 6;
    const call = r.p.call;
    const viewSelector = new Interface(ABI.Lens).getFunction('playerView').selector;
    let reads = 0;
    r.p.call = async (tx) => {
      if (tx.to === ADDR.lens && tx.data.startsWith(viewSelector)) reads++;
      return call(tx);
    };
    await assert.rejects(() => r.a.forfeit(undefined, ...identity, { gesture: r.a.gesture() }), { code: 'run_changed' });
    assert.equal(reads, 1, 'the stale warning must stop at the first read');
    assert.equal(r.eip.sendCalls.length, 0);
  });
}

test('rescue payment refuses a changed displayed price or deadline before prompting', async () => {
  const r = rig(); await r.a.connect(r.a.gesture());
  r.st.runId = 2; r.st.started = true; r.st.status = 4; r.st.rescueRunId = 2; r.st.rescuePrice = 400n;
  const offer = await r.a.rescueOffer();
  for (const expectedOffer of [
    { ...offer, price: '200' },
    { ...offer, deadline: offer.deadline + 1 },
  ]) {
    await assert.rejects(
      () => r.a.payRescue(undefined, offer.runId, { expectedOffer, gesture: r.a.gesture() }),
      { code: 'rescue_stale' },
    );
    assert.equal(r.eip.sendCalls.length, 0);
  }
  await r.a.payRescue(undefined, offer.runId, { expectedOffer: offer, gesture: r.a.gesture() });
  assert.equal(r.eip.sendCalls.length, 1);
});

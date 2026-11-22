// T7: commit -> reveal timing. The Kernel needs block >= commitBlock + 2 (the seed block commitBlock + 1 must exist) and <= commitBlock + 200.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Contract } from 'ethers';
import { ABI } from '../../src/abi.generated.js';
import { STACK, provider, newPlayer, adapterFor, rng, randSalt, mine } from '../helpers.mjs';

test('T7 reveal waits until head >= commitBlock + 2 (devMine hook asked for exactly the missing blocks)', async () => {
  const asked = [];
  const p = await newPlayer('t7a');
  const a = adapterFor(p, { devMine: async (n) => { asked.push(n); await mine(n); } });
  const who = p.player.address;
  const B = (await a.startRun(who, 'easy', 0)).briefing;
  const salt = randSalt(rng(71)), mv = B.legal[0].move;
  const c = await a.commit(who, await a.commitHash(who, B.runId, B.turn, mv, salt));
  assert.equal(await provider.getBlockNumber(), c.commitBlock, 'automine: nothing else was mined after the commit');
  const res = await a.reveal(who, mv, salt);
  assert.deepEqual(asked, [2], 'two blocks were needed: commitBlock -> commitBlock + 2');
  assert.ok(res.tx.block >= c.commitBlock + 2, `reveal mined in ${res.tx.block}, commit in ${c.commitBlock}`);
});

test('T7 without a devMine hook the adapter polls the chain head (blocks arrive from elsewhere)', async () => {
  const p = await newPlayer('t7b');
  const a = adapterFor(p, { devMine: null });
  const who = p.player.address;
  const B = (await a.startRun(who, 'easy', 0)).briefing;
  const salt = randSalt(rng(72)), mv = B.legal[0].move;
  const c = await a.commit(who, await a.commitHash(who, B.runId, B.turn, mv, salt));
  let sent = 0;
  const timer = setInterval(() => { if (sent++ < 20) provider.send('evm_mine', []).catch(() => {}); }, 150);
  try {
    const t0 = Date.now();
    const res = await a.reveal(who, mv, salt);
    assert.ok(res.tx.block >= c.commitBlock + 2);
    assert.ok(Date.now() - t0 >= 150, 'it really waited for blocks');
  } finally { clearInterval(timer); }
});

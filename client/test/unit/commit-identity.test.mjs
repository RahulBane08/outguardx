// Codex product check (28 Nov, r-5c0e19a1 #2): commit carries the (runId, turn) its SEAL was made for, so a late duplicate of the tx
// after the turn resolved reverts WrongTurn on chain instead of parking an unrevealable hash. Pins the encoded call data.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Wallet, Transaction, Interface, hexlify, randomBytes } from 'ethers';
import { chainAdapter } from '../../src/index.js';
import { memoryStorage } from '../../src/store.js';
import { ABI } from '../../src/abi.generated.js';
import { mockChain, cfg, ADDR } from './_mock.mjs';

const K = new Interface(ABI.Kernel);

function setup({ runId, turn, balance = '0xffffffffffffffff' }) {
  const st = { raw: null };
  const p = mockChain({ head: 1001, handlers: { engine: () => [ADDR.engine], playerView: (z) => { z[0].run.runId = runId; z[0].run.turn = turn; z[0].run.committed = false; z[0].run.status = 0; return z; } } });
  const send = p.send;
  p.send = async (m, ...args) => {
    if (m === 'eth_gasPrice') return '0x1';
    if (m === 'eth_getBalance') return balance;
    if (m === 'eth_getTransactionCount') return '0x0';
    if (m === 'eth_sendRawTransaction') { st.raw = args[0][0]; throw Error('probe stops at broadcast'); }
    return send(m, ...args);
  };
  const a = chainAdapter(cfg(p, { unlimitedProvider: true, storage: memoryStorage(), sessionKeyPk: Wallet.createRandom().privateKey }));
  return { a, st };
}

for (const [runId, turn] of [[1, 3], [7, 0], [2, 23]]) {
  test(`commit encodes the sealed (runId ${runId}, turn ${turn}) as the expected identity`, async () => {
    const { a, st } = setup({ runId, turn });
    const salt = hexlify(randomBytes(32));
    const h = await a.commitHash(ADDR.player, runId, turn, 'R', salt);
    await assert.rejects(a.commit(ADDR.player, h));
    assert.ok(st.raw, 'reached broadcast');
    const tx = Transaction.from(st.raw);
    const d = K.decodeFunctionData('commit', tx.data);
    assert.equal(K.getFunction('commit').format(), 'commit(address,bytes32,uint32,uint8)');
    assert.equal(d[0].toLowerCase(), ADDR.player.toLowerCase());
    assert.equal(d[1].toLowerCase(), h.toLowerCase());
    assert.equal(Number(d[2]), runId, 'expectedRunId = the seal\'s run');
    assert.equal(Number(d[3]), turn, 'expectedTurn = the seal\'s turn');
  });
}

// 1 Dec (Codex fd662ec2): the commit's balance check covers the WHOLE turn (commit + reveal + the next turn's thinks)
test('commit: a key that can pay the commit but NOT the rest of the turn gets no_funds and nothing is broadcast; a funded key goes on', async () => {
  const short = setup({ runId: 1, turn: 3, balance: '0x' + (30_000_000n).toString(16) });       // >= commit-only need, < whole-turn need
  const salt = hexlify(randomBytes(32));
  const h = await short.a.commitHash(ADDR.player, 1, 3, 'R', salt);
  await assert.rejects(short.a.commit(ADDR.player, h), (e) => e.code === 'no_funds');
  assert.equal(short.st.raw, null, 'nothing broadcast');
  const ok = setup({ runId: 1, turn: 3 });
  const h2 = await ok.a.commitHash(ADDR.player, 1, 3, 'R', salt);
  await assert.rejects(ok.a.commit(ADDR.player, h2));                // the probe stops at broadcast
  assert.ok(ok.st.raw, 'a funded key reaches broadcast');
});

// C6g (Codex r71): forfeit carries the (runId, turn) that produced the seal_missing warning; a different live run/turn is refused run_changed,
// up front and again at the signing boundary (beforeSign, after the fee RPCs).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Wallet } from 'ethers';
import { chainAdapter } from '../../src/index.js';
import { memoryStorage } from '../../src/store.js';
import { mockChain, cfg, ADDR } from './_mock.mjs';

function setup({ runId = 1, turn = 3, committed = true, onGasPrice } = {}) {
  const st = { runId, turn, committed, sends: 0 };
  const p = mockChain({ head: 1001, handlers: { engine: () => [ADDR.engine], playerView: (z) => { z[0].run.runId = st.runId; z[0].run.turn = st.turn; z[0].run.committed = st.committed; z[0].run.status = 0; return z; } } });
  const send = p.send;
  p.send = async (m, ...args) => {
    if (m === 'eth_gasPrice') { if (onGasPrice) onGasPrice(st); return '0x1'; }
    if (m === 'eth_getBalance') return '0xffffffffffffffff';
    if (m === 'eth_getTransactionCount') return '0x0';
    if (m === 'eth_sendRawTransaction') { st.sends++; throw Error('probe stops at broadcast'); }
    return send(m, ...args);
  };
  const a = chainAdapter(cfg(p, { unlimitedProvider: true, storage: memoryStorage(), sessionKeyPk: Wallet.createRandom().privateKey }));
  st.calls = () => p.calls.map((c) => c.name);
  return { a, st };
}
test('C6g control: expected (run, turn) == live committed turn -> reaches broadcast', async () => {
  const { a, st } = setup();
  await assert.rejects(a.forfeit(ADDR.player, 1, 3));
  assert.equal(st.sends, 1);
});
test('C6g: another run or turn is live before the queue -> run_changed, nothing sent', async () => {
  for (const [rid, turn] of [[2, 3], [1, 4]]) {
    const { a, st } = setup({ runId: rid, turn });
    await assert.rejects(a.forfeit(ADDR.player, 1, 3), (e) => e.code === 'run_changed');
    assert.equal(st.sends, 0);
  }
});
test('C6g: the live turn moves during the fee RPCs -> run_changed at the signing boundary, nothing signed or sent', async () => {
  const { a, st } = setup({ onGasPrice: (s) => { s.turn = 4; s.committed = false; } });
  await assert.rejects(a.forfeit(ADDR.player, 1, 3), (e) => e.code === 'run_changed');
  assert.equal(st.sends, 0);
});
test('C6g: omitted ids keep the old behaviour', async () => {
  const { a, st } = setup({ runId: 9, turn: 9 });
  await assert.rejects(a.forfeit(ADDR.player));
  assert.equal(st.sends, 1);
});

test('C6g: same run + same turn but the commit is GONE (another tab forfeited/revealed) -> run_changed before the queue, no preflight, nothing sent', async () => {
  const { a, st } = setup({ committed: false });
  await assert.rejects(a.forfeit(ADDR.player, 1, 3), (e) => e.code === 'run_changed');
  assert.equal(st.sends, 0);
  assert.equal(st.calls().filter((n) => n === 'forfeit').length, 0, 'no preflight eth_call');
});
test('C6g: same run + same turn, the commit disappears during the fee RPCs -> run_changed at the signing boundary, nothing sent', async () => {
  const { a, st } = setup({ onGasPrice: (s) => { s.committed = false; } });
  await assert.rejects(a.forfeit(ADDR.player, 1, 3), (e) => e.code === 'run_changed');
  assert.equal(st.sends, 0);
});

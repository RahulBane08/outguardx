// Codex product check (28 Nov, r-0dab0071 #5): once the sealed turn's reveal window closed, ensureReady sends no think and surfaces
// window_closed (with runId / turn, so the UI offers Forfeit) instead of failing thinks forever.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Wallet } from 'ethers';
import { chainAdapter } from '../../src/index.js';
import { memoryStorage } from '../../src/store.js';
import { mockChain, cfg, ADDR } from './_mock.mjs';

function setup({ head, commitBlock }) {
  const st = { sends: 0 };
  const p = mockChain({ head, handlers: { engine: () => [ADDR.engine], playerView: (z) => { z[0].run.runId = 4; z[0].run.turn = 2; z[0].run.committed = true; z[0].run.commitBlock = commitBlock; z[0].run.status = 0; z[0].readyMask = 0; return z; } } });
  const send = p.send;
  p.send = async (m, ...args) => {
    if (m === 'eth_gasPrice') return '0x1';
    if (m === 'eth_getBalance') return '0xffffffffffffffff';
    if (m === 'eth_getTransactionCount') return '0x0';
    if (m === 'eth_sendRawTransaction') { st.sends++; throw Error('probe stops at broadcast'); }
    return send(m, ...args);
  };
  const a = chainAdapter(cfg(p, { unlimitedProvider: true, storage: memoryStorage(), sessionKeyPk: Wallet.createRandom().privateKey }));
  return { a, st };
}
test('ensureReady: window closed (head = commitBlock + 201) -> window_closed with runId/turn, nothing sent', async () => {
  const { a, st } = setup({ head: 1201, commitBlock: 1000 });
  await assert.rejects(a.ensureReady(ADDR.player), (e) => e.code === 'window_closed' && e.runId === 4 && e.turn === 2);
  assert.equal(st.sends, 0);
});
test('ensureReady control: last revealable block (head = commitBlock + 200) -> thinks are still sent', async () => {
  const { a, st } = setup({ head: 1200, commitBlock: 1000 });
  await assert.rejects(a.ensureReady(ADDR.player), (e) => e.code !== 'window_closed');
  assert.ok(st.sends >= 1, 'a think reached broadcast');
});
test('reveal: window closed -> window_closed carries runId/turn (the UI offers Forfeit, not Retry)', async () => {
  const { a, st } = setup({ head: 1201, commitBlock: 1000 });
  await assert.rejects(a.reveal(ADDR.player, 'R', '0x' + '11'.repeat(32)), (e) => e.code === 'window_closed' && e.runId === 4 && e.turn === 2);
  assert.equal(st.sends, 0);
});

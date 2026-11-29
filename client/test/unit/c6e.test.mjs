// C6e (Codex r66): declineRescue carries the DISPLAYED offer's run id into the signing boundary (beforeSign re-reads the live run).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Wallet } from 'ethers';
import { chainAdapter } from '../../src/index.js';
import { memoryStorage } from '../../src/store.js';
import { mockChain, cfg, ADDR } from './_mock.mjs';

// live offer: run `st.runId` is rescue_pending (status 4). onGasPrice runs between the first read and the signature.
function setup({ runId = 1, onGasPrice } = {}) {
  const st = { runId, sends: 0 };
  const p = mockChain({ head: 1001, handlers: { engine: () => [ADDR.engine], playerView: (out) => { out[0].run.runId = st.runId; out[0].run.status = 4; out[0].rescueRunId = st.runId; return out; } } });
  const send = p.send;
  p.send = async (m, ...args) => {
    if (m === 'eth_gasPrice') { if (onGasPrice) onGasPrice(st); return '0x1'; }
    if (m === 'eth_getBalance') return '0xffffffffffffffff';
    if (m === 'eth_getTransactionCount') return '0x0';
    if (m === 'eth_sendRawTransaction') { st.sends++; throw Error('probe stops at broadcast'); }
    return send(m, ...args);
  };
  const sk = Wallet.createRandom();
  const a = chainAdapter(cfg(p, { unlimitedProvider: true, storage: memoryStorage(), sessionKeyPk: sk.privateKey }));
  return { a, st };
}

test('C6e control: expected run == live offer -> the decline reaches broadcast', async () => {
  const { a, st } = setup({ runId: 1 });
  await assert.rejects(a.declineRescue(ADDR.player, 1, { expectedOffer: { deadline: 0 } }));
  assert.equal(st.sends, 1);
});

test('C6e: the live offer is ANOTHER run before the queue -> rescue_stale, nothing sent', async () => {
  const { a, st } = setup({ runId: 2 });
  await assert.rejects(a.declineRescue(ADDR.player, 1, { expectedOffer: { deadline: 0 } }), (e) => e.code === 'rescue_stale');
  assert.equal(st.sends, 0);
});

test('C6e: the run switches during the fee RPCs (after the first read) -> rescue_stale at the signing boundary, nothing signed or sent', async () => {
  const { a, st } = setup({ runId: 1, onGasPrice: (s) => { s.runId = 2; } });
  await assert.rejects(a.declineRescue(ADDR.player, 1, { expectedOffer: { deadline: 0 } }), (e) => e.code === 'rescue_stale');
  assert.equal(st.sends, 0);
});

test('C6e / S34: no expectedRunId or no displayed offer -> rescue_stale, nothing signed (never "decline whatever is live")', async () => {
  for (const args of [[], [2], [2, {}], [2, { expectedOffer: {} }]]) {
    const { a, st } = setup({ runId: 2 });
    await assert.rejects(a.declineRescue(ADDR.player, ...args), (e) => e.code === 'rescue_stale');
    assert.equal(st.sends, 0, JSON.stringify(args));
  }
});

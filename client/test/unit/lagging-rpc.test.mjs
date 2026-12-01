// Playtest 1 Dec: "The guards are still preparing the next turn" with Details "prep · not_ready" although all three thinks were mined.
// Cause (probed on rpc.xlayer.tech): a load-balanced RPC whose nodes are about one block apart. The receipt of our last think (block N+1) came
// from a fast node while eth_blockNumber came from a slow one (N), so the follow-up read saw only some guards ready.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Wallet, Transaction } from 'ethers';
import { chainAdapter } from '../../src/index.js';
import { memoryStorage } from '../../src/store.js';
import { mockChain, cfg, ADDR } from './_mock.mjs';

const N = 1000;                                                    // what eth_blockNumber keeps answering (the slow node)
function setup() {
  const st = { txs: new Set(), readBlocks: [] };
  const p = mockChain({ head: N, handlers: { engine: () => [ADDR.engine], playerView: (z) => {
    const tag = Number(p.calls[p.calls.length - 1].blockTag);
    st.readBlocks.push(tag);
    z[0].run.runId = 4; z[0].run.turn = 2; z[0].run.status = 0;
    z[0].readyMask = tag >= N + 1 ? 7 : (st.txs.size ? 3 : 0);        // our thinks sit in N+1: at N the chain shows at most 2 of 3 guards ready
    return z;
  } } });
  const send = p.send;
  p.send = async (m, ...args) => {
    if (m === 'eth_gasPrice') return '0x1';
    if (m === 'eth_getBalance') return '0xffffffffffffffff';
    if (m === 'eth_getTransactionCount') return '0x' + st.txs.size.toString(16);
    if (m === 'eth_sendRawTransaction') { const h = Transaction.from(args[0][0]).hash; st.txs.add(h); return h; }
    return send(m, ...args);
  };
  p.getTransactionReceipt = async () => ({ blockNumber: N + 1, status: 1, gasUsed: 1n, logs: [] });   // the fast node already has the receipt
  const a = chainAdapter(cfg(p, { unlimitedProvider: true, storage: memoryStorage(), sessionKeyPk: Wallet.createRandom().privateKey, pollMs: 5, allowFastPoll: true }));
  return { a, st };
}

test('lagging RPC: thinks mined in N+1 while eth_blockNumber says N -> ensureReady reads at N+1 and is ready (no false not_ready)', async () => {
  const { a, st } = setup();
  const r = await a.ensureReady(ADDR.player);
  assert.equal(st.txs.size, 3, 'three distinct thinks sent');
  assert.equal(r.ok, true); assert.equal(r.readyMask, 7);
  assert.equal(r.block, N + 1, 'the final read is pinned to the block of our last think');
  assert.ok(st.readBlocks.at(-1) >= N + 1);
});

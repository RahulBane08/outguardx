// W1h (Codex r75): the mixed-backend probe as a regression test. FAILED on abd74b2 before the fix.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createWallet } from '../../src/wallet.js';
import { TxManager } from '../../src/tx.js';
import { memoryStorage } from '../../src/store.js';
import { GameError } from '../../src/errors.js';
import { fakeChain, fakeWallet } from './fake-wallet.mjs';

const PLAYER = '0x' + '55'.repeat(20), KA = '0x' + '11'.repeat(20), KEY = '0x' + '77'.repeat(20);
const E = (c, m) => new GameError(c, m || c);
function make(chain, storage, owner, bg = chain) {
  const eip = fakeWallet({ chain, account: PLAYER });
  const tx = new TxManager({ provider: chain, chainId: 196, kernel: KA, storage, owner, locks: null, browser: false, singleProcess: true });
  const w = createWallet({ eip1193: eip, provider: chain, bg, storage, tx, chainId: 196, kernel: KA, player: PLAYER, E, receiptTimeoutMs: 60, pollMs: 2, walletTimeoutMs: 20,
    readRun: async () => ({ run: {}, rescueRunId: 0 }), fundState: async () => ({ balance: 0n, need: 1n }) });
  w.markConnected();
  return { w, eip };
}
/** a lagging backend: the full-block lookup at height 101 returns an ORPHAN block with another tx at the same sender + nonce */
const lagging = (chain) => ({ send: async (m, args) => {
  const r = await chain.send(m, args);
  if (m === 'eth_getBlockByNumber' && args[0] === '0x65' && args[1] === true) return { ...r, hash: '0x' + 'ff'.repeat(32), transactions: r.transactions.map((t) => ({ ...t, input: '0x1234' })) };
  return r;
} });
const cursorOf = (st, key) => JSON.parse(st.getItem(key)).cursor;

test('r75: a competitor tx read from an ORPHAN block (lagging backend) does not advance the cursor; with consistent RPC the finalized W1 is found', async () => {
  const chain = fakeChain({ head: 100, finalized: 50 }); const storage = memoryStorage();
  const a = make(chain, storage, 'a'); a.eip.script.push('dropReply');
  await a.w.send({ kind: 'W1', to: KEY, data: '0x', value: 5n, gas: 21_000n, gesture: a.w.gesture() });      // mined at block 101, answer lost -> UNKNOWN
  chain.finalized = 101;
  const mixed = make(chain, storage, 'mixed', lagging(chain));
  await mixed.w.resolve();
  const cur = cursorOf(storage, a.w._key);
  assert.ok(!cur || cur.next === 0, 'the cursor must not pass nonce 0 on an unproven negative, got ' + JSON.stringify(cur));
  const b = make(chain, storage, 'b');
  for (let i = 0; i < 3; i++) await b.w.resolve();
  assert.ok(['MATCHED', 'MINED'].includes(b.w.intents()[0].status), b.w.intents()[0].status);
});

test('r75: a negative classification IS persisted once its block is proven on the finalized chain (a real foreign tx, consistent RPC)', async () => {
  const chain = fakeChain({ head: 100, finalized: 50 }); const storage = memoryStorage();
  const a = make(chain, storage, 'a'); a.eip.script.push('never');
  await a.w.send({ kind: 'W1', to: KEY, data: '0x', value: 5n, gas: 21_000n, gesture: a.w.gesture() });      // UNKNOWN, never mined
  chain.addTx({ from: PLAYER, to: '0x' + '88'.repeat(20), data: '0x', value: 1n });                              // nonce 0: a foreign tx at block 101
  chain.finalized = chain.head;
  await a.w.resolve();
  assert.equal(cursorOf(storage, a.w._key).next, 1);
});

test('r75: the proof walk is bounded by the shared budget and resumable (cursor.pw), and settles on a later pass', async () => {
  const chain = fakeChain({ head: 100, finalized: 50 }); const storage = memoryStorage();
  const a = make(chain, storage, 'a'); a.eip.script.push('never');
  await a.w.send({ kind: 'W1', to: KEY, data: '0x', value: 5n, gas: 21_000n, gesture: a.w.gesture() });
  chain.addTx({ from: PLAYER, to: '0x' + '88'.repeat(20), data: '0x', value: 1n });                              // nonce 0 at block 101
  chain.head = 170; chain.finalized = 170;                                                                        // 69 blocks above it: two passes of 32 reads, then done
  await a.w.resolve();
  assert.ok(!cursorOf(storage, a.w._key) || cursorOf(storage, a.w._key).next === 0, 'unproven after one budget');
  for (let i = 0; i < 4; i++) await a.w.resolve();
  assert.equal(cursorOf(storage, a.w._key).next, 1);
});

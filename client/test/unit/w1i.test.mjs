// W1i (Codex r76): cursor proofs in nonce order, persisted. FAILED on 37ab6ca before the fix.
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
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const cursorOf = (st, key) => JSON.parse(st.getItem(key)).cursor;
const byHashReads = (calls) => calls.filter(([m]) => m === 'eth_getBlockByHash').length;
function makeSpy(chain, storage, owner) { const calls = []; const bg = { send: (m, p) => { calls.push([m, p]); return chain.send(m, p); } }; return { ...make(chain, storage, owner, bg), calls }; }
const FOREIGN = '0x' + '88'.repeat(20);

test('r76: two competitors more than 32 blocks apart settle the cursor in a BOUNDED number of passes (finalized head 150, competitors at 102 and 140)', async () => {
  const chain = fakeChain({ head: 100, finalized: 50 }); const storage = memoryStorage();
  const a = make(chain, storage, 'a'); a.eip.script.push('never');
  await a.w.send({ kind: 'W1', to: KEY, data: '0x', value: 5n, gas: 21_000n, gesture: a.w.gesture() });      // UNKNOWN, never mined (n0 = 0)
  chain.addTx({ from: PLAYER, to: FOREIGN, data: '0x', value: 1n, block: 102 });                                 // nonce 0
  chain.addTx({ from: PLAYER, to: FOREIGN, data: '0x', value: 2n, block: 140 });                                 // nonce 1
  chain.head = 150; chain.finalized = 150;
  let passes = 0;
  while (passes < 6 && !(cursorOf(storage, a.w._key)?.next >= 2)) { await a.w.resolve(); passes++; }
  assert.equal(cursorOf(storage, a.w._key).next, 2);
  assert.ok(passes <= 2, 'cursor settled after ' + passes + ' passes (bound: 2)');
});

test('r76: completed proofs are PERSISTED: a later pass never redoes a proven step (0 by-hash reads) even though the cursor could not move past an earlier dropped match', async () => {
  const chain = fakeChain({ head: 100, finalized: 50 }); const storage = memoryStorage();
  const a = makeSpy(chain, storage, 'a'); a.eip.script.push('dropReply');
  await a.w.send({ kind: 'W1', to: KEY, data: '0x', value: 5n, gas: 21_000n, gesture: a.w.gesture() });      // mined at nonce 0 (block 101), answer lost -> UNKNOWN
  chain.addTx({ from: PLAYER, to: FOREIGN, data: '0x', value: 1n, block: 140 });                                 // nonce 1
  chain.addTx({ from: PLAYER, to: FOREIGN, data: '0x', value: 2n, block: 150 });                                 // nonce 2
  chain.head = 160; chain.finalized = 160;
  // pass 1: the match for nonce 0 is dropped by a concurrent write, so the cursor stays at 0 - but the two negatives behind it get proven
  let release; const gate = new Promise((r) => { release = r; }); let entered = false, once = false;
  chain.onSend = async (m) => { if (m === 'eth_getTransactionReceipt' && !once) { once = true; entered = true; await gate; } };
  const resolving = a.w.resolve(); for (let i = 0; i < 200 && !entered; i++) await sleep(2);
  const doc = JSON.parse(storage.getItem(a.w._key)); doc.intents[0].status = 'SENT'; doc.intents[0].rev += 1; storage.setItem(a.w._key, JSON.stringify(doc));
  chain.onSend = null; release(); await resolving;
  assert.equal(cursorOf(storage, a.w._key)?.next ?? 0, 0, 'cursor did not pass the dropped match');
  a.calls.length = 0;
  await a.w.resolve();                                                                                           // pass 2
  assert.equal(byHashReads(a.calls), 0, 'the proofs for nonces 1 and 2 were persisted: no walk is repeated');
  assert.ok(['MATCHED', 'MINED'].includes(a.w.intents()[0].status), a.w.intents()[0].status);
});

test('r76b: a stored proof for height h is compared, not trusted: the competitor re-read from an ORPHAN block Y != X at that height is not proven, the cursor stops, k is located again', async () => {
  const chain = fakeChain({ head: 100, finalized: 50 }); const storage = memoryStorage();
  const a = make(chain, storage, 'a'); a.eip.script.push('dropReply');
  await a.w.send({ kind: 'W1', to: KEY, data: '0x', value: 5n, gas: 21_000n, gesture: a.w.gesture() });      // mined at nonce 0 (block 101), answer lost
  chain.addTx({ from: PLAYER, to: FOREIGN, data: '0x', value: 1n, block: 140 });                                 // nonce 1: competitor at height 140
  chain.head = 160; chain.finalized = 160;
  let release; const gate = new Promise((r) => { release = r; }); let entered = false, once = false;
  chain.onSend = async (m) => { if (m === 'eth_getTransactionReceipt' && !once) { once = true; entered = true; await gate; } };
  const resolving = a.w.resolve(); for (let i = 0; i < 200 && !entered; i++) await sleep(2);
  const doc = JSON.parse(storage.getItem(a.w._key)); doc.intents[0].status = 'SENT'; doc.intents[0].rev += 1; storage.setItem(a.w._key, JSON.stringify(doc));
  chain.onSend = null; release(); await resolving;                                                               // pass 1: height 140 proven (hash X) and stored; cursor still at 0
  assert.ok(cursorOf(storage, a.w._key).proofs.some((p) => p.blockNumber === 140), 'the proof for height 140 is stored');
  const orphan = { send: async (m, args) => {
    const r = await chain.send(m, args);
    if (m === 'eth_getBlockByNumber' && args[0] === '0x8c' && args[1] === true) return { ...r, hash: '0x' + 'ee'.repeat(32), transactions: r.transactions.map((t) => ({ ...t, input: '0x1234' })) };
    return r;
  } };
  await make(chain, storage, 'lag', orphan).w.resolve();                                                         // pass 2 reads the competitor from the orphan block Y at 140
  assert.equal(cursorOf(storage, a.w._key).next, 1, 'nonce 0 is matched, but the unproven competitor at nonce 1 must hold the cursor');
});

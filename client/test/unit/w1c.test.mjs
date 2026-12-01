// W1c (Codex r68): each test here FAILED on 81ef928 before its fix.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Transaction } from 'ethers';
import { createWallet } from '../../src/wallet.js';
import { TxManager } from '../../src/tx.js';
import { memoryStorage } from '../../src/store.js';
import { GameError } from '../../src/errors.js';
import { chainAdapter } from '../../src/index.js';
import { mockChain, cfg, ADDR } from './_mock.mjs';
import { fakeChain, fakeWallet } from './fake-wallet.mjs';
import { rig, keyOf, fundKey, lc, code } from './wallet-rig.mjs';

const PLAYER = '0x' + '55'.repeat(20), KERNEL = '0x' + '11'.repeat(20), KEY = '0x' + '77'.repeat(20);
const E = (c, m) => new GameError(c, m || c);

// ---------------------------------------------------------------- 1 HIGH: no config path to volatile storage
test('r68-1: config.allowVolatileStorage is NOT an option: with it set, memory storage is still refused (browser or not), and the wallet is never asked', async () => {
  for (const extra of [{}, { browser: true, locks: { request: (n, o, cb) => cb({ name: n }) } }]) {
    const chain = fakeChain({ head: 1000, finalized: 900 }); const eip = fakeWallet({ chain, account: ADDR.player });
    const a = chainAdapter(cfg(mockChain({ handlers: { engine: () => [ADDR.engine] } }), { player: undefined, walletProvider: eip, storage: memoryStorage(), allowVolatileStorage: true, ...extra }));
    await assert.rejects(() => a.connect(a.gesture()), code('storage_unavailable'));
    assert.equal(eip.requests.filter((m) => m === 'eth_requestAccounts').length, 0);
  }
});

// ---------------------------------------------------------------- 2 MED: W2 -> W3 before W2 finality
test('r68-2: a successful unfinal W2 does not block W3 for the rescue of the run W2 started; another run, and a W2 retry, stay blocked', async () => {
  // pins the old (blocks-until-safe) rule; the game default unlocks on receipt (wallet.test unlockOnReceipt)
  const r = rig({ cfg: { unlockOnReceipt: false } }); await r.a.connect(r.a.gesture()); fundKey(r);
  await r.a.startRun(undefined, 'easy', 0, { gesture: r.a.gesture() });           // W2 MATCHED, W2 block 1001 > finalized 900
  assert.equal(r.a.walletIntents()[0].status, 'MATCHED');
  r.st.status = 4; r.st.rescueRunId = 1; r.st.rescuePrice = 100n;                  // the third catch: a rescue offer for the run W2 started
  await r.a.payRescue(undefined, 1, { gesture: r.a.gesture() });
  assert.equal(r.eip.sendCalls.length, 2, 'W3 prompted once');
  const q = rig({ cfg: { unlockOnReceipt: false } }); await q.a.connect(q.a.gesture()); fundKey(q);
  await q.a.startRun(undefined, 'easy', 0, { gesture: q.a.gesture() });
  q.st.status = 4; q.st.rescueRunId = 2; q.st.rescuePrice = 100n; q.st.runId = 2;     // an offer that does NOT belong to the run W2 started
  await assert.rejects(() => q.a.payRescue(undefined, 2, { gesture: q.a.gesture() }), code('wallet_pending'));
  assert.equal(q.eip.sendCalls.length, 1);
});

// ---------------------------------------------------------------- 3 finality evidence (EIP-1898)
function wsetup() {
  const chain = fakeChain({ head: 100, finalized: 50 }); const eip = fakeWallet({ chain, account: PLAYER }); const storage = memoryStorage();
  const tx = new TxManager({ provider: chain, chainId: 196, kernel: KERNEL, storage, owner: 't', locks: null, browser: false, singleProcess: true });
  const calls = []; const bg = { send: (m, p) => { calls.push([m, p]); return chain.send(m, p); } };
  const w = createWallet({ eip1193: eip, provider: chain, bg, storage, tx, chainId: 196, kernel: KERNEL, player: PLAYER, E, receiptTimeoutMs: 120, pollMs: 5, walletTimeoutMs: 40,
    readRun: async () => ({ run: {}, rescueRunId: 0 }), fundState: async () => ({ balance: 0n, need: 1n }) });
  w.markConnected();
  return { chain, eip, w, calls, send: () => w.send({ kind: 'W1', to: KEY, data: '0x', value: 5n, gas: 21_000n, gesture: w.gesture() }) };
}
test('r68-3: settle only when the nonce is consumed in the EXACT finalized block (eth_getTransactionCount at {blockHash: finalized hash} > nonce)', async () => {
  const t = wsetup(); await t.send(); t.chain.finalized = 101;
  t.chain.countByHash = () => 0;                                                 // the finalized block does not contain our nonce (other fork)
  await t.w.resolve();
  assert.equal(t.w.intents()[0].status, 'MATCHED');
  t.chain.countByHash = null; t.calls.length = 0;
  await t.w.resolve();
  assert.equal(t.w.intents()[0].status, 'MINED');
  const byHash = t.calls.filter(([m, p]) => m === 'eth_getTransactionCount' && p[1] && typeof p[1] === 'object');
  assert.equal(byHash.length, 1);
  assert.equal(byHash[0][1][1].blockHash, t.chain.hashOf(101));
});
test('r68-3: the nonce boundary is exact: count == nonce is not enough, count == nonce + 1 is', async () => {
  const t = wsetup(); await t.send(); t.chain.finalized = 101;
  t.chain.countByHash = () => 0; await t.w.resolve(); assert.equal(t.w.intents()[0].status, 'MATCHED');
  t.chain.countByHash = () => 1; await t.w.resolve(); assert.equal(t.w.intents()[0].status, 'MINED');
});

// ---------------------------------------------------------------- 5 forfeit: fee change + pending raw send
function committed(r) { r.st.runId = 4; r.st.started = true; r.st.status = 0; r.st.committed = true; }
test('r68-5: forfeit fee change: a key that could pay at 1 gwei but not at 2 gwei is NOT used (the wallet needs a click); at 1 gwei it is', async () => {
  const r = rig(); await r.a.connect(r.a.gesture()); committed(r);
  r.chain.gasPrice = 10n ** 9n; r.chain.balances.set(lc(keyOf(r)), 500_000n * (10n ** 9n * 12000n / 10000n));      // exactly FORFEIT * maxFee
  await assert.rejects(() => r.a.forfeit(undefined, {}), () => true);
  assert.equal(r.st.raw.length, 1, 'raw path at 1 gwei'); assert.equal(r.eip.sendCalls.length, 0);
  r.chain.gasPrice = 2n * 10n ** 9n;                                                // the fee doubles before the next try
  await assert.rejects(() => r.a.forfeit(undefined, {}), code('gesture_required'));
  assert.equal(r.st.raw.length, 1); assert.equal(r.eip.sendCalls.length, 0);
});
test('r68-5: a pending raw forfeit (signed, broadcast failed) is re-sent as the IDENTICAL bytes by the next forfeit - no second tx, no wallet prompt', async () => {
  const r = rig(); await r.a.connect(r.a.gesture()); committed(r);
  r.chain.gasPrice = 10n ** 9n; fundKey(r);
  await assert.rejects(() => r.a.forfeit(undefined, {}), () => true);
  await assert.rejects(() => r.a.forfeit(undefined, {}), () => true);
  assert.equal(r.st.raw.length, 2); assert.equal(r.st.raw[0], r.st.raw[1]);
  assert.equal(Transaction.from(r.st.raw[0]).nonce, Transaction.from(r.st.raw[1]).nonce);
  assert.equal(r.eip.sendCalls.length, 0);
});

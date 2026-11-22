// W1d (Codex r70): each test here FAILED on 998e378 before its fix.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Interface } from 'ethers';
import { createWallet } from '../../src/wallet.js';
import { TxManager } from '../../src/tx.js';
import { memoryStorage } from '../../src/store.js';
import { GameError } from '../../src/errors.js';
import { ABI } from '../../src/abi.generated.js';
import { fakeChain, fakeWallet } from './fake-wallet.mjs';
import { rig, fundKey, lc, code } from './wallet-rig.mjs';
import { ADDR } from './_mock.mjs';

const PLAYER = '0x' + '55'.repeat(20), KA = '0x' + '11'.repeat(20), KB = '0x' + '12'.repeat(20), KEY = '0x' + '77'.repeat(20);
const E = (c, m) => new GameError(c, m || c);
const kIface = new Interface(ABI.Kernel);
const startLog = (kernel, runId) => { const a = kIface.encodeEventLog('RunStarted', [PLAYER, runId, KEY, 99]); return [{ address: kernel, topics: a.topics, data: a.data }]; };

function wsetup(o = {}) {
  const chain = o.chain || fakeChain({ head: 100, finalized: 50 }); const eip = o.eip || fakeWallet({ chain, account: PLAYER }); const storage = o.storage || memoryStorage();
  const kernel = o.kernel || KA;
  const tx = new TxManager({ provider: chain, chainId: 196, kernel, storage, owner: o.owner || 't', locks: null, browser: false, singleProcess: true });
  const calls = []; const bg = { send: (m, p) => { calls.push([m, p]); return chain.send(m, p); } };
  const w = createWallet({ eip1193: eip, provider: chain, bg, storage, tx, chainId: 196, kernel, player: PLAYER, E, receiptTimeoutMs: 120, pollMs: 5, walletTimeoutMs: 30,
    readRun: async () => ({ run: {}, rescueRunId: 0 }), fundState: async () => ({ balance: 0n, need: 1n }) });
  w.markConnected();
  const send = (kind = 'W1', extra = {}) => w.send({ kind, to: kind === 'W1' ? KEY : kernel, data: kind === 'W1' ? '0x' : '0x01', value: kind === 'W1' ? 5n : 0n, gas: 21_000n, gesture: w.gesture(), ...extra });
  return { chain, eip, w, calls, send, storage, kernel };
}

// ---------------------------------------------------------------- 1 HIGH ancestry proof
test('r70-1: mixed backend (finalized block unknown to the backend that serves the receipt) -> stays MATCHED, never MINED', async () => {
  const r = rig(); await r.a.connect(r.a.gesture());
  await r.a.fund(r.a.gesture());
  const fHash = '0x' + '99'.repeat(32); const rpc = r.p.send;
  r.p.send = async (m, args) => {
    if (m === 'eth_getBlockByNumber' && args[0] === 'finalized') return { number: '0x3ea', hash: fHash };
    if (m === 'eth_getTransactionCount' && args[1]?.blockHash === fHash) return '0x1';
    return rpc(m, args);
  };
  await r.a.reconcile(); await r.a.reconcile();
  assert.equal(r.a.walletIntents()[0].status, 'MATCHED');
});

test('r70-1: the finalized chain does not contain the receipt block at its height (fork) -> not MINED', async () => {
  const t = wsetup(); await t.send();
  t.chain.head = 110; t.chain.finalized = 110;
  const fork = '0x' + 'f0'.repeat(32);
  t.chain.parentOverride = new Map([[t.chain.hashOf(102).toLowerCase(), fork]]);
  t.chain.extraBlocks = new Map([[fork, { number: '0x65', hash: fork, parentHash: t.chain.hashOf(100), transactions: [] }]]);
  for (let i = 0; i < 4; i++) await t.w.resolve();
  assert.notEqual(t.w.intents()[0].status, 'MINED');
});

test('r70-1: the same walk settles when the hash at the tx height IS the receipt block (control)', async () => {
  const t = wsetup(); await t.send();
  t.chain.head = 110; t.chain.finalized = 110;
  for (let i = 0; i < 4; i++) await t.w.resolve();
  assert.equal(t.w.intents()[0].status, 'MINED');
});

test('r70-1: the walk is resumable and bounded: <= 32 by-hash reads per pass, finishes on a later pass', async () => {
  const t = wsetup(); await t.send();
  t.chain.head = 160; t.chain.finalized = 150;                                  // 49 steps down to block 101
  t.calls.length = 0; await t.w.resolve();
  const n1 = t.calls.filter(([m]) => m === 'eth_getBlockByHash').length;
  assert.ok(n1 > 0 && n1 <= 32, 'by-hash reads in pass 1: ' + n1);
  assert.equal(t.w.intents()[0].status, 'MATCHED');
  await t.w.resolve();
  assert.equal(t.w.intents()[0].status, 'MINED');
});

// ---------------------------------------------------------------- 2 MED fund -> start -> rescue
test('r70-2: fund (W1 matched) -> start (W2 matched) -> third catch before either is final -> W3 prompts', async () => {
  const r = rig(); await r.a.connect(r.a.gesture());
  await r.a.fund(r.a.gesture());
  fundKey(r);
  await r.a.startRun(undefined, 'easy', 0, { gesture: r.a.gesture() });
  assert.deepEqual(r.a.walletIntents().map((i) => i.status), ['MATCHED', 'MATCHED']);
  r.st.status = 4; r.st.rescueRunId = 1; r.st.rescuePrice = 100n;
  await r.a.payRescue(undefined, 1, { gesture: r.a.gesture() });
  assert.equal(r.eip.sendCalls.length, 3, 'fund, start, pay: one prompt each');
});

test('r70-2: a matched W1 that REVERTED still blocks W3', async () => {
  const t = wsetup(); t.eip.script.push('approveRevert'); await t.send('W1');
  await assert.rejects(() => t.send('W3', { extra: { expectedRunId: 1 } }), code('wallet_pending'));
});

// ---------------------------------------------------------------- 3 MED W2 identity from the receipt
test('r70-3: reload before annotation: a W2 whose answer was lost is matched by reconcile, and the run it started comes from the RunStarted log -> W3 allowed', async () => {
  const t = wsetup(); t.eip.logs = () => startLog(KA, 7); t.eip.script.push('dropReply');
  await t.send('W2');
  const re = wsetup({ chain: t.chain, eip: t.eip, storage: t.storage });          // a fresh page: nothing was annotated by a call path
  await re.w.resolve();
  const i = re.w.intents()[0];
  assert.equal(i.status, 'MATCHED'); assert.deepEqual(i.started, { kernel: KA.toLowerCase(), runId: 7 });
  const r = await re.send('W3', { extra: { expectedRunId: 7 } });
  assert.equal(r.status, 'MATCHED');
});

test('r70-3: the same run id under ANOTHER kernel does not pass: W3 compares kernel AND run id', async () => {
  const st = memoryStorage(); const chain = fakeChain({ head: 100, finalized: 50 }); const eip = fakeWallet({ chain, account: PLAYER });
  const a = wsetup({ chain, eip, storage: st, kernel: KA }); const b = wsetup({ chain, eip, storage: st, kernel: KB });
  eip.logs = () => startLog(KA, 7);
  await a.send('W2');
  await assert.rejects(() => b.send('W3', { extra: { expectedRunId: 7 } }), code('wallet_pending'));
  const ok = await a.send('W3', { extra: { expectedRunId: 7 } });
  assert.equal(ok.status, 'MATCHED');
});

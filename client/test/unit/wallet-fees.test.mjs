// The page suggests its own EIP-1559 fee to the wallet (playtest 2 Dec): MetaMask otherwise prices X Layer at ~100x the base fee and an
// invited wallet holding the 0.001 OKB starter cannot approve Start. Fee lookup failure -> no fee fields (the wallet prices it, as before).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createWallet } from '../../src/wallet.js';
import { TxManager } from '../../src/tx.js';
import { memoryStorage } from '../../src/store.js';
import { GameError } from '../../src/errors.js';
import { fakeChain, fakeWallet } from './fake-wallet.mjs';

const PLAYER = '0x' + '55'.repeat(20), KERNEL = '0x' + '11'.repeat(20), KEY = '0x' + '77'.repeat(20);
const E = (code, msg) => new GameError(code, msg || code);

function setup(blockHook, extra = {}) {
  const chain = fakeChain({ head: 100, finalized: 50 });
  const inner = chain.send;
  chain.send = async (m, p) => {
    const r = await inner(m, p);
    return m === 'eth_getBlockByNumber' && p && p[0] === 'latest' ? blockHook(r) : r;
  };
  const eip = fakeWallet({ chain, account: PLAYER });
  const storage = memoryStorage();
  const tx = new TxManager({ provider: chain, chainId: 196, kernel: KERNEL, storage, owner: 'tab-a', locks: null, browser: false, singleProcess: true });
  const w = createWallet({ eip1193: eip, provider: chain, bg: chain, storage, tx, chainId: 196, kernel: KERNEL, player: PLAYER, E, receiptTimeoutMs: 120, pollMs: 5,
    walletTimeoutMs: 60, readRun: async () => ({ run: { runId: 0, status: 0, started: false }, rescueRunId: 0 }), fundState: async () => ({ balance: 0n, need: 10n }), ...extra });
  w.markConnected();
  return { eip, w };
}
const send = (w) => w.send({ kind: 'W1', to: KEY, data: '0x', value: 5n, gas: 1_500_000n, gesture: w.gesture() });

test('wallet request carries maxFee = 2 x base fee + 0.001 gwei tip (X Layer 0.02 gwei -> 0.041 gwei)', async () => {
  const t = setup((b) => (b ? { ...b, baseFeePerGas: '0x' + (20_000_000n).toString(16) } : b));
  await send(t.w);
  assert.equal(t.eip.sendCalls.length, 1);
  const p = t.eip.sendCalls[0];
  assert.equal(BigInt(p.maxFeePerGas), 41_000_000n);
  assert.equal(BigInt(p.maxPriorityFeePerGas), 1_000_000n);
  // the reserve MetaMask holds for a 1.5M-gas Start: 0.0000615 OKB, inside the 0.001 OKB starter (it showed ~0.0028 OKB at its own market fee)
  assert.ok(BigInt(p.gas) * BigInt(p.maxFeePerGas) < 1_000_000_000_000_000n / 10n);
});

test('fee quote refused (base fee above the 0.5 gwei ceiling) -> no fee fields, the wallet prices the request itself', async () => {
  const t = setup((b) => (b ? { ...b, baseFeePerGas: '0x' + (10_000_000_000n).toString(16) } : b));
  await send(t.w);
  assert.equal(t.eip.sendCalls.length, 1);
  assert.equal(t.eip.sendCalls[0].maxFeePerGas, undefined);
  assert.equal(t.eip.sendCalls[0].maxPriorityFeePerGas, undefined);
});

test('fee quote that never answers -> after feeQuoteMs the request goes out without fee fields (the signer lock is not held)', async () => {
  const t = setup((b) => (b ? new Promise(() => {}) : b), { feeQuoteMs: 30 });
  await send(t.w);
  assert.equal(t.eip.sendCalls.length, 1);
  assert.equal(t.eip.sendCalls[0].maxFeePerGas, undefined);
});

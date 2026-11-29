// S34 fees: the quote comes from the latest block's base fee (2 x baseFee + our tip), not eth_gasPrice (which folds in the node's suggested
// tip: anvil adds 1 gwei); a block without a base fee or a failed block read falls back to eth_gasPrice x 1.2; any quote above the 0.5 gwei
// ceiling is refused with fee_spike before anything is signed.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { TxManager } from '../../src/tx.js';
import { memoryStorage } from '../../src/store.js';
import { fundingNeed, fundTop } from '../../src/index.js';
import { GameError } from '../../src/errors.js';

const GWEI = 10n ** 9n;
function tm({ base, gasPrice, blockErr = false, ...o }) {
  const calls = [];
  const provider = {
    async send(m, p) {
      calls.push(m);
      if (m === 'eth_getBlockByNumber') { if (blockErr) throw new Error('rpc down'); return base === undefined ? { number: '0x1' } : { number: '0x1', baseFeePerGas: typeof base === 'bigint' ? '0x' + base.toString(16) : base }; }
      if (m === 'eth_gasPrice') return typeof gasPrice === 'bigint' ? '0x' + gasPrice.toString(16) : gasPrice;
      throw new Error('unexpected ' + m);
    },
  };
  return { t: new TxManager({ provider, chainId: 196, kernel: '0x' + '11'.repeat(20), storage: memoryStorage(), ...o }), calls };
}

test('fees: X Layer live (base 0.02 gwei) -> maxFee = 2 x base + 1e6 tip; eth_gasPrice is not asked', async () => {
  const { t, calls } = tm({ base: 20_000_000n, gasPrice: GWEI });
  const f = await t.fees();
  assert.equal(f.maxFeePerGas, 40_000_000n + 1_000_000n);
  assert.equal(f.maxPriorityFeePerGas, 1_000_000n);
  assert.deepEqual(calls, ['eth_getBlockByNumber']);
});

test('fees: anvil (base 0.0006 gwei, eth_gasPrice 1.0005 gwei incl. its 1 gwei suggested tip) -> priced from the base fee, no fee_spike, funding = the 0.1 OKB floor', async () => {
  const { t } = tm({ base: 600_650n, gasPrice: 1_000_525_595n });
  const f = await t.fees();
  assert.equal(f.maxFeePerGas, 2n * 600_650n + 1_000_000n);
  const need = fundingNeed({ pm: 1, maxFeePerGas: f.maxFeePerGas });
  assert.equal(fundTop({ need, bal: 0n, fundWei: 10n ** 17n, maxFundWei: 5n * 10n ** 17n, E: (c) => new GameError(c) }), 10n ** 17n);
});

test('fees: the ceiling is 0.5 gwei on the QUOTE: base 0.2495 gwei passes, 0.25 gwei is fee_spike (nothing signed)', async () => {
  const ok = await tm({ base: 249_500_000n, gasPrice: 1n }).t.fees();
  assert.equal(ok.maxFeePerGas, 500_000_000n);
  await assert.rejects(tm({ base: 250_000_000n, gasPrice: 1n }).t.fees(), (e) => e.code === 'fee_spike');
});

test('fees: no base fee in the block, or the block read fails -> eth_gasPrice x 1.2, still under the ceiling', async () => {
  const a = await tm({ base: undefined, gasPrice: 20_000_000n }).t.fees();
  assert.equal(a.maxFeePerGas, 24_000_000n);
  const b = await tm({ blockErr: true, gasPrice: 20_000_000n }).t.fees();
  assert.equal(b.maxFeePerGas, 24_000_000n);
  await assert.rejects(tm({ blockErr: true, gasPrice: GWEI }).t.fees(), (e) => e.code === 'fee_spike');
});

test('fees: the ceiling is configurable (maxFeeCeilingWei)', async () => {
  const f = await tm({ base: GWEI, gasPrice: 1n, maxFeeCeilingWei: 5n * GWEI }).t.fees();
  assert.equal(f.maxFeePerGas, 2n * GWEI + 1_000_000n);
});

test('fees: malformed RPC quantities are refused with fee_spike, never read as 0 or negative (Codex r-920815e5)', async () => {
  for (const base of ['', false, -5, 5, '0x', 'zz', '-0x5', '0x' + 'f'.repeat(65)]) {
    await assert.rejects(tm({ base, gasPrice: 20_000_000n }).t.fees(), (e) => e.code === 'fee_spike', JSON.stringify(String(base)));
  }
  for (const gasPrice of ['', false, '0x0', 'zz', -1]) {
    await assert.rejects(tm({ blockErr: true, gasPrice }).t.fees(), (e) => e.code === 'fee_spike', String(gasPrice));
  }
});

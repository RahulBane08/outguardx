// Codex product check (28 Nov, r-0dab0071 #2): the session-key top-up is driven by the RPC's eth_gasPrice, so it is capped (maxFundWei).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { fundTop as fundTop0, fundingNeed, resolveConfig } from '../../src/index.js';
import { GameError } from '../../src/errors.js';
class PageError extends GameError {}   // the page passes its own class as config.GameError
const E = (c, m) => new PageError(c, m);
const fundTop = (a) => fundTop0({ E, ...a });

const E18 = 10n ** 18n;
test('fund cap (1 Dec): default config funds 0.03 OKB and caps one top-up at 0.1 OKB', () => {
  const c = resolveConfig({ kernel: '0x' + '11'.repeat(20), lens: '0x' + '22'.repeat(20), rpcUrl: 'http://127.0.0.1:1', chainId: 196 });
  assert.equal(c.fundWei, 3n * E18 / 100n);
  assert.equal(c.maxFundWei, E18 / 10n);
});
test('fund target (1 Dec): max(fundWei, 1.5 x need)', () => {
  assert.equal(fundTop({ need: E18 / 100n, bal: 0n, fundWei: E18 / 10n, maxFundWei: E18 / 2n }), E18 / 10n);
  assert.equal(fundTop({ need: E18 / 5n, bal: 0n, fundWei: E18 / 10n, maxFundWei: E18 / 2n }), (E18 / 5n) * 3n / 2n);
});
test('fund target at live X Layer fees (maxFee 0.041 gwei): the target is 0.03 OKB, it covers the start gate and a full 24-turn run, and is far under the cap', async () => {
  const { resolveConfig: rc } = await import('../../src/index.js');
  const c = rc({ kernel: '0x' + '11'.repeat(20), lens: '0x' + '22'.repeat(20), rpcUrl: 'http://127.0.0.1:1', chainId: 196 });
  const maxFeePerGas = 41_000_000n;
  for (const pm of [0, 1, 2]) {
    const need = fundingNeed({ pm, maxFeePerGas });
    assert.ok(need > 13n * E18 / 1000n && need < 14n * E18 / 1000n, `need ${need}`);          // ~0.0138 OKB: the start gate (8 worst-case turns + 3 capped thinks)
    const top = fundTop({ need, bal: 0n, fundWei: c.fundWei, maxFundWei: c.maxFundWei });
    assert.equal(top, c.fundWei, '0.03 OKB (1.5 x need ~0.0207 is below it)');
    assert.ok(top >= need, 'covers the start gate');
    // headroom before the start gate asks again: at the measured 0.000613 OKB/turn (mainnet 1 Dec: 0.0313 OKB for 51 turns) that is > 24 turns,
    // i.e. at least one full worst-length run and about 2-4 typical runs per 0.03 OKB
    assert.ok(top - need > 24n * 613n * E18 / 1_000_000n, `headroom ${top - need}`);
  }
});
test('fund cap: exactly at the cap is allowed, one wei over refuses fee_spike', () => {
  const cap = 3n * E18 / 10n;                                       // need x 1.5 = cap exactly at need = 0.2 OKB
  assert.equal(fundTop({ need: 2n * E18 / 10n, bal: 0n, fundWei: 1n, maxFundWei: cap }), cap);
  assert.throws(() => fundTop({ need: 2n * E18 / 10n + 2n, bal: 0n, fundWei: 1n, maxFundWei: cap }), (e) => e.code === 'fee_spike');   // top = cap + 3
  // the balance already held counts: only the transfer (top - bal) is capped
  assert.equal(fundTop({ need: 2n * E18 / 10n + 2n, bal: 3n, fundWei: 1n, maxFundWei: cap }), cap + 3n);
});
test('fund cap: live X Layer gas (0.02 gwei) funds normally; a 1000x spike from the RPC refuses instead of prompting', () => {
  const normal = fundingNeed({ pm: 2, maxFeePerGas: 20_000_000n });
  const spiked = fundingNeed({ pm: 2, maxFeePerGas: 20_000_000_000n });
  assert.ok(spiked > normal * 999n, 'inputs discriminate');
  assert.throws(() => fundTop({ need: spiked, bal: 0n, fundWei: E18 / 10n, maxFundWei: E18 / 2n }), (e) => e.code === 'fee_spike');
  assert.doesNotThrow(() => fundTop({ need: normal, bal: 0n, fundWei: E18 / 10n, maxFundWei: E18 / 2n }));
});
test('fund cap: a string maxFundWei (config.json) still compares as wei', () => {
  assert.throws(() => fundTop({ need: E18, bal: 0n, fundWei: 1n, maxFundWei: String(E18 / 2n) }), (e) => e.code === 'fee_spike');
});
test('fund cap: fee_spike is built with the client error factory, so the page keeps the code (not "network")', () => {
  assert.throws(() => fundTop({ need: E18, bal: 0n, fundWei: 1n, maxFundWei: E18 / 2n }), (e) => e instanceof PageError && e.code === 'fee_spike');
});

test('sponsor amount (1 Dec): 0.015 OKB clears the start reserve at live X Layer fees in every mode, with room to spare', () => {
  const sponsored = 15n * E18 / 1000n;
  for (const pm of [0, 1, 2]) {
    const need = fundingNeed({ pm, maxFeePerGas: 41_000_000n });           // maxFee = 2 x 0.02 gwei + tip
    assert.ok(sponsored >= need, `pm ${pm}: need ${need}`);
  }
  // and it pays a full 24-turn run at the measured mainnet cost (0.0147 OKB, 1 Dec)
  assert.ok(sponsored > 147n * E18 / 10000n);
});

// Codex product check (28 Nov, r-0dab0071 #2): the session-key top-up is driven by the RPC's eth_gasPrice, so it is capped (maxFundWei).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { fundTop as fundTop0, fundingNeed, resolveConfig } from '../../src/index.js';
import { GameError } from '../../src/errors.js';
class PageError extends GameError {}   // the page passes its own class as config.GameError
const E = (c, m) => new PageError(c, m);
const fundTop = (a) => fundTop0({ E, ...a });

const E18 = 10n ** 18n;
test('fund cap: default config caps one top-up at 0.5 OKB', () => {
  const c = resolveConfig({ kernel: '0x' + '11'.repeat(20), lens: '0x' + '22'.repeat(20), rpcUrl: 'http://127.0.0.1:1', chainId: 196 });
  assert.equal(c.maxFundWei, E18 / 2n);
});
test('fund cap: normal fees -> the usual top-up (fundWei or 2x need)', () => {
  assert.equal(fundTop({ need: E18 / 100n, bal: 0n, fundWei: E18 / 10n, maxFundWei: E18 / 2n }), E18 / 10n);
  assert.equal(fundTop({ need: E18 / 5n, bal: 0n, fundWei: E18 / 10n, maxFundWei: E18 / 2n }), (E18 / 5n) * 2n);
});
test('fund cap: exactly at the cap is allowed, one wei over refuses fee_spike', () => {
  const cap = E18 / 2n;
  assert.equal(fundTop({ need: cap / 2n, bal: 0n, fundWei: 1n, maxFundWei: cap }), cap);
  assert.throws(() => fundTop({ need: cap / 2n + 1n, bal: 0n, fundWei: 1n, maxFundWei: cap }), (e) => e.code === 'fee_spike');
  // the balance already held counts: only the transfer (top - bal) is capped
  assert.equal(fundTop({ need: cap / 2n + 1n, bal: 2n, fundWei: 1n, maxFundWei: cap }), cap + 2n);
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

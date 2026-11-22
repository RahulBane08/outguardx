// C3 item 2/3: config defaults survive explicit undefined; the poll floor.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { resolveConfig } from '../../src/index.js';
import { TxManager } from '../../src/tx.js';
import { memoryStorage } from '../../src/store.js';
import { pollFloor, dropUndefined, MIN_POLL_MS } from '../../src/config.js';

test('item 2: {pollMs: undefined} keeps the default (spread bug)', () => {
  const c = resolveConfig({ pollMs: undefined, receiptTimeoutMs: undefined, editionId: undefined, logChunk: undefined });
  assert.equal(c.pollMs, MIN_POLL_MS);
  assert.equal(c.receiptTimeoutMs, 90_000);
  assert.equal(c.editionId, 1);
  assert.equal(c.logChunk, 100);
  assert.equal(c.devLogScan, false);
});

test('item 2: null is a deliberate value, only undefined is dropped', () => {
  assert.deepEqual(dropUndefined({ a: undefined, b: null, c: 0, d: false }), { b: null, c: 0, d: false });
});

test('item 2: TxManager keeps its defaults when options are explicitly undefined', () => {
  const t = new TxManager({ provider: {}, chainId: 196, kernel: '0x' + '11'.repeat(20), storage: memoryStorage(), pollMs: undefined, receiptTimeoutMs: undefined, rebroadcastRounds: undefined, browser: false, locks: null });
  assert.equal(t.pollMs, 1000);
  assert.equal(t.receiptTimeoutMs, 90_000);
  assert.equal(t.rebroadcastRounds, 2);
});

test('item 3: poll floor: default 1000; 50 and 400 and 999 clamp up to 1000; 1000 and 2500 pass', () => {
  assert.equal(resolveConfig({}).pollMs, 1000);
  for (const [given, want] of [[50, 1000], [400, 1000], [999, 1000], [1000, 1000], [2500, 2500], [NaN, 1000], ['abc', 1000], [0, 1000]]) {
    assert.equal(resolveConfig({ pollMs: given }).pollMs, want, `pollMs ${given}`);
  }
});

test('item 3: allowFastPoll (test-only flag) keeps a fast poll; without it the same value is clamped', () => {
  assert.equal(resolveConfig({ pollMs: 50, allowFastPoll: true }).pollMs, 50);
  assert.equal(resolveConfig({ pollMs: 50, allowFastPoll: false }).pollMs, 1000);
  assert.equal(pollFloor(50, true), 50);
  assert.equal(pollFloor(50, false), 1000);
});

// R8 (Codex product check 28 Nov, r-0dab0071 #3): a request rejected while the tab was gone stays UNKNOWN forever (nothing on chain settles
// it) and OPEN blocks every kind. dismiss() clears it on an explicit click + confirm; a late match is still recorded.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createWallet } from '../../src/wallet.js';
import { TxManager } from '../../src/tx.js';
import { memoryStorage } from '../../src/store.js';
import { GameError } from '../../src/errors.js';
import { fakeChain, fakeWallet } from './fake-wallet.mjs';

const PLAYER = '0x' + '55'.repeat(20), KA = '0x' + '11'.repeat(20), KEY = '0x' + '77'.repeat(20);
const E = (c, m) => new GameError(c, m || c);
function wsetup() {
  const chain = fakeChain({ head: 100, finalized: 50 }); const eip = fakeWallet({ chain, account: PLAYER }); const storage = memoryStorage();
  const tx = new TxManager({ provider: chain, chainId: 196, kernel: KA, storage, owner: 't', locks: null, browser: false, singleProcess: true });
  const w = createWallet({ eip1193: eip, provider: chain, bg: chain, storage, tx, chainId: 196, kernel: KA, player: PLAYER, E, receiptTimeoutMs: 120, pollMs: 5, walletTimeoutMs: 30,
    readRun: async () => ({ run: {}, rescueRunId: 0 }), fundState: async () => ({ balance: 0n, need: 1n }) });
  w.markConnected();
  const send = (kind) => w.send({ kind, to: kind === 'W1' ? KEY : KA, data: kind === 'W1' ? '0x' : '0x01', value: kind === 'W1' ? 5n : 0n, gas: 21_000n, gesture: w.gesture() });
  return { chain, eip, w, send, storage };
}
/** the reload case: a W1 prompt that the user rejected while the tab was closed. Nothing was sent; the record says UNKNOWN. */
function plantLostPrompt(t) {
  const doc = { v: 1, cursor: null, intents: [{ id: 'wi-lost', kind: 'W1', to: KEY, data: '0x', value: '5', gas: '21000', player: PLAYER, chainId: 196, kernel: KA,
    createdAt: Date.now(), n0: 0, block0: 100, status: 'UNKNOWN', note: 'reload', rev: 1, gen: 0 }] };
  t.storage.setItem(t.w._key, JSON.stringify(doc));
}

test('R8 control: a lost UNKNOWN W1 blocks a start (W2) and resolve() alone never clears it', async () => {
  const t = wsetup(); plantLostPrompt(t);
  await assert.rejects(t.send('W2'), (e) => e.code === 'wallet_pending');
  for (let i = 0; i < 3; i++) await t.w.resolve();
  assert.equal(t.w.intents()[0].status, 'UNKNOWN', 'no chain evidence can settle it');
  await assert.rejects(t.send('W2'), (e) => e.code === 'wallet_pending');
});
test('R8: dismiss needs confirm, then the start goes through', async () => {
  const t = wsetup(); plantLostPrompt(t);
  await assert.rejects(t.w.dismiss('wi-lost', { gesture: t.w.gesture() }), (e) => e.code === 'wallet_pending');
  assert.equal(t.w.intents()[0].status, 'UNKNOWN', 'nothing changed without confirm');
  const r = await t.w.dismiss('wi-lost', { gesture: t.w.gesture(), confirm: true });
  assert.deepEqual(r, { dismissed: 'wi-lost' });
  assert.equal(t.w.intents()[0].status, 'DISMISSED');
  const res = await t.send('W2');
  assert.notEqual(res.status, 'REJECTED');
  assert.equal(t.w.intents().length, 2, 'the W2 intent was written: the gate let it through');
});
test('R8: only an UNKNOWN request can be dismissed, and a gesture is single-use', async () => {
  const t = wsetup(); await t.send('W1');                                         // a normal, answered W1
  const st = t.w.intents()[0].status;
  assert.notEqual(st, 'UNKNOWN');
  await assert.rejects(t.w.dismiss(t.w.intents()[0].id, { gesture: t.w.gesture(), confirm: true }), (e) => e.code === 'wallet_pending');
  assert.equal(t.w.intents()[0].status, st);
  const u = wsetup(); plantLostPrompt(u); const g = u.w.gesture();
  await u.w.dismiss('wi-lost', { gesture: g, confirm: true });
  await assert.rejects(u.w.dismiss('wi-lost', { gesture: g, confirm: true }));
});
test('R8: a dismissed request that WAS sent after all is still matched by resolve() (it stays watched)', async () => {
  const t = wsetup(); t.eip.script.push('dropReply'); await t.send('W1');              // mined at nonce 0, answer lost -> UNKNOWN
  assert.equal(t.w.intents()[0].status, 'UNKNOWN');
  await t.w.dismiss(t.w.intents()[0].id, { gesture: t.w.gesture(), confirm: true });
  assert.equal(t.w.intents()[0].status, 'DISMISSED');
  t.chain.finalized = t.chain.head;
  for (let i = 0; i < 4 && t.w.intents()[0].status === 'DISMISSED'; i++) await t.w.resolve();
  assert.equal(t.w.intents()[0].status, 'MATCHED', 'the late transaction is recorded, so the gates see it again');
});
test('R8 (Codex r-1e8ed598 H): an UNKNOWN that carries a tx hash was broadcast -> dismiss refuses, the gate stays', async () => {
  const t = wsetup(); plantLostPrompt(t);
  const doc = JSON.parse(t.storage.getItem(t.w._key)); doc.intents[0].hash = '0x' + 'ab'.repeat(32); doc.intents[0].rev = 2; t.storage.setItem(t.w._key, JSON.stringify(doc));
  await assert.rejects(t.w.dismiss('wi-lost', { gesture: t.w.gesture(), confirm: true }), (e) => e.code === 'wallet_pending' && /sent/.test(e.message));
  assert.equal(t.w.intents()[0].status, 'UNKNOWN');
  await assert.rejects(t.send('W2'), (e) => e.code === 'wallet_pending');
});

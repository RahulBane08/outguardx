// W1f (Codex r73): each test here FAILED on 6d3f3dc before its fix.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createWallet } from '../../src/wallet.js';
import { TxManager } from '../../src/tx.js';
import { memoryStorage } from '../../src/store.js';
import { GameError } from '../../src/errors.js';
import { fakeChain, fakeWallet } from './fake-wallet.mjs';

const PLAYER = '0x' + '55'.repeat(20), KA = '0x' + '11'.repeat(20), KEY = '0x' + '77'.repeat(20);
const E = (c, m) => new GameError(c, m || c);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
function ifAvailableLocks() {
  const held = new Set();
  return { request: async (name, opts, cb) => { if (held.has(name)) return cb(null); held.add(name); try { return await cb({ name }); } finally { held.delete(name); } } };
}
function wsetup(o = {}) {
  const chain = fakeChain({ head: 100, finalized: 50 }); const eip = fakeWallet({ chain, account: PLAYER }); const storage = memoryStorage();
  const tx = new TxManager({ provider: chain, chainId: 196, kernel: KA, storage, owner: 't', locks: o.locks ?? null, browser: false, singleProcess: true });
  const w = createWallet({ eip1193: eip, provider: chain, bg: chain, storage, tx, chainId: 196, kernel: KA, player: PLAYER, E, receiptTimeoutMs: 120, pollMs: 5, walletTimeoutMs: 30,
    readRun: async () => ({ run: {}, rescueRunId: 0 }), fundState: async () => ({ balance: 0n, need: 1n }) });
  w.markConnected();
  const send = (kind = 'W1', extra = {}) => w.send({ kind, to: kind === 'W1' ? KEY : KA, data: kind === 'W1' ? '0x' : '0x01', value: kind === 'W1' ? 5n : 0n, gas: 21_000n, gesture: w.gesture(), ...extra });
  return { chain, eip, w, send, storage };
}
/** block the FIRST chain call of `method` until released; resolves {entered, release} */
function stall(chain, method) {
  let release; const gate = new Promise((r) => { release = r; }); let done = false; const st = { entered: false, release };
  chain.onSend = async (m) => { if (m === method && !done) { done = true; st.entered = true; await gate; } };
  return st;
}
const until = async (f) => { for (let i = 0; i < 200 && !f(); i++) await sleep(2); assert.ok(f(), 'stalled call reached'); };

test('r73-1: the signer lock is NOT held while locate reads the chain: a click during locate is refused by the GATE (wallet_pending), never busy_tab', async () => {
  const t = wsetup({ locks: ifAvailableLocks() }); t.eip.script.push('dropReply');
  await t.send('W1');                                                         // UNKNOWN, mined, answer lost -> locate will look for it
  const st = stall(t.chain, 'eth_blockNumber');
  const resolving = t.w.resolve(); await until(() => st.entered);
  t.chain.onSend = null;
  await assert.rejects(() => t.send('W2'), (e) => e.code === 'wallet_pending');
  st.release(); await resolving;
});

test('r73-1: the signer lock is NOT held while finalize reads the receipt: a rescue click during finalization is not busy_tab and prompts once', async () => {
  const t = wsetup({ locks: ifAvailableLocks() });
  await t.send('W1');
  t.chain.finalized = 101; t.chain.head = 101;
  t.chain.receiptMut = () => null;                                            // a finished walk is saved but the receipt is not there yet
  await t.w.resolve();
  assert.equal(t.w.intents()[0].status, 'MATCHED');
  t.chain.receiptMut = null;
  const st = stall(t.chain, 'eth_getTransactionReceipt');
  const resolving = t.w.resolve(); await until(() => st.entered);
  const before = t.eip.sendCalls.length;
  const click = await t.send('W3', { extra: { expectedRunId: 1 } });
  assert.equal(click.status, 'MATCHED'); assert.equal(t.eip.sendCalls.length, before + 1);
  st.release(); await resolving;
});

test('r73-1: a record that changed while evidence was gathered is not patched (revalidated under the lock)', async () => {
  const t = wsetup(); t.eip.script.push('dropReply');
  await t.send('W1');
  const st = stall(t.chain, 'eth_getTransactionReceipt');                     // locate has found the tx and waits for its receipt
  const resolving = t.w.resolve(); await until(() => st.entered);
  const key = t.w._key; const doc = JSON.parse(t.storage.getItem(key)); doc.intents[0].status = 'REJECTED'; t.storage.setItem(key, JSON.stringify(doc));   // another tab ended it
  st.release(); await resolving;
  assert.equal(t.w.intents()[0].status, 'REJECTED');
});

test('r73-2: a saved terminal proof whose anchor was invalidated does NOT settle, even when the walk budget was spent by an older intent', async () => {
  const t = wsetup(); await t.send('W1'); await t.send('W2');                  // A (W1, block 101) older, B (W2, block 102)
  t.chain.head = 150; t.chain.finalized = 140;                                 // A needs 39 steps and spends the whole 32-read budget
  const key = t.w._key; const doc = JSON.parse(t.storage.getItem(key)); const B = doc.intents[1];
  B.walk = { fhash: '0x' + 'ab'.repeat(32), fheight: 105, hash: B.blockHash, height: B.blockNumber };   // a finished proof for an anchor that no longer exists
  t.storage.setItem(key, JSON.stringify(doc));
  t.chain.countByHash = () => 5;
  await t.w.resolve();
  const b = t.w.intents()[1];
  assert.equal(b.status, 'MATCHED', 'must not settle on a stale anchor');
  assert.equal(b.walk, null, 'the stale proof is dropped');
});

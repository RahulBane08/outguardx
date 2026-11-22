// W1g (Codex r74): each test here FAILED on 866e6e8 before its fix.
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
  const chain = o.chain || fakeChain({ head: 100, finalized: 50 }); const eip = o.eip || fakeWallet({ chain, account: PLAYER }); const storage = o.storage || memoryStorage();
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


/** another resolver / tab writes the record: any write bumps rev */
const touch = (t, fields) => { const key = t.w._key; const doc = JSON.parse(t.storage.getItem(key)); Object.assign(doc.intents[0], fields); doc.intents[0].rev = (doc.intents[0].rev || 0) + 1; t.storage.setItem(key, JSON.stringify(doc)); };

test('r74-1: every write bumps the intent rev (create, patch, resolution)', async () => {
  const t = wsetup(); t.eip.script.push('dropReply'); await t.send('W1');
  const r1 = t.w.intents()[0].rev;
  assert.ok(Number.isInteger(r1) && r1 > 0, 'rev after the click path: ' + r1);
  await t.w.resolve();
  assert.ok(t.w.intents()[0].rev > r1, 'resolution writes bump it too');
});

test('r74-1: a settlement gathered before another writer changed the record is dropped (rev compared), even when status/hash/blockHash look unchanged', async () => {
  const t = wsetup(); await t.send('W1');
  t.chain.finalized = 101; t.chain.head = 101;
  t.chain.receiptMut = () => null; await t.w.resolve(); t.chain.receiptMut = null;      // a finished proof is saved
  assert.equal(t.w.intents()[0].status, 'MATCHED');
  const st = stall(t.chain, 'eth_getTransactionReceipt');
  const resolvingA = t.w.resolve(); await until(() => st.entered);
  touch(t, { walk: null });                                                           // resolver B reset the proof meanwhile
  st.release(); await resolvingA;
  assert.equal(t.w.intents()[0].status, 'MATCHED', 'A\'s settlement was gathered from a proof that no longer exists');
});

test('r74-2: the cursor does not pass a nonce whose match update was dropped; the next pass finds the tx', async () => {
  const t = wsetup(); t.eip.script.push('dropReply'); await t.send('W1');               // mined at nonce 0, answer lost -> UNKNOWN
  t.chain.finalized = 101; t.chain.head = 101;
  const st = stall(t.chain, 'eth_getTransactionReceipt');                               // locate has found the tx, waits for its receipt
  const resolving = t.w.resolve(); await until(() => st.entered);
  touch(t, { status: 'SENT' });                                                       // a concurrent change: the gathered MATCHED update will be dropped
  st.release(); await resolving;
  const cur = JSON.parse(t.storage.getItem(t.w._key)).cursor;
  assert.ok(!cur || cur.next === 0, 'cursor must stay at nonce 0, got ' + JSON.stringify(cur));
  await t.w.resolve(); await t.w.resolve();
  assert.ok(['MATCHED', 'MINED'].includes(t.w.intents()[0].status), t.w.intents()[0].status);
});

test('r74-1b: a write made THROUGH patch() alone (a second resolver\'s walk commit; status/hash/blockHash unchanged) also invalidates resolver A\'s gathered settlement', async () => {
  const A = wsetup(); await A.send('W1');
  A.chain.head = 105; A.chain.finalized = 105;
  A.chain.receiptMut = () => null; await A.w.resolve(); A.chain.receiptMut = null;      // A saves a finished proof (anchor = block 105)
  assert.equal(A.w.intents()[0].status, 'MATCHED'); assert.ok(A.w.intents()[0].walk);
  const B = wsetup({ chain: A.chain, eip: A.eip, storage: A.storage });                 // another resolver on the same ledger
  const st = stall(A.chain, 'eth_getTransactionReceipt');
  const resolvingA = A.w.resolve(); await until(() => st.entered);                      // A has passed every check and holds a settlement
  const revBefore = A.w.intents()[0].rev;
  A.chain.reorg(103, []); A.chain.countByHash = () => 0;                                // the anchor (105) is rewritten; B restarts the walk but cannot settle
  await B.w.resolve();
  const i = A.w.intents()[0];
  assert.equal(i.status, 'MATCHED'); assert.ok(i.rev > revBefore, 'B wrote through patch()');
  A.chain.countByHash = null;
  st.release(); await resolvingA;
  assert.equal(A.w.intents()[0].status, 'MATCHED', 'A\'s settlement was gathered before B\'s write');
});

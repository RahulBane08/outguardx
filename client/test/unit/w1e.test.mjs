// W1e (Codex r72): each test here FAILED on d2f3e96 before its fix.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Interface } from 'ethers';
import { createWallet } from '../../src/wallet.js';
import { TxManager } from '../../src/tx.js';
import { memoryStorage } from '../../src/store.js';
import { GameError } from '../../src/errors.js';
import { ABI } from '../../src/abi.generated.js';
import { fakeChain, fakeWallet } from './fake-wallet.mjs';

const PLAYER = '0x' + '55'.repeat(20), KA = '0x' + '11'.repeat(20), KEY = '0x' + '77'.repeat(20);
const E = (c, m) => new GameError(c, m || c);
const kIface = new Interface(ABI.Kernel);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const startLog = (runId) => { const a = kIface.encodeEventLog('RunStarted', [PLAYER, runId, KEY, 99]); return [{ address: KA, topics: a.topics, data: a.data }]; };

/** an ifAvailable Web Lock fake: a held name makes the next request see `null` (busy), like the browser */
function ifAvailableLocks() {
  const held = new Set();
  return { request: async (name, opts, cb) => { if (held.has(name)) return cb(null); held.add(name); try { return await cb({ name }); } finally { held.delete(name); } } };
}
function wsetup(o = {}) {
  const chain = fakeChain({ head: 100, finalized: 50 }); const eip = fakeWallet({ chain, account: PLAYER }); const storage = memoryStorage();
  const tx = new TxManager({ provider: chain, chainId: 196, kernel: KA, storage, owner: 't', locks: o.locks ?? null, browser: false, singleProcess: true });
  const calls = []; const bg = { send: (m, p) => { calls.push([m, p]); return chain.send(m, p); } };
  const w = createWallet({ eip1193: eip, provider: chain, bg, storage, tx, chainId: 196, kernel: KA, player: PLAYER, E, receiptTimeoutMs: 120, pollMs: 5, walletTimeoutMs: 30,
    readRun: async () => ({ run: {}, rescueRunId: 0 }), fundState: async () => ({ balance: 0n, need: 1n }) });
  w.markConnected();
  const send = (kind = 'W1', extra = {}) => w.send({ kind, to: kind === 'W1' ? KEY : KA, data: kind === 'W1' ? '0x' : '0x01', value: kind === 'W1' ? 5n : 0n, gas: 21_000n, gesture: w.gesture(), ...extra });
  return { chain, eip, w, calls, send, storage };
}

test('r72-1: the walk keeps its ORIGINAL finalized anchor: F advancing one block between every pass still settles (a restart each time would never finish)', async () => {
  const t = wsetup(); await t.send();
  t.chain.head = 150; t.chain.finalized = 140;                          // 39 steps down to block 101: needs 2 passes of 32
  let status = null;
  for (let i = 0; i < 6 && status !== 'MINED'; i++) { await t.w.resolve(); t.chain.head++; t.chain.finalized++; status = t.w.intents()[0].status; }
  assert.equal(status, 'MINED');
  assert.equal(t.w.intents()[0].walk, null);
});

test('r72-1: the anchor is reorged away -> the walk restarts from the current finalized block (and settles)', async () => {
  const t = wsetup(); await t.send();
  t.chain.head = 150; t.chain.finalized = 140;
  await t.w.resolve();
  const first = t.w.intents()[0].walk; assert.ok(first && first.height > 101);
  t.chain.reorg(130, []); t.chain.finalized = 141; t.chain.head = 151;      // the saved anchor (140) now has another hash
  await t.w.resolve();
  const w2 = t.w.intents()[0].walk;
  assert.ok(w2 === null || w2.fhash !== first.fhash, 'restarted from the new finalized block');
  for (let i = 0; i < 4; i++) await t.w.resolve();
  assert.equal(t.w.intents()[0].status, 'MINED');
});

test('r72-2: ONE walk budget per pass across all intents: two eligible matches never cost more than 32 by-hash reads in total', async () => {
  const t = wsetup(); t.eip.logs = () => startLog(7);
  await t.send('W1'); await t.send('W2');                                 // two MATCHED intents (W1 -> W2 is in the table)
  t.chain.head = 200; t.chain.finalized = 190;
  t.calls.length = 0; await t.w.resolve();
  const n = t.calls.filter(([m]) => m === 'eth_getBlockByHash').length;
  assert.ok(n > 0 && n <= 32, 'by-hash reads in one pass: ' + n);
});

test('r72-2: the signer lock is NOT held across the walk: a rescue click during a pending walk is not busy_tab and prompts once', async () => {
  const t = wsetup({ locks: ifAvailableLocks() }); t.eip.logs = () => startLog(7);
  await t.send('W1'); await t.send('W2');
  t.chain.head = 200; t.chain.finalized = 190;
  let release; const gate = new Promise((r) => { release = r; }); let inWalk = false;
  t.chain.onSend = async (m) => { if (m === 'eth_getBlockByHash') { inWalk = true; await gate; } };
  const resolving = t.w.resolve();
  for (let i = 0; i < 100 && !inWalk; i++) await sleep(2);
  assert.ok(inWalk, 'the walk is in flight');
  t.chain.onSend = null;
  const before = t.eip.sendCalls.length;
  const click = await t.send('W3', { extra: { expectedRunId: 7 } });
  assert.equal(click.status, 'MATCHED'); assert.equal(t.eip.sendCalls.length, before + 1);
  release(); await resolving;
});

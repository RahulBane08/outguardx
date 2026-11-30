// W1b (Codex r65): each finding has a test here that FAILED on 57076c5 before its fix.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Wallet, ZeroAddress } from 'ethers';
import { createWallet } from '../../src/wallet.js';
import { TxManager } from '../../src/tx.js';
import { memoryStorage } from '../../src/store.js';
import { GameError } from '../../src/errors.js';
import { createLimiter, storeCoordinator } from '../../src/limiter.js';
import { chainAdapter } from '../../src/index.js';
import { mockChain, cfg, ADDR } from './_mock.mjs';
import { fakeChain, fakeWallet } from './fake-wallet.mjs';
import { rig, keyOf, fundKey, lc, sleep, code } from './wallet-rig.mjs';

const PLAYER = '0x' + '55'.repeat(20), KERNEL_A = '0x' + '11'.repeat(20), KERNEL_B = '0x' + '12'.repeat(20), KEY = '0x' + '77'.repeat(20);
const E = (c, m) => new GameError(c, m || c);
function setup(o = {}) {
  const chain = o.chain || fakeChain({ head: 100, finalized: 50 });
  const eip = o.eip || fakeWallet({ chain, account: PLAYER });
  const storage = o.storage || memoryStorage();
  const kernel = o.kernel || KERNEL_A;
  const tx = new TxManager({ provider: chain, chainId: 196, kernel, storage, owner: o.owner || 'tab', locks: o.locks ?? null, browser: false, singleProcess: true });
  const readRun = async () => ({ run: { runId: 0, status: 0, started: false }, rescueRunId: 0 });
  const fgCalls = [];
  const fg = { send: (m, p) => { fgCalls.push(m); return chain.send(m, p); } };
  const w = createWallet({ eip1193: eip, provider: fg, bg: fg, storage, tx, chainId: 196, kernel, player: PLAYER, E, receiptTimeoutMs: 120, pollMs: 5, walletTimeoutMs: o.walletTimeoutMs ?? 40,
    readRun, fundState: async () => ({ balance: 0n, need: 10n }), now: o.now, gestureTtlMs: o.gestureTtlMs, guardsForTests: !!o.guards, identityGuards: !!o.guards });
  w.markConnected();
  const w1 = (extra = {}) => ({ kind: 'W1', to: KEY, data: '0x', value: 5n, gas: 21_000n, gesture: w.gesture(), ...extra });
  return { chain, eip, storage, w, tx, w1, fgCalls };
}

// ---------------------------------------------------------------- H1
test('H1: a REJECTED resend leaves the ORIGINAL unresolved intent blocking: an ordinary fund is refused, nothing double-mines', async () => {
  const t = setup(); t.eip.script.push('never', 'reject');
  const first = await t.w.send(t.w1());
  assert.equal(first.status, 'UNKNOWN');
  const retry = await t.w.resend(first.intent.id, { gesture: t.w.gesture(), confirm: true });
  assert.equal(retry.status, 'REJECTED');
  assert.equal(t.w.intents()[0].superseded, false, 'a failed resend does not supersede the original');
  await assert.rejects(() => t.w.send(t.w1()), code('wallet_pending'));
  t.eip.held[0].approve(); await sleep(5);
  assert.equal(t.chain.countOf(PLAYER, Infinity), 1);
  assert.equal(t.eip.sendCalls.length, 2);
});

test('H1: a later top-up while an earlier transfer is still live needs the "may pay twice" confirm (and says what is live)', async () => {
  const t = setup(); t.eip.script.push('never');
  await t.w.send(t.w1());
  await assert.rejects(() => t.w.send(t.w1()), (e) => e.code === 'wallet_pending' && e.needsConfirm === true && e.live.length === 1);
  assert.equal(t.eip.sendCalls.length, 1);
  const r = await t.w.send(t.w1({ confirm: true }));
  assert.equal(t.eip.sendCalls.length, 2); assert.equal(r.status, 'MATCHED');
});

test('H1: after a SUCCESSFUL resend the superseded predecessor is still live: a further fund is refused without the confirm', async () => {
  const t = setup(); t.eip.script.push('error');
  const first = await t.w.send(t.w1());
  await t.w.resend(first.intent.id, { gesture: t.w.gesture(), confirm: true });
  assert.equal(t.w.intents()[0].superseded, true);
  await assert.rejects(() => t.w.send(t.w1()), (e) => e.code === 'wallet_pending' && e.needsConfirm === true);
});

// ---------------------------------------------------------------- cross-kind table (ruling)
test('ruling: unfinal MATCHED W1 -> W2 allowed; any other cross-kind move after an unfinal match waits for finality; a matched REVERT blocks every kind', async () => {
  const t = setup(); await t.w.send(t.w1());                                           // W1 matched, unfinal
  const w2 = await t.w.send(t.w1({ kind: 'W2', to: KERNEL_A, data: '0x01' }));
  assert.equal(w2.status, 'MATCHED');
  await assert.rejects(() => t.w.send(t.w1({ kind: 'W3', to: KERNEL_A, data: '0x02' })), code('wallet_pending'), 'W2 -> W3 is not in the table');
  const r = setup(); r.eip.script.push('approveRevert'); await r.w.send(r.w1());       // W1 matched but reverted
  await assert.rejects(() => r.w.send(r.w1({ kind: 'W2', to: KERNEL_A, data: '0x01' })), code('wallet_pending'));
});

// ---------------------------------------------------------------- H3
test('H3: a null receipt for a finalized matching nonce does NOT move the cursor; when the receipt appears the intent is found', async () => {
  const t = setup({ walletTimeoutMs: 8 }); t.eip.script.push('dropReply');
  await t.w.send(t.w1());
  const hash = t.chain.blocks.get(101).txs[0].hash;
  t.chain.finalized = 101; t.chain.failReceipt.add(hash);
  await t.w.resolve();
  const cur = JSON.parse(t.storage.getItem(t.w._key)).cursor;
  assert.ok(!cur || cur.next === 0, 'cursor stays at nonce 0, got ' + JSON.stringify(cur));
  t.chain.failReceipt.delete(hash);
  await t.w.resolve(); await t.w.resolve();                     // pass 1 finds the match, pass 2 walks + settles
  assert.equal(t.w.intents()[0].status, 'MINED');
});

test('H3: settlement needs a FRESH receipt: receipt unavailable, other block hash, other tx hash, or no explicit status -> stays MATCHED', async () => {
  const t = setup(); await t.w.send(t.w1());
  const tx = t.chain.blocks.get(101).txs[0]; t.chain.finalized = 101;
  for (const mut of [null, (r) => ({ ...r, blockHash: '0x' + 'ee'.repeat(32) }), (r) => ({ ...r, transactionHash: '0x' + 'ee'.repeat(32) }), (r) => ({ ...r, status: undefined })]) {
    t.chain.receiptMut = mut ? mut : () => null;
    await t.w.resolve();
    assert.equal(t.w.intents()[0].status, 'MATCHED', String(mut));
  }
  t.chain.receiptMut = null; await t.w.resolve();
  assert.equal(t.w.intents()[0].status, 'MINED');
  void tx;
});

test('H3: the settled outcome comes from the fresh receipt, not the cached one (cached ok, final receipt reverted -> REVERTED)', async () => {
  const t = setup(); await t.w.send(t.w1());
  assert.equal(t.w.intents()[0].ok, true);
  t.chain.finalized = 101; t.chain.receiptMut = (r) => ({ ...r, status: '0x0' });
  await t.w.resolve();
  assert.equal(t.w.intents()[0].status, 'REVERTED');
});

// ---------------------------------------------------------------- M4
test('M4: the gesture is re-checked right before eth_sendTransaction: it expired during the preflight -> gesture_required, 0 prompts, intent REJECTED', async () => {
  let clock = 1000; const t = setup({ now: () => clock, gestureTtlMs: 500 });
  await assert.rejects(() => t.w.send(t.w1({ checks: async () => { clock += 600; } })), code('gesture_required'));
  assert.equal(t.eip.sendCalls.length, 0);
  assert.equal(t.w.intents()[0].status, 'REJECTED');
});

test('M4: connect() needs a gesture: none -> gesture_required and the wallet is never asked for accounts', async () => {
  const r = rig();
  await assert.rejects(() => r.a.connect(undefined), code('gesture_required'));
  await assert.rejects(() => r.a.connect('g-made-up'), code('gesture_required'));
  assert.equal(r.eip.requests.filter((m) => m === 'eth_requestAccounts').length, 0);
  await r.a.connect(r.a.gesture());
  assert.equal(r.eip.requests.filter((m) => m === 'eth_requestAccounts').length, 1);
});

// ---------------------------------------------------------------- H2
test('H2: wallet mode needs explicit durable storage: none, or memoryStorage, -> storage_unavailable and the wallet is never asked', async () => {
  for (const storage of [undefined, memoryStorage()]) {
    const chain = fakeChain({ head: 1000, finalized: 900 }); const eip = fakeWallet({ chain, account: ADDR.player });
    const a = chainAdapter(cfg(mockChain(), { player: undefined, walletProvider: eip, storage }));
    await assert.rejects(() => a.connect(a.gesture()), code('storage_unavailable'));
    assert.equal(eip.requests.filter((m) => m === 'eth_requestAccounts').length, 0);
    assert.equal(eip.sendCalls.length, 0);
  }
});

test('H2: a durable storage (not processLocal) is accepted', async () => {
  const m = new Map(); const st = { getItem: (k) => (m.has(k) ? m.get(k) : null), setItem: (k, v) => void m.set(k, String(v)), removeItem: (k) => void m.delete(k) };
  const chain = fakeChain({ head: 1000, finalized: 900 }); const eip = fakeWallet({ chain, account: ADDR.player });
  const mk = () => chainAdapter(cfg(mockChain({ handlers: { engine: () => [ADDR.engine] } }), { player: undefined, walletProvider: eip, storage: st, locks: { request: (n, o, cb) => cb({ name: n }) }, browser: false }));
  const a = mk(); const c1 = await a.connect(a.gesture());
  const b = mk(); const c2 = await b.connect(b.gesture());
  assert.equal(c1.sessionKey, c2.sessionKey, 'a reload keeps the key');
});

// ---------------------------------------------------------------- M5
test('M5: the gate is signer-wide across Kernels: an UNKNOWN under Kernel A blocks a request under Kernel B (same chain, same player)', async () => {
  const st = memoryStorage(); const chain = fakeChain({ head: 100, finalized: 50 }); const eip = fakeWallet({ chain, account: PLAYER });
  const a = setup({ storage: st, chain, eip, kernel: KERNEL_A }); const b = setup({ storage: st, chain, eip, kernel: KERNEL_B });
  eip.script.push('error');
  await a.w.send(a.w1());
  await assert.rejects(() => b.w.send(b.w1()), code('wallet_pending'));
  assert.equal(eip.sendCalls.length, 1);
});

test('M5: a late wallet answer is recorded under the same signer lock, and only on its own intent', async () => {
  const names = []; const locks = { request: (n, o, cb) => { names.push(n); return cb({ name: n }); } };
  const t = setup({ locks }); t.eip.script.push('never');
  await t.w.send(t.w1());
  const before = names.length;
  t.eip.held[0].approve(); await sleep(15);
  assert.ok(names.length > before, 'the late callback took the lock');
  assert.equal(names[names.length - 1], `ogx:196:${PLAYER}`);
  assert.equal(t.w.intents()[0].status, 'SENT');
});

test('M5b: a late answer on a BUSY signer lock retries 1 s apart (LATE_RETRY_MS), not at pollMs (Codex 891e7195)', async () => {
  const chain = fakeChain({ head: 100, finalized: 50 }); const eip = fakeWallet({ chain, account: PLAYER }); const storage = memoryStorage();
  const real = new TxManager({ provider: chain, chainId: 196, kernel: KERNEL_A, storage, owner: 'tab', locks: null, browser: false, singleProcess: true });
  let busy = false; const waits = [];
  const tx = { withSigner: (...a) => (busy ? Promise.reject(new GameError('busy_tab', 'busy')) : real.withSigner(...a)) };
  const w = createWallet({ eip1193: eip, provider: { send: (m, p) => chain.send(m, p) }, storage, tx, chainId: 196, kernel: KERNEL_A, player: PLAYER, E,
    pollMs: 5, walletTimeoutMs: 20, receiptTimeoutMs: 50, sleep: async (ms) => { if (busy) waits.push(ms); await sleep(1); },
    readRun: async () => ({ run: { runId: 0, status: 0, started: false }, rescueRunId: 0 }), fundState: async () => ({ balance: 0n, need: 10n }) });
  w.markConnected(); eip.script.push('never');
  const r = await w.send({ kind: 'W1', to: KEY, data: '0x', value: 5n, gas: 21_000n, gesture: w.gesture() });
  assert.equal(r.status, 'UNKNOWN');
  busy = true; eip.held[0].approve(); await sleep(40);
  assert.deepEqual(waits, [1000, 1000, 1000, 1000, 1000], 'late-answer retry waits ' + JSON.stringify(waits));
});
test('bg batch above the lane share is refused with a clear error, not a TypeError (memoryCoordinator)', async () => {
  const { memoryCoordinator } = await import('../../src/limiter.js');
  const co = memoryCoordinator({ rate: 12, bgRate: 4 });
  assert.throws(() => co.reserve(5, 'bg'), /background batch of 5 exceeds the 4 requests\/s background budget/);
});

test('M5: sweep takes the wallet gate lock FIRST and the key lock inside it (fixed order)', async () => {
  const names = []; const locks = { request: (n, o, cb) => { names.push(n); return cb({ name: n }); } };
  const r = rig({ cfg: { locks, browser: false } }); await r.a.connect(r.a.gesture()); r.chain.gasPrice = 10n ** 9n; fundKey(r);
  names.length = 0;
  await assert.rejects(() => r.a.sweepKeys(), () => true);
  const gate = names.findIndex((n) => n === `ogx:196:${lc(ADDR.player)}`), key = names.findIndex((n) => n === `ogx:196:${lc(keyOf(r))}`);
  assert.ok(gate >= 0 && key > gate, JSON.stringify(names));
});

// ---------------------------------------------------------------- M6
test('M6: identityGuards cannot be switched on yet (bad_config); W4/W5 intents are never resendable', async () => {
  const r = rig();
  assert.throws(() => chainAdapter(cfg(r.p, { walletProvider: r.eip, identityGuards: true })), code('bad_config'));
  const t = setup({ guards: true });
  t.eip.script.push('error', 'error');
  const w4 = await t.w.send(t.w1({ kind: 'W4', to: KERNEL_A, data: '0x03' }));
  await assert.rejects(() => t.w.resend(w4.intent.id, { gesture: t.w.gesture(), confirm: true }), code('wallet_pending'));
  assert.equal(t.eip.sendCalls.length, 1);
});

// ---------------------------------------------------------------- M7
test('M7: cold reload with two keys, the OLDER bound to the live run: connect selects the bound key, and reconcile visits every retained key', async () => {
  const st = memoryStorage(); const older = Wallet.createRandom(), newer = Wallet.createRandom();
  st.setItem(`ogx:sks:196:${lc(ADDR.player)}`, JSON.stringify([{ address: older.address, pk: older.privateKey, createdAt: 1, boundRunId: 3 }, { address: newer.address, pk: newer.privateKey, createdAt: 2 }]));
  const r = rig({ storage: st });
  r.st.runId = 3; r.st.started = true; r.st.status = 0; r.st.sessionKey = older.address;
  await r.a.connect(r.a.gesture());
  assert.equal(r.a._identity().sessionKey, older.address);
  const seen = []; const real = r.a._tx.withSigner.bind(r.a._tx);
  r.a._tx.withSigner = (sg, fn) => { seen.push(lc(sg.address)); return real(sg, fn); };
  await r.a.reconcile();
  assert.ok(seen.includes(lc(older.address)) && seen.includes(lc(newer.address)), seen.join(','));
});

// ---------------------------------------------------------------- M8
test('M8: background reads are capped at 2/s ACROSS tabs (3 tabs on one store) and a 4th tab\'s foreground still progresses', async () => {
  let t = 1_000_000; const timers = [];
  const now = () => t; const sleepV = (ms) => new Promise((res) => timers.push({ at: t + Math.max(0, ms), res }));
  let chainP = Promise.resolve(); const locks = { request: (_n, fn) => { const run = chainP.then(fn); chainP = run.catch(() => {}); return run; } };
  let raw = null; const store = { get: () => raw, set: (v) => { raw = v; } };
  const tab = () => createLimiter({ coordinator: storeCoordinator({ locks, store, now }), now, sleep: sleepV, random: () => 0 });
  const [a, b, c, d] = [tab(), tab(), tab(), tab()];
  const bgStamps = [], fgStamps = [], all = [];
  const ps = [];
  for (const l of [a, b, c]) for (let i = 0; i < 12; i++) ps.push(l.lane('bg').run(async () => { bgStamps.push(now()); all.push(now()); }));
  for (let i = 0; i < 10; i++) ps.push(d.run(async () => { fgStamps.push(now()); all.push(now()); }));
  let done = false; const allp = Promise.all(ps); allp.then(() => { done = true; });
  while (!done) { await new Promise((r) => setImmediate(r)); if (done) break; if (timers.length) { timers.sort((x, y) => x.at - y.at); const x = timers.shift(); t = Math.max(t, x.at); x.res(); } }
  const per = (xs) => Math.max(...xs.map((s) => xs.filter((y) => y >= s && y < s + 1000).length));
  assert.ok(per(bgStamps) <= 2, 'bg per second across tabs ' + per(bgStamps));
  assert.ok(per(all) <= 6, 'total ' + per(all));
  assert.ok(Math.max(...fgStamps) - 1_000_000 <= 3000, 'the foreground reveal tab finished within 3 s: ' + (Math.max(...fgStamps) - 1_000_000));
});

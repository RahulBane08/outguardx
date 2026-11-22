// CA3 (Codex r31 a/b/c): signer lease fencing, UNKNOWN vs dropped, retry() inside the signer queue. Mock RPC, no chain, no keys of value.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Wallet, Transaction } from 'ethers';
import { TxManager } from '../../src/tx.js';
import { memoryStorage, Lease } from '../../src/store.js';

const KERNEL = '0x' + '11'.repeat(20);
const TO = '0x' + '22'.repeat(20);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/** Mock JSON-RPC: records sends; receipts/nonces are scripted per test. */
function mockProvider(o = {}) {
  const p = {
    sent: [], blockTxs: new Map(), blockHashes: new Map(), blockErr: null, latestNonce: 0, pendingNonce: 0, receipts: new Map(), receiptErr: null, receiptCalls: 0, block: 100,
    async send(m, params) {
      if (m === 'eth_gasPrice') return '0x3b9aca00';
      if (m === 'eth_getBalance') return '0x' + (10n ** 21n).toString(16);
      if (m === 'eth_getTransactionCount') return '0x' + (params[1] === 'latest' ? p.latestNonce : p.pendingNonce).toString(16);
      if (m === 'eth_sendRawTransaction') { p.sent.push(params[0]); p.pendingNonce = Math.max(p.pendingNonce, Transaction.from(params[0]).nonce + 1); return Transaction.from(params[0]).hash; }
      if (m === 'eth_blockNumber') return '0x' + p.block.toString(16);
      if (m === 'eth_getBlockByNumber') {
        const n = Number(BigInt(params[0]));
        if (p.blockErr) throw p.blockErr;
        if (n > p.block) return null;
        return { number: params[0], hash: (p.blockHashes.get(n) || '0xb' + n.toString(16)), transactions: p.blockTxs.get(n) || [] };
      }
      throw new Error('unexpected ' + m);
    },
    async getBlockNumber() { return p.block; },
    async getTransactionReceipt(h) {
      p.receiptCalls++;
      if (p.onReceipt) p.onReceipt(h, p.receiptCalls);
      if (p.receiptErr) throw p.receiptErr;
      return p.receipts.get(h) || null;
    },
    async getTransaction() { return null; },
    ...o,
  };
  return p;
}
const okReceipt = (block = 101) => ({ blockNumber: block, status: 1, gasUsed: 21000n, index: 0 });
const signerOf = (w) => ({ address: w.address, wallet: w });
const mgr = (provider, storage, extra = {}) => new TxManager({ provider, chainId: 196, kernel: KERNEL, storage, owner: 'tab-' + Math.random().toString(36).slice(2),
  browser: false, pollMs: 5, receiptTimeoutMs: 120, rebroadcastRounds: 1, leaseTtlMs: 1000, ...extra });
const spec = (key) => ({ key, kind: 'think', to: TO, data: '0x', gasLimit: 21000n, runId: 1, turn: 0 });

// ------------------------------------------------------------------ (a) lease
test('CA3a lease: a stale owner cannot reclaim the lease from its successor (refresh after expiry is fenced)', () => {
  const st = memoryStorage();
  let t = 0; const now = () => t;
  const A = new Lease(st, 'x', 'A', 100, now), B = new Lease(st, 'x', 'B', 100, now);
  assert.equal(A.tryAcquire(), true);
  t = 150;                                       // A stalls past its ttl (RPC stall)
  assert.equal(B.tryAcquire(), true, 'B takes over the expired lease');
  try { A.refresh(); } catch (e) { assert.equal(e.code, 'busy_tab'); }   // A wakes up and refreshes (fixed code: fenced -> busy_tab)
  assert.equal(JSON.parse(st.getItem('ogx:lock:x')).owner, 'B', 'B must still own the lease after A.refresh()');
  assert.equal(A.held, false, 'A must know it lost the lease');
  assert.throws(() => A.assertHeld(), (e) => e.code === 'busy_tab');
  assert.doesNotThrow(() => B.assertHeld());
});

test('CA3a lease: expired but NOT taken by anyone -> the owner keeps going (slow RPC poll longer than the ttl is not a takeover)', () => {
  const st = memoryStorage();
  let t = 0; const now = () => t;
  const A = new Lease(st, 'w', 'A', 100, now);
  assert.equal(A.tryAcquire(), true);
  t = 1000;                                      // one poll took 10x the ttl; no other tab exists
  assert.doesNotThrow(() => A.assertHeld());
  assert.doesNotThrow(() => A.refresh());
  assert.equal(JSON.parse(st.getItem('ogx:lock:w')).until, 1100, 'refresh renewed it');
});

test('CA3a lease: B reads a stale "free" (non-atomic cross-tab storage) and both acquire -> only one passes the fencing check', () => {
  const st = memoryStorage();
  const now = () => 0;
  const real = st.getItem; let staleOnce = false;
  st.getItem = (k) => { if (staleOnce && k === 'ogx:lock:y') { staleOnce = false; return null; } return real(k); };
  const A = new Lease(st, 'y', 'A', 100, now), B = new Lease(st, 'y', 'B', 100, now);
  assert.equal(A.tryAcquire(), true);
  staleOnce = true;                              // B's read races A's write: it sees no lease
  assert.equal(B.tryAcquire(), true);
  const ok = [A, B].filter((L) => { try { L.assertHeld(); return true; } catch { return false; } });
  assert.deepEqual(ok.map((L) => L.owner), ['B'], 'exactly one tab (the last writer) may sign');
});

test('CA3a TxManager: a tab whose lease was taken over mid-operation does not sign or send', async () => {
  const st = memoryStorage();
  const prov = mockProvider();
  let t = 0; const now = () => t;
  const w = Wallet.createRandom();
  const A = mgr(prov, st, { now, owner: 'A', leaseTtlMs: 100 }), B = mgr(prov, st, { now, owner: 'B', leaseTtlMs: 100 });
  let release;
  const gate = new Promise((r) => { release = r; });
  const pa = A.withSigner(signerOf(w), async (ctx) => { await gate; return ctx.sendNoWait(spec('k-A')); });
  await sleep(5);
  t = 500;                                       // A's lease expired while it was stalled
  const rb = await B.withSigner(signerOf(w), (ctx) => ctx.sendNoWait(spec('k-B')));
  assert.equal(rb.state, 'sent');
  const sentBefore = prov.sent.length;
  release();
  await assert.rejects(pa, (e) => e.code === 'busy_tab');
  assert.equal(prov.sent.length, sentBefore, 'A sent nothing after losing the lease');
  assert.equal(A.ledger(w.address).byKey('k-A'), null, 'A persisted no signed tx either');
});

test('CA3a lease: same owner name, older Lease object (expired, re-acquired by a newer one) is fenced by its token', () => {
  const st = memoryStorage();
  let t = 0; const now = () => t;
  const L1 = new Lease(st, 'z', 'A', 100, now), L2 = new Lease(st, 'z', 'A', 100, now);
  assert.equal(L1.tryAcquire(), true);
  t = 150;
  assert.equal(L2.tryAcquire(), true);
  assert.throws(() => L1.assertHeld(), (e) => e.code === 'busy_tab');
  L1.release();
  assert.doesNotThrow(() => L2.assertHeld(), 'the stale object must not delete the newer lease on release');
});

test('CA3a TxManager: lease lost DURING the pre-sign RPC calls (after refresh) -> no signature, no send', async () => {
  const st = memoryStorage();
  let t = 0; const now = () => t;
  const w = Wallet.createRandom();
  const B = mgr(mockProvider(), st, { now, owner: 'B', leaseTtlMs: 100 });
  const prov = mockProvider();
  const base = prov.send;
  prov.send = async (m, params) => {
    if (m === 'eth_getTransactionCount' && params[1] === 'pending' && t === 0) {   // A's last pre-sign read stalls; B takes over meanwhile
      t = 500; B.withSigner(signerOf(w), async () => {}).catch(() => {});
      await sleep(5);
      st.setItem('ogx:lock:196:' + w.address.toLowerCase(), JSON.stringify({ owner: 'B', token: 'b1', until: 10_000 }));
    }
    return base(m, params);
  };
  const A = mgr(prov, st, { now, owner: 'A', leaseTtlMs: 100 });
  let signed = 0;
  const wrapped = { address: w.address, wallet: { signTransaction: (x) => { signed++; return w.signTransaction(x); } } };
  await assert.rejects(A.withSigner(wrapped, (ctx) => ctx.sendNoWait(spec('k-late'))), (e) => e.code === 'busy_tab');
  assert.equal(signed, 0, 'A never signed after losing the lease');
  assert.equal(prov.sent.length, 0);
});

test('CA3a TxManager uses Web Locks when available (exclusive per signer)', async () => {
  const calls = [];
  const locks = { async request(name, opts, fn) { calls.push([name, opts.mode]); return fn({ name }); } };
  const prov = mockProvider();
  const w = Wallet.createRandom();
  const M = mgr(prov, memoryStorage(), { locks });
  await M.withSigner(signerOf(w), async () => 1);
  assert.equal(calls.length, 1);
  assert.equal(calls[0][1], 'exclusive');
  assert.equal(calls[0][0], `ogx:196:${w.address.toLowerCase()}`, 'scoped to chain + signer, not kernel');
});

test('CA3a Web Lock held by another tab -> busy_tab, fn never runs', async () => {
  const locks = { async request(name, opts, fn) { assert.equal(opts.ifAvailable, true); return fn(null); } };
  const M = mgr(mockProvider(), memoryStorage(), { locks });
  let ran = false;
  await assert.rejects(M.withSigner(signerOf(Wallet.createRandom()), async () => { ran = true; }), (e) => e.code === 'busy_tab');
  assert.equal(ran, false);
});

// ------------------------------------------------------------------ (b) UNKNOWN vs dropped
test('CA3b receipt RPC outage + nonce consumed -> tx_unknown (record stays open), never tx_failed/dropped', async () => {
  const prov = mockProvider();
  const st = memoryStorage();
  const w = Wallet.createRandom();
  const M = mgr(prov, st);
  const rec = await M.withSigner(signerOf(w), (ctx) => ctx.sendNoWait(spec('k1')));
  prov.receiptErr = Object.assign(new Error('fetch failed'), { code: 'NETWORK_ERROR' });
  prov.latestNonce = 1;                          // our tx (or another) consumed nonce 0; receipts are unreadable
  prov.onReceipt = () => { prov.block++; };      // the chain keeps moving during the outage (an outage read as "no receipt" would look like a replacement)
  await assert.rejects(M.withSigner(signerOf(w), (ctx) => ctx.settle(rec)), (e) => e.code === 'tx_unknown');
  const r = M.ledger(w.address).byKey('k1');
  assert.notEqual(r.state, 'dropped');
  assert.equal(r.state, 'sent');
});

test('CA3b receipt index lag: nonce consumed but receipt appears a few polls later -> mined, not dropped', async () => {
  const prov = mockProvider();
  const w = Wallet.createRandom();
  const M = mgr(prov, memoryStorage(), { receiptTimeoutMs: 2000 });
  const rec = await M.withSigner(signerOf(w), (ctx) => ctx.sendNoWait(spec('k2')));
  prov.latestNonce = 1;
  prov.onReceipt = (h, n) => { if (n >= 4) prov.receipts.set(h, okReceipt()); };
  const done = await M.withSigner(signerOf(w), (ctx) => ctx.settle(rec));
  assert.equal(done.state, 'mined');
});

test('CA3b while a record is UNKNOWN with its nonce consumed, a fresh logical send is blocked (tx_unknown)', async () => {
  const prov = mockProvider();
  const w = Wallet.createRandom();
  const M = mgr(prov, memoryStorage());
  const rec = await M.withSigner(signerOf(w), (ctx) => ctx.sendNoWait(spec('k3')));
  prov.receiptErr = new Error('fetch failed');
  prov.latestNonce = 1;
  await assert.rejects(M.withSigner(signerOf(w), (ctx) => ctx.settle(rec)), (e) => e.code === 'tx_unknown');
  const n = prov.sent.length;
  await assert.rejects(M.withSigner(signerOf(w), (ctx) => ctx.sendNoWait(spec('k4'))), (e) => e.code === 'tx_unknown');
  assert.equal(prov.sent.length, n, 'nothing new was broadcast');
});

test('CA3b (r33) absence is never evidence: nonce consumed + clean null receipts over 50 blocks, no tx in any block -> tx_unknown, record stays sent', async () => {
  const prov = mockProvider();
  const w = Wallet.createRandom();
  const M = mgr(prov, memoryStorage(), { receiptTimeoutMs: 300, rebroadcastRounds: 0 });
  const rec = await M.withSigner(signerOf(w), (ctx) => ctx.sendNoWait(spec('k5')));
  prov.latestNonce = 1;
  prov.onReceipt = () => { if (prov.block < 150) prov.block += 5; };
  await assert.rejects(M.withSigner(signerOf(w), (ctx) => ctx.settle(rec)), (e) => e.code === 'tx_unknown');
  assert.ok(prov.block >= 150, 'the chain moved 50 blocks');
  assert.equal(M.ledger(w.address).byKey('k5').state, 'sent');
});

test('CA3b (r33) competitor evidence: a DIFFERENT tx with our (sender, nonce) in a confirmed block -> dropped / tx_failed, competitor recorded', async () => {
  const prov = mockProvider();
  const w = Wallet.createRandom();
  const M = mgr(prov, memoryStorage(), { receiptTimeoutMs: 2000 });
  const rec = await M.withSigner(signerOf(w), (ctx) => ctx.sendNoWait(spec('k5b')));
  prov.latestNonce = 1;
  const other = '0x' + 'cd'.repeat(32);
  prov.blockTxs.set(101, [{ from: w.address, nonce: '0x0', hash: other }]);
  prov.onReceipt = () => { if (prov.block < 110) prov.block++; };
  await assert.rejects(M.withSigner(signerOf(w), (ctx) => ctx.settle(rec)), (e) => e.code === 'tx_failed' && e.message.includes(other));
  const r = M.ledger(w.address).byKey('k5b');
  assert.equal(r.state, 'dropped');
  assert.deepEqual(r.competitor, { hash: other, block: 101 });
});

test('CA3b (r33) competitor found but NOT yet confirmed (reorg window) -> not dropped yet', async () => {
  const prov = mockProvider();
  const w = Wallet.createRandom();
  const M = mgr(prov, memoryStorage(), { receiptTimeoutMs: 200, rebroadcastRounds: 0 });
  const rec = await M.withSigner(signerOf(w), (ctx) => ctx.sendNoWait(spec('k5c')));
  prov.latestNonce = 1;
  prov.block = 101;
  prov.blockTxs.set(101, [{ from: w.address, nonce: '0x0', hash: '0x' + 'cd'.repeat(32) }]);
  await assert.rejects(M.withSigner(signerOf(w), (ctx) => ctx.settle(rec)), (e) => e.code === 'tx_unknown');
  assert.equal(M.ledger(w.address).byKey('k5c').state, 'sent');
});

test('CA3b (r33) OUR hash found in a block but the receipt lags for 20 blocks -> never dropped; mined once the receipt appears', async () => {
  const prov = mockProvider();
  const w = Wallet.createRandom();
  const M = mgr(prov, memoryStorage(), { receiptTimeoutMs: 3000 });
  const rec = await M.withSigner(signerOf(w), (ctx) => ctx.sendNoWait(spec('k5d')));
  prov.latestNonce = 1;
  prov.blockTxs.set(101, [{ from: w.address, nonce: '0x0', hash: rec.hash }]);
  prov.onReceipt = (h, n) => { if (prov.block < 121) prov.block++; else prov.receipts.set(rec.hash, okReceipt()); };
  const done = await M.withSigner(signerOf(w), (ctx) => ctx.settle(rec));
  assert.equal(done.state, 'mined');
});

test('CA3b (r34) reorg AFTER our tx was seen in a block: the sighting is re-verified; a confirmed competitor then resolves to dropped', async () => {
  const prov = mockProvider();
  const w = Wallet.createRandom();
  const M = mgr(prov, memoryStorage(), { receiptTimeoutMs: 150, rebroadcastRounds: 0 });
  const rec = await M.withSigner(signerOf(w), (ctx) => ctx.sendNoWait(spec('k-reorg')));
  prov.latestNonce = 1;
  prov.blockTxs.set(100, [{ from: w.address, nonce: '0x0', hash: rec.hash }]);
  await assert.rejects(M.withSigner(signerOf(w), (ctx) => ctx.settle(rec)), (e) => e.code === 'tx_unknown');
  assert.equal(M.ledger(w.address).byKey('k-reorg').ownBlock, 100, 'own sighting recorded');
  const other = '0x' + 'bb'.repeat(32);
  prov.blockTxs.set(100, [{ from: w.address, nonce: '0x0', hash: other }]); prov.blockHashes.set(100, '0xreorged');
  prov.block = 110;
  await assert.rejects(M.withSigner(signerOf(w), (ctx) => ctx.settle(M.ledger(w.address).byKey('k-reorg'))), (e) => e.code === 'tx_failed');
  const r = M.ledger(w.address).byKey('k-reorg');
  assert.equal(r.state, 'dropped'); assert.equal(r.competitor.hash, other);
});

test('CA3b (r34) a competitor reorged INTO an already-scanned unconfirmed block is still found (the tail is rescanned)', async () => {
  const prov = mockProvider();
  const w = Wallet.createRandom();
  const M = mgr(prov, memoryStorage(), { receiptTimeoutMs: 150, rebroadcastRounds: 0 });
  const rec = await M.withSigner(signerOf(w), (ctx) => ctx.sendNoWait(spec('k-tail')));
  prov.latestNonce = 1;
  prov.block = 106;                                // blocks 100..106 scanned, all empty
  await assert.rejects(M.withSigner(signerOf(w), (ctx) => ctx.settle(rec)), (e) => e.code === 'tx_unknown');
  const other = '0x' + 'ee'.repeat(32);
  prov.blockTxs.set(105, [{ from: w.address, nonce: '0x0', hash: other }]); prov.blockHashes.set(105, '0xnew105');
  prov.block = 112;
  await assert.rejects(M.withSigner(signerOf(w), (ctx) => ctx.settle(M.ledger(w.address).byKey('k-tail'))), (e) => e.code === 'tx_failed');
  assert.equal(M.ledger(w.address).byKey('k-tail').competitor.block, 105);
});

test('CA3b (r33) block reads failing -> no evidence -> tx_unknown (not dropped)', async () => {
  const prov = mockProvider();
  const w = Wallet.createRandom();
  const M = mgr(prov, memoryStorage(), { receiptTimeoutMs: 200, rebroadcastRounds: 0 });
  const rec = await M.withSigner(signerOf(w), (ctx) => ctx.sendNoWait(spec('k5e')));
  prov.latestNonce = 1;
  prov.blockTxs.set(101, [{ from: w.address, nonce: '0x0', hash: '0x' + 'cd'.repeat(32) }]);
  prov.blockErr = new Error('fetch failed');
  prov.onReceipt = () => { if (prov.block < 120) prov.block++; };
  await assert.rejects(M.withSigner(signerOf(w), (ctx) => ctx.settle(rec)), (e) => e.code === 'tx_unknown');
  assert.equal(M.ledger(w.address).byKey('k5e').state, 'sent');
});

test('CA3a (r33) stale tab whose broadcast ack returns AFTER a successor took over writes nothing and sends nothing more', async () => {
  const st = memoryStorage();
  let t = 0; const now = () => t;
  const w = Wallet.createRandom();
  const prov = mockProvider();
  let ack; const ackGate = new Promise((r) => { ack = r; });
  const base = prov.send;
  let stall = true;
  prov.send = async (m, params) => {
    if (m === 'eth_sendRawTransaction' && stall) { stall = false; const r = await base(m, params); await ackGate; return r; }
    return base(m, params);
  };
  const A = mgr(prov, st, { now, owner: 'A', leaseTtlMs: 100 }), B = mgr(prov, st, { now, owner: 'B', leaseTtlMs: 100 });
  const pa = A.withSigner(signerOf(w), (ctx) => ctx.sendNoWait(spec('k-ack')));
  await sleep(20);
  t = 500;                                       // A stalls on the ack; B takes over and settles the SAME record
  prov.receipts.set(A.ledger(w.address).byKey('k-ack').hash, okReceipt());
  const rb = await B.withSigner(signerOf(w), (ctx) => ctx.settle(ctx.ledger.byKey('k-ack')));
  assert.equal(rb.state, 'mined');
  const sent = prov.sent.length;
  ack();
  await assert.rejects(pa, (e) => e.code === 'busy_tab');
  assert.equal(A.ledger(w.address).byKey('k-ack').state, 'mined', 'A did not overwrite B\'s mined record with "sent"');
  assert.equal(prov.sent.length, sent);
});

test('CA3a (r33) browser context without Web Locks -> fail closed (busy_tab), nothing runs', async () => {
  const M = mgr(mockProvider(), memoryStorage(), { browser: true, locks: null });
  let ran = false;
  await assert.rejects(M.withSigner(signerOf(Wallet.createRandom()), async () => { ran = true; }), (e) => e.code === 'busy_tab');
  assert.equal(ran, false);
});

test('CA3a (r33) node + non-process-local storage + no locks -> fail closed unless singleProcess', async () => {
  const ext = memoryStorage(); delete ext.processLocal;
  const M = mgr(mockProvider(), ext, { locks: null });
  await assert.rejects(M.withSigner(signerOf(Wallet.createRandom()), async () => 1), (e) => e.code === 'busy_tab');
  const M2 = mgr(mockProvider(), ext, { locks: null, singleProcess: true });
  assert.equal(await M2.withSigner(signerOf(Wallet.createRandom()), async () => 1), 1);
});

test('CA3a (r33) browser detection: window / worker globals count as a browser', async () => {
  const { browserLike } = await import('../../src/tx.js');
  assert.equal(browserLike(), false);
  globalThis.importScripts = () => {};
  try { assert.equal(browserLike(), true, 'a worker'); } finally { delete globalThis.importScripts; }
  globalThis.window = {};
  try { assert.equal(browserLike(), true, 'a page'); } finally { delete globalThis.window; }
});

// ------------------------------------------------------------------ (c) retry
test('CA3c tx_unknown.retry() runs inside the signer queue (waits for the op holding it)', async () => {
  const prov = mockProvider();
  const w = Wallet.createRandom();
  const M = mgr(prov, memoryStorage());
  const rec = await M.withSigner(signerOf(w), (ctx) => ctx.sendNoWait(spec('k6')));
  let err;
  try { await M.withSigner(signerOf(w), (ctx) => ctx.settle(rec)); } catch (e) { err = e; }
  assert.equal(err?.code, 'tx_unknown');
  let release; const gate = new Promise((r) => { release = r; });
  const busy = M.withSigner(signerOf(w), async () => { await gate; });
  await sleep(5);
  const before = prov.receiptCalls;
  const pr = err.retry();
  await sleep(60);
  assert.equal(prov.receiptCalls, before, 'retry() did not touch the RPC while another op held the signer');
  prov.receipts.set(rec.hash, okReceipt());
  release(); await busy;
  const done = await pr;
  assert.equal(done.state, 'mined');
});

test('CA3c tx_unknown.retry() reloads the durable record (another instance already settled it)', async () => {
  const prov = mockProvider();
  const st = memoryStorage();
  const w = Wallet.createRandom();
  const M = mgr(prov, st);
  const rec = await M.withSigner(signerOf(w), (ctx) => ctx.sendNoWait(spec('k7')));
  let err;
  try { await M.withSigner(signerOf(w), (ctx) => ctx.settle(rec)); } catch (e) { err = e; }
  assert.equal(err?.code, 'tx_unknown');
  // another tab mined it via a fee replacement and wrote the ledger; our in-memory rec is stale (old hash only)
  const L = M.ledger(w.address); const durable = L.byKey('k7');
  const otherHash = '0x' + 'ab'.repeat(32);
  durable.hashes.push(otherHash); durable.hash = otherHash; durable.state = 'mined'; durable.receipt = { blockNumber: 105, status: 1, gasUsed: '21000', index: 0 };
  L.upsert(durable);
  const calls = prov.receiptCalls;
  const done = await err.retry();
  assert.equal(done.hash, otherHash);
  assert.equal(done.state, 'mined');
  assert.equal(prov.receiptCalls, calls, 'no polling needed: the durable record is final');
});

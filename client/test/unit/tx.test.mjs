// CA3 (Codex r31 a/b/c): signer lease fencing, UNKNOWN vs dropped, retry() inside the signer queue. Mock RPC, no chain, no keys of value.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Wallet, Transaction } from 'ethers';
import { TxManager } from '../../src/tx.js';
import { memoryStorage, Lease } from '../../src/store.js';

const KERNEL = '0x' + '11'.repeat(20);
const TO = '0x' + '22'.repeat(20);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/** real-length (32-byte) block hash of the default chain at height n; hex tail = height */
const bh = (n) => '0x' + 'b'.repeat(16) + n.toString(16).padStart(48, '0');
const RE = (c) => '0x' + String(c).repeat(64);                      // distinct real-length hashes for reorg / fork cases

/** Mock JSON-RPC: records sends; receipts/nonces are scripted per test. */
function mockProvider(o = {}) {
  const p = {
    sent: [], reads: [], blockTxs: new Map(), blockHashes: new Map(), parents: new Map(), hashReads: 0, hashFn: null, blockErr: null, latestNonce: 0, pendingNonce: 0, receipts: new Map(), receiptErr: null, receiptCalls: 0, block: 100,
    async send(m, params) {
      if (m === 'eth_gasPrice') return '0x3b9aca00';
      if (m === 'eth_getBalance') return '0x' + (10n ** 21n).toString(16);
      if (m === 'eth_getTransactionCount') {
        p.reads.push(m);
        if (params[1] !== 'latest' && params[1] !== 'pending') {          // historical count: nonces consumed by block n (from the scripted blocks), or a test override
          if (p.countErr) throw p.countErr;
          const n = Number(BigInt(params[1]));
          if (p.countFn) return p.countFn(n);
          let c = 0; for (const [b, txs] of p.blockTxs) if (b <= n) for (const t of txs) if (String(t.from).toLowerCase() === String(params[0]).toLowerCase()) c = Math.max(c, Number(BigInt(t.nonce)) + 1);
          return '0x' + c.toString(16);
        }
        return '0x' + (params[1] === 'latest' ? p.latestNonce : p.pendingNonce).toString(16);
      }
      if (m === 'eth_sendRawTransaction') { p.sent.push(params[0]); p.pendingNonce = Math.max(p.pendingNonce, Transaction.from(params[0]).nonce + 1); return Transaction.from(params[0]).hash; }
      if (m === 'eth_blockNumber') return '0x' + p.block.toString(16);
      // the fee quote (TxManager.fees): X Layer's live base fee, 0.02 gwei; not counted in p.reads (those count the nonce / evidence reads)
      if (m === 'eth_getBlockByNumber' && params[0] === 'latest') return { baseFeePerGas: '0x' + (20_000_000n).toString(16) };
      if (m === 'eth_getBlockByNumber') {
        p.reads.push(m);
        if (p.blockFn) { const r = p.blockFn(params, p.reads.length); if (r !== undefined) return r; }
        const n = Number(BigInt(params[0]));
        if (p.blockErr) throw p.blockErr;
        if (n > p.block) return null;
        return { number: params[0], hash: (p.blockHashes.get(n) || bh(n)), parentHash: p.parents.get(n) || (p.blockHashes.get(n - 1) || bh(n - 1)), transactions: p.blockTxs.get(n) || [] };
      }
      if (m === 'eth_getBlockByHash') {                                  // by-hash reads are counted apart from p.reads (the read-failure sweep covers number/count reads)
        p.hashReads++;
        const h = String(params[0]).toLowerCase();
        if (p.hashFn) { const r = p.hashFn(h, p.hashReads); if (r !== undefined) { if (r instanceof Error) throw r; return r; } }
        let n = null;
        for (const [k, v] of p.blockHashes) if (v.toLowerCase() === h) n = k;
        if (n === null && h.startsWith('0x' + 'b'.repeat(16))) n = Number(BigInt('0x' + h.slice(18)));
        if (n === null || n > p.block || n < 0) throw new Error('unknown block hash');
        return { number: '0x' + n.toString(16), hash: (p.blockHashes.get(n) || bh(n)), parentHash: p.parents.get(n) || (p.blockHashes.get(n - 1) || bh(n - 1)), transactions: [] };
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
  prov.blockTxs.set(100, [{ from: w.address, nonce: '0x0', hash: other }]); prov.blockHashes.set(100, RE('e'));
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
  prov.blockTxs.set(105, [{ from: w.address, nonce: '0x0', hash: other }]); prov.blockHashes.set(105, RE('d'));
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

// ------------------------------------------------------------------ S26 C4: scanNonce = binary search on eth_getTransactionCount
const OTHER = '0x' + 'cd'.repeat(32);
function scanEnv(o = {}) {
  const prov = mockProvider({ block: 200 });
  const w = Wallet.createRandom();
  const M = mgr(prov, memoryStorage(), o.cfg || {});
  const ours = '0x' + 'ab'.repeat(32);
  const rec = { nonce: 0, hashes: [ours], fromBlock: 100, ...(o.rec || {}) };
  const ledger = { n: 0, upsert() { this.n++; } };
  const scan = (head = prov.block) => M.scanNonce(signerOf(w), ledger, rec, head);
  return { prov, w, M, ours, rec, ledger, scan };
}

test('C4 mined-ours at b: binary search finds the SMALLEST block with count > N, own sighting recorded', async () => {
  const e = scanEnv();
  e.prov.blockTxs.set(150, [{ from: e.w.address, nonce: '0x0', hash: e.ours }]);
  const ev = await e.scan();
  assert.equal(ev.own, 150); assert.equal(ev.hash, e.ours);
  assert.equal(e.rec.ownBlock, 150); assert.equal(e.rec.ownBlockHash, bh(150));
});

test('C4 competitor at b -> {competitor, block}; depth rule is tested below', async () => {
  const e = scanEnv();
  e.prov.blockTxs.set(190, [{ from: e.w.address, nonce: '0x0', hash: OTHER }]);
  assert.deepEqual(await e.scan(), { competitor: OTHER, block: 190, head: 200 });
});

test('C4 competitor depth rule: depth 2 (block 101, head 103) stays sent, depth 3 (block 101, head 104) is dropped', async () => {
  for (const [head, state] of [[103, 'sent'], [104, 'dropped']]) {
    const prov = mockProvider({ block: 100 });
    const w = Wallet.createRandom();
    const M = mgr(prov, memoryStorage(), { receiptTimeoutMs: 150, rebroadcastRounds: 0 });
    const rec = await M.withSigner(signerOf(w), (ctx) => ctx.sendNoWait(spec('k-d3-' + head)));   // fromBlock 100
    prov.latestNonce = 1; prov.block = head;
    prov.blockTxs.set(101, [{ from: w.address, nonce: '0x0', hash: OTHER }]);
    await assert.rejects(M.withSigner(signerOf(w), (ctx) => ctx.settle(rec)), (x) => x.code === (state === 'dropped' ? 'tx_failed' : 'tx_unknown'));
    assert.equal(M.ledger(w.address).byKey('k-d3-' + head).state, state);
  }
});

test('C4 not consumed (count(H) <= N) -> pending, no block read beyond the anchor, no ownBlock', async () => {
  const e = scanEnv();
  const ev = await e.scan();
  assert.deepEqual(ev, { pending: true });
  assert.equal(e.prov.reads.filter((m) => m === 'eth_getBlockByNumber').length, 1);
  assert.equal(e.rec.ownBlock, undefined);
  e.prov.blockTxs.set(150, [{ from: e.w.address, nonce: '0x0', hash: OTHER }]);      // nonce 0 consumed, but we ask about nonce 1
  e.rec.nonce = 1;
  assert.deepEqual(await e.scan(), { pending: true });
});

for (const mode of ['throw', 'null', 'nonhex']) {
  test('C4 every read failing once (' + mode + ') -> UNKNOWN, never competitor/own', async () => {
    const probe = scanEnv();
    probe.prov.blockTxs.set(190, [{ from: probe.w.address, nonce: '0x0', hash: OTHER }]);
    await probe.scan();
    const total = probe.prov.reads.length;
    assert.ok(total >= 8, 'the scan has several reads (' + total + ')');
    for (let k = 1; k <= total; k++) {
      const e = scanEnv();
      e.prov.blockTxs.set(190, [{ from: e.w.address, nonce: '0x0', hash: OTHER }]);
      const real = e.prov.send.bind(e.prov); let i = 0;
      e.prov.send = async (m, params) => {
        if (m !== 'eth_getTransactionCount' && m !== 'eth_getBlockByNumber') return real(m, params);
        if (++i !== k) return real(m, params);
        if (mode === 'throw') throw new Error('429 exhausted');
        return mode === 'null' ? null : 'zzz';
      };
      const ev = await e.scan();
      assert.ok(ev.unknown, 'read #' + k + ' failed -> ' + JSON.stringify(ev));
    }
  });
}

test('C4 reorg between the search and the block read (head hash changes) -> UNKNOWN', async () => {
  const e = scanEnv();
  e.prov.blockTxs.set(190, [{ from: e.w.address, nonce: '0x0', hash: OTHER }]);
  let headReads = 0;
  e.prov.blockFn = (params) => { if (params[0] === '0xc8' && ++headReads === 2) return { number: '0xc8', hash: RE('e'), transactions: [] }; };
  const ev = await e.scan();
  assert.equal(ev.unknown, 'head reorged'); assert.equal(headReads, 2);
});

test('C4 reorg of block b itself between the full read and the re-check -> UNKNOWN', async () => {
  const e = scanEnv();
  e.prov.blockTxs.set(190, [{ from: e.w.address, nonce: '0x0', hash: OTHER }]);
  let bReads = 0;
  e.prov.blockFn = (params) => { if (params[0] === '0xbe' && ++bReads === 2) return { number: '0xbe', hash: RE('e'), transactions: [] }; };
  const ev = await e.scan();
  assert.equal(ev.unknown, 'block 190 reorged');
});

test('C4 block b does not contain (sender, nonce) although count says consumed -> UNKNOWN', async () => {
  const e = scanEnv();
  e.prov.countFn = (n) => (n >= 150 ? '0x1' : '0x0');
  const ev = await e.scan();
  assert.match(ev.unknown, /tx missing in block 150/);
});

test('C4 count(lo) > N -> widen below fromBlock and still find it; nothing to widen to (count > N at genesis) -> UNKNOWN', async () => {
  const e = scanEnv({ rec: { fromBlock: 190 } });
  e.prov.blockTxs.set(150, [{ from: e.w.address, nonce: '0x0', hash: e.ours }]);
  assert.equal((await e.scan()).own, 150);
  const g = scanEnv({ rec: { fromBlock: 190 } });
  g.prov.countFn = () => '0x1';
  assert.match((await g.scan()).unknown, /cannot widen/);
});

test('C4 reads are O(log): window 259,200 blocks -> <= 25 calls', async () => {
  const e = scanEnv({ cfg: { scanBack: 259_200 } });
  e.prov.block = 300_000; delete e.rec.fromBlock;                    // send block unknown -> lo = head - scanBack
  e.prov.blockTxs.set(123_456, [{ from: e.w.address, nonce: '0x0', hash: e.ours }]);
  const ev = await e.scan();
  assert.equal(ev.own, 123_456);
  assert.ok(e.prov.reads.length <= 25, 'reads: ' + e.prov.reads.length);
  assert.ok(e.prov.reads.length >= 10, 'sanity: the search really ran (' + e.prov.reads.length + ')');
});

test('C4 stale ownBlock (reorged away) is forgotten and the search finds the competitor', async () => {
  const e = scanEnv({ rec: { ownBlock: 190, ownBlockHash: RE('0') } });
  e.prov.blockTxs.set(190, [{ from: e.w.address, nonce: '0x0', hash: OTHER }]);
  assert.deepEqual(await e.scan(), { competitor: OTHER, block: 190, head: 200 });
  assert.equal(e.rec.ownBlock, undefined);
});

// ------------------------------------------------------------------ S26 C4b (Codex r46-r48): ancestry by hash, 32-byte hashes, cached-hint rules, own refresh
const RIVAL = '0x' + 'bb'.repeat(32);
/** send one record (nonce 0, fromBlock 100) on a chain of height `head`, then settle it end-to-end; -> {err, rec, M, w} */
async function settleAt(prov, head, patch = {}, cfg = {}) {
  const w = Wallet.createRandom();
  const M = mgr(prov, memoryStorage(), { receiptTimeoutMs: 250, rebroadcastRounds: 0, ...cfg });
  const sent = await M.withSigner(signerOf(w), (ctx) => ctx.sendNoWait(spec('k-c4b')));
  Object.assign(sent, { fromBlock: 100, ...patch }); M.ledger(w.address).upsert(sent);
  prov.block = head; prov.latestNonce = 1;
  let err = null;
  try { await M.withSigner(signerOf(w), (ctx) => ctx.settle(M.ledger(w.address).byKey('k-c4b'))); } catch (e) { err = e; }
  return { err, rec: M.ledger(w.address).byKey('k-c4b'), M, w };
}

test('C4b r46 probe 1: head from fork A, candidate block from fork B (mixed backends) -> never dropped', async () => {
  const prov = mockProvider({ block: 100 });
  prov.blockHashes.set(110, RE('a')); prov.parents.set(110, RE('9'));      // fork-A head; its parent is unknown to the backend serving b
  const probe = async (w) => prov.blockTxs.set(103, [{ from: w.address, nonce: '0x0', hash: RIVAL }]);
  const w = Wallet.createRandom(); await probe(w);
  const M = mgr(prov, memoryStorage(), { receiptTimeoutMs: 250, rebroadcastRounds: 0 });
  const sent = await M.withSigner(signerOf(w), (ctx) => ctx.sendNoWait(spec('k-mix')));
  Object.assign(sent, { fromBlock: 100 }); M.ledger(w.address).upsert(sent);
  prov.block = 110; prov.latestNonce = 1;
  await assert.rejects(M.withSigner(signerOf(w), (ctx) => ctx.settle(M.ledger(w.address).byKey('k-mix'))), (e) => e.code === 'tx_unknown');
  assert.equal(M.ledger(w.address).byKey('k-mix').state, 'sent');
  assert.equal(M.ledger(w.address).byKey('k-mix').competitor, undefined);
});

test('C4b r46 probe 2: competitor tx hash "0x1" (not 32 bytes) -> never dropped', async () => {
  const prov = mockProvider({ block: 100 });
  const w = Wallet.createRandom();
  prov.blockTxs.set(103, [{ from: w.address, nonce: '0x0', hash: '0x1' }]);
  const M = mgr(prov, memoryStorage(), { receiptTimeoutMs: 250, rebroadcastRounds: 0 });
  const sent = await M.withSigner(signerOf(w), (ctx) => ctx.sendNoWait(spec('k-x1')));
  Object.assign(sent, { fromBlock: 100 }); M.ledger(w.address).upsert(sent);
  prov.block = 110; prov.latestNonce = 1;
  await assert.rejects(M.withSigner(signerOf(w), (ctx) => ctx.settle(M.ledger(w.address).byKey('k-x1'))), (e) => e.code === 'tx_unknown');
  assert.equal(M.ledger(w.address).byKey('k-x1').state, 'sent');
});

test('C4b r46 probe 3: cached own block 111 ABOVE the head 110 -> the search runs and the competitor at 103 resolves to dropped', async () => {
  const prov = mockProvider({ block: 100 });
  const w = Wallet.createRandom();
  prov.blockTxs.set(103, [{ from: w.address, nonce: '0x0', hash: RIVAL }]);
  const M = mgr(prov, memoryStorage(), { receiptTimeoutMs: 250, rebroadcastRounds: 0 });
  const sent = await M.withSigner(signerOf(w), (ctx) => ctx.sendNoWait(spec('k-up')));
  Object.assign(sent, { fromBlock: 100, ownBlock: 111, ownBlockHash: bh(111) }); M.ledger(w.address).upsert(sent);
  prov.block = 110; prov.latestNonce = 1;
  await assert.rejects(M.withSigner(signerOf(w), (ctx) => ctx.settle(M.ledger(w.address).byKey('k-up'))), (e) => e.code === 'tx_failed');
  const r = M.ledger(w.address).byKey('k-up');
  assert.equal(r.state, 'dropped'); assert.deepEqual(r.competitor, { hash: RIVAL, block: 103 });
});

test('C4b walk: success = H - b by-hash walk reads (200 - 190 = 10) + 1 re-check read of b, progress cleared', async () => {
  const e = scanEnv(); e.prov.blockTxs.set(190, [{ from: e.w.address, nonce: '0x0', hash: OTHER }]);
  const ev = await e.scan();
  assert.deepEqual(ev, { competitor: OTHER, block: 190, head: 200 });
  assert.equal(e.prov.hashReads, 11); assert.equal(e.rec.walk, undefined);
});

test('C4b walk: H - b = 128 walks (<= 32 by-hash reads per call, "walking" in between, never rec.unknown); H - b = 129 is deep with zero walk reads', async () => {
  const e = scanEnv({ rec: { fromBlock: 50 } }); e.prov.blockTxs.set(72, [{ from: e.w.address, nonce: '0x0', hash: OTHER }]);
  const per = []; let ev;
  for (let i = 0; i < 10; i++) {
    const before = e.prov.hashReads; ev = await e.scan(); per.push(e.prov.hashReads - before);
    if (!ev.unknown) break;
    assert.equal(ev.unknown, 'walking'); assert.equal(e.rec.unknown, undefined, 'walking is not an UNKNOWN record');
    assert.equal(e.rec.walk.cursorHeight, 200 - 32 * (i + 1)); assert.equal(e.rec.walk.b, 72); assert.equal(e.rec.walk.anchorHeight, 200);
  }
  assert.deepEqual(ev, { competitor: OTHER, block: 72, head: 200 });
  assert.deepEqual(per, [32, 32, 32, 32, 1], 'the re-check read of b also fits the 32-read budget: 128 walk reads fill 4 calls, the 5th only re-checks');
  assert.equal(e.rec.walk, undefined);
  const d = scanEnv({ rec: { fromBlock: 50 } }); d.prov.blockTxs.set(71, [{ from: d.w.address, nonce: '0x0', hash: OTHER }]);
  assert.deepEqual(await d.scan(), { unknown: 'deep: ancestry not provable' });
  assert.equal(d.prov.hashReads, 0); assert.equal(d.rec.walk, undefined);
});

test('C4b walk resumes across calls while the head moves (same evidence found again): total reads = anchor depth, <= 32 per call, verdict relative to the walk anchor', async () => {
  const e = scanEnv({ rec: { fromBlock: 50 } }); e.prov.blockTxs.set(100, [{ from: e.w.address, nonce: '0x0', hash: OTHER }]);
  const per = []; let ev;
  for (let i = 0; i < 10; i++) {
    const before = e.prov.hashReads; ev = await e.scan(); per.push(e.prov.hashReads - before);
    if (!ev.unknown) break;
    e.prov.block++;                                                     // head 201, 202, ...: new anchors
  }
  assert.deepEqual(per, [32, 32, 32, 5]);
  assert.deepEqual(ev, { competitor: OTHER, block: 100, head: 200 });
  assert.equal(e.rec.walk, undefined);
});

test('C4b walk: a walk whose saved anchor is no longer canonical restarts from the new anchor', async () => {
  const e = scanEnv({ rec: { fromBlock: 50 } }); e.prov.blockTxs.set(150, [{ from: e.w.address, nonce: '0x0', hash: OTHER }]);
  assert.equal((await e.scan()).unknown, 'walking');
  e.prov.blockHashes.set(200, RE('e')); e.prov.block = 201;               // the saved anchor (200) was reorged away
  const before = e.prov.hashReads; const ev = await e.scan();
  assert.equal(ev.unknown, 'walking'); assert.equal(e.prov.hashReads - before, 32);
  assert.equal(e.rec.walk.anchorHeight, 201); assert.equal(e.rec.walk.cursorHeight, 201 - 32);
});

test('C4b walk: null parent / throwing parent / wrong height / wrong hash / hash mismatch at b -> UNKNOWN, never competitor', async () => {
  const mk = () => { const e = scanEnv(); e.prov.blockTxs.set(190, [{ from: e.w.address, nonce: '0x0', hash: OTHER }]); return e; };
  const num = (h) => Number(BigInt('0x' + h.slice(18)));
  let e = mk(); e.prov.hashFn = (h, k) => (k === 5 ? null : undefined);
  assert.equal((await e.scan()).unknown, 'walk null@' + bh(196)); assert.equal(e.rec.walk, undefined);
  e = mk(); e.prov.hashFn = (h, k) => (k === 6 ? new Error('429') : undefined);
  assert.ok((await e.scan()).unknown); assert.equal(e.rec.walk.cursorHeight, 195, 'transient failure keeps the 5 verified steps');
  e = mk(); e.prov.hashFn = (h, k) => (k === 3 ? { number: '0x' + (num(h) + 1).toString(16), hash: h, parentHash: bh(num(h) - 1) } : undefined);
  assert.equal((await e.scan()).unknown, 'walk height');
  e = mk(); e.prov.hashFn = (h, k) => (k === 3 ? { number: '0x' + num(h).toString(16), hash: RE('f'), parentHash: bh(num(h) - 1) } : undefined);
  assert.equal((await e.scan()).unknown, 'walk hash mismatch');
  e = mk(); e.prov.parents.set(191, RE('c'));                            // 191 claims a different parent than the hash block 190 has
  assert.equal((await e.scan()).unknown, 'ancestry mismatch at 190');
});

test('C4b walk: reorg AFTER the walk (head hash flips once all 10 by-hash reads are done) -> UNKNOWN', async () => {
  const e = scanEnv(); e.prov.blockTxs.set(190, [{ from: e.w.address, nonce: '0x0', hash: OTHER }]);
  e.prov.blockFn = (params) => (params[0] === '0xc8' && e.prov.hashReads >= 10 ? { number: '0xc8', hash: RE('e'), transactions: [] } : undefined);
  const ev = await e.scan();
  assert.equal(ev.unknown, 'head reorged'); assert.equal(e.prov.hashReads, 10);
});

test('C4b F2: every evidence hash is 32-byte hex: short parent / short block hash / short tx hash -> UNKNOWN; case is normalised', async () => {
  const mk = (tx = OTHER) => { const e = scanEnv(); e.prov.blockTxs.set(190, [{ from: e.w.address, nonce: '0x0', hash: tx }]); return e; };
  let e = mk(); e.prov.parents.set(195, '0x12');
  assert.equal((await e.scan()).unknown, 'walk parentHash');
  e = mk(); e.prov.blockHashes.set(190, '0xabc');
  assert.equal((await e.scan()).unknown, 'block@190');
  e = mk('0x1'); assert.equal((await e.scan()).unknown, 'tx hash');
  e = mk('0x' + 'EF'.repeat(32)); e.prov.parents.set(191, bh(190).toUpperCase().replace('0X', '0x'));
  assert.deepEqual(await e.scan(), { competitor: '0x' + 'ef'.repeat(32), block: 190, head: 200 });
});

test('C4b F3: cached ownBlock ABOVE the head is skipped (not read, record kept); cached ownBlock within H that reads null is discarded for the round only', async () => {
  let e = scanEnv({ rec: { ownBlock: 250, ownBlockHash: bh(250) } }); e.prov.blockTxs.set(190, [{ from: e.w.address, nonce: '0x0', hash: OTHER }]);
  let hit250 = 0; e.prov.blockFn = (params) => { if (params[0] === '0xfa') hit250++; };
  assert.equal((await e.scan()).competitor, OTHER);
  assert.equal(hit250, 0, 'block 250 > head 200 is never read'); assert.equal(e.rec.ownBlock, 250); assert.equal(e.rec.ownBlockHash, bh(250));
  e = scanEnv({ rec: { ownBlock: 195, ownBlockHash: bh(195) } }); e.prov.blockTxs.set(190, [{ from: e.w.address, nonce: '0x0', hash: OTHER }]);
  e.prov.blockFn = (params) => (params[0] === '0xc3' ? null : undefined);
  assert.equal((await e.scan()).competitor, OTHER, 'the null hint alone is not UNKNOWN');
  assert.equal(e.rec.ownBlock, 195, 'a failed hint read is not a reorg: the record stays');
});

test('C4b F4: our tx is still in block ownBlock but the block hash changed -> own, refreshed hash persisted, no search needed, guard held', async () => {
  const e = scanEnv({ rec: { ownBlock: 190, ownBlockHash: bh(190), state: 'sent' } });
  e.prov.blockTxs.set(190, [{ from: e.w.address, nonce: '0x0', hash: e.ours }]); e.prov.blockHashes.set(190, RE('d'));
  e.prov.countErr = new Error('count backend down');                       // the search cannot help: only the cached re-check can answer
  const ev = await e.scan();
  assert.deepEqual(ev, { own: 190, hash: e.ours, blockHash: RE('d') });
  assert.equal(e.rec.ownBlockHash, RE('d')); assert.ok(e.ledger.n >= 1, 'persisted'); assert.equal(e.rec.state, 'sent');
  // end-to-end: settle keeps the record unresolved + UNKNOWN (fresh sends stay blocked), no dropped
  const prov = mockProvider({ block: 100 }); const w = Wallet.createRandom();
  prov.blockTxs.set(195, [{ from: w.address, nonce: '0x0', hash: 'x' }]);
  const M = mgr(prov, memoryStorage(), { receiptTimeoutMs: 120, rebroadcastRounds: 0 });
  const sent = await M.withSigner(signerOf(w), (ctx) => ctx.sendNoWait(spec('k-f4')));
  prov.blockTxs.set(195, [{ from: w.address, nonce: '0x0', hash: sent.hash }]); prov.blockHashes.set(195, RE('d'));
  Object.assign(sent, { ownBlock: 195, ownBlockHash: bh(195) }); M.ledger(w.address).upsert(sent);
  prov.block = 200; prov.latestNonce = 1;
  await assert.rejects(M.withSigner(signerOf(w), (ctx) => ctx.settle(M.ledger(w.address).byKey('k-f4'))), (x) => x.code === 'tx_unknown');
  const r = M.ledger(w.address).byKey('k-f4');
  assert.equal(r.state, 'sent'); assert.equal(r.ownBlockHash, RE('d')); assert.equal(M.ledger(w.address).unresolved().length, 1);
});

// ---------------------------------------------------------------- drain guards (playtest 1 Dec, Codex f12e2485)
test('drain: the same action reverting on chain is signed at most MAX_REVERTED (2) times; a click loop then sends nothing; another action still goes', async () => {
  const p = mockProvider({ async getTransactionReceipt() { return { blockNumber: 101, status: 0, gasUsed: 21000n, index: 0 }; } });
  const m = mgr(p, memoryStorage()); const sg = signerOf(Wallet.createRandom());
  for (let i = 0; i < 2; i++) {
    const rec = await m.withSigner(sg, (ctx) => ctx.send(spec('think|1|0|0|0')));
    assert.equal(rec.receipt.status, 0);
  }
  assert.equal(p.sent.length, 2);
  for (let i = 0; i < 3; i++) await assert.rejects(() => m.withSigner(sg, (ctx) => ctx.send(spec('think|1|0|0|0'))), (e) => e.code === 'tx_failed');
  assert.equal(p.sent.length, 2, 'no third signature for the same reverting action');
  await m.withSigner(sg, (ctx) => ctx.send(spec('think|1|1|0|0')));                 // the next turn is a new action
  assert.equal(p.sent.length, 3);
});
test('drain: a nonce is replaced (fee +30%) at most rebroadcastRounds times; the next replace signs nothing and reports tx_unknown', async () => {
  const p = mockProvider();
  const m = mgr(p, memoryStorage(), { rebroadcastRounds: 2 }); const sg = signerOf(Wallet.createRandom());
  const out = await m.withSigner(sg, async (ctx) => {
    const rec = await ctx.sendNoWait(spec('k'));
    const fees = [BigInt(rec.maxFee)]; const errs = [];
    for (let i = 0; i < 4; i++) { try { await m.replace(ctx.ledger, rec, sg, ctx.lease); fees.push(BigInt(rec.maxFee)); } catch (e) { errs.push(e.code); } }
    return { fees, errs, hashes: rec.hashes.length };
  });
  assert.equal(out.hashes, 3, 'original + 2 replacements');
  assert.equal(p.sent.length, 3);
  assert.deepEqual(out.errs, ['tx_unknown', 'tx_unknown']);
  assert.ok(out.fees[2] > out.fees[1] && out.fees[1] > out.fees[0]);
});
test('drain/timeout: a send whose broadcast reply times out (it landed) -> the retry of the same action settles from the receipt, never re-signs', async () => {
  const p = mockProvider({ async getTransactionReceipt() { return okReceipt(); } });
  const real = p.send.bind(p);
  p.send = async (m, params) => { if (m === 'eth_sendRawTransaction') { p.sent.push(params[0]); throw new Error('request timeout'); } return real(m, params); };
  const m = mgr(p, memoryStorage()); const sg = signerOf(Wallet.createRandom());
  await assert.rejects(() => m.withSigner(sg, (ctx) => ctx.send(spec('commit|0xab'))), (e) => e.code === 'network');
  const rec = await m.withSigner(sg, (ctx) => ctx.send(spec('commit|0xab')));
  assert.equal(rec.state, 'mined'); assert.equal(rec.receipt.status, 1);
  assert.equal(new Set(p.sent).size, 1, 'one signed tx, only rebroadcast');
});

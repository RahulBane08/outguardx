// T8 (CA3, Codex r31 d/e + recovery): sealed move durable BEFORE the commit broadcast; post-reveal decode failures never reject a mined
// reveal; forfeit / abandonRetired exist for the window_closed / set_retired errors. Local anvil fork, throwaway keys only.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { JsonRpcProvider, Contract } from 'ethers';
import { ABI } from '../../src/abi.generated.js';
import { memoryStorage } from '../../src/index.js';
import { RPC, STACK, provider, newPlayer, adapterFor, rng, randSalt, mine } from '../helpers.mjs';

const kernel = new Contract(STACK.kernel, ABI.Kernel, provider);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const nonceOf = async (addr) => Number(BigInt(await provider.send('eth_getTransactionCount', [addr, 'latest'])));
const TTL = 700;

/** provider whose receipt + eth_call reads fail while .down is true (an RPC outage right after a tx mined) */
class FlakyProvider extends JsonRpcProvider {
  constructor() { super(RPC, 196, { staticNetwork: true, batchMaxCount: 1, cacheTimeout: -1, polling: false }); this.down = false; }
  async getTransactionReceipt(h) { if (this.down) throw Object.assign(new Error('fetch failed'), { code: 'NETWORK_ERROR' }); return super.getTransactionReceipt(h); }
  async call(tx) { if (this.down) throw Object.assign(new Error('fetch failed'), { code: 'NETWORK_ERROR' }); return super.call(tx); }
}

async function started(label, extra = {}) {
  const store = extra.storage || memoryStorage();
  const p = await newPlayer(label);
  const a = adapterFor(p, { storage: store, leaseTtlMs: TTL, ...extra });
  const who = p.player.address;
  const st = await a.startRun(who, 'easy', 0);
  return { store, p, a, who, B: st.briefing, sk: a._identity().sessionKey };
}

test('T8d commit(h) with no sealed record (commitHash never called) -> bad_commit, nothing sent', async () => {
  const { a, who, sk } = await started('t8d1');
  const n0 = await nonceOf(sk);
  await assert.rejects(a.commit(who, '0x' + '5a'.repeat(32)), (e) => e.code === 'bad_commit');
  assert.equal(await nonceOf(sk), n0, 'no transaction');
  const [hh] = await kernel.getCommit(who);
  assert.equal(hh, '0x' + '00'.repeat(32));
});

test('T8d kill after SIGNING the commit: a NEW instance recovers move + salt from storage (sealedMove) and reveals', async () => {
  const store = memoryStorage();
  const { p, a, who, B } = await started('t8d2', { storage: store, faults: { afterSign: (r) => (r.kind === 'commit' ? 'crash' : undefined) } });
  const mv = B.legal[0].move, salt = randSalt(rng(81));
  const h = await a.commitHash(who, B.runId, B.turn, mv, salt);
  await assert.rejects(a.commit(who, h), (e) => e.crash === true);
  // the UI forgot everything (reload). Only the shared storage survives.
  await sleep(TTL + 150);
  const a2 = adapterFor(p, { storage: store, leaseTtlMs: TTL });
  assert.equal(await a2.sealedMove(who), null, 'no commit on chain yet -> no sealed move reported');
  await a2.commit(who, h);                                   // resumes the persisted signed commit
  const sm = await a2.sealedMove(who);
  assert.deepEqual({ move: sm.move, salt: sm.salt, runId: sm.runId, turn: sm.turn }, { move: mv, salt: salt.toLowerCase(), runId: B.runId, turn: B.turn });
  const res = await a2.reveal(who, sm.move, sm.salt);
  assert.ok(res.event, 'the recovered move reveals');
  assert.equal(await a2.sealedMove(who), null, 'after the reveal the turn has no sealed move');
});

test('T8d a seal for another turn does not authorise a commit (bound to run + turn)', async () => {
  const { a, who, B, sk } = await started('t8d3');
  const h = await a.commitHash(who, B.runId, B.turn + 1, B.legal[0].move, randSalt(rng(82)));   // hashed for the wrong turn
  const n0 = await nonceOf(sk);
  await assert.rejects(a.commit(who, h), (e) => e.code === 'bad_commit');
  assert.equal(await nonceOf(sk), n0);
});

test('T8e RPC outage right after the reveal mined: reveal RESOLVES (decodeError + retryDecode), no second tx; retry decodes the event', async () => {
  const fp = new FlakyProvider();
  const { a, who, B, sk } = await started('t8e', { provider: fp, faults: { afterReceipt: (r) => { if (r.kind === 'reveal') fp.down = true; } } });
  const mv = B.legal[0].move, salt = randSalt(rng(83));
  await a.commit(who, await a.commitHash(who, B.runId, B.turn, mv, salt));
  const n0 = await nonceOf(sk);
  const res = await a.reveal(who, mv, salt);
  assert.equal(res.ok, true);
  assert.equal(res.revealed, true);
  assert.equal(res.event, null);
  assert.equal(res.decodeError.code, 'network');
  assert.ok(res.tx.hash);
  assert.equal(await nonceOf(sk), n0 + 1, 'exactly one reveal tx');
  fp.down = false;
  const again = await res.retryDecode();
  assert.ok(again.event, 'retryDecode returns the event');
  assert.equal(again.tx.hash, res.tx.hash);
  const viaReveal = await a.reveal(who, mv, salt);              // the UI may also just call reveal again
  assert.equal(viaReveal.tx.hash, res.tx.hash);
  assert.ok(viaReveal.event);
  const reveals = a._tx.ledger(sk).load().filter((r) => r.kind === 'reveal');
  assert.equal(reveals.length, 1, 'still one reveal tx (the other new nonces are the next turn\'s thinks)');
  assert.equal(reveals[0].hash, res.tx.hash);
});

test('T8r window_closed -> forfeit() ends the run; a new run can start', async () => {
  const { a, who, B } = await started('t8r1');
  const mv = B.legal[0].move, salt = randSalt(rng(84));
  const c = await a.commit(who, await a.commitHash(who, B.runId, B.turn, mv, salt));
  await assert.rejects(a.forfeit(who), (e) => e.code === 'forfeit_too_early' && e.revert?.name === 'ForfeitTooEarly', 'too early: named revert from the preflight');
  await mine(c.commitBlock + 201 - (await provider.getBlockNumber()));
  await assert.rejects(a.reveal(who, mv, salt), (e) => e.code === 'window_closed');
  const f = await a.forfeit(who);
  assert.ok(f.forfeited.hash);
  assert.ok(BigInt(f.forfeited.gasUsed) < 500_000n, `forfeit gas ${f.forfeited.gasUsed}`);
  assert.equal(f.run.status, 'caught');
  const st = await a.startRun(who, 'easy', 0);
  assert.equal(st.runId, B.runId + 1);
});

test('T8r abandonRetired() on a run whose set is NOT retired -> set_retired (named revert, no tx)', async () => {
  const { a, who, sk } = await started('t8r2');
  const n0 = await nonceOf(sk);
  await assert.rejects(a.abandonRetired(who), (e) => e.code === 'set_retired' && e.revert?.name === 'NotRetired');
  assert.equal(await nonceOf(sk), n0);
});

// ------------------------------------------------------------------ CA3b (Codex r33 coverage)
const sealsIn = (store, who) => JSON.parse(store.getItem(`ogx:seal:196:${STACK.kernel.toLowerCase()}:${who.toLowerCase()}`) || '[]');

test('T8d2 seal for runId+1 -> bad_commit; seal with a different edition -> bad_commit; no tx either way', async () => {
  const { store, a, who, B, sk } = await started('t8d4');
  const n0 = await nonceOf(sk);
  const h1 = await a.commitHash(who, B.runId + 1, B.turn, B.legal[0].move, randSalt(rng(85)));
  await assert.rejects(a.commit(who, h1), (e) => e.code === 'bad_commit');
  const h2 = await a.commitHash(who, B.runId, B.turn, B.legal[0].move, randSalt(rng(86)));
  const key = `ogx:seal:196:${STACK.kernel.toLowerCase()}:${who.toLowerCase()}`;
  const l = sealsIn(store, who); l.find((x) => x.h === h2).edition += 1; store.setItem(key, JSON.stringify(l));
  await assert.rejects(a.commit(who, h2), (e) => e.code === 'bad_commit');
  assert.equal(await nonceOf(sk), n0);
});

test('T8d2 the seal lives under a key bound to chain + kernel + player (another domain reads another key)', async () => {
  const { store, a, who, B } = await started('t8d5');
  await a.commitHash(who, B.runId, B.turn, B.legal[0].move, randSalt(rng(87)));
  const keys = [...store._dump().keys()].filter((k) => k.startsWith('ogx:seal:'));
  assert.deepEqual(keys, [`ogx:seal:196:${STACK.kernel.toLowerCase()}:${who.toLowerCase()}`]);
});

test('T8d2 storage failure: setItem throwing OR silently losing the seal -> commitHash fails, commit sends nothing', async () => {
  for (const mode of ['throw', 'silent']) {
    const store = memoryStorage();
    const { a, who, B, sk } = await started('t8d6' + mode, { storage: store });
    const real = store.setItem;
    store.setItem = (k, v) => { if (k.startsWith('ogx:seal:')) { if (mode === 'throw') throw new Error('QuotaExceededError'); return; } return real(k, v); };
    const salt = randSalt(rng(88));
    await assert.rejects(a.commitHash(who, B.runId, B.turn, B.legal[0].move, salt), (e) => e.code === 'bad_commit', mode);
    store.setItem = real;
    const n0 = await nonceOf(sk);
    // the hash computed elsewhere (UI) cannot be committed without the durable seal
    const h = (await import('ethers')).keccak256('0x' + '00'.repeat(32));
    await assert.rejects(a.commit(who, h), (e) => e.code === 'bad_commit', mode);
    assert.equal(await nonceOf(sk), n0, mode);
  }
});

test('T8d2 the committed seal survives 20 further commitHash calls (no eviction) and still recovers after a reload', async () => {
  const store = memoryStorage();
  const { p, a, who, B } = await started('t8d7', { storage: store });
  const mv = B.legal[0].move, salt = randSalt(rng(89));
  await a.commit(who, await a.commitHash(who, B.runId, B.turn, mv, salt));
  const r = rng(90);
  for (let i = 0; i < 20; i++) await a.commitHash(who, B.runId, B.turn, B.legal[i % B.legal.length].move, randSalt(r));
  await sleep(TTL + 150);
  const a2 = adapterFor(p, { storage: store, leaseTtlMs: TTL });
  const sm = await a2.sealedMove(who);
  assert.ok(sm, 'committed seal still there');
  assert.equal(sm.salt, salt.toLowerCase());
  assert.ok((await a2.reveal(who, sm.move, sm.salt)).event);
});

/** FlakyProvider variant: fail eth_call when pred(tx) is true (receipts stay readable) */
class CallFlaky extends JsonRpcProvider {
  constructor() { super(RPC, 196, { staticNetwork: true, batchMaxCount: 1, cacheTimeout: -1, polling: false }); this.pred = null; }
  async call(tx) { if (this.pred && await this.pred(tx)) throw Object.assign(new Error('fetch failed'), { code: 'NETWORK_ERROR' }); return super.call(tx); }
}
const lensBriefSel = new (await import('ethers')).Interface(ABI.Lens).getFunction('briefing').selector;
// Since C3 EVERY screen read is pinned to a block number, so no call is 'latest' any more: the old isHist = (blockTag !== 'latest') predicate matched
// everything. Predicates now compare the pinned block with R, the REVEAL receipt block. faults.afterReceipt fires before the ledger record has its
// receipt, so R is looked up from the record's tx hash (a promise; predicates are awaited by CallFlaky.call).
const revealBlock = (rec) => provider.getTransactionReceipt(rec.hashes[rec.hashes.length - 1]).then((r) => Number(r.blockNumber));
const tagNum = (tx) => Number(tx.blockTag);          // number or 0x-hex; NaN for 'latest' (never happens after C3) -> every comparison false

for (const [label, arm] of [
  // historical = the reveal-decode reads: pre-state at R-1 and post-state at R (blockTag <= R)
  ['historical-state read fails', (fp, R) => { fp.pred = async (tx) => tagNum(tx) <= await R; }],
  // next-turn briefing = Lens.briefing pinned at a block >= R (the final screen read after the next-turn thinks); the pre-brief is at R-1, so it is excluded
  ['next-turn briefing read fails', (fp, R) => { fp.pred = async (tx) => tagNum(tx) >= await R && String(tx.data).startsWith(lensBriefSel); }],
]) {
  test(`T8e2 ${label} after a mined reveal -> success + decodeError; retryDecode recovers; one reveal tx`, async () => {
    const fp = new CallFlaky();
    const { a, who, B, sk } = await started('t8e-' + label.split(' ')[0], { provider: fp, faults: { afterReceipt: (r) => { if (r.kind === 'reveal') arm(fp, revealBlock(r)); } } });
    const mv = B.legal[0].move, salt = randSalt(rng(91));
    await a.commit(who, await a.commitHash(who, B.runId, B.turn, mv, salt));
    const res = await a.reveal(who, mv, salt);
    assert.equal(res.revealed, true, JSON.stringify(res.decodeError));
    assert.ok(res.decodeError, 'a decode error is reported');
    assert.ok(res.tx.hash);
    fp.pred = null;
    const nonceBeforeRead = await provider.getTransactionCount(sk);
    const again = await res.retryDecode();
    assert.ok(again.event);
    assert.equal(await provider.getTransactionCount(sk), nonceBeforeRead, 'no transaction was sent while reading the result');
    assert.equal(again.tx.hash, res.tx.hash);
    assert.equal(a._tx.ledger(sk).load().filter((r) => r.kind === 'reveal').length, 1);
  });
}

test('T8e2 latest-state read fails AFTER the next-turn thinks were sent -> success + decodeError; retry sends no duplicate thinks', async () => {
  const fp = new CallFlaky();
  let thinksAfter = 0, armed = false;
  const { a, who, B, sk } = await started('t8e-latest', { provider: fp, faults: { afterReceipt: (r) => {
    if (r.kind === 'reveal') armed = true;
    // 'latest state' = every eth_call after the 3rd next-turn think (all reads are pinned now, so no blockTag test)
    else if (armed && r.kind === 'think' && ++thinksAfter === 3) fp.pred = () => true;
  } } });
  const mv = B.legal[0].move, salt = randSalt(rng(92));
  await a.commit(who, await a.commitHash(who, B.runId, B.turn, mv, salt));
  const res = await a.reveal(who, mv, salt);
  assert.equal(thinksAfter, 3, 'precondition: the next-turn thinks were sent before the failure');
  assert.equal(res.revealed, true);
  assert.ok(res.decodeError);
  assert.ok(res.event, 'the event was decoded before the failure');
  const thinks = () => a._tx.ledger(sk).load().filter((r) => r.kind === 'think').length;
  const t0 = thinks();
  fp.pred = null;
  const again = await res.retryDecode();
  assert.ok(again.briefing);
  assert.equal(thinks(), t0, 'no duplicate think txs');
});

// R6 success path: retire the run's brains set by flipping guard 0's pinHash in Brains storage (ERC-7201 slot), then restore it.
const BRAINS_L = 0x8fc1a321c736a2479f9e22119f93443037c2febd355ce4393e86d5b4939d2400n;
const brains = new Contract(STACK.brains, ABI.Brains, provider);
const { keccak256: k256, toBeHex, zeroPadValue: zpad } = await import('ethers');
const pinSlot = (setId, g) => '0x' + (BigInt(k256(toBeHex(BRAINS_L + 2n, 32))) + 28n * BigInt(setId) + 1n + 9n * BigInt(g) + 8n).toString(16).padStart(64, '0');

test('T8r2 retired set + EXPIRED session key: abandonRetired() ends the run via the player wallet; a new run on the healthy set starts', async () => {
  const { a, who, B, sk } = await started('t8r3', { keyBlocks: 8 });
  const setId = Number((await kernel.getEdition(1)).brainsSetId);
  const slot = pinSlot(setId, 0);
  const orig = await provider.getStorage(STACK.brains, slot);
  const pins = await Promise.all([0, 1, 2].map((g) => provider.getStorage(STACK.brains, pinSlot(setId, g))));
  assert.ok(orig !== '0x' + '00'.repeat(32) && pins.every((x) => x === orig), 'slot math: the 3 guards share one nonzero pinHash');
  assert.equal(await brains.isRetired(setId), false);
  await mine(10);                                                  // the session key (8 blocks) is expired now
  try {
    await provider.send('anvil_setStorageAt', [STACK.brains, slot, zpad('0xdead', 32)]);
    assert.equal(await brains.isRetired(setId), true);
    const pn0 = await nonceOf(who), sn0 = await nonceOf(sk);
    const r = await a.abandonRetired(who);
    assert.ok(r.abandoned.hash);
    assert.equal(r.run.status, 'caught');
    assert.equal(await nonceOf(who), pn0 + 1, 'sent by the player wallet');
    assert.equal(await nonceOf(sk), sn0, 'not by the expired session key');
  } finally {
    await provider.send('anvil_setStorageAt', [STACK.brains, slot, orig]);
  }
  assert.equal(await brains.isRetired(setId), false);
  const st = await a.startRun(who, 'easy', 0);
  assert.equal(st.runId, B.runId + 1);
});

test('T8d3 (r34) the committed=true promotion is silently lost -> commit refuses (bad_commit), nothing signed or sent', async () => {
  const store = memoryStorage();
  const { a, who, B, sk } = await started('t8d8', { storage: store });
  const h = await a.commitHash(who, B.runId, B.turn, B.legal[0].move, randSalt(rng(93)));
  const real = store.setItem;
  store.setItem = (k, v) => { if (k.startsWith('ogx:seal:') && v.includes('"committed":true')) return; return real(k, v); };
  const n0 = await nonceOf(sk);
  await assert.rejects(a.commit(who, h), (e) => e.code === 'bad_commit');
  store.setItem = real;
  assert.equal(await nonceOf(sk), n0);
  assert.equal(a._tx.ledger(sk).load().filter((r) => r.kind === 'commit').length, 0, 'no signed commit persisted');
});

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
  await assert.rejects(a.forfeit(who), (e) => e.code === 'window_closed', 'too early: named revert from the preflight');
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

// T4: durable transaction state. A tx is signed + persisted BEFORE it is sent; after a kill a NEW adapter instance on the same storage
// reconciles (receipt / pool / identical bytes / explicit same-nonce replacement) and never sends a second transaction.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Contract } from 'ethers';
import { ABI } from '../../src/abi.generated.js';
import { memoryStorage } from '../../src/index.js';
import { STACK, provider, newPlayer, adapterFor, rng, randSalt, mine } from '../helpers.mjs';

const kernel = new Contract(STACK.kernel, ABI.Kernel, provider);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const nonceOf = async (addr, tag = 'latest') => Number(BigInt(await provider.send('eth_getTransactionCount', [addr, tag])));
const crashOn = (point, kind) => ({ [point]: (rec) => (rec.kind === kind ? 'crash' : undefined) });
const TTL = 700;

async function started(label, extra = {}) {
  const store = memoryStorage();
  const p = await newPlayer(label);
  const a1 = adapterFor(p, { storage: store, leaseTtlMs: TTL, ...extra });
  const who = p.player.address;
  const st = await a1.startRun(who, 'easy', 0);
  assert.ok(st.briefing, `startRun auto-prep failed (s24 flake watch): ${JSON.stringify(st.prep)}`);
  return { store, p, a1, who, B: st.briefing, sk: a1._identity().sessionKey };
}
const ledgerOf = (a, addr) => a._tx.ledger(addr).load();
const turnLogs = async (who, runId, turn) => {
  const t = kernel.interface.getEvent('TurnResolved');
  const logs = await provider.getLogs({ address: STACK.kernel, fromBlock: 76447400, toBlock: 'latest', topics: [t.topicHash, '0x' + '00'.repeat(12) + who.slice(2).toLowerCase()] });
  return logs.map((l) => kernel.interface.parseLog(l)).filter((x) => Number(x.args.runId) === runId && Number(x.args.turn) === turn);
};

test('T4a kill AFTER SIGNING, BEFORE SENDING: the signed bytes are on disk; a new instance sends exactly those bytes, once', async () => {
  const { store, p, a1, who, B, sk } = await started('t4a', { faults: crashOn('afterSign', 'commit') });
  const salt = randSalt(rng(1));
  const h = await a1.commitHash(who, B.runId, B.turn, B.legal[0].move, salt);
  const n0 = await nonceOf(sk);
  await assert.rejects(a1.commit(who, h), (e) => e.crash === true);
  const led = ledgerOf(a1, sk);
  const rec = led.find((r) => r.kind === 'commit');
  assert.equal(rec.state, 'signed'); assert.equal(rec.nonce, n0); assert.equal(rec.args.h, h);
  assert.ok(rec.raws[0].startsWith('0x02'), 'signed raw type-2 bytes persisted');
  assert.equal(await provider.getTransaction(rec.hash), null, 'never reached the chain');
  assert.equal(await nonceOf(sk), n0);
  // the dead tab still holds the lease: a second tab on the same storage is told so
  const a2 = adapterFor(p, { storage: store, leaseTtlMs: TTL });
  await assert.rejects(a2.commit(who, h), (e) => e.code === 'busy_tab');
  await sleep(TTL + 150);
  const res = await a2.commit(who, h);
  assert.equal(res.hash, rec.hash, 'the persisted signed tx was sent, not a re-signed one');
  assert.equal(await nonceOf(sk), n0 + 1, 'exactly one transaction');
  const [hh, cb] = await kernel.getCommit(who);
  assert.equal(hh, h); assert.equal(Number(cb), res.commitBlock);
  assert.equal(ledgerOf(a2, sk).find((r) => r.kind === 'commit').state, 'mined');
});

test('T4b kill AFTER SENDING, BEFORE THE RECEIPT: a new instance finds the tx by hash/nonce, returns the same result, double-send impossible', async () => {
  const { store, p, a1, who, B, sk } = await started('t4b', { faults: crashOn('afterSend', 'reveal') });
  const r = rng(2);
  const salt = randSalt(r), mv = B.legal[0].move;
  await a1.commit(who, await a1.commitHash(who, B.runId, B.turn, mv, salt));
  const n0 = await nonceOf(sk);
  await assert.rejects(a1.reveal(who, mv, salt), (e) => e.crash === true);
  const rec = ledgerOf(a1, sk).find((x) => x.kind === 'reveal');
  assert.equal(rec.state, 'sent'); assert.equal(rec.args.salt, salt); assert.equal(rec.runId, B.runId); assert.equal(rec.turn, B.turn);
  assert.equal(await nonceOf(sk), n0 + 1, 'automine already mined it');
  await sleep(TTL + 150);
  const a2 = adapterFor(p, { storage: store, leaseTtlMs: TTL });
  const res = await a2.reveal(who, mv, salt);                 // the UI would call exactly this again
  assert.equal(res.tx.hash, rec.hash);
  assert.equal(await nonceOf(sk), n0 + 1 + 3, 'only the next-turn thinks were added (3), no second reveal');
  assert.equal((await turnLogs(who, B.runId, B.turn)).length, 1, 'exactly one TurnResolved for the turn');
  assert.equal(res.event.from, B.room); assert.equal(res.run.turn, B.turn + 1);
  assert.equal(ledgerOf(a2, sk).find((x) => x.kind === 'reveal').state, 'mined');
  // asking AGAIN after success is idempotent too (same tx, same event, no new reveal)
  const again = await a2.reveal(who, mv, salt);
  assert.equal(again.tx.hash, rec.hash); assert.deepEqual(again.event, res.event);
  assert.equal(await nonceOf(sk), n0 + 1 + 3);
});

test('T4c a receipt timeout is UNKNOWN (tx_unknown, not network); the retry reconciles the SAME tx once it is mined', async () => {
  const { a1, p, who, B, sk } = await started('t4c', { receiptTimeoutMs: 500, rebroadcastRounds: 0 });
  const salt = randSalt(rng(3));
  const h = await a1.commitHash(who, B.runId, B.turn, B.legal[0].move, salt);
  const n0 = await nonceOf(sk);
  await provider.send('evm_setAutomine', [false]);
  try {
    await assert.rejects(a1.commit(who, h), (e) => e.code === 'tx_unknown');
    const rec = ledgerOf(a1, sk).find((x) => x.kind === 'commit');
    assert.equal(rec.state, 'sent');
    assert.ok(await provider.getTransaction(rec.hash), 'sits in the pool');
    assert.equal(await nonceOf(sk, 'pending'), n0 + 1);
    await mine(1);
    const res = await a1.commit(who, h);                          // the UI retry
    assert.equal(res.hash, rec.hash);
    assert.equal(await nonceOf(sk), n0 + 1, 'no second transaction');
  } finally { await provider.send('evm_setAutomine', [true]); }
});

test('T4d a stuck tx is explicitly REPLACED on the same nonce (higher fee, persisted before sending); exactly one of the two lands', async () => {
  const { a1, who, B, sk } = await started('t4d', { receiptTimeoutMs: 500, rebroadcastRounds: 1 });
  const salt = randSalt(rng(4));
  const h = await a1.commitHash(who, B.runId, B.turn, B.legal[0].move, salt);
  const n0 = await nonceOf(sk);
  await provider.send('evm_setAutomine', [false]);
  try {
    await assert.rejects(a1.commit(who, h), (e) => e.code === 'tx_unknown');
    const rec = ledgerOf(a1, sk).find((x) => x.kind === 'commit');
    assert.equal(rec.hashes.length, 2, 'original + replacement'); assert.equal(rec.raws.length, 2);
    assert.ok(BigInt(rec.maxFee) > 0n);
    const [t0, t1] = await Promise.all(rec.hashes.map((x) => provider.getTransaction(x)));
    assert.equal(t0, null, 'the original was replaced in the pool'); assert.equal(t1.nonce, n0);
    await mine(1);
    const res = await a1.commit(who, h);
    assert.equal(res.hash, rec.hashes[1]);
    assert.equal(await provider.getTransactionReceipt(rec.hashes[0]), null, 'the replaced hash never mined');
    assert.equal(await nonceOf(sk), n0 + 1);
  } finally { await provider.send('evm_setAutomine', [true]); }
});

test('T4e reconcile(): a fresh instance rebroadcasts every unresolved record and reports it', async () => {
  const { store, p, a1, who, B, sk } = await started('t4e', { faults: crashOn('afterSign', 'commit') });
  const h = await a1.commitHash(who, B.runId, B.turn, B.legal[0].move, randSalt(rng(5)));
  await assert.rejects(a1.commit(who, h), (e) => e.crash === true);
  await sleep(TTL + 150);
  const a2 = adapterFor(p, { storage: store, leaseTtlMs: TTL });
  const out = await a2.reconcile();
  assert.equal(out.length, 1); assert.equal(out[0].status, 1);
  assert.equal((await kernel.getCommit(who)).h, h);
});

// T6: health() separates "closed to new commits" from "cannot finish pending work"; chain errors map to the UI's GameError codes.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Contract, Wallet } from 'ethers';
import { ABI } from '../../src/abi.generated.js';
import { chainAdapter, memoryStorage } from '../../src/index.js';
import { RPC, STACK, provider, newPlayer, adapterFor, rng, randSalt, mine } from '../helpers.mjs';

const OWNER_PK = '0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a';   // PUBLIC anvil test account #2 = deployer/owner on the fork
const nonceOf = async (addr) => Number(BigInt(await provider.send('eth_getTransactionCount', [addr, 'latest'])));

test('T6 health: closed to new commits is NOT "cannot finish pending work"; a pending commit still reveals while closed', async () => {
  const owner = new Wallet(OWNER_PK, provider);
  const k = new Contract(STACK.kernel, ABI.Kernel, owner);
  const p = await newPlayer('t6-closed');
  const a = adapterFor(p);
  const who = p.player.address;
  assert.equal((await a.health()).ok, true);
  const st = await a.startRun(who, 'easy', 0);
  const B = st.briefing, mv = B.legal[0].move, salt = randSalt(rng(61));
  await a.commit(who, await a.commitHash(who, B.runId, B.turn, mv, salt));
  await (await k.setOpen(false)).wait();
  try {
    const h = await a.health();
    assert.equal(h.ok, false); assert.equal(h.reason, 1);
    assert.equal(h.closedToNewCommits, true); assert.equal(h.canStartNew, false);
    assert.equal(h.canFinishPending, true, 'reveal / forfeit / rescue keep working while closed');
    const res = await a.reveal(who, mv, salt);           // the pending commit finishes
    assert.equal(res.run.turn, B.turn + 1);
    const B2 = res.briefing;
    await assert.rejects(async () => a.commit(who, await a.commitHash(who, B2.runId, B2.turn, B2.legal[0].move, randSalt(rng(62)))), (e) => e.code === 'game_closed');
    const q = await newPlayer('t6-closed2');
    await assert.rejects(adapterFor(q).startRun(q.player.address, 'easy', 0), (e) => e.code === 'game_closed');
  } finally { await (await k.setOpen(true)).wait(); }
  assert.equal((await a.health()).ok, true);
});

test('T6 health: a block gas limit below the think limit means we cannot finish anything (reason 6), unreachable RPC = 5, wrong chain = 4', async () => {
  const a = adapterFor(await newPlayer('t6-gas'));
  const lim0 = BigInt((await provider.getBlock('latest')).gasLimit);
  await provider.send('evm_setBlockGasLimit', ['0x' + (10_000_000).toString(16)]);
  await mine(1);
  try {
    const h = await a.health();
    assert.equal(h.ok, false); assert.equal(h.reason, 6);
    assert.equal(h.canFinishPending, false); assert.equal(h.canStartNew, false); assert.equal(h.closedToNewCommits, false);
  } finally { await provider.send('evm_setBlockGasLimit', ['0x' + lim0.toString(16)]); await mine(1); }
  assert.equal((await a.health()).ok, true);
  const dead = chainAdapter({ rpcUrl: 'http://127.0.0.1:1', chainId: 196, kernel: STACK.kernel, brains: STACK.brains, lens: STACK.lens, player: Wallet.createRandom().address, storage: memoryStorage() });
  const hd = await dead.health();
  assert.equal(hd.ok, false); assert.equal(hd.reason, 5); assert.equal(hd.canFinishPending, false);
  await assert.rejects(dead.run(), (e) => e.code === 'network');
  const wrong = chainAdapter({ rpcUrl: RPC, chainId: 1, kernel: STACK.kernel, brains: STACK.brains, lens: STACK.lens, player: Wallet.createRandom().address, storage: memoryStorage() });
  assert.equal((await wrong.health()).reason, 4);
});

test('T6 errors: bad_reveal / illegal_move / window_closed / no_commit / no_run map to the UI codes, and cost no gas (named revert in the preflight)', async () => {
  const p = await newPlayer('t6-errs');
  const a = adapterFor(p);
  const who = p.player.address;
  await assert.rejects(a.reveal(who, 'A', randSalt(rng(1))), (e) => e.code === 'no_run');
  const st = await a.startRun(who, 'easy', 0);
  const B = st.briefing, sk = a._identity().sessionKey;
  await assert.rejects(a.reveal(who, 'A', randSalt(rng(2))), (e) => e.code === 'no_commit');
  // wrong salt
  const salt = randSalt(rng(3)), mv = B.legal[0].move;
  await a.commit(who, await a.commitHash(who, B.runId, B.turn, mv, salt));
  const n0 = await nonceOf(sk);
  await assert.rejects(a.reveal(who, mv, randSalt(rng(4))), (e) => e.code === 'bad_reveal');
  await assert.rejects(a.reveal(who, B.legal.find((m) => m.move !== mv).move, salt), (e) => e.code === 'bad_reveal');
  assert.equal(await nonceOf(sk), n0, 'no transaction was sent for a named revert');
  // a different move is already sealed
  await assert.rejects(a.commit(who, '0x' + '77'.repeat(32)), (e) => e.code === 'run_active');
  // an ILLEGAL committed move: R is not possible in the Cell
  const q = await newPlayer('t6-illegal');
  const b = adapterFor(q);
  const s2 = await b.startRun(q.player.address, 'easy', 0);
  assert.ok(!s2.briefing.legal.some((m) => m.move === 'R'));
  const salt2 = randSalt(rng(5));
  await b.commit(q.player.address, await b.commitHash(q.player.address, s2.briefing.runId, s2.briefing.turn, 'R', salt2));
  await assert.rejects(b.reveal(q.player.address, 'R', salt2), (e) => e.code === 'illegal_move');
  // the window closes 200 blocks after the commit: window_closed, no transaction
  await provider.send('anvil_mine', ['0x' + (201).toString(16)]);
  const n1 = await nonceOf(b._identity().sessionKey);
  await assert.rejects(b.reveal(q.player.address, 'R', salt2), (e) => e.code === 'window_closed');
  assert.equal(await nonceOf(b._identity().sessionKey), n1);
});

test('T6 errors: an expired session key maps to key_expired (named revert, no gas)', async () => {
  const p = await newPlayer('t6-key');
  const a = adapterFor(p, { keyBlocks: 30 });
  const who = p.player.address;
  const st = await a.startRun(who, 'easy', 0);
  await provider.send('anvil_mine', ['0x' + (40).toString(16)]);
  const B = st.briefing;
  await assert.rejects(async () => a.commit(who, await a.commitHash(who, B.runId, B.turn, B.legal[0].move, randSalt(rng(8)))), (e) => e.code === 'key_expired');
});


test('session renewal after expiry preserves and settles the sealed turn exactly once', async () => {
  const p = await newPlayer('t6-renew');
  const a = adapterFor(p, { keyBlocks: 30 });
  const who = p.player.address;
  const { briefing: b } = await a.startRun(who, 'hard', 0);
  const move = b.legal[0].move;
  const salt = randSalt(rng(42));
  const hash = await a.commitHash(who, b.runId, b.turn, move, salt);
  await a.commit(who, hash);
  await provider.send('anvil_mine', ['0x28']);
  const before = await a.sessionInfo(who);
  assert.ok(before.head > before.expiry);
  const renewed = await a.renewSession(who, b.runId);
  assert.equal(renewed.turn, b.turn);
  assert.equal(renewed.runId, b.runId);
  assert.equal(renewed.committed, true);
  await assert.rejects(a.renewSession(who, b.runId + 1), { code: 'run_changed' });
  const result = await a.reveal(who, move, salt);
  assert.equal(result.run.turn, b.turn + 1);
  assert.ok(result.tx.hash);
  const repeat = await a.reveal(who, move, salt);
  assert.equal(repeat.tx.hash, result.tx.hash);
});

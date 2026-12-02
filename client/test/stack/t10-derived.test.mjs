// T10 (scope s35 §5.3): the derived session key on the anvil fork with the real contracts, in WALLET mode (EIP-1193 shim that signs with
// a throwaway test player key). Each "browser" is an adapter with its own storage. Anvil public / throwaway keys only, no funds.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, existsSync } from 'node:fs';
import path from 'node:path';
import { Contract, ContractFactory, Wallet, parseEther } from 'ethers';
import { chainAdapter, memoryStorage } from '../../src/index.js';
import { createLimiter, memoryCoordinator } from '../../src/limiter.js';
import { ABI } from '../../src/abi.generated.js';
import { typedData, deriveFromSig } from '../../src/derive.js';
import { RPC, STACK, FORK_BLOCK, provider, mine, setBalance, testKey, rng, pickMove } from '../helpers.mjs';

const lc = (a) => String(a).toLowerCase();
const durable = () => ({ ...memoryStorage(), processLocal: false });        // wallet mode refuses process-local storage
const kernelRO = new Contract(STACK.kernel, ABI.Kernel, provider);

/** an injected wallet (EIP-1193) for `player`; beforeSend(p) runs while the "prompt" is open (race tests) */
function injected(player) {
  const w = {
    sigs: 0, sends: [], beforeSend: null,
    on() {}, removeListener() {},
    async request({ method, params = [] }) {
      switch (method) {
        case 'eth_requestAccounts': case 'eth_accounts': return [player.address];
        case 'eth_chainId': return '0xc4';
        case 'eth_signTypedData_v4': {
          w.sigs++;
          const td = JSON.parse(params[1]); const { EIP712Domain, ...types } = td.types;
          return player.signTypedData(td.domain, types, td.message);
        }
        case 'eth_sendTransaction': {
          const p = params[0];
          if (w.beforeSend) { const f = w.beforeSend; w.beforeSend = null; await f(p); }
          const tx = await player.connect(provider).sendTransaction({ to: p.to, data: p.data, value: BigInt(p.value || 0), gasLimit: BigInt(p.gas),
            ...(p.maxFeePerGas ? { maxFeePerGas: BigInt(p.maxFeePerGas), maxPriorityFeePerGas: BigInt(p.maxPriorityFeePerGas) } : {}) });
          w.sends.push(p);
          return tx.hash;
        }
        default: return provider.send(method, params);
      }
    },
  };
  return w;
}
/** one "browser": its own storage, the same wallet */
async function browser(p, { storage = durable(), sponsor, extra = {} } = {}) {
  const wallet = p.wallet || (p.wallet = injected(p.player));
  const a = chainAdapter({
    rpcUrl: RPC, chainId: 196, kernel: STACK.kernel, brains: STACK.brains, lens: STACK.lens, bribes: STACK.bribes, ...(sponsor ? { sponsor } : {}),
    editionId: 1, walletProvider: wallet, storage, deployBlock: FORK_BLOCK, maxFundWei: 10n ** 20n, devMine: mine, pollMs: 50, allowFastPoll: true,
    receiptTimeoutMs: 20_000, walletTimeoutMs: 60_000, owner: 'tab-' + Math.random().toString(36).slice(2), singleProcess: true,
    limiter: createLimiter({ coordinator: memoryCoordinator({ rate: 10_000 }) }), ...extra,
  });
  await a.connect(a.gesture());
  return { a, storage, who: p.player.address };
}
async function unlock(b) {
  const u = await b.a.unlockKey(b.a.gesture());
  return u.state === 'confirm' ? b.a.unlockKey(b.a.gesture()) : u;
}
async function newPlayer(label) {
  const player = new Wallet(testKey('t10-player-' + label));
  await setBalance(player.address, parseEther('100'));
  const td = typedData({ chainId: 196, kernel: STACK.kernel, player: player.address });
  const derived = deriveFromSig({ sig: await player.signTypedData(td.domain, td.types, td.message), chainId: 196, kernel: STACK.kernel, player: player.address });
  return { player, derived };
}
const live = (who) => kernelRO.getRun(who);
const keyOf = async (who) => (await new Contract(STACK.lens, ABI.Lens, provider).playerView(who)).sessionKey;
/** one turn in wallet mode: derived (or random) salt -> commitHash -> commit -> thinks -> reveal */
async function turn(b, B, mv, r) {
  const salt = (await b.a.moveSalt(B.runId, B.turn, mv)) || '0x' + Array.from({ length: 32 }, () => Math.floor(r() * 256).toString(16).padStart(2, '0')).join('');
  const h = await b.a.commitHash(b.who, B.runId, B.turn, mv, salt);
  await b.a.commit(b.who, h);
  await b.a.ensureReady(b.who);
  const res = await b.a.reveal(b.who, mv, salt);
  return { salt, h, res };
}
async function briefing(b) { const r = await b.a.run(b.who); if (r.briefing) return r.briefing; if (r.run?.status === 'active') { await b.a.ensureReady(b.who); return (await b.a.run(b.who)).briefing; } return null; }
async function startFunded(b, mode = 'easy') {
  await b.a.fund(b.a.gesture(), { mode });
  return (await b.a.startRun(b.who, mode, 0, { gesture: b.a.gesture() })).briefing || briefing(b);
}
/** a run bound to a LEGACY random key, started straight from the player wallet (the client no longer creates random keys) */
async function legacyRun(p) {
  const legacy = new Wallet(testKey('t10-legacy-' + p.player.address));
  await setBalance(legacy.address, parseEther('10'));
  const k = new Contract(STACK.kernel, ABI.Kernel, p.player.connect(provider));
  const prev = Number((await live(p.player.address)).runId);
  const expiry = (await provider.getBlockNumber()) + 5000;
  await (await k['startRun(address,uint40,uint16,uint8,uint32)'](legacy.address, expiry, 1, 0, prev, { gasLimit: 1_500_000n })).wait();
  return legacy;
}
const legacyStorage = (p, legacy) => { const s = durable(); s.setItem(`ogx:sk:196:${lc(p.player.address)}`, legacy.privateKey); return s; };

test('5.3.1 full run on a derived key: unlock (2 signatures) -> fund -> start -> 3 turns; the bound key is the derived address', async () => {
  const p = await newPlayer('full'); const b = await browser(p);
  const u = await unlock(b);
  assert.equal(u.address, p.derived.address); assert.equal(u.prompts, 2); assert.equal(p.wallet.sigs, 2);
  let B = await startFunded(b);
  assert.equal(lc(await keyOf(b.who)), lc(p.derived.address));
  const r = rng(101); let n = 0;
  while (n < 3) {
    if (!B) B = await startFunded(b);
    const { res } = await turn(b, B, pickMove(B, r, 'cautious'), r);
    n++; B = res.briefing;
  }
  assert.equal(lc(await keyOf(b.who)), lc(p.derived.address));
});

test('5.3.2 storage wiped after a commit: a new browser (fresh storage) unlocks, rebuilds the seal from the live hash, reveals; the turn resolves', async () => {
  const p = await newPlayer('wipe'); const b = await browser(p);
  await unlock(b);
  const B = await startFunded(b);
  const mv = B.legal[0].move;
  const salt = await b.a.moveSalt(B.runId, B.turn, mv);
  await b.a.commit(b.who, await b.a.commitHash(b.who, B.runId, B.turn, mv, salt));
  const b2 = await browser(p);                                   // fresh storage = wiped / private window
  assert.equal((await unlock(b2)).address, p.derived.address);
  const m = await b2.a.sealedMove(b2.who);
  assert.deepEqual({ move: m.move, salt: m.salt }, { move: mv, salt });
  await b2.a.ensureReady(b2.who);
  const res = await b2.a.reveal(b2.who, m.move, m.salt);
  assert.equal(res.event.turn ?? B.turn, B.turn);
  assert.notEqual((await live(b.who)).committed, true);
});

test('5.3.3 two browsers, same wallet, alternating turns: no stuck nonce, state stays correct', async () => {
  const p = await newPlayer('alt'); const A = await browser(p); const Bb = await browser(p);
  await unlock(A); await unlock(Bb);
  let B = await startFunded(A);
  const r = rng(303); const order = [A, Bb, A, Bb];
  for (const x of order) {
    if (!B) B = await startFunded(x);
    B = (await briefing(x)) || B;
    const { res } = await turn(x, B, pickMove(B, r, 'cautious'), r);
    B = res.briefing;
  }
  const key = p.derived.address;
  const [pend, lat] = await Promise.all([provider.send('eth_getTransactionCount', [key, 'pending']), provider.send('eth_getTransactionCount', [key, 'latest'])]);
  assert.equal(pend, lat, 'no tx of the key left pending');
  const recA = await A.a.reconcile(); const recB = await Bb.a.reconcile();
  for (const x of [...recA, ...recB]) assert.ok(!x.error, JSON.stringify(x));
});

test('5.3.4 two browsers forced onto the SAME nonce: one tx wins, the loser stays unresolved until evidence, no nonce gap, state correct', async () => {
  const p = await newPlayer('race');
  const A = await browser(p, { extra: { autoPrep: false } }); const Bb = await browser(p, { extra: { autoPrep: false } });   // the start leaves the thinks to the race
  await unlock(A); await unlock(Bb);
  await A.a.fund(A.a.gesture(), { mode: 'easy' });
  await A.a.startRun(A.who, 'easy', 0, { gesture: A.a.gesture() });
  await mine(1);
  const key = p.derived.address;
  const n0 = Number(await provider.send('eth_getTransactionCount', [key, 'latest']));
  // both sign a think at the same moment: each reads the same pending nonce (separate storage = separate ledgers and leases)
  const out = await Promise.allSettled([A.a.think(A.who, 0), Bb.a.think(Bb.who, 1)]);
  const recs = (b) => JSON.parse(b.storage.getItem(`ogx:txs:196:${lc(STACK.kernel)}:${lc(key)}`) || '[]').filter((x) => x.kind === 'think');
  const ra = recs(A), rb = recs(Bb);
  console.log('T10 race records:', JSON.stringify([...ra, ...rb].map((x) => ({ g: x.args?.g, nonce: x.nonce, state: x.state, hash: x.hash?.slice(0, 10) }))));
  assert.equal(ra.length, 1); assert.equal(rb.length, 1);
  assert.equal(ra[0].nonce, rb[0].nonce, 'forced onto the same nonce');
  // exactly one of the two hashes is on chain
  const mined = await Promise.all([ra[0], rb[0]].map((x) => provider.getTransactionReceipt(x.hash)));
  assert.equal(mined.filter(Boolean).length, 1, 'one tx wins');
  const n1 = Number(await provider.send('eth_getTransactionCount', [key, 'latest']));
  assert.equal(n1, n0 + 1);
  // the loser settles only through evidence (confirmations of the canonical competitor); reconcile never signs anything new
  await mine(20);
  await A.a.reconcile(); await Bb.a.reconcile();
  const s = await A.a.run(A.who);
  assert.equal(s.run.status, 'active');
  // the missing guards are then thought from either device; no nonce gap, nothing left pending
  const again = await Bb.a.ensureReady(Bb.who);
  assert.equal(again.readyMask, 7);
  assert.equal(Number(await provider.send('eth_getTransactionCount', [key, 'pending'])), Number(await provider.send('eth_getTransactionCount', [key, 'latest'])));
  console.log('T10 race outcomes:', out.map((o) => o.status + (o.reason ? ':' + o.reason.code : '')).join(', '), `nonce ${n0} -> ${n1}`, 'after reconcile:', JSON.stringify([...recs(A), ...recs(Bb)].map((x) => x.state)));
});

test('5.3.7a move run (uncommitted): legacy run on another browser -> this browser moves it (setSessionKey derived) and plays on the derived key', async () => {
  const p = await newPlayer('mova'); const legacy = await legacyRun(p);
  const L = await browser(p, { storage: legacyStorage(p, legacy) });
  assert.equal(lc(L.a._identity().sessionKey), lc(legacy.address), 'the legacy key keeps playing its run where it lives');
  const D = await browser(p); await unlock(D);
  await assert.rejects(() => D.a.ensureReady(D.who), (e) => e.code === 'legacy_run_elsewhere');
  const info = await D.a.sessionInfo(D.who);
  assert.equal(info.canMove, true);
  const runId = Number((await live(p.player.address)).runId);
  await D.a.moveRun(D.a.gesture(), runId, { ack: true });
  assert.equal(lc(await keyOf(D.who)), lc(p.derived.address));
  await setBalance(p.derived.address, parseEther('1'));
  const B = await briefing(D);
  const { res } = await turn(D, B, B.legal[0].move, rng(1));
  assert.ok(res.event);
  // the old browser, once it reads the run again, sees the derived key bound and has none unlocked: it cannot play with its revoked key
  await L.a.run(L.who);
  await assert.rejects(() => L.a.ensureReady(L.who), (e) => e.code === 'key_locked');
});

test('5.3.7b/c committed: seal ELSEWHERE -> no move; seal HERE -> move, then reveal with the stored legacy seal signed by the derived key', async () => {
  const p = await newPlayer('movb'); const legacy = await legacyRun(p);
  const L = await browser(p, { storage: legacyStorage(p, legacy) });
  const B = await briefing(L);
  const mv = B.legal[0].move; const salt = '0x' + 'cd'.repeat(32);
  await L.a.commit(L.who, await L.a.commitHash(L.who, B.runId, B.turn, mv, salt));
  const D = await browser(p); await unlock(D);
  const info = await D.a.sessionInfo(D.who);
  assert.equal(info.canMove, false); assert.equal(info.moveBlocked, 'seal_elsewhere');
  const sends = p.wallet.sends.length;
  await assert.rejects(() => D.a.moveRun(D.a.gesture(), B.runId, { ack: true }), (e) => e.code === 'legacy_run_elsewhere');
  assert.equal(p.wallet.sends.length, sends, 'no prompt');
  // the seal-holding browser moves the run to ITS derived key and reveals with the stored seal
  await unlock(L);
  const m = await L.a.moveRun(L.a.gesture(), B.runId, { ack: true });
  assert.equal(m.committed, true); assert.equal(m.sealHere, true);
  await setBalance(p.derived.address, parseEther('1'));
  await L.a.ensureReady(L.who);
  const sm = await L.a.sealedMove(L.who);
  assert.equal(sm.salt, salt);
  const res = await L.a.reveal(L.who, sm.move, sm.salt);
  assert.ok(res.event);
});

test('5.3.7d race: a legacy commit lands while the Move prompt is open -> rebind keeps the commit; the seal holder unlocks the derived key and reveals', async () => {
  const p = await newPlayer('movd'); const legacy = await legacyRun(p);
  const L = await browser(p, { storage: legacyStorage(p, legacy) });
  const B = await briefing(L);
  const mv = B.legal[0].move; const salt = '0x' + 'ab'.repeat(32);
  const h = await L.a.commitHash(L.who, B.runId, B.turn, mv, salt);
  const D = await browser(p); await unlock(D);
  p.wallet.beforeSend = async () => { await L.a.commit(L.who, h); };          // lands between D's checks and its setSessionKey
  const m = await D.a.moveRun(D.a.gesture(), B.runId, { ack: true });
  assert.equal(m.committed, true); assert.equal(m.sealHere, false);
  assert.ok(m.revealBy > 0);
  assert.equal(lc(await keyOf(D.who)), lc(p.derived.address));
  // the seal holder: its legacy key is revoked; it unlocks the derived key and reveals with its stored seal
  await unlock(L);
  await setBalance(p.derived.address, parseEther('1'));
  await L.a.ensureReady(L.who);
  const sm = await L.a.sealedMove(L.who);
  assert.equal(sm.salt, salt);
  const res = await L.a.reveal(L.who, sm.move, sm.salt);
  assert.ok(res.event);
});

test('5.3.7e nobody holds the seal: forfeit is refused at +200 and works at +201', async () => {
  const p = await newPlayer('move'); const legacy = await legacyRun(p);
  // commit straight from the legacy key: the seal exists nowhere
  const k = new Contract(STACK.kernel, ABI.Kernel, legacy.connect(provider));
  const run = await live(p.player.address);
  await (await k.commit(p.player.address, '0x' + '42'.repeat(32), run.runId, run.turn, { gasLimit: 500_000n })).wait();
  const cb = Number((await live(p.player.address)).commitBlock);
  const D = await browser(p); await unlock(D);
  const h = await provider.getBlockNumber();
  if (cb + 200 > h) await mine(cb + 200 - h);
  await assert.rejects(() => D.a.forfeit(D.who, { gesture: D.a.gesture() }), (e) => e.code === 'forfeit_too_early');
  await mine(1);
  const f = await D.a.forfeit(D.who, { gesture: D.a.gesture() });
  assert.equal(f.run.status, 'caught');
});

test('5.3.5 sponsor: claim to the DERIVED key -> start; a new browser (fresh storage) sees the funded key and asks for no funding', async () => {
  const art = path.join(process.env.CONTRACTS_DIR, 'out/OutguardSponsor.sol/OutguardSponsor.json');
  assert.ok(existsSync(art), 'OutguardSponsor artifact (forge build) is missing');
  const j = JSON.parse(readFileSync(art, 'utf8'));
  const owner = new Wallet('0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a', provider);   // anvil #2 (public), the stack deployer
  const sp = await (await new ContractFactory(j.abi, j.bytecode.object, owner).deploy(owner.address, parseEther('0.015'), 10)).waitForDeployment();
  const spAddr = await sp.getAddress();
  await (await owner.sendTransaction({ to: spAddr, value: parseEther('0.15') })).wait();
  const p = await newPlayer('sponsor');
  await (await sp.setAllowed([p.player.address], true)).wait();
  const b = await browser(p, { sponsor: spAddr }); await unlock(b);
  const offer = await b.a.sponsorOffer({ mode: 'easy' });
  assert.ok(offer, 'the free first run is offered');
  const f = await b.a.fund(b.a.gesture(), { mode: 'easy', expectSponsored: true });
  assert.equal(f.sponsored, true);
  assert.equal(await provider.getBalance(p.derived.address), parseEther('0.015'));
  await b.a.startRun(b.who, 'easy', 0, { gesture: b.a.gesture() });
  assert.equal(lc(await keyOf(b.who)), lc(p.derived.address));
  const b2 = await browser(p, { sponsor: spAddr }); await unlock(b2);
  const sends = p.wallet.sends.length;
  assert.equal(lc(b2.a._identity().sessionKey), lc(p.derived.address));
  const ws = await b2.a.walletState();
  assert.equal(ws.state, 'started');
  assert.equal(p.wallet.sends.length, sends, 'no funding prompt');
});

test('5.3.6 legacy random key with an active run finishes it here; the next run is on the derived key; sweep returns the legacy balance', async () => {
  const p = await newPlayer('legacy'); const legacy = await legacyRun(p);
  const L = await browser(p, { storage: legacyStorage(p, legacy) });
  await unlock(L);
  assert.equal(lc(L.a._identity().sessionKey), lc(legacy.address), 'bound legacy key wins while its run is active');
  // finish the legacy run (forfeit path is the quickest deterministic end): commit with the legacy key, wait out the window, forfeit
  const B = await briefing(L);
  const salt = '0x' + '11'.repeat(32);
  await L.a.commit(L.who, await L.a.commitHash(L.who, B.runId, B.turn, B.legal[0].move, salt));
  const cb = Number((await live(p.player.address)).commitBlock);
  await mine(cb + 201 - (await provider.getBlockNumber()));
  await L.a.forfeit(L.who, { gesture: L.a.gesture() });
  await L.a.run(L.who);
  assert.equal(lc(L.a._identity().sessionKey), lc(p.derived.address));
  await startFunded(L);
  assert.equal(lc(await keyOf(L.who)), lc(p.derived.address));
  // end that run too, then sweep: the legacy key's balance comes back to the player
  const B2 = await briefing(L);
  const s2 = await L.a.moveSalt(B2.runId, B2.turn, B2.legal[0].move);
  await L.a.commit(L.who, await L.a.commitHash(L.who, B2.runId, B2.turn, B2.legal[0].move, s2));
  const cb2 = Number((await live(p.player.address)).commitBlock);
  await mine(cb2 + 201 - (await provider.getBlockNumber()));
  await L.a.forfeit(L.who, { gesture: L.a.gesture() });
  const before = await provider.getBalance(legacy.address);
  const { swept } = await L.a.sweepKeys();
  assert.ok(swept.some((x) => lc(x.key) === lc(legacy.address)), JSON.stringify(swept));
  assert.ok((await provider.getBalance(legacy.address)) < before / 100n);
});

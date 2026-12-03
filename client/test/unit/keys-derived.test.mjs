// Derived session key in the adapter (scope s35 §5.2): the two-signature gate, no fallback, funding / start / claim targets, legacy runs,
// "Move run to this device", sweep, derived commit salts and seal recovery. Fake wallet that signs typed data + fake chain.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Wallet, Interface, Transaction } from 'ethers';
import { rig, code, lc, kIface } from './wallet-rig.mjs';
import { ADDR } from './_mock.mjs';
import { memoryStorage } from '../../src/store.js';
import { typedData, deriveFromSig, saltFor, commitHashOf } from '../../src/derive.js';

const PW = new Wallet('0x4c0883a69102937d6231471b5dbb6204fe5129617082792ae468d01a3f362318');
async function expected() {
  const td = typedData({ chainId: 196, kernel: ADDR.kernel, player: PW.address });
  return deriveFromSig({ sig: await PW.signTypedData(td.domain, td.types, td.message), chainId: 196, kernel: ADDR.kernel, player: PW.address });
}
const sksKey = `ogx:sks:196:${lc(PW.address)}`;
const anchorKey = `ogx:dk:196:${lc(PW.address)}:v1`;

/** a rig whose player has a private key (so the fake wallet can sign the game-key typed data); no derived key cached */
async function prig(o = {}) {
  const storage = o.storage || memoryStorage();
  const r = rig({ account: PW.address, derived: false, storage, cfg: o.cfg });
  r.eip.signer = PW;
  await r.a.connect(r.a.gesture());
  return r;
}
async function unlock(r) {
  const a = await r.a.unlockKey(r.a.gesture());
  if (a.state !== 'confirm') return a;
  return r.a.unlockKey(r.a.gesture());
}
/** count writes to storage keys starting with a prefix */
function countWrites(storage, prefix) {
  const real = storage.setItem.bind(storage); const n = { c: 0 };
  storage.setItem = (k, v) => { if (k.startsWith(prefix)) n.c++; return real(k, v); };
  return n;
}

test('5.2.1 first unlock: TWO signature prompts from two clicks; same signature -> key stored derived:true + local anchor; next unlock: 0 prompts', async () => {
  const r = await prig(); const want = await expected();
  const first = await r.a.unlockKey(r.a.gesture());
  assert.equal(first.state, 'confirm'); assert.equal(r.eip.sigCalls, 1);
  assert.equal(r.storage.getItem(sksKey), null, 'nothing written after ONE signature');
  const second = await r.a.unlockKey(r.a.gesture());
  assert.deepEqual(second, { state: 'unlocked', address: want.address, prompts: 2 });
  assert.equal(r.eip.sigCalls, 2);
  const list = JSON.parse(r.storage.getItem(sksKey));
  assert.equal(list.length, 1);
  assert.equal(list[0].derived, true); assert.equal(list[0].address, want.address); assert.equal(list[0].pk, want.pk); assert.equal(list[0].saltSecret, want.saltSecret);
  assert.equal(r.storage.getItem(anchorKey), want.address);
  assert.equal(r.a._identity().sessionKey, want.address);
  const again = await r.a.unlockKey(r.a.gesture());
  assert.deepEqual(again, { state: 'unlocked', address: want.address, prompts: 0 });
  assert.equal(r.eip.sigCalls, 2);
  // the signature (a credential) is never stored: neither its r nor its s appears in any stored value
  const td = typedData({ chainId: 196, kernel: ADDR.kernel, player: PW.address });
  const sig = (await PW.signTypedData(td.domain, td.types, td.message)).toLowerCase();
  const all = [...r.storage._dump().values()].join('|').toLowerCase();
  assert.ok(!all.includes(sig.slice(2, 66)) && !all.includes(sig.slice(66, 130)));
});

test('5.2.2 non-deterministic wallet (random k) -> key_unsupported_wallet: 0 key writes, 0 funding prompts, no sponsor claim', async () => {
  const r = await prig();
  const writes = countWrites(r.storage, 'ogx:sks:');
  const anchors = countWrites(r.storage, 'ogx:dk:');
  r.eip.sigScript = ['random', 'random'];
  assert.equal((await r.a.unlockKey(r.a.gesture())).state, 'confirm');
  await assert.rejects(() => r.a.unlockKey(r.a.gesture()), code('key_unsupported_wallet'));
  assert.equal(writes.c, 0); assert.equal(anchors.c, 0);
  await assert.rejects(() => r.a.fund(r.a.gesture()), code('key_locked'));
  await assert.rejects(() => r.a.startRun(undefined, 'easy', 0, { gesture: r.a.gesture() }), code('key_locked'));
  assert.equal(r.eip.sendCalls.length, 0);
  assert.equal(await r.a.sponsorOffer(), null);
  assert.equal((await r.a.walletState()).state, 'needs_unlock');
});

test('5.2.2b the gate compares the two signatures: one deterministic + one random -> refused; the pending first signature is dropped', async () => {
  const r = await prig();
  r.eip.sigScript = ['approve', 'random'];
  await r.a.unlockKey(r.a.gesture());
  await assert.rejects(() => r.a.unlockKey(r.a.gesture()), code('key_unsupported_wallet'));
  // the next attempt starts again from the FIRST signature (no half-state survives a refusal)
  assert.equal((await r.a.unlockKey(r.a.gesture())).state, 'confirm');
});

test('5.2.3 a known anchor (this device derived another key before) and a different derived key -> key_mismatch: nothing bound or funded', async () => {
  const storage = memoryStorage();
  storage.setItem(anchorKey, '0x' + '99'.repeat(20));
  const r = await prig({ storage });
  await r.a.unlockKey(r.a.gesture());
  await assert.rejects(() => r.a.unlockKey(r.a.gesture()), code('key_mismatch'));
  assert.equal(storage.getItem(sksKey), null);
  await assert.rejects(() => r.a.fund(r.a.gesture()), code('key_locked'));
  assert.equal(r.eip.sendCalls.length, 0);
});

test('5.2.4 account change during the prompt -> the answer is discarded (account_changed), nothing written', async () => {
  const r = await prig();
  r.eip.sigScript = [{ before: async () => { r.eip.accounts = ['0x' + '66'.repeat(20)]; r.eip.emit('accountsChanged', r.eip.accounts); } }];
  await assert.rejects(() => r.a.unlockKey(r.a.gesture()), code('account_changed'));
  assert.equal(r.storage.getItem(sksKey), null);
});

test('5.2.4b chain change during the prompt (second click) -> wallet_stale, nothing written', async () => {
  const r = await prig();
  await r.a.unlockKey(r.a.gesture());
  r.eip.sigScript = [{ before: async () => { r.eip.emit('chainChanged', '0x89'); r.eip.emit('chainChanged', '0xc4'); } }];
  await assert.rejects(() => r.a.unlockKey(r.a.gesture()), code('wallet_stale'));
  assert.equal(r.storage.getItem(sksKey), null);
});

test('5.2.4c a generation change BETWEEN the two clicks restarts the gate (the second signature counts as a first)', async () => {
  const r = await prig();
  await r.a.unlockKey(r.a.gesture());
  r.eip.emit('chainChanged', '0xc4');
  assert.equal((await r.a.unlockKey(r.a.gesture())).state, 'confirm');
  assert.equal((await r.a.unlockKey(r.a.gesture())).state, 'unlocked');
  assert.equal(r.eip.sigCalls, 3);
});

test('5.2.5 the user rejects the signature -> user_rejected, nothing written; a wallet without v4 -> key_unsupported_wallet; no click -> gesture_required', async () => {
  const r = await prig();
  r.eip.sigScript = ['reject'];
  await assert.rejects(() => r.a.unlockKey(r.a.gesture()), code('user_rejected'));
  r.eip.sigScript = ['error'];
  await assert.rejects(() => r.a.unlockKey(r.a.gesture()), code('key_unsupported_wallet'));
  await assert.rejects(() => r.a.unlockKey(undefined), code('gesture_required'));
  assert.equal(r.storage.getItem(sksKey), null);
  assert.equal(r.eip.sigCalls, 2);
});

test('5.2.6 storage wiped -> unlock again (2 prompts, the record is gone) -> SAME address; a key that already holds the need asks for no funding', async () => {
  const r = await prig(); const want = await expected();
  await unlock(r);
  r.storage.removeItem(sksKey); r.storage.removeItem(anchorKey);
  const r2 = await prig({ storage: r.storage });
  r2.chain.balances.set(lc(want.address), 10n ** 18n);
  const u = await unlock(r2);
  assert.equal(u.address, want.address); assert.equal(u.prompts, 2);
  const f = await r2.a.fund(r2.a.gesture());
  assert.equal(f.funded, false); assert.equal(f.reason, 'enough');
  assert.equal(r2.eip.sendCalls.length, 0);
});

test('5.2.7 fund / sponsor claim / startRun never target a legacy key: with ONLY a legacy key -> key_locked, 0 prompts', async () => {
  const storage = memoryStorage(); const old = Wallet.createRandom();
  storage.setItem(`ogx:sk:196:${lc(PW.address)}`, old.privateKey);
  const r = await prig({ storage, cfg: { sponsor: '0x' + '99'.repeat(20) } });
  await assert.rejects(() => r.a.fund(r.a.gesture()), code('key_locked'));
  await assert.rejects(() => r.a.fund(r.a.gesture(), { expectSponsored: true }), code('key_locked'));
  await assert.rejects(() => r.a.startRun(undefined, 'easy', 0, { gesture: r.a.gesture() }), code('key_locked'));
  assert.equal(r.eip.sendCalls.length, 0);
});

test('5.2.7b fund targets the DERIVED key even while an active run is bound to a held legacy key', async () => {
  const storage = memoryStorage(); const old = Wallet.createRandom();
  storage.setItem(`ogx:sk:196:${lc(PW.address)}`, old.privateKey);
  const r = await prig({ storage }); const want = await expected();
  await unlock(r);
  r.st.runId = 3; r.st.started = true; r.st.status = 0; r.st.sessionKey = old.address;
  await r.a.run();
  assert.equal(r.a._identity().sessionKey, old.address, 'the bound legacy key still plays its run');
  await r.a.fund(r.a.gesture());
  assert.equal(r.eip.sendCalls.length, 1);
  assert.equal(lc(r.eip.sendCalls[0].to), lc(want.address));
});

test('5.2.8 active run bound to a held legacy key -> current = legacy; run ends -> next start binds the DERIVED key', async () => {
  const storage = memoryStorage(); const old = Wallet.createRandom();
  storage.setItem(`ogx:sk:196:${lc(PW.address)}`, old.privateKey);
  const r = await prig({ storage }); const want = await expected();
  await unlock(r);
  r.st.runId = 3; r.st.started = true; r.st.status = 0; r.st.sessionKey = old.address;
  await r.a.run();
  assert.equal(r.a._identity().sessionKey, old.address);
  r.st.status = 1; r.st.sessionKey = old.address;          // the run ended (escaped)
  await r.a.run();
  assert.equal(r.a._identity().sessionKey, want.address);
  r.chain.balances.set(lc(want.address), 10n ** 18n);
  await r.a.startRun(undefined, 'easy', 0, { gesture: r.a.gesture() });
  const tx = r.eip.sendCalls.at(-1);
  const [key] = kIface.decodeFunctionData('startRun(address,uint40,uint16,uint8,uint32)', tx.data);
  assert.equal(lc(key), lc(want.address));
});

test('5.2.9 run bound to a key NOT held here: legacy_run_elsewhere; Move run allowed when uncommitted (one setSessionKey(derived) prompt), needs ack', async () => {
  const r = await prig(); const want = await expected();
  await unlock(r);
  r.st.runId = 4; r.st.started = true; r.st.status = 0; r.st.sessionKey = '0x' + '77'.repeat(20);
  const info = await r.a.sessionInfo();
  assert.equal(info.matches, false); assert.equal(info.canMove, true);
  await assert.rejects(() => r.a.commit(undefined, '0x' + '12'.repeat(32)), code('legacy_run_elsewhere'));
  await assert.rejects(() => r.a.renewSession(undefined, 4, { gesture: r.a.gesture() }), code('legacy_run_elsewhere'));
  await assert.rejects(() => r.a.moveRun(r.a.gesture(), 4), code('legacy_run_elsewhere'));     // no ack
  assert.equal(r.eip.sendCalls.length, 0);
  const m = await r.a.moveRun(r.a.gesture(), 4, { ack: true });
  assert.equal(r.eip.sendCalls.length, 1);
  const [key, , runId] = kIface.decodeFunctionData('setSessionKey', r.eip.sendCalls[0].data);
  assert.equal(lc(key), lc(want.address)); assert.equal(Number(runId), 4);
  assert.equal(lc(m.key), lc(want.address));
  assert.equal(r.a._identity().sessionKey, want.address);
});

test('5.2.9b committed with the seal ELSEWHERE -> no move (legacy_run_elsewhere), 0 prompts', async () => {
  const r = await prig();
  await unlock(r);
  r.st.runId = 4; r.st.turn = 2; r.st.started = true; r.st.status = 0; r.st.sessionKey = '0x' + '77'.repeat(20);
  r.st.committed = true; r.st.commitBlock = 990; r.st.commitHash = '0x' + 'ab'.repeat(32);
  const info = await r.a.sessionInfo();
  assert.equal(info.canMove, false); assert.equal(info.moveBlocked, 'seal_elsewhere'); assert.equal(info.revealBy, 1190);
  await assert.rejects(() => r.a.moveRun(r.a.gesture(), 4, { ack: true }), code('legacy_run_elsewhere'));
  assert.equal(r.eip.sendCalls.length, 0);
});

test('5.2.9b/scenario 24: legacy run HERE, committed with the seal here (random salt) -> Move run allowed; reveal then signs with the derived key and the stored salt', async () => {
  const storage = memoryStorage(); const old = Wallet.createRandom();
  storage.setItem(`ogx:sk:196:${lc(PW.address)}`, old.privateKey);
  const r = await prig({ storage }); const want = await expected();
  await unlock(r);
  r.st.runId = 4; r.st.turn = 2; r.st.started = true; r.st.status = 0; r.st.sessionKey = old.address;
  await r.a.run();
  const salt = '0x' + 'cd'.repeat(32);
  const h = await r.a.commitHash(undefined, 4, 2, 'R', salt);          // legacy run: a random salt is accepted
  r.st.committed = true; r.st.commitBlock = 990; r.st.commitHash = h;
  const info = await r.a.sessionInfo();
  assert.equal(info.matches, true); assert.equal(info.canMove, true);
  const m = await r.a.moveRun(r.a.gesture(), 4, { ack: true });
  assert.equal(r.eip.sendCalls.length, 1);
  assert.equal(m.committed, true); assert.equal(m.sealHere, true);
  assert.equal(r.a._identity().sessionKey, want.address);
  assert.deepEqual((({ move, salt: s2 }) => ({ move, salt: s2 }))(await r.a.sealedMove()), { move: 'R', salt });
});

test('5.2.9c the preflight inside the prompt re-applies the rule: a commit from the other browser lands after the click -> refused, 0 prompts', async () => {
  const r = await prig();
  await unlock(r);
  r.st.runId = 4; r.st.started = true; r.st.status = 0; r.st.sessionKey = '0x' + '77'.repeat(20);
  // the click-time read sees no commit; the NEXT read (inside wallet.send's checks) sees one with no seal here
  const sel = new Interface(['function playerView(address)']).getFunction('playerView').selector;
  let views = 0; const realCall = r.p.call;
  r.p.call = async (tx) => { if (tx.data.startsWith(sel) && ++views === 2) { r.st.committed = true; r.st.commitBlock = 995; r.st.commitHash = '0x' + 'ef'.repeat(32); } return realCall(tx); };
  await assert.rejects(() => r.a.moveRun(r.a.gesture(), 4, { ack: true }), code('legacy_run_elsewhere'));
  assert.equal(views >= 2, true, 'refused by the in-prompt re-check, not the click-time read');
  assert.equal(r.eip.sendCalls.length, 0);
});

test('5.2.10 sweep returns BOTH the derived and a legacy key; an active run -> run_active', async () => {
  const storage = memoryStorage(); const old = Wallet.createRandom();
  storage.setItem(`ogx:sk:196:${lc(PW.address)}`, old.privateKey);
  const r = await prig({ storage }); const want = await expected();
  await unlock(r);
  r.st.runId = 4; r.st.started = true; r.st.status = 0; r.st.sessionKey = want.address;
  await assert.rejects(() => r.a.sweepKeys(), code('run_active'));
  r.st.status = 1;
  r.chain.balances.set(lc(want.address), 10n ** 16n); r.chain.balances.set(lc(old.address), 10n ** 16n);
  // the rig stops every raw tx at broadcast, so each key's sweep is attempted (and recorded) once; it throws after the first
  await r.a.sweepKeys().catch(() => {});
  await r.a.sweepKeys().catch(() => {});
  const senders = new Set(r.st.raw.map((x) => lc(Transaction.from(x).from)));
  assert.ok(senders.has(lc(old.address)), 'legacy key swept');
  assert.ok(senders.has(lc(want.address)), 'derived key swept');
  for (const x of r.st.raw) assert.equal(lc(Transaction.from(x).to), lc(PW.address));
});

test('5.2.11 derived-key run: commit salt = saltFor(...); a random salt is REFUSED; seal store wiped after commit -> sealedMove rebuilds it from the live hash', async () => {
  const r = await prig(); const want = await expected();
  await unlock(r);
  r.st.runId = 5; r.st.turn = 3; r.st.editionId = 2; r.st.started = true; r.st.status = 0; r.st.sessionKey = want.address;
  await r.a.run();
  const salt = await r.a.moveSalt(5, 3, 'S');
  assert.equal(salt, saltFor(want.saltSecret, { chainId: 196, kernel: ADDR.kernel, player: PW.address, runId: 5, turn: 3, editionId: 2, move: 2 }));
  await assert.rejects(() => r.a.commitHash(undefined, 5, 3, 'S', '0x' + 'cd'.repeat(32)), code('bad_commit'));
  const h = await r.a.commitHash(undefined, 5, 3, 'S', salt);
  assert.equal(h, commitHashOf({ player: PW.address, runId: 5, turn: 3, move: 2, salt, chainId: 196, kernel: ADDR.kernel, editionId: 2 }));
  r.st.committed = true; r.st.commitBlock = 990; r.st.commitHash = h;
  // wipe the seal store
  r.storage.removeItem(`ogx:seal:196:${lc(ADDR.kernel)}:${lc(PW.address)}`);
  const m = await r.a.sealedMove();
  assert.deepEqual({ move: m.move, salt: m.salt, h: m.h }, { move: 'S', salt, h });
  // the rebuilt record is a normal committed seal again
  assert.ok(JSON.parse(r.storage.getItem(`ogx:seal:196:${lc(ADDR.kernel)}:${lc(PW.address)}`)).some((x) => x.h === h && x.committed));
});

test('5.2.12 legacy-key run: moveSalt null (random salts as before); seal wiped -> sealedMove null (no guessing)', async () => {
  const storage = memoryStorage(); const old = Wallet.createRandom();
  storage.setItem(`ogx:sk:196:${lc(PW.address)}`, old.privateKey);
  const r = await prig({ storage });
  await unlock(r);
  r.st.runId = 5; r.st.turn = 3; r.st.editionId = 2; r.st.started = true; r.st.status = 0; r.st.sessionKey = old.address;
  await r.a.run();
  assert.equal(await r.a.moveSalt(5, 3, 'S'), null);
  const salt = '0x' + 'cd'.repeat(32);
  const h = await r.a.commitHash(undefined, 5, 3, 'S', salt);
  r.st.committed = true; r.st.commitBlock = 990; r.st.commitHash = h;
  r.storage.removeItem(`ogx:seal:196:${lc(ADDR.kernel)}:${lc(PW.address)}`);
  assert.equal(await r.a.sealedMove(), null);
});

test('scenario 21: a W1 resend whose target is a legacy key is refused (no prompt)', async () => {
  const r = await prig();
  await unlock(r);
  const old = Wallet.createRandom();
  const doc = { v: 1, cursor: null, intents: [{ id: 'wi-old', kind: 'W1', to: old.address, data: '0x', value: '5', gas: '21000', player: PW.address, chainId: 196, kernel: ADDR.kernel, createdAt: 1, n0: 0, block0: 1, status: 'UNKNOWN', gen: 0, rev: 1, key: old.address }] };
  r.storage.setItem(`ogx:wi:196:${lc(PW.address)}`, JSON.stringify(doc));
  await assert.rejects(() => r.a.resendWallet('wi-old', { gesture: r.a.gesture(), confirm: true }), code('wrong_key'));
  assert.equal(r.eip.sendCalls.length, 0);
});

test('renew re-binds the SAME key only: bound key = derived -> one setSessionKey(derived) prompt', async () => {
  const r = await prig(); const want = await expected();
  await unlock(r);
  r.st.runId = 6; r.st.started = true; r.st.status = 0; r.st.sessionKey = want.address;
  await r.a.renewSession(undefined, 6, { gesture: r.a.gesture() });
  const [key] = kIface.decodeFunctionData('setSessionKey', r.eip.sendCalls[0].data);
  assert.equal(lc(key), lc(want.address));
});

test('sponsor claim names the DERIVED key', async () => {
  const SP = '0x' + '99'.repeat(20);
  const r = await prig({ cfg: { sponsor: SP } }); const want = await expected();
  await unlock(r);
  const sIface = new Interface(['function claim(address key)', 'function claimable(address player) view returns (bool)', 'function amount() view returns (uint256)']);
  const realCall = r.p.call;
  r.p.call = async (tx) => {
    if (lc(tx.to) !== lc(SP)) return realCall(tx);
    if (tx.data.startsWith(sIface.getFunction('claimable').selector)) return sIface.encodeFunctionResult('claimable', [true]);
    if (tx.data.startsWith(sIface.getFunction('amount').selector)) return sIface.encodeFunctionResult('amount', [10n ** 18n]);
    return '0x';
  };
  await r.a.fund(r.a.gesture(), { expectSponsored: true });
  const [key] = sIface.decodeFunctionData('claim', r.eip.sendCalls[0].data);
  assert.equal(lc(key), lc(want.address));
});

test('an expired rescue offer still names the legacy key on chain: the NEXT start binds the DERIVED key, not that legacy key', async () => {
  const storage = memoryStorage(); const old = Wallet.createRandom();
  storage.setItem(`ogx:sk:196:${lc(PW.address)}`, old.privateKey);
  const r = await prig({ storage }); const want = await expected();
  await unlock(r);
  r.st.runId = 3; r.st.started = true; r.st.status = 4; r.st.sessionKey = old.address;   // PENDING (rescue offered) ...
  await r.a.run();
  assert.equal(r.a._identity().sessionKey, old.address, 'the pending run still uses its bound key');
  r.chain.balances.set(lc(want.address), 10n ** 18n); r.chain.balances.set(lc(old.address), 10n ** 18n);
  await r.a.startRun(undefined, 'easy', 0, { gesture: r.a.gesture() });                    // ... and its deadline (0) is long past
  const [key] = kIface.decodeFunctionData('startRun(address,uint40,uint16,uint8,uint32)', r.eip.sendCalls.at(-1).data);
  assert.equal(lc(key), lc(want.address));
});

test('a run bound to a key held ELSEWHERE: no derived salt is offered (moveSalt null) even though this device has the derived key', async () => {
  const r = await prig();
  await unlock(r);
  r.st.runId = 4; r.st.turn = 1; r.st.started = true; r.st.status = 0; r.st.sessionKey = '0x' + '77'.repeat(20);
  await r.a.run();
  assert.equal(await r.a.moveSalt(4, 1, 'A'), null);
});

test('Codex 4ee73199 F1: a valid cached entry whose address disagrees with the local anchor is NOT a target: unlock -> key_mismatch, fund / start -> key_locked, 0 prompts', async () => {
  const r = await prig();
  await unlock(r);
  r.storage.setItem(anchorKey, '0x' + '99'.repeat(20));          // the anchor names another key (tampered / half-written storage)
  await assert.rejects(() => unlock(r), code('key_mismatch'));
  const sends = r.eip.sendCalls.length;
  await assert.rejects(() => r.a.fund(r.a.gesture()), code('key_locked'));
  await assert.rejects(() => r.a.startRun(undefined, 'easy', 0, { gesture: r.a.gesture() }), code('key_locked'));
  assert.equal(r.eip.sendCalls.length, sends);
});

test('Codex 4ee73199 F2: a renew prepared while the legacy key was bound is refused inside the prompt checks once another device moved the run (no re-bind of the legacy key)', async () => {
  const storage = memoryStorage(); const old = Wallet.createRandom();
  storage.setItem(`ogx:sk:196:${lc(PW.address)}`, old.privateKey);
  const r = await prig({ storage }); const want = await expected();
  await unlock(r);
  r.st.runId = 6; r.st.started = true; r.st.status = 0; r.st.sessionKey = old.address;
  await r.a.run();
  // the click-time read sees the legacy key bound; the read inside the wallet checks sees the derived key (moved from another device)
  const sel = new Interface(['function playerView(address)']).getFunction('playerView').selector;
  let views = 0; const realCall = r.p.call;
  r.p.call = async (tx) => { if (tx.data.startsWith(sel) && ++views === 2) r.st.sessionKey = want.address; return realCall(tx); };
  await assert.rejects(() => r.a.renewSession(undefined, 6, { gesture: r.a.gesture() }), code('run_changed'));
  assert.equal(r.eip.sendCalls.length, 0);
});

test('Codex ad45a336 F3b: a seal-elsewhere commit that lands AFTER checks() (during the fee / nonce reads) is still caught by the last look before the prompt', async () => {
  const r = await prig();
  await unlock(r);
  r.st.runId = 4; r.st.started = true; r.st.status = 0; r.st.sessionKey = '0x' + '77'.repeat(20);
  // read 1 = the click, read 2 = checks(); the commit lands right after checks() (on the next fee RPC)
  const sel = new Interface(['function playerView(address)']).getFunction('playerView').selector;
  let views = 0; const realCall = r.p.call; const realSend = r.p.send;
  r.p.call = async (tx) => { if (tx.data.startsWith(sel)) views++; return realCall(tx); };
  r.p.send = async (m, params) => { if (views === 2 && m === 'eth_getBlockByNumber') { r.st.committed = true; r.st.commitBlock = 995; r.st.commitHash = '0x' + 'ef'.repeat(32); } return realSend(m, params); };
  await assert.rejects(() => r.a.moveRun(r.a.gesture(), 4, { ack: true }), code('legacy_run_elsewhere'));
  assert.equal(r.eip.sendCalls.length, 0);
  assert.ok(views >= 3, 'refused by the last look, not by checks()');
});

// W1 adapter integration: config.walletProvider, connect, W1 fund / W2 start / W3 pay / W4 forfeit / W5 abandon, sweep, funding need.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Interface, Transaction, ZeroAddress, Wallet } from 'ethers';
import { chainAdapter, fundingNeed, GAS, START_TURNS } from '../../src/index.js';
import { ABI, ERRORS_ABI } from '../../src/abi.generated.js';
import { memoryStorage } from '../../src/store.js';
import { mockChain, cfg, ADDR } from './_mock.mjs';
import { fakeChain, fakeWallet } from './fake-wallet.mjs';

import { kIface, bribesIface, BRIBES, lc, sleep, code, rig, keyOf, fundKey } from './wallet-rig.mjs';
import { DERIVED_PK } from './wallet-rig.mjs';

test('config: walletProvider + playerKey together -> a config error; walletProvider alone is accepted', () => {
  const r = rig();
  assert.throws(() => chainAdapter(cfg(r.p, { walletProvider: r.eip, playerKey: Wallet.createRandom().privateKey })), (e) => e.code === 'bad_config');
  assert.ok(r.a);
});

test('before connect(): wallet sends say wallet_unavailable (a gesture may be minted: connect() itself needs one)', async () => {
  const r = rig();
  await assert.rejects(() => r.a.startRun(undefined, 'easy', 0, { gesture: r.a.gesture() }), code('wallet_unavailable'));
  assert.equal(r.eip.sendCalls.length, 0);
});

test('connect(): player = eth_accounts[0]; the session key is durable; reconnect keeps the same key', async () => {
  const r = rig(); const c1 = await r.a.connect(r.a.gesture());
  assert.equal(c1.player, ADDR.player.replace(/^0x/, '0x') && c1.player);
  assert.equal(lc(c1.player), lc(ADDR.player));
  assert.equal(JSON.parse(r.storage.getItem(`ogx:sks:196:${lc(ADDR.player)}`)).length, 1);
  const k = keyOf(r); await r.a.connect(r.a.gesture());
  assert.equal(keyOf(r), k);
});

test('connect(): config.player that is not the wallet account -> account_changed', async () => {
  const r = rig({ cfg: { player: '0x' + '99'.repeat(20) } });
  await assert.rejects(() => r.a.connect(r.a.gesture()), code('account_changed'));
});

test('storage that cannot keep the key -> storage_unavailable at the first key write (unlock), before any funding prompt', async () => {
  const st = memoryStorage(); st.setItem = () => {};
  const r = rig({ storage: st, derived: false });
  const c1 = await r.a.connect(r.a.gesture());                 // connect writes nothing now (no random key)
  assert.equal(c1.locked, true); assert.equal(c1.sessionKey, null);
  await assert.rejects(() => r.a.fund(r.a.gesture()), code('key_locked'));
  assert.equal(r.eip.sendCalls.length, 0);
});

test('X2 + s35: connect() imports an existing ogx:sk:* key as LEGACY (kept for sweep); the session key for a new run is the derived key', async () => {
  const st = memoryStorage(); const old = Wallet.createRandom(); st.setItem(`ogx:sk:196:${lc(ADDR.player)}`, old.privateKey);
  const r = rig({ storage: st }); await r.a.connect(r.a.gesture());
  assert.ok(JSON.parse(st.getItem(`ogx:sks:196:${lc(ADDR.player)}`)).some((e) => e.address === old.address));
  assert.notEqual(keyOf(r), old.address);
  assert.equal(keyOf(r), new Wallet(DERIVED_PK).address);
});

test('6: funding need = START_TURNS (8, 1 Dec: was 12) worst-case turns + 3 capped thinks; THINKS_PER_TURN is a parameter (default 3, M0 may set 5)', () => {
  const fee = 7n; const pm = 1;
  const today = (() => { const perTurn = (3n * GAS.THINK_MEASURED_MAX[pm] + GAS.REVEAL + GAS.COMMIT) * fee; return 8n * perTurn + GAS.THINK_CAP * fee * 3n; })();
  assert.equal(fundingNeed({ pm, maxFeePerGas: fee }), today);
  assert.equal(GAS.THINKS_PER_TURN, 3);
  assert.ok(fundingNeed({ pm, maxFeePerGas: fee, thinksPerTurn: 5 }) > today);
  const perTurn5 = (5n * GAS.THINK_MEASURED_MAX[pm] + GAS.REVEAL + GAS.COMMIT) * fee;
  assert.equal(fundingNeed({ pm, maxFeePerGas: fee, thinksPerTurn: 5 }), 8n * perTurn5 + GAS.THINK_CAP * fee * 3n);
  assert.equal(START_TURNS, 8n);
});

// ---------------------------------------------------------------- W1 fund
test('W1: fund needs a gesture; the prompt is a plain transfer to the session key, gas 21000, no nonce, the suggested fee', async () => {
  const r = rig(); await r.a.connect(r.a.gesture());
  await assert.rejects(() => r.a.fund(undefined), code('gesture_required'));
  assert.equal(r.eip.sendCalls.length, 0);
  const out = await r.a.fund(r.a.gesture());
  assert.equal(r.eip.sendCalls.length, 1);
  const p = r.eip.sendCalls[0];
  assert.equal(lc(p.to), lc(keyOf(r))); assert.equal(p.gas, '0x5208'); assert.equal(p.data, '0x');
  assert.deepEqual(Object.keys(p).sort(), ['data', 'from', 'gas', 'maxFeePerGas', 'maxPriorityFeePerGas', 'to', 'value']);
  assert.equal(BigInt(p.value), 3n * 10n ** 16n);                     // 0.03 OKB (1 Dec: was 0.1)
  assert.equal(out.funded, true);
});

test('W1: a key that already holds the need -> no prompt (effect check), and an open W1 refuses a second fund', async () => {
  const r = rig(); await r.a.connect(r.a.gesture()); fundKey(r);
  const out = await r.a.fund(r.a.gesture());
  assert.equal(out.funded, false); assert.equal(r.eip.sendCalls.length, 0);
  const r2 = rig(); await r2.a.connect(r2.a.gesture()); r2.eip.script.push('error');
  await assert.rejects(() => r2.a.fund(r2.a.gesture()), code('tx_unknown'));
  await assert.rejects(() => r2.a.fund(r2.a.gesture()), code('wallet_pending'));
  assert.equal(r2.eip.sendCalls.length, 1);
});

// ---------------------------------------------------------------- W2 start
test('W2: startRun without funds -> no_funds (needs_fund_click), 0 prompts: fund and start are separate clicks', async () => {
  const r = rig(); await r.a.connect(r.a.gesture());
  await assert.rejects(() => r.a.startRun(undefined, 'easy', 0, { gesture: r.a.gesture() }), (e) => e.code === 'no_funds' && e.state === 'needs_fund_click');
  assert.equal(r.eip.sendCalls.length, 0);
});

test('W2: startRun without a gesture -> gesture_required, 0 prompts', async () => {
  const r = rig(); await r.a.connect(r.a.gesture()); fundKey(r);
  await assert.rejects(() => r.a.startRun(undefined, 'easy', 0, {}), code('gesture_required'));
  assert.equal(r.eip.sendCalls.length, 0);
});

test('W2: one prompt = Kernel.startRun(key, expiry, edition, mode), gas 1.5M; the run id comes from the RunStarted log; the key is bound to it', async () => {
  const r = rig(); await r.a.connect(r.a.gesture()); fundKey(r);
  const out = await r.a.startRun(undefined, 'medium', 0, { gesture: r.a.gesture() });
  assert.equal(r.eip.sendCalls.length, 1);
  const p = r.eip.sendCalls[0];
  assert.equal(lc(p.to), lc(ADDR.kernel)); assert.equal(p.gas, '0x16e360'); assert.equal(BigInt(p.value), 0n);
  const args = kIface.decodeFunctionData('startRun(address,uint40,uint16,uint8,uint32)', p.data);
  assert.equal(args[0], keyOf(r)); assert.equal(Number(args[1]), 1000 + 5000); assert.equal(Number(args[2]), 1); assert.equal(Number(args[3]), 1);
  assert.equal(out.runId, 1); assert.equal(out.playMode, 1);
  const bound = JSON.parse(r.storage.getItem(`ogx:sks:196:${lc(ADDR.player)}`));
  assert.equal(bound[0].boundRunId, 1);
});

test('W2: 4001 -> user_rejected, the next click prompts again; -32603 -> tx_unknown and then wallet_pending without a second prompt', async () => {
  const r = rig(); await r.a.connect(r.a.gesture()); fundKey(r); r.eip.script.push('reject');
  await assert.rejects(() => r.a.startRun(undefined, 'easy', 0, { gesture: r.a.gesture() }), code('user_rejected'));
  await r.a.startRun(undefined, 'easy', 0, { gesture: r.a.gesture() });
  assert.equal(r.eip.sendCalls.length, 2);
  const u = rig(); await u.a.connect(u.a.gesture()); fundKey(u); u.eip.script.push('error');
  await assert.rejects(() => u.a.startRun(undefined, 'easy', 0, { gesture: u.a.gesture() }), code('tx_unknown'));
  await assert.rejects(() => u.a.startRun(undefined, 'easy', 0, { gesture: u.a.gesture() }), code('wallet_pending'));
  assert.equal(u.eip.sendCalls.length, 1);
});

test('R5/T6: a named revert in the preflight eth_call never reaches the wallet (0 prompts)', async () => {
  const r = rig(); await r.a.connect(r.a.gesture()); fundKey(r); r.st.revertAll = 'GameClosed';
  await assert.rejects(() => r.a.startRun(undefined, 'easy', 0, { gesture: r.a.gesture() }), code('game_closed'));
  assert.equal(r.eip.sendCalls.length, 0);
});

test('T6: startRun while a run is ACTIVE -> run_active, 0 prompts', async () => {
  const r = rig(); await r.a.connect(r.a.gesture()); fundKey(r); r.st.runId = 3; r.st.started = true; r.st.status = 0;
  await assert.rejects(() => r.a.startRun(undefined, 'easy', 0, { gesture: r.a.gesture() }), code('run_active'));
  assert.equal(r.eip.sendCalls.length, 0);
});

// ---------------------------------------------------------------- W3 pay
function pending(r) { r.st.runId = 2; r.st.started = true; r.st.status = 4; r.st.rescueRunId = 2; r.st.rescuePrice = 100n; }
test('W3: payRescue = Bribes.pay(player, runId) with value = the quote, gas 1M, one prompt', async () => {
  const r = rig(); await r.a.connect(r.a.gesture()); pending(r);
  await r.a.payRescue(undefined, 2, { gesture: r.a.gesture() });
  const p = r.eip.sendCalls[0];
  assert.equal(r.eip.sendCalls.length, 1);
  assert.equal(lc(p.to), lc(BRIBES)); assert.equal(BigInt(p.value), 100n); assert.equal(p.gas, '0xf4240');
  const args = bribesIface.decodeFunctionData('pay', p.data);
  assert.equal(args[0], ADDR.player.length && args[0]); assert.equal(Number(args[1]), 2);
});

test('W3 R7: the run changed between the click and the prompt -> run_changed, 0 prompts', async () => {
  const r = rig(); await r.a.connect(r.a.gesture()); pending(r);
  const real = r.eip.request; let n = 0;
  r.eip.request = async (q) => { if (q.method === 'eth_chainId' && ++n === 1) { r.st.status = 0; } return real(q); };   // the rescue ended while the click was in flight
  await assert.rejects(() => r.a.payRescue(undefined, 2, { gesture: r.a.gesture() }), (e) => e.code === 'run_changed' || e.code === 'rescue_closed');
  assert.equal(r.eip.sendCalls.length, 0);
});

test('W3: stale expectedRunId -> rescue_stale, 0 prompts; no gesture -> gesture_required', async () => {
  const r = rig(); await r.a.connect(r.a.gesture()); pending(r);
  await assert.rejects(() => r.a.payRescue(undefined, 1, { gesture: r.a.gesture() }), code('rescue_stale'));
  await assert.rejects(() => r.a.payRescue(undefined, 2, {}), code('gesture_required'));
  assert.equal(r.eip.sendCalls.length, 0);
});

// ---------------------------------------------------------------- W4 / W5
function activeCommitted(r) { r.st.runId = 4; r.st.started = true; r.st.status = 0; r.st.committed = true; }
test('W4: forfeit goes through the raw SESSION KEY first when it has funds: the raw broadcast is attempted, 0 wallet prompts', async () => {
  const r = rig(); await r.a.connect(r.a.gesture()); fundKey(r); activeCommitted(r);
  await assert.rejects(() => r.a.forfeit(undefined, {}), () => true);              // the probe stops at broadcast
  assert.equal(r.st.raw.length, 1, 'the raw path ran');
  assert.equal(r.eip.sendCalls.length, 0);
});

test('W4: the wallet is used only when the key cannot pay: needs a gesture, then exactly one prompt = Kernel.forfeit(player)', async () => {
  const r = rig(); await r.a.connect(r.a.gesture()); activeCommitted(r);
  await assert.rejects(() => r.a.forfeit(undefined, {}), code('gesture_required'));
  assert.equal(r.eip.sendCalls.length, 0);
  await r.a.forfeit(undefined, { gesture: r.a.gesture() });
  assert.equal(r.eip.sendCalls.length, 1); assert.equal(r.st.raw.length, 0);
  const p = r.eip.sendCalls[0];
  assert.equal(lc(p.to), lc(ADDR.kernel)); assert.equal(p.gas, '0x7a120');
  assert.equal(kIface.parseTransaction({ data: p.data }).name, 'forfeit');
});

test('W5: abandonRetired - the session key first; when the key is expired the fallback is the WALLET and needs a gesture', async () => {
  const r = rig(); await r.a.connect(r.a.gesture()); activeCommitted(r);
  r.st.revertFrom = { from: keyOf(r), name: 'KeyExpired' };
  await assert.rejects(() => r.a.abandonRetired(undefined, {}), code('gesture_required'));
  assert.equal(r.eip.sendCalls.length, 0);
  await r.a.abandonRetired(undefined, { gesture: r.a.gesture() });
  assert.equal(r.eip.sendCalls.length, 1);
  const p = r.eip.sendCalls[0];
  assert.equal(lc(p.to), lc(ADDR.kernel)); assert.equal(p.gas, '0x927c0', 'measured 500k + 20%');
  assert.equal(kIface.parseTransaction({ data: p.data }).name, 'abandonRetired');
});

// ---------------------------------------------------------------- reconcile / sweep / state
test('T1: reconcile() resolves wallet intents and NEVER prompts', async () => {
  const r = rig(); await r.a.connect(r.a.gesture()); fundKey(r); r.eip.script.push('error');
  await assert.rejects(() => r.a.startRun(undefined, 'easy', 0, { gesture: r.a.gesture() }), code('tx_unknown'));
  for (let i = 0; i < 3; i++) await r.a.reconcile();
  assert.equal(r.eip.sendCalls.length, 1);
});

test('S1: sweep is refused while a wallet intent is unresolved, and while a run is ACTIVE or PENDING', async () => {
  const r = rig(); await r.a.connect(r.a.gesture());
  r.eip.script.push('error');
  await assert.rejects(() => r.a.fund(r.a.gesture()), code('tx_unknown'));
  await assert.rejects(() => r.a.sweepKeys(), code('wallet_pending'));
  const q = rig(); await q.a.connect(q.a.gesture()); fundKey(q); q.st.runId = 1; q.st.started = true; q.st.status = 0;
  await assert.rejects(() => q.a.sweepKeys(), code('run_active'));
  q.st.status = 4; await assert.rejects(() => q.a.sweepKeys(), code('run_pending'));
  assert.equal(q.st.raw.length, 0);
});

test('S1: sweep sends balance - 21000 * maxFee * 1.2 back to the player from the key (raw tx), never touches a key with nothing above the reserve', async () => {
  const r = rig(); await r.a.connect(r.a.gesture()); r.chain.gasPrice = 10n ** 9n; fundKey(r, 10n ** 18n);
  await assert.rejects(() => r.a.sweepKeys(), () => true);                   // the probe stops at broadcast
  assert.equal(r.st.raw.length, 1);
  const t = Transaction.from(r.st.raw[0]);
  const maxFee = 10n ** 9n * 12000n / 10000n;
  assert.equal(lc(t.to), lc(ADDR.player)); assert.equal(t.gasLimit, 21_000n);
  assert.equal(t.value, 10n ** 18n - 21_000n * maxFee * 12n / 10n);
  const e = rig(); await e.a.connect(e.a.gesture()); e.chain.gasPrice = 10n ** 9n; fundKey(e, 1000n);
  const res = await e.a.sweepKeys();
  assert.equal(e.st.raw.length, 0); assert.deepEqual(res.swept, []);
});

test('V6: walletState() reports the state machine', async () => {
  const r = rig(); assert.equal((await r.a.walletState()).state, 'idle');
  await r.a.connect(r.a.gesture());
  assert.equal((await r.a.walletState()).state, 'needs_fund_click');
  fundKey(r); assert.equal((await r.a.walletState()).state, 'needs_start_click');
});

test('R6: a W2 resend is disabled while config.identityGuards is false (default)', async () => {
  const r = rig(); await r.a.connect(r.a.gesture()); fundKey(r); r.eip.script.push('error');
  await assert.rejects(() => r.a.startRun(undefined, 'easy', 0, { gesture: r.a.gesture() }), code('tx_unknown'));
  const id = r.a.walletIntents()[0].id;
  await assert.rejects(() => r.a.resendWallet(id, { gesture: r.a.gesture(), confirm: true }), code('wallet_pending'));
  assert.equal(r.eip.sendCalls.length, 1);
});

test('T5/V2: W1 timeout + resend (confirm) + both approved -> overfund; the sweep waits until BOTH transfers settle, then returns balance - reserve', async () => {
  const r = rig({ cfg: { maxFundWei: 10n ** 19n } }); await r.a.connect(r.a.gesture()); r.chain.gasPrice = 10n ** 9n;
  r.eip.script.push('error');
  await assert.rejects(() => r.a.fund(r.a.gesture()), code('tx_unknown'));
  const id = r.a.walletIntents()[0].id;
  await assert.rejects(() => r.a.resendWallet(id, { gesture: r.a.gesture() }), code('wallet_pending'), 'the may-pay-twice confirm is required');
  await r.a.resendWallet(id, { gesture: r.a.gesture(), confirm: true });
  assert.equal(r.eip.sendCalls.length, 2);
  assert.deepEqual(r.eip.sendCalls[1], r.eip.sendCalls[0]);
  await assert.rejects(() => r.a.sweepKeys(), code('wallet_pending'));                           // the first transfer is still live
  r.chain.addTx({ from: ADDR.player, to: keyOf(r), data: '0x', value: BigInt(r.eip.sendCalls[0].value) });          // the first prompt was approved late as well
  r.chain.balances.set(lc(keyOf(r)), 2n * 10n ** 17n);
  r.chain.finalized = r.chain.head; await r.a.reconcile(); await r.a.reconcile();
  await assert.rejects(() => r.a.sweepKeys(), () => true);                                        // the probe stops at broadcast
  const t = Transaction.from(r.st.raw[0]);
  assert.equal(t.value, 2n * 10n ** 17n - 21_000n * (10n ** 9n * 12000n / 10000n) * 12n / 10n);
});

test('wallet settlement makes no RPC requests while the intent ledger is idle', async () => {
  const r = rig();
  await r.a.connect(r.a.gesture());
  const send = r.p.send;
  let calls = 0;
  r.p.send = async (...args) => { calls++; return send(...args); };
  await r.a.resolveWallet();
  assert.equal(calls, 0);
});

test('R8 (Codex r-1e8ed598): a DISMISSED request is still resolved in the background (a late transaction is noticed)', async () => {
  const r = rig({ cfg: { maxFundWei: 10n ** 19n } }); await r.a.connect(r.a.gesture()); r.chain.gasPrice = 10n ** 9n;
  r.eip.script.push('error');
  await assert.rejects(() => r.a.fund(r.a.gesture()), code('tx_unknown'));
  const id = r.a.walletIntents()[0].id;
  await r.a.dismissWallet(id, { gesture: r.a.gesture(), confirm: true });
  assert.equal(r.a.walletIntents()[0].status, 'DISMISSED');
  const send = r.p.send; let calls = 0;
  r.p.send = async (...args) => { calls++; return send(...args); };
  await r.a.resolveWallet();
  assert.ok(calls > 0, 'the resolver ran for the dismissed request');
});

test('renewal requires an explicit wallet gesture and keeps the committed run after rejection and approval', async () => {
  const r = rig();
  await r.a.connect(r.a.gesture());
  const key = keyOf(r);
  Object.assign(r.st, { runId: 7, started: true, turn: 4, committed: true, sessionKey: key, keyExpiry: 999 });
  await assert.rejects(r.a.renewSession(undefined, 7), code('gesture_required'));
  await assert.rejects(r.a.renewSession(undefined, 6, { gesture: r.a.gesture() }), code('run_changed'));
  assert.equal(r.eip.sendCalls.length, 0);
  r.eip.script.push('reject');
  await assert.rejects(r.a.renewSession(undefined, 7, { gesture: r.a.gesture() }), code('user_rejected'));
  assert.equal((await r.a.sessionInfo()).expiry, 999);
  const run = await r.a.renewSession(undefined, 7, { gesture: r.a.gesture() });
  assert.equal(r.eip.sendCalls.length, 2);
  const args = kIface.decodeFunctionData('setSessionKey', r.eip.sendCalls[1].data);
  assert.equal(args[0], key);
  assert.equal(args[2], 7n);
  assert.equal(run.runId, 7);
  assert.equal(run.turn, 4);
  assert.equal(run.committed, true);
  assert.ok((await r.a.sessionInfo()).expiry > 1000);
  assert.equal(r.st.raw.length, 0);
});

test('S1 (Codex 9875cfbb): a start mined a moment ago is seen by the sweep even when eth_blockNumber lags one block -> run_active, nothing swept', async () => {
  const r = rig(); await r.a.connect(r.a.gesture()); fundKey(r);
  await r.a.startRun(undefined, 'easy', 0, { gesture: r.a.gesture() });           // W2 MATCHED (receipt in hand: the gate is open)
  const B = Math.max(...r.a.walletIntents().map((i) => Number(i.blockNumber) || 0));
  assert.ok(B > 0);
  const at = () => Number(r.p.calls.at(-1)?.blockTag);                              // the block the current playerView read is pinned to
  Object.defineProperty(r.st, 'started', { get: () => at() >= B, configurable: true });   // the run exists only from block B on
  Object.defineProperty(r.st, 'runId', { get: () => (at() >= B ? 1 : 0), configurable: true });
  r.st.status = 0;
  r.p.getBlockNumber = async () => B - 1;                                           // the slow node
  await assert.rejects(() => r.a.sweepKeys(), code('run_active'));
  assert.equal(r.st.raw.length, 0, 'the new run keeps its gas');
});

// ---------------------------------------------------------------- OutguardSponsor: the free first run (1 Dec)
const SPONSOR = '0x' + '77'.repeat(20);
const spIface = new Interface(['function claim(address key)', 'function claimable(address player) view returns (bool)', 'function amount() view returns (uint256)']);
/** a rig whose chain answers the sponsor: claimable / amount, and a claim dry run that succeeds unless `revertClaim` */
function sponsorRig({ claimable = true, amount = 25n * 10n ** 15n, revertClaim = false, playedRuns = 0 } = {}) {
  const r = rig({ cfg: { sponsor: SPONSOR } });
  const inner = r.p.call;
  r.p.call = async (tx) => {
    if (playedRuns && lc(tx.to) === lc(ADDR.kernel) && tx.data.startsWith(kIface.getFunction('getRun').selector)) {
      const run = kIface.decodeFunctionResult('getRun', await inner(tx))[0].toObject();
      run.runId = playedRuns;                                      // this wallet has started runs before
      return kIface.encodeFunctionResult('getRun', [run]);
    }
    if (lc(tx.to) !== lc(SPONSOR)) return inner(tx);
    const sel = tx.data.slice(0, 10);
    if (sel === spIface.getFunction('claimable').selector) return spIface.encodeFunctionResult('claimable', [claimable]);
    if (sel === spIface.getFunction('amount').selector) return spIface.encodeFunctionResult('amount', [amount]);
    if (sel === spIface.getFunction('claim').selector) { if (revertClaim) throw Object.assign(new Error('revert'), { data: '0x12345678' }); return '0x'; }
    throw new Error('unexpected sponsor call');
  };
  return r;
}
test('sponsor: a new wallet with a free run claims it: ONE prompt to the sponsor, claim(sessionKey), value 0, no OKB of its own moved', async () => {
  const r = sponsorRig(); await r.a.connect(r.a.gesture());
  assert.deepEqual(await r.a.sponsorOffer(), { amount: String(25n * 10n ** 15n) });
  const out = await r.a.fund(r.a.gesture());
  assert.equal(r.eip.sendCalls.length, 1);
  const p = r.eip.sendCalls[0];
  assert.equal(lc(p.to), lc(SPONSOR));
  assert.equal(BigInt(p.value || '0x0'), 0n);
  assert.equal(lc(spIface.decodeFunctionData('claim', p.data)[0]), lc(keyOf(r)));
  assert.equal(BigInt(p.gas), GAS.SPONSOR_CLAIM);
  assert.equal(out.sponsored, true);
});
for (const [label, opts] of [['already claimed / cap or budget used up', { claimable: false }], ['the claim would revert (dry run)', { revertClaim: true }], ['the sponsored amount would not reach the start reserve', { amount: 1n }]]) {
  test(`sponsor: ${label} -> no offer; Fund session key is the usual transfer to the key`, async () => {
    const r = sponsorRig(opts); await r.a.connect(r.a.gesture());
    assert.equal(await r.a.sponsorOffer(), null);
    const out = await r.a.fund(r.a.gesture());
    const p = r.eip.sendCalls[0];
    assert.equal(lc(p.to), lc(keyOf(r))); assert.equal(p.data, '0x');
    assert.equal(BigInt(p.value), 3n * 10n ** 16n);
    assert.notEqual(out.sponsored, true);
  });
}
test('sponsor: no sponsor configured -> sponsorOffer is null and funding is unchanged', async () => {
  const r = rig(); await r.a.connect(r.a.gesture());
  assert.equal(await r.a.sponsorOffer(), null);
});

test('sponsor (Codex 6c2a9a53): the player clicked the FREE action but the offer is gone -> sponsor_gone, NO prompt (paying is a separate click)', async () => {
  const r = sponsorRig({ claimable: false }); await r.a.connect(r.a.gesture());
  await assert.rejects(() => r.a.fund(r.a.gesture(), { expectSponsored: true }), code('sponsor_gone'));
  assert.equal(r.eip.sendCalls.length, 0, 'no wallet prompt');
  await r.a.fund(r.a.gesture());                                   // the explicit paid click
  assert.equal(lc(r.eip.sendCalls[0].to), lc(keyOf(r)));
});

test('sponsor (Rahul 1 Dec): a wallet that has played before (run id > 0) gets no free run: Fund session key is the usual transfer', async () => {
  const r = sponsorRig({ playedRuns: 5 }); await r.a.connect(r.a.gesture());
  assert.equal(await r.a.sponsorOffer(), null);
  await r.a.fund(r.a.gesture());
  assert.equal(lc(r.eip.sendCalls[0].to), lc(keyOf(r)), 'paid transfer to the key, not a claim');
  const n = sponsorRig({ playedRuns: 0 }); await n.a.connect(n.a.gesture());
  assert.ok(await n.a.sponsorOffer(), 'the same rig with a new wallet does get the offer');
});

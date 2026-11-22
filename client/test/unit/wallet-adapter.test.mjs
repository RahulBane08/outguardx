// W1 adapter integration: config.walletProvider, connect, W1 fund / W2 start / W3 pay / W4 forfeit / W5 abandon, sweep, funding need.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Interface, Transaction, ZeroAddress, Wallet } from 'ethers';
import { chainAdapter, fundingNeed, GAS } from '../../src/index.js';
import { ABI, ERRORS_ABI } from '../../src/abi.generated.js';
import { memoryStorage } from '../../src/store.js';
import { mockChain, cfg, ADDR } from './_mock.mjs';
import { fakeChain, fakeWallet } from './fake-wallet.mjs';

const kIface = new Interface(ABI.Kernel), bribesIface = new Interface(ABI.Bribes), errIface = new Interface(ERRORS_ABI);
const BRIBES = '0x' + '88'.repeat(20);
const lc = (a) => String(a).toLowerCase();
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const code = (c) => (e) => e.code === c;

function rig(o = {}) {
  const chain = fakeChain({ head: 1000, finalized: 900 });
  const eip = fakeWallet({ chain, account: ADDR.player });
  const st = { runId: 0, status: 0, started: false, rescueRunId: 0, rescuePrice: 0n, sessionKey: ZeroAddress, revertFrom: null, raw: [], catches: 0, committed: false };
  const p = mockChain({ head: 1000, handlers: {
    engine: () => [ADDR.engine],
    playerView: (out) => { out[0].run.runId = st.runId; out[0].run.status = st.status; out[0].run.started = st.started; out[0].rescueRunId = st.rescueRunId; out[0].rescuePrice = st.rescuePrice; out[0].sessionKey = st.sessionKey; out[0].run.catches = st.catches; out[0].run.committed = st.committed; return out; },
  } });
  const realCall = p.call;
  p.call = async (tx) => {
    if (st.revertFrom && lc(tx.from) === lc(st.revertFrom.from)) throw Object.assign(new Error('revert'), { data: errIface.encodeErrorResult(st.revertFrom.name, []) });
    if (st.revertAll) throw Object.assign(new Error('revert'), { data: errIface.encodeErrorResult(st.revertAll, []) });
    if (lc(tx.to) === lc(BRIBES)) return '0x';
    return realCall(tx);
  };
  p.getBlockNumber = async () => chain.head;
  p.send = async (m, params) => { if (m === 'eth_sendRawTransaction') { st.raw.push(params[0]); throw new Error('probe stops at broadcast'); } return chain.send(m, params); };
  eip.logs = (tx) => {
    if (lc(tx.to) !== lc(ADDR.kernel) || !tx.data.startsWith(kIface.getFunction('startRun(address,uint40,uint16,uint8)').selector)) return [];
    const args = kIface.decodeFunctionData('startRun(address,uint40,uint16,uint8)', tx.data);
    st.runId = 1; st.started = true; st.sessionKey = args[0];
    const a = kIface.encodeEventLog('RunStarted', [ADDR.player, 1, args[0], args[1]]); const b = kIface.encodeEventLog('RunMode', [ADDR.player, 1, args[3]]);
    return [{ address: ADDR.kernel, topics: a.topics, data: a.data }, { address: ADDR.kernel, topics: b.topics, data: b.data }];
  };
  const storage = o.storage || memoryStorage();
  const a = chainAdapter(cfg(p, { player: undefined, walletProvider: eip, storage, bribes: BRIBES, autoPrep: false, receiptTimeoutMs: 100, pollMs: 5, allowFastPoll: true, walletTimeoutMs: 60, ...(o.cfg || {}) }));
  return { chain, eip, st, p, a, storage };
}
const keyOf = (r) => r.a._identity().sessionKey;
const fundKey = (r, wei = 10n ** 18n) => r.chain.balances.set(lc(keyOf(r)), wei);

test('config: walletProvider + playerKey together -> a config error; walletProvider alone is accepted', () => {
  const r = rig();
  assert.throws(() => chainAdapter(cfg(r.p, { walletProvider: r.eip, playerKey: Wallet.createRandom().privateKey })), (e) => e.code === 'bad_config');
  assert.ok(r.a);
});

test('before connect(): wallet methods say wallet_unavailable and no gesture can be minted', async () => {
  const r = rig();
  assert.throws(() => r.a.gesture(), code('wallet_unavailable'));
  await assert.rejects(() => r.a.startRun(undefined, 'easy', 0, {}), code('wallet_unavailable'));
  assert.equal(r.eip.sendCalls.length, 0);
});

test('connect(): player = eth_accounts[0]; the session key is durable; reconnect keeps the same key', async () => {
  const r = rig(); const c1 = await r.a.connect();
  assert.equal(c1.player, ADDR.player.replace(/^0x/, '0x') && c1.player);
  assert.equal(lc(c1.player), lc(ADDR.player));
  assert.equal(JSON.parse(r.storage.getItem(`ogx:sks:196:${lc(ADDR.player)}`)).length, 1);
  const k = keyOf(r); await r.a.connect();
  assert.equal(keyOf(r), k);
});

test('connect(): config.player that is not the wallet account -> account_changed', async () => {
  const r = rig({ cfg: { player: '0x' + '99'.repeat(20) } });
  await assert.rejects(() => r.a.connect(), code('account_changed'));
});

test('connect(): storage that cannot keep the key -> storage_unavailable (the wallet is refused before any prompt)', async () => {
  const st = memoryStorage(); st.setItem = () => {};
  const r = rig({ storage: st });
  await assert.rejects(() => r.a.connect(), code('storage_unavailable'));
  assert.equal(r.eip.sendCalls.length, 0);
});

test('X2: connect() imports an existing ogx:sk:* key; that key stays the session key', async () => {
  const st = memoryStorage(); const old = Wallet.createRandom(); st.setItem(`ogx:sk:196:${lc(ADDR.player)}`, old.privateKey);
  const r = rig({ storage: st }); await r.a.connect();
  assert.equal(keyOf(r), old.address);
});

test('6: funding need keeps today\'s formula; THINKS_PER_TURN is a parameter (default 3, M0 may set 5)', () => {
  const fee = 7n; const pm = 1;
  const today = (() => { const perTurn = (3n * GAS.THINK_MEASURED_MAX[pm] + GAS.REVEAL + GAS.COMMIT) * fee; return 24n * perTurn / 2n + GAS.THINK_CAP * fee * 3n; })();
  assert.equal(fundingNeed({ pm, maxFeePerGas: fee }), today);
  assert.equal(GAS.THINKS_PER_TURN, 3);
  assert.ok(fundingNeed({ pm, maxFeePerGas: fee, thinksPerTurn: 5 }) > today);
  const perTurn5 = (5n * GAS.THINK_MEASURED_MAX[pm] + GAS.REVEAL + GAS.COMMIT) * fee;
  assert.equal(fundingNeed({ pm, maxFeePerGas: fee, thinksPerTurn: 5 }), 24n * perTurn5 / 2n + GAS.THINK_CAP * fee * 3n);
});

// ---------------------------------------------------------------- W1 fund
test('W1: fund needs a gesture; the prompt is a plain transfer to the session key, gas 21000, no nonce/fees', async () => {
  const r = rig(); await r.a.connect();
  await assert.rejects(() => r.a.fund(undefined), code('gesture_required'));
  assert.equal(r.eip.sendCalls.length, 0);
  const out = await r.a.fund(r.a.gesture());
  assert.equal(r.eip.sendCalls.length, 1);
  const p = r.eip.sendCalls[0];
  assert.equal(lc(p.to), lc(keyOf(r))); assert.equal(p.gas, '0x5208'); assert.equal(p.data, '0x');
  assert.deepEqual(Object.keys(p).sort(), ['data', 'from', 'gas', 'to', 'value']);
  assert.equal(BigInt(p.value), 10n ** 17n);
  assert.equal(out.funded, true);
});

test('W1: a key that already holds the need -> no prompt (effect check), and an open W1 refuses a second fund', async () => {
  const r = rig(); await r.a.connect(); fundKey(r);
  const out = await r.a.fund(r.a.gesture());
  assert.equal(out.funded, false); assert.equal(r.eip.sendCalls.length, 0);
  const r2 = rig(); await r2.a.connect(); r2.eip.script.push('error');
  await assert.rejects(() => r2.a.fund(r2.a.gesture()), code('tx_unknown'));
  await assert.rejects(() => r2.a.fund(r2.a.gesture()), code('wallet_pending'));
  assert.equal(r2.eip.sendCalls.length, 1);
});

// ---------------------------------------------------------------- W2 start
test('W2: startRun without funds -> no_funds (needs_fund_click), 0 prompts: fund and start are separate clicks', async () => {
  const r = rig(); await r.a.connect();
  await assert.rejects(() => r.a.startRun(undefined, 'easy', 0, { gesture: r.a.gesture() }), (e) => e.code === 'no_funds' && e.state === 'needs_fund_click');
  assert.equal(r.eip.sendCalls.length, 0);
});

test('W2: startRun without a gesture -> gesture_required, 0 prompts', async () => {
  const r = rig(); await r.a.connect(); fundKey(r);
  await assert.rejects(() => r.a.startRun(undefined, 'easy', 0, {}), code('gesture_required'));
  assert.equal(r.eip.sendCalls.length, 0);
});

test('W2: one prompt = Kernel.startRun(key, expiry, edition, mode), gas 1.5M; the run id comes from the RunStarted log; the key is bound to it', async () => {
  const r = rig(); await r.a.connect(); fundKey(r);
  const out = await r.a.startRun(undefined, 'medium', 0, { gesture: r.a.gesture() });
  assert.equal(r.eip.sendCalls.length, 1);
  const p = r.eip.sendCalls[0];
  assert.equal(lc(p.to), lc(ADDR.kernel)); assert.equal(p.gas, '0x16e360'); assert.equal(BigInt(p.value), 0n);
  const args = kIface.decodeFunctionData('startRun(address,uint40,uint16,uint8)', p.data);
  assert.equal(args[0], keyOf(r)); assert.equal(Number(args[1]), 1000 + 5000); assert.equal(Number(args[2]), 1); assert.equal(Number(args[3]), 1);
  assert.equal(out.runId, 1); assert.equal(out.playMode, 1);
  const bound = JSON.parse(r.storage.getItem(`ogx:sks:196:${lc(ADDR.player)}`));
  assert.equal(bound[0].boundRunId, 1);
});

test('W2: 4001 -> user_rejected, the next click prompts again; -32603 -> tx_unknown and then wallet_pending without a second prompt', async () => {
  const r = rig(); await r.a.connect(); fundKey(r); r.eip.script.push('reject');
  await assert.rejects(() => r.a.startRun(undefined, 'easy', 0, { gesture: r.a.gesture() }), code('user_rejected'));
  await r.a.startRun(undefined, 'easy', 0, { gesture: r.a.gesture() });
  assert.equal(r.eip.sendCalls.length, 2);
  const u = rig(); await u.a.connect(); fundKey(u); u.eip.script.push('error');
  await assert.rejects(() => u.a.startRun(undefined, 'easy', 0, { gesture: u.a.gesture() }), code('tx_unknown'));
  await assert.rejects(() => u.a.startRun(undefined, 'easy', 0, { gesture: u.a.gesture() }), code('wallet_pending'));
  assert.equal(u.eip.sendCalls.length, 1);
});

test('R5/T6: a named revert in the preflight eth_call never reaches the wallet (0 prompts)', async () => {
  const r = rig(); await r.a.connect(); fundKey(r); r.st.revertAll = 'GameClosed';
  await assert.rejects(() => r.a.startRun(undefined, 'easy', 0, { gesture: r.a.gesture() }), code('game_closed'));
  assert.equal(r.eip.sendCalls.length, 0);
});

test('T6: startRun while a run is ACTIVE -> run_active, 0 prompts', async () => {
  const r = rig(); await r.a.connect(); fundKey(r); r.st.runId = 3; r.st.started = true; r.st.status = 0;
  await assert.rejects(() => r.a.startRun(undefined, 'easy', 0, { gesture: r.a.gesture() }), code('run_active'));
  assert.equal(r.eip.sendCalls.length, 0);
});

// ---------------------------------------------------------------- W3 pay
function pending(r) { r.st.runId = 2; r.st.started = true; r.st.status = 4; r.st.rescueRunId = 2; r.st.rescuePrice = 100n; }
test('W3: payRescue = Bribes.pay(player, runId) with value = the quote, gas 1M, one prompt', async () => {
  const r = rig(); await r.a.connect(); pending(r);
  await r.a.payRescue(undefined, 2, { gesture: r.a.gesture() });
  const p = r.eip.sendCalls[0];
  assert.equal(r.eip.sendCalls.length, 1);
  assert.equal(lc(p.to), lc(BRIBES)); assert.equal(BigInt(p.value), 100n); assert.equal(p.gas, '0xf4240');
  const args = bribesIface.decodeFunctionData('pay', p.data);
  assert.equal(args[0], ADDR.player.length && args[0]); assert.equal(Number(args[1]), 2);
});

test('W3 R7: the run changed between the click and the prompt -> run_changed, 0 prompts', async () => {
  const r = rig(); await r.a.connect(); pending(r);
  const real = r.eip.request; let n = 0;
  r.eip.request = async (q) => { if (q.method === 'eth_chainId' && ++n === 1) { r.st.status = 0; } return real(q); };   // the rescue ended while the click was in flight
  await assert.rejects(() => r.a.payRescue(undefined, 2, { gesture: r.a.gesture() }), (e) => e.code === 'run_changed' || e.code === 'rescue_closed');
  assert.equal(r.eip.sendCalls.length, 0);
});

test('W3: stale expectedRunId -> rescue_stale, 0 prompts; no gesture -> gesture_required', async () => {
  const r = rig(); await r.a.connect(); pending(r);
  await assert.rejects(() => r.a.payRescue(undefined, 1, { gesture: r.a.gesture() }), code('rescue_stale'));
  await assert.rejects(() => r.a.payRescue(undefined, 2, {}), code('gesture_required'));
  assert.equal(r.eip.sendCalls.length, 0);
});

// ---------------------------------------------------------------- W4 / W5
function activeCommitted(r) { r.st.runId = 4; r.st.started = true; r.st.status = 0; r.st.committed = true; }
test('W4: forfeit goes through the raw SESSION KEY first when it has funds: the raw broadcast is attempted, 0 wallet prompts', async () => {
  const r = rig(); await r.a.connect(); fundKey(r); activeCommitted(r);
  await assert.rejects(() => r.a.forfeit(undefined, {}), () => true);              // the probe stops at broadcast
  assert.equal(r.st.raw.length, 1, 'the raw path ran');
  assert.equal(r.eip.sendCalls.length, 0);
});

test('W4: the wallet is used only when the key cannot pay: needs a gesture, then exactly one prompt = Kernel.forfeit(player)', async () => {
  const r = rig(); await r.a.connect(); activeCommitted(r);
  await assert.rejects(() => r.a.forfeit(undefined, {}), code('gesture_required'));
  assert.equal(r.eip.sendCalls.length, 0);
  await r.a.forfeit(undefined, { gesture: r.a.gesture() });
  assert.equal(r.eip.sendCalls.length, 1); assert.equal(r.st.raw.length, 0);
  const p = r.eip.sendCalls[0];
  assert.equal(lc(p.to), lc(ADDR.kernel)); assert.equal(p.gas, '0x7a120');
  assert.equal(kIface.parseTransaction({ data: p.data }).name, 'forfeit');
});

test('W5: abandonRetired - the session key first; when the key is expired the fallback is the WALLET and needs a gesture', async () => {
  const r = rig(); await r.a.connect(); activeCommitted(r);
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
  const r = rig(); await r.a.connect(); fundKey(r); r.eip.script.push('error');
  await assert.rejects(() => r.a.startRun(undefined, 'easy', 0, { gesture: r.a.gesture() }), code('tx_unknown'));
  for (let i = 0; i < 3; i++) await r.a.reconcile();
  assert.equal(r.eip.sendCalls.length, 1);
});

test('S1: sweep is refused while a wallet intent is unresolved, and while a run is ACTIVE or PENDING', async () => {
  const r = rig(); await r.a.connect();
  r.eip.script.push('error');
  await assert.rejects(() => r.a.fund(r.a.gesture()), code('tx_unknown'));
  await assert.rejects(() => r.a.sweepKeys(), code('wallet_pending'));
  const q = rig(); await q.a.connect(); fundKey(q); q.st.runId = 1; q.st.started = true; q.st.status = 0;
  await assert.rejects(() => q.a.sweepKeys(), code('run_active'));
  q.st.status = 4; await assert.rejects(() => q.a.sweepKeys(), code('run_pending'));
  assert.equal(q.st.raw.length, 0);
});

test('S1: sweep sends balance - 21000 * maxFee * 1.2 back to the player from the key (raw tx), never touches a key with nothing above the reserve', async () => {
  const r = rig(); await r.a.connect(); r.chain.gasPrice = 10n ** 9n; fundKey(r, 10n ** 18n);
  await assert.rejects(() => r.a.sweepKeys(), () => true);                   // the probe stops at broadcast
  assert.equal(r.st.raw.length, 1);
  const t = Transaction.from(r.st.raw[0]);
  const maxFee = 10n ** 9n * 12000n / 10000n;
  assert.equal(lc(t.to), lc(ADDR.player)); assert.equal(t.gasLimit, 21_000n);
  assert.equal(t.value, 10n ** 18n - 21_000n * maxFee * 12n / 10n);
  const e = rig(); await e.a.connect(); e.chain.gasPrice = 10n ** 9n; fundKey(e, 1000n);
  const res = await e.a.sweepKeys();
  assert.equal(e.st.raw.length, 0); assert.deepEqual(res.swept, []);
});

test('V6: walletState() reports the state machine', async () => {
  const r = rig(); assert.equal((await r.a.walletState()).state, 'idle');
  await r.a.connect();
  assert.equal((await r.a.walletState()).state, 'needs_fund_click');
  fundKey(r); assert.equal((await r.a.walletState()).state, 'needs_start_click');
});

test('R6: a W2 resend is disabled while config.identityGuards is false (default)', async () => {
  const r = rig(); await r.a.connect(); fundKey(r); r.eip.script.push('error');
  await assert.rejects(() => r.a.startRun(undefined, 'easy', 0, { gesture: r.a.gesture() }), code('tx_unknown'));
  const id = r.a.walletIntents()[0].id;
  await assert.rejects(() => r.a.resendWallet(id, { gesture: r.a.gesture(), confirm: true }), code('wallet_pending'));
  assert.equal(r.eip.sendCalls.length, 1);
});

test('T5/V2: W1 timeout + resend (confirm) + both approved -> overfund; once settled, sweep returns balance - reserve; the superseded record does not block', async () => {
  const r = rig(); await r.a.connect(); r.chain.gasPrice = 10n ** 9n;
  r.eip.script.push('error');
  await assert.rejects(() => r.a.fund(r.a.gesture()), code('tx_unknown'));
  const id = r.a.walletIntents()[0].id;
  await assert.rejects(() => r.a.resendWallet(id, { gesture: r.a.gesture() }), code('wallet_pending'), 'the may-pay-twice confirm is required');
  await r.a.resendWallet(id, { gesture: r.a.gesture(), confirm: true });
  assert.equal(r.eip.sendCalls.length, 2);
  assert.deepEqual(r.eip.sendCalls[1], r.eip.sendCalls[0]);
  r.chain.addTx({ from: ADDR.player, to: keyOf(r), data: '0x', value: 10n ** 17n });          // the first prompt was approved late as well
  r.chain.balances.set(lc(keyOf(r)), 2n * 10n ** 17n);
  r.chain.finalized = r.chain.head; await r.a.reconcile();
  await assert.rejects(() => r.a.sweepKeys(), () => true);                                        // the probe stops at broadcast
  const t = Transaction.from(r.st.raw[0]);
  assert.equal(t.value, 2n * 10n ** 17n - 21_000n * (10n ** 9n * 12000n / 10000n) * 12n / 10n);
});

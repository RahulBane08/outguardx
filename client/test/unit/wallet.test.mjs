// W1 wallet.js: intent ledger, gate, gestures, generation, hash verification, resolution, finality. Fake EIP-1193 wallet + fake chain.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createWallet } from '../../src/wallet.js';
import { TxManager } from '../../src/tx.js';
import { memoryStorage } from '../../src/store.js';
import { GameError } from '../../src/errors.js';
import { fakeChain, fakeWallet } from './fake-wallet.mjs';

const PLAYER = '0x' + '55'.repeat(20), OTHER = '0x' + '66'.repeat(20), KERNEL = '0x' + '11'.repeat(20), KEY = '0x' + '77'.repeat(20);
const E = (code, msg) => new GameError(code, msg || code);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function setup(o = {}) {
  const chain = o.chain || fakeChain({ head: 100, finalized: 50 });
  const eip = o.eip || fakeWallet({ chain, account: PLAYER });
  const storage = o.storage || memoryStorage();
  const bgCalls = []; const fgCalls = [];
  const fg = { send: (m, p) => { fgCalls.push(m); return chain.send(m, p); } };
  const bg = { send: (m, p) => { bgCalls.push([m, p]); return chain.send(m, p); } };
  const tx = new TxManager({ provider: chain, chainId: 196, kernel: KERNEL, storage, owner: o.owner || 'tab-a', locks: o.locks ?? null, browser: false, singleProcess: true });
  const state = { runId: 0, status: 0, started: false, rescueRunId: 0, balance: 0n, need: 10n };
  const readRun = o.readRun || (async () => ({ run: { runId: state.runId, status: state.status, started: state.started }, rescueRunId: state.rescueRunId }));
  const fundState = async () => ({ balance: state.balance, need: state.need });
  const w = createWallet({ eip1193: eip, provider: fg, bg, storage, tx, chainId: 196, kernel: KERNEL, player: PLAYER, E, receiptTimeoutMs: o.receiptTimeoutMs ?? 120, pollMs: 5,
    walletTimeoutMs: o.walletTimeoutMs ?? 60, readRun, fundState, identityGuards: !!o.identityGuards, guardsForTests: !!o.identityGuards, now: o.now, gestureTtlMs: o.gestureTtlMs, lookupsPerPass: o.lookupsPerPass });
  w.markConnected();
  const w1 = (extra = {}) => ({ kind: 'W1', to: KEY, data: '0x', value: 5n, gas: 21_000n, gesture: w.gesture(), ...extra });
  return { chain, eip, storage, w, tx, bgCalls, fgCalls, state, w1, mk: (extra) => createWallet({ eip1193: eip, provider: fg, bg, storage, tx, chainId: 196, kernel: KERNEL, player: PLAYER, E, receiptTimeoutMs: 120, pollMs: 5, walletTimeoutMs: 60, readRun, fundState, ...extra }) };
}
const found = (st) => ['MATCHED', 'MINED'].includes(st);   // a match inside finalized history settles in the same pass
const code = (c) => (e) => e.code === c;

// ---------------------------------------------------------------- T1 gestures
test('T1: no gesture -> gesture_required, 0 prompts', async () => {
  const t = setup();
  await assert.rejects(() => t.w.send({ ...t.w1(), gesture: undefined }), code('gesture_required'));
  await assert.rejects(() => t.w.send({ ...t.w1(), gesture: 'g-made-up' }), code('gesture_required'));
  assert.equal(t.eip.sendCalls.length, 0);
});

test('T1: a gesture is single-use (second use refused, even after the first succeeded)', async () => {
  const t = setup();
  const g = t.w.gesture();
  await t.w.send(t.w1({ gesture: g }));
  assert.equal(t.eip.sendCalls.length, 1);
  await assert.rejects(() => t.w.send(t.w1({ gesture: g })), code('gesture_required'));
  assert.equal(t.eip.sendCalls.length, 1);
});

test('T1: a gesture older than gestureTtlMs is refused', async () => {
  let clock = 1000; const t = setup({ now: () => clock, gestureTtlMs: 500 });
  const g = t.w.gesture(); clock += 501;
  await assert.rejects(() => t.w.send(t.w1({ gesture: g })), code('gesture_required'));
  assert.equal(t.eip.sendCalls.length, 0);
});

test('T1/X6: chainChanged away and back (196 -> 137 -> 196) still invalidates a gesture minted before (counter, not value)', async () => {
  const t = setup(); const g = t.w.gesture();
  t.eip.emit('chainChanged', '0x89'); t.eip.emit('chainChanged', '0xc4');
  await assert.rejects(() => t.w.send(t.w1({ gesture: g })), code('wallet_stale'));
  assert.equal(t.eip.sendCalls.length, 0);
  await t.w.send(t.w1());                                    // a fresh gesture minted after is fine
  assert.equal(t.eip.sendCalls.length, 1);
});

test('X6: accountsChanged away and back invalidates a gesture; the adapter is STALE (account_changed) until reconnect', async () => {
  const t = setup(); const g = t.w.gesture();
  t.eip.emit('accountsChanged', [OTHER]); t.eip.emit('accountsChanged', [PLAYER]);
  await assert.rejects(() => t.w.send(t.w1({ gesture: g })), code('wallet_stale'));
  t.eip.emit('accountsChanged', [OTHER]);
  await assert.rejects(() => t.w.send(t.w1()), code('account_changed'));
  assert.equal(t.eip.sendCalls.length, 0);
});

test('X6: chainChanged DURING the preflight (checks) -> wallet_stale, 0 prompts, nothing written', async () => {
  const t = setup();
  await assert.rejects(() => t.w.send(t.w1({ checks: async () => { t.eip.emit('chainChanged', '0xc4'); } })), code('wallet_stale'));
  assert.equal(t.eip.sendCalls.length, 0);
  assert.equal(t.w.intents().length, 0);
});

test('X6: a generation change between the durable write and the prompt -> REJECTED (nothing sent), 0 prompts', async () => {
  const t = setup(); let n = 0; const real = t.eip.request;
  t.eip.request = async (r) => { if (r.method === 'eth_accounts' && ++n === 2) t.eip.emit('chainChanged', '0xc4'); return real(r); };   // 2nd eth_accounts = the last look
  await assert.rejects(() => t.w.send(t.w1()), code('wallet_stale'));
  assert.equal(t.eip.sendCalls.length, 0);
  assert.equal(t.w.intents()[0].status, 'REJECTED');
});

// ---------------------------------------------------------------- T2 answers
test('T2: 4001 -> REJECTED, the next click prompts again', async () => {
  const t = setup(); t.eip.script.push('reject');
  const r = await t.w.send(t.w1());
  assert.equal(r.status, 'REJECTED');
  const r2 = await t.w.send(t.w1());
  assert.equal(t.eip.sendCalls.length, 2);
  assert.equal(r2.status, 'MATCHED');
});

test('T2: 4100 (unauthorized) -> REJECTED as well', async () => {
  const t = setup(); t.eip.script.push('unauthorized');
  assert.equal((await t.w.send(t.w1())).status, 'REJECTED');
});

test('T2: -32603 -> UNKNOWN, the next click is refused wallet_pending, still 1 prompt', async () => {
  const t = setup(); t.eip.script.push('error');
  assert.equal((await t.w.send(t.w1())).status, 'UNKNOWN');
  await assert.rejects(() => t.w.send(t.w1()), code('wallet_pending'));
  assert.equal(t.eip.sendCalls.length, 1);
});

test('T2: a wallet that never answers -> UNKNOWN after walletTimeoutMs; a LATE approval updates only its own intent (SENT, then resolved MATCHED)', async () => {
  const t = setup(); t.eip.script.push('never');
  const r = await t.w.send(t.w1());
  assert.equal(r.status, 'UNKNOWN'); assert.equal(r.intent.note, 'wallet_timeout');
  await assert.rejects(() => t.w.send(t.w1()), code('wallet_pending'));
  t.eip.held[0].approve(); await sleep(10);
  assert.equal(t.w.intents()[0].status, 'SENT');
  await t.w.resolve();
  assert.equal(t.w.intents()[0].status, 'MATCHED');
  assert.equal(t.eip.sendCalls.length, 1);
});

test('R5: params are exactly from/to/data/value/gas + the suggested EIP-1559 fee - no nonce', async () => {
  const t = setup(); await t.w.send(t.w1({ value: 255n, gas: 21_000n }));
  const p = t.eip.sendCalls[0];
  assert.deepEqual(Object.keys(p).sort(), ['data', 'from', 'gas', 'maxFeePerGas', 'maxPriorityFeePerGas', 'to', 'value']);
  assert.equal(p.from, PLAYER); assert.equal(p.value, '0xff'); assert.equal(p.gas, '0x5208');
});

// ---------------------------------------------------------------- R3b: a wallet that does not know X Layer (4902) -> add it on the same switch click
const ADD = { chainName: 'X Layer Mainnet', nativeCurrency: { name: 'OKB', symbol: 'OKB', decimals: 18 }, rpcUrls: ['https://rpc.xlayer.tech'], blockExplorerUrls: ['https://www.oklink.com/x-layer'] };
test('R3b: unknown chain (4902) -> wallet_addEthereumChain with the X Layer params + chainId 0xc4, the wallet ends on 196, then a send works', async () => {
  const t = setup(); t.eip.chainId = 1; t.eip.known = new Set([1]);
  const w = t.mk({ addChain: ADD }); w.markConnected();
  await w.switchChain(w.gesture());
  assert.equal(t.eip.chainId, 196);
  assert.deepEqual(t.eip.addCalls, [{ ...ADD, chainId: '0xc4' }]);
  await w.send({ ...t.w1(), gesture: w.gesture() });
  assert.equal(t.eip.sendCalls.length, 1);
});
test('R3b: the mobile shape (-32603 with data.originalError.code 4902) also adds the chain', async () => {
  const t = setup(); t.eip.chainId = 1; t.eip.known = new Set([1]); t.eip.nested4902 = true;
  const w = t.mk({ addChain: ADD }); w.markConnected();
  await w.switchChain(w.gesture());
  assert.equal(t.eip.addCalls.length, 1); assert.equal(t.eip.chainId, 196);
});
test('R3b: a wallet that adds without switching gets one more switch request; it ends on 196', async () => {
  const t = setup(); t.eip.chainId = 1; t.eip.known = new Set([1]); t.eip.addWithoutSwitch = true;
  const w = t.mk({ addChain: ADD }); w.markConnected();
  await w.switchChain(w.gesture());
  assert.equal(t.eip.chainId, 196);
  assert.equal(t.eip.requests.filter((m) => m === 'wallet_switchEthereumChain').length, 2);
});
test('R3b: add refused -> user_rejected, still on chain 1; no addChain configured -> wrong_chain and NO add request', async () => {
  const t = setup(); t.eip.chainId = 1; t.eip.known = new Set([1]); t.eip.refuseAdd = true;
  const w = t.mk({ addChain: ADD }); w.markConnected();
  await assert.rejects(() => w.switchChain(w.gesture()), code('user_rejected'));
  assert.equal(t.eip.chainId, 1);
  const t2 = setup(); t2.eip.chainId = 1; t2.eip.known = new Set([1]);
  await assert.rejects(() => t2.w.switchChain(t2.w.gesture()), code('wrong_chain'));
  assert.ok(!t2.eip.requests.includes('wallet_addEthereumChain'));
});
test('R3b: another switch error (not 4902) -> wrong_chain, no add request', async () => {
  const t = setup(); t.eip.chainId = 1;
  const real = t.eip.request; t.eip.request = async (r) => { if (r.method === 'wallet_switchEthereumChain') { t.eip.requests.push(r.method); throw Object.assign(new Error('boom'), { code: -32603 }); } return real(r); };
  const w = t.mk({ addChain: ADD }); w.markConnected();
  await assert.rejects(() => w.switchChain(w.gesture()), code('wrong_chain'));
  assert.ok(!t.eip.requests.includes('wallet_addEthereumChain'));
});

// ---------------------------------------------------------------- R3 / R4
test('R3: wallet on chain 1 -> wrong_chain (needs_switch_click), 0 prompts, and send() never switches by itself', async () => {
  const t = setup(); t.eip.chainId = 1;
  await assert.rejects(() => t.w.send(t.w1()), (e) => e.code === 'wrong_chain' && e.state === 'needs_switch_click');
  assert.equal(t.eip.sendCalls.length, 0);
  assert.ok(!t.eip.requests.includes('wallet_switchEthereumChain'));
});

test('R3: the switch is its own click (gesture); refused switch -> user_rejected; then the send works', async () => {
  const t = setup(); t.eip.chainId = 1; t.eip.refuseSwitch = true;
  await assert.rejects(() => t.w.switchChain(t.w.gesture()), code('user_rejected'));
  await assert.rejects(() => t.w.switchChain(undefined), code('gesture_required'));
  t.eip.refuseSwitch = false;
  await t.w.switchChain(t.w.gesture());
  assert.equal(t.eip.chainId, 196);
  await t.w.send(t.w1());                                     // fresh gesture (the chainChanged bumped the generation)
  assert.equal(t.eip.sendCalls.length, 1);
});

test('R4: the wallet account is not the player -> account_changed, 0 prompts', async () => {
  const t = setup(); t.eip.accounts = [OTHER];
  await assert.rejects(() => t.w.send(t.w1()), code('account_changed'));
  assert.equal(t.eip.sendCalls.length, 0);
});

// ---------------------------------------------------------------- V3 durability
test('V3: the intent record cannot be written -> storage_unavailable, 0 prompts', async () => {
  const st = memoryStorage(); const real = st.setItem; st.setItem = (k, v) => { if (k.startsWith('ogx:wi:')) throw new Error('quota'); real(k, v); };
  const t = setup({ storage: st });
  await assert.rejects(() => t.w.send(t.w1()), code('storage_unavailable'));
  assert.equal(t.eip.sendCalls.length, 0);
});

test('V3: the write is accepted but does not stick (read-back differs) -> storage_unavailable, 0 prompts', async () => {
  const st = memoryStorage(); const real = st.setItem; st.setItem = (k, v) => { if (!k.startsWith('ogx:wi:')) real(k, v); };
  const t = setup({ storage: st });
  await assert.rejects(() => t.w.send(t.w1()), code('storage_unavailable'));
  assert.equal(t.eip.sendCalls.length, 0);
});

// ---------------------------------------------------------------- gate / lock
test('V4/X3: two clicks at once -> ONE prompt, the second is refused wallet_pending (gate checked and written under the lock)', async () => {
  const t = setup(); t.eip.script.push({ delay: 30 });
  const a = t.w.send(t.w1()); const b = t.w.send(t.w1());
  const [ra, rb] = await Promise.allSettled([a, b]);
  assert.equal(t.eip.sendCalls.length, 1);
  assert.equal(ra.status, 'fulfilled');
  assert.equal(rb.status, 'rejected'); assert.equal(rb.reason.code, 'wallet_pending');
});

test('unlockOnReceipt: two clicks at once still give ONE prompt; the queued click is refused once the first has its receipt; a NEW click then goes', async () => {
  const t = setup(); const w = t.mk({ unlockOnReceipt: true }); w.markConnected();
  t.eip.script.push({ delay: 30 });
  const g1 = w.gesture(), g2 = w.gesture();                   // both clicks happen before the first request has its receipt
  const [ra, rb] = await Promise.allSettled([w.send({ ...t.w1(), gesture: g1 }), w.send({ ...t.w1(), gesture: g2 })]);
  assert.equal(t.eip.sendCalls.length, 1, 'one prompt');
  assert.equal(ra.status, 'fulfilled'); assert.equal(ra.value.status, 'MATCHED');
  assert.equal(rb.status, 'rejected'); assert.equal(rb.reason.code, 'wallet_pending');
  await new Promise((r) => setTimeout(r, 5));                 // a later, separate click
  const rc = await w.send({ ...t.w1(), gesture: w.gesture() });
  assert.equal(rc.status, 'MATCHED'); assert.equal(t.eip.sendCalls.length, 2);
});
test('resend (Codex 261b85ef): the same UNKNOWN W1 cannot be sent again twice: one extra prompt, the second resend is refused (both rules)', async () => {
  for (const unlockOnReceipt of [true, false]) {
    const t = setup(); const w = t.mk({ unlockOnReceipt }); w.markConnected();
    t.eip.script.push('dropReply');
    const first = await w.send({ ...t.w1(), gesture: w.gesture() });
    assert.equal(first.status, 'UNKNOWN');
    const prompts = t.eip.sendCalls.length;
    const [a, b] = await Promise.allSettled([
      w.resend(first.intent.id, { gesture: w.gesture(), confirm: true }),
      w.resend(first.intent.id, { gesture: w.gesture(), confirm: true }),
    ]);
    assert.equal(t.eip.sendCalls.length, prompts + 1, 'one resend prompt (unlockOnReceipt ' + unlockOnReceipt + ')');
    assert.equal(a.status, 'fulfilled');
    assert.equal(b.status, 'rejected'); assert.equal(b.reason.code, 'wallet_pending');
  }
});
test('X3: the gate uses the SAME Web Lock name as the raw signer: ogx:<chain>:<player lowercase>', async () => {
  const names = [];
  const locks = { request: (name, opts, cb) => { names.push(name); return cb({ name }); } };
  const t = setup({ locks }); await t.w.send(t.w1());
  assert.deepEqual([...new Set(names)], [`ogx:196:${PLAYER.toLowerCase()}`]);
  assert.equal(names[0], `ogx:196:${PLAYER.toLowerCase()}`);
});

test('T8: two tabs - the second tab wallet request while the first prompt is open -> busy_tab, 1 prompt', async () => {
  const st = memoryStorage(); const chain = fakeChain({ head: 100, finalized: 50 }); const eip = fakeWallet({ chain, account: PLAYER });
  const a = setup({ storage: st, chain, eip, owner: 'tab-a', walletTimeoutMs: 400 }); const b = setup({ storage: st, chain, eip, owner: 'tab-b' });
  eip.script.push('never');
  const first = a.w.send(a.w1()); await sleep(20);
  await assert.rejects(() => b.w.send(b.w1()), code('busy_tab'));
  assert.equal(eip.sendCalls.length, 1);
  await first;                                                // times out -> UNKNOWN
});

// ---------------------------------------------------------------- V5 returned hash
test('V5: the wallet returns a hash that is never broadcast -> UNKNOWN (hash_not_found) after receiptTimeoutMs', async () => {
  const t = setup(); t.eip.script.push('noBroadcast');
  const r = await t.w.send(t.w1());
  assert.equal(r.status, 'UNKNOWN'); assert.equal(r.intent.note, 'hash_not_found');
  assert.equal(r.intent.hash, '0x' + 'cd'.repeat(32));
});

test('V5: the wallet returns the hash of a DIFFERENT tx -> WRONG_TX (wrong_tx), the gate stays closed', async () => {
  const t = setup(); t.eip.script.push('wrongTx');
  const r = await t.w.send(t.w1());
  assert.equal(r.status, 'WRONG_TX'); assert.equal(r.state, 'wrong_tx');
  await assert.rejects(() => t.w.send(t.w1()), code('wallet_pending'));
});

test('V5: a returned hash that is not 32 bytes -> WRONG_TX', async () => {
  const t = setup(); t.eip.script.push({ hash: '0x1234' });
  assert.equal((await t.w.send(t.w1())).status, 'WRONG_TX');
});

test('V5: a hash another intent already owns -> WRONG_TX (one attribution per hash)', async () => {
  const t = setup(); const first = await t.w.send(t.w1());
  t.eip.script.push({ hash: first.intent.hash });
  await t.w.resolve();
  const r = await t.w.send(t.w1({ kind: 'W2' }));
  assert.equal(r.status, 'WRONG_TX'); assert.equal(r.intent.note, 'hash_already_attributed');
});

// ---------------------------------------------------------------- X5 finality
test('X5: a mined tx is MATCHED, and only SETTLES (MINED) once its block is finalized', async () => {
  const t = setup(); const r = await t.w.send(t.w1());
  assert.equal(r.status, 'MATCHED'); assert.ok(r.intent.blockNumber > t.chain.finalized);
  await t.w.resolve();
  assert.equal(t.w.intents()[0].status, 'MATCHED', 'block 101 is above finalized 50');
  t.chain.finalized = 101;
  await t.w.resolve();
  assert.equal(t.w.intents()[0].status, 'MINED');
});

test('X5/safe (1 Dec): the DEFAULT settlement tag is `safe`: a tx at or below safe settles MINED and the gate opens while `finalized` still trails', async () => {
  const t = setup(); t.chain.safe = 50; const r = await t.w.send(t.w1());
  assert.equal(r.status, 'MATCHED');
  await t.w.resolve();
  assert.equal(t.w.intents()[0].status, 'MATCHED', 'block 101 is above safe 50');
  t.chain.safe = 101;                                         // finalized stays 50, as on X Layer (finalized ~1,560 blocks behind, safe ~92)
  await t.w.resolve();
  assert.equal(t.w.intents()[0].status, 'MINED');
  await t.w.send(t.w1());                                     // same kind again: no wallet_pending any more
  assert.equal(t.eip.sendCalls.length, 2);
});
test('walkPerPass: a 100-block settlement walk finishes in ONE pass at 128 reads, not at the default 32', async () => {
  const t = setup(); const w = t.mk({ walkPerPass: 128 }); w.markConnected();
  await w.send({ ...t.w1(), gesture: w.gesture() });          // mined at ~101
  t.chain.head = 200; t.chain.safe = 200;
  await w.resolve();
  assert.equal(w.intents()[0].status, 'MINED');
  const t2 = setup(); await t2.w.send(t2.w1()); t2.chain.head = 200; t2.chain.safe = 200;
  await t2.w.resolve();
  assert.equal(t2.w.intents()[0].status, 'MATCHED', 'default 32 reads: still walking after one pass');
});
test('anchorGap (1 Dec): an hours-old tx settles in ONE pass with a near anchor; a saved head-anchored walk restarts near the tx', async () => {
  // 5,000 blocks since the tx: at 128 reads a head-anchored walk needs ~40 passes
  const t = setup(); const w = t.mk({ walkPerPass: 128, anchorGap: 8 }); w.markConnected();
  await w.send({ ...t.w1(), gesture: w.gesture() });          // mined at ~101
  t.chain.head = 5100; t.chain.safe = 5100;
  await w.resolve();
  assert.equal(w.intents()[0].status, 'MINED', 'near anchor: one pass');
  // the control: no anchorGap -> still walking after one pass (the inputs discriminate)
  const t2 = setup(); const w2 = t2.mk({ walkPerPass: 128 }); w2.markConnected();
  await w2.send({ ...t2.w1(), gesture: w2.gesture() });
  t2.chain.head = 5100; t2.chain.safe = 5100;
  await w2.resolve();
  assert.equal(w2.intents()[0].status, 'MATCHED', 'head anchor: still walking');
  assert.ok(w2.intents()[0].walk.height > 4000, 'walk saved far above the tx: ' + w2.intents()[0].walk.height);
  // the same browser storage after the upgrade: the saved far walk is dropped and re-anchored near the tx
  const w3 = t2.mk({ walkPerPass: 128, anchorGap: 8 }); w3.markConnected();
  await w3.resolve();
  assert.equal(w3.intents()[0].status, 'MINED', 'old saved walk restarted near the tx');
});
test('anchorGap: a negative or fractional gap is refused at construction; a malformed block answer skips the pass without throwing', async () => {
  const t = setup();
  assert.throws(() => t.mk({ anchorGap: -1 }), /anchorGap/);
  assert.throws(() => t.mk({ anchorGap: 1.5 }), /anchorGap/);
  const w = t.mk({ walkPerPass: 128, anchorGap: 8 }); w.markConnected();
  await w.send({ ...t.w1(), gesture: w.gesture() });
  t.chain.head = 5100; t.chain.safe = 5100;
  const orig = t.chain.send; let drop = true; let dropped = 0;
  t.chain.send = async (m, p = []) => {
    const r = await orig(m, p);
    // a numbered block read (not a tag) comes back without its `number`
    if (drop && m === 'eth_getBlockByNumber' && r && /^0x/.test(p[0])) { dropped++; return { ...r, number: undefined }; }
    return r;
  };
  await w.resolve();                                          // must not throw
  assert.ok(dropped > 0, 'the malformed answer was served');
  assert.equal(w.intents()[0].status, 'MATCHED');
  drop = false; await w.resolve();
  assert.equal(w.intents()[0].status, 'MINED');
});
test('anchorGap: a reorged tx block is still caught with a near anchor: never MINED, the match is forgotten', async () => {
  const t = setup(); const w = t.mk({ walkPerPass: 128, anchorGap: 8 }); w.markConnected();
  const r = await w.send({ ...t.w1(), gesture: w.gesture() });
  t.chain.head = 5100; t.chain.safe = 5100;
  t.chain.reorg(r.intent.blockNumber, []);                    // our tx is gone from its block, which is below safe
  await w.resolve();
  assert.notEqual(w.intents()[0].status, 'MINED');
  assert.equal(w.intents()[0].note, 'reorged', 'status ' + w.intents()[0].status);
});
test('unlockOnReceipt (1 Dec): a matched, not-yet-safe request no longer blocks the same kind or the gate; the default still blocks both', async () => {
  const t = setup(); t.chain.safe = 50;
  const w = t.mk({ unlockOnReceipt: true }); w.markConnected();
  const r = await w.send({ ...t.w1(), gesture: w.gesture() });
  assert.equal(r.status, 'MATCHED'); assert.ok(r.intent.blockNumber > 50, 'above safe: not settled');
  let ran = false; await w.withGate(async () => { ran = true; });
  assert.ok(ran, 'gate open on the receipt');
  await new Promise((res) => setTimeout(res, 5));             // a later, separate click (a click in the same ms as the receipt counts as queued)
  const r2 = await w.send({ ...t.w1(), gesture: w.gesture() });
  assert.equal(r2.status, 'MATCHED', 'second W1 went to the wallet');
  // the control: the same steps with the default -> both refused
  const t2 = setup(); t2.chain.safe = 50; await t2.w.send(t2.w1());
  await assert.rejects(() => t2.w.withGate(async () => {}), code('wallet_pending'));
  await assert.rejects(() => t2.w.send(t2.w1()), code('wallet_pending'));
});
test('unlockOnReceipt: a matched tx that vanishes (reorg) goes back to UNKNOWN and blocks again', async () => {
  const t = setup(); t.chain.safe = 50;
  const w = t.mk({ unlockOnReceipt: true, walkPerPass: 128, anchorGap: 8 }); w.markConnected();
  const r = await w.send({ ...t.w1(), gesture: w.gesture() });
  t.chain.reorg(r.intent.blockNumber, []); t.chain.head = 300; t.chain.safe = 300;
  await w.resolve();
  assert.equal(w.intents()[0].status, 'UNKNOWN');
  await assert.rejects(() => w.withGate(async () => {}), code('wallet_pending'));
  await assert.rejects(() => w.send({ ...t.w1(), gesture: w.gesture() }), code('wallet_pending'));
});
test('X5/safe: a node that returns no safe block (null) settles nothing; the intent stays MATCHED and keeps the gate', async () => {
  const t = setup(); t.chain.safe = null;
  await t.w.send(t.w1());                                     // mined at ~101
  t.chain.finalized = 110; t.chain.head = 110;                // a short walk: finalized alone WOULD settle it in one pass
  for (let i = 0; i < 3; i++) await t.w.resolve();
  assert.equal(t.w.intents()[0].status, 'MATCHED', 'finalized alone must not settle under settleTag safe');
  await assert.rejects(() => t.w.send(t.w1()), code('wallet_pending'));
});
test('X5/safe: the nonce-search cursor stays anchored to FINALIZED: no anchor above the finalized block is saved', async () => {
  const t = setup(); t.chain.finalized = 40;
  t.eip.script.push('dropReply');                              // the wallet never answers with a hash: the intent must be FOUND by nonce search
  await t.w.send(t.w1());                                     // mined at ~101
  t.chain.head = 200; t.chain.safe = 150;                     // the tx is below safe, above finalized
  for (let i = 0; i < 4; i++) await t.w.resolve();
  assert.ok(['MATCHED', 'MINED'].includes(t.w.intents()[0].status), 'found by nonce search: ' + t.w.intents()[0].status);
  const cur = JSON.parse(t.storage.getItem('ogx:wi:196:' + PLAYER.toLowerCase())).cursor;
  assert.ok(cur && (cur.anchorNumber === null || cur.anchorNumber <= 40), 'cursor anchor ' + JSON.stringify(cur));   // a safe-anchored cursor would sit at ~101-150
});
test('X5/safe: settleTag "finalized" keeps the old rule: safe past the block is not enough', async () => {
  const t = setup(); t.chain.safe = 50;
  const w = t.mk({ settleTag: 'finalized' }); w.markConnected();
  await w.send({ ...t.w1(), gesture: w.gesture() });
  t.chain.safe = 101; await w.resolve();
  assert.equal(w.intents()[0].status, 'MATCHED', 'finalized is still 50');
  t.chain.finalized = 101; await w.resolve();
  assert.equal(w.intents()[0].status, 'MINED');
});

test('X5: a reverted tx settles as REVERTED at finality', async () => {
  const t = setup(); t.eip.script.push('approveRevert');
  const r = await t.w.send(t.w1());
  assert.equal(r.intent.ok, false);
  t.chain.finalized = 200; t.chain.head = 200; for (let i = 0; i < 5; i++) await t.w.resolve();   // ~100 blocks of ancestry = several 32-read passes
  assert.equal(t.w.intents()[0].status, 'REVERTED');
});

test('R2/V6: an unfinal MATCHED blocks only a request of the SAME kind; another kind may go', async () => {
  const t = setup(); await t.w.send(t.w1());
  await assert.rejects(() => t.w.send(t.w1()), code('wallet_pending'));
  const r = await t.w.send(t.w1({ kind: 'W2', to: KERNEL, data: '0x01' }));
  assert.equal(r.status, 'MATCHED');
});

test('X5: reorg between match and finality -> the match is forgotten (UNKNOWN, hash cleared), the gate stays, and a rescan finds nothing', async () => {
  const t = setup(); await t.w.send(t.w1());
  const b = t.w.intents()[0].blockNumber;
  t.chain.reorg(b, []); t.chain.finalized = b;                // our tx is gone from the canonical block, which is now final
  await t.w.resolve();
  const i = t.w.intents()[0];
  assert.equal(i.status, 'UNKNOWN'); assert.equal(i.hash, null); assert.equal(i.note, 'reorged');
  await assert.rejects(() => t.w.send(t.w1()), code('wallet_pending'));
});

// ---------------------------------------------------------------- resolution without a hash
test('T1: reload / reconcile / resolve NEVER prompt: 0 eth_sendTransaction across many passes, a PROMPTING record becomes UNKNOWN on reload', async () => {
  const t = setup(); t.eip.script.push('never');
  const first = t.w.send(t.w1()); await sleep(10);
  const w2 = t.mk();                                                // "reload": a new instance over the same storage (its lock waits for the open prompt)
  t.eip.held[0].approve();                                          // nobody is waiting any more in the new page; the old instance gets the hash
  await first;
  for (let i = 0; i < 3; i++) await w2.resolve();
  assert.equal(t.eip.sendCalls.length, 1);
  const r = t.mk(); r.markConnected();
  for (let i = 0; i < 3; i++) await r.resolve();
  assert.equal(t.eip.sendCalls.length, 1);
});

test('T3: PROMPTING on reload, tx later mined -> found by the nonce search (MATCHED); a tx mined with OTHER data at that nonce is not matched', async () => {
  const t = setup(); t.eip.script.push('dropReply');                 // mined, but the answer never comes
  const r = await t.w.send(t.w1());
  assert.equal(r.status, 'UNKNOWN'); assert.equal(r.intent.hash, undefined);
  await t.w.resolve();
  const i = t.w.intents()[0];
  assert.equal(i.status, 'MATCHED'); assert.equal(i.n0, 0);
  // other data at that nonce
  const t2 = setup(); t2.eip.script.push('never'); const p = t2.w.send(t2.w1()); await p;
  t2.chain.addTx({ from: PLAYER, to: KEY, data: '0xbeef', value: 5n });
  await t2.w.resolve();
  assert.equal(t2.w.intents()[0].status, 'UNKNOWN');
});

test('T7: the search looks at <= 8 nonces per pass and resumes on the next pass', async () => {
  const t = setup({ walletTimeoutMs: 40 }); t.eip.script.push('never');
  await t.w.send(t.w1());
  t.chain.finalized = 100;
  for (let k = 0; k < 10; k++) t.chain.addTx({ from: PLAYER, to: OTHER, data: '0x', value: 1n });      // 10 foreign txs first
  t.chain.addTx({ from: PLAYER, to: KEY, data: '0x', value: 5n });                                     // ours is the 11th nonce
  t.chain.finalized = t.chain.head;
  t.bgCalls.length = 0;
  await t.w.resolve();
  const full1 = t.bgCalls.filter(([m, p]) => m === 'eth_getBlockByNumber' && p[1] === true).length;
  assert.ok(full1 <= 8, 'block fetches in pass 1: ' + full1);
  assert.equal(t.w.intents()[0].status, 'UNKNOWN');
  await t.w.resolve();
  assert.ok(found(t.w.intents()[0].status), t.w.intents()[0].status);
});

test('V5: a tx more than 128 blocks deep is found by the nonce search with a logarithmic number of count reads', async () => {
  const chain = fakeChain({ head: 100, finalized: 90 }); const t = setup({ chain }); t.eip.script.push('dropReply');
  await t.w.send(t.w1());
  chain.head = 50_000; chain.finalized = 49_990;
  t.bgCalls.length = 0;
  await t.w.resolve();
  assert.ok(found(t.w.intents()[0].status));
  const counts = t.bgCalls.filter(([m]) => m === 'eth_getTransactionCount').length;
  assert.ok(counts < 40, 'count reads ' + counts);
});

test('V5: one attribution per hash - two identical intents (a resend) match two different txs, never the same one twice', async () => {
  const t = setup({ identityGuards: true }); t.eip.script.push('dropReply', 'dropReply');
  const first = await t.w.send(t.w1());
  const second = await t.w.resend(first.intent.id, { gesture: t.w.gesture(), confirm: true });
  assert.equal(second.intent.supersedes, first.intent.id);
  t.chain.finalized = t.chain.head;
  await t.w.resolve();
  const [a, b] = t.w.intents();
  assert.ok(found(a.status) && found(b.status), a.status + b.status);
  assert.notEqual(a.hash, b.hash);
});

test('V5: the search cursor ROLLS BACK when its finalized anchor changes hash (history under it was rewritten)', async () => {
  const chain = fakeChain({ head: 100, finalized: 90 }); const t = setup({ chain }); t.eip.script.push('never');
  await t.w.send(t.w1());                                            // n0 = 0, UNKNOWN
  chain.addTx({ from: PLAYER, to: OTHER, data: '0x', value: 1n, block: 95 });   // nonce 0 = foreign, inside finalized history
  chain.finalized = 100;
  await t.w.resolve();                                               // cursor passes nonce 0, anchored at finalized 100
  assert.equal(t.w.intents()[0].status, 'UNKNOWN');
  chain.reorg(95, [{ from: PLAYER, to: KEY, data: '0x', value: 5n }]);       // history rewritten: our tx is nonce 0 now
  await t.w.resolve();
  assert.ok(found(t.w.intents()[0].status), t.w.intents()[0].status);
});

// ---------------------------------------------------------------- X7 consumed / R6 resend
test('X7: with identityGuards an UNKNOWN W2 whose slot was consumed at the finalized block stops blocking (CONSUMED); without them it keeps blocking', async () => {
  for (const guards of [true, false]) {
    const t = setup({ identityGuards: guards, readRun: async () => ({ run: { runId: 1, status: 0 }, rescueRunId: 0 }) });
    t.eip.script.push('error');
    await t.w.send({ ...t.w1({ kind: 'W2', to: KERNEL, data: '0x01', extra: { prevRunId: 0 } }) });
    await t.w.resolve();
    const st = t.w.intents()[0].status;
    assert.equal(st, guards ? 'CONSUMED' : 'UNKNOWN');
    if (guards) await t.w.send(t.w1({ kind: 'W2', to: KERNEL, data: '0x01' })); else await assert.rejects(() => t.w.send(t.w1({ kind: 'W2', to: KERNEL, data: '0x01' })), code('wallet_pending'));
  }
});

test('R6: resend of a W2/W3 is disabled without identityGuards; W1 resend needs the confirm; the resend keeps the ORIGINAL identity', async () => {
  const t = setup(); t.eip.script.push('error', 'error');
  const w2 = await t.w.send(t.w1({ kind: 'W2', to: KERNEL, data: '0x0102', extra: { prevRunId: 3 } }));
  await assert.rejects(() => t.w.resend(w2.intent.id, { gesture: t.w.gesture(), confirm: true }), code('wallet_pending'));
  assert.equal(t.eip.sendCalls.length, 1);
  const t1 = setup(); t1.eip.script.push('error');
  const f = await t1.w.send(t1.w1({ value: 7n }));
  await assert.rejects(() => t1.w.resend(f.intent.id, { gesture: t1.w.gesture() }), code('wallet_pending'));
  const again = await t1.w.resend(f.intent.id, { gesture: t1.w.gesture(), confirm: true });
  assert.equal(t1.eip.sendCalls.length, 2);
  assert.deepEqual(t1.eip.sendCalls[1], t1.eip.sendCalls[0]);
  assert.equal(again.intent.value, '7');
  assert.equal(t1.w.intents()[0].superseded, true);
});

// ---------------------------------------------------------------- X8 lanes + V6 states
test('X8: resolution reads go through the BACKGROUND provider only; a click goes through the foreground one', async () => {
  const t = setup(); await t.w.send(t.w1());
  assert.ok(t.fgCalls.includes('eth_getTransactionByHash'));
  t.fgCalls.length = 0; t.bgCalls.length = 0;
  await t.w.resolve();
  assert.equal(t.fgCalls.length, 0, 'resolve must not use the foreground lane');
  assert.ok(t.bgCalls.length > 0);
});

test('V6: flow state: idle -> needs_fund_click -> wallet_pending -> funded -> needs_start_click -> started; rejected / unknown / needs_switch_click', async () => {
  const t = setup(); t.state.balance = 0n;
  assert.equal((await t.w.flowState()).state, 'needs_fund_click');
  t.eip.script.push('reject'); await t.w.send(t.w1());
  assert.equal((await t.w.flowState()).state, 'rejected');
  t.eip.script.push('never'); const p = t.w.send(t.w1()); await sleep(10);
  assert.equal((await t.w.flowState()).state, 'wallet_pending'); await p;
  assert.equal((await t.w.flowState()).state, 'unknown');
  t.state.balance = 10n;                                              // the effect is on chain: the unknown W1 no longer blocks the game
  assert.equal((await t.w.flowState()).state, 'needs_start_click');
  t.state.started = true; t.state.status = 0; t.state.runId = 1;
  assert.equal((await t.w.flowState()).state, 'started');
  t.eip.chainId = 1; assert.equal((await t.w.flowState()).state, 'needs_switch_click');
});

test('V6: a W1 that was mined and nothing after it -> funded', async () => {
  const t = setup(); t.state.balance = 0n; await t.w.send(t.w1()); t.state.balance = 10n;
  assert.equal((await t.w.flowState()).state, 'funded');
});

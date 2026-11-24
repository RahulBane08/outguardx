// C6d (Codex r56): the run must be re-checked at the SIGNING boundary (after the fee RPCs), the retry must stay scoped to the receipt's run,
// and an other-run result must not carry rescue.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Interface, Wallet } from 'ethers';
import { chainAdapter } from '../../src/index.js';
import { ABI } from '../../src/abi.generated.js';
import { memoryStorage, TxLedger } from '../../src/store.js';
import { mockChain, cfg, ADDR } from './_mock.mjs';

const kIface = new Interface(ABI.Kernel);
// st.switched flips the LIVE run from 1 to 2; the first two views are the reveal's pre/post reads (run 1).
function setup({ offer = false, onGasPrice, failSend = true } = {}) {
  const BLOCK = 1000, storage = memoryStorage(), sk = Wallet.createRandom();
  const st = { switched: false, views: 0, runChecks: 0, sends: 0, gasPrice: 0 };
  const p = mockChain({ head: BLOCK + 1, handlers: { engine: () => [ADDR.engine], playerView: (out) => {
    st.views++;
    const live = st.views >= 3;                                 // views 1-2 = the reveal's pre/post reads (run 1, status 2)
    out[0].run.runId = live && st.switched ? 2 : 1; out[0].run.status = live ? 0 : 2; return out;
  }, getRun: (out) => {
    st.runChecks++;
    out[0].runId = st.switched ? 2 : 1; return out;
  } } });
  const log = kIface.encodeEventLog('TurnResolved', [ADDR.player, 1, 0, 0, 2, 2, 0, 0, 123n]);
  const logs = [{ address: ADDR.kernel, topics: log.topics, data: log.data }];
  if (offer) { const o = kIface.encodeEventLog('RescueOffered', [ADDR.player, 1, 0, 1]); logs.unshift({ address: ADDR.kernel, topics: o.topics, data: o.data }); }
  p.getTransactionReceipt = async () => ({ blockNumber: BLOCK, status: 1, gasUsed: 1n, logs });
  const send = p.send;
  p.send = async (m, ...args) => {
    if (m === 'eth_gasPrice') { st.gasPrice++; if (onGasPrice) onGasPrice(st); return '0x1'; }
    if (m === 'eth_getBalance') return '0xffffffffffffffff';
    if (m === 'eth_getTransactionCount') return '0x0';
    if (m === 'eth_sendRawTransaction') { st.sends++; throw Error('probe stops at broadcast'); }
    return send(m, ...args);
  };
  const a = chainAdapter(cfg(p, { unlimitedProvider: true, storage, sessionKeyPk: sk.privateKey, autoPrep: true }));
  const salt = '0x' + '5a'.repeat(32);
  new TxLedger(storage, 196, ADDR.kernel, sk.address).upsert({ seq: 1, nonce: 0, key: `reveal|${salt}`, kind: 'reveal', state: 'mined', hash: '0x' + 'ab'.repeat(32), hashes: [], receipt: { status: 1, blockNumber: BLOCK, gasUsed: '1' } });
  return { a, salt, st };
}

test('C6d M1: the run switches during eth_gasPrice (after the per-guard read) -> NOTHING is signed or sent', async () => {
  const { a, salt, st } = setup({ onGasPrice: (s) => { s.switched = true; } });
  const out = await a.reveal(ADDR.player, 'H', salt);
  assert.equal(st.sends, 0, 'the stale think must not reach broadcast');
  assert.equal(st.runChecks, 2, 'both identity checks use the Kernel getter');
  assert.equal(st.views, 5, 'the per-guard identity checks do not read the full Lens view');
  assert.equal(out.prep.ok, false); assert.equal(out.prep.reason, 'run_changed');
});

test('C6d M2: a retry after the run switched stays scoped to the receipt run -> 0 further sends', async () => {
  const { a, salt, st } = setup();                    // run stays 1 during prep: the first think is sent, broadcast fails -> retry offered
  const out = await a.reveal(ADDR.player, 'H', salt);
  assert.equal(st.sends, 1); assert.equal(typeof out.prep.retry, 'function');
  st.switched = true;                                  // a later startRun
  const r = await out.prep.retry();
  assert.equal(st.sends, 1, 'retry must not sign for the other run');
  assert.equal(r.ok, false); assert.equal(r.reason, 'run_changed');
});

test('C6d L1: offer + run switch during prep -> the other-run result carries NO rescue key', async () => {
  const { a, salt } = setup({ offer: true, onGasPrice: (s) => { s.switched = true; } });
  const out = await a.reveal(ADDR.player, 'H', salt);
  assert.ok(!('rescue' in out), 'rescue must be absent');
  assert.equal(out.prep.reason, 'run_changed');
});

test('C6d: normal same-run path unchanged (one think signed and broadcast, run 1)', async () => {
  const { a, salt, st } = setup();
  const out = await a.reveal(ADDR.player, 'H', salt);
  assert.equal(st.sends, 1); assert.notEqual(out.prep.reason, 'run_changed'); assert.equal(out.run.runId, 1);
});

// C6c (Codex r55): replaying a mined reveal of run N after run N+1 started must not prep (sign / broadcast) for run N+1.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Interface, Wallet } from 'ethers';
import { chainAdapter } from '../../src/index.js';
import { ABI } from '../../src/abi.generated.js';
import { memoryStorage, TxLedger } from '../../src/store.js';
import { mockChain, cfg, ADDR } from './_mock.mjs';
import { UNAVAILABLE } from '../../src/decode.js';

const kIface = new Interface(ABI.Kernel);
// views: 1 = pre (block-1), 2 = post (block), 3.. = live reads. liveRun(n) -> {runId,status} for the n-th read (n >= 3).
function setup(liveRun) {
  const BLOCK = 1000, storage = memoryStorage(), sk = Wallet.createRandom();
  let views = 0, reads = 0, gasPrice = 0, sends = 0;
  const p = mockChain({ head: BLOCK + 1, handlers: { engine: () => [ADDR.engine], playerView: (out) => {
    views++; reads++;
    const l = reads >= 3 ? liveRun(reads) : { runId: 1, status: 2 };
    out[0].run.runId = l.runId; out[0].run.status = l.status; return out;
  }, getRun: (out) => {
    const l = liveRun(++reads);
    out[0].runId = l.runId; out[0].status = l.status; return out;
  } } });
  const log = kIface.encodeEventLog('TurnResolved', [ADDR.player, 1, 0, 0, 2, 2, 0, 0, 123n]);
  p.getTransactionReceipt = async () => ({ blockNumber: BLOCK, status: 1, gasUsed: 1n, logs: [{ address: ADDR.kernel, topics: log.topics, data: log.data }] });
  const send = p.send;
  p.send = async (m, ...args) => {
    if (m === 'eth_gasPrice') { gasPrice++; return '0x1'; }
    if (m === 'eth_getBalance') return '0xffffffffffffffff';
    if (m === 'eth_getTransactionCount') return '0x0';
    if (m === 'eth_sendRawTransaction') { sends++; throw Error('probe stops at broadcast'); }
    return send(m, ...args);
  };
  const a = chainAdapter(cfg(p, { unlimitedProvider: true, storage, sessionKeyPk: sk.privateKey, autoPrep: true }));
  const salt = '0x' + '5a'.repeat(32);
  new TxLedger(storage, 196, ADDR.kernel, sk.address).upsert({ seq: 1, nonce: 0, key: `reveal|${salt}`, kind: 'reveal', state: 'mined', hash: '0x' + 'ab'.repeat(32), hashes: [], receipt: { status: 1, blockNumber: BLOCK, gasUsed: '1' } });
  return { a, salt, counts: () => ({ gasPrice, sends, views }) };
}

test('C6c: replay of run 1 reveal while run 2 is live (r55 probe 2) -> nothing signed, run/briefing UNAVAILABLE', async () => {
  const { a, salt, counts } = setup(() => ({ runId: 2, status: 0 }));
  const out = await a.reveal(ADDR.player, 'H', salt);
  assert.equal(out.event.status, 'caught');                       // the receipt facts stay exact
  assert.equal(out.run, UNAVAILABLE); assert.equal(out.briefing, UNAVAILABLE);
  assert.ok(out.unavailable.includes('run') && out.unavailable.includes('briefing'));
  assert.equal(out.rescue, undefined);
  assert.equal(counts().sends, 0); assert.equal(counts().gasPrice, 0);
  assert.equal(out.prep, undefined); assert.equal(counts().views, 3, 'pre + post + ONE live read: prep never started');   // discriminates check 1 from the in-prep check
});

test('C6c: the run changes DURING prep (after the first read) -> typed run_changed, no think is signed, final run UNAVAILABLE', async () => {
  // reads: 3 tail, 4 ensureReady top, 5+ run 2 appears
  const { a, salt, counts } = setup((n) => (n >= 5 ? { runId: 2, status: 0 } : { runId: 1, status: 0 }));
  const out = await a.reveal(ADDR.player, 'H', salt);
  assert.equal(counts().sends, 0, 'no broadcast for the other run');
  assert.equal(out.prep.ok, false); assert.equal(out.prep.reason, 'run_changed');
  assert.equal(out.run, UNAVAILABLE); assert.equal(out.briefing, UNAVAILABLE);
});

test('C6c: normal same-run reveal -> prep still runs (a think is signed and broadcast)', async () => {
  const { a, salt, counts } = setup(() => ({ runId: 1, status: 0 }));
  const out = await a.reveal(ADDR.player, 'H', salt);
  assert.equal(counts().sends, 1);                                // the probe broadcast stops the pipeline: prep was attempted, for run 1
  assert.notEqual(out.prep.reason, 'run_changed');
  assert.equal(out.run.runId, 1);
});

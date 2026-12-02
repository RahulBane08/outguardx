// Task 2 (Codex aa58ef3c H): the automatic prepare after Move / Fund is bound to the run the player moved or funded.
// ensureReady(who, expectedRunId) sends nothing when the live run is another one; game.prepare(expectedRunId) passes it through.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Wallet } from 'ethers';
import { chainAdapter } from '../../src/index.js';
import { memoryStorage } from '../../src/store.js';
import { createGame } from '../../../web/chain.js';
import { mockChain, cfg, ADDR } from './_mock.mjs';

function setup() {
  const st = { sends: 0 };
  const p = mockChain({ head: 1000, handlers: { engine: () => [ADDR.engine], playerView: (z) => { z[0].run.runId = 4; z[0].run.turn = 2; z[0].run.committed = false; z[0].run.status = 0; z[0].readyMask = 0; return z; }, getRun: (out) => { out[0].runId = 4; out[0].status = 0; return out; } } });
  const send = p.send;
  p.send = async (m, ...args) => {
    if (m === 'eth_gasPrice') return '0x1';
    if (m === 'eth_getBalance') return '0xffffffffffffffff';
    if (m === 'eth_getTransactionCount') return '0x0';
    if (m === 'eth_sendRawTransaction') { st.sends++; throw Error('probe stops at broadcast'); }
    return send(m, ...args);
  };
  const a = chainAdapter(cfg(p, { unlimitedProvider: true, storage: memoryStorage(), sessionKeyPk: Wallet.createRandom().privateKey }));
  return { a, st };
}
test('ensureReady(player, 3) while the live run is 4 -> run_changed, nothing sent', async () => {
  const { a, st } = setup();
  const r = await a.ensureReady(ADDR.player, 3);
  assert.equal(r.ok, false);
  assert.equal(r.reason, 'run_changed');
  assert.equal(st.sends, 0);
});
test('control: ensureReady(player, 4) on the live run 4 -> thinks reach broadcast', async () => {
  const { a, st } = setup();
  let r; try { r = await a.ensureReady(ADDR.player, 4); } catch (e) { r = { code: e.code }; }
  assert.notEqual(r.reason, 'run_changed');
  assert.ok(st.sends >= 1, 'a think reached broadcast');
});
test('game.prepare(7) passes 7 to ensureReady; run_changed -> rejects run_changed', async () => {
  const seen = [];
  const adapter = {
    async run() { return { run: { status: 'active', runId: 8, turn: 1 }, briefing: null }; },
    async ensureReady(who, expectedRunId) { seen.push(expectedRunId); return { ok: false, reason: 'run_changed' }; },
  };
  const game = createGame({ adapter, storage: memoryStorage(), player: '0x' + '55'.repeat(20), backoffMs: 1 });
  await assert.rejects(game.prepare(7), (e) => e.code === 'run_changed');
  assert.deepEqual(seen, [7]);
});
test('game.prepare() (manual click) passes no run id, as before', async () => {
  const seen = [];
  let ready = false;
  const adapter = {
    async run() { return { run: { status: 'active', runId: 8, turn: 1 }, briefing: ready ? { status: 'active', runId: 8, turn: 1 } : null }; },
    async ensureReady(who, expectedRunId) { seen.push(expectedRunId); ready = true; return { ok: true, readyMask: 7 }; },
  };
  const game = createGame({ adapter, storage: memoryStorage(), player: '0x' + '55'.repeat(20), backoffMs: 1 });
  await game.prepare();
  assert.deepEqual(seen, [undefined]);
});

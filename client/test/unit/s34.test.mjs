// S34: winning streaks (Lens.streakView) + top-10 boards (Lens.leaderboard) + declineRescue bound to (runId, pendingUntil).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Wallet, Transaction, Interface, ZeroAddress } from 'ethers';
import { chainAdapter } from '../../src/index.js';
import { memoryStorage } from '../../src/store.js';
import { ABI } from '../../src/abi.generated.js';
import { mockChain, cfg, ADDR } from './_mock.mjs';

const kIface = new Interface(ABI.Kernel);

// live offer: run st.runId PENDING (status 4) until block st.until. onGasPrice runs between the first read and the signature.
function setup({ runId = 3, until = 1200, onGasPrice, handlers = {} } = {}) {
  const st = { runId, until, sends: 0, raw: null };
  const p = mockChain({ head: 1001, handlers: {
    engine: () => [ADDR.engine],
    playerView: (out) => { out[0].run.runId = st.runId; out[0].run.status = 4; out[0].rescueRunId = st.runId; out[0].pendingUntil = st.until; return out; },
    ...handlers,
  } });
  const send = p.send;
  p.send = async (m, ...args) => {
    if (m === 'eth_gasPrice') { if (onGasPrice) onGasPrice(st); return '0x1'; }
    if (m === 'eth_getBalance') return '0xffffffffffffffff';
    if (m === 'eth_getTransactionCount') return '0x0';
    if (m === 'eth_sendRawTransaction') { st.sends++; st.raw = args[0][0]; throw Error('probe stops at broadcast'); }
    return send(m, ...args);
  };
  const sk = Wallet.createRandom();
  const a = chainAdapter(cfg(p, { unlimitedProvider: true, storage: memoryStorage(), sessionKeyPk: sk.privateKey }));
  return { a, st, p };
}

test('S34 decline: the signed call is declineRescue(player, live runId, live pendingUntil)', async () => {
  const { a, st } = setup({ runId: 3, until: 1200 });
  await assert.rejects(a.declineRescue(ADDR.player, 3, { expectedOffer: { deadline: 1200 } }));
  assert.equal(st.sends, 1);
  const d = kIface.decodeFunctionData('declineRescue', Transaction.from(st.raw).data);
  assert.equal(d[0].toLowerCase(), ADDR.player.toLowerCase());
  assert.equal(Number(d[1]), 3);
  assert.equal(Number(d[2]), 1200);
});

test('S34 decline: the displayed deadline is not the live offer (same run, a later offer) -> rescue_stale, nothing sent', async () => {
  const { a, st } = setup({ runId: 3, until: 1500 });
  await assert.rejects(a.declineRescue(ADDR.player, 3, { expectedOffer: { deadline: 1200 } }), (e) => e.code === 'rescue_stale');
  assert.equal(st.sends, 0);
});

test('S34 decline: a new offer appears during the fee RPCs -> rescue_stale at the signing boundary, nothing sent', async () => {
  const { a, st } = setup({ runId: 3, until: 1200, onGasPrice: (s) => { s.until = 1500; } });
  await assert.rejects(a.declineRescue(ADDR.player, 3, { expectedOffer: { deadline: 1200 } }), (e) => e.code === 'rescue_stale');
  assert.equal(st.sends, 0);
});

test('S34 streaks: per mode {cur, best} + lastMode from ONE Lens.streakView call', async () => {
  const { a, p } = setup({ handlers: { streakView: () => [[2, 0, 7], [5, 1, 9], 2] } });
  const s = await a.streaks(ADDR.player);
  assert.deepEqual({ ...s }, { easy: { cur: 2, best: 5 }, medium: { cur: 0, best: 1 }, hard: { cur: 7, best: 9 }, lastMode: 'hard' });
  assert.equal(p.calls.filter((c) => c.name === 'streakView').length, 1);
});

test('S34 leaderboard: empty ranks are left out, ranks count from 1, the mode id is sent', async () => {
  const A = '0x' + 'aa'.repeat(20), B = '0x' + 'bb'.repeat(20);
  let asked = null;
  const players = [A, B, ...Array(8).fill(ZeroAddress)], scores = [9, 4, 0, 0, 0, 0, 0, 0, 0, 0];
  const { a } = setup({ handlers: { leaderboard: (out, args) => { asked = Number(args[0]); return [players, scores]; } } });
  const b = await a.leaderboard('medium');
  assert.equal(asked, 1);
  assert.equal(b.mode, 'medium');
  assert.deepEqual(b.entries.map((e) => [e.rank, e.player.toLowerCase(), e.score]), [[1, A, 9], [2, B, 4]]);
  await assert.rejects(a.leaderboard('nightmare'), (e) => e.code === 'bad_mode');
});

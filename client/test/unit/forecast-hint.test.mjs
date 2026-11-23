import test from 'node:test';
import assert from 'node:assert/strict';
import { selectForecastHint } from '../../src/decode.js';
import { rig } from './wallet-rig.mjs';

const state = { run: { room: 0, stun: 0, opening: 0 }, legalMoves: 0b1101, readyMask: 7,
  forecasts: { top: [0, 2, 2], conf: [1, 2, 3] } };

test('forecast hint uses a legal cached player move from a guard whose plan is hidden', () => {
  assert.deepEqual(selectForecastHint(state, 1, 2), { guard: 1, move: 'S', room: 2, confidence: 2 });
  assert.deepEqual(selectForecastHint(state, 2, 3), { guard: 2, move: 'S', room: 2, confidence: 3 });
  assert.equal(selectForecastHint(state, 0, 3), null);
  assert.equal(selectForecastHint({ ...state, readyMask: 3 }, 2, 3), null);
  assert.equal(selectForecastHint({ ...state, run: { ...state.run, stun: 4 } }, 2, 3).guard, 1);
  assert.equal(selectForecastHint({ ...state, forecasts: { ...state.forecasts, top: [0, 2, 1] } }, 2, 3).guard, 1);
});

test('browser seal protection refuses volatile storage before a move can be sent', async () => {
  const r = rig({ cfg: { requireDurableSeal: true } });
  await r.a.connect(r.a.gesture());
  await assert.rejects(() => r.a.commitHash(undefined, 1, 0, 'A', '0x' + '12'.repeat(32)), { code: 'storage_unavailable' });
  assert.equal(r.eip.sendCalls.length, 0);
  assert.equal(r.st.raw.length, 0);
});

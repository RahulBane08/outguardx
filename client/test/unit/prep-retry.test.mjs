// "Prepare guards" (playtest 1 Dec): the retry reads the chain first; when the guards are ready it continues with no session-key work at all.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createGame } from '../../../web/chain.js';
import { memoryStorage } from '../../src/index.js';

function stub(briefing) {
  const calls = [];
  const adapter = {
    async run() { calls.push('run'); return { run: { status: 'active', runId: 2, turn: 9 }, briefing: briefing() }; },
    async ensureReady() { calls.push('ensureReady'); return { ok: true, readyMask: 7 }; },
  };
  return { adapter, calls };
}
const B = { status: 'active', runId: 2, turn: 9 };

test('prepare(): guards already ready on chain -> returns the briefing at once, ensureReady (session-key lock + thinks) is never called', async () => {
  const { adapter, calls } = stub(() => B);
  const game = createGame({ adapter, storage: memoryStorage(), player: '0x' + '55'.repeat(20), backoffMs: 1 });
  assert.deepEqual(await game.prepare(), B);
  assert.deepEqual(calls, ['run']);
});
test('prepare(): guards NOT ready -> runs ensureReady, then reads the briefing again', async () => {
  let ready = false;
  const { adapter, calls } = stub(() => (ready ? B : null));
  adapter.ensureReady = async () => { calls.push('ensureReady'); ready = true; return { ok: true, readyMask: 7 }; };
  const game = createGame({ adapter, storage: memoryStorage(), player: '0x' + '55'.repeat(20), backoffMs: 1 });
  assert.deepEqual(await game.prepare(), B);
  assert.deepEqual(calls, ['run', 'ensureReady', 'run']);
});

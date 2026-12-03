// s35: the page seals a move with the salt the derived game key gives (adapter.moveSalt), so a wiped browser can rebuild it; a legacy / dev
// run (moveSalt null, or no moveSalt at all) keeps a random salt.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createGame } from '../../../web/chain.js';
import { memoryStorage } from '../../src/index.js';

const B = { status: 'active', runId: 2, turn: 9, legal: [{ move: 'A' }] };
function stub(moveSalt) {
  const seen = [];
  const adapter = {
    async run() { return { run: { status: 'active', runId: 2, turn: 9 }, briefing: B }; },
    async ensureReady() { return { ok: true, readyMask: 7 }; },
    async commitHash(who, runId, turn, move, salt) { seen.push({ runId, turn, move, salt }); throw Object.assign(new Error('stop'), { code: 'bad_reveal' }); },
  };
  if (moveSalt !== undefined) adapter.moveSalt = moveSalt;
  return { adapter, seen };
}
const play = async (adapter) => {
  const game = createGame({ adapter, storage: memoryStorage(), player: '0x' + '55'.repeat(20), backoffMs: 1 });
  await game.prepare();
  await game.play('A').catch(() => {});
};

test('derived run: the move is sealed with adapter.moveSalt(runId, turn, move)', async () => {
  const want = '0x' + '7a'.repeat(32); const args = [];
  const { adapter, seen } = stub(async (...a) => { args.push(a); return want; });
  await play(adapter);
  assert.deepEqual(args, [[2, 9, 'A']]);
  assert.equal(seen[0].salt, want);
});

test('legacy run (moveSalt null) and an adapter without moveSalt: a random 32-byte salt', async () => {
  for (const ms of [async () => null, undefined]) {
    const { adapter, seen } = stub(ms);
    await play(adapter);
    assert.match(seen[0].salt, /^0x[0-9a-f]{64}$/);
    assert.notEqual(seen[0].salt, '0x' + '00'.repeat(32));
  }
});

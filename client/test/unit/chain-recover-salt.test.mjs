// Recovery of a cached, never-committed move after the run moved to the derived key (Codex 8ebf45c7 H1, dc730a37 H1):
// the SAME move must be committed with adapter.moveSalt's salt; an unreadable derived salt must stop (no send, no stale-salt retry).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createGame } from '../../../web/chain.js';
import { memoryStorage } from '../../src/index.js';

const PLAYER = '0x' + '55'.repeat(20);
const OLD = '0x' + '11'.repeat(32), NEW = '0x' + '22'.repeat(32);
const only = (seen, salt) => { assert.ok(seen.length > 0, 'a hash was attempted'); for (const x of seen) assert.equal(x, salt); };
const B = { status: 'active', runId: 2, turn: 9, legal: [{ move: 'A' }] };

function rig({ committed = false, moveSalt } = {}) {
  const seen = [], asked = [];
  const storage = memoryStorage();
  storage.setItem(`ogx:salt:${PLAYER}:2:9`, JSON.stringify({ move: 'A', salt: OLD }));   // written while the run was on the legacy key
  const adapter = {
    async run() { return { run: { status: 'active', runId: 2, turn: 9, committed }, briefing: B }; },
    async ensureReady() { return { ok: true, readyMask: 7 }; },
    async commitHash(who, runId, turn, move, salt) { seen.push(salt); throw Object.assign(new Error('stop'), { code: 'bad_reveal' }); },
    async moveSalt(...a) { asked.push(a); return moveSalt(asked.length); },
  };
  const game = createGame({ adapter, storage, player: PLAYER, backoffMs: 1 });
  return { game, seen, asked };
}

test('H1: a cached legacy-salt move is committed with the derived salt after Move', async () => {
  const { game, seen, asked } = rig({ moveSalt: () => NEW });
  await game.recover().catch(() => {});
  assert.deepEqual(asked, [[2, 9, 'A']]);
  only(seen, NEW);
});

test('H1: committed on chain with no seal -> seal_missing, no salt lookup, nothing hashed', async () => {
  const { game, seen, asked } = rig({ committed: true, moveSalt: () => NEW });
  await assert.rejects(game.recover(), { code: 'seal_missing' });
  assert.equal(asked.length, 0);
  assert.equal(seen.length, 0);
});

test('H1: legacy run (moveSalt null) keeps the cached salt', async () => {
  const { game, seen } = rig({ moveSalt: () => null });
  await game.recover().catch(() => {});
  only(seen, OLD);
});

test('H1: derived salt unreadable -> recover fails with NO retry and hashes nothing; the next recover uses the derived salt', async () => {
  const { game, seen } = rig({ moveSalt: (n) => { if (n === 1) throw new Error('rpc down'); return NEW; } });
  const err = await game.recover().then(() => null, (e) => e);
  assert.ok(err, 'recover must reject');
  assert.notEqual(typeof err.retry, 'function', 'no retry closure (it would reuse the stale salt); the UI re-runs recover via Check again');
  assert.equal(seen.length, 0, 'nothing hashed with the stale salt');
  assert.equal(err.runId, 2); assert.equal(err.turn, 9);
  await game.recover().catch(() => {});
  only(seen, NEW);
});

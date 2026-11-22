// C6f (Codex r67): run() exposes `committed` from the pinned run snapshot (a committed turn whose local seals are gone must be recognisable).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { chainAdapter } from '../../src/index.js';
import { memoryStorage } from '../../src/store.js';
import { mockChain, cfg, ADDR } from './_mock.mjs';

const adapterWith = (committed) => {
  const p = mockChain({ head: 1001, handlers: { engine: () => [ADDR.engine], playerView: (z) => { z[0].run.runId = 1n; z[0].run.status = 0n; z[0].run.committed = committed; return z; } } });
  return chainAdapter(cfg(p, { unlimitedProvider: true, storage: memoryStorage() }));
};
test('C6f: run().run.committed is true for a committed turn and false otherwise (boolean, from the run snapshot)', async () => {
  assert.equal((await adapterWith(true).run(ADDR.player)).run.committed, true);
  assert.equal((await adapterWith(false).run(ADDR.player)).run.committed, false);
});

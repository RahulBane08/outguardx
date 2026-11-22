// Headless run: spawns sim/ui_fake_server.py, plays easy/medium/hard through createGame + fakeAdapter.
import { spawn } from 'node:child_process';
import net from 'node:net';
import assert from 'node:assert/strict';
import { fileURLToPath } from 'node:url';
import path from 'node:path';
import { createGame, keccak256, toHex, commitHash, GameError } from '../chain.js';
import { fakeAdapter } from '../adapters/fake.js';
import { devPlayerKey, isLoopback, ANVIL_KEY_2 } from '../adapters/real.js';
import { idxs, markerView, fieldText, roomText, guessView, cardLines, weiText } from '../format.js';

const simDir = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../sim');
const freePort = () => new Promise((res) => { const s = net.createServer().listen(0, '127.0.0.1', () => { const p = s.address().port; s.close(() => res(p)); }); });
const memStorage = () => { const m = new Map(); return { getItem: (k) => (m.has(k) ? m.get(k) : null), setItem: (k, v) => m.set(k, String(v)), removeItem: (k) => m.delete(k), keys: () => [...m.keys()] }; };

// keccak vectors
assert.equal(toHex(keccak256(new Uint8Array(0))), '0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470');
assert.equal(toHex(keccak256(new TextEncoder().encode('abc'))), '0x4e03657aea45a94fc7d47ba826c8d667c0d1e6e33a64a036ec44f58fa12d6c45');
assert.equal(toHex(keccak256(new Uint8Array(200).fill(0x61))).length, 66);   // multi-block path runs
console.log('keccak vectors ok');

// ---- markers are strings, never numbers or rooms (format.js is what app.js renders through)
{
  const names = ['Cell', 'Hall', 'Kitchen', 'Engine Room', 'Yard', 'Office', 'West Stairs', 'East Stairs', 'West Gate', 'East Gate'];
  assert.deepEqual(markerView('unavailable'), { text: '-', title: 'not recorded on chain' });
  assert.deepEqual(markerView('not_applicable'), { text: 'n/a' });
  assert.equal(markerView(3), null);
  assert.equal(fieldText('unavailable'), '-'); assert.equal(fieldText('not_applicable'), 'n/a'); assert.equal(fieldText(0), '0');
  assert.deepEqual(idxs('unavailable'), []); assert.deepEqual(idxs('not_applicable'), []);
  assert.deepEqual(idxs([false, true, true]), [1, 2]); assert.deepEqual(idxs([0, 2]), [0, 2]); assert.deepEqual(idxs(null), []); assert.deepEqual(idxs(1), [1]);
  assert.equal(roomText(names, 'unavailable'), '-'); assert.equal(roomText(names, 'not_applicable'), 'n/a'); assert.equal(roomText(names, 4), 'Yard'); assert.equal(roomText(names, 77), '?');
  // marker fields on a card: no "G..", no number, a "-" with the tooltip
  const L = cardLines({ caught: true, catchers: 'unavailable', stunned: 'unavailable' }, { lives: 2, status: 'active' });
  assert.deepEqual(L.map((l) => l.t), ['Caught by a guard. Back to the Cell, 2 lives left', 'Stunned: -']);
  assert.ok(L.every((l) => l.title === 'not recorded on chain'));
  assert.deepEqual(cardLines({ caught: false, catchers: [], stunned: [false, true, false] }, { status: 'active' }).map((l) => l.t), ['Hobbs stunned']);
  assert.deepEqual(cardLines({ caught: true, catchers: [0, 2] }, { lives: 1 }).map((l) => l.t), ['Caught by Shaw and Dominic. Back to the Cell, 1 life left']);
  assert.equal(cardLines({}, { status: 'escaped' })[0].t, 'Michael reached the gate');
  // top_final holds MOVE ids (0..3 = A/R/S/H); the room a hidden guard picked is T_final
  const E = { top_final: [0, 1, 3], T_final: [5, 6, 7] };
  assert.equal(guessView(E, 0, names).text, '→ Office'); assert.equal(guessView(E, 1, names).text, '→ West Stairs'); assert.equal(guessView(E, 2, names).text, '→ East Stairs');
  assert.deepEqual(guessView({ T_final: 'unavailable', top_final: 'unavailable' }, 0, names), { text: '→ -', title: 'not recorded on chain' });
  assert.deepEqual(guessView({ T_final: ['unavailable', 2, 3] }, 0, names), { text: '→ -', title: 'not recorded on chain' });
  assert.equal(guessView({ top_final: [0, 1, 2] }, 0, names), null);   // move ids alone never become a room
  assert.equal(weiText('50000000000000000'), '0.05'); assert.equal(weiText('3000000000000000000'), '3'); assert.equal(weiText('x'), '?');
  console.log('markers + T_final/top_final formatter ok');
}
// ---- wallet stub: the dev identity needs ?dev=1 AND a loopback rpc, otherwise null (Start shows "Connect wallet", disabled)
assert.equal(devPlayerKey('?dev=1', 'http://127.0.0.1:8545'), ANVIL_KEY_2);
assert.equal(devPlayerKey('?dev=1', 'http://localhost:8545'), ANVIL_KEY_2);
assert.equal(devPlayerKey('?dev=1', 'https://rpc.xlayer.tech'), null);
assert.equal(devPlayerKey('?dev=1', 'http://127.0.0.1.evil.com:8545'), null);
assert.equal(devPlayerKey('', 'http://127.0.0.1:8545'), null);
assert.equal(devPlayerKey('?dev=0', 'http://127.0.0.1:8545'), null);
assert.equal(isLoopback('not a url'), false);
console.log('dev gate ok');
// ---- createGame on an adapter with commitHash + ensureReady (the real shape): it hashes through the adapter and never calls think()
{
  const log = [];
  const mem = memStorage();
  const stub = {
    commitHash: async (p, r, t, m, s) => { log.push('hash'); return '0x' + 'cd'.repeat(32); },
    commit: async (p, h) => { log.push('commit:' + h.slice(0, 6)); return { commitBlock: 1 }; },
    ensureReady: async () => { log.push('ready'); return { ok: true, readyMask: 7 }; },
    think: async () => { throw new Error('think() must not be called on the real path'); },
    reveal: async () => { log.push('reveal'); return { ok: true, revealed: true, decodeError: { code: 'network' }, retryDecode: async () => ({ event: {}, run: { turn: 1 }, briefing: null }) }; },
    startRun: async () => ({ runId: 1, briefing: { turn: 0, legal: [{ move: 'A' }] } }),
  };
  const phases = [];
  const g = createGame({ adapter: stub, storage: mem, player: '0x' + '11'.repeat(20), onPhase: (e) => phases.push(e) });
  await g.startRun('easy');
  const res = await g.play('A');
  assert.deepEqual(log, ['hash', 'commit:0xcdcd', 'ready', 'reveal']);
  assert.ok(res.decodeError && typeof res.retryDecode === 'function', 'decode failure is a result, not an error');
  assert.equal(mem.keys().filter((k) => k.startsWith('ogx:salt:')).length, 0, 'mined reveal: salt cleared, never re-revealed');
  assert.ok(phases.some((e) => e.phase === 'thinking' && e.ready && e.ready.every(Boolean)), 'readyMask 7 -> Guards 3/3');
  const r2 = await res.retryDecode();
  assert.ok(r2.event && r2.run.turn === 1);
  assert.equal(log.filter((x) => x === 'reveal').length, 1);
  console.log('createGame real-shape (commitHash, ensureReady, decodeError) ok');
}

const port = await freePort();
const srv = spawn('uv', ['run', '--no-project', '--with', 'pycryptodome', 'python', 'ui_fake_server.py', String(port)], { cwd: simDir, stdio: ['ignore', 'pipe', 'inherit'] });
let code = 1;
try {
  const base = `http://127.0.0.1:${port}`;
  for (let i = 0; i < 100; i++) {
    try { if ((await fetch(base + '/health')).ok) break; } catch {}
    if (i === 99) throw new Error('server did not start');
    await new Promise((r) => setTimeout(r, 200));
  }
  const adapter = fakeAdapter(base);
  assert.deepEqual(await adapter.health(), { ok: true, reason: 0 });
  let n = 0;
  for (const mode of ['easy', 'medium', 'hard']) {
    const player = '0x' + (0xbeef00 + ++n).toString(16).padStart(40, '0');
    const storage = memStorage();
    const phases = [];
    const game = createGame({ adapter, storage, player, onPhase: (p) => phases.push(p.phase) });
    const m = await game.map();
    assert.equal(m.rooms.length, 10);
    let b = await game.startRun(mode);
    assert.equal(b.mode, mode);
    let last, turns = 0;
    while (b) {
      const mv = b.legal[Math.floor(Math.random() * b.legal.length)].move;
      last = await game.play(mv);       // server 400s bad_reveal if h != keccak(abi.encode(...))
      assert.equal(storage.keys().filter((k) => k.startsWith('ogx:salt:')).length, 0, 'salt cleared');
      b = last.briefing;
      assert.ok(++turns <= 24);
    }
    assert.ok(['escaped', 'caught', 'timeout'].includes(last.run.status));
    assert.ok(last.run.turn <= 24);
    assert.deepEqual(phases.slice(0, 2), ['committing', 'thinking']);
    assert.ok(phases.includes('revealing') && phases.at(-1) === 'resolved');
    const c = await game.career();
    assert.equal(c.runs, 1);
    console.log(`${mode}: ${last.run.status} after ${last.run.turn} turns`);
  }

  // forced think failures: retries succeed, then permanent failure surfaces GameError with working retry()
  {
    const player = '0x' + (0xbeef00 + ++n).toString(16).padStart(40, '0');
    const storage = memStorage();
    const game = createGame({ adapter, storage, player, backoffMs: 5 });
    let b = await game.startRun('easy');
    adapter.failNext(2);
    let r = await game.play(b.legal[0].move);   // retried internally
    assert.equal(adapter.failNext(0), undefined);
    b = r.briefing;
    adapter.failNext(1000);
    let err;
    try { await game.play(b.legal[0].move); } catch (e) { err = e; }
    assert.ok(err instanceof GameError && err.code === 'chip_busy' && typeof err.retry === 'function');
    assert.equal(storage.keys().filter((k) => k.startsWith('ogx:salt:')).length, 1, 'salt kept while failed');
    adapter.failNext(0);
    r = await err.retry();
    assert.ok(r.event && r.run);
    assert.equal(storage.keys().filter((k) => k.startsWith('ogx:salt:')).length, 0);
    // recover: salt stored mid-turn, fresh game object resumes
    b = r.briefing;
    if (b) {
      const g2 = createGame({ adapter, storage, player, backoffMs: 5 });
      assert.equal(await g2.recover(), null);
      const salt = '0x' + 'ab'.repeat(32), mv = b.legal[0].move;
      storage.setItem(`ogx:salt:${player}:${b.runId}:${b.turn}`, JSON.stringify({ move: mv, salt }));
      await adapter.commit(player, commitHash(player, b.runId, b.turn, mv, salt));
      const rr = await g2.recover();
      assert.ok(rr && rr.event.move === mv);
    }
    console.log('think retry + retry() + recover ok');
  }
  code = 0;
} catch (e) {
  console.error(e);
} finally {
  srv.kill();
  process.exit(code);
}

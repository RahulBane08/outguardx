// Headless run: spawns sim/ui_fake_server.py, plays easy/medium/hard through createGame + fakeAdapter.
import { spawn } from 'node:child_process';
import net from 'node:net';
import assert from 'node:assert/strict';
import { fileURLToPath } from 'node:url';
import path from 'node:path';
import { createGame, keccak256, toHex, commitHash, GameError } from '../chain.js';
import { fakeAdapter } from '../adapters/fake.js';

const simDir = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../sim');
const freePort = () => new Promise((res) => { const s = net.createServer().listen(0, '127.0.0.1', () => { const p = s.address().port; s.close(() => res(p)); }); });
const memStorage = () => { const m = new Map(); return { getItem: (k) => (m.has(k) ? m.get(k) : null), setItem: (k, v) => m.set(k, String(v)), removeItem: (k) => m.delete(k), keys: () => [...m.keys()] }; };

// keccak vectors
assert.equal(toHex(keccak256(new Uint8Array(0))), '0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470');
assert.equal(toHex(keccak256(new TextEncoder().encode('abc'))), '0x4e03657aea45a94fc7d47ba826c8d667c0d1e6e33a64a036ec44f58fa12d6c45');
assert.equal(toHex(keccak256(new Uint8Array(200).fill(0x61))).length, 66);   // multi-block path runs
console.log('keccak vectors ok');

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

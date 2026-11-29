// Fake-server adapter (P6-UI spec B). fetch against sim/ui_fake_server.py.
import { GameError, commitHash } from '../chain.js';

// The demo server must be on this machine: ?server= is attacker-controllable (a crafted link), and the page shares its origin and storage
// with the real chain adapter's session keys.
export function demoServerUrl(raw) {
  const u = new URL(raw);
  const local = ['127.0.0.1', 'localhost'].includes(u.hostname);   // the CSP connect-src allows exactly these two
  if (!local || !['http:', 'https:'].includes(u.protocol)) throw new Error('demo server must be loopback (127.0.0.1 / localhost)');
  return u.origin;
}

export function fakeAdapter(baseUrl = 'http://127.0.0.1:8790') {
  baseUrl = demoServerUrl(baseUrl);
  let failThink = 0;   // test hook: the next n think calls are sent with ?fail=1
  async function call(method, path, body) {
    let res;
    try {
      res = await fetch(baseUrl + path, {
        method,
        headers: body ? { 'Content-Type': 'application/json' } : undefined,
        body: body ? JSON.stringify(body) : undefined,
      });
    } catch (e) {
      throw new GameError('network', 'Could not reach the game server. Check your connection and try again.');
    }
    const j = await res.json().catch(() => ({}));
    if (!res.ok) throw new GameError(j.error || 'http_' + res.status, j.message || 'The server refused that request.');
    return j;
  }
  const q = (p) => encodeURIComponent(p);
  return {
    failNext(n) { failThink = n; },
    // the fake server recomputes this 5-word hash itself (sim/modes.kec): keep the local one
    commitHash: async (player, runId, turn, move, salt) => commitHash(player, runId, turn, move, salt),
    health: () => call('GET', '/health'),
    career: (player) => call('GET', `/career?player=${q(player)}`),
    streaks: (player) => call('GET', `/streaks?player=${q(player)}`),
    leaderboard: (mode) => call('GET', `/leaderboard?mode=${q(mode)}`),
    map: () => call('GET', '/map'),
    run: (player) => call('GET', `/run?player=${q(player)}`),
    startRun: (player, mode, setId = 0) => call('POST', '/start', { player, mode, setId }),
    commit: (player, h) => call('POST', '/commit', { player, h }),
    think: (player, g) => call('POST', failThink > 0 && failThink-- ? '/think?fail=1' : '/think', { player, g }),
    reveal: (player, move, salt) => call('POST', '/reveal', { player, move, salt }),
  };
}

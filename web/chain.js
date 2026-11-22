// OutguardX chain module (P6-UI spec B). ES module, no deps; browser + node >= 18.
// Move constants mirror sim/ref.py: A=0 R=1 S=2 H=3. UI letters: A Advance, S Side, R Retreat, H Hold.
export const MOVES = { A: 0, R: 1, S: 2, H: 3 };

// ---------------------------------------------------------------- keccak256 (pure JS, BigInt lanes)
const M64 = (1n << 64n) - 1n;
const RC = [];
const ROT = [];
(function init() {
  let r = 1;
  for (let i = 0; i < 24; i++) {
    let c = 0n;
    for (let j = 0; j < 7; j++) {
      if (r & 1) c |= 1n << BigInt((1 << j) - 1);
      r = (r << 1) ^ (r & 0x80 ? 0x171 : 0);
    }
    RC.push(c);
  }
  let x = 1, y = 0;
  for (let t = 0; t < 24; t++) {
    ROT[x + 5 * y] = BigInt((((t + 1) * (t + 2)) / 2) % 64);
    [x, y] = [y, (2 * x + 3 * y) % 5];
  }
  ROT[0] = 0n;
})();
const rotl = (v, n) => (n === 0n ? v : ((v << n) | (v >> (64n - n))) & M64);

function keccakF(s) {
  for (let round = 0; round < 24; round++) {
    const C = [], D = [];
    for (let x = 0; x < 5; x++) C[x] = s[x] ^ s[x + 5] ^ s[x + 10] ^ s[x + 15] ^ s[x + 20];
    for (let x = 0; x < 5; x++) D[x] = C[(x + 4) % 5] ^ rotl(C[(x + 1) % 5], 1n);
    for (let i = 0; i < 25; i++) s[i] ^= D[i % 5];
    const B = new Array(25);
    for (let x = 0; x < 5; x++)
      for (let y = 0; y < 5; y++) B[y + 5 * ((2 * x + 3 * y) % 5)] = rotl(s[x + 5 * y], ROT[x + 5 * y]);
    for (let x = 0; x < 5; x++)
      for (let y = 0; y < 5; y++)
        s[x + 5 * y] = B[x + 5 * y] ^ (~B[((x + 1) % 5) + 5 * y] & M64 & B[((x + 2) % 5) + 5 * y]);
    s[0] ^= RC[round];
  }
}

export function keccak256(bytes) {
  const rate = 136;
  const padLen = rate - (bytes.length % rate);
  const m = new Uint8Array(bytes.length + padLen);
  m.set(bytes);
  m[bytes.length] ^= 0x01;
  m[m.length - 1] ^= 0x80;
  const s = new Array(25).fill(0n);
  for (let off = 0; off < m.length; off += rate) {
    for (let i = 0; i < rate / 8; i++) {
      let lane = 0n;
      for (let b = 7; b >= 0; b--) lane = (lane << 8n) | BigInt(m[off + i * 8 + b]);
      s[i] ^= lane;
    }
    keccakF(s);
  }
  const out = new Uint8Array(32);
  for (let i = 0; i < 32; i++) out[i] = Number((s[i >> 3] >> BigInt(8 * (i & 7))) & 0xffn);
  return out;
}

export const toHex = (u8) => '0x' + Array.from(u8, (b) => b.toString(16).padStart(2, '0')).join('');
export function fromHex(h) {
  const s = h.startsWith('0x') ? h.slice(2) : h;
  const out = new Uint8Array(s.length / 2);
  for (let i = 0; i < out.length; i++) out[i] = parseInt(s.slice(2 * i, 2 * i + 2), 16);
  return out;
}

// abi.encode of static words: each value is a bigint/number/0x-hex, left-padded to 32 bytes.
export function abiEncode(...words) {
  const out = new Uint8Array(32 * words.length);
  words.forEach((w, i) => {
    let v = typeof w === 'string' ? BigInt(w) : BigInt(w);
    for (let b = 31; b >= 0; b--) { out[32 * i + b] = Number(v & 0xffn); v >>= 8n; }
  });
  return out;
}

// h = keccak256(abi.encode(address player, uint32 runId, uint8 turn, uint8 move, bytes32 salt))
export function commitHash(player, runId, turn, moveLetter, salt) {
  return toHex(keccak256(abiEncode(player, runId, turn, MOVES[moveLetter], salt)));
}

// ---------------------------------------------------------------- errors
const MESSAGES = {
  chip_busy: 'A guard chip is busy. Try again.',
  bad_reveal: 'The revealed move did not match the sealed one.',
  not_ready: 'The guards have not finished thinking yet.',
  no_run: 'There is no run in progress.',
  no_commit: 'The move was not sealed yet.',
  illegal_move: 'That move is not possible from here.',
  network: 'Could not reach the game server. Check your connection and try again.',
  run_changed: 'The run changed in another tab. Reload the page.',
};
export class GameError extends Error {
  constructor(code, message, retry) {
    super(message);
    this.name = 'GameError';
    this.code = code;
    this.retry = retry;
  }
}
// FATAL = no automatic retry (the error is shown at once; its retry() button is the user's choice). The second row is the chain adapter's codes.
const FATAL = new Set(['bad_reveal', 'illegal_move', 'no_run', 'bad_mode', 'bad_player',
  'game_closed', 'key_expired', 'window_closed', 'run_active', 'run_pending', 'rescue_closed', 'rescue_stale', 'set_retired', 'wrong_chain', 'user_rejected', 'no_funds',
  'run_changed', 'busy_tab', 'tx_unknown', 'tx_failed']);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const asErr = (e) => (e instanceof GameError ? e : new GameError('network', MESSAGES.network));

export function randomSalt() {
  const b = new Uint8Array(32);
  (globalThis.crypto || {}).getRandomValues ? globalThis.crypto.getRandomValues(b) : b.forEach((_, i) => (b[i] = Math.floor(Math.random() * 256)));
  return toHex(b);
}

// ---------------------------------------------------------------- game
export function createGame({ adapter, storage, player, onPhase = () => {}, backoffMs = 300 }) {
  const saltKey = (runId, turn) => `ogx:salt:${player}:${runId}:${turn}`;
  let cur = { runId: null, turn: null, briefing: null };
  let busy = false;

  const attempt = async (fn) => {   // 1 try + up to 3 retries, 300 ms backoff
    let last;
    for (let i = 0; i < 4; i++) {
      try { return await fn(); } catch (e) {
        last = asErr(e);
        if (FATAL.has(last.code)) break;
        if (i < 3) await sleep(backoffMs);
      }
    }
    throw last;
  };

  const maskToReady = (m) => [0, 1, 2].map((g) => ((m >> g) & 1) === 1);
  // Result of a reveal. Mined-but-decode-failed ({ok, revealed, decodeError, retryDecode}) is a SUCCESS with no event yet: keep it as is and
  // wrap retryDecode so a later success still updates the current run. A run/briefing marker ('unavailable') leaves the current run unknown.
  function settleResult(res, p) {
    const live = (x) => x != null && typeof x === 'object';
    if (res.decodeError) {
      const again = res.retryDecode;
      if (typeof again === 'function') res.retryDecode = async () => settleResult(await again(), p);
      cur = { runId: p.runId, turn: null, briefing: null };
      return res;
    }
    cur = live(res.run) ? { runId: p.runId, turn: res.run.turn, briefing: live(res.briefing) ? res.briefing : null } : { runId: null, turn: null, briefing: null };
    return res;
  }

  // One turn as a resumable state machine. p = {move, salt, runId, turn, step, ready[3], commitDone}
  async function run(p) {
    try {
      if (!p.commitDone) {
        onPhase({ phase: 'committing' });
        // the real adapter owns the hash (8-word preimage incl. chain id, kernel, edition; it also seals the move durably); the fake keeps the 5-word local one
        const h = adapter.commitHash ? await attempt(() => adapter.commitHash(player, p.runId, p.turn, p.move, p.salt)) : commitHash(player, p.runId, p.turn, p.move, p.salt);
        await attempt(() => adapter.commit(player, h));
        p.commitDone = true;
      }
      if (!p.thinkDone) {
        onPhase({ phase: 'thinking', ready: p.ready.slice() });
        if (adapter.ensureReady) {
          // real path: the adapter pipelines every missing think (future staged thinks stay inside it); readyMask is its progress
          try {
            const r = await attempt(() => adapter.ensureReady(player));
            if (r && r.readyMask != null) p.ready = maskToReady(r.readyMask);
            if (!r || r.ok === false) throw new GameError(r && r.reason === 'run_changed' ? 'run_changed' : 'not_ready', MESSAGES[r && r.reason === 'run_changed' ? 'run_changed' : 'not_ready']);
          } catch (e) {
            if (e && e.readyMask != null) { p.ready = maskToReady(e.readyMask); onPhase({ phase: 'thinking', ready: p.ready.slice() }); }
            throw e;
          }
          p.ready = [true, true, true];
          onPhase({ phase: 'thinking', ready: p.ready.slice() });
          p.thinkDone = true;
        } else {
        const rs = await Promise.allSettled([0, 1, 2].map(async (g) => {
          if (p.ready[g]) return;
          await attempt(() => adapter.think(player, g));
          p.ready[g] = true;
          onPhase({ phase: 'thinking', ready: p.ready.slice() });
        }));
        const bad = rs.find((r) => r.status === 'rejected');
        if (bad) throw bad.reason;
        p.thinkDone = true;
        }
      }
      onPhase({ phase: 'revealing' });
      const res = await attempt(() => adapter.reveal(player, p.move, p.salt));
      storage.removeItem(saltKey(p.runId, p.turn));   // the reveal is mined from here on: never re-reveal
      const out = settleResult(res, p);
      onPhase({ phase: 'resolved' });
      busy = false;
      return out;
    } catch (e) {
      const ge = asErr(e);
      const err = new GameError(ge.code, ge.message || MESSAGES[ge.code] || MESSAGES.network, () => run(p));
      if (FATAL.has(err.code)) busy = false;
      throw err;
    }
  }

  const game = {
    health: () => adapter.health(),
    career: () => adapter.career(player),
    map: () => adapter.map(),
    async startRun(mode) {
      const r = await adapter.startRun(player, mode, 0);
      cur = { runId: r.runId, turn: r.briefing.turn, briefing: r.briefing };
      busy = false;
      return r.briefing;
    },
    // Reload helper: server's current briefing for this player (null if none).
    async briefing() {
      if (!adapter.run) return cur.briefing;
      const r = await adapter.run(player);
      if (r.briefing) cur = { runId: r.briefing.runId, turn: r.briefing.turn, briefing: r.briefing };
      return r.briefing;
    },
    async play(move) {
      if (cur.runId == null) throw new GameError('no_run', MESSAGES.no_run, () => game.play(move));
      if (!(move in MOVES)) throw new GameError('illegal_move', MESSAGES.illegal_move, () => game.play(move));
      const salt = randomSalt();
      // salt is persisted BEFORE commit; value is JSON {move, salt} so a reload can resume.
      storage.setItem(saltKey(cur.runId, cur.turn), JSON.stringify({ move, salt }));
      busy = true;
      return run({ move, salt, runId: cur.runId, turn: cur.turn, ready: [false, false, false] });
    },
    // After a page reload mid-turn: resume at think/reveal from the stored salt. null if nothing to resume.
    // The pending rescue decision, if the live run is rescue_pending (reload while the offer is open). null otherwise.
    async pending() {
      if (!adapter.run || !adapter.rescueOffer) return null;
      const r = await adapter.run(player);
      if (!r.run || r.run.status !== 'rescue_pending') return null;
      return { run: r.run, rescue: r.rescue || (await adapter.rescueOffer(player)) };
    },
    rescueOffer: () => adapter.rescueOffer(player),
    // The session key signs the decline. Never called automatically.
    async declineRescue() {
      const r = await adapter.declineRescue(player);
      cur = { runId: null, turn: null, briefing: null };
      return r;
    },
    async recover() {
      if (!adapter.run) return null;
      const r = await adapter.run(player);
      if (!r.briefing) return null;
      cur = { runId: r.briefing.runId, turn: r.briefing.turn, briefing: r.briefing };
      const raw = storage.getItem(saltKey(cur.runId, cur.turn));
      if (!raw) return null;
      const { move, salt } = JSON.parse(raw);
      return run({ move, salt, runId: cur.runId, turn: cur.turn, ready: [false, false, false], commitDone: !adapter.ensureReady });   // real adapter: commit() is idempotent (already:true), so re-run it rather than guess
    },
  };
  return game;
}

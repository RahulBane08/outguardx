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
  seal_missing: 'This turn was sealed but the move was lost. It can only be forfeited once its window closes.',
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
  'game_closed', 'key_expired', 'wrong_key', 'forfeit_too_early', 'window_closed', 'run_active', 'run_pending', 'rescue_closed', 'rescue_stale', 'set_retired', 'wrong_chain', 'user_rejected', 'no_funds',
  'run_changed', 'busy_tab', 'tx_unknown', 'tx_failed', 'seal_missing',
  'chip_busy']);   // a think that reverted on chain was MINED (gas spent): never resend it automatically, the user decides (product check r-0dab0071 #5)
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
      // LATCH the mined result first: after this line adapter.reveal is never called again for this turn, whatever happens below
      if (!p.mined) {
        onPhase({ phase: 'revealing' });
        p.mined = await attempt(() => adapter.reveal(player, p.move, p.salt));
      }
      try { storage.removeItem(saltKey(p.runId, p.turn)); } catch (e) { /* best effort: a stale salt is harmless once the turn moved on */ }
      const out = settleResult(p.mined, p);
      onPhase({ phase: 'resolved' });
      busy = false;
      return out;
    } catch (e) {
      const ge = asErr(e);
      const err = new GameError(ge.code, ge.message || MESSAGES[ge.code] || MESSAGES.network, () => run(p));
      err.runId = p.runId;
      err.turn = p.turn;
      err.stage = !p.commitDone ? "committing" : !p.thinkDone ? "thinking" : "revealing";
      if (FATAL.has(err.code)) busy = false;
      throw err;
    }
  }

  const game = {
    health: () => adapter.health(),
    career: () => adapter.career(player),
    // S34: per-mode winning streaks {easy|medium|hard: {cur, best}, lastMode} and a mode's top-10 board {mode, entries: [{rank, player, score}]}
    streaks: () => adapter.streaks(player),
    leaderboard: (mode) => adapter.leaderboard(mode),
    map: () => adapter.map(),
    // Resolves to the briefing, or null when the run is MINED but its first prep failed (then prepare() retries; never start over).
    async startRun(mode) {
      const r = await adapter.startRun(player, mode, 0);
      cur = { runId: r.runId, turn: r.briefing ? r.briefing.turn : (r.run && r.run.turn) ?? 0, briefing: r.briefing || null };
      busy = false;
      return r.briefing || null;
    },
    // Active run without a briefing (a think failed after start/reveal): re-run the idempotent prep and re-read. Never replays a move.
    // expectedRunId (optional): prepare only that run; another live run -> run_changed, nothing sent
    async prepare(expectedRunId) {
      // read-only first (playtest 1 Dec): when the three guards are already ready on chain, continue at once. No session-key lock, no tx.
      const ready = await attempt(() => game.briefing()).catch(() => null);
      if (ready) return ready;
      if (adapter.ensureReady) {
        const r = await attempt(() => adapter.ensureReady(player, expectedRunId));
        if (!r || r.ok === false) throw new GameError(r && r.reason === 'run_changed' ? 'run_changed' : 'not_ready', MESSAGES[r && r.reason === 'run_changed' ? 'run_changed' : 'not_ready']);
      }
      const B = await game.briefing();
      if (!B) throw new GameError('not_ready', MESSAGES.not_ready, () => game.prepare(expectedRunId));
      return B;
    },
    // The live run (status etc.), for the UI's boot decision.
    async live() {
      const r = await adapter.run(player);
      if (r.briefing) cur = { runId: r.briefing.runId, turn: r.briefing.turn, briefing: r.briefing };
      else if (r.run && r.run.status === 'active') cur = { runId: r.run.runId, turn: r.run.turn, briefing: null };
      return r;
    },
    debug: { conflict: null },
    // Reload helper: server's current briefing for this player (null if none).
    async briefing() {
      if (!adapter.run) return cur.briefing;
      const r = await adapter.run(player);
      if (r.briefing) cur = { runId: r.briefing.runId, turn: r.briefing.turn, briefing: r.briefing };
      else if (r.run && r.run.status === 'active') cur = { runId: r.run.runId, turn: r.run.turn, briefing: null };
      return r.briefing;
    },
    async play(move) {
      if (cur.runId == null) throw new GameError('no_run', MESSAGES.no_run, () => game.play(move));
      if (!(move in MOVES)) throw new GameError('illegal_move', MESSAGES.illegal_move, () => game.play(move));
      // a derived-key run seals with the salt the game key derives (it survives a storage wipe); otherwise a random salt
      let salt = null;
      if (adapter.moveSalt) { try { salt = await adapter.moveSalt(cur.runId, cur.turn, move); } catch (e) { const ge = asErr(e); throw new GameError(ge.code, ge.message || MESSAGES[ge.code], () => game.play(move)); } }
      salt = salt || randomSalt();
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
    // user click only: ends a committed turn whose move is lost (the client refuses before the window closes)
    async forfeit(expectedRunId, expectedTurn) { const r = await adapter.forfeit(player, expectedRunId, expectedTurn); cur = { runId: null, turn: null, briefing: null }; return r; },
    // The session key signs the decline. Never called automatically.
    // expectedRunId = the run of the offer the UI is DISPLAYING: a different / closed / expired live offer is refused before any signing.
    // expectedOffer (optional) = the displayed offer: its deadline names the offer inside the run (the Kernel binds a decline to run + deadline).
    async declineRescue(expectedRunId, expectedOffer) {
      const off = await adapter.rescueOffer(player);
      // both the run and the displayed offer's deadline are required (no "decline whatever is live")
      if (!off || !off.offer || off.expired || expectedRunId == null || off.runId !== expectedRunId
        || !expectedOffer || off.deadline !== expectedOffer.deadline) throw new GameError('rescue_stale', 'The rescue offer changed. Look at it again.');
      const r = await adapter.declineRescue(player, expectedRunId, expectedOffer);   // the adapter re-checks run + deadline at the signing boundary
      cur = { runId: null, turn: null, briefing: null };
      return r;
    },
    async recover() {
      if (!adapter.run) return null;
      const r = await adapter.run(player);
      if (r.run && r.run.status && r.run.status !== 'active') return null;      // pending / ended runs are not a turn to resume
      const runId = r.briefing ? r.briefing.runId : r.run && r.run.runId;
      const turn = r.briefing ? r.briefing.turn : r.run && r.run.turn;
      if (runId == null || turn == null) return null;
      cur = { runId, turn, briefing: r.briefing || null };
      // The canonical seal (client sealedMove: this run + this turn, chain-checked) wins; the UI salt cache is only a fallback when NO seal exists.
      // A cache that disagrees with the seal is ignored and reported in game.debug.conflict. Never a guessed hash.
      let sealed = null, cache = null;
      game.debug.conflict = null;
      let m = null;
      if (adapter.sealedMove) m = await adapter.sealedMove(player);   // the canonical seal is read BEFORE the UI cache is touched
      try {                                                          // an unreadable / malformed UI cache is a cache miss, never an error
        const raw = storage.getItem(saltKey(runId, turn));
        const c = raw ? JSON.parse(raw) : null;
        if (c && typeof c.move === 'string' && typeof c.salt === 'string') cache = c;
      } catch (e) { cache = null; }
      {
        if (m && m.runId === runId && m.turn === turn) {
          sealed = { move: m.move, salt: m.salt };
          if (cache && (cache.move !== m.move || cache.salt !== m.salt)) game.debug.conflict = { seal: sealed, cache };
        }
      }
      // committed on chain but no verified seal: NEVER hash an unverified cache (it could be another tab's move); only forfeit can end this turn
      if (!sealed && r.run && r.run.committed === true) { const w = new GameError('seal_missing', MESSAGES.seal_missing); w.runId = runId; w.turn = turn; throw w; }
      // nothing on chain yet and the run may have moved to the derived key since the cache was written (a random salt for a legacy key):
      // the SAME move gets the salt the bound key requires, else commitHash refuses it forever (Codex 8ebf45c7 H)
      if (!sealed && cache && adapter.moveSalt) {
        try { const want = await adapter.moveSalt(runId, turn, cache.move); if (want && String(want).toLowerCase() !== cache.salt.toLowerCase()) cache = { ...cache, salt: want }; }
        catch (e) {   // derived salt unreadable: stop with NO retry closure (it would reuse the stale salt); "Check again" re-runs recover (Codex dc730a37)
          const ge = asErr(e); const w = new GameError(ge.code, ge.message || MESSAGES[ge.code] || MESSAGES.network); w.runId = runId; w.turn = turn; throw w;
        }
      }
      if (!sealed) sealed = cache;
      if (!sealed) return null;
      // real adapter: commit() is idempotent (already:true), so re-run it rather than guess
      return run({ move: sealed.move, salt: sealed.salt, runId, turn, ready: [false, false, false], commitDone: !adapter.ensureReady });
    },
  };
  return game;
}

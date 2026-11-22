// Pure decoding / shaping helpers (no I/O): receipts -> events, chain state -> the UI's JSON shapes. Never invents a field:
// anything the chain cannot give exactly is null and its path is added to `unavailable`.
import { ROOMS, GUARD_NAMES, LETTER, dest3, legalList } from './map.js';

export const TURNS = 24;       // OutguardRules.TURNS
export const MAX_CATCHES = 3;  // OutguardRules.MAX_CATCHES
export const STATUS = ['active', 'escaped', 'caught', 'timeout', 'rescue_pending'];
export const MODES = ['easy', 'medium', 'hard'];
export const PENDING = 4;
const N = (x) => Number(x);

/** ethers Result of Lens.playerView / Engine -> plain numbers/strings. */
export function normView(v, playMode, shownGuard) {
  const r = v.run;
  const run = {
    room: N(r.room), hist: N(r.hist), turn: N(r.turn), catches: N(r.catches), alert: N(r.alert), lock: N(r.lock), stun: N(r.stun),
    pos: [N(r.pos1), N(r.pos2), N(r.pos3)], status: N(r.status), opening: N(r.opening), started: !!r.started, committed: !!r.committed,
    commitBlock: N(r.commitBlock), runId: N(r.runId), brainsSet: N(r.brainsSet),
  };
  return {
    run, playMode: N(playMode), shown: N(shownGuard), revision: N(v.snap.revision), snapMode: N(v.snap.mode),
    legalMoves: N(v.legalMoves), sessionKey: v.sessionKey, keyExpiry: N(v.keyExpiry), keyRunId: N(v.keyRunId), commitHash: v.commitHash,
    readyMask: N(v.readyMask), pendingUntil: N(v.pendingUntil), rescuePrice: v.rescuePrice, rescueRunId: N(v.rescueRunId),
    editionId: N(v.editionId), edition: { rulesVersion: N(v.edition.rulesVersion), brainsSetId: N(v.edition.brainsSetId), rescuePolicy: N(v.edition.rescuePolicy), open: !!v.edition.open, mode: N(v.edition.mode) },
    setOpen: !!v.setOpen, thinkGasFloor: [...v.thinkGasFloor].map((x) => BigInt(x)), gameOpen: !!v.gameOpen, drained: !!v.drained,
  };
}

export const lives = (catches) => Math.max(0, MAX_CATCHES - catches);

/** UI `run` object. status 4 -> 'rescue_pending'. null when the player never started a run. */
export function runInfo(s) {
  if (!s.run.runId) return null;
  const r = s.run;
  return { runId: r.runId, turn: r.turn, status: STATUS[r.status] ?? 'unknown', room: r.room, catches: r.catches, alert: r.alert, lives: lives(r.catches) };
}

/** Lens.briefing result -> the UI briefing B (same keys as ui_fake_server.briefing). */
export function shapeBriefing(s, b) {
  const r = s.run;
  const arrows = [];
  for (let g = 0; g < 4; g++) {
    const a = b.arrows[g];
    if (a.present) arrows.push([g, N(a.room), Number(a.num), Number(a.den)]);
  }
  return {
    pos: [...b.pos].map(N), room: N(b.room), mask: N(b.mask), alert: N(b.alert), lockdown: !!b.lockdown, opening: N(b.opening),
    mode: MODES[N(b.playMode)], shown: N(b.shown) === 3 ? null : N(b.shown), arrows,
    top: [...b.top].map(N), second: [...b.second].map(N), conf: [...b.conf].map(N), T: [...b.T].map(N), confident: [...b.confident].map(Boolean),
    turn: r.turn, turns: TURNS, status: 'active', lives: lives(r.catches), livesMax: MAX_CATCHES, catches: r.catches, runId: r.runId,
    legal: legalList(r.room, r.opening, s.legalMoves), roomName: ROOMS[r.room], guardNames: [...GUARD_NAMES],
  };
}

/** TurnDetail packed word (OutguardEngine.TurnDetail layout). */
export function unpackDetail(p) {
  p = BigInt(p);
  const bits = (lo, n) => Number((p >> BigInt(lo)) & ((1n << BigInt(n)) - 1n));
  const d = {
    turn: bits(0, 8), playMode: bits(8, 2), shown: bits(10, 2), stunNew: [0, 1, 2].map((g) => !!bits(12 + g, 1)),
    catchers: [0, 1, 2, 3].filter((g) => bits(15 + g, 1)), near: !!bits(19, 1), randPlaced: [0, 1, 2, 3].map((g) => !!bits(20 + g, 1)),
    placed: [0, 1, 2, 3].map((g) => bits(24 + 8 * g, 8)), planned: [0, 1, 2].map((g) => bits(56 + 8 * g, 8)),
    topFinal: [0, 1, 2].map((g) => bits(80 + 2 * g, 2)), rolls: [0, 1, 2].map((g) => bits(86 + 17 * g, 17)),
  };
  return d;
}

/**
 * Build the UI `event` for one resolved turn.
 * pre/post: normView() at receiptBlock-1 / receiptBlock. preBrief: shapeBriefing of the pre-turn state (or null).
 * tr: decoded TurnResolved {move,status,room,catches,alert,turn}; detail: unpackDetail() or null (Easy has none).
 * Returns {event, unavailable[]}.
 */
export function buildEvent({ pre, post, tr, detail, preBrief }) {
  const unavailable = [];
  const mode = MODES[pre.playMode];
  const move = LETTER[tr.move];
  const destAttempt = dest3(pre.run.room, tr.move, pre.run.opening);   // TurnResolved.room is the POST-resolution room (Cell after a capture), not the destination
  const caught = post.run.catches > pre.run.catches;
  const lockdownStarted = pre.run.alert < 3 && tr.alert === 3;
  const ev = {
    dest: destAttempt, caught, lockdown_started: lockdownStarted, mode, opening: post.run.opening,
    from: pre.run.room, move, status: STATUS[post.run.status] ?? 'unknown',     // 'rescue_pending' when the catch paused the run
    catches: tr.catches, alert: tr.alert,
    shown: (detail ? detail.shown : pre.shown) === 3 ? null : (detail ? detail.shown : pre.shown),
  };
  // ---- stunned: TurnDetail.stunNew (Medium/Hard) or the post-turn stun mask (Easy: Rules write o.stun = stunNew, cleared on a catch, same thing)
  const stunMask = post.run.stun;
  ev.stunned = detail ? detail.stunNew : [0, 1, 2].map((g) => !!((stunMask >> g) & 1));
  // ---- top_final (a MOVE per guard, as the sim) and T_final (its phase-aware destination)
  let topFinal = null;
  if (detail) topFinal = detail.topFinal;
  else if (preBrief) topFinal = preBrief.top;              // Easy: nothing is hidden or rolled, final top = the shown top
  if (topFinal) {
    ev.top_final = topFinal;
    ev.T_final = topFinal.map((t) => dest3(pre.run.room, t, pre.run.opening));
  } else { ev.top_final = null; ev.T_final = null; unavailable.push('event.top_final', 'event.T_final'); }
  // ---- Medium / Hard: exact facts from TurnDetail
  if (detail) {
    ev.catchers = detail.catchers; ev.near = detail.near;
    const rolls = {};
    detail.rolls.forEach((x, g) => { if (x !== 65536) rolls[g] = x; });
    ev.rolls = rolls;
    const pos = {};
    detail.placed.forEach((x, g) => { if (x !== 255) pos[g] = x; });
    ev.pos = pos;
  } else {
    // Easy: no TurnDetail. catchers / near / rolls cannot be derived exactly (a catch relocates G2, swaps are not stored).
    ev.catchers = null; ev.near = null; ev.rolls = null;
    unavailable.push('event.catchers', 'event.near', 'event.rolls');
    const pos = {};
    const preStun = pre.run.stun;
    const relocated = caught && tr.catches < MAX_CATCHES;      // Rules: a non-terminal catch sends G2 home, so its post position is not where it was placed
    for (let g = 0; g < 3; g++) {
      if ((preStun >> g) & 1) continue;                         // a stunned guard does not move (absent from the sim's `pos`)
      if (g === 1 && relocated) { unavailable.push('event.pos.1'); continue; }
      pos[g] = post.run.pos[g];
    }
    if (pre.run.alert === 3) unavailable.push('event.pos.3');   // G1b has no stored position
    ev.pos = pos;
  }
  ev.swap = null; unavailable.push('event.swap');             // not exposed by any event or view in any mode
  return { event: ev, unavailable };
}

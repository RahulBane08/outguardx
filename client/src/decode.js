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
    readyMask: N(v.readyMask), forecasts: v.forecasts, pendingUntil: N(v.pendingUntil), rescuePrice: v.rescuePrice, rescueRunId: N(v.rescueRunId),
    editionId: N(v.editionId), edition: { rulesVersion: N(v.edition.rulesVersion), brainsSetId: N(v.edition.brainsSetId), rescuePolicy: N(v.edition.rescuePolicy), open: !!v.edition.open, mode: N(v.edition.mode) },
    setOpen: !!v.setOpen, thinkGasFloor: [...v.thinkGasFloor].map((x) => BigInt(x)), gameOpen: !!v.gameOpen, drained: !!v.drained,
  };
}

export const lives = (catches) => Math.max(0, MAX_CATCHES - catches);

/** UI `run` object. status 4 -> 'rescue_pending'. null when the player never started a run. */
export function runInfo(s) {
  if (!s.run.runId) return null;
  const r = s.run;
  return { runId: r.runId, turn: r.turn, status: STATUS[r.status] ?? 'unknown', room: r.room, catches: r.catches, alert: r.alert, lives: lives(r.catches), committed: !!r.committed,
    mode: s.playMode != null ? (MODES[Number(s.playMode)] ?? null) : null };   // the run's own play mode (funding a moved run reserves for it)
}

/** Pick one real cached prediction of the player's move from a hidden, active guard. */
export function selectForecastHint(s, mode, shown) {
  if ((mode !== 1 && mode !== 2) || s.readyMask !== 7 || !s.forecasts) return null;
  let hint = null;
  for (let guard = 0; guard < 3; guard++) {
    if ((mode === 1 && guard === shown) || ((s.run.stun >> guard) & 1)) continue;
    const move = N(s.forecasts.top[guard]);
    const confidence = N(s.forecasts.conf[guard]);
    const room = dest3(s.run.room, move, s.run.opening);
    if (!(s.legalMoves & (1 << move)) || room == null) continue;
    if (!hint || confidence > hint.confidence) hint = { guard, move: LETTER[move], room, confidence };
  }
  return hint;
}

/** Lens.briefing result -> the UI briefing B (same keys as ui_fake_server.briefing). */
export function shapeBriefing(s, b, showForecastHint = false) {
  const r = s.run;
  const arrows = [];
  for (let g = 0; g < 4; g++) {
    const a = b.arrows[g];
    if (a.present) arrows.push([g, N(a.room), Number(a.num), Number(a.den)]);
  }
  const alertMax = s.edition?.rulesVersion === 3 ? 2 : 3;
  const hint = showForecastHint && selectForecastHint(s, N(b.playMode), N(b.shown));
  return {
    ...(hint ? { forecastHint: hint } : {}),
    alertMax,
    pos: [...b.pos].map(N), room: N(b.room), stun: r.stun, mask: N(b.mask), alert: N(b.alert), lockdown: !!b.lockdown, opening: N(b.opening),
    mode: MODES[N(b.playMode)], shown: N(b.shown) === 3 ? null : N(b.shown), arrows,
    top: [...b.top].map(N), second: [...b.second].map(N), conf: [...b.conf].map(N), T: [...b.T].map(N), confident: [...b.confident].map(Boolean),
    turn: r.turn, turns: TURNS, status: 'active', lives: lives(r.catches), livesMax: MAX_CATCHES, catches: r.catches, runId: r.runId,
    legal: legalList(r.room, r.opening, s.legalMoves), roomName: ROOMS[r.room], guardNames: GUARD_NAMES.slice(0, alertMax === 2 ? 3 : 4),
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

/** Explicit markers (never null / 0 / []): UNAVAILABLE = the chain gives no exact value; NOT_APPLICABLE = the mode has no such thing. */
export const UNAVAILABLE = 'unavailable';
export const NOT_APPLICABLE = 'not_applicable';
export const UNKNOWN_ROOM = 'unknown_room';   // placed[g] marker: guard g WAS placed this turn but the chain no longer shows where
export const G1B = 3;                         // lockdown ambusher: has no body position, so it is never a swap guard

/**
 * Swap catchers (sim/modes.py:164-166). Guard g (G1, G2, G3 only; NEVER G1b, index 3) is a swap catcher iff
 *   the player changes room (dest != preRoom), AND g stood in the room the player enters (prePos[g] == dest),
 *   AND g was placed this turn into the room the player leaves (placed[g] == preRoom).
 * placed[g]: a room, null (g not placed this turn: stunned), or UNKNOWN_ROOM. Returns {guards, unknown}; `unknown` = guards whose
 * answer depends on the unknown placement (the two cheap conditions above already hold for them).
 */
export function swapGuards({ preRoom, dest, prePos, placed }) {
  const guards = [], unknown = [];
  if (dest === preRoom) return { guards, unknown };
  for (let g = 0; g < G1B; g++) {
    if (prePos[g] !== dest) continue;
    const p = placed[g];
    if (p === null || p === undefined) continue;
    if (p === UNKNOWN_ROOM) unknown.push(g);
    else if (p === preRoom) guards.push(g);
  }
  return { guards, unknown };
}

/** catchers_mask semantics: guards placed on the destination (endpoint, index 0..3 incl. G1b) plus the swap catchers. Cell Hold is safe under the updated rules. */
export function catcherGuards({ preRoom, dest, prePos, placed, move }) {
  const sw = swapGuards({ preRoom, dest, prePos, placed });
  if (preRoom === 0 && dest === 0 && move === 3) return { ...sw, swap: sw };
  const set = new Set(sw.guards), unknown = new Set(sw.unknown);
  for (let g = 0; g < 4; g++) {
    const p = placed[g];
    if (p === UNKNOWN_ROOM) unknown.add(g);
    else if (p !== null && p !== undefined && p === dest) set.add(g);
  }
  const asc = (a, b) => a - b;
  return { guards: [...set].sort(asc), unknown: [...unknown].sort(asc), swap: sw };
}

/**
 * Build the UI `event` for one resolved turn.
 * pre/post: normView() at receiptBlock-1 / receiptBlock. preBrief: shapeBriefing of the pre-turn state (or null).
 * tr: decoded TurnResolved {runId,move,status,room,catches,alert,turn}; detail: unpackDetail() or null (Easy has none).
 * offered: {runId,turn,catches} of the receipt's RescueOffered or null (turn = the pre-move turn, as TurnResolved.turn); it makes the event status
 * 'rescue_pending' (TurnResolved says CAUGHT even when the catch paused the run, and a same-block payRescue may have re-activated it).
 * If pre is not this turn of this run (pre.run.runId != tr.runId or pre.run.turn != tr.turn) every pre-derived field is UNAVAILABLE.
 * A Medium/Hard run with no TurnDetail gets UNAVAILABLE detail fields, never Easy semantics.
 * status and catches are the TurnResolved log's. If post.run.runId != tr.runId a startRun / payRescue landed in the same block after the
 * reveal: every field that would be read from `post` is UNAVAILABLE and the other run is never decoded.
 * Returns {event, unavailable[], notApplicable[]}.
 */
export function buildEvent({ pre, post, tr, detail, preBrief, offered }) {
  const unavailable = [], notApplicable = [];
  // "the pre snapshot is not this turn of this run": its runId differs from the receipt's, or its turn differs (TurnResolved.turn = the PRE-move turn)
  const preStale = pre.run.runId !== tr.runId || pre.run.turn !== tr.turn;
  // "the receipt holds a RescueOffered for this run at this pre-move turn": the reveal itself paused the run, even if a same-block payRescue re-activated it
  const offeredHere = !!offered && offered.runId === tr.runId && offered.turn === tr.turn;
  // "no TurnDetail and the mode is not Easy (or unknown)": a Medium/Hard run never gets Easy semantics
  const noDetail = !detail && (preStale || pre.playMode !== 0);
  const stale = post.run.runId !== tr.runId;
  const lockdownStarted = pre.run.alert < 3 && tr.alert === 3;
  const mark = (ev, k) => { ev[k] = UNAVAILABLE; unavailable.push('event.' + k); };
  const ev = {
    mode: detail ? MODES[detail.playMode] : (preStale ? UNAVAILABLE : MODES[pre.playMode]), move: LETTER[tr.move],
    status: offeredHere ? 'rescue_pending' : (STATUS[tr.status] ?? 'unknown'),   // TurnResolved.status is CAUGHT even when the catch paused the run (offer logged first)
    catches: tr.catches, alert: tr.alert, turn: tr.turn,
  };
  if (ev.mode === UNAVAILABLE) unavailable.push('event.mode');
  if (preStale) for (const k of ['dest', 'caught', 'lockdown_started', 'from']) mark(ev, k);
  else {
    ev.dest = dest3(pre.run.room, tr.move, pre.run.opening);   // TurnResolved.room is the POST-resolution room (Cell after a capture), not the destination
    ev.caught = tr.catches > pre.run.catches; ev.lockdown_started = lockdownStarted; ev.from = pre.run.room;
  }
  if (detail) ev.shown = detail.shown === 3 ? null : detail.shown;
  else if (preStale) mark(ev, 'shown');
  else ev.shown = pre.shown === 3 ? null : pre.shown;
  const caught = preStale ? null : ev.caught;
  if (stale) { ev.opening = UNAVAILABLE; unavailable.push('event.opening'); } else ev.opening = post.run.opening;
  // ---- stunned: TurnDetail.stunNew (Medium/Hard) or the post-turn stun mask (Easy: Rules write o.stun = stunNew, cleared on a catch, same thing)
  if (detail) ev.stunned = detail.stunNew;
  else if (stale || noDetail) mark(ev, 'stunned');
  else ev.stunned = [0, 1, 2].map((g) => !!((post.run.stun >> g) & 1));
  // ---- top_final (a MOVE per guard, as the sim) and T_final (its phase-aware destination)
  let topFinal = null;
  if (detail) topFinal = detail.topFinal;
  else if (preBrief && !preStale && !noDetail) topFinal = preBrief.top;   // Easy: nothing is hidden or rolled, final top = the shown top
  if (topFinal) {
    ev.top_final = topFinal;
    if (preStale) mark(ev, 'T_final'); else ev.T_final = topFinal.map((t) => dest3(pre.run.room, t, pre.run.opening));
  } else { mark(ev, 'top_final'); mark(ev, 'T_final'); }   // r54: the UNAVAILABLE marker, never a bare null
  if (noDetail) {
    // Medium/Hard (or unknown mode) without its TurnDetail: nothing detail-derived is known, and Easy rules must not be applied
    for (const k of ['catchers', 'near', 'rolls', 'pos', 'swap']) mark(ev, k);
    return { event: ev, unavailable: [...new Set(unavailable)], notApplicable };
  }
  const geo = preStale ? null : { preRoom: pre.run.room, dest: ev.dest, prePos: pre.run.pos };
  if (detail) {
    // ---- Medium / Hard: exact facts from TurnDetail (catchers and near are the chain's own; swap derived from the placed rooms)
    ev.catchers = detail.catchers; ev.near = detail.near;
    const rolls = {};
    detail.rolls.forEach((x, g) => { if (x !== 65536) rolls[g] = x; });
    ev.rolls = rolls;
    const pos = {};
    detail.placed.forEach((x, g) => { if (x !== 255) pos[g] = x; });
    ev.pos = pos;
    if (preStale) mark(ev, 'swap'); else ev.swap = swapGuards({ ...geo, placed: detail.placed.map((x) => (x === 255 ? null : x)) }).guards;
  } else {
    // ---- Easy: no TurnDetail. placed[g] = the post position of a guard that was not stunned before the turn.
    // A non-terminal catch writes G2's home over its post position (sim/modes.py: newpos[G2] = g2_home), so G2's placement is gone.
    const relocated = caught && tr.catches < MAX_CATCHES;
    const pos = {};
    const placed = [null, null, null, null];
    for (let g = 0; g < 3; g++) {
      if ((pre.run.stun >> g) & 1) continue;                     // a stunned guard does not move (not placed, absent from the sim's `pos`)
      if (stale || (g === 1 && relocated)) { placed[g] = UNKNOWN_ROOM; if (!stale) unavailable.push('event.pos.1'); continue; }
      placed[g] = post.run.pos[g]; pos[g] = post.run.pos[g];
    }
    if (pre.run.alert === 3) { placed[G1B] = UNKNOWN_ROOM; unavailable.push('event.pos.3'); }   // lockdown: G1b is placed but has no stored position
    if (stale) { ev.pos = UNAVAILABLE; unavailable.push('event.pos'); } else ev.pos = pos;
    // swap and catchers: swap catchers are always caught, so no catch means both are exactly empty
    if (!caught) { ev.swap = []; ev.catchers = []; }
    else {
      const cg = catcherGuards({ ...geo, placed });
      if (cg.swap.unknown.length) { ev.swap = UNAVAILABLE; unavailable.push('event.swap'); } else ev.swap = cg.swap.guards;
      if (cg.unknown.length) { ev.catchers = UNAVAILABLE; unavailable.push('event.catchers'); } else ev.catchers = cg.guards;
    }
    // near (sim/modes.py:170): not caught, G1's forecast confident, the move == G1's final top move, G1 placed (not stunned before the turn)
    if (caught) ev.near = false;
    else if (preBrief && preBrief.confident && preBrief.top) ev.near = !!preBrief.confident[0] && tr.move === preBrief.top[0] && !(pre.run.stun & 1);
    else { ev.near = UNAVAILABLE; unavailable.push('event.near'); }   // input not observed: G1's confidence / top (the pre-turn briefing)
    ev.rolls = NOT_APPLICABLE; notApplicable.push('event.rolls');      // Easy has no hide roll (the placement roll is not this field)
  }
  return { event: ev, unavailable: [...new Set(unavailable)], notApplicable };
}

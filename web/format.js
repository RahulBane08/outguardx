import { dest, GUARD_NAMES } from "../client/src/map.js";

// format.js - pure display helpers for reveal events (no DOM; unit-tested in test/headless.mjs).
// The chain adapter marks fields it cannot give: 'unavailable' (not recorded on chain) and 'not_applicable' (the mode has no such thing, e.g. Easy rolls).
// A marker must NEVER be rendered as a number or a room.
export const UNAVAILABLE = "unavailable";
export const NOT_APPLICABLE = "not_applicable";
export const isMarker = (v) => v === UNAVAILABLE || v === NOT_APPLICABLE;
export const MARKER_TITLE = "not recorded on chain";

/** {text, title?} for a marker, null for a real value. */
export function markerView(v) {
  if (v === UNAVAILABLE) return { text: "-", title: MARKER_TITLE };
  if (v === NOT_APPLICABLE) return { text: "n/a" };
  return null;
}
/** Field to text: markers become "-" / "n/a", real values go through `f` (default String). */
export const fieldText = (v, f = String) => (markerView(v) ? markerView(v).text : f(v));

/** Index list from an event field: undefined/null/marker -> [], bool mask -> indexes, array -> itself, scalar -> [scalar]. */
export const idxs = (x) =>
  x == null || isMarker(x) ? [] : Array.isArray(x) ? (x.every((v) => typeof v === "boolean") ? x.map((v, i) => (v ? i : -1)).filter((i) => i >= 0) : x.filter((v) => !isMarker(v))) : [x];

/** A real room id (number) or null. Never a marker, never a string. */
export const roomId = (v) => (typeof v === "number" && Number.isFinite(v) ? v : null);

/** Room name for a field that may be a marker: "-" for unavailable, "n/a" for not_applicable, "?" for an unknown id. */
export const roomText = (names, v) => (markerView(v) ? markerView(v).text : roomId(v) == null ? "?" : names[v] ?? "?");

/** What a hidden guard g picked this turn, shown on its tag after the flip.
 *  E.T_final holds the guard's destination ROOM; E.top_final holds its MOVE id (0..3 = A/R/S/H), never a room. */
export function guessView(E, g, names) {
  const T = E && E.T_final;
  if (T == null) return null;
  if (isMarker(T)) return { text: `→ ${markerView(T).text}`, title: markerView(T).title };
  const v = T[g];
  if (v == null) return null;
  if (isMarker(v)) return { text: `→ ${markerView(v).text}`, title: markerView(v).title };
  const r = roomId(v);
  return r == null ? null : { text: `→ ${names[r] ?? "?"}` };
}

/** Wei string -> decimal OKB text, trimmed (4 places max). */
export function weiText(wei) {
  let w;
  try { w = BigInt(wei); } catch (e) { return "?"; }
  const whole = w / 10n ** 18n, frac = (w % 10n ** 18n).toString().padStart(18, "0").slice(0, 4).replace(/0+$/, "");
  return frac ? `${whole}.${frac}` : String(whole);
}

// ---------------------------------------------------------------- display names
export const GUARD_NAME = GUARD_NAMES;
export const PRISONER = "Michael";
export const gname = (i) => GUARD_NAME[i] ?? `G${+i + 1}`;
export const lifeWord = (n) => `${n} ${n === 1 ? "life" : "lives"}`;

export function guardStunned(briefing, guard) {
  return guard < 3 && Boolean((briefing.stun ?? 0) & (1 << guard));
}

export function guardPlanText(briefing, guard, arrow, names) {
  if (guardStunned(briefing, guard)) return "Stunned · skips this turn";
  if (!arrow) {
    const current = names[briefing.pos?.[guard]];
    return current ? `${current} · next move hidden` : "Next move hidden";
  }
  const odds = `${Math.round((arrow.num / arrow.den) * 100)}% placement`;
  if (arrow.room === briefing.pos?.[guard]) return `Plans to stay · ${odds}`;
  return `→ ${names[arrow.room] ?? "?"}, ${odds}`;
}

export function gateAction(room, opening, move) {
  if (move !== "A" || (room !== 6 && room !== 7)) return null;
  if (opening === true || opening === 1) return "Exit through the gate";
  return opening === false || opening === 0 ? "Open gate" : null;
}

/** Lines of the result card: [{t, title?}]. A marker field never prints as a number or room, and "Clean move" is only for a KNOWN clean result. */
export function cardLines(E, R, names = [], fromRoom) {
  const L = [];
  const mk = (t, title) => L.push(title ? { t, title } : { t });
  if (fromRoom === 0 && E.move === "H" && E.dest === 0 && E.caught === false) mk("You held in the Cell. No life lost.");
  const c = idxs(E.catchers);
  const known = !markerView(E.dest) && !markerView(E.catchers) && !markerView(E.stunned) && !markerView(E.caught) && E.caught !== undefined && E.catchers !== undefined && E.stunned !== undefined;
  if (E.caught === true || c.length) {
    const left = R.lives ?? 0;
    const who = c.length ? c.map(gname).join(" and ") : "a guard";
    const swaps = idxs(E.swap);
    const room = roomId(E.dest) == null ? null : names[E.dest];
    const endpoint = Array.isArray(E.swap) && (!swaps.length || c.some((g) => !swaps.includes(g)));
    const reason = swaps.length
      ? endpoint && room ? `Caught in the ${room} and crossing paths` : "Caught crossing paths"
      : endpoint && room ? `Caught in the ${room}` : "Caught";
    mk(`${reason} by ${who}. ` + (left > 0 ? `Back to the Cell, ${lifeWord(left)} left` : "No lives left"), markerView(E.catchers) ? markerView(E.catchers).title : undefined);
  } else if (markerView(E.catchers)) mk(`Caught by: ${markerView(E.catchers).text}`, markerView(E.catchers).title);
  const exit = names[R.room];
  if (R.status === "escaped") L.unshift({ t: exit ? `Escaped through the ${exit}` : `${PRISONER} reached the gate` });
  else if (fromRoom === 0 && E.move === "H" && E.caught === false &&
      E.pos && !markerView(E.pos) && Object.values(E.pos).includes(0)) {
    mk("A guard entered while you held.");
  }
  if (markerView(E.dest)) mk(`Moved to: ${markerView(E.dest).text}`, markerView(E.dest).title);
  if ((E.opening === true || E.opening === 1) && R.status === "active") mk("Gate open. Advance again to escape.");
  if (!L.length && known) mk("Clean move");
  if (markerView(E.stunned)) mk(`Stunned: ${markerView(E.stunned).text}`, markerView(E.stunned).title);
  else idxs(E.stunned).forEach((i) => mk(`${gname(i)} stunned`));
  if (E.lockdown_started === true) mk("Lockdown: G1b joins");

  if (!L.length) mk("Move resolved");
  return L;
}

/** What the UI does after a revealed turn, by the RUN status first (never by the briefing alone):
 *  render the next briefing / retry prep (active run, briefing missing) / rescue panel / end screen / re-read the live run. */
export function nextStep(R, Bn) {
  const st = R && R.status;
  if (st === "active") return Bn && Bn.status === "active" ? "render" : "prep";
  if (st === "rescue_pending") return "rescue";
  if (st === "escaped" || st === "caught" || st === "timeout") return "end";
  return "reload";
}

/** The ONE live-state dispatcher input (boot, stale reveal, rescue transitions): from adapter.run() = {run, briefing} to a screen.
 *  run: playable run screen | prep: active but preparing (retry prep) | rescue: panel for THAT run | end: ended run | start: nothing to resume. */
export function liveStep(live) {
  const R = live && live.run, B = live && live.briefing;
  if (!R) return "start";
  if (R.status === "active") return B && B.status === "active" ? "run" : "prep";
  if (R.status === "rescue_pending") return "rescue";
  if (R.status === "escaped" || R.status === "caught" || R.status === "timeout") return "end";
  return "start";
}

/** Run a live-state read; a failure goes to onFail (the visible read-only Retry) and is never swallowed. */
export async function guarded(fn, onFail) {
  try { return await fn(); } catch (e) { onFail(e); }
}

/** Public one-turn reach over the House doors, independent of guard forecasts. */
export function reachableGuards(briefing, room) {
  if (!Number.isInteger(room) || room < 0 || room > 9) return [];
  return [0, 1, 2].filter(g => {
    const current = briefing.pos?.[g];
    if (!Number.isInteger(current) || current < 0 || current > 9 || guardStunned(briefing, g)) return false;
    return current === room || ["A", "R", "S"].some(move => dest(current, move) === room || dest(room, move) === current);
  });
}

export function typicalTurnRange(samples) {
  const turns = samples.filter(turn => Number.isInteger(turn) && turn > 0).sort((a, b) => a - b);
  if (turns.length < 10) return null;
  const last = turns.length - 1;
  return [turns[Math.floor(last / 4)], turns[Math.ceil(last * 3 / 4)]];
}

// ---------------------------------------------------------------- S34 winning streaks + top-10 boards (no DOM)
const MODE_NAME = { easy: "Easy", medium: "Medium", hard: "Hard" };
const sameAddr = (a, b) => typeof a === "string" && typeof b === "string" && a.toLowerCase() === b.toLowerCase();
/** 255 is stored as "255 or more" */
export const streakText = (n) => (n >= 255 ? "255+" : String(n));

/** Where `player` is on `board` ({entries: [{rank, player, score}]}) and where a streak of `score` would put them. The Kernel's rule:
 *  only a strict new personal best (score > best) is offered; it goes behind every OTHER entry with score >= it; 10 ahead = not on it. */
export function boardRank(board, player, score, best) {
  // an unreadable board says nothing (never "#1"); rows that are not {player, score} are ignored (adapter data is untrusted)
  if (!Array.isArray(board?.entries)) return { listed: null, wouldBe: null };
  const entries = board.entries.filter((e) => e && typeof e === "object" && typeof e.player === "string" && Number.isInteger(e.score) && Number.isInteger(e.rank));
  const me = entries.find((e) => sameAddr(e.player, player));
  const listed = me ? me.rank : null;
  let wouldBe = null;
  if (Number.isInteger(score) && Number.isInteger(best) && score > best) {
    const ahead = entries.filter((e) => !sameAddr(e.player, player) && e.score >= score).length;
    if (ahead < 10) wouldBe = ahead + 1;
  }
  return { listed, wouldBe };
}

/** The revenue line on the bribe screen, or null (no streak to lose). cur = the streak this run would continue; price = OKB text.
 *  The rank shows only when the player is on the board, or when the next escape would put them on it. */
export function bribeStreakLine(mode, cur, price, board, player, best) {
  if (!Number.isInteger(cur) || cur < 1) return null;
  const m = MODE_NAME[mode] || mode;
  const r = boardRank(board, player, Math.min(255, cur + 1), best);
  const rank = r.wouldBe != null && (r.listed == null || r.wouldBe < r.listed) ? ` (next escape: #${r.wouldBe} on the ${m} board)`
    : r.listed != null ? ` (#${r.listed} on the ${m} board)` : "";
  return `Your ${streakText(cur)}-win ${m} streak ends here. Pay ${price} OKB to keep it alive${rank}.`;
}

/** End screen: "Easy streak 3 · best 5 · #2 on the board" (rank only when listed). */
export function endStreakLine(mode, s, board, player) {
  if (!s || !Number.isInteger(s.cur) || !Number.isInteger(s.best)) return null;
  const r = boardRank(board, player, s.cur, s.best);
  return [`${MODE_NAME[mode] || mode} streak ${streakText(s.cur)}`, `best ${streakText(s.best)}`, ...(r.listed != null ? [`#${r.listed} on the board`] : [])].join(" · ");
}

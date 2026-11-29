// The map is NOT on chain. HOUSE constants below are copied from the sim (single source: outguardx-ui/sim/maps.py HOUSE,
// the same map OutguardRules.MOVES encodes). test/unit/map.test.mjs checks them three ways: (1) against the MOVES nibbles parsed from
// contracts/src/OutguardRules.sol, (2) against Rules.REACH/DIST-free door table, (3) against a golden legal table dumped from the fake server.
// Rooms 6 / 7 keep their rules-reference names ("West/East Stairs", also in the contract test vectors); the page SHOWS them as
// "West Room" / "East Room" (web/app.js loadMap). The map has ONE one-way door: Yard -> Office (Side); nothing leads back from the
// Office to the Yard (the Office's three doors go to West Room, Engine Room, East Room). Guards walk it both ways.
export const ROOMS = ['Cell', 'Hall', 'Kitchen', 'Engine Room', 'Yard', 'Office', 'West Stairs', 'East Stairs', 'West Gate', 'East Gate'];
export const EXITS = [8, 9];
export const START = 0;
export const GUARD_NAMES = ['G1', 'G2', 'G3', 'G1b'];

// Move ids on chain: A=0 R=1 S=2 H=3 (OutguardRules). UI letters: A Advance, S Side, R Retreat, H Hold.
export const MOVE_ID = { A: 0, R: 1, S: 2, H: 3 };
export const LETTER = ['A', 'R', 'S', 'H'];
// The UI lists legal moves in this order (ui_fake_server.legal: 'ASRH').
export const UI_ORDER = ['A', 'S', 'R', 'H'];

// non-exit room -> {A,R,S} destination (maps.py HOUSE). H stays put (illegal on the stairs rooms 6, 7).
const DOORS = {
  0: { A: 1, S: 2 },
  1: { A: 3, R: 0, S: 2 },
  2: { A: 4, R: 0, S: 1 },
  3: { A: 6, R: 1, S: 5 },
  4: { A: 7, R: 2, S: 5 },
  5: { A: 6, R: 3, S: 7 },
  6: { A: 8, R: 3, S: 5 },
  7: { A: 9, R: 4, S: 5 },
};
export const STAIRS = [6, 7];

/** Destination of `move` (letter or id) from `room`, null if illegal. Mirrors OutguardRules.dest. */
export function dest(room, move) {
  const l = typeof move === 'number' ? LETTER[move] : move;
  if (room >= 8 || !(l in MOVE_ID)) return null;
  if (l === 'H') return STAIRS.includes(room) ? null : room;
  const d = DOORS[room][l];
  return d === undefined ? null : d;
}
/** Phase-aware destination (OutguardRules.dest3 / hive3.dest3): the first A on a stairs room stays put until the gate opens. */
export function dest3(room, move, opening) {
  const l = typeof move === 'number' ? LETTER[move] : move;
  if (l === 'A' && STAIRS.includes(room) && !opening) return room;
  return dest(room, l);
}
export function legalMask(room) {
  let m = 0;
  for (const l of Object.keys(MOVE_ID)) if (dest(room, l) !== null) m |= 1 << MOVE_ID[l];
  return m;
}
/** UI `legal` list for a room/opening, restricted to the contract's own legal bitmask. */
export function legalList(room, opening, mask) {
  const out = [];
  for (const l of UI_ORDER) {
    if (!((mask >> MOVE_ID[l]) & 1)) continue;
    const d = dest3(room, l, opening);
    if (d === null) continue;
    out.push({ move: l, dest: d, destName: ROOMS[d] });
  }
  return out;
}
export const mapInfo = () => ({ rooms: [...ROOMS], exits: [...EXITS], start: START });

// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title OutguardRules
/// @notice Pure rules of OutguardX (house map only), a line-by-line port of the Python reference
///         hive6.resolve(M, st, nb, cs, move, seed, P, brain=M0, planner='hive3').
///         Rooms: 0 Cell 1 Hall 2 Kitchen 3 Engine 4 Yard 5 Office 6 WestStairs 7 EastStairs 8 WestGate 9 EastGate.
///         Moves: 0 A, 1 R, 2 S, 3 H.  Status: 0 ACTIVE 1 ESCAPED 2 CAUGHT 3 TIMEOUT.
///         Guards: 0 G1 (ambusher), 1 G2 (chaser), 2 G3 (patroller), 3 G1b (lockdown-only, no body).
///         Notebooks nb[g]: 2-bit saturating counters, 8 bits (4 moves) per context, move m at bits 8*ctx+2m.
///           G1 ctx = hist (16)   G2 ctx = room*4 + last move (32)   G3 ctx = last move (4)
///         Play modes (Rules v4, PRISON-GAME.md 16.10, mirror of sim/modes.py): resolveModes(..., playMode, shown) with playMode 0 Easy,
///         1 Medium, 2 Hard (NOT the Engine's execution mode). Easy is bit-identical to the pre-v4 rules.
library OutguardRules {
    error IllegalMove(uint8 room, uint8 move);
    /// run is not ACTIVE, or `opening` is set away from a stairs room (the Python asserts)
    error BadState();
    /// a chip output field (top, second or conf) is above 3
    error BadChipOutput(uint8 top, uint8 second, uint8 conf);
    /// the chip's G2 top move is not legal in the current room
    error IllegalG2Top(uint8 room, uint8 top);
    /// the chip's top move for `guard` is not legal in the current room (resolveWithChips)
    error IllegalChipTop(uint8 guard, uint8 room, uint8 top);

    /// playMode is above 2 (0 Easy, 1 Medium, 2 Hard)
    error BadPlayMode(uint8 playMode);
    /// `shown` is not what shownGuard allows: Easy/Hard need 3 (none); Medium needs a non-stunned guard 0..2, or 3 only when all three are stunned
    error BadShown(uint8 playMode, uint8 shown);
    /// a hidden confident guard rolled onto its SECOND move and that move is not legal in this room (only a chip can output one)
    error IllegalRolledSecond(uint8 guard, uint8 room, uint8 second);

    uint8 internal constant NONE = 255;
    /// shownGuard result / resolveModes input meaning "no arrow is shown"
    uint8 internal constant SHOWN_NONE = 3;
    /// roll word meaning "this guard did not roll" (xv words 1..3)
    uint32 internal constant NO_ROLL = 65536;
    /// length of the extension words returned by resolveModes (see resolveModes)
    uint256 internal constant XV_LEN = 14;
    uint8 internal constant ACTIVE = 0;
    uint8 internal constant ESCAPED = 1;
    uint8 internal constant CAUGHT = 2;
    uint8 internal constant TIMEOUT = 3;

    uint256 internal constant Q_AMB = 3277; // G1 random share when confident
    uint256 internal constant Q_IDLE = 3277; // G1 random share when unsure
    uint256 internal constant Q_GUARD = 29491; // G2 / G3
    uint256 internal constant Q_AMB2 = 8192; // G1b
    uint8 internal constant TURNS = 24;
    uint8 internal constant MAX_CATCHES = 3;
    uint8 internal constant LOCK_TURNS = 4;
    uint8 internal constant G2_HOME = 5;
    uint256 internal constant G2 = 1; // guard index the chip may override

    /// nibble (room*3 + m), m = A,R,S: destination room, 0xF = illegal. (Hide is handled in code.)
    uint256 internal constant MOVES = 0x5495387365275161042032f1;
    /// 16 bits per room (room 0 lowest): bitmask of REACH[room] = neighbours over any move edge, both ways, + itself.
    uint256 internal constant REACH = 0x0000_0280_0140_02b0_0168_00f8_00b4_006a_0017_000f_0007;
    /// DIST[target*10 + x]: BFS distance over the undirected guard graph.
    bytes internal constant DIST =
        hex"00010102020303030404010001010202020303040101000201020302040302010200020101020203020201020001020103020302020101000101020203020301020100020103030302020101020003010403040203020103000404040303020203010400";
    /// Guard 1 exit-to-exit cycle and Guard 3 interior patrol (waypoints).
    bytes internal constant G1_CYCLE = hex"0806050709070506";
    bytes internal constant G3_PATROL = hex"030605070405";

    /// 21-field mirror of the vector `state` encoding (all uint8; stun_* and opening are 0/1).
    struct State {
        uint8 room;
        uint8 hist; // (prev << 2) | last, run starts at 15
        uint8 turn;
        uint8 catches;
        uint8 alert; // 0..3, 3 = lockdown
        uint8 lock;
        uint8 stun1;
        uint8 stun2;
        uint8 stun3;
        uint8 pos1;
        uint8 pos2;
        uint8 pos3;
        uint8 w1;
        uint8 w3;
        uint8 status;
        uint8 opening;
        uint8 last4Len;
        uint8 l0; // last4, oldest first; unused tail = 0
        uint8 l1;
        uint8 l2;
        uint8 l3;
    }

    // ------------------------------------------------------------------ map

    function isStairs(uint8 room) internal pure returns (bool) {
        return room == 6 || room == 7;
    }

    /// Destination of `move` from `room`, NONE if illegal. Hide stays put, illegal on the stairs.
    function dest(uint8 room, uint8 move) internal pure returns (uint8) {
        // "no moves from an exit room or with a move id above 3" -> reads room, move -> branch -> exit room 8 => NONE
        if (room >= 8 || move > 3) return NONE;
        // "Hide keeps you in place, except on the stairs where it is illegal" -> reads room -> branch
        // -> Hide in room 3 => 3; Hide in room 6 => NONE
        if (move == 3) return isStairs(room) ? NONE : room;
        uint8 n = uint8((MOVES >> (4 * (uint256(room) * 3 + move))) & 0xF);
        // "nibble 0xF means no such door" -> reads n -> branch -> Cell(0) + R(1): n=15 => NONE
        return n == 0xF ? NONE : n;
    }

    /// Phase-aware destination (hive3.dest3): the first A on a stairs room stays put (opening the gate).
    function dest3(uint8 room, uint8 move, uint8 opening) internal pure returns (uint8) {
        // "the first A on the stairs (gate not yet open) stays on the stairs" -> reads move, room, opening
        // -> branch -> West Stairs(6), A, opening=0 => stays 6; opening=1 => 8 (West Gate)
        if (move == 0 && isStairs(room) && opening == 0) return room;
        return dest(room, move);
    }

    function legalMask(uint8 room) internal pure returns (uint8 mask) {
        for (uint8 m = 0; m < 4; m++) {
            if (dest(room, m) != NONE) mask |= uint8(1 << m);
        }
    }

    // ------------------------------------------------------------------ brain

    /// ref.predict: rank key = (legal << 2 | counter), ties to the lower move; conf = (c[top]-c[second]) mod 4.
    function _predict(uint256 counters, uint256 ctx, uint8 mask)
        private
        pure
        returns (uint8 top, uint8 second, uint8 conf)
    {
        uint256[4] memory c;
        uint256[4] memory key;
        for (uint256 m; m < 4; m++) {
            c[m] = (counters >> (8 * ctx + 2 * m)) & 3;
            key[m] = (((mask >> m) & 1) << 2) | c[m];
        }
        uint256 best;
        bool have;
        for (uint256 m; m < 4; m++) {
            // "a strictly higher key wins, so on a tie the lower move index stays on top" -> reads key[m] vs best
            // -> branch -> keys [4,6,5,0] : m=1 (6) beats m=0 (4)
            if (!have || key[m] > best) {
                best = key[m];
                top = uint8(m);
                have = true;
            }
        }
        have = false;
        for (uint256 m; m < 4; m++) {
            // "skip the top move" -> reads m vs top -> branch
            if (m == top) continue;
            if (!have || key[m] > best) {
                best = key[m];
                second = uint8(m);
                have = true;
            }
        }
        conf = uint8((c[top] + 4 - c[second]) & 3);
    }

    /// ref.learn: played move +1 (max 3), every other move -1 (min 0), inside the context byte.
    function _learn(uint256 counters, uint256 ctx, uint8 move) private pure returns (uint256) {
        for (uint256 m; m < 4; m++) {
            uint256 sh = 8 * ctx + 2 * m;
            uint256 v = (counters >> sh) & 3;
            uint256 nv;
            // "the played move goes up by one but never above 3" -> reads m vs move, v -> branch
            // -> played, v=3 => 3 ; v=1 => 2
            if (m == move) nv = v < 3 ? v + 1 : 3;
            // "every other move goes down by one but never below 0" -> reads v -> branch
            // -> other, v=0 => 0 ; v=2 => 1
            else nv = v > 0 ? v - 1 : 0;
            counters = (counters & ~(uint256(3) << sh)) | (nv << sh);
        }
        return counters;
    }

    function _ctx(uint256 g, uint8 hist, uint8 room) private pure returns (uint256) {
        if (g == 0) return hist;
        if (g == 1) return uint256(room) * 4 + (hist & 3);
        return hist & 3;
    }

    // ------------------------------------------------------------------ planner helpers

    function _reach(uint8 room) private pure returns (uint256) {
        return (REACH >> (16 * uint256(room))) & 0xFFFF;
    }

    function _popcount(uint256 x) private pure returns (uint256 n) {
        while (x != 0) {
            x &= x - 1;
            n++;
        }
    }

    /// n-th (0-based) set bit of `mask`, counting from the lowest room id (= options sorted ascending).
    function _nth(uint256 mask, uint256 n) private pure returns (uint8) {
        for (uint8 x = 0; x < 10; x++) {
            if ((mask >> x) & 1 == 1) {
                if (n == 0) return x;
                n--;
            }
        }
        revert BadState(); // unreachable: n < popcount(mask)
    }

    /// hive2.choose: nearest to target among REACH[p] minus reserved, ties to the lowest room id; none -> stay.
    function _choose(uint8 p, uint8 target, uint256 reserved) private pure returns (uint8) {
        uint256 opts = _reach(p) & ~reserved;
        // "if every reachable room is already reserved, the guard stays where it is" -> reads opts
        // -> branch (not a revert) -> guard in 0 with {0,1,2} all reserved => stays 0
        if (opts == 0) return p;
        uint8 best = NONE;
        uint8 bestD = 255;
        for (uint8 x = 0; x < 10; x++) {
            if ((opts >> x) & 1 == 1) {
                uint8 d = uint8(DIST[uint256(target) * 10 + x]);
                // "strictly nearer wins, so equal distance keeps the lower room id" -> reads d vs bestD
                // -> branch -> target 5, candidates 3 (d=2) and 6 (d=1): 6 wins
                if (d < bestD) {
                    bestD = d;
                    best = x;
                }
            }
        }
        return best;
    }

    // ------------------------------------------------------------------ resolve

    /// Working variables of one resolve (kept in memory to stay under the stack limit).
    struct W {
        uint8 room;
        uint8 move;
        uint8 d; // phase-aware destination
        uint8 mask;
        uint8 thr;
        uint8[3] top;
        uint8[3] second;
        uint8[3] conf;
        bool[3] speaks;
        uint8[3] T;
        uint8[3] pos;
        bool[3] stunOld;
        bool[4] present;
        uint8[4] planned;
        uint16[4] q;
        uint16[4] optMask;
        uint8[4] placed;
        bool[4] rand;
        bool[3] stunNew;
        bool caught;
        bool near;
        bool noAmbush;
        uint8 ovMask; // bit g set = guard g's M0 view is replaced by the chip's (0 on plain resolve)
        uint8[3] ovTop;
        uint8[3] ovSecond;
        uint8[3] ovConf;
        // ---- play modes (S6b). top/T above stay the PRE-roll view (events, speaks); the finals feed stun/near.
        uint8 playMode;
        uint8 shown; // 0..2, 3 = none
        uint8[3] topF; // final top move after the hide roll (== top when not rolled / Easy)
        uint8[3] TF; // final forecast room (== T when not rolled / Easy)
        uint8[3] p1; // pass-1 planned room per guard, NONE = stunned
        uint32[3] rolls; // hide roll r per hidden confident guard, NO_ROLL = did not roll
    }

    /// @notice One turn. Pure port of hive6.resolve (M0 brain, hive3 planner, default params).
    /// @return o the state after the move
    /// @return nbAfter notebooks after learning
    /// @return ev 55 event words, same layout as the vector `events`
    function resolve(State memory s, uint256[3] memory nb, uint8 move, uint256 seed)
        internal
        pure
        returns (State memory o, uint256[3] memory nbAfter, uint256[55] memory ev)
    {
        uint8[3] memory z;
        (o, nbAfter, ev,) = _entry(s, nb, move, seed, 0, z, z, z, 0, SHOWN_NONE, false);
    }

    /// @notice Same as resolve, but G2's (top, second, conf) come from a trained chip instead of M0.
    /// @dev Replaces G2's M0 view right after _predict, before speaks / T / events / planner read it.
    function resolveWithG2(
        State memory s,
        uint256[3] memory nb,
        uint8 move,
        uint256 seed,
        uint8 g2Top,
        uint8 g2Second,
        uint8 g2Conf
    ) internal pure returns (State memory o, uint256[3] memory nbAfter, uint256[55] memory ev) {
        // "every chip output field is a 2-bit value, at most 3" -> reads g2Top, g2Second, g2Conf
        // -> revert BadChipOutput -> top 0, second 1, conf 4 => revert BadChipOutput(0,1,4); 3,2,3 => ok
        if (g2Top > 3 || g2Second > 3 || g2Conf > 3) revert BadChipOutput(g2Top, g2Second, g2Conf);
        // "the chip's top move must be legal in this room" -> reads legalMask(s.room) bit g2Top
        // -> revert IllegalG2Top -> Hide(3) on stairs 6 (mask 0b0111) => revert IllegalG2Top(6,3); Hide in Hall => ok
        if ((legalMask(s.room) >> g2Top) & 1 == 0) revert IllegalG2Top(s.room, g2Top);
        uint8[3] memory t = [uint8(0), 0, 0];
        uint8[3] memory sc = [uint8(0), 0, 0];
        uint8[3] memory c = [uint8(0), 0, 0];
        t[G2] = g2Top;
        sc[G2] = g2Second;
        c[G2] = g2Conf;
        (o, nbAfter, ev,) = _entry(s, nb, move, seed, uint8(1 << G2), t, sc, c, 0, SHOWN_NONE, false);
    }

    /// @notice Same as resolve, but G1, G2 and G3 all take (top, second, conf) from chips instead of M0.
    /// @dev All three M0 views are replaced at once, right after _predict, before speaks / T / events / planner
    ///      read them. G1b (index 3) has no view and is untouched.
    function resolveWithChips(
        State memory s,
        uint256[3] memory nb,
        uint8 move,
        uint256 seed,
        uint8[3] memory top,
        uint8[3] memory second,
        uint8[3] memory conf
    ) internal pure returns (State memory o, uint256[3] memory nbAfter, uint256[55] memory ev) {
        _checkChips(s, top, second, conf);
        (o, nbAfter, ev,) = _entry(s, nb, move, seed, 7, top, second, conf, 0, SHOWN_NONE, false);
    }

    /// Execution-mode entry (house M0 or chips) at playMode 0 (Easy): exactly resolveModes(..., 0, SHOWN_NONE) without the extension words.
    function resolveMode(
        State memory s,
        uint256[3] memory nb,
        uint8 move,
        uint256 seed,
        bool chips,
        uint8[3] memory top,
        uint8[3] memory second,
        uint8[3] memory conf
    ) internal pure returns (State memory o, uint256[3] memory nbAfter, uint256[55] memory ev) {
        (o, nbAfter, ev,) = resolveModes(s, nb, move, seed, chips, top, second, conf, 0, SHOWN_NONE);
    }

    /// @notice THE entry point for a caller that runs every mode (the Engine): execution mode (chips false = house M0, top/second/conf
    ///         ignored; true = chip forecasts, checked) x playMode (0 Easy, 1 Medium, 2 Hard; Rules v4 H1-H5).
    /// @dev PRECONDITION (chips = true, Codex r24): the caller supplies, per guard, a LEGAL top and a LEGAL SECOND move for the current room
    ///      (`legalMask`), distinct whenever the room offers two or more moves. The library checks only that each field is <= 3 and the TOP is
    ///      legal (_checkChips); an illegal second is rejected only if a hidden confident guard ROLLS onto it (IllegalRolledSecond) and is otherwise
    ///      accepted (in lockdown G1's second feeds G1b without a roll: its target becomes NONE). Production never violates this: Brains.think reverts
    ///      BadChipOutput for an illegal top, an illegal second or top == second before caching (OutguardBrains.sol think), so no such forecast can
    ///      reach the Engine (tested: OutguardModesChips.t.sol).
    ///      `shown` is an INPUT (the Engine computes it with shownGuard from stored state): 0..2, or SHOWN_NONE (3). Validated: BadPlayMode
    ///      above 2; BadShown unless shown is what shownGuard could return (Easy/Hard: 3; Medium: a non-stunned guard, or 3 iff all stunned).
    ///      playMode 0 is bit-identical to the old resolveMode (the vectors rules.json / rules3*.json / p4_*.json still pass).
    ///      xv extension words: [0] shown, [1..3] hide rolls (NO_ROLL = did not roll), [4..6] top moves after the roll,
    ///      [7..9] T rooms after the roll, [10..12] pass-1 planned rooms (NONE = stunned), [13] playMode.
    ///      ev stays the 55 old words with PRE-roll top/second/conf/speaks/T and the FINAL plan / placements.
    function resolveModes(
        State memory s,
        uint256[3] memory nb,
        uint8 move,
        uint256 seed,
        bool chips,
        uint8[3] memory top,
        uint8[3] memory second,
        uint8[3] memory conf,
        uint8 playMode,
        uint8 shown
    ) internal pure returns (State memory o, uint256[3] memory nbAfter, uint256[55] memory ev, uint256[XV_LEN] memory xv) {
        return resolveModes(s, nb, move, seed, chips, top, second, conf, playMode, shown, false);
    }

    function resolveModes(
        State memory s,
        uint256[3] memory nb,
        uint8 move,
        uint256 seed,
        bool chips,
        uint8[3] memory top,
        uint8[3] memory second,
        uint8[3] memory conf,
        uint8 playMode,
        uint8 shown,
        bool noAmbush
    ) internal pure returns (State memory o, uint256[3] memory nbAfter, uint256[55] memory ev, uint256[XV_LEN] memory xv) {
        uint8 mask;
        // "the chips' forecasts are only read and checked in chips mode" -> reads chips -> branch
        // -> chips=false => M0 (views zero, mask 0) ; chips=true => checked forecasts, mask 7
        if (chips) {
            _checkChips(s, top, second, conf);
            mask = 7;
        } else {
            uint8[3] memory z;
            (top, second, conf) = (z, z, z);
        }
        return _entry(s, nb, move, seed, mask, top, second, conf, playMode, shown, noAmbush);
    }

    /// the ONLY call site of _resolve (via_ir inlines each call site; two cost ~8 KB, measured s22 P1a)
    function _entry(
        State memory s,
        uint256[3] memory nb,
        uint8 move,
        uint256 seed,
        uint8 ovMask,
        uint8[3] memory top,
        uint8[3] memory second,
        uint8[3] memory conf,
        uint8 playMode,
        uint8 shown,
        bool noAmbush
    ) private pure returns (State memory o, uint256[3] memory nbAfter, uint256[55] memory ev, uint256[XV_LEN] memory xv) {
        return _resolve(s, nb, move, seed, ovMask, top, second, conf, playMode, shown, noAmbush);
    }

    function _checkChips(State memory s, uint8[3] memory top, uint8[3] memory second, uint8[3] memory conf)
        private
        pure
    {
        for (uint8 g; g < 3; g++) {
            // "every chip output field is a 2-bit value, at most 3" -> reads top[g], second[g], conf[g]
            // -> revert BadChipOutput -> g=2 top 0, second 1, conf 4 => revert BadChipOutput(0,1,4); 3,2,3 => ok
            if (top[g] > 3 || second[g] > 3 || conf[g] > 3) revert BadChipOutput(top[g], second[g], conf[g]);
            // "each chip's top move must be legal in this room" -> reads legalMask(s.room) bit top[g]
            // -> revert IllegalChipTop -> g=0 Hide(3) on stairs 6 (mask 0b0111) => revert IllegalChipTop(0,6,3); Hide in Hall => ok
            if ((legalMask(s.room) >> top[g]) & 1 == 0) revert IllegalChipTop(g, s.room, top[g]);
        }
    }

    /// @notice M0 view exactly as _briefing computes it (no override): per guard top, second, conf, speaks, T.
    function baseView(State memory s, uint256[3] memory nb)
        internal
        pure
        returns (
            uint8[3] memory top,
            uint8[3] memory second,
            uint8[3] memory conf,
            bool[3] memory speaks,
            uint8[3] memory T
        )
    {
        W memory w;
        _view(s, nb, w);
        return (w.top, w.second, w.conf, w.speaks, w.T);
    }

    /// @notice PASS-1 plan of the NEXT turn, exactly the plan Easy plays today (one pass on the PRE-roll view). It is what a play-mode
    ///         arrow shows: Medium keeps the shown guard's pass-1 room whatever the roll does, so this plan is the shown guard's final plan.
    ///         Read-only helper for the Lens: the Engine never calls it, so it adds no byte to the Engine.
    /// @dev `ovMask` / `ovTop` / `ovSecond` / `ovConf`: chip forecasts per guard exactly as resolveModes takes them (ovMask 0 = house M0, the
    ///      three arrays are then ignored). Returns the working struct with the view (top, second, conf, speaks, T, mask) and the plan
    ///      (present, planned, q, optMask for G1, G2, G3 and G1b).
    function pass1(
        State memory s,
        uint256[3] memory nb,
        uint8 ovMask,
        uint8[3] memory ovTop,
        uint8[3] memory ovSecond,
        uint8[3] memory ovConf
    ) internal pure returns (W memory w) {
        w.ovMask = ovMask;
        w.ovTop = ovTop;
        w.ovSecond = ovSecond;
        w.ovConf = ovConf;
        _view(s, nb, w);
        uint256[55] memory ev;
        // playMode 0 = a single pass on the pre-roll view: the same body Easy resolves with
        _plan(s, w, ev);
    }

    /// notebook context of guard g (G1 hist, G2 room*4+last, G3 last), for a feature builder
    function ctxOf(uint256 g, uint8 hist, uint8 room) internal pure returns (uint256) {
        return _ctx(g, hist, room);
    }

    function _resolve(
        State memory s,
        uint256[3] memory nb,
        uint8 move,
        uint256 seed,
        uint8 ovMask,
        uint8[3] memory ovTop,
        uint8[3] memory ovSecond,
        uint8[3] memory ovConf,
        uint8 playMode,
        uint8 shown,
        bool noAmbush
    ) private pure returns (State memory o, uint256[3] memory nbAfter, uint256[55] memory ev, uint256[XV_LEN] memory xv) {
        // "only an ACTIVE run can play a move" -> reads s.status -> revert -> status=2 (CAUGHT) => BadState
        if (s.status != ACTIVE) revert BadState();
        // "the gate can only be half-open on a stairs room" -> reads s.opening and s.room -> revert
        // -> opening=1 in room 1 (Hall) => BadState
        if (s.opening != 0 && !isStairs(s.room)) revert BadState();
        // "playMode is 0 Easy, 1 Medium or 2 Hard" -> reads playMode -> revert BadPlayMode -> 3 => BadPlayMode(3)
        if (playMode > 2) revert BadPlayMode(playMode);
        // "a shown guard exists only in Medium, is never stunned, and is 'none' only when every guard is stunned"
        // -> reads playMode, shown, s.stunN -> revert BadShown -> Hard + shown 0 => BadShown(2,0); Medium, G2 stunned, shown 1 => BadShown(1,1)
        if (!_shownOk(s, playMode, shown)) revert BadShown(playMode, shown);

        W memory w;
        w.noAmbush = noAmbush;
        w.playMode = playMode;
        w.shown = shown;
        w.ovMask = ovMask;
        w.ovTop = ovTop;
        w.ovSecond = ovSecond;
        w.ovConf = ovConf;
        w.room = s.room;
        w.move = move;
        w.d = dest3(s.room, move, s.opening);
        // "the move must lead somewhere (Hide on stairs, a missing door, an unknown id)" -> reads w.d
        // -> revert IllegalMove(room, move) -> Cell(0) with R(1) => IllegalMove(0,1)
        if (w.d == NONE) revert IllegalMove(s.room, move);

        _briefing(s, nb, w, ev);
        _roll(s, w, seed);
        _plan(s, w, ev);
        _place(w, seed, ev);
        _outcome(s, move, w, ev);

        // ---- notebooks learn (state BEFORE the move: hist, room)
        nbAfter = nb;
        for (uint256 g; g < 3; g++) {
            nbAfter[g] = _learn(nb[g], _ctx(g, s.hist, s.room), move);
        }

        o = _apply(s, move, w, ev);

        xv[0] = shown;
        for (uint256 g; g < 3; g++) {
            xv[1 + g] = w.rolls[g];
            xv[4 + g] = w.topF[g];
            xv[7 + g] = w.TF[g];
            xv[10 + g] = w.p1[g];
        }
        xv[13] = playMode;
    }

    function _shownOk(State memory s, uint8 playMode, uint8 shown) private pure returns (bool) {
        // "Easy and Hard never show a guard" -> reads playMode, shown -> branch -> Hard + shown 3 ok ; Hard + 0 not
        if (playMode != 1) return shown == SHOWN_NONE;
        // "Medium: none only when all three are stunned, otherwise a non-stunned guard 0..2" -> reads shown, stun bits
        if (shown == SHOWN_NONE) return s.stun1 != 0 && s.stun2 != 0 && s.stun3 != 0;
        if (shown == 0) return s.stun1 == 0;
        if (shown == 1) return s.stun2 == 0;
        if (shown == 2) return s.stun3 == 0;
        return false;
    }

    /// @notice H1: which guard's arrow Medium shows this turn. 3 = none (Easy, Hard, or every guard stunned).
    /// @dev eligible = non-stunned guards in index order (stunMask bit g = guard g stunned). Turn 0: H(player, runId, "show0") % n;
    ///      turn > 0: H(prevSeed, "show") % n where prevSeed = the PREVIOUS turn's seed. Reverts BadPlayMode above 2.
    function shownGuard(address player, uint32 runId, uint8 turn, uint256 prevSeed, uint8 stunMask, uint8 playMode)
        internal
        pure
        returns (uint8)
    {
        if (playMode > 2) revert BadPlayMode(playMode);
        // "only Medium shows an arrow" -> reads playMode -> branch -> Easy/Hard => none
        if (playMode != 1) return SHOWN_NONE;
        uint8[3] memory el;
        uint256 n;
        for (uint8 g; g < 3; g++) {
            // "eligible = not stunned" -> reads stunMask bit g -> branch -> mask 0b010 => G1, G3 eligible
            if ((stunMask >> g) & 1 == 0) el[n++] = g;
        }
        // "no eligible guard -> nothing to show" -> reads n -> branch -> all stunned => none
        if (n == 0) return SHOWN_NONE;
        bytes32 h = turn == 0 ? keccak256(abi.encode(player, runId, "show0")) : keccak256(abi.encode(prevSeed, "show"));
        return el[uint256(h) % n];
    }

    /// H4 hide roll word for guard g: uint16(uint256(keccak256(abi.encode(seed, "hide", uint8(g))))).
    function hideRoll(uint256 seed, uint8 g) internal pure returns (uint16) {
        return uint16(uint256(keccak256(abi.encode(seed, "hide", g))));
    }

    /// bit 0 of every 2-bit counter
    uint256 private constant LOW_BITS = 0x5555555555555555555555555555555555555555555555555555555555555555;
    /// fade policy codes (the Engine's per-playMode table): 0 none, 1 soft, 2 full
    uint8 internal constant FADE_NONE = 0;
    uint8 internal constant FADE_SOFT = 1;
    uint8 internal constant FADE_FULL = 2;

    /// @notice Lazy notebook fade (mirror of sim export_modes_vectors.lazy_fade): the EFFECTIVE notebooks after `missed` run starts of this
    ///         play mode without a write. FULL: every 2-bit counter loses min(missed, 3), saturating at 0 (= hive.decay_n applied `missed` times).
    ///         SOFT: counters at 3 become 2, once, if missed >= 1 (idempotent). NONE: identity. Works in place on `nb` (G1 128 bit, G2 256 bit,
    ///         G3 32 bit payload words ONLY: the caller must pass the payload without any stamp/epoch bits) and returns it.
    ///         Zero padding stays zero under both fades.
    function fadeNb(uint256[3] memory nb, uint8 policy, uint256 missed) internal pure returns (uint256[3] memory) {
        // "no fade when the policy is none, or when nothing was missed" -> reads policy, missed -> branch
        // -> none => unchanged ; missed 0 => unchanged
        if (policy == FADE_NONE || missed == 0) return nb;
        // "SOFT fades once, FULL fades once per missed run start, at most three times" -> reads policy, missed -> branch
        // -> soft, missed 5 => one soft pass ; full, missed 5 => 3 decays ; full, missed 2 => 2 decays
        uint256 k = policy == FADE_SOFT ? 1 : (missed < 3 ? missed : 3);
        for (uint256 g; g < 3; g++) {
            uint256 x = nb[g];
            for (uint256 i; i < k; i++) {
                // soft: 3 -> 2 (clear the low bit of counters that are 0b11) ; full: every non-zero counter -1
                x = policy == FADE_SOFT ? x & ~((x >> 1) & x & LOW_BITS) : x - (((x >> 1) | x) & LOW_BITS);
            }
            nb[g] = x;
        }
        return nb;
    }

    /// probability (out of 65536) that a hidden confident guard follows its TOP move, by confidence
    function _pTop(uint8 conf) private pure returns (uint256) {
        return conf == 3 ? 58982 : (conf == 2 ? 49152 : 32768);
    }

    /// H4: final top/T for every guard. Hidden confident guards roll (r >= P_TOP[conf] -> second); everyone else keeps the PRE-roll values.
    function _roll(State memory s, W memory w, uint256 seed) private pure {
        // element copies (a memory array assignment would alias the pre-roll arrays)
        for (uint256 g; g < 3; g++) {
            w.topF[g] = w.top[g];
            w.TF[g] = w.T[g];
        }
        w.p1 = [NONE, NONE, NONE];
        w.rolls = [NO_ROLL, NO_ROLL, NO_ROLL];
        // "Easy never rolls" -> reads playMode -> branch -> 0 => finals = pre-roll
        if (w.playMode == 0) return;
        for (uint8 g; g < 3; g++) {
            // "the shown guard is never rolled (Hard and Medium-with-none hide everyone)" -> reads playMode, shown, g
            if (w.playMode == 1 && w.shown == g) continue;
            // "only confident (speaking) guards roll; stunned or unsure guards keep their forecast" -> reads w.speaks[g]
            if (!w.speaks[g]) continue;
            uint16 r = hideRoll(seed, g);
            w.rolls[g] = r;
            // "r >= P_TOP[conf] -> the guard follows its SECOND move" -> reads r, w.conf[g] -> branch (>= not >)
            // -> conf 3: r 58981 => top ; r 58982 => second
            if (r >= _pTop(w.conf[g])) {
                uint8 sec = w.second[g];
                w.topF[g] = sec;
                uint8 t = dest3(s.room, sec, s.opening);
                // "the rolled move must lead somewhere" -> reads t -> revert IllegalRolledSecond
                if (t == NONE) revert IllegalRolledSecond(g, w.room, sec);
                w.TF[g] = t;
            }
        }
    }

    function _briefing(State memory s, uint256[3] memory nb, W memory w, uint256[55] memory ev) private pure {
        _view(s, nb, w);
        ev[4] = w.d;
        ev[10] = w.mask;
        for (uint256 g; g < 3; g++) {
            ev[11 + g] = w.top[g];
            ev[14 + g] = w.second[g];
            ev[17 + g] = w.conf[g];
            ev[21 + g] = w.speaks[g] ? 1 : 0;
            ev[24 + g] = w.T[g];
        }
        ev[20] = w.thr;
    }

    /// mask, thr, pos, stunOld and per-guard top/second/conf/speaks/T (with the chip overrides in w.ovMask).
    function _view(State memory s, uint256[3] memory nb, W memory w) private pure {
        w.room = s.room;
        w.mask = legalMask(w.room);
        // "from alert 2 the confidence needed drops from 2 to 1" -> reads s.alert -> branch -> alert 2 => thr 1; alert 1 => 2
        w.thr = s.alert >= 2 ? 1 : 2;
        w.pos = [s.pos1, s.pos2, s.pos3];
        w.stunOld = [s.stun1 != 0, s.stun2 != 0, s.stun3 != 0];
        for (uint256 g; g < 3; g++) {
            (w.top[g], w.second[g], w.conf[g]) = _predict(nb[g], _ctx(g, s.hist, s.room), w.mask);
            // "a guard whose chip is plugged in has its M0 view replaced by the chip's, before speaks/T read it"
            // -> reads w.ovMask bit g -> branch -> ovMask 0b010, g=1 => chip values; g=0 => M0 kept; ovMask 0 => M0 for all
            if ((w.ovMask >> g) & 1 == 1) {
                w.top[g] = w.ovTop[g];
                w.second[g] = w.ovSecond[g];
                w.conf[g] = w.ovConf[g];
            }
            // "a guard speaks when it is confident enough AND not stunned" -> reads w.conf[g], w.thr, w.stunOld[g]
            // -> branch -> conf 2, thr 2, not stunned => speaks; conf 3 but stunned => silent
            w.speaks[g] = w.conf[g] >= w.thr && !w.stunOld[g];
            w.T[g] = dest3(s.room, w.top[g], s.opening);
        }
    }

    /// target room of guard g (non-fixed): own confident forecast, else a teammate's, else the role default; then the nearest free room.
    function _target(State memory s, W memory w, uint8[3] memory T, uint8 g, uint8 p, uint256 reserved)
        private
        pure
        returns (uint8)
    {
        uint8 tgt = NONE;
        // "use my own confident forecast if nobody reserved that room (G3 additionally needs it within reach)"
        // -> reads w.speaks[g], T[g], reserved, g, REACH[p] -> branch -> G1 speaks T=6 unreserved => tgt 6
        if (w.speaks[g] && (reserved >> T[g]) & 1 == 0 && (g != 2 || (_reach(p) >> T[g]) & 1 == 1)) {
            tgt = T[g];
        } else {
            // senders in order G2, G1, G3
            for (uint8 i; i < 3; i++) {
                uint8 sd = i == 0 ? 1 : (i == 1 ? 0 : 2);
                // "borrow a confident teammate's forecast if it is in my reach and not reserved"
                // -> reads sd != g, w.speaks[sd], REACH[p], T[sd], reserved -> branch
                // -> g=0 (G1), G2 speaks T=3, 3 in REACH[8]? no => skip, try next
                if (sd != g && w.speaks[sd] && (_reach(p) >> T[sd]) & 1 == 1 && (reserved >> T[sd]) & 1 == 0) {
                    tgt = T[sd];
                    break;
                }
            }
        }
        // "no forecast to follow: walk the role default" -> reads tgt -> branch -> NONE => default
        if (tgt == NONE) {
            if (g == 0) tgt = uint8(G1_CYCLE[s.w1]);
            else if (g == 1) tgt = s.room;
            else tgt = uint8(G3_PATROL[s.w3]);
        }
        return _choose(p, tgt, reserved);
    }

    /// hive2.coordinate + hive2.guard_plan ("reserve uncovered primary forecasts"), then the lockdown G1b slot.
    /// ONE body run once (Easy) or twice (Medium/Hard): pass 0 reads the PRE-roll T and fixes nothing (this is today's plan; for
    /// Medium/Hard it only records p1); pass 1 reads the ROLLED T and, in Medium with a shown guard, keeps that guard's pass-1 room
    /// (reserved from the start, skipped by the pass). Hard / Medium-with-none: pass 1 is a plain pass on the rolled view.
    function _plan(State memory s, W memory w, uint256[55] memory ev) private pure {
        uint8 passes = w.playMode == 0 ? 1 : 2;
        for (uint8 pass; pass < passes; pass++) {
            uint8[3] memory T = pass == 0 ? w.T : w.TF;
            // "Medium keeps the shown guard's pass-1 room" -> reads pass, playMode, shown -> branch -> NONE = nobody fixed
            uint8 fx = (pass == 1 && w.playMode == 1 && w.shown < 3) ? w.shown : NONE;
            uint256 reserved;
            if (fx != NONE) reserved = uint256(1) << w.p1[fx];
            for (uint8 g; g < 3; g++) {
                // "a stunned guard sits out: no plan, no reservation, no dice" -> reads w.stunOld[g] -> branch
                // -> G2 stunned => skipped, keeps its position
                if (w.stunOld[g]) continue;
                uint8 p = w.pos[g];
                uint8 nxt;
                if (g == fx) {
                    // "the shown guard keeps its pass-1 room" -> reads g == fx -> branch (its room is already reserved)
                    nxt = w.p1[g];
                } else {
                    nxt = _target(s, w, T, g, p, reserved);
                    reserved |= uint256(1) << nxt;
                }
                if (pass == 0) w.p1[g] = nxt;
                if (pass == passes - 1) {
                    w.present[g] = true;
                    w.planned[g] = nxt;
                    // "G1 is confident -> q_amb, otherwise q_idle; G2/G3 q_guard" -> reads g, w.speaks[0] -> branch
                    w.q[g] = uint16(g == 0 ? (w.speaks[0] ? Q_AMB : Q_IDLE) : Q_GUARD);
                    w.optMask[g] = uint16(_reach(p));
                }
            }
        }
        // "during lockdown (alert 3) a second ambusher waits on G1's SECOND guess" -> reads s.alert -> branch
        // -> alert 3 => G1b present; alert 2 => absent
        if (s.alert == 3 && !w.noAmbush) {
            uint16 dests;
            for (uint8 m; m < 4; m++) {
                // "only legal moves make destinations" -> reads w.mask, m -> branch -> mask 0b0111, m=3 => skipped
                if ((w.mask >> m) & 1 == 1) dests |= uint16(1) << dest3(s.room, m, s.opening);
            }
            w.present[3] = true;
            w.planned[3] = dest3(s.room, w.second[0], s.opening);
            w.q[3] = uint16(Q_AMB2);
            w.optMask[3] = dests;
        }
        for (uint256 g; g < 4; g++) {
            // "write a plan row only for guards that are present" -> reads w.present[g] -> branch
            if (w.present[g]) {
                ev[27 + 4 * g] = 1;
                ev[28 + 4 * g] = w.planned[g];
                ev[29 + 4 * g] = w.q[g];
                ev[30 + 4 * g] = _popcount(w.optMask[g]);
            }
        }
    }

    /// ref.place: roll = (seed >> 32g) & 0xFFFF, pick = (seed >> (32g+16)) & 0xFFFF; random iff roll < q.
    function _place(W memory w, uint256 seed, uint256[55] memory ev) private pure {
        for (uint256 g; g < 4; g++) {
            // "guards that were not planned (stunned, or G1b outside lockdown) are not placed and use no dice"
            // -> reads w.present[g] -> branch -> stunned G2 => skip
            if (!w.present[g]) continue;
            uint256 roll = (seed >> (32 * g)) & 0xFFFF;
            uint256 pick = (seed >> (32 * g + 16)) & 0xFFFF;
            // "the guard goes random only when the roll is STRICTLY below its random share q"
            // -> reads roll, w.q[g] -> branch -> roll 3276, q 3277 => random; roll 3277 => planned
            if (roll < w.q[g]) {
                w.rand[g] = true;
                w.placed[g] = _nth(w.optMask[g], pick % _popcount(w.optMask[g]));
            } else {
                w.placed[g] = w.planned[g];
            }
            ev[43 + 3 * g] = 1;
            ev[44 + 3 * g] = w.placed[g];
            ev[45 + 3 * g] = w.rand[g] ? 1 : 0;
        }
    }

    /// catch (endpoint + swap), near miss, stun -> w + events 0,1,5..9
    function _outcome(State memory s, uint8 move, W memory w, uint256[55] memory ev) private pure {
        // Holding in the Cell is safe even when a guard enters it.
        bool safeCellHold = w.room == 0 && move == 3;
        uint256 endMask;
        uint256 swapMask;
        for (uint8 g; g < 4; g++) {
            // "a guard that was not placed cannot catch" -> reads w.present[g] -> branch
            if (!w.present[g]) continue;
            // "endpoint catch: a placed guard ends in the room the prisoner moves to" -> reads w.placed[g], w.d
            // -> branch -> guard placed in 5, prisoner heads to 5 => caught
            if (!safeCellHold && w.placed[g] == w.d) endMask |= uint256(1) << g;
            // "swap catch: the prisoner really moves (d != room), and a body guard walked from d into the room"
            // -> reads w.d, w.room, s.pos[g] (before), w.placed[g] (after); G1b has no body (g < 3)
            // -> branch -> prisoner 1->3, guard 3->1 => caught; prisoner stays (Hide) => no swap
            if (g < 3 && w.d != w.room && w.pos[g] == w.d && w.placed[g] == w.room) swapMask |= uint256(1) << g;
        }
        uint256 catchers = endMask | swapMask;
        w.caught = catchers != 0;
        // "near miss: not caught, G1 speaks, the prisoner played G1's top move, and G1 was placed"
        // -> reads w.caught, w.speaks[0], move, FINAL w.topF[0], w.present[0] -> branch
        w.near = !w.caught && w.speaks[0] && move == w.topF[0] && w.present[0];
        for (uint256 g; g < 3; g++) {
            // "stunned: a speaking guard placed by plan (not random) on its own forecast, prisoner went elsewhere
            //  and was not caught" -> reads w.speaks[g] (pre-roll), w.present[g], w.rand[g], w.placed[g], FINAL w.TF[g], w.caught, w.d
            // -> branch -> G1 speaks, planned room 6 == T 6, d=7, no catch => stunned
            w.stunNew[g] =
                w.speaks[g] && w.present[g] && !w.rand[g] && w.placed[g] == w.TF[g] && !w.caught && w.d != w.TF[g];
            ev[5 + g] = w.stunNew[g] ? 1 : 0;
        }
        ev[0] = w.caught ? 1 : 0;
        ev[1] = w.near ? 1 : 0;
        ev[8] = catchers;
        ev[9] = swapMask;
    }

    function _apply(State memory s, uint8 move, W memory w, uint256[55] memory ev)
        private
        pure
        returns (State memory o)
    {
        o = State(
            s.room,
            s.hist,
            s.turn,
            s.catches,
            s.alert,
            s.lock,
            s.stun1,
            s.stun2,
            s.stun3,
            s.pos1,
            s.pos2,
            s.pos3,
            s.w1,
            s.w3,
            s.status,
            s.opening,
            s.last4Len,
            s.l0,
            s.l1,
            s.l2,
            s.l3
        );
        o.hist = ((s.hist << 2) | move) & 15;
        _pushLast4(o, move);
        o.turn = s.turn + 1;

        uint8[3] memory np = [w.pos[0], w.pos[1], w.pos[2]]; // copy: w.pos stays the pre-move positions
        for (uint256 g; g < 3; g++) {
            // "only placed guards move" -> reads w.present[g] -> branch -> stunned G3 keeps its position
            if (w.present[g]) np[g] = w.placed[g];
        }
        // "G1 advances its waypoint when it stands on it" -> reads w.present[0], np[0], G1_CYCLE[s.w1]
        // -> branch -> G1 placed on 6 with w1 pointing at 6 => w1 1 -> 2 (wraps at 8)
        if (w.present[0] && np[0] == uint8(G1_CYCLE[s.w1])) o.w1 = (s.w1 + 1) % 8;
        // same for G3 with its 6-room patrol
        if (w.present[2] && np[2] == uint8(G3_PATROL[s.w3])) o.w3 = (s.w3 + 1) % 6;

        // ---- alert / lockdown
        uint8 prev = s.alert;
        bool anyStun = w.stunNew[0] || w.stunNew[1] || w.stunNew[2];
        int256 a = int256(uint256(prev)) + ((w.caught || w.near) ? int256(1) : int256(0))
            - ((anyStun && prev < 3) ? int256(1) : int256(0));
        // "alert stays within 0..3" -> reads a -> branch (clamp, not revert) -> a=4 => 3 ; a=-1 => 0
        if (a < 0) a = 0;
        int256 maxAlert = w.noAmbush ? int256(2) : int256(3);
        if (a > maxAlert) a = maxAlert;
        uint8 al = uint8(uint256(a));
        // "at alert 3: (re)start the lockdown timer if it just began or the prisoner was caught, else count down"
        // -> reads al -> branch
        if (al == 3) {
            // "new lockdown, or a catch inside lockdown, resets the timer to 4" -> reads prev, w.caught
            // -> branch -> prev 2 => lock 4 ; prev 3 caught => lock 4 ; prev 3 quiet, lock 4 => 3
            if (prev < 3 || w.caught) {
                o.lock = LOCK_TURNS;
            } else {
                o.lock = s.lock - 1;
                // "when the timer reaches 0 the lockdown ends and alert drops to 2" -> reads o.lock -> branch
                // -> lock 1 -> 0 => alert 2
                if (o.lock == 0) al = 2;
            }
        } else {
            // "below alert 3 there is no timer" -> reads al -> branch
            o.lock = 0;
        }
        o.alert = al;
        o.stun1 = w.stunNew[0] ? 1 : 0;
        o.stun2 = w.stunNew[1] ? 1 : 0;
        o.stun3 = w.stunNew[2] ? 1 : 0;

        // ---- catch / move / escape
        // "a catch costs a life" -> reads w.caught -> branch
        if (w.caught) {
            o.catches = s.catches + 1;
            o.stun1 = 0;
            o.stun2 = 0;
            o.stun3 = 0;
            // "the third catch ends the run" -> reads o.catches -> branch (>= not ==) -> 3 => CAUGHT; 2 => back to Cell
            if (o.catches >= MAX_CATCHES) {
                o.status = CAUGHT;
            } else {
                o.room = 0; // Cell
                np[1] = G2_HOME; // G2 home (not a physical move)
            }
        } else {
            o.room = w.d;
            // "reaching an exit room ends the run as an escape" -> reads w.d -> branch -> d=8 => ESCAPED; d=6 => stays ACTIVE
            if (w.d >= 8) o.status = ESCAPED;
        }
        o.pos1 = np[0];
        o.pos2 = np[1];
        o.pos3 = np[2];
        // "turn 24 ends an unfinished run" -> reads o.status, o.turn -> branch -> ACTIVE at turn 24 => TIMEOUT
        if (o.status == ACTIVE && o.turn >= TURNS) o.status = TIMEOUT;
        // "the gate half-opens after a first A on a stairs room, if not caught and still ACTIVE"
        // -> reads w.caught, o.status, s.room, move, s.opening -> branch -> West Stairs, A, opening 0 => 1
        o.opening = (!w.caught && o.status == ACTIVE && isStairs(s.room) && move == 0 && s.opening == 0) ? 1 : 0;

        ev[2] = (al == 3 && prev < 3) ? 1 : 0;
        ev[3] = o.opening;
    }

    /// last4 (oldest first), NOT reset by a catch; shifts the oldest out once 4 are stored.
    function _pushLast4(State memory o, uint8 move) private pure {
        // "keep only the 4 most recent moves" -> reads o.last4Len -> branch -> len 4 => shift left; len 2 => append
        if (o.last4Len < 4) {
            if (o.last4Len == 0) o.l0 = move;
            else if (o.last4Len == 1) o.l1 = move;
            else if (o.last4Len == 2) o.l2 = move;
            else o.l3 = move;
            o.last4Len++;
        } else {
            o.l0 = o.l1;
            o.l1 = o.l2;
            o.l2 = o.l3;
            o.l3 = move;
        }
    }
}

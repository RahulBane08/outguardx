// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OutguardRules as R} from "./OutguardRules.sol";
import {BrainM3L as B} from "./BrainM3L.sol";

/// @title BrainP4
/// @notice On-chain input builder + personal-notebook learner for the P4 chips (FULL: three per-role chips; JOINT: one
///         chip in all three slots). Port of prison-game/sim/brain_p4.py ChipsP4.live_bits / _pctx / learn and of
///         train/data_p4.py role_bits / last_onehots. The chip input is 219 bits, packed LSB first into 28 bytes
///         (byte i>>3, bit i&7; bits 219..223 are zero):
///           F_6  158 bits  [0..157]    M3L F cols 0..7 (room one-hot) | last-6 one-hots (24) | M3L F cols 24..149
///           PF_6  36 bits  [158..193]  therm(counter) of the 3 personal notebooks, move order A R S H per notebook
///           JR    22 bits  [194..215]  role block of guard g (12 own_at/own_r1/own_r2 bits + 10 waypoint one-hot for
///                                      g=0 and g=2; g=1 has only the 12), zero padded to 22
///           role  3 bits   [216..218]  [g==0, g==1, g==2]
///         The F columns are shared with BrainM3L (B.fBits), so the two encoders cannot drift apart.
///         PERSONAL NOTEBOOKS (one triple per player, shared by the three guards; counters as in ref.ctr: context c owns
///         byte c&31 of word c>>5, move m's 2-bit counter at bits 2m, 2m+1):
///           nb0  ctx = the last 6 moves, H(3)-padded on the left, OLDEST in the HIGH bits (12 bits)  -> word ctx>>5 (0..127)
///           nb1  ctx = room*16 + hist (7 bits)                                                        -> word 128 + (ctx>>5)
///           nb2  ctx = room                                                                           -> word 132
///         The Engine packs last6 the other way round (OLDEST in the LOW bits): this library converts.
///         last6 only counts while turn > 0 (ChipsP4._l6: a stale history at turn 0 is ignored).
library BrainP4 {
    /// guard index must be 0..2
    error BadGuard(uint8 g);
    /// a history longer than 6 cannot come from the Engine
    error BadLast6Len(uint8 len);

    uint256 internal constant NIN = 219;
    uint256 internal constant NBYTES = 28;
    /// first word of notebook 1 and the word of notebook 2 (notebook 0 owns words 0..127)
    uint256 internal constant WORD_NB1 = 128;
    uint256 internal constant WORD_NB2 = 132;
    uint256 internal constant HIDE = 3;
    /// bit offsets inside the 219-bit input
    uint256 internal constant OFF_LAST = 8;
    uint256 internal constant OFF_F2 = 32;
    uint256 internal constant OFF_PF = 158;
    uint256 internal constant OFF_JR = 194;
    uint256 internal constant OFF_ROLE = 216;

    // ------------------------------------------------------------------ personal notebooks

    /// the number of history moves in use: none at turn 0
    function _len(R.State memory s, uint8 last6Len) private pure returns (uint256) {
        // "a history of more than 6 moves cannot exist" -> reads last6Len -> REVERT BadLast6Len -> 7 => BadLast6Len(7) ; 6 => ok
        if (last6Len > 6) revert BadLast6Len(last6Len);
        // "the history only counts once a move was played this run" -> reads s.turn -> branch -> turn 0, len 4 => 0 ; turn 3, len 4 => 4
        return s.turn == 0 ? 0 : last6Len;
    }

    /// the three contexts of a pre-move state (brain_p4._pctx): [ctx0 (12 bits), ctx1, ctx2]
    function pctx(R.State memory s, uint16 last6, uint8 last6Len) internal pure returns (uint256[3] memory c) {
        // "a decision is only taken in a non-exit room" -> reads s.room -> REVERT BadRoom -> room 8 => BadRoom(8)
        if (s.room > 7) revert B.BadRoom(s.room);
        uint256 len = _len(s, last6Len);
        uint256 pad = 6 - len;
        uint256 c0;
        for (uint256 i; i < 6; i++) {
            // "the oldest slots that have no move yet are Hide; the others are the stored moves, oldest first"
            // -> reads i, pad -> branch -> len 2 (pad 4): i=3 => H(3) ; i=4 => stored move 0 (the OLDEST, low bits)
            uint256 mv = i < pad ? HIDE : (uint256(last6) >> (2 * (i - pad))) & 3;
            c0 = (c0 << 2) | mv;
        }
        c[0] = c0;
        c[1] = uint256(s.room) * 16 + s.hist;
        c[2] = s.room;
    }

    /// the three personal words (one per notebook) a pre-move state reads and writes: always three different words
    function slots(R.State memory s, uint16 last6, uint8 last6Len) internal pure returns (uint256[3] memory w) {
        uint256[3] memory c = pctx(s, last6, last6Len);
        w[0] = c[0] >> 5;
        w[1] = WORD_NB1 + (c[1] >> 5);
        w[2] = WORD_NB2 + (c[2] >> 5);
    }

    /// counter of move m in context ctx inside one notebook word
    function _ctr(uint256 word, uint256 ctx, uint256 m) private pure returns (uint256) {
        return (word >> (8 * (ctx & 31) + 2 * m)) & 3;
    }

    /// ref.learn on the three words, contexts from the state BEFORE the move
    function learn(R.State memory before, uint16 last6, uint8 last6Len, uint256[3] memory words, uint8 move)
        internal
        pure
        returns (uint256[3] memory out)
    {
        // "a move id is 0..3" -> reads move -> REVERT B.BadMove -> move 4 => BadMove(4) ; move 3 => ok
        if (move > 3) revert B.BadMove(move);
        uint256[3] memory c = pctx(before, last6, last6Len);
        for (uint256 k; k < 3; k++) {
            uint256 word = words[k];
            for (uint256 m; m < 4; m++) {
                uint256 sh = 8 * (c[k] & 31) + 2 * m;
                uint256 v = (word >> sh) & 3;
                uint256 nv;
                // "the played move goes up by one but never above 3" -> reads m vs move, v -> branch
                // -> played, v=3 => 3 ; v=1 => 2
                if (m == move) nv = v < 3 ? v + 1 : 3;
                // "every other move goes down by one but never below 0" -> reads v -> branch
                // -> other, v=0 => 0 ; v=2 => 1
                else nv = v > 0 ? v - 1 : 0;
                word = (word & ~(uint256(3) << sh)) | (nv << sh);
            }
            out[k] = word;
        }
    }

    // ------------------------------------------------------------------ the input

    /// @notice The chip's 219 input bits for guard `g` (packed into 28 bytes) for the state BEFORE the move.
    /// @param nb the three M0 guard notebooks; words = the three personal words at `slots(...)`.
    function features(
        R.State memory s,
        uint256[3] memory nb,
        uint16 last6,
        uint8 last6Len,
        uint8 g,
        uint256[3] memory words
    ) internal pure returns (bytes memory in28) {
        // "there are only guards 0, 1, 2" -> reads g -> REVERT BadGuard -> g 3 => BadGuard(3) ; g 2 => ok
        if (g > 2) revert BadGuard(g);
        (uint256 fF,) = B.fBits(s, nb);
        uint256 len = _len(s, last6Len);
        uint256[3] memory c = pctx(s, last6, last6Len);
        // F_6: M3L columns 0..7, the last-6 one-hots, M3L columns 24..149
        uint256 f = fF & 0xff;
        f |= _lastOnehots(last6, len) << OFF_LAST;
        f |= ((fF >> 24) & ((uint256(1) << 126) - 1)) << OFF_F2;
        // PF_6: thermometer of the 3 personal counters
        uint256 n = OFF_PF;
        for (uint256 k; k < 3; k++) {
            for (uint256 m; m < 4; m++) {
                uint256 v = _ctr(words[k], c[k], m);
                // "thermometer code of a 2-bit counter" -> reads v -> branch -> v=0 => 000 ; v=2 => 110 ; v=3 => 111
                if (v >= 1) f |= uint256(1) << n;
                if (v >= 2) f |= uint256(1) << (n + 1);
                if (v >= 3) f |= uint256(1) << (n + 2);
                n += 3;
            }
        }
        // JR (role bits of guard g, zero padded to 22) and the joint role one-hot
        f |= roleBits(s, g, R.legalMask(s.room)) << OFF_JR;
        f |= uint256(1) << (OFF_ROLE + g);
        in28 = new bytes(NBYTES);
        for (uint256 j; j < NBYTES; j++) {
            in28[j] = bytes1(uint8(f >> (8 * j)));
        }
    }

    /// last-6 one-hots (data_p4.last_onehots): for j = 1..6 (j-th most recent), m = 0..3: on iff len >= j and that move == m
    function _lastOnehots(uint16 last6, uint256 len) private pure returns (uint256 o) {
        for (uint256 j = 1; j <= 6; j++) {
            // "the j-th most recent move exists only if at least j moves are stored" -> reads len, j -> branch
            // -> len 2, j=3 => no bit ; len 2, j=1 => one bit for the newest move (stored index 1)
            if (len < j) continue;
            uint256 mv = (uint256(last6) >> (2 * (len - j))) & 3;
            o |= uint256(1) << (4 * (j - 1) + mv);
        }
    }

    /// @notice data_p4.role_bits for guard `g`, as an integer (bit i = role bit i, at most 22 bits): per move m the three
    ///         bits own_at, own_r1, own_r2 of the move's destination for guard g, then (g=0 / g=2) the one-hot of the
    ///         guard's next waypoint. `mask` is the legal-move mask of the room (the old-rule Hide branch needs it).
    function roleBits(R.State memory s, uint8 g, uint8 mask) internal pure returns (uint256 o) {
        // "there are only guards 0, 1, 2" -> reads g -> REVERT BadGuard -> g 3 => BadGuard(3) ; g 0 => ok
        if (g > 2) revert BadGuard(g);
        uint8 p = g == 0 ? s.pos1 : (g == 1 ? s.pos2 : s.pos3);
        for (uint256 m; m < 4; m++) {
            uint8 d = R.dest3(s.room, uint8(m), s.opening);
            // "Hide on a room that dest3 rejects but the mask allows falls back to staying put (old rule)"
            // -> reads d, mask bit m -> branch -> d NONE and legal => d = room ; d NONE and illegal => stays NONE
            if (d == R.NONE && (mask >> m) & 1 == 1) d = s.room;
            // "a move that leads nowhere contributes three zero bits" -> reads d -> branch -> d NONE => skip
            if (d == R.NONE) continue;
            uint256 base = 3 * m;
            // "own_at: guard g stands on the destination" -> reads p, d -> branch -> p 6, d=6 => 1 ; d=7 => 0
            if (p == d) o |= uint256(1) << base;
            // "own_r1: the destination is in the guard's reach (one door away, or its own room)" -> reads REACH, p, d
            // -> branch -> p 9 (East Gate), d=9 => 1 ; p 0 (Cell), d=7 => 0
            if ((R.REACH >> (16 * uint256(p) + d)) & 1 == 1) o |= uint256(1) << (base + 1);
            // "own_r2: the destination is at most 2 doors away for the guard" -> reads DIST[d, p] <= 2 -> branch
            // -> distance 2 => 1 ; distance 3 => 0
            if (uint8(R.DIST[uint256(d) * 10 + p]) <= 2) o |= uint256(1) << (base + 2);
        }
        // "guard 1 follows its exit cycle, guard 3 its interior patrol; guard 2 has no waypoint" -> reads g -> branch
        // -> g 0 => one-hot of G1_CYCLE[w1] ; g 2 => one-hot of G3_PATROL[w3] ; g 1 => nothing
        if (g == 0) o |= uint256(1) << (12 + uint8(R.G1_CYCLE[s.w1]));
        else if (g == 2) o |= uint256(1) << (12 + uint8(R.G3_PATROL[s.w3]));
    }
}

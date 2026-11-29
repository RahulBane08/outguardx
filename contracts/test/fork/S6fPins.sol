// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// S6f: the pinned think boundaries B (call gas) of each play mode, worst record per guard (order F0 F1 F2 J0 J1 J2: FULL guards 1-3, JOINT x3), and
/// the context they were measured in: the notebook record at its worst fade (Easy none, Medium one missed run start, Hard three) and the guards'
/// personal notebook words ALL ONES (the worst case of the encoder: +1.7-1.9k gas over the record's own words). Source: exhaustive search over every
/// non-override p4 record (4 slices of <= 25 records per guard, --isolate), runs/s23/results-s6f.txt item 1.
library S6fPins {
    bool internal constant WORDS_DENSE = true;

    function b(uint8 m) internal pure returns (uint256[6] memory r) {
        // 29 Nov product check: re-measured after the rules v3 (no-ambush) resolve path, +2,275..2,277 on every pin
        if (m == 0) return [uint256(11_524_057), 11_421_871, 11_422_531, 11_625_470, 11_624_886, 11_625_290];
        if (m == 1) return [uint256(11_525_479), 11_423_275, 11_423_953, 11_626_883, 11_626_300, 11_626_712];
        return [uint256(11_524_918), 11_423_094, 11_423_396, 11_626_422, 11_626_242, 11_626_575];
        // S34 (29 Nov): every pin -44/-45 (think reads the Kernel, whose bytecode changed); was m0 11_524_102.., m1 11_525_524.., m2 11_524_962..
    }

    function rec(uint8 m) internal pure returns (uint256[6] memory r) {
        if (m == 0) return [uint256(111), 91, 245, 81, 160, 23];
        if (m == 1) return [uint256(111), 91, 245, 81, 160, 23];
        return [uint256(264), 187, 50, 120, 163, 20];
    }

    /// Easy: nothing to fade; Medium (soft fade): one missed run start; Hard (full fade): three or more
    function ctx(uint8 m) internal pure returns (uint32 missed, bool dense) {
        return (m == 0 ? 0 : (m == 1 ? 1 : 3), false);
    }
}

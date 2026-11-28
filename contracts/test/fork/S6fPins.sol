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
        if (m == 0) return [uint256(11_524_102), 11_421_916, 11_422_575, 11_625_514, 11_624_931, 11_625_334];
        if (m == 1) return [uint256(11_525_524), 11_423_320, 11_423_998, 11_626_928, 11_626_344, 11_626_757];
        return [uint256(11_524_962), 11_423_139, 11_423_441, 11_626_466, 11_626_286, 11_626_620];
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

// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// S6f: the pinned think boundaries B (call gas) of each play mode, worst record per guard (order F0 F1 F2 J0 J1 J2: FULL guards 1-3, JOINT x3), and
/// the context they were measured in: the notebook record at its worst fade (Easy none, Medium one missed run start, Hard three) and the guards'
/// personal notebook words ALL ONES (the worst case of the encoder: +1.7-1.9k gas over the record's own words). Source: exhaustive search over every
/// non-override p4 record (4 slices of <= 25 records per guard, --isolate), runs/s23/results-s6f.txt item 1.
library S6fPins {
    bool internal constant WORDS_DENSE = true;

    function b(uint8 m) internal pure returns (uint256[6] memory r) {
        if (m == 0) return [uint256(11_521_386), 11_419_200, 11_419_859, 11_622_799, 11_622_215, 11_622_619];
        if (m == 1) return [uint256(11_522_807), 11_420_603, 11_421_281, 11_624_211, 11_623_627, 11_624_040];
        return [uint256(11_522_245), 11_420_422, 11_420_724, 11_623_749, 11_623_569, 11_623_903];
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

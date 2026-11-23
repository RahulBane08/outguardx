// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// S6f: the pinned think boundaries B (call gas) of each play mode, worst record per guard (order F0 F1 F2 J0 J1 J2: FULL guards 1-3, JOINT x3), and
/// the context they were measured in: the notebook record at its worst fade (Easy none, Medium one missed run start, Hard three) and the guards'
/// personal notebook words ALL ONES (the worst case of the encoder: +1.7-1.9k gas over the record's own words). Source: exhaustive search over every
/// non-override p4 record (4 slices of <= 25 records per guard, --isolate), runs/s23/results-s6f.txt item 1.
library S6fPins {
    bool internal constant WORDS_DENSE = true;

    function b(uint8 m) internal pure returns (uint256[6] memory r) {
        if (m == 0) return [uint256(11_521_826), 11_419_640, 11_420_300, 11_623_239, 11_622_656, 11_623_059];
        if (m == 1) return [uint256(11_523_248), 11_421_043, 11_421_721, 11_624_651, 11_624_068, 11_624_480];
        return [uint256(11_522_686), 11_420_863, 11_421_164, 11_624_190, 11_624_010, 11_624_343];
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

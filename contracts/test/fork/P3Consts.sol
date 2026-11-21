// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// P3: the documented think evaluation allowances (evalGas), one per guard per set. Each is the MEASURED maximum of the
/// real chip's eval gas over ALL p4 records of that guard (cold, see P3EvalForkTest) plus a documented margin of 10%,
/// rounded up to 100,000 (measured max 9,378,522 / 9,307,097 / 9,362,718 FULL, 9,469,382 JOINT; see runs/s22/results.txt). 0 = "not measured yet": the eval test then runs with a 30M cap and only reports.
library P3Consts {
    uint256 internal constant EV_FULL_G0 = 10_400_000;
    uint256 internal constant EV_FULL_G1 = 10_300_000;
    uint256 internal constant EV_FULL_G2 = 10_300_000;
    uint256 internal constant EV_JOINT = 10_500_000;
    uint256 internal constant SETTLE_RESERVE = 700_000;
}

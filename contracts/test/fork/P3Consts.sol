// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// P3: the documented think evaluation allowances (evalGas), one per guard per set. Each is the MEASURED maximum of the
/// real chip's eval gas over ALL p4 records of that guard (cold, see P3EvalForkTest) plus a margin of 10%, rounded up to
/// 100,000 (measured max 9,378,522 / 9,307,097 / 9,362,718 FULL, 9,469,382 JOINT; see runs/s22/results.txt).
/// P3b (P3bGasBound.t.sol) PROVES the margin is enough for every input, not only the sampled ones: the processor's eval gas is
/// F(netlist) + 152 per set input bit + 19 per gate with output 1 + 265 per set output bit, so each evalGas must be at least
/// BOUND = gas(all-zero) + 152*219 + 19*(G - ones0) + 265*(6 - pout0): 9,428,855 / 9,363,262 / 9,417,552 FULL, 9,519,412 JOINT.
library P3Consts {
    uint256 internal constant EV_FULL_G0 = 10_400_000;
    uint256 internal constant EV_FULL_G1 = 10_300_000;
    uint256 internal constant EV_FULL_G2 = 10_300_000;
    uint256 internal constant EV_JOINT = 10_500_000;
    uint256 internal constant SETTLE_RESERVE = 700_000;
    /// the reveal tx gas limit a client sets (deploy/stack-config.json .clientRevealGasLimit, script/smoke.sh): 500,000 while the
    /// P3b sweep maximum over every candidate state stays below 90 percent of it (tested in P3RevealForkTest)
    uint256 internal constant REVEAL_GAS_LIMIT = 500_000;
}

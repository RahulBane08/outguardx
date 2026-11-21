// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OutguardRules as R} from "./OutguardRules.sol";

/// What the Kernel needs from the Engine (and what a test double must offer). All writers are onlyKernel.
interface IOutguardEngine {
    /// What one resolved turn reports back to the Kernel (the Kernel mirrors status/turn, it holds no world state).
    struct Outcome {
        uint8 status;
        uint8 turn;
        uint8 room;
        uint8 catches;
        uint8 alert;
    }

    /// Per-guard chip forecasts (top, second, conf per guard G1..G3). Only read when the run's mode is 1 (chips).
    struct Forecasts {
        uint8[3] top;
        uint8[3] second;
        uint8[3] conf;
    }

    /// Versioned read model. `nb` = [G1, G2, G3] shared notebooks. `last6`: the last 6 moves, 2 bits each, OLDEST in
    /// the LOW bits, only the first `last6Len` entries used. `mode` 0 = house M0 (no chips), 1 = chips.
    struct Snapshot {
        R.State s;
        uint256[3] nb;
        uint16 last6;
        uint8 last6Len;
        uint8 mode;
    }

    function begin(address player, uint16 editionId, uint8 mode) external;
    function step(address player, uint8 move, uint256 seed, Forecasts calldata f) external returns (Outcome memory);
    function resume(address player) external;
    function end(address player) external;
    function snapshot(address player) external view returns (Snapshot memory);
    function legalMoves(address player) external view returns (uint8 mask);
}

interface IKernelDrain {
    /// true once the game is closed and every commit / rescue window that was open at closing has run out
    function drained() external view returns (bool);
}

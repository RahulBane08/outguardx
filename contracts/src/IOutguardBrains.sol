// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IOutguardEngine} from "./IOutguardEngine.sol";

/// What the Kernel and the Engine need from the Brains proxy.
interface IOutguardBrains {
    /// readyMask (bit g = guard g thought) and the cached forecasts for the player's CURRENT (runId, turn, set,
    /// revision); readyMask 0 and zeros if the cache is stale or empty.
    function forecasts(address player) external view returns (uint8 readyMask, IOutguardEngine.Forecasts memory f);
    /// Engine only: every guard of the run's set learns `move` from the PRE-move snapshot `before`. The ONLY learner.
    function learn(address player, IOutguardEngine.Snapshot calldata before, uint8 move) external;
    /// true if brains set `id` exists and is open for new runs
    function isSetOpen(uint16 id) external view returns (bool);
    /// true if any guard of set `id` was registered under pins other than the running implementation's (reverts NoSet)
    function isRetired(uint16 id) external view returns (bool);
    function kernel() external view returns (address);
    function engine() external view returns (address);
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IOutguardEngine} from "../../src/IOutguardEngine.sol";

/// The Engine interface as of 76fb879 (S6b, before the play modes): `begin` has FOUR arguments. Structs are the current ones (identical layout).
interface ILegacyEngine {
    function begin(address player, uint32 runId, uint16 editionId, uint8 mode) external;
    function step(address player, uint8 move, uint256 seed, IOutguardEngine.Forecasts calldata f)
        external
        returns (IOutguardEngine.Outcome memory);
    function resume(address player) external;
    function end(address player) external;
    function snapshot(address player) external view returns (IOutguardEngine.Snapshot memory);
    function legalMoves(address player) external view returns (uint8 mask);
}

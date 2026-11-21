// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IOutguardEngine} from "./IOutguardEngine.sol";

/// @title IGuardEncoder (V2)
/// @notice One guard's input builder + personal-notebook learner. STATELESS and pure: it holds no state, so pinning
///         its code hash freezes it. It never touches storage: the Brains reads the personal-notebook words the
///         encoder asks for (`slots`), hands them in, and writes back what `learn` returns.
///         Three ids make up the contract with the stored data: `inputSchemaId` (what the chip input means),
///         `layoutId` (where a personal notebook lives; a new layout = a blank notebook) and `learningPolicyId`
///         (how it is written). Any change to what an id stands for MUST use a new id.
///         ONE NOTEBOOK PER (player, layoutId), shared by every guard that names that layoutId: `slots` and `learn`
///         therefore do NOT take the guard index (a guard-specific memory = a different layoutId). The Brains refuses
///         to register two guards that share a layoutId but not the same learning policy and encoder code.
interface IGuardEncoder {
    function inputSchemaId() external pure returns (bytes32);
    function layoutId() external pure returns (bytes32);
    function learningPolicyId() external pure returns (bytes32);
    /// number of input bits of the chip this encoder feeds
    function nIn() external pure returns (uint32);
    /// the 3 DISTINCT word indices (one per personal notebook) the state `s` reads and writes
    function slots(IOutguardEngine.Snapshot calldata s) external pure returns (uint256[3] memory);
    /// the chip input for the state BEFORE the move, packed LSB first: exactly (nIn + 7) / 8 bytes.
    /// `words[k]` is the content of word `slots(s)[k]`. `g` (0..2) only selects the guard's role block.
    function encode(IOutguardEngine.Snapshot calldata s, uint8 g, uint256[3] calldata words)
        external
        pure
        returns (bytes memory input);
    /// the three words after the player took `move` from the PRE-move snapshot `before`
    function learn(IOutguardEngine.Snapshot calldata before, uint256[3] calldata words, uint8 move)
        external
        pure
        returns (uint256[3] memory);
}

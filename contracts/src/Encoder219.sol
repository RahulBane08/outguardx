// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OutguardRules as R} from "./OutguardRules.sol";
import {BrainP4} from "./BrainP4.sol";
import {IGuardEncoder} from "./IGuardEncoder.sol";
import {IOutguardEngine} from "./IOutguardEngine.sol";

/// @title Encoder219 (IGuardEncoder V2)
/// @notice The 219-input builder and personal-notebook learner of the P4 chips, FULL (G1/G2/G3 chips) and JOINT (one chip
///         in all three slots) alike: both use the same layout (see BrainP4). One contract serves the three guards; `g`
///         only selects the role block. The 7-word-style sparse layout is replaced by 133 words: notebook 0 owns words
///         0..127, notebook 1 words 128..131, notebook 2 word 132 (`slots` names the three a state touches).
contract Encoder219 is IGuardEncoder {
    function inputSchemaId() external pure returns (bytes32) {
        return keccak256("outguardx.input.p4joint219.v1");
    }

    function layoutId() external pure returns (bytes32) {
        return keccak256("outguardx.notebook.p4.v1");
    }

    function learningPolicyId() external pure returns (bytes32) {
        return keccak256("outguardx.learn.sat2.v1");
    }

    function nIn() external pure returns (uint32) {
        return uint32(BrainP4.NIN);
    }

    function slots(IOutguardEngine.Snapshot calldata s) external pure returns (uint256[3] memory) {
        R.State memory st = s.s;
        return BrainP4.slots(st, s.last6, s.last6Len);
    }

    function encode(IOutguardEngine.Snapshot calldata s, uint8 g, uint256[3] calldata words)
        external
        pure
        returns (bytes memory input)
    {
        R.State memory st = s.s;
        uint256[3] memory nb = s.nb;
        uint256[3] memory w = words;
        return BrainP4.features(st, nb, s.last6, s.last6Len, g, w);
    }

    function learn(IOutguardEngine.Snapshot calldata before, uint256[3] calldata words, uint8 move)
        external
        pure
        returns (uint256[3] memory)
    {
        R.State memory st = before.s;
        uint256[3] memory w = words;
        return BrainP4.learn(st, before.last6, before.last6Len, w, move);
    }
}

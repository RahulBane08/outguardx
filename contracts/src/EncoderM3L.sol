// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OutguardRules as R} from "./OutguardRules.sol";
import {BrainM3L} from "./BrainM3L.sol";
import {IGuardEncoder} from "./IGuard.sol";

/// @title EncoderM3L
/// @notice The M3-L chip's 186-bit input builder and personal-notebook learner behind IGuardEncoder.
///         A thin wrapper: the logic is BrainM3L.features / BrainM3L.learn, unchanged.
contract EncoderM3L is IGuardEncoder {
    function NIN() external pure returns (uint32) {
        return uint32(BrainM3L.NFEATURES);
    }

    function MEM_LAYOUT() external pure returns (bytes32) {
        return keccak256("BrainM3L.personal.v1");
    }

    function encode(R.State calldata s, uint256[3] calldata nb, uint256[7] calldata personal)
        external
        pure
        returns (bytes memory input)
    {
        BrainM3L.Personal memory p;
        p.w = personal;
        return BrainM3L.features(s, nb, p);
    }

    function learn(uint256[7] calldata personal, R.State calldata before, uint8 move)
        external
        pure
        returns (uint256[7] memory)
    {
        BrainM3L.Personal memory p;
        p.w = personal;
        return BrainM3L.learn(p, before, move).w;
    }
}

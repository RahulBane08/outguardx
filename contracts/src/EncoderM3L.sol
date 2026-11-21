// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OutguardRules as R} from "./OutguardRules.sol";
import {BrainM3L} from "./BrainM3L.sol";
import {IGuardEncoder} from "./IGuardEncoder.sol";
import {IOutguardEngine} from "./IOutguardEngine.sol";

/// @title EncoderM3L (V2)
/// @notice The M3-L chip's 186-bit input builder and personal-notebook learner behind IGuardEncoder V2.
///         A thin wrapper: the logic is BrainM3L.features / BrainM3L.learn, unchanged. The 7-word personal layout
///         (nb0 words 0-1, nb1 words 2-5, nb2 word 6) is sparse here: `slots` names the three words a state touches
///         (base(k) + (ctx >> 5)), the Brains passes exactly those, and they are put back into their places in a
///         7-word BrainM3L.Personal (the other words are never read for that state).
contract EncoderM3L is IGuardEncoder {
    function inputSchemaId() external pure returns (bytes32) {
        return keccak256("BrainM3L.input.v1");
    }

    /// the id the old (7-word) encoder used: the notebooks keep their meaning
    function layoutId() external pure returns (bytes32) {
        return keccak256("BrainM3L.personal.v1");
    }

    function learningPolicyId() external pure returns (bytes32) {
        return keccak256("BrainM3L.learn.v1");
    }

    function nIn() external pure returns (uint32) {
        return uint32(BrainM3L.NFEATURES);
    }

    function slots(IOutguardEngine.Snapshot calldata s, uint8) external pure returns (uint256[3] memory) {
        R.State memory st = s.s;
        return BrainM3L.slots(st);
    }

    function encode(IOutguardEngine.Snapshot calldata s, uint8, uint256[3] calldata words)
        external
        pure
        returns (bytes memory input)
    {
        R.State memory st = s.s;
        uint256[3] memory nb = s.nb;
        return BrainM3L.features(st, nb, _personal(st, words));
    }

    function learn(IOutguardEngine.Snapshot calldata before, uint8, uint256[3] calldata words, uint8 move)
        external
        pure
        returns (uint256[3] memory out)
    {
        R.State memory st = before.s;
        uint256[3] memory sl = BrainM3L.slots(st);
        BrainM3L.Personal memory q = BrainM3L.learn(_personal(st, words), st, move);
        for (uint256 k; k < 3; k++) {
            out[k] = q.w[sl[k]];
        }
    }

    function _personal(R.State memory st, uint256[3] calldata words) private pure returns (BrainM3L.Personal memory p) {
        uint256[3] memory sl = BrainM3L.slots(st);
        for (uint256 k; k < 3; k++) {
            p.w[sl[k]] = words[k];
        }
    }
}

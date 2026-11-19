// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OutguardRules as R} from "./OutguardRules.sol";

/// One guard's input builder + personal-notebook learner. Pure: it holds no state, so pinning its code hash freezes it.
interface IGuardEncoder {
    /// number of input bits of the chip this encoder feeds
    function NIN() external view returns (uint32);
    /// id of the personal-notebook layout this encoder reads/writes = keccak256 of an explicit schema name;
    /// any change to read/write semantics MUST use a new id
    function MEM_LAYOUT() external view returns (bytes32);
    /// the chip input for the state BEFORE the move, packed LSB first: exactly (NIN + 7) / 8 bytes
    function encode(R.State calldata s, uint256[3] calldata nb, uint256[7] calldata personal)
        external
        pure
        returns (bytes memory input);
    /// the personal notebook after the player took `move` from the PRE-move state `before`
    function learn(uint256[7] calldata personal, R.State calldata before, uint8 move)
        external
        pure
        returns (uint256[7] memory);
}

/// The three guards' brains behind one address: guard g in 0..2 = (chip id, encoder).
interface IGuardBrains {
    function predict(uint8 g, R.State calldata s, uint256[3] calldata nb, uint256[7] calldata personal)
        external
        view
        returns (uint8 top, uint8 second, uint8 conf);
    function learn(uint8 g, uint256[7] calldata personal, R.State calldata before, uint8 move)
        external
        view
        returns (uint256[7] memory);
    function gasFloor(uint8 g) external view returns (uint256);
    function chipId(uint8 g) external view returns (uint256);
    function encoder(uint8 g) external view returns (address);
    function memLayout(uint8 g) external view returns (bytes32);
}

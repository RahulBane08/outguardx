// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Packing of the brain chip's 136-bit input and decoding of its 6-bit output.
library BrainIO {
    error HistTooLarge();
    error MaskTooLarge();
    error BadOutputLength();
    error HighBitsSet();

    /// 16 counter bytes little-endian (lowest byte first), then hist | mask << 4.
    function pack(uint128 counters, uint8 hist, uint8 mask) internal pure returns (bytes memory out) {
        if (hist > 15) revert HistTooLarge();
        if (mask > 15) revert MaskTooLarge();
        out = new bytes(17);
        for (uint256 i; i < 16; i++) {
            out[i] = bytes1(uint8(counters >> (8 * i)));
        }
        out[16] = bytes1(hist | (mask << 4));
    }

    function decode(bytes memory out) internal pure returns (uint8 top, uint8 second, uint8 conf) {
        if (out.length != 1) revert BadOutputLength();
        uint8 b = uint8(out[0]);
        if (b >> 6 != 0) revert HighBitsSet();
        top = b & 3;
        second = (b >> 2) & 3;
        conf = (b >> 4) & 3;
    }
}

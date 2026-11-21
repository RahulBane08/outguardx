// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// Evaluates a taped-out style NAND netlist in Solidity (the same format as the chip_*.json "netlist": 7 bytes per gate,
/// byte 0 = 0, bytes 1..3 and 4..6 = the two input signal ids, big endian). Signals: 0 = 0, 1 = 1, 2.. = the input bits
/// (bit i of the packed input, LSB first), then one signal per gate = NAND of its two inputs. The chip's output bits are
/// the LAST nOut gates, output bit j = signal (last - nOut + 1 + j) (== sim brain_m3l.eval_chip / train.compile_net).
library NetlistEval {
    function eval(bytes memory nl, uint256 nIn, bytes memory input, uint256 nOut) internal pure returns (uint256 out) {
        require(nl.length % 7 == 0, "netlist length");
        require(input.length == (nIn + 7) / 8, "input length");
        uint256 gates = nl.length / 7;
        bytes memory sig = new bytes(2 + nIn + gates);
        sig[1] = 0x01;
        for (uint256 i; i < nIn; i++) {
            sig[2 + i] = bytes1((uint8(input[i >> 3]) >> (i & 7)) & 1);
        }
        assembly ("memory-safe") {
            let nlp := add(nl, 0x20)
            let sp := add(sig, 0x20)
            let first := add(2, nIn)
            for { let i := 0 } lt(i, gates) { i := add(i, 1) } {
                let w := mload(add(nlp, mul(i, 7)))
                // byte 0 must be 0
                if shr(248, w) { revert(0, 0) }
                let a := and(shr(224, w), 0xffffff)
                let b := and(shr(200, w), 0xffffff)
                let x := and(byte(0, mload(add(sp, a))), byte(0, mload(add(sp, b))))
                mstore8(add(sp, add(first, i)), xor(1, x))
            }
        }
        uint256 last = 1 + nIn + gates;
        for (uint256 j; j < nOut; j++) {
            out |= uint256(uint8(sig[last - nOut + 1 + j])) << j;
        }
    }
}

/// Stand-in TapeOut processor that really evaluates the netlists registered with `set` (processor interface the Brains
/// uses: netlist, circuitInfo, eval). nIn / nOut as declared per chip.
contract NetlistCPU {
    mapping(uint256 => bytes) internal nls;
    mapping(uint256 => uint32) internal nins;

    function set(uint256 id, uint32 nIn_, bytes calldata netlist_) external {
        nls[id] = netlist_;
        nins[id] = nIn_;
    }

    function netlist(uint256 id) external view returns (bytes memory) {
        return nls[id];
    }

    function circuitInfo(uint256 id) external view returns (uint32, uint32, uint32, uint32) {
        require(nls[id].length != 0, "no circuit");
        return (nins[id], 6, 0, uint32(nls[id].length / 7));
    }

    function eval(uint256 id, bytes calldata input) external view returns (bytes memory o) {
        bytes memory nl = nls[id];
        require(nl.length != 0, "no circuit");
        uint256 r = NetlistEval.eval(nl, nins[id], input, 6);
        o = new bytes(1);
        o[0] = bytes1(uint8(r));
    }
}

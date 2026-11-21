// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// Stand-in for the TapeOut processor. `eval(id, input)` answers from a table keyed by the exact input bytes
/// (so a wrongly built input is "unknown" and reverts), or misbehaves in one chosen way.
contract MockCPU {
    enum Mode {
        GOOD, // table answer, well-formed: ABI bytes of length 1
        REVERT, // reverts
        TWO_BYTES, // ABI bytes of length 2 (96 bytes of returndata)
        ZERO_BYTES, // ABI bytes of length 0 (64 bytes)
        EMPTY, // no returndata at all
        TRAILING, // length 1 but one extra word after it (128 bytes)
        LONG, // ABI bytes of length 33 (128 bytes)
        FORCED, // `forced` byte, well-formed (used to send illegal / high-bit bytes)
        BURN, // invalid opcode: eats all the gas it was given
        WRONG_OFFSET, // 96 bytes, but the offset word is 0x40
        PAD_NONZERO, // 96 bytes, length 1, but a nonzero padding byte after the answer byte
        BURN_THEN_GOOD // eats gas down to ~3000, then answers well
    }

    uint256 public immutable chipId;
    Mode public mode;
    uint8 public forced;
    /// GOOD / BURN_THEN_GOOD: revert unless gasleft() >= wantGas on entry (0 = no check)
    uint256 public wantGas;
    uint32 public nIn = 186;
    uint32 public nOut = 6;
    uint32 public gates = 4149;
    mapping(bytes32 => uint256) internal ans; // answer | 0x100 when present

    constructor(uint256 id) {
        chipId = id;
    }

    function setMode(Mode m) external {
        mode = m;
    }

    function setForced(uint8 b) external {
        forced = b;
    }

    function setWantGas(uint256 g) external {
        wantGas = g;
    }

    function setInfo(uint32 i, uint32 o, uint32 g) external {
        nIn = i;
        nOut = o;
        gates = g;
    }

    function setAnswer(bytes calldata input, uint8 out) external {
        ans[keccak256(input)] = uint256(out) | 0x100;
    }

    function load(bytes[] calldata ins, uint256[] calldata outs) external {
        for (uint256 i; i < ins.length; i++) {
            ans[keccak256(ins[i])] = outs[i] | 0x100;
        }
    }

    function answerOf(bytes calldata input) external view returns (bool known, uint8 out) {
        uint256 a = ans[keccak256(input)];
        return (a != 0, uint8(a));
    }

    /// the mock netlist: ChipsBase._nl(id) is its keccak256
    function netlist(uint256 id) external pure returns (bytes memory) {
        return abi.encodePacked("mock-netlist", id);
    }

    function circuitInfo(uint256 id) external view returns (uint32, uint32, uint32, uint32) {
        require(id == chipId, "no circuit");
        return (nIn, nOut, 0, gates);
    }

    function eval(uint256 id, bytes calldata input) external view returns (bytes memory) {
        Mode m = mode;
        if (id != chipId) revert("no circuit");
        if (m == Mode.REVERT) revert("mock: eval reverts");
        if (m == Mode.BURN) {
            assembly {
                invalid()
            }
        }
        uint256 w = wantGas;
        if (w != 0 && gasleft() < w) revert("mock: not enough gas forwarded");
        uint256 b;
        if (m == Mode.FORCED || m == Mode.TWO_BYTES || m == Mode.ZERO_BYTES || m == Mode.TRAILING || m == Mode.LONG) {
            b = forced;
        } else if (m != Mode.EMPTY) {
            uint256 a = ans[keccak256(input)];
            require(a != 0, "mock: unknown input");
            b = a & 0xff;
        }
        if (m == Mode.BURN_THEN_GOOD) {
            while (gasleft() > 3000) {}
        }
        assembly {
            mstore(0, 0x20)
            mstore(0x20, 1)
            mstore(0x40, shl(248, b))
            switch m
            case 2 {
                // TWO_BYTES
                mstore(0x20, 2)
                return(0, 0x60)
            }
            case 3 {
                // ZERO_BYTES
                mstore(0x20, 0)
                return(0, 0x40)
            }
            case 4 {
                // EMPTY
                return(0, 0)
            }
            case 5 {
                // TRAILING
                mstore(0x60, 0)
                return(0, 0x80)
            }
            case 6 {
                // LONG
                mstore(0x20, 33)
                mstore(0x60, 0)
                return(0, 0x80)
            }
            case 9 {
                // WRONG_OFFSET
                mstore(0, 0x40)
                return(0, 0x60)
            }
            case 10 {
                // PAD_NONZERO
                mstore(0x40, or(shl(248, b), 1))
                return(0, 0x60)
            }
            default {
                return(0, 0x60)
            }
        }
    }
}

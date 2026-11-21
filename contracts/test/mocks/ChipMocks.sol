// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OutguardRules as R} from "../../src/OutguardRules.sol";
import {IGuardEncoder} from "../../src/IGuardEncoder.sol";
import {IOutguardEngine} from "../../src/IOutguardEngine.sol";

/// Answers per chip id (one byte each) and misbehaves in one chosen way.
contract MultiCPU {
    enum Mode {
        GOOD,
        REVERT,
        BURN,
        TWO_BYTES,
        ZERO_BYTES,
        EMPTY,
        TRAILING,
        LONG,
        WRONG_OFFSET,
        PAD_NONZERO
    }

    Mode public mode;
    uint256 public wantGas;
    mapping(uint256 => uint256) public answer; // byte | 0x100 when the id exists
    mapping(uint256 => uint32) public gatesOf;
    mapping(uint256 => uint32) public nInOf;
    mapping(uint256 => uint32) public nOutOf; // 0 = 6 (the real chips)

    function setNOut(uint256 id, uint32 n) external {
        nOutOf[id] = n;
    }

    function setNIn(uint256 id, uint32 n) external {
        nInOf[id] = n;
    }

    function add(uint256 id, uint8 b, uint32 nIn, uint32 gates) external {
        answer[id] = uint256(b) | 0x100;
        nInOf[id] = nIn;
        gatesOf[id] = gates;
    }

    function setMode(Mode m) external {
        mode = m;
    }

    function setByte(uint256 id, uint8 b) external {
        answer[id] = uint256(b) | 0x100;
    }

    function setWantGas(uint256 g) external {
        wantGas = g;
    }

    function setGates(uint256 id, uint32 g) external {
        gatesOf[id] = g;
    }

    /// the mock netlist: ChipsBase._nl(id) is its keccak256
    function netlist(uint256 id) external pure virtual returns (bytes memory) {
        return abi.encodePacked("mock-netlist", id);
    }

    function circuitInfo(uint256 id) external view returns (uint32, uint32, uint32, uint32) {
        require(answer[id] != 0, "no circuit");
        return (nInOf[id], nOutOf[id] == 0 ? 6 : nOutOf[id], 0, gatesOf[id]);
    }

    function eval(uint256 id, bytes calldata) external view returns (bytes memory) {
        uint256 a = answer[id];
        require(a != 0, "no circuit");
        Mode m = mode;
        if (m == Mode.REVERT) revert("mock");
        if (m == Mode.BURN) {
            assembly {
                invalid()
            }
        }
        uint256 w = wantGas;
        if (w != 0 && gasleft() < w) revert("mock: not enough gas forwarded");
        uint256 b = a & 0xff;
        assembly {
            mstore(0, 0x20)
            mstore(0x20, 1)
            mstore(0x40, shl(248, b))
            switch m
            case 3 {
                mstore(0x20, 2)
                return(0, 0x60)
            }
            case 4 {
                mstore(0x20, 0)
                return(0, 0x40)
            }
            case 5 { return(0, 0) }
            case 6 {
                mstore(0x60, 0)
                return(0, 0x80)
            }
            case 7 {
                mstore(0x20, 33)
                mstore(0x60, 0)
                return(0, 0x80)
            }
            case 8 {
                mstore(0, 0x40)
                return(0, 0x60)
            }
            case 9 {
                mstore(0x40, or(shl(248, b), 1))
                return(0, 0x60)
            }
            default { return(0, 0x60) }
        }
    }
}

/// Mock chip processor for the echo encoders: the answer is the low 6 bits of the first input byte. Per id it can
/// instead answer a fixed byte, revert, or burn (almost) all the gas it is given and then still answer.
contract EchoCPU {
    mapping(uint256 => bool) public exists;
    mapping(uint256 => uint32) public nInOf;
    mapping(uint256 => uint32) public gatesOf;
    mapping(uint256 => uint256) public fixedAns; // byte | 0x100
    mapping(uint256 => bool) public failId;
    mapping(uint256 => bool) public burnId;

    function add(uint256 id, uint32 nIn, uint32 gates) external {
        exists[id] = true;
        nInOf[id] = nIn;
        gatesOf[id] = gates;
    }

    function setFixed(uint256 id, uint8 b) external {
        fixedAns[id] = uint256(b) | 0x100;
    }

    function setFail(uint256 id, bool v) external {
        failId[id] = v;
    }

    function setBurn(uint256 id, bool v) external {
        burnId[id] = v;
    }

    /// the mock netlist: ChipsBase._nl(id) is its keccak256
    function netlist(uint256 id) external pure returns (bytes memory) {
        return abi.encodePacked("mock-netlist", id);
    }

    function circuitInfo(uint256 id) external view returns (uint32, uint32, uint32, uint32) {
        require(exists[id], "no circuit");
        return (nInOf[id], 6, 0, gatesOf[id]);
    }

    function eval(uint256 id, bytes calldata input) external view returns (bytes memory o) {
        require(exists[id], "no circuit");
        if (failId[id]) revert("mock: chip fails");
        if (burnId[id]) {
            assembly {
                for {} gt(gas(), 6000) {} {}
            }
        }
        o = new bytes(1);
        uint256 f = fixedAns[id];
        o[0] = f != 0 ? bytes1(uint8(f)) : bytes1(uint8(input[0]) & 0x3f);
    }
}

/// V2 test encoder, nIn 8: the chip input is the 1-byte M0 view of guard `g` (top | second << 2 | conf << 4) taken
/// from R.baseView, conf shifted by `_shift`. Paired with EchoCPU the "trained" guard reproduces M0 exactly (shift 0).
/// Sparse words 10, 11, 12; learn writes [w0 + inc, w1 + 1, w2 + move + 1] so a wrong move / slot / learn count shows.
abstract contract EchoEnc is IGuardEncoder {
    function _lay() internal pure virtual returns (bytes32);
    function _shift() internal pure virtual returns (uint8);
    function _inc() internal pure virtual returns (uint256);

    function inputSchemaId() external pure returns (bytes32) {
        return keccak256("Echo.input.v1");
    }

    function layoutId() external pure returns (bytes32) {
        return _lay();
    }

    function learningPolicyId() external pure returns (bytes32) {
        return keccak256("Echo.learn.v1");
    }

    function nIn() external pure returns (uint32) {
        return 8;
    }

    function slots(IOutguardEngine.Snapshot calldata) external pure returns (uint256[3] memory) {
        return [uint256(10), 11, 12];
    }

    function encode(IOutguardEngine.Snapshot calldata s, uint8 g, uint256[3] calldata)
        external
        pure
        returns (bytes memory input)
    {
        R.State memory sm = s.s;
        uint256[3] memory nbm = s.nb;
        (uint8[3] memory top, uint8[3] memory second, uint8[3] memory conf,,) = R.baseView(sm, nbm);
        input = new bytes(1);
        input[0] = bytes1(top[g] | (second[g] << 2) | (((conf[g] + _shift()) & 3) << 4));
    }

    function learn(IOutguardEngine.Snapshot calldata, uint256[3] calldata w, uint8 move)
        external
        pure
        returns (uint256[3] memory)
    {
        return [w[0] + _inc(), w[1] + 1, w[2] + move + 1];
    }
}

/// set A: layout v1, shift 0, +1 | set B: layout v3, shift 1, +10 | set C: layout v2, shift 2, +100
/// EchoEncB = layout v1 but other code and learning (shift 1, +10): the LayoutConflict partner of EchoEncA
contract EchoEncA is EchoEnc {
    function _lay() internal pure override returns (bytes32) {
        return keccak256("Echo.personal.v1");
    }

    function _shift() internal pure override returns (uint8) {
        return 0;
    }

    function _inc() internal pure override returns (uint256) {
        return 1;
    }
}

contract EchoEncB is EchoEnc {
    function _lay() internal pure override returns (bytes32) {
        return keccak256("Echo.personal.v1");
    }

    function _shift() internal pure override returns (uint8) {
        return 1;
    }

    function _inc() internal pure override returns (uint256) {
        return 10;
    }
}

/// layout v3 (its own notebook), shift 1, +10: the "set B" of the echo tests
contract EchoEncD is EchoEnc {
    function _lay() internal pure override returns (bytes32) {
        return keccak256("Echo.personal.v3");
    }

    function _shift() internal pure override returns (uint8) {
        return 1;
    }

    function _inc() internal pure override returns (uint256) {
        return 10;
    }
}

contract EchoEncC is EchoEnc {
    function _lay() internal pure override returns (bytes32) {
        return keccak256("Echo.personal.v2");
    }

    function _shift() internal pure override returns (uint8) {
        return 2;
    }

    function _inc() internal pure override returns (uint256) {
        return 100;
    }
}

/// A processor with the SAME chip shape (ids, nIn, gates) as MultiCPU but a different netlist behind every id
contract MultiCPUOther is MultiCPU {
    function netlist(uint256 id) external pure override returns (bytes memory) {
        return abi.encodePacked("other-netlist", id);
    }
}

/// An encoder with a knob per defect, for addSet / think validation. NOT an IGuardEncoder subtype so the functions
/// are free to be non-pure (the Brains still reaches them with a STATICCALL through the interface).
contract KnobEnc {
    uint32 public nInV = 186;
    bytes32 public schema = keccak256("Knob.input.v1");
    bytes32 public layout = keccak256("Knob.personal.v1");
    bytes32 public policy = keccak256("Knob.learn.v1");
    uint256[3] public slotsV = [0, 1, 2];
    /// 1 = encode calls target, 2 = learn calls target, 3 = encode returns 23 bytes, 4/5 = see learn
    uint8 public mode;
    address public target;
    bytes public payload;

    function set(uint32 n, bytes32 sc, bytes32 lay, bytes32 pol) external {
        nInV = n;
        schema = sc;
        layout = lay;
        policy = pol;
    }

    function setSlots(uint256 a, uint256 b, uint256 c) external {
        slotsV = [a, b, c];
    }

    function setCall(uint8 m, address t, bytes calldata p) external {
        mode = m;
        target = t;
        payload = p;
    }

    function inputSchemaId() external view returns (bytes32) {
        return schema;
    }

    function layoutId() external view returns (bytes32) {
        return layout;
    }

    function learningPolicyId() external view returns (bytes32) {
        return policy;
    }

    function nIn() external view returns (uint32) {
        return nInV;
    }

    function slots(IOutguardEngine.Snapshot calldata) external view returns (uint256[3] memory) {
        return slotsV;
    }

    function encode(IOutguardEngine.Snapshot calldata, uint8, uint256[3] calldata) external view returns (bytes memory) {
        if (mode == 1) _bounce();
        return new bytes(mode == 3 ? 23 : (uint256(nInV) + 7) / 8);
    }

    /// mode 4: every learn reverts ; mode 5: +1 on every word
    function learn(IOutguardEngine.Snapshot calldata, uint256[3] calldata w, uint8)
        external
        view
        returns (uint256[3] memory out)
    {
        if (mode == 2) _bounce();
        out = w;
        if (mode == 4 || mode == 5) {
            if (mode == 4) revert("knob: learn reverts");
            for (uint256 k; k < 3; k++) {
                out[k] = w[k] + 1;
            }
        }
    }

    /// call the target (a malicious callback); bubble its revert
    function _bounce() private view {
        (bool ok, bytes memory ret) = target.staticcall(payload);
        if (!ok) {
            assembly {
                revert(add(ret, 0x20), mload(ret))
            }
        }
    }
}

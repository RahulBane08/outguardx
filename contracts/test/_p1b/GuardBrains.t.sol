// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";
import {BrainM3L as B} from "../src/BrainM3L.sol";
import {GuardBrains} from "../src/GuardBrains.sol";
import {EncoderM3L} from "../src/EncoderM3L.sol";
import {IGuardEncoder} from "../src/IGuard.sol";
import {MockCPU} from "./mocks/MockCPU.sol";
import {MockBeacon} from "./mocks/MockBeacon.sol";

/// Answers per chip id (one byte each) and misbehaves in one chosen way, optionally only for gas checks.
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
    uint256 public lastId;
    uint256 public lastLen;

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

    function circuitInfo(uint256 id) external view returns (uint32, uint32, uint32, uint32) {
        require(answer[id] != 0, "no circuit");
        return (nInOf[id], 6, 0, gatesOf[id]);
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

/// An encoder that reports another input width (for the constructor test).
contract WrongWidthEncoder {
    function NIN() external pure returns (uint32) {
        return 48;
    }

    function MEM_LAYOUT() external pure returns (bytes32) {
        return keccak256("Test.personal.v1");
    }
}

contract GuardBrainsTest is Test {
    uint256 constant REAL_ID = 5;
    uint256 constant EVAL_GAS = 10_500_000;
    uint256 constant SETTLE_RESERVE = 700_000;
    address constant IMPL = 0x977f217887E085D298Cb3819cDAD5A0ee35F29B2;
    /// answers per guard in the opening room (Hall: A, S, H legal): top A second S conf 1 / top S second H conf 2 / top H second A conf 3
    uint8 constant ANS0 = 0 | (2 << 2) | (1 << 4);
    uint8 constant ANS1 = 2 | (3 << 2) | (2 << 4);
    uint8 constant ANS2 = 3 | (0 << 2) | (3 << 4);

    MockCPU real;
    MultiCPU multi;
    MockBeacon beacon;
    EncoderM3L enc;
    GuardBrains gbReal; // all 3 guards on the real-chip mock (chip id 5)
    GuardBrains gb; // 3 guards on 3 chip ids of MultiCPU

    function setUp() public {
        vm.etch(IMPL, hex"6000");
        beacon = new MockBeacon(IMPL);
        enc = new EncoderM3L();
        real = new MockCPU(REAL_ID);
        string memory j = vm.readFile("test/vectors/m3l.json");
        bytes[] memory ins = abi.decode(vm.parseJson(j, ".vectors[*].bits_packed"), (bytes[]));
        uint256[] memory outs = abi.decode(vm.parseJson(j, ".vectors[*].out"), (uint256[]));
        real.load(ins, outs);
        gbReal = new GuardBrains(
            address(real),
            address(beacon),
            [REAL_ID, REAL_ID, REAL_ID],
            [address(enc), address(enc), address(enc)],
            [EVAL_GAS, EVAL_GAS, EVAL_GAS],
            SETTLE_RESERVE
        );
        multi = new MultiCPU();
        multi.add(11, ANS0, 186, 4149);
        multi.add(12, ANS1, 186, 4150);
        multi.add(13, ANS2, 186, 4151);
        gb = _deploy([EVAL_GAS, EVAL_GAS, EVAL_GAS]);
    }

    function _deploy(uint256[3] memory gas_) internal returns (GuardBrains) {
        return new GuardBrains(
            address(multi),
            address(beacon),
            [uint256(11), 12, 13],
            [address(enc), address(enc), address(enc)],
            gas_,
            SETTLE_RESERVE
        );
    }

    /// the state a fresh run starts in (OutguardX.startRun)
    function _opening() internal pure returns (R.State memory s) {
        s.hist = 15;
        s.pos1 = 8;
        s.pos2 = R.G2_HOME;
        s.pos3 = 3;
        s.w1 = 1;
        s.w3 = 1;
        s.status = R.ACTIVE;
    }

    function _nb() internal pure returns (uint256[3] memory nb) {}

    function _pers() internal pure returns (uint256[7] memory w) {}

    function _predict(GuardBrains g, uint8 i) internal view returns (uint8, uint8, uint8) {
        return g.predict(i, _opening(), _nb(), _pers());
    }

    function _err(bytes4 sel) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(sel);
    }

    // ------------------------------------------------------------------ (a) real chip vector

    /// the opening state's chip input is vector 0 of the real chip; the answer (24 = A, S, conf 1) is what OutguardXG2 decodes
    function test_a_realChipVectorEqualsG2Path() public view {
        R.State memory s = _opening();
        B.Personal memory p;
        bytes memory input = B.features(s, _nb(), p);
        (bool known, uint8 b) = real.answerOf(input);
        assertTrue(known, "opening input is in the real-chip table");
        assertEq(b, 24, "table answer");
        for (uint8 i; i < 3; i++) {
            (uint8 top, uint8 second, uint8 conf) = gbReal.predict(i, s, _nb(), _pers());
            assertEq(top, b & 3, "top");
            assertEq(second, (b >> 2) & 3, "second");
            assertEq(conf, (b >> 4) & 3, "conf");
        }
    }

    function test_a_learnEqualsBrainM3L() public view {
        R.State memory s = _opening();
        B.Personal memory p;
        uint256[7] memory got = gbReal.learn(1, _pers(), s, 2);
        B.Personal memory exp = B.learn(p, s, 2);
        for (uint256 i; i < 7; i++) {
            assertEq(got[i], exp.w[i], "personal word");
        }
    }

    // ------------------------------------------------------------------ (b) routing

    function test_b_threeChipIdsThreeAnswers() public view {
        (uint8 t0, uint8 s0, uint8 c0) = _predict(gb, 0);
        (uint8 t1, uint8 s1, uint8 c1) = _predict(gb, 1);
        (uint8 t2, uint8 s2, uint8 c2) = _predict(gb, 2);
        assertEq(t0 | (s0 << 2) | (c0 << 4), ANS0, "guard 0");
        assertEq(t1 | (s1 << 2) | (c1 << 4), ANS1, "guard 1");
        assertEq(t2 | (s2 << 2) | (c2 << 4), ANS2, "guard 2");
        assertEq(gb.chipId(0), 11);
        assertEq(gb.chipId(1), 12);
        assertEq(gb.chipId(2), 13);
    }

    /// three chip ids with the SAME shape and gates and different answers: a guard routed to the wrong id passes every
    /// pin and fails only on the answer
    function test_b_sameShapeRoutingByAnswer() public {
        multi.add(21, ANS0, 186, 4149);
        multi.add(22, ANS1, 186, 4149);
        multi.add(23, ANS2, 186, 4149);
        GuardBrains g = new GuardBrains(
            address(multi),
            address(beacon),
            [uint256(21), 22, 23],
            [address(enc), address(enc), address(enc)],
            [EVAL_GAS, EVAL_GAS, EVAL_GAS],
            SETTLE_RESERVE
        );
        uint8[3] memory want = [ANS0, ANS1, ANS2];
        for (uint8 i; i < 3; i++) {
            (uint8 t, uint8 s, uint8 c) = _predict(g, i);
            assertEq(t | (s << 2) | (c << 4), want[i], "guard answer");
        }
        assertTrue(ANS0 != ANS1 && ANS1 != ANS2 && ANS0 != ANS2, "answers discriminate");
    }

    // ------------------------------------------------------------------ (c) pins

    function test_c_encoderCodeChanged() public {
        for (uint8 i; i < 3; i++) {
            bytes memory good = address(enc).code;
            vm.etch(address(enc), bytes.concat(good, hex"00")); // same behaviour, other hash
            vm.expectRevert(_err(GuardBrains.PinMismatch.selector));
            gb.predict(i, _opening(), _nb(), _pers());
            vm.etch(address(enc), good);
            _predict(gb, i); // back to normal
        }
    }

    /// learn() also writes the personal notebook, so it is pinned to the same encoder hash
    function test_c_learnEncoderCodeChanged() public {
        for (uint8 i; i < 3; i++) {
            bytes memory good = address(enc).code;
            vm.etch(address(enc), bytes.concat(good, hex"00"));
            vm.expectRevert(_err(GuardBrains.PinMismatch.selector));
            gb.learn(i, _pers(), _opening(), 0);
            vm.etch(address(enc), good);
            gb.learn(i, _pers(), _opening(), 0); // back to normal
        }
    }

    function test_c_processorCodeChanged() public {
        bytes memory good = address(multi).code;
        vm.etch(address(multi), bytes.concat(good, hex"00"));
        vm.expectRevert(_err(GuardBrains.PinMismatch.selector));
        _predict(gb, 0);
        vm.etch(address(multi), good);
        _predict(gb, 0);
    }

    function test_c_beaconCodeChanged() public {
        bytes memory good = address(beacon).code;
        vm.etch(address(beacon), bytes.concat(good, hex"00"));
        vm.expectRevert(_err(GuardBrains.PinMismatch.selector));
        _predict(gb, 0);
        vm.etch(address(beacon), good);
        _predict(gb, 0);
    }

    function test_c_implementationCodeChanged() public {
        vm.etch(IMPL, hex"600000");
        vm.expectRevert(_err(GuardBrains.PinMismatch.selector));
        _predict(gb, 0);
        vm.etch(IMPL, hex"6000");
        _predict(gb, 0);
    }

    function test_c_beaconPointsElsewhere() public {
        beacon.setImplementation(address(0xBAD));
        vm.expectRevert(_err(GuardBrains.PinMismatch.selector));
        _predict(gb, 0);
        beacon.setImplementation(IMPL);
        _predict(gb, 0);
    }

    /// only the guard whose circuit moved is refused
    function test_c_circuitGatesChangedPerGuard() public {
        multi.setGates(12, 9999);
        _predict(gb, 0);
        vm.expectRevert(_err(GuardBrains.PinMismatch.selector));
        _predict(gb, 1);
        _predict(gb, 2);
        multi.setGates(12, 4150);
        _predict(gb, 1);
    }

    // ------------------------------------------------------------------ (d) malformed answers, every guard

    function _bad(MultiCPU.Mode m, uint8 forcedByte, bytes memory err) internal {
        for (uint8 i; i < 3; i++) {
            multi.setByte(11 + i, forcedByte);
            multi.setMode(m);
            vm.expectRevert(err);
            _predict(gb, i);
        }
        multi.setMode(MultiCPU.Mode.GOOD);
        multi.setByte(11, ANS0);
        multi.setByte(12, ANS1);
        multi.setByte(13, ANS2);
        _predict(gb, 0);
    }

    function test_d_cpuReverts() public {
        _bad(MultiCPU.Mode.REVERT, 0x18, _err(GuardBrains.ChipUnavailable.selector));
    }

    function test_d_cpuBurnsAllGas() public {
        _bad(MultiCPU.Mode.BURN, 0x18, _err(GuardBrains.ChipUnavailable.selector));
    }

    function test_d_twoBytes() public {
        _bad(MultiCPU.Mode.TWO_BYTES, 0x18, _err(GuardBrains.BadChipOutput.selector));
    }

    function test_d_zeroBytes() public {
        _bad(MultiCPU.Mode.ZERO_BYTES, 0x18, _err(GuardBrains.BadChipOutput.selector));
    }

    function test_d_emptyReturndata() public {
        _bad(MultiCPU.Mode.EMPTY, 0x18, _err(GuardBrains.BadChipOutput.selector));
    }

    function test_d_trailingWord() public {
        _bad(MultiCPU.Mode.TRAILING, 0x18, _err(GuardBrains.BadChipOutput.selector));
    }

    function test_d_length33() public {
        _bad(MultiCPU.Mode.LONG, 0x18, _err(GuardBrains.BadChipOutput.selector));
    }

    function test_d_wrongOffset() public {
        _bad(MultiCPU.Mode.WRONG_OFFSET, 0x18, _err(GuardBrains.BadChipOutput.selector));
    }

    function test_d_nonzeroPadding() public {
        _bad(MultiCPU.Mode.PAD_NONZERO, 0x18, _err(GuardBrains.BadChipOutput.selector));
    }

    function test_d_highBit6() public {
        _bad(MultiCPU.Mode.GOOD, 0x58, _err(GuardBrains.BadChipOutput.selector));
    }

    function test_d_highBit7() public {
        _bad(MultiCPU.Mode.GOOD, 0x98, _err(GuardBrains.BadChipOutput.selector));
    }

    /// Hall: R(1) illegal. top R, second S, conf 1
    function test_d_illegalTop() public {
        _bad(MultiCPU.Mode.GOOD, 1 | (2 << 2) | (1 << 4), _err(GuardBrains.BadChipOutput.selector));
    }

    function test_d_illegalSecond() public {
        _bad(MultiCPU.Mode.GOOD, 0 | (1 << 2) | (1 << 4), _err(GuardBrains.BadChipOutput.selector));
    }

    function test_d_topEqualsSecond() public {
        _bad(MultiCPU.Mode.GOOD, 2 | (2 << 2) | (1 << 4), _err(GuardBrains.BadChipOutput.selector));
    }

    // ------------------------------------------------------------------ (e) gas floor per guard

    /// gas the mock spends before its gas check, rounded up (same as OutguardXG2Test)
    /// Assumes a WARM mock (normal forge test). Under --isolate or --gas-report each call is its own tx, the mock's entry
    /// is cold (~13.3k measured s21) and the test_e_gasFloorGuard* "hi must succeed" probes fail on the mock's own check,
    /// not on the floor. Kept tight on purpose: a larger slack would hide a short forward. Run these without --isolate.
    uint256 constant MOCK_ENTRY = 5000;

    function _probe(GuardBrains g, uint8 i, uint256 callerGas) internal returns (bool ok, bytes memory ret) {
        uint256 id = vm.snapshotState();
        (ok, ret) =
            address(g).call{gas: callerGas}(abi.encodeCall(GuardBrains.predict, (i, _opening(), _nb(), _pers())));
        vm.revertToState(id);
    }

    function _isInsufficient(bytes memory ret) internal pure returns (bool) {
        return ret.length == 68 && bytes4(ret) == GuardBrains.InsufficientGas.selector;
    }

    /// smallest caller gas for which predict does not stop with InsufficientGas
    function _boundary(GuardBrains g, uint8 i) internal returns (uint256 lo, bytes memory retLo, uint256 hi) {
        lo = g.gasFloor(i) - 1;
        bool ok;
        (ok, retLo) = _probe(g, i, lo);
        assertTrue(!ok && _isInsufficient(retLo), "lo must be insufficient");
        hi = g.gasFloor(i) + 3_000_000;
        (ok,) = _probe(g, i, hi);
        assertTrue(ok, "hi must succeed");
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            bytes memory ret;
            (ok, ret) = _probe(g, i, mid);
            if (!ok && _isInsufficient(ret)) {
                lo = mid;
                retLo = ret;
            } else {
                hi = mid;
            }
        }
    }

    function _floorCase(uint8 i, uint256 evalGas) internal {
        uint256[3] memory gs = [EVAL_GAS, EVAL_GAS, EVAL_GAS];
        gs[i] = evalGas;
        GuardBrains g = _deploy(gs);
        // the child must really receive evalGas (minus the mock's own dispatch)
        multi.setWantGas(evalGas - MOCK_ENTRY);
        uint256 need = g.gasFloor(i);
        uint256 fwd = (evalGas * 64 + 62) / 63;
        uint256 settle = evalGas + SETTLE_RESERVE;
        assertEq(need, (fwd > settle ? fwd : settle) + 200, "need formula");
        (uint256 lo, bytes memory retLo, uint256 hi) = _boundary(g, i);
        // just below the floor: the revert carries (need, have) with have = need - 1 exactly
        (uint256 gotNeed, uint256 gotHave) = abi.decode(_tail(retLo), (uint256, uint256));
        assertEq(gotNeed, need, "reported need");
        assertEq(gotHave, need - 1, "reported have: one below the floor");
        assertEq(lo + 1, hi, "boundary found");
        // at the floor: the call is made, the child had its gas, the guard answers
        (bool ok, bytes memory ret) = _probe(g, i, hi);
        assertTrue(ok, "at the floor the call is made");
        (uint8 t, uint8 s, uint8 c) = abi.decode(ret, (uint8, uint8, uint8));
        uint8 want = i == 0 ? ANS0 : i == 1 ? ANS1 : ANS2;
        assertEq(t | (s << 2) | (c << 4), want, "answer at the floor");
        multi.setWantGas(0);
    }

    function _tail(bytes memory ret) internal pure returns (bytes memory out) {
        out = new bytes(ret.length - 4);
        for (uint256 k; k < out.length; k++) {
            out[k] = ret[k + 4];
        }
    }

    function test_e_gasFloorGuard0() public {
        _floorCase(0, EVAL_GAS);
    }

    function test_e_gasFloorGuard1() public {
        _floorCase(1, 8_000_000);
    }

    function test_e_gasFloorGuard2() public {
        _floorCase(2, 12_000_000);
    }

    /// reserve-bound (settle > forward) and forward-bound (forward > settle) both exact
    function test_e_gasFloorValues() public {
        assertEq(gb.gasFloor(0), 11_200_200);
        GuardBrains g = new GuardBrains(
            address(multi),
            address(beacon),
            [uint256(11), 12, 13],
            [address(enc), address(enc), address(enc)],
            [EVAL_GAS, EVAL_GAS, EVAL_GAS],
            100_000
        );
        assertEq(g.gasFloor(1), 10_666_867);
    }

    // ------------------------------------------------------------------ (f) constructor

    function test_f_encoderWidthMismatch() public {
        WrongWidthEncoder w = new WrongWidthEncoder();
        vm.expectRevert(_err(GuardBrains.WrongCircuit.selector));
        new GuardBrains(
            address(multi),
            address(beacon),
            [uint256(11), 12, 13],
            [address(enc), address(w), address(enc)],
            [EVAL_GAS, EVAL_GAS, EVAL_GAS],
            SETTLE_RESERVE
        );
    }

    function test_f_chipWidthMismatch() public {
        multi.add(14, ANS0, 48, 91);
        vm.expectRevert(_err(GuardBrains.WrongCircuit.selector));
        new GuardBrains(
            address(multi),
            address(beacon),
            [uint256(11), 12, 14],
            [address(enc), address(enc), address(enc)],
            [EVAL_GAS, EVAL_GAS, EVAL_GAS],
            SETTLE_RESERVE
        );
    }

    function test_f_encoderNoCode() public {
        vm.expectRevert(abi.encodeWithSelector(GuardBrains.NoCode.selector, address(0xE0A)));
        new GuardBrains(
            address(multi),
            address(beacon),
            [uint256(11), 12, 13],
            [address(enc), address(enc), address(0xE0A)],
            [EVAL_GAS, EVAL_GAS, EVAL_GAS],
            SETTLE_RESERVE
        );
    }

    function test_f_procBeaconImplNoCode() public {
        MockBeacon b2 = new MockBeacon(address(0xBAD));
        uint256[3] memory ids = [uint256(11), 12, 13];
        address[3] memory es = [address(enc), address(enc), address(enc)];
        uint256[3] memory gs = [EVAL_GAS, EVAL_GAS, EVAL_GAS];
        vm.expectRevert(abi.encodeWithSelector(GuardBrains.NoCode.selector, address(0xBAD)));
        new GuardBrains(address(multi), address(b2), ids, es, gs, SETTLE_RESERVE);
        vm.expectRevert(abi.encodeWithSelector(GuardBrains.NoCode.selector, address(0xBEEF)));
        new GuardBrains(address(multi), address(0xBEEF), ids, es, gs, SETTLE_RESERVE);
        vm.expectRevert(abi.encodeWithSelector(GuardBrains.NoCode.selector, address(0xC0DE)));
        new GuardBrains(address(0xC0DE), address(beacon), ids, es, gs, SETTLE_RESERVE);
    }

    // ------------------------------------------------------------------ (g) BadGuard

    function test_g_badGuard() public {
        vm.expectRevert(_err(GuardBrains.BadGuard.selector));
        _predict(gb, 3);
        vm.expectRevert(_err(GuardBrains.BadGuard.selector));
        gb.learn(3, _pers(), _opening(), 0);
        vm.expectRevert(_err(GuardBrains.BadGuard.selector));
        gb.gasFloor(3);
    }
}

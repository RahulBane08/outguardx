// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";
import {BrainM3L as B} from "../src/BrainM3L.sol";
import {OutguardKernel} from "../src/OutguardKernel.sol";
import {OutguardBrains} from "../src/OutguardBrains.sol";
import {ChipCall} from "../src/ChipCall.sol";
import {EncoderM3L} from "../src/EncoderM3L.sol";
import {IOutguardEngine} from "../src/IOutguardEngine.sol";
import {IRescueRun} from "../src/IOutguardRescue.sol";
import {ChipsBase} from "./ChipsBase.sol";
import {MockBeacon} from "./mocks/MockBeacon.sol";
import {MockCPU} from "./mocks/MockCPU.sol";
import {MultiCPU, MultiCPUOther, EchoCPU, EchoEncA, EchoEncB, EchoEncC, KnobEnc} from "./mocks/ChipMocks.sol";
import {ChipsDiffEngine} from "./OutguardChipsDiff.t.sol";
import {ridOf, turnOf, prevRun, untilOf} from "./RunIdOf.sol";

/// A Brains V2 for the upgrade test: same code plus one new function.
contract BrainsV2 is OutguardBrains {
    constructor(address proc, address beacon, uint256 reserve) OutguardBrains(proc, beacon, reserve) {}

    function version() external pure returns (uint256) {
        return 2;
    }
}

/// A Brains V2 that bumped the execution epoch (what a real V2 does by editing EXEC_EPOCH).
contract BrainsV2Epoch2 is OutguardBrains {
    constructor(address proc, address beacon, uint256 reserve) OutguardBrains(proc, beacon, reserve) {}

    function _execEpoch() internal pure override returns (uint32) {
        return 2;
    }
}

/// A processor pinned at construction that calls back (STATICCALL, as the eval frame is read-only) into `target`
/// during eval and answers a DIFFERENT legal chip byte for each way the callback ended, so a test can read what the
/// callback saw: the Brains lock error / an empty revert (a write attempted in a static frame) / success.
contract MalProc {
    uint8 internal constant LOCK = 0 | (2 << 2) | (1 << 4); // callback died on ReentrancyGuardReentrantCall
    uint8 internal constant EMPTY = 2 | (3 << 2) | (2 << 4); // callback died with empty revert data
    uint8 internal constant OTHER = 3 | (0 << 2) | (3 << 4); // callback died on some other data
    uint8 internal constant OK = 3 | (2 << 2); // callback succeeded

    address public target;
    bytes public payload;

    function arm(address t, bytes calldata p) external {
        target = t;
        payload = p;
    }

    function netlist(uint256 id) external pure returns (bytes memory) {
        return abi.encodePacked("mock-netlist", id);
    }

    function circuitInfo(uint256) external pure returns (uint32, uint32, uint32, uint32) {
        return (186, 6, 0, 4149);
    }

    function eval(uint256, bytes calldata) external view returns (bytes memory o) {
        (bool ok, bytes memory ret) = target.staticcall(payload);
        uint8 b = OK;
        if (!ok) {
            if (ret.length == 0) b = EMPTY;
            else if (bytes4(ret) == ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector) b = LOCK;
            else b = OTHER;
        }
        o = new bytes(1);
        o[0] = bytes1(b);
    }
}

/// Shared fixture: beacon + impl pin, one processor, the three proxies, an open chips edition per set.
abstract contract BrainsFixture is ChipsBase {
    MockBeacon internal beacon;
    EncoderM3L internal encM3L;
    uint256 internal nPlayers;

    function _fixtureBase(address proc) internal {
        vm.roll(1000);
        vm.etch(IMPL, hex"6000");
        beacon = new MockBeacon(IMPL);
        encM3L = new EncoderM3L();
        _deployStack(address(this));
        _deployBrains(proc, address(beacon));
    }

    function _err(bytes4 sel) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(sel);
    }

    function _fresh(uint16 ed) internal returns (address p) {
        p = address(uint160(0xA000 + nPlayers++));
        _startOn(p, ed);
    }

    function _firstLegal(address p) internal view returns (uint8 m) {
        uint8 mask = game.legalMoves(p);
        while ((mask >> m) & 1 == 0) m++;
    }

    function _fc(address p) internal view returns (uint8 mask, IOutguardEngine.Forecasts memory f) {
        return brains.forecasts(p);
    }

    function _byteOf(IOutguardEngine.Forecasts memory f, uint8 g) internal pure returns (uint8) {
        return f.top[g] | (f.second[g] << 2) | (f.conf[g] << 4);
    }
}

// ====================================================================================================
// MultiCPU: routing, pins, malformed answers, gas floor, think rules, cache binding, reentrancy, upgrade
// ====================================================================================================
contract OutguardBrainsTest is BrainsFixture {
    /// answers in the opening room: top A second S conf 1 / top S second H conf 2 / top H second A conf 3
    uint8 constant ANS0 = 0 | (2 << 2) | (1 << 4);
    uint8 constant ANS1 = 2 | (3 << 2) | (2 << 4);
    uint8 constant ANS2 = 3 | (0 << 2) | (3 << 4);

    MultiCPU internal multi;
    uint16 internal setM;
    uint16 internal edM;
    uint256 internal constant BRAINS_BASE = 0x8fc1a321c736a2479f9e22119f93443037c2febd355ce4393e86d5b4939d2400;

    function setUp() public {
        multi = new MultiCPU();
        multi.add(11, ANS0, 186, 4149);
        multi.add(12, ANS1, 186, 4150);
        multi.add(13, ANS2, 186, 4151);
        _fixtureBase(address(multi));
        setM = _addSet([uint256(11), 12, 13], [address(encM3L), address(encM3L), address(encM3L)], EVAL_GAS);
        edM = _addChipsEdition(setM);
    }

    // ------------------------------------------------------------------ routing

    function test_route_threeChipIdsThreeAnswers() public {
        address p = _fresh(edM);
        _thinkAll(p);
        (uint8 mask, IOutguardEngine.Forecasts memory f) = _fc(p);
        assertEq(mask, 7);
        assertEq(_byteOf(f, 0), ANS0, "guard 0");
        assertEq(_byteOf(f, 1), ANS1, "guard 1");
        assertEq(_byteOf(f, 2), ANS2, "guard 2");
        (bool open, OutguardBrains.GuardCfg[3] memory g) = brains.getSet(setM);
        assertTrue(open);
        assertEq(g[0].chipId, 11);
        assertEq(g[1].chipId, 12);
        assertEq(g[2].chipId, 13);
        assertEq(g[1].gates, 4150, "gates pinned per guard");
        assertEq(g[0].encoderCodehash, address(encM3L).codehash);
        assertEq(g[0].layoutId, keccak256("BrainM3L.personal.v1"));
    }

    /// three chip ids with the SAME shape and gates and different answers: a guard routed to the wrong id passes every
    /// pin and fails only on the answer
    function test_route_sameShapeRoutingByAnswer() public {
        multi.add(21, ANS0, 186, 4149);
        multi.add(22, ANS1, 186, 4149);
        multi.add(23, ANS2, 186, 4149);
        uint16 s = _addSet([uint256(21), 22, 23], [address(encM3L), address(encM3L), address(encM3L)], EVAL_GAS);
        address p = _fresh(_addChipsEdition(s));
        _thinkAll(p);
        (, IOutguardEngine.Forecasts memory f) = _fc(p);
        assertEq(_byteOf(f, 0), ANS0);
        assertEq(_byteOf(f, 1), ANS1);
        assertEq(_byteOf(f, 2), ANS2);
        assertTrue(ANS0 != ANS1 && ANS1 != ANS2 && ANS0 != ANS2, "answers discriminate");
    }

    // ------------------------------------------------------------------ pins

    function test_pin_encoderCodeChanged_thinkAndLearn() public {
        address p = _fresh(edM);
        bytes memory good = address(encM3L).code;
        for (uint8 g; g < 3; g++) {
            vm.etch(address(encM3L), bytes.concat(good, hex"00")); // same behaviour, other hash
            vm.expectRevert(_err(ChipCall.PinMismatch.selector));
            vm.prank(p);
            brains.think(p, g, ridOf(address(game), p), turnOf(address(game), p));
            vm.etch(address(encM3L), good);
        }
        _thinkAll(p); // back to normal
        _commit(p, 0);
        // learn() also writes the personal notebook: it is pinned to the same encoder hash
        vm.etch(address(encM3L), bytes.concat(good, hex"00"));
        vm.roll(vm.getBlockNumber() + 2);
        vm.expectRevert(_err(ChipCall.PinMismatch.selector));
        vm.prank(p);
        game.reveal(p, 0, SALT);
        vm.etch(address(encM3L), good);
        vm.prank(p);
        game.reveal(p, 0, SALT); // the commit survived; back to normal
    }

    function test_pin_processorBeaconImplCodeChanged() public {
        address p = _fresh(edM);
        bytes memory good = address(multi).code;
        vm.etch(address(multi), bytes.concat(good, hex"00"));
        vm.expectRevert(_err(ChipCall.PinMismatch.selector));
        vm.prank(p);
        brains.think(p, 0, ridOf(address(game), p), turnOf(address(game), p));
        vm.etch(address(multi), good);

        good = address(beacon).code;
        vm.etch(address(beacon), bytes.concat(good, hex"00"));
        vm.expectRevert(_err(ChipCall.PinMismatch.selector));
        vm.prank(p);
        brains.think(p, 0, ridOf(address(game), p), turnOf(address(game), p));
        vm.etch(address(beacon), good);

        vm.etch(IMPL, hex"600000");
        vm.expectRevert(_err(ChipCall.PinMismatch.selector));
        vm.prank(p);
        brains.think(p, 0, ridOf(address(game), p), turnOf(address(game), p));
        vm.etch(IMPL, hex"6000");
        _think(p, 0);
    }

    function test_pin_beaconPointsElsewhere() public {
        address p = _fresh(edM);
        beacon.setImplementation(address(0xBAD));
        vm.expectRevert(_err(ChipCall.PinMismatch.selector));
        vm.prank(p);
        brains.think(p, 0, ridOf(address(game), p), turnOf(address(game), p));
        beacon.setImplementation(IMPL);
        _think(p, 0);
    }

    /// only the guard whose circuit moved is refused
    function test_pin_circuitGatesChangedPerGuard() public {
        address p = _fresh(edM);
        multi.setGates(12, 9999);
        _think(p, 0);
        vm.expectRevert(_err(ChipCall.PinMismatch.selector));
        vm.prank(p);
        brains.think(p, 1, ridOf(address(game), p), turnOf(address(game), p));
        _think(p, 2);
        multi.setGates(12, 4150);
        _think(p, 1);
    }

    /// the pinned circuit shape is (nIn, 6 output bits, gates): each of the three is refused when it moves
    function test_pin_circuitInputWidthAndOutputWidthChanged() public {
        address p = _fresh(edM);
        multi.setNIn(11, 48);
        vm.expectRevert(_err(ChipCall.PinMismatch.selector));
        vm.prank(p);
        brains.think(p, 0, ridOf(address(game), p), turnOf(address(game), p));
        multi.setNIn(11, 186);
        multi.setNOut(11, 5);
        vm.expectRevert(_err(ChipCall.PinMismatch.selector));
        vm.prank(p);
        brains.think(p, 0, ridOf(address(game), p), turnOf(address(game), p));
        multi.setNOut(11, 6);
        _think(p, 0);
    }

    function test_addSet_outputWidthMustBeSix() public {
        multi.add(14, ANS0, 186, 4149);
        multi.setNOut(14, 5);
        vm.expectRevert(_err(OutguardBrains.WrongCircuit.selector));
        _addRaw(brains, [uint256(11), 12, 14], [address(encM3L), address(encM3L), address(encM3L)], [EVAL_GAS, EVAL_GAS, EVAL_GAS]);
    }

    function test_gasFloor_badArguments() public {
        vm.expectRevert(_err(OutguardBrains.BadGuard.selector));
        brains.gasFloor(setM, 3);
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.NoSet.selector, uint16(0)));
        brains.gasFloor(0, 0);
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.NoSet.selector, uint16(2)));
        brains.gasFloor(2, 0);
    }

    function test_think_badGuardBeatsAuth() public {
        address p = _fresh(edM);
        vm.prank(address(0xBAD));
        vm.expectRevert(_err(OutguardBrains.BadGuard.selector));
        brains.think(p, 3, ridOf(address(game), p), turnOf(address(game), p));
        vm.prank(address(0xBAD));
        vm.expectRevert(_err(OutguardBrains.NotAuthorized.selector));
        brains.think(p, 2, ridOf(address(game), p), turnOf(address(game), p));
    }

    function test_editionSet_boundary() public {
        uint16 n = uint16(game.editionCount());
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.NoEdition.selector, n));
        game.editionSet(n);
        assertEq(game.editionSet(n - 1), setM);
    }

    // ------------------------------------------------------------------ malformed answers, every guard

    function _bad(MultiCPU.Mode m, uint8 forcedByte, bytes4 sel) internal {
        address p = _fresh(edM);
        for (uint8 i; i < 3; i++) {
            multi.setByte(11 + i, forcedByte);
            multi.setMode(m);
            vm.expectRevert(_err(sel));
            vm.prank(p);
            brains.think(p, i, ridOf(address(game), p), turnOf(address(game), p));
        }
        (uint8 mask,) = _fc(p);
        assertEq(mask, 0, "a refused answer leaves no forecast");
        multi.setMode(MultiCPU.Mode.GOOD);
        multi.setByte(11, ANS0);
        multi.setByte(12, ANS1);
        multi.setByte(13, ANS2);
        _think(p, 0);
    }

    function test_bad_cpuReverts() public {
        _bad(MultiCPU.Mode.REVERT, 0x18, ChipCall.ChipUnavailable.selector);
    }

    function test_bad_cpuBurnsAllGas() public {
        _bad(MultiCPU.Mode.BURN, 0x18, ChipCall.ChipUnavailable.selector);
    }

    function test_bad_twoBytes() public {
        _bad(MultiCPU.Mode.TWO_BYTES, 0x18, ChipCall.BadChipOutput.selector);
    }

    function test_bad_zeroBytes() public {
        _bad(MultiCPU.Mode.ZERO_BYTES, 0x18, ChipCall.BadChipOutput.selector);
    }

    function test_bad_emptyReturndata() public {
        _bad(MultiCPU.Mode.EMPTY, 0x18, ChipCall.BadChipOutput.selector);
    }

    function test_bad_trailingWord() public {
        _bad(MultiCPU.Mode.TRAILING, 0x18, ChipCall.BadChipOutput.selector);
    }

    function test_bad_length33() public {
        _bad(MultiCPU.Mode.LONG, 0x18, ChipCall.BadChipOutput.selector);
    }

    function test_bad_wrongOffset() public {
        _bad(MultiCPU.Mode.WRONG_OFFSET, 0x18, ChipCall.BadChipOutput.selector);
    }

    function test_bad_nonzeroPadding() public {
        _bad(MultiCPU.Mode.PAD_NONZERO, 0x18, ChipCall.BadChipOutput.selector);
    }

    function test_bad_highBit6() public {
        _bad(MultiCPU.Mode.GOOD, 0x58, ChipCall.BadChipOutput.selector);
    }

    function test_bad_highBit7() public {
        _bad(MultiCPU.Mode.GOOD, 0x98, ChipCall.BadChipOutput.selector);
    }

    /// opening room: R(1) illegal. top R, second S, conf 1
    function test_bad_illegalTop() public {
        _bad(MultiCPU.Mode.GOOD, 1 | (2 << 2) | (1 << 4), ChipCall.BadChipOutput.selector);
    }

    function test_bad_illegalSecond() public {
        _bad(MultiCPU.Mode.GOOD, 0 | (1 << 2) | (1 << 4), ChipCall.BadChipOutput.selector);
    }

    function test_bad_topEqualsSecond() public {
        _bad(MultiCPU.Mode.GOOD, 2 | (2 << 2) | (1 << 4), ChipCall.BadChipOutput.selector);
    }

    /// an encoder that returns a wrong-length input is an encoder bug: BadInput, never a chip call
    function test_bad_encoderInputLength() public {
        KnobEnc k = new KnobEnc();
        k.setCall(3, address(0), "");
        uint16 s = _addSet([uint256(11), 12, 13], [address(k), address(k), address(k)], EVAL_GAS);
        address p = _fresh(_addChipsEdition(s));
        vm.expectRevert(_err(OutguardBrains.BadInput.selector));
        vm.prank(p);
        brains.think(p, 0, ridOf(address(game), p), turnOf(address(game), p));
    }

    function test_bad_encoderSlotsNotDistinct() public {
        KnobEnc k = new KnobEnc();
        uint16 s = _addSet([uint256(11), 12, 13], [address(k), address(k), address(k)], EVAL_GAS);
        address p = _fresh(_addChipsEdition(s));
        uint256[3][3] memory dup = [[uint256(2), 2, 6], [uint256(0), 6, 6], [uint256(6), 2, 6]];
        for (uint256 i; i < 3; i++) {
            k.setSlots(dup[i][0], dup[i][1], dup[i][2]);
            vm.expectRevert(_err(OutguardBrains.BadSlots.selector));
            vm.prank(p);
            brains.think(p, 0, ridOf(address(game), p), turnOf(address(game), p));
        }
        k.setSlots(0, 2, 6);
        _think(p, 0); // distinct => ok
    }

    // ------------------------------------------------------------------ gas floor per guard

    /// gas the mock spends before its gas check, rounded up. Assumes a WARM mock (normal forge test, not --isolate).
    uint256 constant MOCK_ENTRY = 5000;

    function _probe(address p, uint8 g, uint256 callerGas) internal returns (bool ok, bytes memory ret) {
        uint256 id = vm.snapshotState();
        vm.prank(p);
        (ok, ret) = address(brains).call{gas: callerGas}(abi.encodeCall(OutguardBrains.think, (p, g, ridOf(address(game), p), turnOf(address(game), p))));
        vm.revertToState(id);
    }

    function _isInsufficient(bytes memory ret) internal pure returns (bool) {
        return ret.length == 68 && bytes4(ret) == ChipCall.InsufficientGas.selector;
    }

    /// smallest caller gas for which think does not stop with InsufficientGas
    function _boundary(address p, uint8 g, uint256 need) internal returns (uint256 lo, bytes memory retLo, uint256 hi) {
        lo = need - 1;
        bool ok;
        (ok, retLo) = _probe(p, g, lo);
        assertTrue(!ok && _isInsufficient(retLo), "lo must be insufficient");
        hi = need + 3_000_000;
        (ok,) = _probe(p, g, hi);
        assertTrue(ok, "hi must succeed");
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            bytes memory ret;
            (ok, ret) = _probe(p, g, mid);
            // "binary search for the smallest gas that gets past the floor" -> reads ok, ret -> branch
            // -> InsufficientGas at mid => the answer is > mid (lo = mid) ; anything else => the answer is <= mid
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
        uint16 s = _addRaw(brains, [uint256(11), 12, 13], [address(encM3L), address(encM3L), address(encM3L)], gs);
        brains.setSetOpen(s, true);
        address p = _fresh(_addChipsEdition(s));
        // the child must really receive evalGas (minus the mock's own dispatch)
        multi.setWantGas(evalGas - MOCK_ENTRY);
        uint256 need = brains.gasFloor(s, i);
        uint256 fwd = (evalGas * 64 + 62) / 63;
        uint256 settle = evalGas + SETTLE_RESERVE;
        assertEq(need, (fwd > settle ? fwd : settle) + 200, "need formula");
        (uint256 lo, bytes memory retLo, uint256 hi) = _boundary(p, i, need);
        (uint256 gotNeed, uint256 gotHave) = abi.decode(_tail(retLo), (uint256, uint256));
        assertEq(gotNeed, need, "reported need");
        assertEq(gotHave, need - 1, "reported have: one below the floor");
        assertEq(lo + 1, hi, "boundary found");
        (bool ok,) = _probe(p, i, hi);
        assertTrue(ok, "at the floor the call is made and the child had its gas");
        multi.setWantGas(0);
        console2.log("floor", need);
        console2.log("min tx gas (call{gas} into the proxy)", hi);
    }

    function _tail(bytes memory ret) internal pure returns (bytes memory out) {
        out = new bytes(ret.length - 4);
        for (uint256 k; k < out.length; k++) {
            out[k] = ret[k + 4];
        }
    }

    function test_gas_floorGuard0() public {
        _floorCase(0, EVAL_GAS);
    }

    function test_gas_floorGuard1() public {
        _floorCase(1, 8_000_000);
    }

    function test_gas_floorGuard2() public {
        _floorCase(2, 12_000_000);
    }

    /// reserve-bound (settle > forward) and forward-bound (forward > settle) both exact
    function test_gas_floorValues() public {
        assertEq(brains.gasFloor(setM, 0), 11_200_200);
        OutguardBrains b2 = new OutguardBrains(address(multi), address(beacon), 100_000);
        OutguardBrains p2 = OutguardBrains(
            address(
                new ERC1967Proxy(
                    address(b2), abi.encodeCall(OutguardBrains.initialize, (address(this), address(game), address(engine)))
                )
            )
        );
        uint16 s = _addRaw(p2, [uint256(11), 12, 13], [address(encM3L), address(encM3L), address(encM3L)], [EVAL_GAS, EVAL_GAS, EVAL_GAS]);
        assertEq(p2.gasFloor(s, 1), 10_666_867);
    }

    // ------------------------------------------------------------------ addSet / constructor / registry

    function test_addSet_encoderWidthMismatch() public {
        KnobEnc k = new KnobEnc();
        k.set(48, keccak256("a"), keccak256("b"), keccak256("c"));
        vm.expectRevert(_err(OutguardBrains.WrongCircuit.selector));
        _addRaw(brains, [uint256(11), 12, 13], [address(encM3L), address(k), address(encM3L)], [EVAL_GAS, EVAL_GAS, EVAL_GAS]);
    }

    function test_addSet_chipWidthMismatch() public {
        multi.add(14, ANS0, 48, 91);
        vm.expectRevert(_err(OutguardBrains.WrongCircuit.selector));
        _addRaw(brains, [uint256(11), 12, 14], [address(encM3L), address(encM3L), address(encM3L)], [EVAL_GAS, EVAL_GAS, EVAL_GAS]);
    }

    function test_addSet_encoderNoCode() public {
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.NoCode.selector, address(0xE0A)));
        _addRaw(brains, [uint256(11), 12, 13], [address(encM3L), address(encM3L), address(0xE0A)], [EVAL_GAS, EVAL_GAS, EVAL_GAS]);
    }

    /// the expected netlist hash is checked per guard and stored
    function test_addSet_netlistMismatch_perGuard() public {
        uint256[3] memory ids = [uint256(11), 12, 13];
        address[3] memory es = [address(encM3L), address(encM3L), address(encM3L)];
        uint256[3] memory gs = [EVAL_GAS, EVAL_GAS, EVAL_GAS];
        bytes32[3] memory h = _nls(ids);
        for (uint8 g; g < 3; g++) {
            bytes32[3] memory bad = _nls(ids); // a copy (memory arrays alias)
            bad[g] = keccak256("another circuit");
            vm.expectRevert(abi.encodeWithSelector(OutguardBrains.NetlistMismatch.selector, g, bad[g], h[g]));
            brains.addSet(ids, es, gs, bad);
        }
        uint16 s = brains.addSet(ids, es, gs, h);
        (, OutguardBrains.GuardCfg[3] memory c) = brains.getSet(s);
        assertEq(c[0].netlistHash, _nl(11));
        assertEq(c[1].netlistHash, _nl(12));
        assertEq(c[2].netlistHash, _nl(13));
        assertTrue(c[0].netlistHash != c[1].netlistHash, "the hashes tell the chips apart");
    }

    function test_addSet_zeroIds() public {
        KnobEnc k = new KnobEnc();
        bytes32 z;
        bytes32 a = keccak256("a");
        uint256[3] memory ids = [uint256(11), 12, 13];
        address[3] memory es = [address(k), address(k), address(k)];
        uint256[3] memory gs = [EVAL_GAS, EVAL_GAS, EVAL_GAS];
        k.set(186, z, a, a);
        vm.expectRevert(_err(OutguardBrains.BadSchema.selector));
        _addRaw(brains, ids, es, gs);
        k.set(186, a, z, a);
        vm.expectRevert(_err(OutguardBrains.BadLayout.selector));
        _addRaw(brains, ids, es, gs);
        k.set(186, a, a, z);
        vm.expectRevert(_err(OutguardBrains.BadPolicy.selector));
        _addRaw(brains, ids, es, gs);
        k.set(186, a, a, a);
        _addRaw(brains, ids, es, gs); // all three ids set => ok
    }

    function test_addSet_ownerOnly_closedUntilOpened_idsStartAtOne() public {
        assertEq(setM, 1, "first set id is 1 (0 = house)");
        assertEq(brains.setCount(), 2);
        uint256[3] memory ids = [uint256(11), 12, 13];
        address[3] memory es = [address(encM3L), address(encM3L), address(encM3L)];
        uint256[3] memory gs = [EVAL_GAS, EVAL_GAS, EVAL_GAS];
        vm.prank(address(0xBAD));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBAD)));
        _addRaw(brains, ids, es, gs);
        uint16 s = _addRaw(brains, ids, es, gs);
        assertFalse(brains.isSetOpen(s), "added CLOSED");
        vm.prank(address(0xBAD));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBAD)));
        brains.setSetOpen(s, true);
        brains.setSetOpen(s, true);
        assertTrue(brains.isSetOpen(s));
        assertFalse(brains.isSetOpen(0), "set 0 is never open");
        assertFalse(brains.isSetOpen(99), "unknown set is not open");
    }

    function test_setSetOpen_unknownOrReservedReverts() public {
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.NoSet.selector, uint16(0)));
        brains.setSetOpen(0, true);
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.NoSet.selector, uint16(2)));
        brains.setSetOpen(2, true);
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.NoSet.selector, uint16(0)));
        brains.getSet(0);
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.NoSet.selector, uint16(2)));
        brains.getSet(2);
    }

    /// bounds of the uint16 id space: the sets array length is stored at BRAINS_BASE + 2
    function test_addSet_tooManySets_boundary() public {
        uint256[3] memory ids = [uint256(11), 12, 13];
        address[3] memory es = [address(encM3L), address(encM3L), address(encM3L)];
        uint256[3] memory gs = [EVAL_GAS, EVAL_GAS, EVAL_GAS];
        vm.store(address(brains), bytes32(BRAINS_BASE + 2), bytes32(uint256(65535)));
        assertEq(_addRaw(brains, ids, es, gs), 65535, "id 65535 is the last one");
        vm.expectRevert(_err(OutguardBrains.TooManySets.selector));
        _addRaw(brains, ids, es, gs);
    }

    function test_ctor_noCode() public {
        MockBeacon b2 = new MockBeacon(address(0xBAD));
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.NoCode.selector, address(0xBAD)));
        new OutguardBrains(address(multi), address(b2), SETTLE_RESERVE);
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.NoCode.selector, address(0xBEEF)));
        new OutguardBrains(address(multi), address(0xBEEF), SETTLE_RESERVE);
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.NoCode.selector, address(0xC0DE)));
        new OutguardBrains(address(0xC0DE), address(beacon), SETTLE_RESERVE);
    }

    function test_pins_areImplementationImmutables() public view {
        OutguardBrains impl = OutguardBrains(brainsImpl);
        assertEq(impl.PROC(), address(multi));
        assertEq(impl.PROC_CODEHASH(), address(multi).codehash);
        assertEq(impl.BEACON(), address(beacon));
        assertEq(impl.IMPL(), IMPL);
        assertEq(impl.IMPL_CODEHASH(), IMPL.codehash);
        assertEq(impl.SETTLE_RESERVE(), SETTLE_RESERVE);
        assertEq(brains.PROC(), address(multi), "readable through the proxy too");
    }

    function test_layoutSlotIsErc7201() public pure {
        bytes32 slot = keccak256(abi.encode(uint256(keccak256("outguardx.brains.v1")) - 1)) & ~bytes32(uint256(0xff));
        assertEq(uint256(slot), BRAINS_BASE);
    }

    // ------------------------------------------------------------------ Kernel wiring

    function test_startRun_chipsEditionNeedsOpenSet() public {
        brains.setSetOpen(setM, false);
        vm.prank(address(0xA1));
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.SetNotOpen.selector, setM));
        game.startRun(address(0), 0, edM, prevRun(address(game)));
        brains.setSetOpen(setM, true);
        vm.prank(address(0xA1));
        game.startRun(address(0), 0, edM, prevRun(address(game)));
    }

    function test_setBrains_mustBeBoundToThisKernelAndEngine() public {
        // an EOA, and a Brains made for another kernel / engine
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.BadBrains.selector, address(0x1234)));
        game.setBrains(address(0x1234));
        OutguardBrains other = OutguardBrains(
            address(
                new ERC1967Proxy(
                    brainsImpl,
                    abi.encodeCall(OutguardBrains.initialize, (address(this), address(0xAAA), address(engine)))
                )
            )
        );
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.BadBrains.selector, address(other)));
        game.setBrains(address(other));
        OutguardBrains other2 = OutguardBrains(
            address(
                new ERC1967Proxy(
                    brainsImpl,
                    abi.encodeCall(OutguardBrains.initialize, (address(this), address(game), address(0xBBB)))
                )
            )
        );
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.BadBrains.selector, address(other2)));
        game.setBrains(address(other2));
    }

    /// setBrains is ONE-TIME: the second wiring reverts BrainsAlreadySet, open, closed or drained
    function test_setBrains_oneTime_neverRewired() public {
        assertEq(game.brains(), address(brains));
        OutguardBrains second = OutguardBrains(
            address(
                new ERC1967Proxy(
                    brainsImpl,
                    abi.encodeCall(OutguardBrains.initialize, (address(this), address(game), address(engine)))
                )
            )
        );
        vm.expectRevert(_err(OutguardKernel.BrainsAlreadySet.selector));
        game.setBrains(address(second));
        game.setOpen(false);
        vm.roll(vm.getBlockNumber() + 401);
        assertTrue(game.drained());
        vm.expectRevert(_err(OutguardKernel.BrainsAlreadySet.selector));
        game.setBrains(address(second));
        assertEq(game.brains(), address(brains), "unchanged");
        vm.prank(address(0xBAD));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBAD)));
        game.setBrains(address(brains));
    }

    function test_kernel_isAuthorized_andEditionSet() public {
        address p = address(0xA77);
        address key = address(0x5E55);
        vm.prank(p);
        game.startRun(key, uint40(block.number + 10), edM, prevRun(address(game)));
        assertTrue(game.isAuthorized(p, p), "player");
        assertTrue(game.isAuthorized(p, key), "live key");
        assertFalse(game.isAuthorized(p, address(0xBAD)), "stranger");
        vm.roll(block.number + 10);
        assertTrue(game.isAuthorized(p, key), "key live through its expiry block");
        vm.roll(block.number + 1);
        assertFalse(game.isAuthorized(p, key), "key expired");
        vm.roll(block.number - 1);
        // a key of an old run is dead: end the run (forfeit) and start a new one without a key
        _commit(p, 0);
        vm.roll(block.number + 201);
        game.forfeit(p, ridOf(address(game), p));
        vm.prank(p);
        game.startRun(address(0), 0, edM, prevRun(address(game)));
        assertFalse(game.isAuthorized(p, key), "key of the old run");
        assertEq(game.editionSet(edM), setM);
        assertEq(game.editionSet(0), 0);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.NoEdition.selector, uint16(77)));
        game.editionSet(77);
    }

    /// a key that has NOT expired is still dead once its run is over (bound to the old runId)
    function test_kernel_isAuthorized_unexpiredKeyOfAnOldRunIsDead() public {
        address p = address(0xA78);
        address key = address(0x5E56);
        vm.prank(p);
        game.startRun(key, uint40(block.number + 1000), edM, prevRun(address(game)));
        assertTrue(game.isAuthorized(p, key));
        _commit(p, 0);
        vm.roll(vm.getBlockNumber() + 201);
        game.forfeit(p, ridOf(address(game), p));
        vm.prank(p);
        game.startRun(address(0), 0, edM, prevRun(address(game)));
        assertFalse(game.isAuthorized(p, key), "unexpired key, old run: dead");
        vm.prank(key);
        vm.expectRevert(_err(OutguardBrains.NotAuthorized.selector));
        brains.think(p, 0, ridOf(address(game), p), turnOf(address(game), p));
    }

    // ------------------------------------------------------------------ think rules

    function test_think_authRules() public {
        address p = address(0xA55);
        address key = address(0x5E55);
        vm.prank(p);
        game.startRun(key, uint40(block.number + 5), edM, prevRun(address(game)));
        vm.prank(address(0xBAD));
        vm.expectRevert(_err(OutguardBrains.NotAuthorized.selector));
        brains.think(p, 0, ridOf(address(game), p), turnOf(address(game), p));
        vm.prank(key);
        brains.think(p, 0, ridOf(address(game), p), turnOf(address(game), p)); // a live key may think
        vm.roll(block.number + 6);
        vm.prank(key);
        vm.expectRevert(_err(OutguardBrains.NotAuthorized.selector));
        brains.think(p, 1, ridOf(address(game), p), turnOf(address(game), p));
    }

    function test_think_noActiveRun_houseRun_badGuard_ended() public {
        address nobody = address(0xA66);
        vm.prank(nobody);
        vm.expectRevert(_err(OutguardBrains.NoActiveRun.selector));
        brains.think(nobody, 0, ridOf(address(game), nobody), turnOf(address(game), nobody));

        address h = _fresh(0); // house edition: no chips
        vm.expectRevert(_err(OutguardBrains.NotChipsRun.selector));
        vm.prank(h);
        brains.think(h, 0, ridOf(address(game), h), turnOf(address(game), h));

        address p = _fresh(edM);
        vm.expectRevert(_err(OutguardBrains.BadGuard.selector));
        vm.prank(p);
        brains.think(p, 3, ridOf(address(game), p), turnOf(address(game), p));
        _think(p, 2); // guard 2 is fine

        // a run that ended (forfeit) is not ACTIVE
        _commit(p, 0);
        vm.roll(block.number + 201);
        game.forfeit(p, ridOf(address(game), p));
        vm.expectRevert(_err(OutguardBrains.NoActiveRun.selector));
        vm.prank(p);
        brains.think(p, 0, ridOf(address(game), p), turnOf(address(game), p));
    }

    function test_think_onlyOncePerGuard_beforeAndAfterCommit() public {
        address p = _fresh(edM);
        _think(p, 1);
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.AlreadyThought.selector, uint8(1)));
        vm.prank(p);
        brains.think(p, 1, ridOf(address(game), p), turnOf(address(game), p));
        _commit(p, 0);
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.AlreadyThought.selector, uint8(1)));
        vm.prank(p);
        brains.think(p, 1, ridOf(address(game), p), turnOf(address(game), p));
        _think(p, 0); // thinking after the commit is allowed
        (uint8 mask,) = _fc(p);
        assertEq(mask, 3);
    }

    function test_think_failedThinkKeepsEverythingAndRetrySucceeds() public {
        address p = _fresh(edM);
        _think(p, 0);
        multi.setMode(MultiCPU.Mode.REVERT);
        vm.expectRevert(_err(ChipCall.ChipUnavailable.selector));
        vm.prank(p);
        brains.think(p, 1, ridOf(address(game), p), turnOf(address(game), p));
        (uint8 mask, IOutguardEngine.Forecasts memory f) = _fc(p);
        assertEq(mask, 1, "guard 0 kept, guard 1 not written");
        assertEq(_byteOf(f, 0), ANS0);
        multi.setMode(MultiCPU.Mode.GOOD);
        _think(p, 1);
        (mask,) = _fc(p);
        assertEq(mask, 3);
    }

    function test_forecasts_emptyForHouseAndNeverBegun() public {
        (uint8 m0,) = brains.forecasts(address(0xDEAD));
        assertEq(m0, 0);
        address h = _fresh(0);
        (uint8 m1,) = brains.forecasts(h);
        assertEq(m1, 0);
    }

    // ------------------------------------------------------------------ cache binding (runId, turn, set, revision)

    function _playTurn(address p) internal {
        _thinkAll(p);
        uint8 mv = _firstLegal(p);
        _commit(p, mv);
        _reveal(p, mv);
    }

    function test_cache_nextTurnIsEmpty_andNewRunSameTurnIsEmpty() public {
        address p = _fresh(edM);
        _playTurn(p);
        (uint8 mask,) = _fc(p);
        assertEq(mask, 0, "the turn moved on: the cache is empty");
        _think(p, 0);
        (mask,) = _fc(p);
        assertEq(mask, 1);
        // forfeit, new run on the SAME turn number 1: the old forecast must not come back
        uint8 mv = _firstLegal(p);
        _commit(p, mv);
        vm.roll(block.number + 201);
        game.forfeit(p, ridOf(address(game), p));
        _startOn(p, edM);
        (mask,) = _fc(p);
        assertEq(mask, 0, "new run: empty");
    }

    /// a rescue rewrites room / guard 2 inside the SAME turn: the revision (not the turn) is what invalidates the cache
    function test_cache_revisionChangeInvalidatesWithinTheSameTurn() public {
        address p = _fresh(edM);
        _thinkAll(p);
        (uint8 mask,) = _fc(p);
        assertEq(mask, 7);
        uint32 rev = engine.snapshot(p).revision;
        uint8 turn = engine.snapshot(p).s.turn;
        vm.startPrank(address(game)); // the Kernel is the only writer
        engine.end(p);
        engine.resume(p);
        vm.stopPrank();
        assertEq(engine.snapshot(p).s.turn, turn, "same turn");
        assertEq(engine.snapshot(p).revision, rev + 2, "revision moved");
        (mask,) = _fc(p);
        assertEq(mask, 0, "stale by revision");
        _commit(p, 0);
        vm.roll(vm.getBlockNumber() + 2);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.ForecastsMissing.selector, uint8(0)));
        vm.prank(p);
        game.reveal(p, 0, SALT);
        _think(p, 0); // thinking again works and is bound to the new revision
        (mask,) = _fc(p);
        assertEq(mask, 1);
    }

    function test_reveal_missingSlotsExactMask() public {
        uint8[3] memory masks = [uint8(5), 6, 3]; // thought: {0,2}, {1,2}, {0,1}
        for (uint256 i; i < 3; i++) {
            address p = _fresh(edM);
            for (uint8 g; g < 3; g++) {
                if ((masks[i] >> g) & 1 == 1) _think(p, g);
            }
            _commit(p, 0);
            vm.roll(vm.getBlockNumber() + 2);
            vm.expectRevert(abi.encodeWithSelector(OutguardKernel.ForecastsMissing.selector, masks[i]));
            vm.prank(p);
            game.reveal(p, 0, SALT);
            // the commit is kept: finish thinking and reveal
            for (uint8 g; g < 3; g++) {
                if ((masks[i] >> g) & 1 == 0) _think(p, g);
            }
            vm.prank(p);
            game.reveal(p, 0, SALT);
            assertEq(game.getRun(p).turn, 1, "turn resolved");
        }
    }

    /// learn spends the cache: the raw cache slot is empty after a reveal (storage hygiene, also a refund)
    function test_learn_clearsTheRawCacheSlot() public {
        address p = _fresh(edM);
        _thinkAll(p);
        bytes32 slot = keccak256(abi.encode(p, BRAINS_BASE + 4));
        assertTrue(uint256(vm.load(address(brains), slot)) != 0, "cache written by think");
        _commit(p, 0);
        _reveal(p, 0);
        assertEq(uint256(vm.load(address(brains), slot)), 0, "cache spent by learn");
    }

    function test_forfeit_staleCache() public {
        address p = _fresh(edM);
        _thinkAll(p);
        _commit(p, 0);
        vm.roll(block.number + 201);
        game.forfeit(p, ridOf(address(game), p));
        (uint8 mask,) = _fc(p);
        assertEq(mask, 0, "forfeit bumps the revision");
    }

    // ------------------------------------------------------------------ learn: Engine only

    function test_learn_onlyEngine_andOnlyChipsEditions() public {
        address p = _fresh(edM);
        IOutguardEngine.Snapshot memory sn = engine.snapshot(p);
        vm.expectRevert(_err(OutguardBrains.NotEngine.selector));
        brains.learn(p, sn, 0);
        vm.prank(address(game));
        vm.expectRevert(_err(OutguardBrains.NotEngine.selector));
        brains.learn(p, sn, 0);
        vm.prank(address(0xBAD));
        vm.expectRevert(_err(OutguardBrains.NotEngine.selector));
        brains.learn(p, sn, 0);
        // the Engine itself: a house edition snapshot has no guards to teach
        sn.editionId = 0;
        vm.prank(address(engine));
        vm.expectRevert(_err(OutguardBrains.NotChipsRun.selector));
        brains.learn(p, sn, 0);
    }

    /// the set an edition names must exist: the Kernel never reports an unknown set, so mock its answer (the Engine's call)
    function test_learn_setMustExist_boundary() public {
        address p = _fresh(edM);
        IOutguardEngine.Snapshot memory sn = engine.snapshot(p);
        uint256 n = brains.setCount(); // sets 0..n-1 exist
        vm.mockCall(address(game), abi.encodeWithSignature("editionSet(uint16)", sn.editionId), abi.encode(uint16(n)));
        vm.prank(address(engine));
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.NoSet.selector, uint16(n)));
        brains.learn(p, sn, 0);
        vm.mockCall(address(game), abi.encodeWithSignature("editionSet(uint16)", sn.editionId), abi.encode(uint16(n - 1)));
        vm.prank(address(engine));
        brains.learn(p, sn, 0); // the last existing set is fine
    }

    // ------------------------------------------------------------------ reentrancy

    function _knobSet() internal returns (KnobEnc k, address p) {
        k = new KnobEnc();
        uint16 s = _addSet([uint256(11), 12, 13], [address(k), address(k), address(k)], EVAL_GAS);
        p = _fresh(_addChipsEdition(s));
    }

    /// reveal -> Engine.step -> Brains.learn -> encoder.learn -> Kernel.forfeit: the Kernel lock refuses
    function test_reenter_kernelFromLearn() public {
        (KnobEnc k, address p) = _knobSet();
        _thinkAll(p);
        _commit(p, 0);
        k.setCall(2, address(game), abi.encodeCall(OutguardKernel.forfeit, (p, ridOf(address(game), p))));
        vm.roll(vm.getBlockNumber() + 2);
        vm.expectRevert(_err(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector));
        vm.prank(p);
        game.reveal(p, 0, SALT);
        // the same encoder without the callback reveals fine
        k.setCall(0, address(0), "");
        vm.prank(p);
        game.reveal(p, 0, SALT);
    }

    function test_reenter_kernelStartRunFromLearn() public {
        (KnobEnc k, address p) = _knobSet();
        _thinkAll(p);
        _commit(p, 0);
        k.setCall(2, address(game), abi.encodeWithSignature("startRun(address,uint40,uint16,uint32)", address(0), uint40(0), uint16(0), uint32(0)));
        vm.roll(vm.getBlockNumber() + 2);
        vm.expectRevert(_err(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector));
        vm.prank(p);
        game.reveal(p, 0, SALT);
    }

    /// every Kernel lifecycle writer is behind the ONE lock: a callback from learn into each of them is refused
    function test_reenter_everyKernelWriterFromLearn() public {
        for (uint256 i; i < 6; i++) {
            (KnobEnc k, address p) = _knobSet();
            _thinkAll(p);
            _commit(p, 0);
            bytes memory payload;
            if (i == 0) payload = abi.encodeWithSignature("startRun(address,uint40,uint16,uint32)", address(0), uint40(0), uint16(0), uint32(0));
            else if (i == 1) payload = abi.encodeCall(OutguardKernel.commit, (p, bytes32(uint256(1)), ridOf(address(game), p), turnOf(address(game), p)));
            else if (i == 2) payload = abi.encodeCall(OutguardKernel.reveal, (p, 0, SALT));
            else if (i == 3) payload = abi.encodeCall(OutguardKernel.forfeit, (p, ridOf(address(game), p)));
            else if (i == 4) payload = abi.encodeCall(OutguardKernel.acceptRescue, (p));
            else payload = abi.encodeCall(OutguardKernel.declineRescue, (p, ridOf(address(game), p), untilOf(address(game), p)));
            k.setCall(2, address(game), payload);
            vm.roll(vm.getBlockNumber() + 2);
            vm.expectRevert(_err(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector));
            vm.prank(p);
            game.reveal(p, 0, SALT);
        }
    }

    /// Brains.learn -> encoder.learn -> Brains.learn: the Brains lock refuses
    function test_reenter_brainsFromLearn() public {
        (KnobEnc k, address p) = _knobSet();
        _thinkAll(p);
        _commit(p, 0);
        IOutguardEngine.Snapshot memory sn = engine.snapshot(p);
        k.setCall(2, address(brains), abi.encodeCall(OutguardBrains.learn, (p, sn, 0)));
        vm.roll(vm.getBlockNumber() + 2);
        vm.expectRevert(_err(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector));
        vm.prank(p);
        game.reveal(p, 0, SALT);
    }

    /// Brains.think -> encoder.encode -> Brains.think: the Brains lock refuses
    function test_reenter_brainsFromThink() public {
        (KnobEnc k, address p) = _knobSet();
        k.setCall(1, address(brains), abi.encodeCall(OutguardBrains.think, (p, 1, ridOf(address(game), p), turnOf(address(game), p))));
        vm.expectRevert(_err(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector));
        vm.prank(p);
        brains.think(p, 0, ridOf(address(game), p), turnOf(address(game), p));
        k.setCall(0, address(0), "");
        _think(p, 0);
    }

    /// Brains.think -> encoder.encode -> Kernel.reveal -> Engine.step -> Brains.learn: the Brains lock refuses
    function test_reenter_kernelRevealFromThink() public {
        (KnobEnc k, address p) = _knobSet();
        k.setCall(1, address(game), abi.encodeCall(OutguardKernel.reveal, (p, 0, SALT)));
        bytes32 before = _stateHash(p);
        // the callback runs in a STATICCALL: the Kernel lock's tstore is a state write and halts the frame with EMPTY
        // revert data (no error exists to name); the Brains does not touch it, so the revert data is exactly empty
        vm.expectRevert(bytes(""));
        vm.prank(p);
        brains.think(p, 0, ridOf(address(game), p), turnOf(address(game), p));
        assertEq(_stateHash(p), before, "Kernel / Engine / Brains state unchanged");
        k.setCall(0, address(0), "");
        _think(p, 0);
    }

    /// everything a callback could corrupt, as one hash: run, engine snapshot, commit, cache slot, a notebook word
    function _stateHash(address p) internal view returns (bytes32) {
        IRescueRun.Run memory r = game.getRun(p);
        (bytes32 ch, uint40 cb) = game.getCommit(p);
        bytes32 slot = keccak256(abi.encode(p, BRAINS_BASE + 4));
        return keccak256(
            abi.encode(
                r, engine.snapshot(p), ch, cb, vm.load(address(brains), slot), brains.personalWord(p, keccak256("Knob.personal.v1"), 1)
            )
        );
    }

    /// a malicious PROCESSOR (pinned at construction) calls back into the Kernel and the Brains during eval. Each answer
    /// byte says what the callback saw, so the lock error is read by name, not guessed.
    function test_reenter_maliciousProcessor() public {
        MalProc mp = new MalProc();
        OutguardBrains impl2 = new OutguardBrains(address(mp), address(beacon), SETTLE_RESERVE);
        // a second stack: Kernel + Engine + Brains on the malicious processor
        OutguardKernel g0 = game;
        OutguardBrains b0 = brains;
        _deployStack(address(this));
        brains = OutguardBrains(
            address(
                new ERC1967Proxy(
                    address(impl2), abi.encodeCall(OutguardBrains.initialize, (address(this), address(game), address(engine)))
                )
            )
        );
        game.setBrains(address(brains));
        uint16 s = _addSet([uint256(11), 12, 13], [address(encM3L), address(encM3L), address(encM3L)], EVAL_GAS);
        address p = _fresh(_addChipsEdition(s));
        bytes32 before = _stateHash(p);

        // (1) eval -> Brains.think: the Brains lock is held -> ReentrancyGuardReentrantCall seen by the callback
        mp.arm(address(brains), abi.encodeCall(OutguardBrains.think, (p, 1, ridOf(address(game), p), turnOf(address(game), p))));
        _think(p, 0);
        (, IOutguardEngine.Forecasts memory f) = _fc(p);
        assertEq(_byteOf(f, 0), uint8(0 | (2 << 2) | (1 << 4)), "callback hit the named lock error");
        // (2) eval -> Kernel.reveal: a state write in the static frame -> empty revert
        mp.arm(address(game), abi.encodeCall(OutguardKernel.reveal, (p, 0, SALT)));
        _think(p, 1);
        (, f) = _fc(p);
        assertEq(_byteOf(f, 1), uint8(2 | (3 << 2) | (2 << 4)), "Kernel callback refused (empty revert)");
        // (3) eval -> Brains.learn: the lock modifier runs before the Engine check -> the same named lock error
        IOutguardEngine.Snapshot memory sn = engine.snapshot(p);
        mp.arm(address(brains), abi.encodeCall(OutguardBrains.learn, (p, sn, 0)));
        _think(p, 2);
        (, f) = _fc(p);
        assertEq(_byteOf(f, 2), uint8(0 | (2 << 2) | (1 << 4)), "learn callback refused on the lock");
        // only the cache changed (three thinks), nothing else: run, snapshot, commit and notebooks are as before
        assertEq(uint256(game.getRun(p).turn), 0);
        assertEq(abi.encode(engine.snapshot(p)), abi.encode(sn), "world unchanged");
        assertTrue(_stateHash(p) != before, "the cache did change (the hash can tell)");
        game = g0;
        brains = b0;
    }

    /// the lock IS held when the callback comes from Brains.learn: named error (Kernel and Brains), state unchanged
    function test_reenter_lockHeldNamedError_stateUnchanged() public {
        (KnobEnc k, address p) = _knobSet();
        _thinkAll(p);
        _commit(p, 0);
        bytes32 before = _stateHash(p);
        IOutguardEngine.Snapshot memory sn = engine.snapshot(p);
        k.setCall(2, address(brains), abi.encodeCall(OutguardBrains.learn, (p, sn, 0)));
        vm.roll(vm.getBlockNumber() + 2);
        vm.expectRevert(_err(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector));
        vm.prank(p);
        game.reveal(p, 0, SALT);
        assertEq(_stateHash(p), before, "state unchanged");
    }

    // ------------------------------------------------------------------ learn rollback

    /// the set has two layouts: guard 0 (and 1) on layout 1 learn, guard 2 on layout 2 reverts in its learn. The whole
    /// reveal reverts and nothing is left half-learned
    function test_learn_secondLayoutReverts_wholeRevealRollsBack() public {
        KnobEnc k1 = new KnobEnc();
        KnobEnc k2 = new KnobEnc();
        k2.set(186, keccak256("Knob.input.v1"), keccak256("Knob.personal.v2"), keccak256("Knob.learn.v1"));
        uint16 s = _addSet([uint256(11), 12, 13], [address(k1), address(k1), address(k2)], EVAL_GAS);
        address p = _fresh(_addChipsEdition(s));
        _thinkAll(p);
        _commit(p, 0);
        bytes32 lay = keccak256("Knob.personal.v1");
        bytes32 lay2 = keccak256("Knob.personal.v2");
        k1.setCall(5, address(0), ""); // layout 1: +1 on every word
        k2.setCall(4, address(0), ""); // layout 2: its learn reverts
        bytes32 before = _stateHash(p);
        bytes32 slot = keccak256(abi.encode(p, BRAINS_BASE + 4));
        uint256 cacheBefore = uint256(vm.load(address(brains), slot));
        (bytes32 ch0, uint40 cb0) = game.getCommit(p);
        assertTrue(cacheBefore != 0 && ch0 != 0);
        vm.roll(vm.getBlockNumber() + 2);
        vm.expectRevert(bytes("knob: learn reverts"));
        vm.prank(p);
        game.reveal(p, 0, SALT);
        assertEq(_stateHash(p), before, "run, world, commit, cache, notebooks unchanged");
        assertEq(uint256(vm.load(address(brains), slot)), cacheBefore, "cache unchanged");
        (bytes32 ch1, uint40 cb1) = game.getCommit(p);
        assertEq(ch1, ch0);
        assertEq(cb1, cb0);
        for (uint256 w; w < 3; w++) {
            assertEq(brains.personalWord(p, lay, w), 0, "no notebook word written (layout 1)");
            assertEq(brains.personalWord(p, lay2, w), 0, "no notebook word written (layout 2)");
        }
        // with the defect gone the same reveal works, and layout 1 DID learn then (the mode is discriminating)
        k2.setCall(5, address(0), "");
        vm.prank(p);
        game.reveal(p, 0, SALT);
        assertEq(brains.personalWord(p, lay, 0), 1, "layout 1 learned once");
        assertEq(brains.personalWord(p, lay2, 0), 1, "layout 2 learned once");
    }

    // ------------------------------------------------------------------ UUPS

    function test_uups_implCannotBeInitialised_proxyCannotRerun() public {
        vm.expectRevert(_err(Initializable.InvalidInitialization.selector));
        OutguardBrains(brainsImpl).initialize(address(this), address(game), address(engine));
        vm.expectRevert(_err(Initializable.InvalidInitialization.selector));
        brains.initialize(address(0xBAD), address(game), address(engine));
    }

    function test_uups_initializeZeroAddress() public {
        vm.expectRevert(_err(OutguardBrains.ZeroAddress.selector));
        new ERC1967Proxy(brainsImpl, abi.encodeCall(OutguardBrains.initialize, (address(this), address(0), address(engine))));
        vm.expectRevert(_err(OutguardBrains.ZeroAddress.selector));
        new ERC1967Proxy(brainsImpl, abi.encodeCall(OutguardBrains.initialize, (address(this), address(game), address(0))));
    }

    function test_uups_upgradeNeedsOwnerAndDrained_andKeepsNotebooksAndCache() public {
        address p = _fresh(edM);
        _playTurn(p); // learns: notebooks written
        _think(p, 1); // a cached forecast for turn 1
        uint256[3] memory sl;
        {
            // a pre-move snapshot of turn 0 is gone; use the slots of the opening state, as learn did
            R.State memory st0;
            st0.hist = 15;
            sl = B.slots(st0);
        }
        bytes32 lay = keccak256("BrainM3L.personal.v1");
        uint256[3] memory w0;
        for (uint256 k; k < 3; k++) {
            w0[k] = brains.personalWord(p, lay, sl[k]);
        }
        assertTrue(w0[0] != 0 || w0[1] != 0 || w0[2] != 0, "the guard learned something");
        (uint8 maskBefore, IOutguardEngine.Forecasts memory fBefore) = _fc(p);
        assertEq(maskBefore, 2);

        address v2 = address(new BrainsV2(address(multi), address(beacon), SETTLE_RESERVE));
        // not the owner
        vm.prank(address(0xBAD));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBAD)));
        brains.upgradeToAndCall(v2, "");
        // the owner, game still open
        vm.expectRevert(_err(OutguardBrains.NotDrained.selector));
        brains.upgradeToAndCall(v2, "");
        // closed, but at the last blocked block
        game.setOpen(false);
        uint256 closedAt = game.closedAt();
        vm.roll(closedAt + 400);
        vm.expectRevert(_err(OutguardBrains.NotDrained.selector));
        brains.upgradeToAndCall(v2, "");
        vm.roll(closedAt + 401);
        brains.upgradeToAndCall(v2, "");
        assertEq(BrainsV2(address(brains)).version(), 2, "new logic");
        // state survived the upgrade
        for (uint256 k; k < 3; k++) {
            assertEq(brains.personalWord(p, lay, sl[k]), w0[k], "notebook word survived");
        }
        (uint8 maskAfter, IOutguardEngine.Forecasts memory fAfter) = _fc(p);
        assertEq(maskAfter, maskBefore, "cache survived");
        assertEq(_byteOf(fAfter, 1), _byteOf(fBefore, 1), "cached forecast survived");
        // and the upgraded Brains still thinks and learns: reopen, finish the turn, the notebooks move on
        uint256[7] memory pre;
        for (uint256 k; k < 7; k++) {
            pre[k] = brains.personalWord(p, lay, k);
        }
        game.setOpen(true);
        _think(p, 0);
        _think(p, 2);
        uint8 mv = _firstLegal(p);
        _commit(p, mv);
        _reveal(p, mv);
        uint256 changed;
        for (uint256 k; k < 7; k++) {
            if (brains.personalWord(p, lay, k) != pre[k]) changed++;
        }
        assertGt(changed, 0, "learning continued after the upgrade");
    }

    // ------------------------------------------------------------------ processor change (Codex round 5)

    /// A processor-changing upgrade (same chip ids and shape, other netlists) retires every set registered under the old
    /// processor: think and learn name SetPinsChanged(setId). A set registered under the new implementation works.
    function test_processorChange_oldSetRetired_newSetWorks() public {
        address p = _fresh(edM);
        _think(p, 1); // works under the old processor
        MultiCPUOther cpu2 = new MultiCPUOther();
        cpu2.add(11, ANS0, 186, 4149);
        cpu2.add(12, ANS1, 186, 4150);
        cpu2.add(13, ANS2, 186, 4151);
        BrainsV2 v2 = new BrainsV2(address(cpu2), address(beacon), SETTLE_RESERVE);
        game.setOpen(false);
        vm.roll(game.closedAt() + 401);
        brains.upgradeToAndCall(address(v2), "");
        game.setOpen(true);
        assertEq(brains.PROC(), address(cpu2), "the proxy now runs the new processor");
        // every guard of the old set is retired, in think ...
        for (uint8 g; g < 3; g++) {
            vm.prank(p);
            vm.expectRevert(abi.encodeWithSelector(OutguardBrains.SetPinsChanged.selector, setM));
            brains.think(p, g, ridOf(address(game), p), turnOf(address(game), p));
        }
        // ... and in learn (the Engine's call)
        IOutguardEngine.Snapshot memory sn = engine.snapshot(p);
        vm.prank(address(engine));
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.SetPinsChanged.selector, setM));
        brains.learn(p, sn, 0);
        // the registered record still says what it was registered under
        (, OutguardBrains.GuardCfg[3] memory old) = brains.getSet(setM);
        assertEq(
            old[0].pinHash,
            _pinOf(address(multi)),
            "the registered record keeps the complete pins it was registered under"
        );
        assertTrue(brains.isRetired(setM), "old set is retired");
        // the old netlists are refused for the new processor (hash of the OLD netlist != the new chain's)
        vm.expectRevert(
            abi.encodeWithSelector(OutguardBrains.NetlistMismatch.selector, uint8(0), _nl(11), keccak256(abi.encodePacked("other-netlist", uint256(11))))
        );
        brains.addSet([uint256(11), 12, 13], [address(encM3L), address(encM3L), address(encM3L)], [EVAL_GAS, EVAL_GAS, EVAL_GAS], _nls([uint256(11), 12, 13]));
        // a new set registered under V2 (with the new netlists' hashes) works end to end
        bytes32[3] memory h = [
            keccak256(abi.encodePacked("other-netlist", uint256(11))),
            keccak256(abi.encodePacked("other-netlist", uint256(12))),
            keccak256(abi.encodePacked("other-netlist", uint256(13)))
        ];
        uint16 setN = brains.addSet([uint256(11), 12, 13], [address(encM3L), address(encM3L), address(encM3L)], [EVAL_GAS, EVAL_GAS, EVAL_GAS], h);
        brains.setSetOpen(setN, true);
        (, OutguardBrains.GuardCfg[3] memory neu) = brains.getSet(setN);
        assertEq(
            neu[0].pinHash,
            _pinOf(address(cpu2)),
            "the new set carries the new complete pins"
        );
        assertFalse(brains.isRetired(setN), "new set is not retired");
        address q = _fresh(_addChipsEdition(setN));
        _thinkAll(q);
        uint8 mv = _firstLegal(q);
        _commit(q, mv);
        _reveal(q, mv);
        assertEq(game.getRun(q).turn, 1, "the re-registered set plays a full turn");
        // J1: the OLD player (ACTIVE run locked to the retired set, nothing committed) cannot start a run, abandons, then plays the new set
        uint16 edN = game.editionCount() > 0 ? uint16(game.editionCount() - 1) : 0;
        vm.prank(p);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.RunActive.selector));
        game.startRun(address(0), 0, edN, prevRun(address(game)));
        vm.prank(p);
        game.abandonRetired(p, ridOf(address(game), p));
        assertEq(game.getRun(p).status, R.CAUGHT, "the retired run ended CAUGHT");
        _startOn(p, edN);
        _thinkAll(p);
        uint8 mv2 = _firstLegal(p);
        _commit(p, mv2);
        _reveal(p, mv2);
        assertEq(game.getRun(p).turn, 1, "the old player plays a full turn on the new set");
    }

    /// the complete pin hash for processor `proc` under the fixture's beacon and implementation
    function _pinOf(address proc) internal view returns (bytes32) {
        return keccak256(abi.encode(proc, proc.codehash, address(beacon), address(beacon).codehash, IMPL, IMPL.codehash));
    }

    /// J1 helper: upgrade Brains to a V2 built on `proc2`/`beacon2` (game drained, then reopened)
    function _upgradeBrainsTo(address proc2, address beacon2) internal {
        BrainsV2 v2 = new BrainsV2(proc2, beacon2, SETTLE_RESERVE);
        game.setOpen(false);
        vm.roll(game.closedAt() + 401);
        brains.upgradeToAndCall(address(v2), "");
        game.setOpen(true);
    }

    /// abandonRetired: a run on a set that is NOT retired cannot be abandoned (NotRetired); after a pins-changing upgrade it can
    function test_abandonRetired_onlyWhenRetired_notebooksUntouched() public {
        address p = _fresh(edM);
        _thinkAll(p);
        uint8 mv = _firstLegal(p);
        _commit(p, mv);
        _reveal(p, mv); // one learned turn: the notebooks are non-zero
        (uint256 a, uint256 b, uint256 c) = game.getNotebooks(p);
        vm.prank(p);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.NotRetired.selector));
        game.abandonRetired(p, ridOf(address(game), p)); // set under current pins
        MultiCPUOther cpu2 = new MultiCPUOther();
        cpu2.add(11, ANS0, 186, 4149);
        cpu2.add(12, ANS1, 186, 4150);
        cpu2.add(13, ANS2, 186, 4151);
        _upgradeBrainsTo(address(cpu2), address(beacon));
        // a stranger cannot abandon someone else's run
        vm.prank(address(0xBAD));
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.NotAuthorized.selector));
        game.abandonRetired(p, ridOf(address(game), p));
        // a commit waiting leaves through reveal / forfeit, not here
        _commit(p, mv);
        vm.prank(p);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.AlreadyCommitted.selector));
        game.abandonRetired(p, ridOf(address(game), p));
        vm.roll(game.getRun(p).commitBlock + game.WINDOW() + 1);
        game.forfeit(p, ridOf(address(game), p)); // the old way out still works (ends CAUGHT)
        vm.prank(p);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.NoActiveRun.selector));
        game.abandonRetired(p, ridOf(address(game), p)); // already ended
        (uint256 a2, uint256 b2, uint256 c2) = game.getNotebooks(p);
        assertEq(a2 | b2 | c2, a | b | c, "notebooks untouched by the end");
    }

    /// the run's live session key may abandon (same auth as commit); no learning, notebooks kept
    function test_abandonRetired_liveKeyAbandons_noLearning() public {
        address p = address(uint160(0xA900));
        address key = address(0x5E55);
        vm.prank(p);
        game.startRun(key, uint40(block.number + 1000), edM, prevRun(address(game)));
        (uint256 a, uint256 b, uint256 c) = game.getNotebooks(p);
        MultiCPUOther cpu2 = new MultiCPUOther();
        cpu2.add(11, ANS0, 186, 4149);
        cpu2.add(12, ANS1, 186, 4150);
        cpu2.add(13, ANS2, 186, 4151);
        _upgradeBrainsTo(address(cpu2), address(beacon));
        vm.prank(key);
        game.abandonRetired(p, ridOf(address(game), p));
        assertEq(game.getRun(p).status, R.CAUGHT, "ended CAUGHT");
        (uint256 a2, uint256 b2, uint256 c2) = game.getNotebooks(p);
        assertEq(a2, a);
        assertEq(b2, b);
        assertEq(c2, c);
    }

    /// J2: V2 keeps the processor but the beacon now points at another implementation: the old set is retired by the complete pins
    function test_pinsChange_sameProcNewImpl_retiresOldSet() public {
        address p = _fresh(edM);
        _think(p, 0);
        assertFalse(brains.isRetired(setM), "current pins: not retired");
        address impl2 = address(uint160(uint256(keccak256("beacon-impl-2"))));
        vm.etch(impl2, hex"6001");
        MockBeacon beacon2 = new MockBeacon(impl2); // beacon address differs too: complete pins differ either way
        _upgradeBrainsTo(address(multi), address(beacon2));
        assertEq(brains.PROC(), address(multi), "same processor");
        assertEq(brains.IMPL(), impl2, "other beacon implementation");
        assertTrue(brains.isRetired(setM), "old set retired by the changed pins");
        vm.prank(p);
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.SetPinsChanged.selector, setM));
        brains.think(p, 1, ridOf(address(game), p), turnOf(address(game), p));
        vm.prank(p);
        game.abandonRetired(p, ridOf(address(game), p));
        assertEq(game.getRun(p).status, R.CAUGHT);
    }

    /// J2 (impl only): same processor AND same beacon contract, its implementation re-pointed before the V2 is built
    function test_pinsChange_sameProcSameBeaconNewImpl_retires() public {
        _think(_fresh(edM), 0);
        address impl2 = address(uint160(uint256(keccak256("beacon-impl-2"))));
        vm.etch(impl2, hex"6001");
        beacon.setImplementation(impl2);
        _upgradeBrainsTo(address(multi), address(beacon));
        assertEq(brains.BEACON(), address(beacon));
        assertEq(brains.PROC(), address(multi));
        assertTrue(brains.isRetired(setM), "retired by IMPL alone");
    }

    /// isRetired names NoSet for the reserved id 0 and for an id past the end
    function test_isRetired_unknownSet_namedError() public {
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.NoSet.selector, uint16(0)));
        brains.isRetired(0);
        uint16 past = uint16(brains.setCount());
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.NoSet.selector, past));
        brains.isRetired(past);
    }

    /// a house (set 0) run is never abandoned this way
    function test_abandonRetired_houseRunRefused() public {
        address p = address(uint160(0xA901));
        _startOn(p, 0);
        vm.prank(p);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.NotRetired.selector));
        game.abandonRetired(p, ridOf(address(game), p));
    }

    // ------------------------------------------------------------------ execution epoch

    function _upgradeWithPartialForecast(address v2, address p) internal {
        game.setOpen(false);
        vm.roll(game.closedAt() + 401);
        brains.upgradeToAndCall(v2, "");
        game.setOpen(true);
    }

    /// a forecast made under epoch 1 is EMPTY for an epoch-2 implementation (re-think works); a same-epoch V2 keeps it
    function test_epoch_bumpDropsOldForecast_sameEpochKeepsIt() public {
        assertEq(brains.EXEC_EPOCH(), 1);
        uint256 snap = vm.snapshotState();
        // same epoch: kept
        address p = _fresh(edM);
        _think(p, 1); // partial: 1 of 3
        (uint8 m0,) = _fc(p);
        assertEq(m0, 2);
        _upgradeWithPartialForecast(address(new BrainsV2(address(multi), address(beacon), SETTLE_RESERVE)), p);
        (uint8 mSame, IOutguardEngine.Forecasts memory f) = _fc(p);
        assertEq(mSame, 2, "same epoch keeps the forecast");
        assertEq(_byteOf(f, 1), ANS1);
        vm.revertToState(snap);
        // epoch 2: ignored, re-think works
        p = _fresh(edM);
        _think(p, 1);
        _upgradeWithPartialForecast(address(new BrainsV2Epoch2(address(multi), address(beacon), SETTLE_RESERVE)), p);
        (uint8 mNew,) = _fc(p);
        assertEq(mNew, 0, "old forecast ignored");
        _think(p, 1); // not AlreadyThought: the stale entry counts as empty
        (uint8 mRe, IOutguardEngine.Forecasts memory f2) = _fc(p);
        assertEq(mRe, 2);
        assertEq(_byteOf(f2, 1), ANS1);
        _think(p, 0);
        _think(p, 2);
        uint8 mv = _firstLegal(p);
        _commit(p, mv);
        _reveal(p, mv);
        assertEq(game.getRun(p).turn, 1, "the turn completes under the new epoch");
    }

    // ------------------------------------------------------------------ H7: expected-identity args

    function _wrongRunK(uint32 e, uint32 a) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(OutguardKernel.WrongRun.selector, e, a);
    }

    /// think: a tx for turn t that lands at turn t+1 reverts WrongTurn(t, t+1) and fills no cache; the seen turn works
    function test_h7_think_delayedTurnLandsOnNextTurn_WrongTurn() public {
        address p = _fresh(edM);
        _playTurn(p); // run 1, now turn 1
        assertEq(game.getRun(p).turn, 1);
        vm.prank(p);
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.WrongTurn.selector, uint8(0), uint8(1)));
        brains.think(p, 0, 1, 0); // saw turn 0, live turn 1
        (uint8 mask,) = _fc(p);
        assertEq(mask, 0, "no state change: the cache of turn 1 is still empty");
        vm.prank(p);
        brains.think(p, 0, 1, 1); // saw turn 1, live turn 1 => ok
        (mask,) = _fc(p);
        assertEq(mask, 1, "the seen turn thinks");
    }

    /// think: the s26 residual. The SAME session key is reused for run 2; a delayed think of run 1 lands in run 2
    function test_h7_think_sameKeyReusedDelayedThinkOfRun1LandsInRun2_WrongRun() public {
        address p = address(0xA7E1);
        address k = address(0x5E57);
        vm.prank(p);
        game.startRun(k, uint40(block.number + 100_000), edM, uint32(0)); // run 1, key K
        _commit(p, 0);
        vm.roll(vm.getBlockNumber() + 201);
        game.forfeit(p, uint32(1)); // run 1 over
        vm.prank(p);
        game.startRun(k, uint40(block.number + 100_000), edM, uint32(1)); // run 2, the SAME key K
        assertTrue(game.isAuthorized(p, k), "the reused key is live in run 2: only the identity arg can stop it");
        vm.prank(k);
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.WrongRun.selector, uint32(1), uint32(2)));
        brains.think(p, 0, 1, 0); // the delayed tx of run 1 turn 0
        (uint8 mask,) = _fc(p);
        assertEq(mask, 0, "no state change: run 2's cache untouched");
        vm.prank(k);
        brains.think(p, 0, 2, 0); // saw run 2, live run 2 => ok
        (mask,) = _fc(p);
        assertEq(mask, 1);
    }

    /// startRun (both overloads): a double-submit. The second copy saw prev run 1 but the first copy already made run 2
    /// (and run 2 ended, so without the arg the copy would start run 3)
    function test_h7_startRun_doubleSubmitSeesPrevRunMoved_WrongRun() public {
        address p = address(0xA7E2);
        vm.prank(p);
        game.startRun(address(0), 0, edM, uint32(0)); // never started: saw 0, live 0 => ok
        _commit(p, 0);
        vm.roll(vm.getBlockNumber() + 201);
        game.forfeit(p, uint32(1)); // run 1 over
        vm.prank(p);
        game.startRun(address(0), 0, edM, uint32(1)); // saw 1, live 1 => run 2
        _commit(p, 0);
        vm.roll(vm.getBlockNumber() + 201);
        game.forfeit(p, uint32(2)); // run 2 over: a second start would be legal without H7
        vm.prank(p);
        vm.expectRevert(_wrongRunK(1, 2));
        game.startRun(address(0), 0, edM, uint32(1)); // the double-submit: saw prev 1, live 2
        vm.prank(p);
        vm.expectRevert(_wrongRunK(1, 2));
        game.startRun(address(0), 0, edM, uint8(0), uint32(1)); // the play-mode overload too
        assertEq(game.getRun(p).runId, 2, "no state change: no run 3");
        assertEq(game.getRun(p).status, R.CAUGHT, "no state change: run 2 still over");
        // a never-started player who 'saw' run 5
        vm.prank(address(0xA7E3));
        vm.expectRevert(_wrongRunK(5, 0));
        game.startRun(address(0), 0, edM, uint32(5));
        assertEq(game.getRun(address(0xA7E3)).runId, 0);
    }

    /// setSessionKey: bound to the run the player saw
    function test_h7_setSessionKey_staleRun_WrongRun() public {
        address p = _fresh(edM); // run 1
        address k = address(0x5E58);
        (address k0, uint40 e0, uint32 r0) = game.sessionKey(p);
        vm.prank(p);
        vm.expectRevert(_wrongRunK(0, 1));
        game.setSessionKey(k, uint40(block.number + 1000), 0); // saw 0 (before run 1), live 1
        (address k1, uint40 e1, uint32 r1) = game.sessionKey(p);
        assertTrue(k0 == k1 && e0 == e1 && r0 == r1, "no state change: key slot untouched");
        vm.prank(p);
        game.setSessionKey(k, uint40(block.number + 1000), 1); // saw 1, live 1 => ok
        (address k2,, uint32 r2) = game.sessionKey(p);
        assertEq(k2, k);
        assertEq(r2, 1);
    }

    /// forfeit by a stranger with a stale runId: run 2's window is closed, the stranger saw run 1
    function test_h7_forfeit_strangerWithStaleRunId_WrongRun() public {
        address p = _fresh(edM); // run 1
        _commit(p, 0);
        vm.roll(vm.getBlockNumber() + 201);
        game.forfeit(p, uint32(1));
        _startOn(p, edM); // run 2 (prev arg = live)
        _commit(p, 0);
        vm.roll(vm.getBlockNumber() + 201); // run 2's window is closed too
        vm.prank(address(0xBAD));
        vm.expectRevert(_wrongRunK(1, 2));
        game.forfeit(p, 1); // the stranger's delayed tx for run 1
        IRescueRun.Run memory r = game.getRun(p);
        assertEq(r.status, R.ACTIVE, "no state change: run 2 still ACTIVE");
        assertTrue(r.committed, "no state change: commit kept");
        vm.prank(address(0xBAD));
        game.forfeit(p, 2); // saw 2, live 2 => ok
        assertEq(game.getRun(p).status, R.CAUGHT);
    }

    /// abandonRetired: the identity is checked before anything else (before auth, before the retired check)
    function test_h7_abandonRetired_staleRunId_WrongRun() public {
        address p = _fresh(edM); // run 1
        vm.prank(address(0xBAD));
        vm.expectRevert(_wrongRunK(7, 1)); // WrongRun comes first, even for a stranger
        game.abandonRetired(p, 7);
        assertEq(game.getRun(p).status, R.ACTIVE, "no state change");
        vm.prank(p);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.NotRetired.selector));
        game.abandonRetired(p, 1); // saw 1, live 1 => passes the identity check, then the real rules apply
    }
}

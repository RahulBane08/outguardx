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
import {MultiCPU, EchoCPU, EchoEncA, EchoEncB, EchoEncC, KnobEnc} from "./mocks/ChipMocks.sol";
import {ChipsDiffEngine} from "./OutguardChipsDiff.t.sol";

/// A Brains V2 for the upgrade test: same code plus one new function.
contract BrainsV2 is OutguardBrains {
    constructor(address proc, address beacon, uint256 reserve) OutguardBrains(proc, beacon, reserve) {}

    function version() external pure returns (uint256) {
        return 2;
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
            brains.think(p, g);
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
        brains.think(p, 0);
        vm.etch(address(multi), good);

        good = address(beacon).code;
        vm.etch(address(beacon), bytes.concat(good, hex"00"));
        vm.expectRevert(_err(ChipCall.PinMismatch.selector));
        vm.prank(p);
        brains.think(p, 0);
        vm.etch(address(beacon), good);

        vm.etch(IMPL, hex"600000");
        vm.expectRevert(_err(ChipCall.PinMismatch.selector));
        vm.prank(p);
        brains.think(p, 0);
        vm.etch(IMPL, hex"6000");
        _think(p, 0);
    }

    function test_pin_beaconPointsElsewhere() public {
        address p = _fresh(edM);
        beacon.setImplementation(address(0xBAD));
        vm.expectRevert(_err(ChipCall.PinMismatch.selector));
        vm.prank(p);
        brains.think(p, 0);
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
        brains.think(p, 1);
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
        brains.think(p, 0);
        multi.setNIn(11, 186);
        multi.setNOut(11, 5);
        vm.expectRevert(_err(ChipCall.PinMismatch.selector));
        vm.prank(p);
        brains.think(p, 0);
        multi.setNOut(11, 6);
        _think(p, 0);
    }

    function test_addSet_outputWidthMustBeSix() public {
        multi.add(14, ANS0, 186, 4149);
        multi.setNOut(14, 5);
        vm.expectRevert(_err(OutguardBrains.WrongCircuit.selector));
        brains.addSet([uint256(11), 12, 14], [address(encM3L), address(encM3L), address(encM3L)], [EVAL_GAS, EVAL_GAS, EVAL_GAS]);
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
        brains.think(p, 3);
        vm.prank(address(0xBAD));
        vm.expectRevert(_err(OutguardBrains.NotAuthorized.selector));
        brains.think(p, 2);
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
            brains.think(p, i);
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
        brains.think(p, 0);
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
            brains.think(p, 0);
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
        (ok, ret) = address(brains).call{gas: callerGas}(abi.encodeCall(OutguardBrains.think, (p, g)));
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
        uint16 s = brains.addSet([uint256(11), 12, 13], [address(encM3L), address(encM3L), address(encM3L)], gs);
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
        uint16 s = p2.addSet([uint256(11), 12, 13], [address(encM3L), address(encM3L), address(encM3L)], [EVAL_GAS, EVAL_GAS, EVAL_GAS]);
        assertEq(p2.gasFloor(s, 1), 10_666_867);
    }

    // ------------------------------------------------------------------ addSet / constructor / registry

    function test_addSet_encoderWidthMismatch() public {
        KnobEnc k = new KnobEnc();
        k.set(48, keccak256("a"), keccak256("b"), keccak256("c"));
        vm.expectRevert(_err(OutguardBrains.WrongCircuit.selector));
        brains.addSet([uint256(11), 12, 13], [address(encM3L), address(k), address(encM3L)], [EVAL_GAS, EVAL_GAS, EVAL_GAS]);
    }

    function test_addSet_chipWidthMismatch() public {
        multi.add(14, ANS0, 48, 91);
        vm.expectRevert(_err(OutguardBrains.WrongCircuit.selector));
        brains.addSet([uint256(11), 12, 14], [address(encM3L), address(encM3L), address(encM3L)], [EVAL_GAS, EVAL_GAS, EVAL_GAS]);
    }

    function test_addSet_encoderNoCode() public {
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.NoCode.selector, address(0xE0A)));
        brains.addSet([uint256(11), 12, 13], [address(encM3L), address(encM3L), address(0xE0A)], [EVAL_GAS, EVAL_GAS, EVAL_GAS]);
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
        brains.addSet(ids, es, gs);
        k.set(186, a, z, a);
        vm.expectRevert(_err(OutguardBrains.BadLayout.selector));
        brains.addSet(ids, es, gs);
        k.set(186, a, a, z);
        vm.expectRevert(_err(OutguardBrains.BadPolicy.selector));
        brains.addSet(ids, es, gs);
        k.set(186, a, a, a);
        brains.addSet(ids, es, gs); // all three ids set => ok
    }

    function test_addSet_ownerOnly_closedUntilOpened_idsStartAtOne() public {
        assertEq(setM, 1, "first set id is 1 (0 = house)");
        assertEq(brains.setCount(), 2);
        uint256[3] memory ids = [uint256(11), 12, 13];
        address[3] memory es = [address(encM3L), address(encM3L), address(encM3L)];
        uint256[3] memory gs = [EVAL_GAS, EVAL_GAS, EVAL_GAS];
        vm.prank(address(0xBAD));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBAD)));
        brains.addSet(ids, es, gs);
        uint16 s = brains.addSet(ids, es, gs);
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
        assertEq(brains.addSet(ids, es, gs), 65535, "id 65535 is the last one");
        vm.expectRevert(_err(OutguardBrains.TooManySets.selector));
        brains.addSet(ids, es, gs);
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
        game.startRun(address(0), 0, edM);
        brains.setSetOpen(setM, true);
        vm.prank(address(0xA1));
        game.startRun(address(0), 0, edM);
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

    function test_setBrains_firstWiringFree_laterNeedsDrained() public {
        assertEq(game.brains(), address(brains));
        OutguardBrains second = OutguardBrains(
            address(
                new ERC1967Proxy(
                    brainsImpl,
                    abi.encodeCall(OutguardBrains.initialize, (address(this), address(game), address(engine)))
                )
            )
        );
        vm.expectRevert(_err(OutguardKernel.NotDrained.selector));
        game.setBrains(address(second));
        game.setOpen(false);
        vm.roll(vm.getBlockNumber() + 401);
        game.setBrains(address(second));
        assertEq(game.brains(), address(second));
        vm.prank(address(0xBAD));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBAD)));
        game.setBrains(address(brains));
    }

    function test_kernel_isAuthorized_andEditionSet() public {
        address p = address(0xA77);
        address key = address(0x5E55);
        vm.prank(p);
        game.startRun(key, uint40(block.number + 10), edM);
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
        game.forfeit(p);
        vm.prank(p);
        game.startRun(address(0), 0, edM);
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
        game.startRun(key, uint40(block.number + 1000), edM);
        assertTrue(game.isAuthorized(p, key));
        _commit(p, 0);
        vm.roll(vm.getBlockNumber() + 201);
        game.forfeit(p);
        vm.prank(p);
        game.startRun(address(0), 0, edM);
        assertFalse(game.isAuthorized(p, key), "unexpired key, old run: dead");
        vm.prank(key);
        vm.expectRevert(_err(OutguardBrains.NotAuthorized.selector));
        brains.think(p, 0);
    }

    // ------------------------------------------------------------------ think rules

    function test_think_authRules() public {
        address p = address(0xA55);
        address key = address(0x5E55);
        vm.prank(p);
        game.startRun(key, uint40(block.number + 5), edM);
        vm.prank(address(0xBAD));
        vm.expectRevert(_err(OutguardBrains.NotAuthorized.selector));
        brains.think(p, 0);
        vm.prank(key);
        brains.think(p, 0); // a live key may think
        vm.roll(block.number + 6);
        vm.prank(key);
        vm.expectRevert(_err(OutguardBrains.NotAuthorized.selector));
        brains.think(p, 1);
    }

    function test_think_noActiveRun_houseRun_badGuard_ended() public {
        address nobody = address(0xA66);
        vm.prank(nobody);
        vm.expectRevert(_err(OutguardBrains.NoActiveRun.selector));
        brains.think(nobody, 0);

        address h = _fresh(0); // house edition: no chips
        vm.expectRevert(_err(OutguardBrains.NotChipsRun.selector));
        vm.prank(h);
        brains.think(h, 0);

        address p = _fresh(edM);
        vm.expectRevert(_err(OutguardBrains.BadGuard.selector));
        vm.prank(p);
        brains.think(p, 3);
        _think(p, 2); // guard 2 is fine

        // a run that ended (forfeit) is not ACTIVE
        _commit(p, 0);
        vm.roll(block.number + 201);
        game.forfeit(p);
        vm.expectRevert(_err(OutguardBrains.NoActiveRun.selector));
        vm.prank(p);
        brains.think(p, 0);
    }

    function test_think_onlyOncePerGuard_beforeAndAfterCommit() public {
        address p = _fresh(edM);
        _think(p, 1);
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.AlreadyThought.selector, uint8(1)));
        vm.prank(p);
        brains.think(p, 1);
        _commit(p, 0);
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.AlreadyThought.selector, uint8(1)));
        vm.prank(p);
        brains.think(p, 1);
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
        brains.think(p, 1);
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
        game.forfeit(p);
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
        game.forfeit(p);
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
        k.setCall(2, address(game), abi.encodeCall(OutguardKernel.forfeit, (p)));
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
        k.setCall(2, address(game), abi.encodeCall(OutguardKernel.startRun, (address(0), uint40(0), uint16(0))));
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
            if (i == 0) payload = abi.encodeCall(OutguardKernel.startRun, (address(0), uint40(0), uint16(0)));
            else if (i == 1) payload = abi.encodeCall(OutguardKernel.commit, (p, bytes32(uint256(1))));
            else if (i == 2) payload = abi.encodeCall(OutguardKernel.reveal, (p, 0, SALT));
            else if (i == 3) payload = abi.encodeCall(OutguardKernel.forfeit, (p));
            else if (i == 4) payload = abi.encodeCall(OutguardKernel.acceptRescue, (p));
            else payload = abi.encodeCall(OutguardKernel.declineRescue, (p));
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
        k.setCall(1, address(brains), abi.encodeCall(OutguardBrains.think, (p, 1)));
        vm.expectRevert(_err(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector));
        vm.prank(p);
        brains.think(p, 0);
        k.setCall(0, address(0), "");
        _think(p, 0);
    }

    /// Brains.think -> encoder.encode -> Kernel.reveal -> Engine.step -> Brains.learn: the Brains lock refuses
    function test_reenter_kernelRevealFromThink() public {
        (KnobEnc k, address p) = _knobSet();
        k.setCall(1, address(game), abi.encodeCall(OutguardKernel.reveal, (p, 0, SALT)));
        vm.expectRevert(); // the callback runs in a STATICCALL: any state write is refused; no revert data is promised
        vm.prank(p);
        brains.think(p, 0);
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
            w0[k] = brains.personalWord(p, lay, 0, sl[k]);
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
            assertEq(brains.personalWord(p, lay, 0, sl[k]), w0[k], "notebook word survived");
        }
        (uint8 maskAfter, IOutguardEngine.Forecasts memory fAfter) = _fc(p);
        assertEq(maskAfter, maskBefore, "cache survived");
        assertEq(_byteOf(fAfter, 1), _byteOf(fBefore, 1), "cached forecast survived");
        // and the upgraded Brains still thinks and learns: reopen, finish the turn, the notebooks move on
        game.setOpen(true);
        _think(p, 0);
        _think(p, 2);
        uint8 mv = _firstLegal(p);
        _commit(p, mv);
        _reveal(p, mv);
        uint256 changed;
        for (uint8 g; g < 3; g++) {
            for (uint256 k; k < 7; k++) {
                if (brains.personalWord(p, lay, g, k) != 0) changed++;
            }
        }
        assertGt(changed, 3, "learning continued after the upgrade");
    }
}

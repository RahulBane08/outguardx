// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";
import {OutguardX} from "../src/OutguardX.sol";
import {OutguardChips} from "../src/OutguardChips.sol";
import {GuardBrains} from "../src/GuardBrains.sol";
import {IGuardEncoder} from "../src/IGuard.sol";
import {MockBeacon} from "./mocks/MockBeacon.sol";
import {EchoCPU} from "./OutguardChips.t.sol";

/// Echo encoder with knobs: the chip input is guard g's M0 byte with conf shifted by `_shift`, and learn adds `_inc`
/// to personal[0]. So two sets give different forecasts for the same state, and their learning is told apart.
abstract contract EncoderVar is IGuardEncoder {
    function _g() internal pure virtual returns (uint8);
    function _lay() internal pure virtual returns (bytes32);
    function _shift() internal pure virtual returns (uint8);
    function _inc() internal pure virtual returns (uint256);

    function NIN() external pure returns (uint32) {
        return 8;
    }

    function MEM_LAYOUT() external pure returns (bytes32) {
        return _lay();
    }

    function encode(R.State calldata s, uint256[3] calldata nb, uint256[7] calldata)
        external
        pure
        returns (bytes memory input)
    {
        R.State memory sm = s;
        uint256[3] memory nbm = nb;
        (uint8[3] memory top, uint8[3] memory second, uint8[3] memory conf,,) = R.baseView(sm, nbm);
        input = new bytes(1);
        input[0] = bytes1(top[_g()] | (second[_g()] << 2) | (((conf[_g()] + _shift()) & 3) << 4));
    }

    function learn(uint256[7] calldata personal, R.State calldata, uint8) external pure returns (uint256[7] memory p) {
        p = personal;
        p[0] += _inc();
    }
}

/// set A: layout v1, shift 0, +1 | set B: layout v1, shift 1, +10 | set C: layout v2, shift 2, +100
abstract contract EncSetA is EncoderVar {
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

abstract contract EncSetB is EncoderVar {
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

abstract contract EncSetC is EncoderVar {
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

contract EncA0 is EncSetA {
    function _g() internal pure override returns (uint8) {
        return 0;
    }
}

contract EncA1 is EncSetA {
    function _g() internal pure override returns (uint8) {
        return 1;
    }
}

contract EncA2 is EncSetA {
    function _g() internal pure override returns (uint8) {
        return 2;
    }
}

contract EncB0 is EncSetB {
    function _g() internal pure override returns (uint8) {
        return 0;
    }
}

contract EncB1 is EncSetB {
    function _g() internal pure override returns (uint8) {
        return 1;
    }
}

contract EncB2 is EncSetB {
    function _g() internal pure override returns (uint8) {
        return 2;
    }
}

contract EncC0 is EncSetC {
    function _g() internal pure override returns (uint8) {
        return 0;
    }
}

contract EncC1 is EncSetC {
    function _g() internal pure override returns (uint8) {
        return 1;
    }
}

contract EncC2 is EncSetC {
    function _g() internal pure override returns (uint8) {
        return 2;
    }
}

/// Brains with a settable layout, to reach the registry's BadBrains checks (GuardBrains itself refuses layout 0)
contract FakeBrains {
    bytes32 lay;
    address enc;

    constructor(bytes32 lay_, address enc_) {
        lay = lay_;
        enc = enc_;
    }

    function chipId(uint8) external pure returns (uint256) {
        return 1;
    }

    function encoder(uint8) external view returns (address) {
        return enc;
    }

    function memLayout(uint8) external view returns (bytes32) {
        return lay;
    }
}

/// A contract with no functions at all
contract NoFns {}

/// Only a fallback: every call succeeds with empty return data
contract FallbackOnly {
    fallback() external {}
}

/// Every call succeeds and returns one 32-byte word with dirty upper bits (bit 160 set)
contract DirtyWord {
    fallback() external {
        uint256 w = (uint256(1) << 160) | 0xE1;
        assembly {
            mstore(0, w)
            return(0, 32)
        }
    }
}

contract OutguardRegistryTest is Test {
    uint256 constant EVAL_GAS = 10_500_000;
    uint256 constant SETTLE_RESERVE = 700_000;
    bytes32 constant SALT = keccak256("salt");
    address constant IMPL = 0x977f217887E085D298Cb3819cDAD5A0ee35F29B2;
    bytes32 constant V1 = keccak256("Echo.personal.v1");
    bytes32 constant V2 = keccak256("Echo.personal.v2");

    EchoCPU cpu;
    MockBeacon beacon;
    OutguardChips chips;
    address brainsA;
    address brainsB;
    address brainsC;
    address player = address(0xBEEF);
    address other = address(0xCAFE);

    function setUp() public {
        vm.roll(1000);
        vm.etch(IMPL, hex"6000");
        beacon = new MockBeacon(IMPL);
        cpu = new EchoCPU();
        cpu.add(1, 8, 100);
        cpu.add(2, 8, 100);
        cpu.add(3, 8, 100);
        brainsA = _brains([address(new EncA0()), address(new EncA1()), address(new EncA2())]);
        brainsB = _brains([address(new EncB0()), address(new EncB1()), address(new EncB2())]);
        brainsC = _brains([address(new EncC0()), address(new EncC1()), address(new EncC2())]);
        chips = new OutguardChips(brainsA);
    }

    // ------------------------------------------------------------------ helpers

    function _brains(address[3] memory e) internal returns (address) {
        return address(
            new GuardBrains(
                address(cpu), address(beacon), [uint256(1), 2, 3], e, [EVAL_GAS, EVAL_GAS, EVAL_GAS], SETTLE_RESERVE
            )
        );
    }

    /// add B (id 1) and C (id 2) and open both
    function _addBC() internal {
        chips.addSet(brainsB);
        chips.addSet(brainsC);
        chips.setOpen(1, true);
        chips.setOpen(2, true);
    }

    function _start(address p, uint16 id) internal {
        vm.prank(p);
        chips.startRun(address(0), 0, id);
    }

    function _commit(address p, uint8 move) internal {
        OutguardX.Run memory r = chips.getRun(p);
        vm.prank(p);
        chips.commit(p, keccak256(abi.encode(p, r.runId, r.turn, move, SALT)));
    }

    function _reveal(address p, uint8 move) internal {
        vm.roll(vm.getBlockNumber() + 2);
        vm.prank(p);
        chips.reveal(p, move, SALT);
    }

    function _think(address p, uint8 g) internal {
        vm.prank(p);
        chips.think(p, g);
    }

    function _thinkAll(address p) internal {
        for (uint8 g; g < 3; g++) {
            _think(p, g);
        }
    }

    /// the lowest legal move in the current room
    function _legal(address p) internal view returns (uint8 m) {
        uint8 mask = chips.legalMoves(p);
        while ((mask >> m) & 1 == 0) m++;
    }

    function _turn(address p) internal {
        uint8 m = _legal(p);
        _commit(p, m);
        _thinkAll(p);
        _reveal(p, m);
    }

    /// play up to n turns, stop early if the run ends; returns the turns played
    function _play(address p, uint256 n) internal returns (uint256 played) {
        while (played < n && chips.getRun(p).status == R.ACTIVE) {
            _turn(p);
            played++;
        }
    }

    /// end the player's run: forfeit a pending commit (a finished run is left alone)
    function _endRun(address p) internal {
        if (chips.getRun(p).status != R.ACTIVE) return;
        _commit(p, _legal(p));
        vm.roll(vm.getBlockNumber() + chips.WINDOW() + 1);
        chips.forfeit(p);
    }

    function _forecasts(address p) internal view returns (uint8[3] memory conf) {
        (,,, conf) = chips.getForecasts(p);
    }

    function _err(bytes4 sel) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(sel);
    }

    // ------------------------------------------------------------------ pick

    function test_pick_closedUnknownAndTwoArgStartsRevert_RunSetEmitted() public {
        chips.addSet(brainsB); // id 1, closed
        vm.prank(player);
        vm.expectRevert(abi.encodeWithSelector(OutguardChips.SetClosed.selector, uint16(1)));
        chips.startRun(address(0), 0, 1);
        vm.prank(player);
        vm.expectRevert(abi.encodeWithSelector(OutguardChips.NoSet.selector, uint16(7)));
        chips.startRun(address(0), 0, 7);
        vm.prank(player);
        vm.expectRevert(_err(OutguardChips.PickASet.selector));
        chips.startRun(address(0), uint40(0));

        // the first run of a wallet is runId 1
        vm.expectEmit(true, false, false, true, address(chips));
        emit OutguardChips.RunSet(player, 1, 0);
        _start(player, 0);
        assertEq(chips.getRun(player).brainsSet, 0);
    }

    // ------------------------------------------------------------------ lock

    function test_lock_runKeepsItsSetWhileRegistryChanges() public {
        // two fresh wallets at turn 0 see the same state: p1 on A, p2 on B
        _addBC();
        _start(player, 0);
        _start(other, 1);
        chips.setOpen(0, false); // A closes mid-run

        _thinkAll(player);
        _thinkAll(other);
        uint8[3] memory confA = _forecasts(player);
        uint8[3] memory confB = _forecasts(other);
        for (uint8 g; g < 3; g++) {
            assertEq(confB[g], (confA[g] + 1) & 3, "B forecast = A conf + 1; the A run still thinks on A");
        }

        // the A run reveals and learns on A (+1 per guard), still locked to A
        uint8 m = _legal(player);
        _commit(player, m);
        _reveal(player, m);
        assertEq(chips.getPersonalAt(player, V1, 0)[0], 1);
        assertEq(chips.getRun(player).brainsSet, 0, "still locked to A after a reveal");
        _thinkAll(player); // think on closed A still works for its run

        // next run: A is closed, B is fine and the run locks to B
        _endRun(player);
        vm.prank(player);
        vm.expectRevert(abi.encodeWithSelector(OutguardChips.SetClosed.selector, uint16(0)));
        chips.startRun(address(0), 0, 0);
        _start(player, 1);
        assertEq(chips.getRun(player).brainsSet, 1);
    }

    function test_lock_revealKeepsTheRunsSetOnEveryTurn() public {
        _addBC();
        _start(player, 2);
        for (uint256 t; t < 2; t++) {
            _turn(player);
            assertEq(chips.getRun(player).brainsSet, 2, "set survives the reveal");
        }
    }

    // ------------------------------------------------------------------ pin

    function test_pin_etchedBrainsRevertForItsRunsOnly() public {
        _addBC();
        _start(player, 0);
        _start(other, 1);
        _thinkAll(player);
        _thinkAll(other);
        uint8 mp = _legal(player);
        uint8 mo = _legal(other);
        _commit(player, mp);
        _commit(other, mo);
        address third = address(0xD00D);
        _start(third, 0);

        vm.etch(brainsA, hex"6000");

        // reveal on A: learn is pinned
        vm.roll(vm.getBlockNumber() + 2);
        vm.prank(player);
        vm.expectRevert(_err(OutguardChips.PinMismatch.selector));
        chips.reveal(player, mp, SALT);

        // think on A
        vm.prank(third);
        vm.expectRevert(_err(OutguardChips.PinMismatch.selector));
        chips.think(third, 0);

        // the run on B is untouched
        vm.prank(other);
        chips.reveal(other, mo, SALT);
        assertEq(chips.getRun(other).turn, 1);
        _thinkAll(other);
    }

    function test_pin_etchedBrainsBRevertsForItsRunsOnly_AStaysLive() public {
        _addBC();
        _start(player, 0);
        _start(other, 1);
        _thinkAll(player);
        _thinkAll(other);
        uint8 mp = _legal(player);
        uint8 mo = _legal(other);
        _commit(player, mp);
        _commit(other, mo);
        address third = address(0xD00D);
        _start(third, 1);

        vm.etch(brainsB, hex"6000");

        // reveal on B: learn is pinned
        vm.roll(vm.getBlockNumber() + 2);
        vm.prank(other);
        vm.expectRevert(_err(OutguardChips.PinMismatch.selector));
        chips.reveal(other, mo, SALT);

        // think on B
        vm.prank(third);
        vm.expectRevert(_err(OutguardChips.PinMismatch.selector));
        chips.think(third, 0);

        // the run on A is untouched
        vm.prank(player);
        chips.reveal(player, mp, SALT);
        assertEq(chips.getRun(player).turn, 1);
        _thinkAll(player);
    }

    // ------------------------------------------------------------------ notebook

    function test_notebook_sameLayoutSharedNewLayoutBlank_perGuard() public {
        _addBC();
        // play on A: personal under v1 grows by 1 per turn
        _start(player, 0);
        uint256 a = _play(player, 3);
        assertGt(a, 0, "played");
        for (uint8 g; g < 3; g++) {
            assertEq(chips.getPersonalAt(player, V1, g)[0], a, "A grew v1");
            assertEq(chips.getPersonalAt(player, V2, g)[0], 0, "v2 blank");
        }
        _endRun(player);

        // B shares v1: sees A's memory and adds 10 per turn
        _start(player, 1);
        for (uint8 g; g < 3; g++) {
            assertEq(chips.getPersonal(player, g)[0], a, "B starts with A's notebook");
        }
        uint256 b = _play(player, 3);
        assertGt(b, 0, "played");
        for (uint8 g; g < 3; g++) {
            assertEq(chips.getPersonal(player, g)[0], a + 10 * b, "B kept growing it");
        }
        _endRun(player);

        // C has layout v2: starts empty, v1 untouched
        _start(player, 2);
        for (uint8 g; g < 3; g++) {
            assertEq(chips.getPersonal(player, g)[0], 0, "C starts blank");
        }
        uint256 c = _play(player, 2);
        assertGt(c, 0, "played");
        for (uint8 g; g < 3; g++) {
            assertEq(chips.getPersonalAt(player, V2, g)[0], 100 * c, "C wrote v2");
            assertEq(chips.getPersonalAt(player, V1, g)[0], a + 10 * b, "v1 untouched by C");
        }
        _endRun(player);

        // back on A: v1 memory incl. B's learning
        _start(player, 0);
        for (uint8 g; g < 3; g++) {
            assertEq(chips.getPersonal(player, g)[0], a + 10 * b, "A sees B's learning");
        }
    }

    // ------------------------------------------------------------------ admin

    function test_admin_onlyOwner_transfer_recordsStable() public {
        vm.startPrank(other);
        vm.expectRevert(_err(OutguardChips.NotOwner.selector));
        chips.addSet(brainsB);
        vm.expectRevert(_err(OutguardChips.NotOwner.selector));
        chips.setOpen(0, false);
        vm.expectRevert(_err(OutguardChips.NotOwner.selector));
        chips.transferOwnership(other);
        vm.stopPrank();

        vm.expectRevert(_err(OutguardChips.ZeroOwner.selector));
        chips.transferOwnership(address(0));

        vm.expectEmit(true, true, false, false, address(chips));
        emit OutguardChips.OwnershipTransferred(address(this), other);
        chips.transferOwnership(other);
        assertEq(chips.owner(), other);
        vm.expectRevert(_err(OutguardChips.NotOwner.selector));
        chips.addSet(brainsB);
        vm.prank(other);
        uint16 id = chips.addSet(brainsB);
        assertEq(id, 1);

        // toggling open never touches brains, codehash or layout
        (address b0, bool o0, bytes32 h0, bytes32[3] memory l0) = chips.getSet(1);
        assertFalse(o0, "added closed");
        vm.startPrank(other);
        chips.setOpen(1, true);
        chips.setOpen(1, false);
        chips.setOpen(1, true);
        vm.stopPrank();
        (address b1, bool o1, bytes32 h1, bytes32[3] memory l1) = chips.getSet(1);
        assertEq(b1, b0);
        assertEq(b1, brainsB);
        assertTrue(o1);
        assertEq(h1, h0);
        assertEq(h1, brainsB.codehash);
        assertEq(abi.encode(l1), abi.encode(l0));
        assertEq(l1[2], V1);
    }

    // ------------------------------------------------------------------ bounds / init

    function test_init_oneOpenSetOwnerIsDeployer() public view {
        assertEq(chips.setCount(), 1);
        (address b, bool open, bytes32 h, bytes32[3] memory l) = chips.getSet(0);
        assertEq(b, brainsA);
        assertTrue(open);
        assertEq(h, brainsA.codehash);
        assertEq(l[0], V1);
        assertEq(chips.owner(), address(this));
    }

    function test_bounds_addSetRejectsEoaNoFunctionsAndZeroLayout() public {
        address eoa = address(0x1234);
        vm.expectRevert(abi.encodeWithSelector(OutguardChips.NoCode.selector, eoa));
        chips.addSet(eoa);

        address nofns = address(new NoFns());
        vm.expectRevert(abi.encodeWithSelector(OutguardChips.BadBrains.selector, nofns));
        chips.addSet(nofns);

        address zeroLay = address(new FakeBrains(bytes32(0), address(0xE1)));
        vm.expectRevert(abi.encodeWithSelector(OutguardChips.BadBrains.selector, zeroLay));
        chips.addSet(zeroLay);

        address zeroEnc = address(new FakeBrains(V1, address(0)));
        vm.expectRevert(abi.encodeWithSelector(OutguardChips.BadBrains.selector, zeroEnc));
        chips.addSet(zeroEnc);

        // a well-formed fake is accepted, so the reverts above came from the checks
        address okFake = address(new FakeBrains(V1, address(0xE1)));
        assertEq(chips.addSet(okFake), 1);
        assertEq(chips.setCount(), 2);
    }

    function test_bounds_addSetRejectsFallbackOnlyAndDirtyWord() public {
        address fb = address(new FallbackOnly());
        vm.expectRevert(abi.encodeWithSelector(OutguardChips.BadBrains.selector, fb));
        chips.addSet(fb);

        address dirty = address(new DirtyWord());
        vm.expectRevert(abi.encodeWithSelector(OutguardChips.BadBrains.selector, dirty));
        chips.addSet(dirty);
    }

    uint256 constant SETS_SLOT = 5; // `forge inspect OutguardChips storageLayout`: sets;

    function test_bounds_tooManySets_at65535Succeeds() public {
        vm.store(address(chips), bytes32(SETS_SLOT), bytes32(uint256(65535)));
        assertEq(chips.setCount(), 65535);
        assertEq(chips.addSet(brainsB), 65535);
        assertEq(chips.setCount(), 65536);
    }

    function test_bounds_tooManySets_at65536Reverts() public {
        vm.store(address(chips), bytes32(SETS_SLOT), bytes32(uint256(65536)));
        assertEq(chips.setCount(), 65536);
        vm.expectRevert(OutguardChips.TooManySets.selector);
        chips.addSet(brainsB);
    }

    function test_bounds_setOpenUnknownSetReverts() public {
        vm.expectRevert(abi.encodeWithSelector(OutguardChips.NoSet.selector, uint16(1)));
        chips.setOpen(1, true);
        vm.expectRevert(abi.encodeWithSelector(OutguardChips.NoSet.selector, uint16(1)));
        chips.getSet(1);
    }

    function test_restart_staleCacheOfOldRunIsEmpty() public {
        _start(player, 0);
        _thinkAll(player);
        (uint8 mask,,,) = chips.getForecasts(player);
        assertEq(mask, 7);
        bytes32 slot = keccak256(abi.encode(player, uint256(8))); // forge inspect OutguardChips storage-layout: cache
        bytes32 old = vm.load(address(chips), slot);
        assertTrue(old != 0, "cache filled");

        _endRun(player); // forfeit spends the cache
        (mask,,,) = chips.getForecasts(player);
        assertEq(mask, 0);

        // put the old run's cache back, then start run 2 (turn 0 again): same turn, other runId
        vm.store(address(chips), slot, old);
        _start(player, 0);
        assertEq(chips.getRun(player).runId, 2);
        assertEq(chips.getRun(player).turn, 0);
        (mask,,,) = chips.getForecasts(player);
        assertEq(mask, 0, "run 1's cache is stale in run 2");
        uint8 m = _legal(player);
        _commit(player, m);
        vm.roll(vm.getBlockNumber() + 2);
        vm.prank(player);
        vm.expectRevert(abi.encodeWithSelector(OutguardChips.ForecastsMissing.selector, uint8(0)));
        chips.reveal(player, m, SALT);
    }
}

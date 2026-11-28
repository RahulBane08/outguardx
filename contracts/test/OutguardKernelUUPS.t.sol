// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {KernelBase} from "./KernelBase.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";
import {OutguardKernel} from "../src/OutguardKernel.sol";
import {OutguardEngine} from "../src/OutguardEngine.sol";
import {IOutguardEngine} from "../src/IOutguardEngine.sol";
import {IRescueRun} from "../src/IOutguardRescue.sol";
import {ridOf, turnOf, prevRun} from "./RunIdOf.sol";

/// "V2" mocks: the same logic plus one new function; their storage layout is unchanged (that is what an upgrade is).
contract OutguardKernelV2 is OutguardKernel {
    function version() external pure returns (uint256) {
        return 2;
    }
}

contract OutguardEngineV2 is OutguardEngine {
    function version() external pure returns (uint256) {
        return 2;
    }
}

/// UUPS safety (init, owner, drain gate, V1 -> V2 keeps everything) + drain rules + edition registry.
contract OutguardKernelUUPSTest is KernelBase {
    address internal player = address(0xBEEF);
    address internal sk = address(0x5E55);
    address internal stranger = address(0xBAD);
    bytes32 internal constant SALT = keccak256("salt");
    uint40 internal constant FAR = type(uint40).max;
    bytes32 internal constant EASY = keccak256("outguardx.mode.easy.v1");

    function setUp() public {
        vm.roll(1000);
        _deployStack(address(this));
    }

    // ------------------------------------------------------------------ helpers

    function _start() internal {
        vm.prank(player);
        game.startRun(sk, FAR, 0, prevRun(address(game)));
    }

    function _h(uint8 move) internal view returns (bytes32) {
        IRescueRun.Run memory r = game.getRun(player);
        return keccak256(abi.encode(player, r.runId, r.turn, move, SALT, block.chainid, address(game), game.runEdition(player)));
    }

    function _commit(uint8 move) internal returns (uint256 cb) {
        cb = vm.getBlockNumber();
        bytes32 h = _h(move);
        vm.prank(player);
        game.commit(player, h, ridOf(address(game), player), turnOf(address(game), player));
    }

    function _play(uint8 move) internal {
        uint256 cb = _commit(move);
        vm.roll(cb + 2);
        vm.setBlockhash(cb + 1, keccak256(abi.encode("bh", cb)));
        vm.prank(player);
        game.reveal(player, move, SALT);
    }

    function _upgradeKernel(address impl) internal {
        game.upgradeToAndCall(impl, "");
    }

    function _upgradeEngine(address impl) internal {
        engine.upgradeToAndCall(impl, "");
    }

    function _drain() internal {
        game.setOpen(false);
        vm.roll(vm.getBlockNumber() + 401);
        assertTrue(game.drained());
    }

    function _own(address who) internal pure returns (bytes memory) {
        return abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", who);
    }

    // ------------------------------------------------------------------ initialisation

    function test_implementations_cannotBeInitialised() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        OutguardKernel(kernelImpl).initialize(address(this), address(engine));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        OutguardEngine(engineImpl).initialize(address(this), address(game));
    }

    function test_initialize_cannotRerun() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        game.initialize(stranger, address(0x1234));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        engine.initialize(stranger, address(0x1234));
        assertEq(game.owner(), address(this), "owner unchanged");
        assertEq(game.engine(), address(engine), "engine binding unchanged");
        assertEq(engine.kernel(), address(game), "kernel binding unchanged");
    }

    function test_initialize_zeroEngineReverts() public {
        vm.expectRevert(OutguardKernel.ZeroAddress.selector);
        new ERC1967Proxy(kernelImpl, abi.encodeCall(OutguardKernel.initialize, (address(this), address(0))));
    }

    function test_initial_state() public view {
        assertTrue(game.isOpen());
        assertEq(game.closedAt(), 0);
        assertEq(game.editionCount(), 1);
        OutguardKernel.Edition memory e = game.getEdition(0);
        assertEq(e.brainsSetId, 0, "edition 0 = house M0");
        assertEq(e.rescuePolicy, 1);
        assertTrue(e.open);
        assertEq(e.rulesVersion, 1);
        assertEq(e.modeConfigHash, EASY);
        assertEq(e.mode, 0, "EASY = mode id 0");
    }

    // ------------------------------------------------------------------ upgrade authority + drain gate

    function test_upgrade_nonOwnerReverts_namedOwnableError() public {
        _drain(); // drained, so ONLY the owner check can stop it
        address v2k = address(new OutguardKernelV2());
        address v2e = address(new OutguardEngineV2());
        vm.prank(stranger);
        vm.expectRevert(_own(stranger));
        game.upgradeToAndCall(v2k, "");
        vm.prank(stranger);
        vm.expectRevert(_own(stranger));
        engine.upgradeToAndCall(v2e, "");
    }

    function test_upgrade_ownerBeforeDrained_NotDrained() public {
        address v2k = address(new OutguardKernelV2());
        address v2e = address(new OutguardEngineV2());
        // game still open
        vm.expectRevert(OutguardKernel.NotDrained.selector);
        game.upgradeToAndCall(v2k, "");
        vm.expectRevert(OutguardEngine.NotDrained.selector);
        engine.upgradeToAndCall(v2e, "");
        // closed but windows still running
        game.setOpen(false);
        vm.expectRevert(OutguardKernel.NotDrained.selector);
        game.upgradeToAndCall(v2k, "");
        vm.expectRevert(OutguardEngine.NotDrained.selector);
        engine.upgradeToAndCall(v2e, "");
    }

    /// closed at block 1000: WINDOW 200 + RESCUE_WINDOW 200 -> block 1400 is NOT drained, 1401 is
    function test_drain_exactBoundary() public {
        address v2k = address(new OutguardKernelV2());
        address v2e = address(new OutguardEngineV2());
        vm.roll(1000);
        game.setOpen(false);
        assertEq(game.closedAt(), 1000);
        vm.roll(1400);
        assertFalse(game.drained(), "closedAt + 400 itself is not drained");
        vm.expectRevert(OutguardKernel.NotDrained.selector);
        game.upgradeToAndCall(v2k, "");
        vm.expectRevert(OutguardEngine.NotDrained.selector);
        engine.upgradeToAndCall(v2e, "");
        vm.roll(1401);
        assertTrue(game.drained(), "closedAt + 401 is drained");
        _upgradeKernel(v2k);
        _upgradeEngine(v2e);
        assertEq(OutguardKernelV2(address(game)).version(), 2);
        assertEq(OutguardEngineV2(address(engine)).version(), 2);
    }

    function test_drain_reopenCancelsIt() public {
        game.setOpen(false);
        vm.roll(vm.getBlockNumber() + 500);
        assertTrue(game.drained());
        game.setOpen(true);
        assertFalse(game.drained(), "reopened: not drained however old closedAt was");
        assertEq(game.closedAt(), 0);
        address v2k = address(new OutguardKernelV2());
        vm.expectRevert(OutguardKernel.NotDrained.selector);
        game.upgradeToAndCall(v2k, "");
    }

    function test_setOpen_closingTwiceKeepsFirstBlock() public {
        game.setOpen(false);
        uint40 first = game.closedAt();
        vm.roll(vm.getBlockNumber() + 150);
        game.setOpen(false);
        assertEq(game.closedAt(), first, "the drain clock never restarts");
    }

    // ------------------------------------------------------------------ closed game

    function test_closed_startRunAndCommitRevertGameClosed() public {
        _start();
        game.setOpen(false);
        bytes32 h = _h(0);
        vm.prank(player);
        vm.expectRevert(OutguardKernel.GameClosed.selector);
        game.commit(player, h, ridOf(address(game), player), turnOf(address(game), player));
        address p2 = address(0xCAFE);
        vm.prank(p2);
        vm.expectRevert(OutguardKernel.GameClosed.selector);
        game.startRun(address(0), 0, 0, prevRun(address(game)));
    }

    function test_closed_revealAndForfeitStillWork() public {
        _start();
        uint256 cb = _commit(0); // a commit open at closing
        game.setOpen(false);
        vm.roll(cb + 2);
        vm.setBlockhash(cb + 1, keccak256("x"));
        vm.prank(player);
        game.reveal(player, 0, SALT); // reveal works while closed
        assertEq(game.getRun(player).turn, 1);
    }

    function test_closed_forfeitWorks() public {
        _start();
        _commit(0);
        game.setOpen(false);
        vm.roll(vm.getBlockNumber() + 201);
        vm.prank(stranger);
        game.forfeit(player, ridOf(address(game), player));
        assertEq(game.getRun(player).status, R.CAUGHT);
    }

    function test_reopen_startRunWorksAgain() public {
        game.setOpen(false);
        vm.prank(player);
        vm.expectRevert(OutguardKernel.GameClosed.selector);
        game.startRun(sk, FAR, 0, prevRun(address(game)));
        game.setOpen(true);
        _start();
        assertEq(game.getRun(player).runId, 1);
    }

    // ------------------------------------------------------------------ V1 -> V2 keeps everything

    /// F4: an ACTIVE run (nothing committed) survives the upgrade and continues afterwards
    function test_upgrade_activeRunSurvivesAndContinues() public {
        _start();
        _play(0);
        _play(0);
        IOutguardEngine.Snapshot memory before_ = engine.snapshot(player);
        _drain();
        _upgradeKernel(address(new OutguardKernelV2()));
        _upgradeEngine(address(new OutguardEngineV2()));
        IRescueRun.Run memory r = game.getRun(player);
        assertEq(r.status, R.ACTIVE);
        assertEq(r.turn, 2);
        assertEq(keccak256(abi.encode(engine.snapshot(player))), keccak256(abi.encode(before_)), "engine state intact");
        game.setOpen(true);
        _play(0);
        r = game.getRun(player);
        assertEq(r.turn, 3, "the run continued after the upgrade");
        assertEq(r.runId, 1, "same run");
        assertEq(engine.snapshot(player).last6Len, before_.last6Len + 1);
    }

    function test_upgradeV1toV2_keepsRunsKeysCommitNotebooksLast6() public {
        // player 1: some played turns (notebooks + last6), then a pending commit with a session key bound
        _start();
        _play(0);
        _play(0);
        IOutguardEngine.Snapshot memory snapBefore = engine.snapshot(player);
        assertGt(snapBefore.last6Len, 0);
        assertTrue(snapBefore.nb[0] != 0 || snapBefore.nb[1] != 0 || snapBefore.nb[2] != 0, "notebooks learned");
        uint8 mask = game.legalMoves(player);
        uint8 mv;
        while ((mask >> mv) & 1 == 0) mv++;
        _commit(mv);
        bytes32 runBefore = keccak256(abi.encode(game.getRun(player)));
        (bytes32 hBefore, uint40 cbBefore) = game.getCommit(player);
        (address kBefore, uint40 keBefore, uint32 krBefore) = game.sessionKey(player);
        // player 2: a finished run that left its own notebooks behind
        address p2 = address(0xCAFE);
        vm.prank(p2);
        game.startRun(address(0), 0, 0, prevRun(address(game)));
        assertEq(game.getRun(p2).runId, 1);

        _drain();
        address v2k = address(new OutguardKernelV2());
        address v2e = address(new OutguardEngineV2());
        _upgradeKernel(v2k);
        _upgradeEngine(v2e);
        assertEq(ERC1967Utils_impl(address(game)), v2k, "kernel proxy points at V2");
        assertEq(ERC1967Utils_impl(address(engine)), v2e, "engine proxy points at V2");
        assertEq(OutguardKernelV2(address(game)).version(), 2);
        assertEq(OutguardEngineV2(address(engine)).version(), 2);

        // every record is byte-identical
        assertEq(keccak256(abi.encode(game.getRun(player))), runBefore, "run record");
        (bytes32 hAfter, uint40 cbAfter) = game.getCommit(player);
        assertEq(hAfter, hBefore, "commit hash");
        assertEq(cbAfter, cbBefore, "commit block");
        (address kAfter, uint40 keAfter, uint32 krAfter) = game.sessionKey(player);
        assertEq(kAfter, kBefore);
        assertEq(keAfter, keBefore);
        assertEq(krAfter, krBefore);
        IOutguardEngine.Snapshot memory snapAfter = engine.snapshot(player);
        assertEq(keccak256(abi.encode(snapAfter)), keccak256(abi.encode(snapBefore)), "engine snapshot incl. notebooks + last6");
        assertEq(game.getRun(p2).runId, 1, "other player's run");
        assertEq(game.owner(), address(this), "owner");
        assertEq(game.engine(), address(engine), "engine binding");
        assertEq(engine.kernel(), address(game), "kernel binding");
        assertEq(game.editionCount(), 1, "editions");
        assertFalse(game.isOpen(), "still closed after the upgrade");

        // and the game still works after the upgrade: the stale commit is forfeitable, then a reopened game plays on
        vm.prank(stranger);
        game.forfeit(player, ridOf(address(game), player));
        assertEq(game.getRun(player).status, R.CAUGHT);
        game.setOpen(true);
        vm.prank(player);
        game.startRun(sk, FAR, 0, prevRun(address(game)));
        assertEq(game.getRun(player).runId, 2);
        // notebooks survived into the new run
        IOutguardEngine.Snapshot memory snapNew = engine.snapshot(player);
        assertEq(snapNew.nb[0], snapBefore.nb[0]);
        assertEq(snapNew.nb[1], snapBefore.nb[1]);
        assertEq(snapNew.nb[2], snapBefore.nb[2]);
        assertEq(snapNew.last6Len, 0, "last6 reset at the new run");
    }

    function ERC1967Utils_impl(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, ERC1967Utils.IMPLEMENTATION_SLOT))));
    }

    // ------------------------------------------------------------------ engine is Kernel-only

    function test_engineWritersRevertNotKernel_evenForTheOwner() public {
        _start();
        IOutguardEngine.Forecasts memory none;
        vm.expectRevert(OutguardEngine.NotKernel.selector);
        engine.begin(player, 1, 0, 0, 0);
        vm.expectRevert(OutguardEngine.NotKernel.selector);
        engine.step(player, 0, 1, none);
        vm.expectRevert(OutguardEngine.NotKernel.selector);
        engine.resume(player);
        vm.expectRevert(OutguardEngine.NotKernel.selector);
        engine.end(player);
        vm.prank(stranger);
        vm.expectRevert(OutguardEngine.NotKernel.selector);
        engine.end(player);
        assertEq(game.getRun(player).status, R.ACTIVE);
    }

    // ------------------------------------------------------------------ ownership + admin

    function test_admin_onlyOwner() public {
        vm.startPrank(stranger);
        vm.expectRevert(_own(stranger));
        game.setOpen(false);
        vm.expectRevert(_own(stranger));
        game.addEdition(1, EASY, 0, 1);
        vm.expectRevert(_own(stranger));
        game.setEditionOpen(0, false);
        vm.stopPrank();
        assertTrue(game.isOpen());
    }

    function test_ownership_twoStep() public {
        game.transferOwnership(stranger);
        assertEq(game.owner(), address(this), "still the old owner until accepted");
        assertEq(game.pendingOwner(), stranger);
        vm.prank(stranger);
        game.acceptOwnership();
        assertEq(game.owner(), stranger);
    }

    function test_layoutSlotIsErc7201() public pure {
        bytes32 id = keccak256("outguardx.kernel.v1");
        bytes32 slot = keccak256(abi.encode(uint256(id) - 1)) & ~bytes32(uint256(0xff));
        assertEq(slot, 0xc5285411a2d1a837c110a4d857f831cc12c5a960e6c9522d226ec155a9d38700);
    }

    // ------------------------------------------------------------------ editions

    function test_edition_addedClosed_startRevertsUntilOpened() public {
        uint16 id = game.addEdition(1, EASY, 0, 1);
        assertEq(id, 1);
        assertEq(game.editionCount(), 2);
        assertFalse(game.getEdition(1).open, "new editions start CLOSED");
        vm.prank(player);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.EditionClosed.selector, uint16(1)));
        game.startRun(sk, FAR, 1, prevRun(address(game)));
        game.setEditionOpen(1, true);
        vm.prank(player);
        game.startRun(sk, FAR, 1, prevRun(address(game)));
        assertEq(game.runEdition(player), 1);
        // the run plays on its edition: the commit hash domain carries editionId 1
        uint256 cb = _commit(0);
        vm.roll(cb + 2);
        vm.setBlockhash(cb + 1, keccak256("x"));
        vm.prank(player);
        game.reveal(player, 0, SALT);
        assertEq(game.getRun(player).turn, 1);
    }

    function test_edition_closingKeepsRunningRunsPlaying() public {
        _start(); // edition 0
        game.setEditionOpen(0, false);
        _play(0); // the run keeps its edition and plays on
        assertEq(game.getRun(player).turn, 1);
        address p2 = address(0xCAFE);
        vm.prank(p2);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.EditionClosed.selector, uint16(0)));
        game.startRun(address(0), 0, 0, prevRun(address(game)));
    }

    function test_edition_unknownReverts() public {
        vm.prank(player);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.NoEdition.selector, uint16(1)));
        game.startRun(sk, FAR, 1, prevRun(address(game)));
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.NoEdition.selector, uint16(1)));
        game.setEditionOpen(1, true);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.NoEdition.selector, uint16(1)));
        game.getEdition(1);
    }

    function test_edition_badRescuePolicyReverts() public {
        vm.expectRevert(OutguardKernel.BadEdition.selector);
        game.addEdition(1, EASY, 0, 2);
    }

    /// ids are uint16: 65535 editions after edition 0 fill the registry (ids 0..65535); one more reverts
    function test_edition_registryFullAt65536() public {
        vm.pauseGasMetering();
        for (uint256 i = 1; i < 65535; i++) game.addEdition(1, EASY, 0, 1);
        assertEq(game.editionCount(), 65535);
        uint16 last = game.addEdition(1, EASY, 0, 1); // id 65535 still fits
        assertEq(last, 65535);
        assertEq(game.editionCount(), 65536);
        vm.expectRevert(OutguardKernel.BadEdition.selector);
        game.addEdition(1, EASY, 0, 1);
        vm.resumeGasMetering();
    }

    // F2: rulesVersion and modeConfigHash are enforced, and the derived mode id is stored and passed to the Engine

    function test_edition_unsupportedRulesVersionReverts() public {
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.UnsupportedEdition.selector, uint16(2), EASY));
        game.addEdition(2, EASY, 0, 1);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.UnsupportedEdition.selector, uint16(0), EASY));
        game.addEdition(0, EASY, 0, 1);
    }

    function test_edition_unsupportedModeHashReverts() public {
        bytes32 hard = keccak256("outguardx.mode.hard.v1");
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.UnsupportedEdition.selector, uint16(1), hard));
        game.addEdition(1, hard, 0, 1);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.UnsupportedEdition.selector, uint16(1), bytes32(0)));
        game.addEdition(1, bytes32(0), 0, 1);
        assertEq(game.editionCount(), 1, "nothing was added");
    }

    /// house-vs-chips (brainsSetId) is independent of the difficulty mode: both flavours carry mode EASY (id 0)
    function test_edition_supportedStoresDerivedMode_brainsSeparateFromMode() public {
        uint16 house = game.addEdition(1, EASY, 0, 1);
        uint16 chips = game.addEdition(1, EASY, 5, 0);
        assertEq(game.getEdition(house).mode, 0);
        assertEq(game.getEdition(house).brainsSetId, 0);
        assertEq(game.getEdition(chips).mode, 0);
        assertEq(game.getEdition(chips).brainsSetId, 5);
        assertEq(game.getEdition(chips).modeConfigHash, EASY);
    }

    /// startRun passes the edition's stored mode to the Engine
    function test_edition_startRunPassesEditionModeToEngine() public {
        uint16 id = game.addEdition(1, EASY, 0, 1);
        game.setEditionOpen(id, true);
        vm.prank(player);
        game.startRun(sk, FAR, id, prevRun(address(game)));
        assertEq(engine.snapshot(player).mode, game.getEdition(id).mode);
    }

    function test_edition_chipsSetNotWiredYet() public {
        game.addEdition(1, EASY, 1, 1);
        game.setEditionOpen(1, true);
        vm.prank(player);
        vm.expectRevert(OutguardKernel.BrainsNotWired.selector);
        game.startRun(sk, FAR, 1, prevRun(address(game)));
    }
}

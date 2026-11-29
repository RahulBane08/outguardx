// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Test.sol";
import {KernelBase} from "./KernelBase.sol";
import {OutguardKernelV2, OutguardEngineV2} from "./OutguardKernelUUPS.t.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";
import {OutguardKernel} from "../src/OutguardKernel.sol";
import {OutguardEngine} from "../src/OutguardEngine.sol";
import {IOutguardEngine} from "../src/IOutguardEngine.sol";
import {IOutguardRescue, IRescueRun, RESCUE_PENDING} from "../src/IOutguardRescue.sol";
import {ridOf, turnOf, prevRun, untilOf} from "./RunIdOf.sol";

/// Rescue pause + accept/decline/finalise on the Kernel (ported from OutguardBribes.t.sol's rescue half; the money
/// module is replaced by a bare address that acts as the module). A "catch" is found by trying (legal move,
/// commit-block shift) pairs inside a snapshot and keeping the first that catches.
contract OutguardKernelRescueTest is KernelBase {
    bytes32 constant SALT = keccak256("salt");
    uint8 constant PENDING = 4;

    address player = address(0xBEEF);
    address key = address(0x5E55);
    address stranger = address(0xBAD);
    address module = address(0xB0B);

    uint8 catchMove; // a move that gives the 3rd catch at the setUp state, with the commit-block shift below
    uint256 catchSkip;

    function setUp() public {
        vm.roll(1000);
        _deployStack(address(this));
        game.setRescueModule(module);
        _startRun(player);
        _driveTo(player, 2);
        // leave the Cell first (a catch sends the prisoner there), so a missing "room = 0" would show in the differential
        while (_run(player).room == 0) _step(player, false);
        (bool ok, uint8 mv, uint256 sk) = _findCatch(player, 96);
        require(ok, "setUp: no third catch found");
        catchMove = mv;
        catchSkip = sk;
    }

    // ------------------------------------------------------------------ helpers

    /// close the game and run out every window (closedAt + 400 < block; also past any pendingUntil)
    function _drainGame() internal {
        game.setOpen(false);
        vm.roll(vm.getBlockNumber() + 401);
        assertTrue(game.drained());
    }

    function _startRun(address p) internal {
        vm.prank(p);
        game.startRun(key, uint40(block.number + 100_000), 0, prevRun(address(game)));
    }

    function _commit(address p, uint8 move) internal {
        IRescueRun.Run memory r = game.getRun(p);
        bytes32 h = keccak256(abi.encode(p, r.runId, r.turn, move, SALT, block.chainid, address(game), game.runEdition(p)));
        vm.prank(p);
        game.commit(p, h, ridOf(address(game), p), turnOf(address(game), p));
    }

    function _doTurn(address p, uint8 move, uint256 skip) internal {
        vm.roll(vm.getBlockNumber() + skip);
        _commit(p, move);
        vm.roll(vm.getBlockNumber() + 2);
        vm.prank(p);
        game.reveal(p, move, SALT);
    }

    /// attempt i -> (the i-th legal move, shift i / nLegal)
    function _pick(address p, uint256 i) internal view returns (uint8 move, uint256 skip) {
        uint8 mask = game.legalMoves(p);
        uint8 n;
        for (uint8 m; m < 4; m++) {
            if ((mask >> m) & 1 == 1) n++;
        }
        uint256 want = i % n;
        skip = i / n;
        for (uint8 m; m < 4; m++) {
            if ((mask >> m) & 1 == 1) {
                if (want == 0) return (m, skip);
                want--;
            }
        }
        revert("no legal move");
    }

    /// first attempt whose turn catches; the state is rolled back either way
    function _findCatch(address p, uint256 maxTry) internal returns (bool, uint8, uint256) {
        uint8 pre = game.getRun(p).catches;
        uint256 blk = vm.getBlockNumber();
        for (uint256 i; i < maxTry; i++) {
            (uint8 mv, uint256 sk) = _pick(p, i);
            uint256 snap = vm.snapshotState();
            _doTurn(p, mv, sk);
            bool hit = game.getRun(p).catches > pre;
            vm.revertToState(snap);
            vm.roll(blk);
            if (hit) return (true, mv, sk);
        }
        return (false, 0, 0);
    }

    /// advance one turn and KEEP it: with `wantCatch` the first attempt that catches, else the first that stays ACTIVE
    /// and uncaught
    function _step(address p, bool wantCatch) internal {
        uint8 pre = game.getRun(p).catches;
        uint256 blk = vm.getBlockNumber();
        for (uint256 i; i < 400; i++) {
            (uint8 mv, uint256 sk) = _pick(p, i);
            uint256 snap = vm.snapshotState();
            _doTurn(p, mv, sk);
            IRescueRun.Run memory r = game.getRun(p);
            bool good = wantCatch ? r.catches > pre : (r.catches == pre && r.status == R.ACTIVE);
            if (good) return;
            vm.revertToState(snap);
            vm.roll(blk);
        }
        revert("no step found");
    }

    function _driveTo(address p, uint8 target) internal {
        while (game.getRun(p).catches < target) _step(p, true);
    }

    function _run(address p) internal view returns (IRescueRun.Run memory) {
        return game.getRun(p);
    }

    /// the player is PENDING after its 3rd catch
    function _pend() internal {
        _doTurn(player, catchMove, catchSkip);
        assertEq(_run(player).status, PENDING, "pending");
    }

    // ------------------------------------------------------------------ the offer

    function test_setUpState() public view {
        IRescueRun.Run memory r = _run(player);
        assertEq(r.catches, 2);
        assertEq(r.status, R.ACTIVE);
        assertLt(r.turn, 23);
        assertEq(game.rescueModule(), module);
        assertEq(RESCUE_PENDING, 4);
    }

    function test_offerOnThirdCatch() public {
        IRescueRun.Run memory pre = _run(player);
        vm.roll(vm.getBlockNumber() + catchSkip);
        _commit(player, catchMove);
        vm.roll(vm.getBlockNumber() + 2);
        vm.expectEmit(true, false, false, true, address(game));
        emit IOutguardRescue.RescueOffered(player, pre.runId, pre.turn, 3);
        vm.prank(player);
        game.reveal(player, catchMove, SALT);
        IRescueRun.Run memory r = _run(player);
        assertEq(r.status, PENDING);
        assertEq(r.catches, 3);
        assertEq(r.turn, pre.turn + 1);
        assertEq(game.pendingUntil(player), block.number + game.RESCUE_WINDOW());
        // the Engine holds the run as CAUGHT while the Kernel shows PENDING
        assertEq(engine.snapshot(player).s.status, R.CAUGHT, "engine: CAUGHT while pending");
    }

    /// the offer is logged BEFORE TurnResolved(status=CAUGHT) of the same tx; the offer turn is the pre-move turn
    function test_eventOrder_offerBeforeTurnResolved() public {
        uint8 preTurn = _run(player).turn;
        vm.roll(vm.getBlockNumber() + catchSkip);
        _commit(player, catchMove);
        vm.roll(vm.getBlockNumber() + 2);
        vm.recordLogs();
        vm.prank(player);
        game.reveal(player, catchMove, SALT);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        int256 iOffer = -1;
        int256 iRes = -1;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == IOutguardRescue.RescueOffered.selector) iOffer = int256(i);
            if (logs[i].topics[0] == OutguardKernel.TurnResolved.selector) {
                iRes = int256(i);
                (, uint8 turn,, uint8 status,,,,) =
                    abi.decode(logs[i].data, (uint32, uint8, uint8, uint8, uint8, uint8, uint8, uint256));
                assertEq(turn, preTurn);
                assertEq(status, R.CAUGHT);
            }
        }
        assertGe(iOffer, 0);
        assertGt(iRes, iOffer);
        (, uint8 offerTurn,) = abi.decode(logs[uint256(iOffer)].data, (uint32, uint8, uint8));
        assertEq(offerTurn, preTurn);
    }

    function test_noOfferOnCatches1And2() public {
        address p = address(0xCAFE);
        _startRun(p);
        _step(p, true);
        assertEq(_run(p).catches, 1);
        assertEq(_run(p).status, R.ACTIVE);
        assertEq(game.pendingUntil(p), 0);
        _step(p, true);
        assertEq(_run(p).catches, 2);
        assertEq(_run(p).status, R.ACTIVE);
        assertEq(game.pendingUntil(p), 0);
    }

    function test_noOfferWhenModuleUnset() public {
        _drainGame();
        game.setRescueModule(address(0));
        game.setOpen(true);
        // the roll moved the seeds: find a third catch again at the new block
        (bool ok, uint8 mv, uint256 sk) = _findCatch(player, 400);
        require(ok, "no third catch after drain");
        catchMove = mv;
        catchSkip = sk;
        _doTurn(player, catchMove, catchSkip);
        assertEq(_run(player).status, R.CAUGHT);
        assertEq(_run(player).catches, 3);
        assertEq(game.pendingUntil(player), 0);
    }

    /// edition rescuePolicy 0 = catches always end the run, even with a module set
    function test_noOfferWhenEditionPolicyOff() public {
        game.addEdition(1, game.MODE_EASY_HASH(), 0, 0);
        game.setEditionOpen(1, true);
        // seeds depend on the player, so drive a fresh player to its own third catch on edition 1
        address p = address(0xCAFE);
        vm.prank(p);
        game.startRun(key, uint40(block.number + 100_000), 1, prevRun(address(game)));
        _driveTo(p, 2);
        while (_run(p).room == 0) _step(p, false);
        (bool ok, uint8 mv, uint256 sk) = _findCatch(p, 400);
        require(ok, "no third catch on edition 1");
        _doTurn(p, mv, sk);
        IRescueRun.Run memory r = _run(p);
        assertEq(r.catches, 3);
        assertEq(r.status, R.CAUGHT, "policy 0: the catch ends the run");
        assertEq(game.pendingUntil(p), 0);
    }

    function test_noOfferOnForfeit() public {
        _commit(player, catchMove);
        vm.roll(vm.getBlockNumber() + 201);
        game.forfeit(player, ridOf(address(game), player));
        assertEq(_run(player).status, R.CAUGHT);
        assertEq(game.pendingUntil(player), 0);
    }

    function test_noOfferOnFinalTurn() public {
        // play on quietly to turn 23 (the last move), then catch on it: the run ends, no offer
        while (_run(player).turn < 23) _step(player, false);
        (bool ok, uint8 mv, uint256 sk) = _findCatch(player, 400);
        require(ok, "no catch on the final move");
        _doTurn(player, mv, sk);
        IRescueRun.Run memory r = _run(player);
        assertEq(r.turn, 24);
        assertEq(r.catches, 3);
        assertEq(r.status, R.CAUGHT);
        assertEq(game.pendingUntil(player), 0);
    }

    function test_offerOnSecondToLastMove() public {
        // caught on the move of turn 22 (new turn 23): one turn is still left, so the run IS offered
        while (_run(player).turn < 22) _step(player, false);
        (bool ok, uint8 mv, uint256 sk) = _findCatch(player, 400);
        require(ok, "no catch on turn 22");
        _doTurn(player, mv, sk);
        assertEq(_run(player).turn, 23);
        assertEq(_run(player).status, PENDING);
    }

    function test_noOfferOnEscape() public {
        _stepToEnd(R.ESCAPED);
        assertEq(_run(player).status, R.ESCAPED);
        assertEq(game.pendingUntil(player), 0);
    }

    function test_noOfferOnTimeout() public {
        _stepToEnd(R.TIMEOUT);
        assertEq(_run(player).status, R.TIMEOUT);
        assertEq(_run(player).turn, 24);
        assertEq(game.pendingUntil(player), 0);
    }

    /// advance without any catch until the run ends in `want` (ESCAPED prefers an escaping move; TIMEOUT refuses one)
    function _stepToEnd(uint8 want) internal {
        while (_run(player).status == R.ACTIVE) {
            uint8 pre = _run(player).catches;
            uint256 blk = vm.getBlockNumber();
            bool done;
            for (uint256 pass = want == R.ESCAPED ? 0 : 1; pass < 2 && !done; pass++) {
                for (uint256 i; i < 400 && !done; i++) {
                    (uint8 mv, uint256 sk) = _pick(player, i);
                    uint256 snap = vm.snapshotState();
                    _doTurn(player, mv, sk);
                    IRescueRun.Run memory r = _run(player);
                    bool ok = r.catches == pre
                        && (pass == 0 ? r.status == R.ESCAPED : (r.status == R.ACTIVE || r.status == R.TIMEOUT));
                    if (ok) {
                        done = true;
                    } else {
                        vm.revertToState(snap);
                        vm.roll(blk);
                    }
                }
            }
            require(done, "no step found");
        }
    }

    // ------------------------------------------------------------------ accept == the rules' non-terminal branch

    /// R.resolve updates its notebook argument in place: give each call its own copy
    function _cp(uint256[3] memory a) internal pure returns (uint256[3] memory c) {
        c = [a[0], a[1], a[2]];
    }

    function _cpS(R.State memory a) internal pure returns (R.State memory) {
        return abi.decode(abi.encode(a), (R.State));
    }

    function _snap(address p) internal view returns (IOutguardEngine.Snapshot memory) {
        return engine.snapshot(p);
    }

    /// DIFFERENTIAL on the Engine world. Same pre-state, move and seed: (3rd catch -> PENDING -> accept) must equal the
    /// rules' own NON-terminal catch resolved from the same position with catches=1 (-> 2), except `catches`; and the
    /// pause itself must equal the rules' TERMINAL catch (catches=2 -> 3).
    function test_differential_acceptEqualsNonTerminalCatch() public {
        IOutguardEngine.Snapshot memory pre = _snap(player);
        vm.roll(vm.getBlockNumber() + catchSkip);
        _commit(player, catchMove);
        vm.roll(vm.getBlockNumber() + 2);
        vm.recordLogs();
        vm.prank(player);
        game.reveal(player, catchMove, SALT);
        uint256 seed;
        {
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 i; i < logs.length; i++) {
                if (logs[i].topics[0] == OutguardKernel.TurnResolved.selector) {
                    (,,,,,,, seed) =
                        abi.decode(logs[i].data, (uint32, uint8, uint8, uint8, uint8, uint8, uint8, uint256));
                }
            }
        }
        assertTrue(seed != 0);
        assertEq(_run(player).status, PENDING);

        // the rules from the same position: terminal branch (catches 2 -> 3)
        (R.State memory term,,) = R.resolve(_cpS(pre.s), _cp(pre.nb), catchMove, seed);
        assertEq(term.status, R.CAUGHT);
        assertEq(keccak256(abi.encode(_snap(player).s)), keccak256(abi.encode(term)), "paused world == terminal catch");

        // the rules from the same position with catches=1: NON-terminal branch (catches 1 -> 2)
        R.State memory s = _cpS(pre.s);
        s.catches = 1;
        (R.State memory non,,) = R.resolve(s, _cp(pre.nb), catchMove, seed);
        assertEq(non.status, R.ACTIVE);
        assertEq(non.catches, 2);
        non.catches = 3; // the one allowed difference: the streak count stays at 3

        vm.prank(module);
        game.acceptRescue(player);
        assertEq(_run(player).status, R.ACTIVE);
        assertEq(keccak256(abi.encode(_snap(player).s)), keccak256(abi.encode(non)), "accepted == non-terminal except catches");
        assertEq(_snap(player).s.room, 0);
        assertEq(_snap(player).s.pos2, R.G2_HOME);
        assertEq(game.pendingUntil(player), 0);
    }

    // ------------------------------------------------------------------ accept

    function test_acceptRescue_onlyModule() public {
        _pend();
        vm.prank(player);
        vm.expectRevert(OutguardKernel.NotRescueModule.selector);
        game.acceptRescue(player);
        vm.prank(stranger);
        vm.expectRevert(OutguardKernel.NotRescueModule.selector);
        game.acceptRescue(player);
        // with the module switched off nobody can accept (module 0); the change itself needs drained (F1)
        _drainGame();
        game.setRescueModule(address(0));
        vm.expectRevert(OutguardKernel.NotRescueModule.selector);
        game.acceptRescue(player);
    }

    function test_acceptRescue_needsPending() public {
        vm.prank(module);
        vm.expectRevert(OutguardKernel.NotPending.selector);
        game.acceptRescue(player); // ACTIVE
        _pend();
        vm.prank(player);
        game.declineRescue(player, ridOf(address(game), player), untilOf(address(game), player));
        vm.prank(module);
        vm.expectRevert(OutguardKernel.NotPending.selector);
        game.acceptRescue(player); // CAUGHT
    }

    function test_windowEdges() public {
        _pend();
        uint256 until = game.pendingUntil(player);
        // pendingUntil itself: accept works
        uint256 snap = vm.snapshotState();
        vm.roll(until);
        vm.prank(module);
        game.acceptRescue(player);
        assertEq(_run(player).status, R.ACTIVE);
        vm.revertToState(snap);
        // pendingUntil + 1: expired, accept reverts, anyone can finalise
        vm.roll(until + 1);
        vm.prank(module);
        vm.expectRevert(OutguardKernel.RescueExpired.selector);
        game.acceptRescue(player);
        assertEq(_run(player).status, PENDING);
        vm.prank(stranger);
        game.declineRescue(player, ridOf(address(game), player), untilOf(address(game), player));
        assertEq(_run(player).status, R.CAUGHT);
    }

    function test_playsOnAfterAccept() public {
        _pend();
        vm.prank(module);
        game.acceptRescue(player);
        // kernel and engine agree again
        assertEq(engine.snapshot(player).s.status, R.ACTIVE);
        uint8 t = _run(player).turn;
        _step(player, false);
        assertEq(_run(player).turn, t + 1);
    }

    function test_setRescueModule_onlyOwner() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", stranger));
        game.setRescueModule(stranger);
        _drainGame();
        game.setRescueModule(address(0x1234));
        assertEq(game.rescueModule(), address(0x1234));
    }

    // ------------------------------------------------------------------ F1: module changes need drained()

    function test_setRescueModule_duringPendingOfferReverts_NotDrained() public {
        _pend();
        vm.expectRevert(OutguardKernel.NotDrained.selector);
        game.setRescueModule(address(0x1234));
        assertEq(game.rescueModule(), module, "unchanged: the offer is still the old module's to accept");
        vm.prank(module);
        game.acceptRescue(player);
        // closed but windows still running: still refused
        game.setOpen(false);
        vm.expectRevert(OutguardKernel.NotDrained.selector);
        game.setRescueModule(address(0x1234));
    }

    function test_setRescueModule_afterDrainOk() public {
        _pend();
        _drainGame();
        game.setRescueModule(address(0x1234));
        assertEq(game.rescueModule(), address(0x1234));
    }

    /// a fresh deploy: the first wiring is free (game open, nothing drained), the second is not
    function test_setRescueModule_firstSetFreeThenGated() public {
        _deployStack(address(this));
        assertEq(game.rescueModule(), address(0));
        game.setRescueModule(module);
        assertEq(game.rescueModule(), module);
        vm.expectRevert(OutguardKernel.NotDrained.selector);
        game.setRescueModule(address(0x1234));
        // setting it to 0 the first time also counts as "set": it cannot be changed freely afterwards
        _deployStack(address(this));
        game.setRescueModule(address(0));
        vm.expectRevert(OutguardKernel.NotDrained.selector);
        game.setRescueModule(module);
    }

    // ------------------------------------------------------------------ F3: drain e2e (commit open at closing)

    /// commit in the SAME block C as setOpen(false), reveal at C+200 (last revealable block) catches -> offer until C+400.
    /// upgrade at C+400 reverts NotDrained, at C+401 ok; rescue accept at C+400 still ok.
    function test_drainE2E_lastBlockRevealCatch_offerUntilC400() public {
        uint256 c = vm.getBlockNumber() + catchSkip;
        vm.roll(c);
        _commit(player, catchMove);
        game.setOpen(false);
        assertEq(game.closedAt(), c);
        vm.roll(c + 200);
        vm.prank(player);
        game.reveal(player, catchMove, SALT); // reveal works while closed
        assertEq(_run(player).status, PENDING, "pending");
        assertEq(game.pendingUntil(player), c + 400);
        address v2k = address(new OutguardKernelV2());
        address v2e = address(new OutguardEngineV2());
        vm.roll(c + 400);
        assertFalse(game.drained());
        uint256 snap = vm.snapshotState();
        vm.prank(module);
        game.acceptRescue(player); // still inside the window at C+400
        assertEq(_run(player).status, R.ACTIVE);
        vm.revertToState(snap);
        vm.expectRevert(OutguardKernel.NotDrained.selector);
        game.upgradeToAndCall(v2k, "");
        vm.expectRevert(OutguardEngine.NotDrained.selector);
        engine.upgradeToAndCall(v2e, "");
        vm.roll(c + 401);
        assertTrue(game.drained());
        game.upgradeToAndCall(v2k, "");
        engine.upgradeToAndCall(v2e, "");
        // the window has run out exactly when the upgrade opened
        vm.prank(module);
        vm.expectRevert(OutguardKernel.RescueExpired.selector);
        game.acceptRescue(player);
    }

    // ------------------------------------------------------------------ F4: an expired PENDING record survives the upgrade

    function test_upgrade_expiredPendingFinalisedAfterUpgrade() public {
        _pend();
        uint32 id = _run(player).runId;
        _drainGame();
        address v2k = address(new OutguardKernelV2());
        address v2e = address(new OutguardEngineV2());
        game.upgradeToAndCall(v2k, "");
        engine.upgradeToAndCall(v2e, "");
        assertEq(_run(player).status, PENDING, "still PENDING in storage after the upgrade");
        uint256 snap = vm.snapshotState();
        // path A: anyone finalises it (window expired)
        vm.prank(stranger);
        game.declineRescue(player, ridOf(address(game), player), untilOf(address(game), player));
        assertEq(_run(player).status, R.CAUGHT);
        assertEq(game.pendingUntil(player), 0);
        vm.revertToState(snap);
        // path B: the player's next startRun finalises it and begins run id + 1
        game.setOpen(true);
        vm.prank(player);
        game.startRun(key, uint40(block.number + 1000), 0, prevRun(address(game)));
        assertEq(_run(player).runId, id + 1);
        assertEq(_run(player).status, R.ACTIVE);
    }

    // ------------------------------------------------------------------ decline

    function test_declineByPlayerAndKey() public {
        _pend();
        uint256 snap = vm.snapshotState();
        vm.expectEmit(true, false, false, true, address(game));
        emit IOutguardRescue.RescueDeclined(player, 1, false);
        vm.prank(player);
        game.declineRescue(player, ridOf(address(game), player), untilOf(address(game), player));
        assertEq(_run(player).status, R.CAUGHT);
        assertEq(game.pendingUntil(player), 0);
        vm.revertToState(snap);
        vm.prank(key);
        game.declineRescue(player, ridOf(address(game), player), untilOf(address(game), player));
        assertEq(_run(player).status, R.CAUGHT);
    }

    function test_declineByStrangerOnlyAfterWindow() public {
        _pend();
        uint256 until = game.pendingUntil(player);
        vm.roll(until);
        vm.prank(stranger);
        vm.expectRevert(OutguardKernel.NotAuthorized.selector);
        game.declineRescue(player, ridOf(address(game), player), untilOf(address(game), player));
        vm.roll(until + 1);
        vm.expectEmit(true, false, false, true, address(game));
        emit IOutguardRescue.RescueDeclined(player, 1, true);
        vm.prank(stranger);
        game.declineRescue(player, ridOf(address(game), player), untilOf(address(game), player));
        assertEq(_run(player).status, R.CAUGHT);
    }

    function test_declineNeedsPending() public {
        vm.prank(player);
        vm.expectRevert(OutguardKernel.NotPending.selector);
        game.declineRescue(player, ridOf(address(game), player), untilOf(address(game), player)); // ACTIVE
        _pend();
        vm.prank(player);
        game.declineRescue(player, ridOf(address(game), player), untilOf(address(game), player));
        vm.prank(player);
        vm.expectRevert(OutguardKernel.NotPending.selector);
        game.declineRescue(player, ridOf(address(game), player), untilOf(address(game), player)); // CAUGHT: a second decline must not do anything
        vm.prank(stranger);
        vm.expectRevert(OutguardKernel.NotPending.selector);
        game.declineRescue(address(0x777), ridOf(address(game), address(0x777)), untilOf(address(game), address(0x777))); // never started
    }

    function test_moduleSwitchedOffWhilePending_playerCanStillDecline() public {
        _pend();
        _drainGame(); // changing the module with an offer outstanding reverts; only after the drain is it allowed
        game.setRescueModule(address(0));
        vm.prank(player);
        game.declineRescue(player, ridOf(address(game), player), untilOf(address(game), player));
        assertEq(_run(player).status, R.CAUGHT);
    }

    // ------------------------------------------------------------------ startRun / commit while pending

    function test_startRunDuringPendingReverts() public {
        _pend();
        vm.prank(player);
        vm.expectRevert(OutguardKernel.RunPending.selector);
        game.startRun(address(0), 0, 0, prevRun(address(game)));
        vm.roll(game.pendingUntil(player));
        vm.prank(player);
        vm.expectRevert(OutguardKernel.RunPending.selector);
        game.startRun(address(0), 0, 0, prevRun(address(game)));
        assertEq(_run(player).status, PENDING);
    }

    function test_startRunAfterWindowFinalisesThenStarts() public {
        _pend();
        vm.roll(game.pendingUntil(player) + 1);
        vm.expectEmit(true, false, false, true, address(game));
        emit IOutguardRescue.RescueDeclined(player, 1, true);
        vm.prank(player);
        game.startRun(address(0), 0, 0, prevRun(address(game)));
        IRescueRun.Run memory r = _run(player);
        assertEq(r.runId, 2);
        assertEq(r.status, R.ACTIVE);
        assertEq(r.catches, 0);
        assertEq(game.pendingUntil(player), 0);
    }

    function test_startRunAfterDeclineWorks() public {
        _pend();
        vm.prank(player);
        game.declineRescue(player, ridOf(address(game), player), untilOf(address(game), player));
        _startRun(player);
        assertEq(_run(player).runId, 2);
    }

    /// DRAIN: a closed game still lets pending rescues finish (accept) or end (decline); play itself is shut
    function test_closedGame_rescueAcceptAndDeclineStillWork() public {
        _pend();
        uint256 snap = vm.snapshotState();
        game.setOpen(false);
        vm.prank(module);
        game.acceptRescue(player);
        assertEq(_run(player).status, R.ACTIVE);
        // a rescued run is ACTIVE but cannot commit while closed; it resumes after reopening
        vm.prank(player);
        vm.expectRevert(OutguardKernel.GameClosed.selector);
        game.commit(player, bytes32(uint256(1)), ridOf(address(game), player), turnOf(address(game), player));
        vm.revertToState(snap);
        game.setOpen(false);
        vm.prank(player);
        game.declineRescue(player, ridOf(address(game), player), untilOf(address(game), player));
        assertEq(_run(player).status, R.CAUGHT);
    }

    function test_commitDuringPendingReverts() public {
        _pend();
        vm.prank(player);
        vm.expectRevert(OutguardKernel.NoActiveRun.selector);
        game.commit(player, bytes32(uint256(1)), ridOf(address(game), player), turnOf(address(game), player));
        assertEq(game.legalMoves(player), 0);
    }
}

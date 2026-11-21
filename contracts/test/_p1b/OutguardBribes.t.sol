// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, Vm, console2} from "forge-std/Test.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";
import {OutguardX} from "../src/OutguardX.sol";
import {OutguardChips} from "../src/OutguardChips.sol";
import {OutguardRescuable} from "../src/OutguardRescuable.sol";
import {OutguardBribes} from "../src/OutguardBribes.sol";
import {IOutguardRescue, IRescueRun, RESCUE_PENDING} from "../src/IOutguardRescue.sol";
import {GuardBrains} from "../src/GuardBrains.sol";
import {MockBeacon} from "./mocks/MockBeacon.sol";
import {EchoCPU, EncoderM0Echo0, EncoderM0Echo1, EncoderM0Echo2} from "./OutguardChips.t.sol";

contract Sink {
    receive() external payable {}
}

contract NoReceive {}

/// Rescue offer + OutguardBribes. The chips game is driven with the echo mocks of OutguardChips.t.sol; a "catch" is
/// found by trying (legal move, commit-block shift) pairs inside a snapshot and keeping the first that catches.
contract OutguardBribesTest is Test {
    uint256 constant EVAL_GAS = 10_500_000;
    uint256 constant SETTLE_RESERVE = 700_000;
    bytes32 constant SALT = keccak256("salt");
    address constant IMPL = 0x977f217887E085D298Cb3819cDAD5A0ee35F29B2;
    uint256 constant BASE = 1e14;
    uint8 constant PENDING = 4;

    EchoCPU cpu;
    MockBeacon beacon;
    GuardBrains brains;
    OutguardChips chips;
    OutguardBribes bribes;
    address player = address(0xBEEF);
    address key = address(0x5E55);
    address stranger = address(0xBAD);
    address treasury;

    uint8 catchMove; // a move that gives the 3rd catch at the setUp state, with the commit-block shift below
    uint256 catchSkip;

    function setUp() public {
        vm.roll(1000);
        vm.etch(IMPL, hex"6000");
        beacon = new MockBeacon(IMPL);
        cpu = new EchoCPU();
        cpu.add(1, 8, 100);
        cpu.add(2, 8, 100);
        cpu.add(3, 8, 100);
        address[3] memory e =
            [address(new EncoderM0Echo0()), address(new EncoderM0Echo1()), address(new EncoderM0Echo2())];
        brains = new GuardBrains(
            address(cpu), address(beacon), [uint256(1), 2, 3], e, [EVAL_GAS, EVAL_GAS, EVAL_GAS], SETTLE_RESERVE
        );
        chips = new OutguardChips(address(brains));
        treasury = address(new Sink());
        bribes = new OutguardBribes(address(chips), treasury, BASE);
        chips.setRescueModule(address(bribes));
        vm.deal(player, 1_000 ether);
        vm.deal(key, 1 ether);
        vm.deal(stranger, 1_000 ether);
        // player at the brink: run 1, catches 2, ACTIVE, and a known move that catches again
        _startRun(player, 0);
        _driveTo(player, 2);
        // leave the Cell first (a catch sends the prisoner there), so a missing "room = 0" would show in the differential
        while (_run(player).room == 0) _step(player, false);
        (bool ok, uint8 mv, uint256 sk) = _findCatch(player, 96);
        require(ok, "setUp: no third catch found");
        catchMove = mv;
        catchSkip = sk;
    }

    // ------------------------------------------------------------------ helpers

    function _startRun(address p, uint16 setId) internal {
        vm.prank(p);
        chips.startRun(key, uint40(block.number + 100_000), setId);
    }

    function _commit(address p, uint8 move) internal {
        OutguardX.Run memory r = chips.getRun(p);
        vm.prank(p);
        chips.commit(p, keccak256(abi.encode(p, r.runId, r.turn, move, SALT)));
    }

    function _doTurn(address p, uint8 move, uint256 skip) internal {
        vm.roll(vm.getBlockNumber() + skip);
        _commit(p, move);
        for (uint8 g; g < 3; g++) {
            vm.prank(p);
            chips.think(p, g);
        }
        vm.roll(vm.getBlockNumber() + 2);
        vm.prank(p);
        chips.reveal(p, move, SALT);
    }

    /// attempt i -> (the i-th legal move, shift i / nLegal)
    function _pick(address p, uint256 i) internal view returns (uint8 move, uint256 skip) {
        uint8 mask = chips.legalMoves(p);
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
        uint8 pre = chips.getRun(p).catches;
        uint256 blk = vm.getBlockNumber();
        for (uint256 i; i < maxTry; i++) {
            (uint8 mv, uint256 sk) = _pick(p, i);
            uint256 snap = vm.snapshotState();
            _doTurn(p, mv, sk);
            bool hit = chips.getRun(p).catches > pre;
            vm.revertToState(snap);
            vm.roll(blk);
            if (hit) return (true, mv, sk);
        }
        return (false, 0, 0);
    }

    /// advance one turn and KEEP it: with `wantCatch` the first attempt that catches, else the first that stays ACTIVE
    /// and uncaught
    function _step(address p, bool wantCatch) internal {
        uint8 pre = chips.getRun(p).catches;
        uint256 blk = vm.getBlockNumber();
        for (uint256 i; i < 400; i++) {
            (uint8 mv, uint256 sk) = _pick(p, i);
            uint256 snap = vm.snapshotState();
            _doTurn(p, mv, sk);
            OutguardX.Run memory r = chips.getRun(p);
            bool good = wantCatch ? r.catches > pre : (r.catches == pre && r.status == R.ACTIVE);
            if (good) return;
            vm.revertToState(snap);
            vm.roll(blk);
        }
        revert("no step found");
    }

    function _driveTo(address p, uint8 target) internal {
        while (chips.getRun(p).catches < target) _step(p, true);
    }

    function _run(address p) internal view returns (OutguardX.Run memory) {
        return chips.getRun(p);
    }

    /// the player is PENDING after its 3rd catch
    function _pend() internal {
        _doTurn(player, catchMove, catchSkip);
        assertEq(_run(player).status, PENDING, "pending");
    }

    function _pay(address p, uint256 v) internal {
        vm.prank(p);
        bribes.pay{value: v}(p);
    }

    // ------------------------------------------------------------------ D: the offer

    function test_setUpState() public view {
        OutguardX.Run memory r = _run(player);
        assertEq(r.catches, 2);
        assertEq(r.status, R.ACTIVE);
        assertLt(r.turn, 23);
        assertEq(chips.rescueModule(), address(bribes));
        assertEq(RESCUE_PENDING, 4);
    }

    function test_offerOnThirdCatch() public {
        OutguardX.Run memory pre = _run(player);
        vm.roll(vm.getBlockNumber() + catchSkip);
        _commit(player, catchMove);
        for (uint8 g; g < 3; g++) {
            vm.prank(player);
            chips.think(player, g);
        }
        vm.roll(vm.getBlockNumber() + 2);
        vm.expectEmit(true, false, false, true, address(chips));
        emit IOutguardRescue.RescueOffered(player, pre.runId, pre.turn, 3);
        vm.prank(player);
        chips.reveal(player, catchMove, SALT);
        OutguardX.Run memory r = _run(player);
        assertEq(r.status, PENDING);
        assertEq(r.catches, 3);
        assertEq(r.turn, pre.turn + 1);
        assertEq(chips.pendingUntil(player), block.number + chips.RESCUE_WINDOW());
    }

    /// C5: the offer is logged BEFORE TurnResolved(status=CAUGHT) of the same tx; the offer turn is the pre-move turn
    function test_eventOrder_offerBeforeTurnResolved() public {
        uint8 preTurn = _run(player).turn;
        vm.roll(vm.getBlockNumber() + catchSkip);
        _commit(player, catchMove);
        for (uint8 g; g < 3; g++) {
            vm.prank(player);
            chips.think(player, g);
        }
        vm.roll(vm.getBlockNumber() + 2);
        vm.recordLogs();
        vm.prank(player);
        chips.reveal(player, catchMove, SALT);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        int256 iOffer = -1;
        int256 iRes = -1;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == IOutguardRescue.RescueOffered.selector) iOffer = int256(i);
            if (logs[i].topics[0] == OutguardX.TurnResolved.selector) {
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
        vm.deal(p, 1 ether);
        _startRun(p, 0);
        _step(p, true);
        assertEq(_run(p).catches, 1);
        assertEq(_run(p).status, R.ACTIVE);
        assertEq(chips.pendingUntil(p), 0);
        _step(p, true);
        assertEq(_run(p).catches, 2);
        assertEq(_run(p).status, R.ACTIVE);
        assertEq(chips.pendingUntil(p), 0);
    }

    function test_noOfferWhenModuleUnset() public {
        chips.setRescueModule(address(0));
        _doTurn(player, catchMove, catchSkip);
        assertEq(_run(player).status, R.CAUGHT);
        assertEq(_run(player).catches, 3);
        assertEq(chips.pendingUntil(player), 0);
    }

    function test_noOfferOnForfeit() public {
        _commit(player, catchMove);
        vm.roll(vm.getBlockNumber() + 201);
        chips.forfeit(player);
        assertEq(_run(player).status, R.CAUGHT);
        assertEq(chips.pendingUntil(player), 0);
    }

    function test_noOfferOnFinalTurn() public {
        // play on quietly to turn 23 (the last move), then catch on it: the run ends, no offer
        while (_run(player).turn < 23) _step(player, false);
        (bool ok, uint8 mv, uint256 sk) = _findCatch(player, 400);
        require(ok, "no catch on the final move");
        _doTurn(player, mv, sk);
        OutguardX.Run memory r = _run(player);
        assertEq(r.turn, 24);
        assertEq(r.catches, 3);
        assertEq(r.status, R.CAUGHT);
        assertEq(chips.pendingUntil(player), 0);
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
        assertEq(chips.pendingUntil(player), 0);
        assertEq(address(bribes).balance, 0);
    }

    function test_noOfferOnTimeout() public {
        _stepToEnd(R.TIMEOUT);
        assertEq(_run(player).status, R.TIMEOUT);
        assertEq(_run(player).turn, 24);
        assertEq(chips.pendingUntil(player), 0);
        assertEq(address(bribes).balance, 0);
    }

    /// advance without any catch until the run ends in `want` (ESCAPED prefers an escaping move; TIMEOUT refuses one)
    function _stepToEnd(uint8 want) internal {
        while (_run(player).status == R.ACTIVE) {
            uint8 pre = _run(player).catches;
            uint256 blk = vm.getBlockNumber();
            bool done;
            // pass 0: for ESCAPED only an escaping move; pass 1: any uncaught move that is not an escape
            for (uint256 pass = want == R.ESCAPED ? 0 : 1; pass < 2 && !done; pass++) {
                for (uint256 i; i < 400 && !done; i++) {
                    (uint8 mv, uint256 sk) = _pick(player, i);
                    uint256 snap = vm.snapshotState();
                    _doTurn(player, mv, sk);
                    OutguardX.Run memory r = _run(player);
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

    // ------------------------------------------------------------------ D: accept == the rules' non-terminal branch

    function _fromState(R.State memory s) internal pure returns (OutguardX.Run memory r) {
        r.room = s.room;
        r.hist = s.hist;
        r.turn = s.turn;
        r.catches = s.catches;
        r.alert = s.alert;
        r.lock = s.lock;
        r.stun = s.stun1 | (s.stun2 << 1) | (s.stun3 << 2);
        r.pos1 = s.pos1;
        r.pos2 = s.pos2;
        r.pos3 = s.pos3;
        r.w1 = s.w1;
        r.w3 = s.w3;
        r.status = s.status;
        r.opening = s.opening;
        r.last4Len = s.last4Len;
        r.last4 = s.l0 | (s.l1 << 2) | (s.l2 << 4) | (s.l3 << 6);
    }

    function _toState(OutguardX.Run memory r) internal pure returns (R.State memory s) {
        s.room = r.room;
        s.hist = r.hist;
        s.turn = r.turn;
        s.catches = r.catches;
        s.alert = r.alert;
        s.lock = r.lock;
        s.stun1 = r.stun & 1;
        s.stun2 = (r.stun >> 1) & 1;
        s.stun3 = (r.stun >> 2) & 1;
        s.pos1 = r.pos1;
        s.pos2 = r.pos2;
        s.pos3 = r.pos3;
        s.w1 = r.w1;
        s.w3 = r.w3;
        s.status = r.status;
        s.opening = r.opening;
        s.last4Len = r.last4Len;
        s.l0 = r.last4 & 3;
        s.l1 = (r.last4 >> 2) & 3;
        s.l2 = (r.last4 >> 4) & 3;
        s.l3 = (r.last4 >> 6) & 3;
    }

    /// DIFFERENTIAL. Same pre-state, move and seed: (3rd catch -> PENDING -> pay) must equal the rules' own NON-terminal
    /// catch resolved from the same position with catches=1 (-> 2), except `catches`; and PENDING itself must equal the
    /// rules' TERMINAL catch (catches=2 -> 3) except `status`.
    function test_differential_acceptEqualsNonTerminalCatch() public {
        OutguardX.Run memory pre = _run(player);
        (uint256 g1, uint256 g2, uint256 g3) = chips.getNotebooks(player);
        uint256[3] memory nb = [g1, g2, g3];

        vm.roll(vm.getBlockNumber() + catchSkip);
        _commit(player, catchMove);
        for (uint8 g; g < 3; g++) {
            vm.prank(player);
            chips.think(player, g);
        }
        (, uint8[3] memory top, uint8[3] memory second, uint8[3] memory conf) = chips.getForecasts(player);
        vm.roll(vm.getBlockNumber() + 2);
        vm.recordLogs();
        vm.prank(player);
        chips.reveal(player, catchMove, SALT);
        uint256 seed;
        {
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 i; i < logs.length; i++) {
                if (logs[i].topics[0] == OutguardX.TurnResolved.selector) {
                    (,,,,,,, seed) =
                        abi.decode(logs[i].data, (uint32, uint8, uint8, uint8, uint8, uint8, uint8, uint256));
                }
            }
        }
        assertTrue(seed != 0);
        OutguardX.Run memory paused = _run(player);
        assertEq(paused.status, PENDING);

        // the rules from the same position: terminal branch (catches 2 -> 3)
        R.State memory s = _toState(pre);
        (R.State memory term,,) = R.resolveWithChips(s, nb, catchMove, seed, top, second, conf);
        assertEq(term.status, R.CAUGHT);
        OutguardX.Run memory expTerm = _fromState(term);
        expTerm.started = true;
        expTerm.runId = pre.runId;
        expTerm.brainsSet = pre.brainsSet;
        expTerm.status = PENDING; // the only difference
        assertEq(keccak256(abi.encode(paused)), keccak256(abi.encode(expTerm)), "pending == terminal except status");

        // the rules from the same position with catches=1: NON-terminal branch (catches 1 -> 2)
        s.catches = 1;
        (R.State memory non,,) = R.resolveWithChips(s, nb, catchMove, seed, top, second, conf);
        assertEq(non.status, R.ACTIVE);
        assertEq(non.catches, 2);
        OutguardX.Run memory expNon = _fromState(non);
        expNon.started = true;
        expNon.runId = pre.runId;
        expNon.brainsSet = pre.brainsSet;
        expNon.catches = 3; // the one allowed difference: the streak count stays at 3
        _pay(player, BASE);
        OutguardX.Run memory accepted = _run(player);
        assertEq(
            keccak256(abi.encode(accepted)), keccak256(abi.encode(expNon)), "accepted == non-terminal except catches"
        );
        assertEq(accepted.room, 0);
        assertEq(accepted.pos2, R.G2_HOME);
        assertEq(chips.pendingUntil(player), 0);
    }

    // ------------------------------------------------------------------ D: pricing

    function test_priceDoublesAndResetsPerRun() public {
        _pend();
        assertEq(bribes.price(player), BASE);
        _pay(player, BASE);
        assertEq(bribes.price(player), 2 * BASE);
        // catch again in the same run
        (bool ok, uint8 mv, uint256 sk) = _findCatch(player, 400);
        require(ok);
        _doTurn(player, mv, sk);
        assertEq(_run(player).status, PENDING);
        _pay(player, 2 * BASE);
        assertEq(bribes.price(player), 4 * BASE);
        assertEq(bribes.used(player, 1), 2);
        (ok, mv, sk) = _findCatch(player, 400);
        require(ok);
        _doTurn(player, mv, sk);
        assertEq(_run(player).status, PENDING);
        _pay(player, 4 * BASE);
        assertEq(bribes.used(player, 1), 3);
        // a new run starts again at 1x: end this run by forfeit, then rerun to the third catch
        _commit(player, 0);
        vm.roll(vm.getBlockNumber() + 201);
        chips.forfeit(player);
        _startRun(player, 0);
        assertEq(_run(player).runId, 2);
        assertEq(bribes.price(player), BASE);
        _driveTo(player, 3);
        assertEq(_run(player).status, PENDING);
        _pay(player, BASE);
        assertEq(bribes.used(player, 2), 1);
        assertEq(bribes.price(player), 2 * BASE);
    }

    function test_wrongValueReverts() public {
        _pend();
        vm.startPrank(player);
        vm.expectRevert(abi.encodeWithSelector(OutguardBribes.WrongPrice.selector, BASE, BASE - 1));
        bribes.pay{value: BASE - 1}(player);
        vm.expectRevert(abi.encodeWithSelector(OutguardBribes.WrongPrice.selector, BASE, BASE + 1));
        bribes.pay{value: BASE + 1}(player);
        vm.expectRevert(abi.encodeWithSelector(OutguardBribes.WrongPrice.selector, BASE, 0));
        bribes.pay(player);
        vm.stopPrank();
        assertEq(_run(player).status, PENDING);
        assertEq(address(bribes).balance, 0);
    }

    function testFuzz_wrongValueReverts(uint256 v) public {
        vm.assume(v != BASE && v <= 1_000 ether);
        _pend();
        vm.prank(player);
        vm.expectRevert(abi.encodeWithSelector(OutguardBribes.WrongPrice.selector, BASE, v));
        bribes.pay{value: v}(player);
    }

    function test_secondBribeNeedsDoublePrice() public {
        _pend();
        _pay(player, BASE);
        (bool ok, uint8 mv, uint256 sk) = _findCatch(player, 400);
        require(ok);
        _doTurn(player, mv, sk);
        vm.prank(player);
        vm.expectRevert(abi.encodeWithSelector(OutguardBribes.WrongPrice.selector, 2 * BASE, BASE));
        bribes.pay{value: BASE}(player);
    }

    /// C1: the quote shown at offer is exactly what pay() accepts, and nothing can change the base price
    function test_quoteAtOfferEqualsPayAndPriceIsFixed() public {
        _pend();
        uint256 quote = bribes.price(player);
        assertEq(quote, BASE);
        // the owner has no way to reprice: no setter exists, basePrice is unchanged
        (bool ok,) = address(bribes).call(abi.encodeWithSignature("setBasePrice(uint256)", 10 * BASE));
        assertFalse(ok);
        assertEq(bribes.basePrice(), BASE);
        assertEq(bribes.price(player), quote);
        // paying exactly the quote works; 10x does not
        vm.prank(player);
        vm.expectRevert(abi.encodeWithSelector(OutguardBribes.WrongPrice.selector, quote, 10 * BASE));
        bribes.pay{value: 10 * BASE}(player);
        _pay(player, quote);
        assertEq(address(bribes).balance, quote);
        // the second offer of the run quotes base << 1, still from the same fixed base
        (bool hit, uint8 mv, uint256 sk) = _findCatch(player, 400);
        require(hit);
        _doTurn(player, mv, sk);
        assertEq(bribes.price(player), 2 * BASE);
        _pay(player, 2 * BASE);
    }

    function test_basePriceBounds() public {
        uint256 max = type(uint256).max >> 20;
        vm.expectRevert(OutguardBribes.BadPrice.selector);
        new OutguardBribes(address(chips), treasury, 0);
        vm.expectRevert(OutguardBribes.BadPrice.selector);
        new OutguardBribes(address(chips), treasury, max + 1);
        assertEq(new OutguardBribes(address(chips), treasury, max).basePrice(), max);
        assertEq(new OutguardBribes(address(chips), treasury, 1).basePrice(), 1);
        vm.expectRevert(OutguardBribes.ZeroAddress.selector);
        new OutguardBribes(address(0), treasury, 1);
        vm.expectRevert(OutguardBribes.ZeroAddress.selector);
        new OutguardBribes(address(chips), address(0), 1);
    }

    function _setUsed(address p, uint32 runId, uint8 n) internal {
        // slot of `used` (mapping) = 2: owner 0, treasury+season 1 (packed; basePrice is immutable)
        bytes32 outer = keccak256(abi.encode(p, uint256(2)));
        bytes32 slot = keccak256(abi.encode(uint256(runId), outer));
        vm.store(address(bribes), slot, bytes32(uint256(n)));
        assertEq(bribes.used(p, runId), n);
    }

    function test_usedCapAt21() public {
        _pend();
        _setUsed(player, 1, 21);
        vm.prank(player);
        vm.expectRevert(OutguardBribes.TooManyBribes.selector);
        bribes.pay{value: BASE}(player);
        // the 21st payment (used = 20) costs base << 20 and works
        _setUsed(player, 1, 20);
        uint256 top = BASE << 20;
        assertEq(bribes.price(player), top);
        vm.deal(player, top);
        _pay(player, top);
        assertEq(bribes.used(player, 1), 21);
    }

    // ------------------------------------------------------------------ D: access

    function test_payNeedsPending() public {
        // ACTIVE (no offer yet)
        vm.prank(player);
        vm.expectRevert(OutguardBribes.NotPending.selector);
        bribes.pay{value: BASE}(player);
        // CAUGHT (declined)
        _pend();
        vm.prank(player);
        chips.declineRescue(player);
        vm.prank(player);
        vm.expectRevert(OutguardBribes.NotPending.selector);
        bribes.pay{value: BASE}(player);
    }

    function test_noGifts_strangerCannotPay() public {
        _pend();
        vm.prank(stranger);
        vm.expectRevert(OutguardBribes.NotAuthorized.selector);
        bribes.pay{value: BASE}(player);
        assertEq(_run(player).status, PENDING);
    }

    function test_sessionKeyCanPay() public {
        _pend();
        vm.prank(key);
        bribes.pay{value: BASE}(player);
        assertEq(_run(player).status, R.ACTIVE);
    }

    function test_expiredOrOldRunKeyCannotPay() public {
        // key of the run, but expired
        vm.prank(player);
        chips.setSessionKey(key, uint40(block.number + 1000));
        _pend();
        vm.roll(vm.getBlockNumber() + 1001);
        vm.prank(key);
        vm.expectRevert(OutguardBribes.NotAuthorized.selector);
        bribes.pay{value: BASE}(player);
    }

    function test_keyExpiryBoundaryInclusive() public {
        _pend();
        uint256 until = chips.pendingUntil(player);
        vm.prank(player);
        chips.setSessionKey(key, uint40(until - 5));
        vm.roll(until - 5);
        vm.prank(key);
        bribes.pay{value: BASE}(player); // expiry block itself: ok
        // second offer: key now expired at the next block
        (bool ok, uint8 mv, uint256 sk) = _findCatch(player, 400);
        require(ok);
        _doTurn(player, mv, sk);
        vm.prank(key);
        vm.expectRevert(OutguardBribes.NotAuthorized.selector);
        bribes.pay{value: 2 * BASE}(player);
    }

    function test_keyOfOtherRunCannotPay() public {
        // run 2 gets a NEW key slot value bound to run 2; the OLD key (bound to run 1 and still stored) must fail
        address oldKey = address(0x01D);
        vm.deal(oldKey, 1 ether);
        vm.prank(player);
        chips.setSessionKey(oldKey, uint40(block.number + 100_000));
        _commit(player, 0);
        vm.roll(vm.getBlockNumber() + 201);
        chips.forfeit(player);
        vm.prank(player);
        chips.startRun(address(0), 0, 0); // key slot untouched: oldKey stays stored, bound to run 1
        _driveTo(player, 3);
        assertEq(_run(player).status, PENDING);
        vm.prank(oldKey);
        vm.expectRevert(OutguardBribes.NotAuthorized.selector);
        bribes.pay{value: BASE}(player);
    }

    function test_acceptRescue_onlyModule() public {
        _pend();
        vm.prank(player);
        vm.expectRevert(OutguardRescuable.NotRescueModule.selector);
        chips.acceptRescue(player);
        vm.prank(stranger);
        vm.expectRevert(OutguardRescuable.NotRescueModule.selector);
        chips.acceptRescue(player);
        // with the module switched off nobody can accept (module 0)
        chips.setRescueModule(address(0));
        vm.expectRevert(OutguardRescuable.NotRescueModule.selector);
        chips.acceptRescue(player);
    }

    function test_acceptRescue_needsPending() public {
        vm.prank(address(bribes));
        vm.expectRevert(OutguardRescuable.NotPending.selector);
        chips.acceptRescue(player); // ACTIVE
        _pend();
        vm.prank(player);
        chips.declineRescue(player);
        vm.prank(address(bribes));
        vm.expectRevert(OutguardRescuable.NotPending.selector);
        chips.acceptRescue(player); // CAUGHT
    }

    function test_setRescueModule_onlyOwner() public {
        vm.prank(stranger);
        vm.expectRevert(OutguardChips.NotOwner.selector);
        chips.setRescueModule(stranger);
        chips.setRescueModule(address(0x1234));
        assertEq(chips.rescueModule(), address(0x1234));
    }

    // ------------------------------------------------------------------ D: window edges

    function test_windowEdges() public {
        _pend();
        uint256 until = chips.pendingUntil(player);
        // pendingUntil itself: pay works
        uint256 snap = vm.snapshotState();
        vm.roll(until);
        _pay(player, BASE);
        assertEq(_run(player).status, R.ACTIVE);
        vm.revertToState(snap);
        // pendingUntil + 1: expired, pay reverts, anyone can finalise
        vm.roll(until + 1);
        vm.prank(player);
        vm.expectRevert(OutguardRescuable.RescueExpired.selector);
        bribes.pay{value: BASE}(player);
        // the failed pay left no trace, BEFORE any decline
        assertEq(bribes.used(player, 1), 0);
        assertEq(bribes.seasonTotal(0), 0);
        assertEq(bribes.setTotal(0, 0), 0);
        assertEq(address(bribes).balance, 0);
        assertEq(_run(player).status, PENDING);
        vm.prank(stranger);
        chips.declineRescue(player);
        assertEq(_run(player).status, R.CAUGHT);
    }

    // ------------------------------------------------------------------ D: decline

    function test_declineByPlayerAndKey() public {
        _pend();
        uint256 snap = vm.snapshotState();
        vm.expectEmit(true, false, false, true, address(chips));
        emit IOutguardRescue.RescueDeclined(player, 1, false);
        vm.prank(player);
        chips.declineRescue(player);
        assertEq(_run(player).status, R.CAUGHT);
        assertEq(chips.pendingUntil(player), 0);
        vm.revertToState(snap);
        vm.prank(key);
        chips.declineRescue(player);
        assertEq(_run(player).status, R.CAUGHT);
    }

    function test_declineByStrangerOnlyAfterWindow() public {
        _pend();
        uint256 until = chips.pendingUntil(player);
        vm.roll(until);
        vm.prank(stranger);
        vm.expectRevert(OutguardX.NotAuthorized.selector);
        chips.declineRescue(player);
        vm.roll(until + 1);
        vm.expectEmit(true, false, false, true, address(chips));
        emit IOutguardRescue.RescueDeclined(player, 1, true);
        vm.prank(stranger);
        chips.declineRescue(player);
        assertEq(_run(player).status, R.CAUGHT);
    }

    function test_declineNeedsPending() public {
        vm.prank(player);
        vm.expectRevert(OutguardRescuable.NotPending.selector);
        chips.declineRescue(player); // ACTIVE
        _pend();
        vm.prank(player);
        chips.declineRescue(player);
        vm.prank(player);
        vm.expectRevert(OutguardRescuable.NotPending.selector);
        chips.declineRescue(player); // CAUGHT: a second decline must not do anything
        vm.prank(stranger);
        vm.expectRevert(OutguardRescuable.NotPending.selector);
        chips.declineRescue(address(0x777)); // never started
    }

    function test_declineRaceFirstWins() public {
        _pend();
        vm.prank(player);
        chips.declineRescue(player);
        vm.prank(player);
        vm.expectRevert(OutguardRescuable.NotPending.selector);
        bribes.pay{value: BASE}(player);
        assertEq(address(bribes).balance, 0);
    }

    // ------------------------------------------------------------------ D: startRun / commit while pending

    function test_startRunDuringPendingReverts() public {
        _pend();
        vm.prank(player);
        vm.expectRevert(OutguardRescuable.RunPending.selector);
        chips.startRun(address(0), 0, 0);
        vm.roll(chips.pendingUntil(player));
        vm.prank(player);
        vm.expectRevert(OutguardRescuable.RunPending.selector);
        chips.startRun(address(0), 0, 0);
        assertEq(_run(player).status, PENDING);
    }

    function test_startRunAfterWindowFinalisesThenStarts() public {
        _pend();
        vm.roll(chips.pendingUntil(player) + 1);
        vm.expectEmit(true, false, false, true, address(chips));
        emit IOutguardRescue.RescueDeclined(player, 1, true);
        vm.prank(player);
        chips.startRun(address(0), 0, 0);
        OutguardX.Run memory r = _run(player);
        assertEq(r.runId, 2);
        assertEq(r.status, R.ACTIVE);
        assertEq(r.catches, 0);
        assertEq(chips.pendingUntil(player), 0);
    }

    function test_startRunAfterDeclineWorks() public {
        _pend();
        vm.prank(player);
        chips.declineRescue(player);
        _startRun(player, 0);
        assertEq(_run(player).runId, 2);
    }

    function test_commitAndThinkDuringPendingRevert() public {
        _pend();
        vm.prank(player);
        vm.expectRevert(OutguardX.NoActiveRun.selector);
        chips.commit(player, bytes32(uint256(1)));
        vm.prank(player);
        vm.expectRevert(OutguardX.NoActiveRun.selector);
        chips.think(player, 0);
        assertEq(chips.legalMoves(player), 0);
    }

    function test_playsOnAfterPay() public {
        _pend();
        _pay(player, BASE);
        uint8 t = _run(player).turn;
        _step(player, false);
        assertEq(_run(player).turn, t + 1);
    }

    // ------------------------------------------------------------------ D: totals, withdraw

    function test_totalsPerSeasonAndSet() public {
        // player: set 0, season 0 (the setUp block is the only one the known catch works at)
        _pend();
        vm.expectEmit(true, true, false, true, address(bribes));
        emit OutguardBribes.Bribed(player, player, 1, 0, 0, 1, BASE);
        _pay(player, BASE);
        assertEq(bribes.setTotal(0, 0), BASE);
        assertEq(bribes.seasonTotal(0), BASE);
        // p2: set 1, season 1
        bribes.nextSeason();
        assertEq(bribes.season(), 1);
        uint16 setId = chips.addSet(address(brains));
        chips.setOpen(setId, true);
        address p2 = address(0xCAFE);
        vm.deal(p2, 10 ether);
        _startRun(p2, setId);
        _driveTo(p2, 3);
        assertEq(_run(p2).status, PENDING);
        _pay(p2, BASE);
        assertEq(bribes.seasonTotal(1), BASE);
        assertEq(bribes.setTotal(1, setId), BASE);
        assertEq(bribes.setTotal(1, 0), 0);
        assertEq(bribes.seasonTotal(0), BASE);
        assertEq(bribes.setTotal(0, 0), BASE);
        assertEq(address(bribes).balance, 2 * BASE);
    }

    function test_withdrawSendsToTreasury() public {
        _pend();
        _pay(player, BASE);
        vm.prank(stranger);
        vm.expectRevert(OutguardBribes.NotOwner.selector);
        bribes.withdraw();
        bribes.withdraw();
        assertEq(treasury.balance, BASE);
        assertEq(address(bribes).balance, 0);
        // a new treasury plugs in without touching the module
        address splitter = address(new Sink());
        bribes.setTreasury(splitter);
        _pendAgain();
        _pay(player, 2 * BASE);
        bribes.withdraw();
        assertEq(splitter.balance, 2 * BASE);
        assertEq(treasury.balance, BASE);
    }

    function _pendAgain() internal {
        (bool ok, uint8 mv, uint256 sk) = _findCatch(player, 400);
        require(ok);
        _doTurn(player, mv, sk);
    }

    function test_withdrawFailsIfTreasuryRejects() public {
        _pend();
        _pay(player, BASE);
        bribes.setTreasury(address(new NoReceive()));
        vm.expectRevert(OutguardBribes.WithdrawFailed.selector);
        bribes.withdraw();
        assertEq(address(bribes).balance, BASE);
    }

    function test_ownerFunctionsAreOwnerOnly() public {
        vm.startPrank(stranger);
        vm.expectRevert(OutguardBribes.NotOwner.selector);
        bribes.setTreasury(stranger);
        vm.expectRevert(OutguardBribes.NotOwner.selector);
        bribes.nextSeason();
        vm.expectRevert(OutguardBribes.NotOwner.selector);
        bribes.transferOwnership(stranger);
        vm.stopPrank();
        vm.expectRevert(OutguardBribes.ZeroAddress.selector);
        bribes.setTreasury(address(0));
        vm.expectRevert(OutguardBribes.ZeroAddress.selector);
        bribes.transferOwnership(address(0));
        bribes.transferOwnership(stranger);
        assertEq(bribes.owner(), stranger);
    }

    // ------------------------------------------------------------------ module swap / storage

    /// the namespaced slot constant is the ERC-7201 value of its id, and the child's own slots did not move
    function test_rescueSlotIsErc7201() public pure {
        bytes32 id = keccak256("outguardx.rescue.v1");
        bytes32 slot = keccak256(abi.encode(uint256(id) - 1)) & ~bytes32(uint256(0xff));
        assertEq(slot, 0x27940eb2f59e778acf116d79e9f5195464e915dab494910bbdd862af4a0e6400);
    }

    function test_moduleSwitchedOffWhilePending_playerCanStillDecline() public {
        _pend();
        chips.setRescueModule(address(0));
        vm.prank(player);
        chips.declineRescue(player);
        assertEq(_run(player).status, R.CAUGHT);
    }

    function test_gas_payAndAccept() public {
        _pend();
        uint256 g = gasleft();
        vm.prank(player);
        bribes.pay{value: BASE}(player);
        g -= gasleft();
        console2.log("gas pay() incl. acceptRescue", g);
    }

    function test_gas_acceptRescueDirect() public {
        _pend();
        uint256 g = gasleft();
        vm.prank(address(bribes));
        chips.acceptRescue(player);
        g -= gasleft();
        console2.log("gas acceptRescue", g);
    }
}

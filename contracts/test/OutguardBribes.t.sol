// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {console2} from "forge-std/Test.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {KernelBase} from "./KernelBase.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";
import {OutguardKernel} from "../src/OutguardKernel.sol";
import {OutguardBribes} from "../src/OutguardBribes.sol";
import {IRescueRun, RESCUE_PENDING} from "../src/IOutguardRescue.sol";
import {ridOf, turnOf, prevRun, usedOf, untilOf} from "./RunIdOf.sol";

contract Sink {
    receive() external payable {}
}

contract NoReceive {}

/// V2 mock: same layout plus one new function.
contract OutguardBribesV2 is OutguardBribes {
    function version() external pure returns (uint256) {
        return 2;
    }
}

/// OutguardBribes (UUPS, behind a proxy) on top of the real Kernel + Engine proxies. A "catch" is found by trying
/// (legal move, commit-block shift) pairs inside a snapshot and keeping the first that catches (as in the Kernel rescue tests).
contract OutguardBribesTest is KernelBase {
    bytes32 constant SALT = keccak256("salt");
    uint256 constant BASE = 1e14;
    uint8 constant PENDING = 4;

    OutguardBribes bribes;
    address bribesImpl;
    address player = address(0xBEEF);
    address key = address(0x5E55);
    address stranger = address(0xBAD);
    address treasury;

    uint8 catchMove; // a move that gives the 3rd catch at the setUp state, with the commit-block shift below
    uint256 catchSkip;

    function setUp() public {
        vm.roll(1000);
        _deployStack(address(this));
        treasury = address(new Sink());
        bribesImpl = address(new OutguardBribes());
        bribes = OutguardBribes(
            address(
                new ERC1967Proxy(
                    bribesImpl, abi.encodeCall(OutguardBribes.initialize, (address(this), address(game), treasury, BASE))
                )
            )
        );
        game.setRescueModule(address(bribes));
        vm.deal(player, 1_000 ether);
        vm.deal(key, 1 ether);
        vm.deal(stranger, 1_000 ether);
        _startRun(player);
        _driveTo(player, 2);
        // leave the Cell first (a catch sends the prisoner there)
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

    function _pay(address p, uint256 v) internal {
        uint32 rid = game.getRun(p).runId; // read BEFORE the prank (a prank covers only the next call)
        vm.prank(p);
        bribes.pay{value: v}(p, rid, usedOf(address(bribes), p, rid));
    }

    function _pendAgain() internal {
        (bool ok, uint8 mv, uint256 sk) = _findCatch(player, 400);
        require(ok);
        _doTurn(player, mv, sk);
        assertEq(_run(player).status, PENDING, "pending again");
    }

    bytes32 constant SLOT = 0x5f99ad5bd6989c4fc4cbad75ef92eaa30a03c22fccb4ba7ba6a6aeea88985e00;

    // ------------------------------------------------------------------ pricing

    function test_setUpState() public view {
        IRescueRun.Run memory r = _run(player);
        assertEq(r.catches, 2);
        assertEq(r.status, R.ACTIVE);
        assertEq(game.rescueModule(), address(bribes));
        assertEq(bribes.kernel(), address(game));
        assertEq(bribes.treasury(), treasury);
        assertEq(bribes.basePrice(), BASE);
        assertEq(bribes.owner(), address(this));
        assertEq(RESCUE_PENDING, 4);
    }

    function test_priceDoublesAndResetsPerRun() public {
        _pend();
        assertEq(bribes.price(player), BASE);
        _pay(player, BASE);
        assertEq(bribes.price(player), 2 * BASE);
        _pendAgain();
        _pay(player, 2 * BASE);
        assertEq(bribes.price(player), 4 * BASE);
        assertEq(bribes.used(player, 1), 2);
        _pendAgain();
        _pay(player, 4 * BASE);
        assertEq(bribes.used(player, 1), 3);
        // a new run starts again at 1x: end this run by forfeit, then rerun to the third catch
        _commit(player, 0);
        vm.roll(vm.getBlockNumber() + 201);
        game.forfeit(player, ridOf(address(game), player));
        _startRun(player);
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
        bribes.pay{value: BASE - 1}(player, 1, usedOf(address(bribes), player, 1));
        vm.expectRevert(abi.encodeWithSelector(OutguardBribes.WrongPrice.selector, BASE, BASE + 1));
        bribes.pay{value: BASE + 1}(player, 1, usedOf(address(bribes), player, 1));
        vm.expectRevert(abi.encodeWithSelector(OutguardBribes.WrongPrice.selector, BASE, 0));
        bribes.pay(player, 1, usedOf(address(bribes), player, 1));
        vm.stopPrank();
        assertEq(_run(player).status, PENDING);
        assertEq(address(bribes).balance, 0);
    }

    function testFuzz_wrongValueReverts(uint256 v) public {
        vm.assume(v != BASE && v <= 1_000 ether);
        _pend();
        vm.prank(player);
        vm.expectRevert(abi.encodeWithSelector(OutguardBribes.WrongPrice.selector, BASE, v));
        bribes.pay{value: v}(player, 1, usedOf(address(bribes), player, 1));
    }

    function test_secondBribeNeedsDoublePrice() public {
        _pend();
        _pay(player, BASE);
        _pendAgain();
        vm.prank(player);
        vm.expectRevert(abi.encodeWithSelector(OutguardBribes.WrongPrice.selector, 2 * BASE, BASE));
        bribes.pay{value: BASE}(player, 1, usedOf(address(bribes), player, 1));
    }

    /// the quote shown at offer is exactly what pay() accepts; the owner cannot reprice while an offer is outstanding
    function test_quoteAtOfferEqualsPay_repriceBlockedWhileOpen() public {
        _pend();
        uint256 quote = bribes.price(player);
        assertEq(quote, BASE);
        vm.expectRevert(OutguardBribes.NotDrained.selector);
        bribes.setBasePrice(10 * BASE);
        assertEq(bribes.basePrice(), BASE);
        assertEq(bribes.price(player), quote);
        vm.prank(player);
        vm.expectRevert(abi.encodeWithSelector(OutguardBribes.WrongPrice.selector, quote, 10 * BASE));
        bribes.pay{value: 10 * BASE}(player, 1, usedOf(address(bribes), player, 1));
        _pay(player, quote);
        assertEq(address(bribes).balance, quote);
        _pendAgain();
        assertEq(bribes.price(player), 2 * BASE);
        _pay(player, 2 * BASE);
    }

    function test_closedButWindowStillRunning_repriceBlocked() public {
        _pend();
        game.setOpen(false);
        vm.expectRevert(OutguardBribes.NotDrained.selector);
        bribes.setBasePrice(10 * BASE);
    }

    function test_setBasePrice_afterDrain_boundsAndOwner() public {
        _drainGame();
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        bribes.setBasePrice(2 * BASE);
        vm.expectRevert(OutguardBribes.BadPrice.selector);
        bribes.setBasePrice(0);
        uint256 max = bribes.MAX_BASE();
        vm.expectRevert(OutguardBribes.BadPrice.selector);
        bribes.setBasePrice(max + 1);
        bribes.setBasePrice(max);
        assertEq(bribes.basePrice(), max);
        bribes.setBasePrice(2 * BASE);
        assertEq(bribes.basePrice(), 2 * BASE);
        game.setOpen(true);
        assertEq(bribes.price(player), 2 * BASE);
    }

    function _proxy(address owner_, address kernel_, address treasury_, uint256 base_) internal returns (OutguardBribes) {
        return OutguardBribes(
            address(new ERC1967Proxy(bribesImpl, abi.encodeCall(OutguardBribes.initialize, (owner_, kernel_, treasury_, base_))))
        );
    }

    function test_initializeBounds() public {
        uint256 max = type(uint256).max >> 20;
        vm.expectRevert(OutguardBribes.BadPrice.selector);
        _proxy(address(this), address(game), treasury, 0);
        vm.expectRevert(OutguardBribes.BadPrice.selector);
        _proxy(address(this), address(game), treasury, max + 1);
        assertEq(_proxy(address(this), address(game), treasury, max).basePrice(), max);
        assertEq(_proxy(address(this), address(game), treasury, 1).basePrice(), 1);
        vm.expectRevert(OutguardBribes.ZeroAddress.selector);
        _proxy(address(this), address(0), treasury, 1);
        vm.expectRevert(OutguardBribes.ZeroAddress.selector);
        _proxy(address(this), address(game), address(0), 1);
    }

    function _setUsed(address p, uint32 runId, uint8 n) internal {
        // `used` is the 5th field of the ERC-7201 struct (kernel, treasury, basePrice, season, used): slot SLOT + 4
        bytes32 outer = keccak256(abi.encode(p, uint256(SLOT) + 4));
        bytes32 slot = keccak256(abi.encode(uint256(runId), outer));
        vm.store(address(bribes), slot, bytes32(uint256(n)));
        assertEq(bribes.used(p, runId), n);
    }

    function test_usedCapAt21() public {
        _pend();
        _setUsed(player, 1, 21);
        vm.prank(player);
        vm.expectRevert(OutguardBribes.TooManyBribes.selector);
        bribes.pay{value: BASE}(player, 1, usedOf(address(bribes), player, 1));
        // the 21st payment (used = 20) costs base << 20 and works
        _setUsed(player, 1, 20);
        uint256 top = BASE << 20;
        assertEq(bribes.price(player), top);
        vm.deal(player, top);
        _pay(player, top);
        assertEq(bribes.used(player, 1), 21);
    }

    // ------------------------------------------------------------------ access

    function test_payNeedsPending() public {
        vm.prank(player);
        vm.expectRevert(OutguardBribes.NotPending.selector);
        bribes.pay{value: BASE}(player, 1, usedOf(address(bribes), player, 1));
        _pend();
        vm.prank(player);
        game.declineRescue(player, ridOf(address(game), player), untilOf(address(game), player));
        vm.prank(player);
        vm.expectRevert(OutguardBribes.NotPending.selector);
        bribes.pay{value: BASE}(player, 1, usedOf(address(bribes), player, 1));
    }

    /// H3: a payment is bound to the run the quote was shown for. A stale transaction (quote of run 1) arriving while
    /// run 2 has an offer at the SAME price cannot rescue run 2; a payment naming a future run fails too
    function test_pay_staleRunIdCannotRescueALaterRun() public {
        _pend(); // run 1, offer at 1x
        vm.prank(player);
        game.declineRescue(player, ridOf(address(game), player), untilOf(address(game), player)); // run 1 ends CAUGHT
        _startRun(player);
        assertEq(_run(player).runId, 2);
        _driveTo(player, 3);
        assertEq(_run(player).status, PENDING, "run 2 has an offer at the same price (1x)");
        assertEq(bribes.price(player), BASE);
        vm.deal(player, 10 ether);
        // the stale quote (run 1) and a future run id are both refused with the named error, nothing moves
        vm.prank(player);
        vm.expectRevert(abi.encodeWithSelector(OutguardBribes.WrongRun.selector, uint32(1), uint32(2)));
        bribes.pay{value: BASE}(player, 1, usedOf(address(bribes), player, 1));
        vm.prank(player);
        vm.expectRevert(abi.encodeWithSelector(OutguardBribes.WrongRun.selector, uint32(3), uint32(2)));
        bribes.pay{value: BASE}(player, 3, usedOf(address(bribes), player, 3));
        assertEq(_run(player).status, PENDING, "still pending");
        assertEq(address(bribes).balance, 0, "nothing paid");
        assertEq(bribes.used(player, 2), 0);
        // the quote of the CURRENT run works
        vm.prank(player);
        bribes.pay{value: BASE}(player, 2, usedOf(address(bribes), player, 2));
        assertEq(_run(player).status, R.ACTIVE);
        assertEq(bribes.used(player, 2), 1);
    }

    function test_noGifts_strangerCannotPay() public {
        _pend();
        vm.prank(stranger);
        vm.expectRevert(OutguardBribes.NotAuthorized.selector);
        bribes.pay{value: BASE}(player, 1, usedOf(address(bribes), player, 1));
        assertEq(_run(player).status, PENDING);
    }

    function test_sessionKeyCanPay() public {
        _pend();
        vm.prank(key);
        bribes.pay{value: BASE}(player, 1, usedOf(address(bribes), player, 1));
        assertEq(_run(player).status, R.ACTIVE);
    }

    function test_expiredKeyCannotPay() public {
        vm.prank(player);
        game.setSessionKey(key, uint40(block.number + 1000), prevRun(address(game)));
        _pend();
        vm.roll(vm.getBlockNumber() + 1001);
        vm.prank(key);
        vm.expectRevert(OutguardBribes.NotAuthorized.selector);
        bribes.pay{value: BASE}(player, 1, usedOf(address(bribes), player, 1));
    }

    function test_keyExpiryBoundaryInclusive() public {
        _pend();
        uint256 until = game.pendingUntil(player);
        vm.prank(player);
        game.setSessionKey(key, uint40(until - 5), prevRun(address(game)));
        vm.roll(until - 5);
        vm.prank(key);
        bribes.pay{value: BASE}(player, 1, usedOf(address(bribes), player, 1)); // expiry block itself: ok
        _pendAgain();
        vm.prank(key);
        vm.expectRevert(OutguardBribes.NotAuthorized.selector);
        bribes.pay{value: 2 * BASE}(player, 1, usedOf(address(bribes), player, 1));
    }

    function test_keyOfOtherRunCannotPay() public {
        address oldKey = address(0x01D);
        vm.deal(oldKey, 1 ether);
        vm.prank(player);
        game.setSessionKey(oldKey, uint40(block.number + 100_000), prevRun(address(game)));
        _commit(player, 0);
        vm.roll(vm.getBlockNumber() + 201);
        game.forfeit(player, ridOf(address(game), player));
        vm.prank(player);
        game.startRun(address(0), 0, 0, prevRun(address(game))); // key slot untouched: oldKey stays stored, bound to run 1
        _driveTo(player, 3);
        assertEq(_run(player).status, PENDING);
        vm.prank(oldKey);
        vm.expectRevert(OutguardBribes.NotAuthorized.selector);
        bribes.pay{value: BASE}(player, 2, usedOf(address(bribes), player, 2));
    }

    /// only the registered rescue module (the Bribes PROXY) can accept: the Bribes implementation cannot
    function test_acceptRescue_onlyTheProxyModule() public {
        _pend();
        vm.prank(bribesImpl);
        vm.expectRevert(OutguardKernel.NotRescueModule.selector);
        game.acceptRescue(player);
        vm.prank(stranger);
        vm.expectRevert(OutguardKernel.NotRescueModule.selector);
        game.acceptRescue(player);
    }

    function test_playsOnAfterPay() public {
        _pend();
        _pay(player, BASE);
        uint8 t = _run(player).turn;
        _step(player, false);
        assertEq(_run(player).turn, t + 1);
    }

    // ------------------------------------------------------------------ totals, withdraw

    function test_totalsPerSeasonAndSet_realRun() public {
        _pend();
        vm.expectEmit(true, true, false, true, address(bribes));
        emit OutguardBribes.Bribed(player, player, 1, 0, 0, 1, BASE);
        _pay(player, BASE);
        assertEq(bribes.setTotal(0, 0), BASE);
        assertEq(bribes.seasonTotal(0), BASE);
        bribes.nextSeason();
        assertEq(bribes.season(), 1);
        _pendAgain();
        _pay(player, 2 * BASE);
        assertEq(bribes.seasonTotal(1), 2 * BASE);
        assertEq(bribes.setTotal(1, 0), 2 * BASE);
        assertEq(bribes.seasonTotal(0), BASE);
        assertEq(address(bribes).balance, 3 * BASE);
    }

    /// brains-set bucketing with set ids the house Kernel cannot produce: the Kernel's getRun is mocked to report set 7
    function test_totalsBucketBySet_mockedKernel() public {
        address p2 = address(0xCAFE);
        vm.deal(p2, 10 ether);
        IRescueRun.Run memory r;
        r.status = RESCUE_PENDING;
        r.runId = 5;
        r.brainsSet = 7;
        vm.mockCall(address(game), abi.encodeWithSelector(IRescueRun.getRun.selector, p2), abi.encode(r));
        vm.mockCall(address(game), abi.encodeWithSignature("acceptRescue(address)", p2), "");
        bribes.nextSeason();
        vm.prank(p2);
        bribes.pay{value: BASE}(p2, 5, usedOf(address(bribes), p2, 5));
        assertEq(bribes.setTotal(1, 7), BASE);
        assertEq(bribes.setTotal(1, 0), 0);
        assertEq(bribes.setTotal(0, 7), 0);
        assertEq(bribes.seasonTotal(1), BASE);
        assertEq(bribes.used(p2, 5), 1);
    }

    function test_withdrawSendsToTreasury() public {
        _pend();
        _pay(player, BASE);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        bribes.withdraw();
        bribes.withdraw();
        assertEq(treasury.balance, BASE);
        assertEq(address(bribes).balance, 0);
        address splitter = address(new Sink());
        bribes.setTreasury(splitter);
        _pendAgain();
        _pay(player, 2 * BASE);
        bribes.withdraw();
        assertEq(splitter.balance, 2 * BASE);
        assertEq(treasury.balance, BASE);
    }

    function test_withdrawFailsIfTreasuryRejects() public {
        _pend();
        _pay(player, BASE);
        bribes.setTreasury(address(new NoReceive()));
        vm.expectRevert(OutguardBribes.WithdrawFailed.selector);
        bribes.withdraw();
        assertEq(address(bribes).balance, BASE);
    }

    function test_ownerFunctionsAreOwnerOnly_ownable2Step() public {
        bytes memory notOwner = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger);
        vm.startPrank(stranger);
        vm.expectRevert(notOwner);
        bribes.setTreasury(stranger);
        vm.expectRevert(notOwner);
        bribes.nextSeason();
        vm.expectRevert(notOwner);
        bribes.transferOwnership(stranger);
        vm.stopPrank();
        vm.expectRevert(OutguardBribes.ZeroAddress.selector);
        bribes.setTreasury(address(0));
        // two steps: nominate, then the nominee accepts
        bribes.transferOwnership(stranger);
        assertEq(bribes.owner(), address(this));
        assertEq(bribes.pendingOwner(), stranger);
        vm.prank(address(0xDEAD));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xDEAD)));
        bribes.acceptOwnership();
        vm.prank(stranger);
        bribes.acceptOwnership();
        assertEq(bribes.owner(), stranger);
    }

    // ------------------------------------------------------------------ UUPS

    function test_layoutSlotIsErc7201() public pure {
        bytes32 id = keccak256("outguardx.bribes.v1");
        bytes32 slot = keccak256(abi.encode(uint256(id) - 1)) & ~bytes32(uint256(0xff));
        assertEq(slot, SLOT);
    }

    function test_implCannotBeInitialised_proxyCannotRerun() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        OutguardBribes(bribesImpl).initialize(address(this), address(game), treasury, BASE);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        bribes.initialize(address(this), address(game), treasury, BASE);
    }

    function test_upgrade_needsOwner_thenDrained_andKeepsState() public {
        _pend();
        _pay(player, BASE);
        bribes.nextSeason();
        address v2 = address(new OutguardBribesV2());
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        bribes.upgradeToAndCall(v2, "");
        // owner, game still open
        vm.expectRevert(OutguardBribes.NotDrained.selector);
        bribes.upgradeToAndCall(v2, "");
        // closed but inside the windows
        game.setOpen(false);
        vm.expectRevert(OutguardBribes.NotDrained.selector);
        bribes.upgradeToAndCall(v2, "");
        vm.roll(vm.getBlockNumber() + 401);
        assertTrue(game.drained());
        bribes.upgradeToAndCall(v2, "");
        assertEq(OutguardBribesV2(address(bribes)).version(), 2);
        assertEq(bribes.used(player, 1), 1);
        assertEq(bribes.seasonTotal(0), BASE);
        assertEq(bribes.season(), 1);
        assertEq(bribes.treasury(), treasury);
        assertEq(bribes.basePrice(), BASE);
        assertEq(bribes.owner(), address(this));
        assertEq(address(bribes).balance, BASE);
    }

    function test_gas_payAndAccept() public {
        _pend();
        uint256 g = gasleft();
        vm.prank(player);
        bribes.pay{value: BASE}(player, 1, usedOf(address(bribes), player, 1));
        g -= gasleft();
        console2.log("gas pay() incl. acceptRescue", g);
    }

    /// H7: pay names how many bribes the quote saw. A delayed duplicate of the first pay (used 0) landing at the SECOND
    /// offer of the same run (used 1, price 2x) reverts WrongUsed(0, 1): no second bribe, nothing moves
    function test_pay_staleUsedCannotBuyTheNextBribe_WrongUsed() public {
        _pend();
        assertEq(usedOf(address(bribes), player, 1), 0);
        _pay(player, BASE); // saw used 0, live 0 => ok
        assertEq(bribes.used(player, 1), 1);
        _pendAgain(); // same run 1, offer at 2x
        assertEq(_run(player).runId, 1);
        vm.deal(player, 10 ether);
        uint256 bal = address(bribes).balance;
        vm.prank(player);
        vm.expectRevert(abi.encodeWithSelector(OutguardBribes.WrongUsed.selector, uint8(0), uint8(1)));
        bribes.pay{value: BASE}(player, 1, 0); // the delayed duplicate: saw used 0, live 1
        assertEq(bribes.used(player, 1), 1, "no state change: used");
        assertEq(_run(player).status, PENDING, "no state change: still pending");
        assertEq(address(bribes).balance, bal, "no state change: nothing paid");
        // the used the player now SEES (1) works at the 2x price: saw 1, live 1 => ok
        vm.prank(player);
        bribes.pay{value: 2 * BASE}(player, 1, 1);
        assertEq(bribes.used(player, 1), 2);
        assertEq(_run(player).status, R.ACTIVE);
    }
}

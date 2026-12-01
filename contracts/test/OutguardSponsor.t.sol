// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {OutguardSponsor} from "../src/OutguardSponsor.sol";

/// a session key that refuses OKB
contract Refuser {}

/// a session key that tries to claim again while being paid
contract Reenterer {
    OutguardSponsor public s;
    constructor(OutguardSponsor s_) { s = s_; }
    function go(address key) external { s.claim(key); }
    receive() external payable { s.claim(address(0xBEEF)); }
}

/// a wallet with code that claims while invite() pays it; `swallow` = catch the inner revert and accept the starter
contract StarterReenterer {
    OutguardSponsor public s; bool public swallow; bool public innerFailed; bytes public innerError;
    constructor(OutguardSponsor s_, bool swallow_) { s = s_; swallow = swallow_; }
    receive() external payable {
        if (swallow) { try s.claim(address(0xBEEF)) {} catch (bytes memory e) { innerFailed = true; innerError = e; } }
        else s.claim(address(0xBEEF));
    }
}

/// the 1 Dec drain: each child is a fresh msg.sender that claims to the farmer
contract Child { constructor(OutguardSponsor s, address to) { s.claim(to); } }
contract Farmer {
    function drain(OutguardSponsor s, uint256 n) external { for (uint256 i; i < n; i++) new Child(s, msg.sender); }
}

contract OutguardSponsorTest is Test {
    OutguardSponsor s;
    address owner = address(0xA11CE);
    uint256 constant AMOUNT = 0.015 ether;
    uint32 constant CAP = 10;

    function setUp() public {
        s = new OutguardSponsor(owner, AMOUNT, CAP);
        vm.deal(address(s), AMOUNT * CAP);
        address[] memory inv = new address[](100);                       // players 0..99 are invited; 500+ are strangers
        for (uint256 i = 0; i < 100; i++) inv[i] = _player(i);
        vm.prank(owner); s.setAllowed(inv, true);
    }

    function _one(address a) internal pure returns (address[] memory l) { l = new address[](1); l[0] = a; }

    function _fresh(uint256 n, uint256 base) internal pure returns (address[] memory l) {
        l = new address[](n);
        for (uint256 i = 0; i < n; i++) l[i] = address(uint160(base + i));
    }

    // ------------------------------------------------------------------ invite(): allowlist + starter gas in one owner tx
    function test_invite_allowsAndPaysStarter_budgetUntouched() public {
        address[] memory l = _fresh(3, 0x5000);
        uint256 st = s.STARTER();
        vm.deal(owner, 1 ether);
        vm.expectEmit(true, false, false, true, address(s));
        emit OutguardSponsor.AllowedSet(l[0], true);
        vm.expectEmit(true, false, false, true, address(s));
        emit OutguardSponsor.Started(l[0], st);
        vm.prank(owner); s.invite{value: 3 * st}(l);
        for (uint256 i = 0; i < 3; i++) {
            assertTrue(s.allowed(l[i])); assertTrue(s.started(l[i]));
            assertEq(l[i].balance, st);
        }
        assertEq(address(s).balance, AMOUNT * CAP, "the claim budget is untouched");
        assertEq(st, 0.001 ether);
    }

    function test_invite_thenClaim_endToEnd() public {
        address f = address(0x5100);
        uint256 st = s.STARTER();                                        // read before the prank: a call would use it up
        vm.deal(owner, 1 ether);
        vm.prank(owner); s.invite{value: st}(_one(f));
        assertTrue(s.claimable(f));
        vm.prank(f); s.claim(_key(7));
        assertEq(_key(7).balance, AMOUNT);
    }

    function test_invite_wrongValue_reverts() public {
        address[] memory l = _fresh(3, 0x5200);
        uint256 st = s.STARTER();
        vm.deal(owner, 1 ether);
        vm.startPrank(owner);
        vm.expectRevert(OutguardSponsor.BadValue.selector); s.invite{value: 3 * st - 1}(l);
        vm.expectRevert(OutguardSponsor.BadValue.selector); s.invite{value: 3 * st + 1}(l);
        vm.expectRevert(OutguardSponsor.BadValue.selector); s.invite{value: 0}(l);
        vm.stopPrank();
        assertFalse(s.allowed(l[0]));
    }

    function test_invite_onlyOwner() public {
        vm.deal(_player(1), 1 ether);
        vm.prank(_player(1));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, _player(1)));
        s.invite{value: 0.001 ether}(_one(_player(500)));
        assertFalse(s.allowed(_player(500)));
    }

    function test_invite_batchBounds() public {
        uint256 st = s.STARTER();
        vm.deal(owner, 1 ether);
        vm.startPrank(owner);
        vm.expectRevert(OutguardSponsor.BadBatch.selector); s.invite{value: 0}(new address[](0));
        vm.expectRevert(OutguardSponsor.BadBatch.selector); s.invite{value: 21 * st}(_fresh(21, 0x5300));
        uint256 g = gasleft();
        s.invite{value: 20 * st}(_fresh(20, 0x5400));                   // the largest batch: 20 brand-new accounts
        emit log_named_uint("gas, invite of 20 fresh wallets", g - gasleft());
        vm.stopPrank();
        assertEq(address(uint160(0x5400 + 19)).balance, st);
    }

    function test_invite_badRecipient_rollsBackEarlierSends() public {
        uint256 st = s.STARTER();
        vm.deal(owner, 1 ether);
        address[] memory l = _fresh(3, 0x5500);
        l[2] = address(0);
        vm.prank(owner);
        vm.expectRevert(OutguardSponsor.BadRecipient.selector); s.invite{value: 3 * st}(l);
        assertEq(l[0].balance, 0, "the first send rolled back"); assertFalse(s.allowed(l[0])); assertFalse(s.started(l[0]));
        l[2] = address(s);
        vm.prank(owner);
        vm.expectRevert(OutguardSponsor.BadRecipient.selector); s.invite{value: 3 * st}(l);
    }

    function test_invite_duplicate_andRepeat_refused() public {
        uint256 st = s.STARTER();
        vm.deal(owner, 1 ether);
        address a = address(0x5600);
        address[] memory dup = new address[](2); dup[0] = a; dup[1] = a;
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(OutguardSponsor.AlreadyStarted.selector, a)); s.invite{value: 2 * st}(dup);
        assertEq(a.balance, 0);
        vm.prank(owner); s.invite{value: st}(_one(a));
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(OutguardSponsor.AlreadyStarted.selector, a)); s.invite{value: st}(_one(a));
        assertEq(a.balance, st, "paid once");
    }

    function test_invite_refusingWallet_revertsBatch() public {
        uint256 st = s.STARTER();
        vm.deal(owner, 1 ether);
        address[] memory l = _fresh(2, 0x5700);
        l[1] = address(new Refuser());
        vm.prank(owner);
        vm.expectRevert(OutguardSponsor.SendFailed.selector); s.invite{value: 2 * st}(l);
        assertEq(l[0].balance, 0); assertFalse(s.allowed(l[0]));
    }

    function test_invite_reentrantClaim_blocked_bubbledOrCaught() public {
        uint256 st = s.STARTER();
        vm.deal(owner, 1 ether);
        StarterReenterer bub = new StarterReenterer(s, false);
        vm.prank(owner);
        vm.expectRevert(OutguardSponsor.SendFailed.selector); s.invite{value: st}(_one(address(bub)));
        assertFalse(s.allowed(address(bub)));
        StarterReenterer cat = new StarterReenterer(s, true);
        vm.prank(owner); s.invite{value: st}(_one(address(cat)));
        assertTrue(cat.innerFailed(), "the inner claim was refused");
        assertEq(cat.innerError(), abi.encodeWithSelector(ReentrancyGuard.ReentrancyGuardReentrantCall.selector), "refused by the guard, not by NotAllowed");
        assertEq(address(cat).balance, st);
        assertEq(s.claims(), 0); assertEq(address(0xBEEF).balance, 0);
        assertEq(address(s).balance, AMOUNT * CAP);
    }

    function test_stranger_cannotClaim_andRecordsNothing() public {
        assertFalse(s.claimable(_player(500)));
        vm.prank(_player(500));
        vm.expectRevert(OutguardSponsor.NotAllowed.selector);
        s.claim(_key(500));
        assertFalse(s.claimed(_player(500)));
        assertEq(s.claims(), 0);
        assertEq(address(s).balance, AMOUNT * CAP);
    }

    function test_childContractFarm_isBlocked() public {
        Farmer f = new Farmer();
        address farmer = _player(1);                                     // even an invited wallet cannot farm through children
        vm.prank(farmer, farmer);
        vm.expectRevert(OutguardSponsor.NotAllowed.selector);
        f.drain(s, CAP);
        assertEq(farmer.balance, 0);
        assertEq(s.claims(), 0);
        assertEq(address(s).balance, AMOUNT * CAP);
    }

    function test_uninvited_afterRevoke_andReinvite() public {
        vm.expectEmit(true, false, false, true, address(s));
        emit OutguardSponsor.AllowedSet(_player(1), false);
        vm.prank(owner); s.setAllowed(_one(_player(1)), false);
        assertFalse(s.claimable(_player(1)));
        vm.prank(_player(1));
        vm.expectRevert(OutguardSponsor.NotAllowed.selector);
        s.claim(_key(1));
        vm.prank(owner); s.setAllowed(_one(_player(1)), true);
        assertTrue(s.claimable(_player(1)));
        vm.prank(_player(1)); s.claim(_key(1));
        assertEq(_key(1).balance, AMOUNT);
    }

    function _player(uint256 i) internal pure returns (address) { return address(uint160(0x1000 + i)); }
    function _key(uint256 i) internal pure returns (address) { return address(uint160(0x9000 + i)); }

    function test_claim_paysTheKeyOnce_andRecords() public {
        vm.expectEmit(true, true, false, true, address(s));
        emit OutguardSponsor.Claimed(_player(1), _key(1), AMOUNT);
        vm.prank(_player(1));
        s.claim(_key(1));
        assertEq(_key(1).balance, AMOUNT);
        assertTrue(s.claimed(_player(1)));
        assertEq(s.claims(), 1);
        assertFalse(s.claimable(_player(1)));
        vm.prank(_player(1));
        vm.expectRevert(OutguardSponsor.AlreadyClaimed.selector);
        s.claim(_key(2));
        assertEq(_key(2).balance, 0, "a second key gets nothing");
    }

    function test_cap_isAHardLimit() public {
        for (uint256 i = 0; i < CAP; i++) { vm.prank(_player(i)); s.claim(_key(i)); }
        assertEq(s.claims(), CAP);
        assertEq(address(s).balance, 0);
        vm.deal(address(s), 1 ether);                                     // more money does not lift the cap
        assertFalse(s.claimable(_player(99)));
        vm.prank(_player(99));
        vm.expectRevert(OutguardSponsor.CapReached.selector);
        s.claim(_key(99));
    }

    function test_underfunded_reverts_andRecordsNothing() public {
        vm.deal(address(s), AMOUNT - 1);
        assertFalse(s.claimable(_player(1)));
        vm.prank(_player(1));
        vm.expectRevert(abi.encodeWithSelector(OutguardSponsor.Underfunded.selector, AMOUNT - 1, AMOUNT));
        s.claim(_key(1));
        assertFalse(s.claimed(_player(1)));
        assertEq(s.claims(), 0);
    }

    function test_paused_blocks_untilUnpaused() public {
        vm.prank(owner); s.setPaused(true);
        assertFalse(s.claimable(_player(1)));
        vm.prank(_player(1));
        vm.expectRevert(OutguardSponsor.IsPaused.selector);
        s.claim(_key(1));
        vm.prank(owner); s.setPaused(false);
        vm.prank(_player(1)); s.claim(_key(1));
        assertEq(_key(1).balance, AMOUNT);
    }

    function test_badKey_zeroOrSelf() public {
        vm.prank(_player(1));
        vm.expectRevert(OutguardSponsor.BadKey.selector);
        s.claim(address(0));
        vm.prank(_player(1));
        vm.expectRevert(OutguardSponsor.BadKey.selector);
        s.claim(_player(1));
    }

    function test_keyRefusingPayment_revertsWholeClaim() public {
        Refuser r = new Refuser();
        vm.prank(_player(1));
        vm.expectRevert(OutguardSponsor.SendFailed.selector);
        s.claim(address(r));
        assertFalse(s.claimed(_player(1)), "nothing recorded");
        assertEq(s.claims(), 0);
        assertEq(address(s).balance, AMOUNT * CAP, "nothing paid");
    }

    function test_reentrantKey_cannotClaimTwice() public {
        Reenterer k = new Reenterer(s);
        vm.prank(_player(1));
        vm.expectRevert(OutguardSponsor.SendFailed.selector);            // the inner claim hits the guard, so the payment call fails
        s.claim(address(k));
        assertEq(s.claims(), 0);
        assertEq(address(s).balance, AMOUNT * CAP);
        assertEq(address(0xBEEF).balance, 0);
    }

    function test_onlyOwner_config_pause_withdraw() public {
        bytes memory notOwner = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, _player(1));
        vm.startPrank(_player(1));
        vm.expectRevert(notOwner); s.setConfig(1, 1);
        vm.expectRevert(notOwner); s.setPaused(true);
        vm.expectRevert(notOwner); s.setAllowed(_one(_player(1)), true);
        vm.expectRevert(notOwner); s.withdraw(payable(_player(1)), 1);
        vm.stopPrank();
    }

    function test_config_bounds() public {
        uint256 max = s.MAX_AMOUNT();
        assertEq(max, 0.05 ether);
        vm.startPrank(owner);
        vm.expectRevert(OutguardSponsor.BadAmount.selector); s.setConfig(0, 5);
        vm.expectRevert(OutguardSponsor.BadAmount.selector); s.setConfig(max + 1, 5);
        s.setConfig(max, 5);
        vm.stopPrank();
        assertEq(s.amount(), max); assertEq(s.cap(), 5);
        vm.expectRevert(OutguardSponsor.BadAmount.selector);
        new OutguardSponsor(owner, 0, 1);
    }

    function test_withdraw_toOwnerChoice_andZeroRefused() public {
        vm.prank(owner);
        vm.expectRevert(OutguardSponsor.BadRecipient.selector);
        s.withdraw(payable(address(0)), 1);
        vm.prank(owner);
        s.withdraw(payable(owner), 0.05 ether);
        assertEq(owner.balance, 0.05 ether);
        assertEq(address(s).balance, AMOUNT * CAP - 0.05 ether);
    }

    function test_deposit_viaReceive() public {
        vm.deal(_player(5), 1 ether);
        vm.prank(_player(5));
        (bool ok,) = address(s).call{value: 0.2 ether}("");
        assertTrue(ok);
        assertEq(address(s).balance, AMOUNT * CAP + 0.2 ether);
    }

    /// whatever the claimers do, the sponsor never pays more than cap x amount, and never pays one wallet twice
    function testFuzz_totalPaid_neverAboveCapTimesAmount(uint8 n, uint256 seed) public {
        vm.deal(address(s), 10 ether);
        uint256 before = address(s).balance;
        for (uint256 i = 0; i < n; i++) {
            address p = _player(uint256(keccak256(abi.encode(seed, i))) % 16);  // repeats on purpose: the same wallet tries again
            vm.prank(p);
            try s.claim(_key(i)) {} catch {}
        }
        uint256 paid = before - address(s).balance;
        assertLe(paid, uint256(CAP) * AMOUNT);
        assertEq(paid, uint256(s.claims()) * AMOUNT);
        assertLe(s.claims(), CAP);
    }
}

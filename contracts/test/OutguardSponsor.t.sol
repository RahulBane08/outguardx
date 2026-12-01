// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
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

// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";
import {OutguardKernel} from "../src/OutguardKernel.sol";
import {ModesKernelBase} from "./OutguardKernelModes.t.sol";
import {ridOf, turnOf, prevRun} from "./RunIdOf.sol";

/// S6e A1 (Codex r26 mutant): the Kernel's own `playMode > 2` check is a FAIL-FAST with a contractual error PRECEDENCE: an invalid play mode
/// reverts BadPlayMode before any edition / run state is looked at. (Order in startRun: GameClosed, BadPlayMode, NoEdition, EditionClosed,
/// PlayModeNotInEdition, BrainsNotWired / SetNotOpen, PendingCommit, RunActive.) The Engine repeats the check, but only for inputs that got that far.
contract OutguardPlayModePrecedenceTest is ModesKernelBase {
    function _bad(address who, uint16 ed, uint8 pm) internal {
        vm.prank(who);
        vm.expectRevert(abi.encodeWithSelector(R.BadPlayMode.selector, pm));
        game.startRun(address(0), 0, ed, pm, prevRun(address(game)));
    }

    function test_A1_badPlayMode_beatsUnknownEdition() public {
        _bad(address(0xA1), 999, 3);
        _bad(address(0xA1), 65535, 255);
        // contrast (the other error exists and is what a VALID play mode gets): NoEdition
        vm.prank(address(0xA1));
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.NoEdition.selector, uint16(999)));
        game.startRun(address(0), 0, 999, 0, prevRun(address(game)));
    }

    function test_A1_badPlayMode_beatsClosedEdition() public {
        uint16 ed = game.addEdition(game.RULES_VERSION_V4(), game.MODE_PLAY_HASH(), 0, 1); // added closed
        _bad(address(0xA2), ed, 3);
        vm.prank(address(0xA2));
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.EditionClosed.selector, ed));
        game.startRun(address(0), 0, ed, 1, prevRun(address(game)));
    }

    function test_A1_badPlayMode_beatsV1Edition() public {
        uint16 v1Chips = _addChipsEdition(setM); // rules v1 chips edition
        _bad(address(0xA3), 0, 3);
        _bad(address(0xA3), v1Chips, 4);
        // contrast: a VALID Medium on a v1 edition gets PlayModeNotInEdition
        vm.prank(address(0xA3));
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.PlayModeNotInEdition.selector, uint16(0), uint8(1)));
        game.startRun(address(0), 0, 0, 1, prevRun(address(game)));
    }

    function test_A1_badPlayMode_beatsClosedSet() public {
        brains.setSetOpen(setM, false);
        _bad(address(0xA4), edChips, 3);
        vm.prank(address(0xA4));
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.SetNotOpen.selector, setM));
        game.startRun(address(0), 0, edChips, 0, prevRun(address(game)));
    }

    function test_A1_badPlayMode_beatsActiveRun_andPendingCommit() public {
        address p = _newRun(edHouse, 1);
        uint32 id = game.getRun(p).runId;
        _bad(p, edHouse, 3);
        vm.prank(p);
        vm.expectRevert(OutguardKernel.RunActive.selector);
        game.startRun(address(0), 0, edHouse, 0, prevRun(address(game))); // contrast: valid mode on an ACTIVE run
        _commit(p, _firstLegal(p));
        _bad(p, edHouse, 3);
        vm.prank(p);
        vm.expectRevert(OutguardKernel.PendingCommit.selector);
        game.startRun(address(0), 0, edHouse, 0, prevRun(address(game))); // contrast: valid mode with a pending commit
        assertEq(game.getRun(p).runId, id, "the failed starts changed nothing");
        assertTrue(game.getRun(p).committed, "commit untouched");
    }

    function test_A1_gameClosedStillComesFirst() public {
        game.setOpen(false);
        vm.prank(address(0xA5));
        vm.expectRevert(OutguardKernel.GameClosed.selector);
        game.startRun(address(0), 0, edHouse, 3, prevRun(address(game)));
    }
}

/// Engine stand-in for the reentrancy tests: its begin() (called by the Kernel inside startRun) calls back into the Kernel.
contract ReenterEngineMock {
    address public kernel;
    uint8 public armed; // 0 off, 1 = re-enter via startRun(address,uint40,uint16,uint32), 2 = via startRun(address,uint40,uint16,uint8,uint32)
    bool public innerOk;
    bytes public innerRet;
    uint256 public beginCalls;

    function setKernel(address k) external {
        kernel = k;
    }

    function arm(uint8 a) external {
        armed = a;
        innerOk = false;
        delete innerRet;
    }

    function begin(address, uint32, uint16, uint8, uint8) external {
        beginCalls++;
        uint8 a = armed;
        if (a == 0) return;
        armed = 0;
        bytes memory data = a == 1
            ? abi.encodeWithSignature("startRun(address,uint40,uint16,uint32)", address(0), uint40(0), uint16(0), uint32(0))
            : abi.encodeWithSignature("startRun(address,uint40,uint16,uint8,uint32)", address(0), uint40(0), uint16(0), uint8(0), uint32(0));
        (innerOk, innerRet) = kernel.call(data);
    }
}

/// S6e A2 (Codex r26): both startRun overloads go through the SAME reentrancy guard. 2 x 2 matrix: the OUTER call through either overload, the
/// re-entrant INNER call through either overload; the inner one must die on ReentrancyGuardReentrantCall.
contract OutguardStartRunReentryTest is Test {
    OutguardKernel internal game;
    ReenterEngineMock internal eng;

    function setUp() public {
        eng = new ReenterEngineMock();
        address impl = address(new OutguardKernel());
        game = OutguardKernel(address(new ERC1967Proxy(impl, abi.encodeCall(OutguardKernel.initialize, (address(this), address(eng))))));
        eng.setKernel(address(game));
    }

    function _outer(address p, uint8 outerForm) internal {
        vm.prank(p);
        if (outerForm == 1) game.startRun(address(0), 0, 0, prevRun(address(game)));
        else game.startRun(address(0), 0, 0, 0, prevRun(address(game)));
    }

    function _case(uint8 outerForm, uint8 innerForm) internal {
        address p = address(uint160(0xE000 + outerForm * 10 + innerForm));
        uint256 before_ = eng.beginCalls();
        eng.arm(innerForm);
        vm.recordLogs();
        _outer(p, outerForm);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 started;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(game) && logs[i].topics[0] == OutguardKernel.RunStarted.selector) {
                assertEq(address(uint160(uint256(logs[i].topics[1]))), p, "the only RunStarted is the outer player's");
                started++;
            }
        }
        assertEq(started, 1, "exactly one run started (the re-entrant start created none)");
        assertEq(eng.beginCalls(), before_ + 1, "outer start reached the Engine exactly once (the inner one never did)");
        assertFalse(eng.innerOk(), "the re-entrant startRun must fail");
        assertEq(bytes4(eng.innerRet()), ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector, "named error: ReentrancyGuardReentrantCall");
    }

    function test_A2_reentry_outer3_inner3() public {
        _case(1, 1);
    }

    function test_A2_reentry_outer3_inner4() public {
        _case(1, 2);
    }

    function test_A2_reentry_outer4_inner3() public {
        _case(2, 1);
    }

    function test_A2_reentry_outer4_inner4() public {
        _case(2, 2);
    }

    /// the guard is released after each start: a second start (either form) works, and an unarmed Engine does not re-enter
    function test_A2_guardReleased_afterwards() public {
        _outer(address(0xE101), 1);
        _outer(address(0xE102), 2);
        assertEq(eng.beginCalls(), 2);
    }
}

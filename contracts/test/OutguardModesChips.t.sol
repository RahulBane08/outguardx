// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OutguardRules as R} from "../src/OutguardRules.sol";
import {OutguardKernel} from "../src/OutguardKernel.sol";
import {ChipCall} from "../src/ChipCall.sol";
import {EncoderM3L} from "../src/EncoderM3L.sol";
import {IOutguardEngine} from "../src/IOutguardEngine.sol";
import {MultiCPU} from "./mocks/ChipMocks.sol";
import {BrainsFixture} from "./OutguardBrains.t.sol";
import {ridOf, turnOf, prevRun} from "./RunIdOf.sol";

/// S6c C5 (Codex r24). Production Brains rejects an illegal TOP, an illegal SECOND and top == second at think(), before caching anything,
/// so a hidden confident guard can never roll onto an illegal second through Kernel -> Brains -> Engine. This suite pins that on the
/// real Kernel + Engine + Brains stack (mock chip answers), and documents the Rules-level precondition (legal, distinct top / second).
contract OutguardModesChipsTest is BrainsFixture {
    uint8 constant ANS0 = 0 | (2 << 2) | (1 << 4);
    uint8 constant ANS1 = 2 | (3 << 2) | (2 << 4);
    uint8 constant ANS2 = 3 | (0 << 2) | (3 << 4);
    /// opening room: R(1) is illegal. top R, second S, conf 1
    uint8 constant ILLEGAL_TOP = 1 | (2 << 2) | (1 << 4);
    /// top A, second R (illegal), conf 1
    uint8 constant ILLEGAL_SECOND = 0 | (1 << 2) | (1 << 4);
    bytes32 constant LAYOUT = keccak256("BrainM3L.personal.v1");

    MultiCPU internal multi;
    uint16 internal edM;

    function setUp() public {
        multi = new MultiCPU();
        multi.add(11, ANS0, 186, 4149);
        multi.add(12, ANS1, 186, 4150);
        multi.add(13, ANS2, 186, 4151);
        _fixtureBase(address(multi));
        uint16 setM = _addSet([uint256(11), 12, 13], [address(encM3L), address(encM3L), address(encM3L)], EVAL_GAS);
        edM = _addChipsEdition(setM);
    }

    function _personal(address p) internal view returns (bytes32 h) {
        uint256[8] memory w;
        for (uint256 i; i < 8; i++) w[i] = brains.personalWord(p, LAYOUT, i);
        return keccak256(abi.encode(w));
    }

    /// one bad answer from guard `g`: think reverts BadChipOutput and changes NOTHING; the other two guards think fine; the commit goes
    /// through but the reveal is refused (ForecastsMissing with exactly the other two bits ready)
    function _case(uint8 g, uint8 bad) internal {
        address p = _fresh(edM);
        bytes32 worldBefore = keccak256(abi.encode(engine.snapshot(p)));
        bytes32 persBefore = _personal(p);
        (uint8 m0, IOutguardEngine.Forecasts memory f0) = _fc(p);
        multi.setByte(11 + g, bad);
        vm.expectRevert(_err(ChipCall.BadChipOutput.selector));
        vm.prank(p);
        brains.think(p, g, ridOf(address(game), p), turnOf(address(game), p));
        // nothing moved: cache, world (snapshot incl. notebooks and revision), personal notebook
        (uint8 m1, IOutguardEngine.Forecasts memory f1) = _fc(p);
        assertEq(m1, m0, "cache readyMask unchanged");
        assertEq(keccak256(abi.encode(f1)), keccak256(abi.encode(f0)), "cached forecasts unchanged");
        assertEq(keccak256(abi.encode(engine.snapshot(p))), worldBefore, "world + shared notebooks unchanged");
        assertEq(_personal(p), persBefore, "personal notebook unchanged");
        // the other guards are fine
        for (uint8 j; j < 3; j++) {
            if (j != g) _think(p, j);
        }
        (uint8 mask,) = _fc(p);
        assertEq(mask, 7 & ~(uint8(1) << g), "only the refused guard has no forecast");
        // a reveal with that forecast is impossible
        _commit(p, 0);
        vm.roll(vm.getBlockNumber() + 2);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.ForecastsMissing.selector, mask));
        vm.prank(p);
        game.reveal(p, 0, SALT);
        assertEq(keccak256(abi.encode(engine.snapshot(p))), worldBefore, "refused reveal left the world untouched");
        // and the guard can think again once its chip answers legally
        multi.setByte(11 + g, g == 0 ? ANS0 : (g == 1 ? ANS1 : ANS2));
        _think(p, g);
        (mask,) = _fc(p);
        assertEq(mask, 7);
    }

    function test_C5_illegalSecond_guard0() public {
        _case(0, ILLEGAL_SECOND);
    }

    function test_C5_illegalSecond_guard1() public {
        _case(1, ILLEGAL_SECOND);
    }

    function test_C5_illegalSecond_guard2() public {
        _case(2, ILLEGAL_SECOND);
    }

    function test_C5_illegalTop_guard0() public {
        _case(0, ILLEGAL_TOP);
    }

    function test_C5_illegalTop_guard1() public {
        _case(1, ILLEGAL_TOP);
    }

    function test_C5_illegalTop_guard2() public {
        _case(2, ILLEGAL_TOP);
    }

    // ------------------------------------------------------------------ Rules entry: precondition documented by a test

    /// Rules._checkChips validates only the TOP. An illegal G1 SECOND (production Brains never lets one through) is not rejected by the
    /// library: in lockdown it feeds G1b WITHOUT a hidden roll (Easy here), and G1b's planned room is NONE (255). The caller's precondition
    /// (legal, distinct top / second) is what the C5 stack tests above enforce at think().
    function test_C5_rulesLockdownG1b_illegalSecondIsCallerPrecondition() public view {
        string memory rj = vm.readFile("test/vectors/modes_rules.json");
        uint256 n = abi.decode(vm.parseJson(rj, ".vectors[*].id"), (uint256[])).length;
        bool found;
        for (uint256 i; i < n && !found; i++) {
            string memory k = string.concat(".vectors[", vm.toString(i), "].");
            uint256[] memory sb = vm.parseJsonUintArray(rj, string.concat(k, "state_before"));
            uint256[] memory chip = vm.parseJsonUintArray(rj, string.concat(k, "chip_out"));
            if (sb[4] != 3 || chip.length != 3 || vm.parseJsonUint(rj, string.concat(k, "mode")) != 0) continue;
            if (vm.parseJsonUint(rj, string.concat(k, "shown")) != 255) continue;
            R.State memory s = _state(sb);
            uint8 bad = 255;
            for (uint8 m; m < 4; m++) {
                if ((R.legalMask(s.room) >> m) & 1 == 0) bad = m;
            }
            if (bad == 255) continue;
            found = true;
            uint256[] memory nbv = vm.parseJsonUintArray(rj, string.concat(k, "nb"));
            uint8[3] memory top;
            uint8[3] memory sec;
            uint8[3] memory conf;
            for (uint256 g; g < 3; g++) {
                top[g] = uint8(chip[g] & 3);
                sec[g] = uint8((chip[g] >> 2) & 3);
                conf[g] = uint8((chip[g] >> 4) & 3);
            }
            sec[0] = bad; // G1's second is illegal in this room
            assertTrue(sec[0] != top[0], "second differs from top");
            (, , uint256[55] memory ev,) = R.resolveModes(
                s,
                [nbv[0], nbv[1], nbv[2]],
                uint8(vm.parseJsonUint(rj, string.concat(k, "move"))),
                uint256(vm.parseJsonBytes32(rj, string.concat(k, "seed"))),
                true,
                top,
                sec,
                conf,
                0,
                R.SHOWN_NONE
            );
            assertEq(ev[27 + 12], 1, "G1b present in lockdown");
            assertEq(ev[28 + 12], 255, "G1b target = dest of the illegal second = NONE");
        }
        assertTrue(found, "a lockdown chips row with an illegal move exists");
    }

    function _state(uint256[] memory a) internal pure returns (R.State memory s) {
        s = R.State(
            uint8(a[0]), uint8(a[1]), uint8(a[2]), uint8(a[3]), uint8(a[4]), uint8(a[5]), uint8(a[6]), uint8(a[7]), uint8(a[8]),
            uint8(a[9]), uint8(a[10]), uint8(a[11]), uint8(a[12]), uint8(a[13]), uint8(a[14]), uint8(a[15]), uint8(a[16]),
            uint8(a[17]), uint8(a[18]), uint8(a[19]), uint8(a[20])
        );
    }
}

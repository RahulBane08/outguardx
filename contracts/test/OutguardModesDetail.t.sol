// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";
import {OutguardEngine} from "../src/OutguardEngine.sol";
import {IOutguardEngine} from "../src/IOutguardEngine.sol";

/// S6d T6 (Codex r25 D4): the TurnDetail packed word, decoded field by field against the S6a vectors (modes_rules.json), for Medium and Hard.
/// Each house (M0) row is loaded into a REAL Engine proxy by raw storage writes (world word + play-mode notebook record + a prevSeed / runId
/// that makes the Engine compute the row's shown guard), one `step` is run with the row's seed and move, and the emitted word is compared with
/// the word built here FROM THE ROW ALONE (the expectation never touches the Engine's packer).
contract OutguardModesDetailTest is Test {
    bytes32 internal constant EBASE = 0xe9a90263238fa7a85f776beaec685b28a00b6f8d89e205836565944578943d00;
    bytes32 internal constant TD = keccak256("TurnDetail(address,uint32,uint256)");

    OutguardEngine internal eng;
    string internal rj;
    IOutguardEngine.Forecasts internal none;

    function setUp() public {
        address impl = address(new OutguardEngine());
        eng = OutguardEngine(
            address(new ERC1967Proxy(impl, abi.encodeCall(OutguardEngine.initialize, (address(this), address(this)))))
        );
        rj = vm.readFile("test/vectors/modes_rules.json");
    }

    struct Row {
        uint8 mode;
        uint8 shown;
        uint8 move;
        uint256 seed;
        uint256[] sb;
        uint256[] nb;
        uint256[] ev;
        uint256[] p1;
        uint256[] rolls;
        uint256[] topF;
        uint256 nChip;
    }

    struct Cov {
        uint256 rows;
        uint256 sentinel;
        uint256 rolled;
        uint256 g1bAbsent;
        uint256 g1bPresent;
        uint256 catchers;
        uint256 near;
        uint256 random;
        uint256 stunNew;
        uint256[4] shownCnt;
        uint256 finalDiffers;
    }

    function _k(uint256 i, string memory f) internal pure returns (string memory) {
        return string.concat(".vectors[", vm.toString(i), "].", f);
    }

    function _load(uint256 i) internal view returns (Row memory r) {
        r.mode = uint8(vm.parseJsonUint(rj, _k(i, "mode")));
        uint256 sh = vm.parseJsonUint(rj, _k(i, "shown"));
        r.shown = sh == 255 ? 3 : uint8(sh);
        r.move = uint8(vm.parseJsonUint(rj, _k(i, "move")));
        r.seed = uint256(vm.parseJsonBytes32(rj, _k(i, "seed")));
        r.nChip = vm.parseJsonUintArray(rj, _k(i, "chip_out")).length;
        r.sb = vm.parseJsonUintArray(rj, _k(i, "state_before"));
        r.nb = vm.parseJsonUintArray(rj, _k(i, "nb"));
        r.ev = vm.parseJsonUintArray(rj, _k(i, "events"));
        r.p1 = vm.parseJsonUintArray(rj, _k(i, "p1_room"));
        r.rolls = vm.parseJsonUintArray(rj, _k(i, "rolls"));
        r.topF = vm.parseJsonUintArray(rj, _k(i, "top_final"));
    }

    function _n() internal view returns (uint256) {
        return abi.decode(vm.parseJson(rj, ".vectors[*].id"), (uint256[])).length;
    }

    // ------------------------------------------------------------------ raw loading

    function _slot(address p, uint256 off) internal pure returns (bytes32) {
        return keccak256(abi.encode(p, uint256(EBASE) + off));
    }

    function _recSlot(address p, uint8 pm) internal pure returns (uint256) {
        uint256 inner = uint256(keccak256(abi.encode(p, uint256(EBASE) + 4)));
        return uint256(keccak256(abi.encode(uint256(pm), inner)));
    }

    /// the Engine's World word, from the row's state_before (state_fields order); byte layout per OutguardEngine.World
    function _worldWord(Row memory r, uint32 runId) internal pure returns (uint256 w) {
        uint256[] memory s = r.sb;
        uint256 stun = s[6] | (s[7] << 1) | (s[8] << 2);
        uint256 last4 = s[17] | (s[18] << 2) | (s[19] << 4) | (s[20] << 6);
        w = s[0] | (s[1] << 8) | (s[2] << 16) | (s[3] << 24) | (s[4] << 32) | (s[5] << 40) | (stun << 48);
        w |= (s[9] << 56) | (s[10] << 64) | (s[11] << 72) | (s[12] << 80) | (s[13] << 88);
        w |= (s[14] << 96) | (s[15] << 104) | (s[16] << 112) | (last4 << 120);
        // last6 (u16 @128) and last6Len (@144) stay 0; mode (@152) = 0 house; editionId (@160, u16) = 0; exists @176 = 1
        w |= uint256(1) << 176;
        w |= uint256(runId) << 184;
        w |= uint256(1) << 216; // revision 1
        w |= uint256(r.mode) << 248; // playMode
    }

    /// load the row into a fresh player of the Engine; returns the player
    function _load2(Row memory r, uint256 idx) internal returns (address p) {
        p = address(uint160(0x7000 + idx));
        uint8 stunMask = uint8(r.sb[6] | (r.sb[7] << 1) | (r.sb[8] << 2));
        uint8 turn = uint8(r.sb[2]);
        uint32 runId = 1;
        uint256 prev;
        if (r.mode == 1 && r.shown != 3) {
            // find a runId (turn 0) or a prevSeed (turn > 0) for which the Engine's own rule shows the row's guard
            bool found;
            for (uint256 c = 1; c < 400 && !found; c++) {
                if (turn == 0) {
                    runId = uint32(c);
                    found = R.shownGuard(p, runId, 0, 0, stunMask, 1) == r.shown;
                } else {
                    prev = uint256(keccak256(abi.encode("prev", idx, c)));
                    found = R.shownGuard(p, 1, turn, prev, stunMask, 1) == r.shown;
                }
            }
            require(found, "no runId / prevSeed shows the row's guard");
        } else if (r.mode == 1) {
            // every guard stunned: nothing to show, any value
            prev = 1;
        }
        vm.store(address(eng), _slot(p, 1), bytes32(_worldWord(r, runId)));
        vm.store(address(eng), bytes32(_recSlot(p, r.mode)), bytes32(r.nb[1]));
        // notebooks as stored: payload G1 | G3 << 128 with epoch == lastEpoch (no fade): the vector's nb is already the EFFECTIVE set
        vm.store(address(eng), bytes32(_recSlot(p, r.mode) + 1), bytes32(r.nb[0] | (r.nb[2] << 128) | (uint256(1) << 160) | (uint256(1) << 192)));
        if (prev != 0) vm.store(address(eng), _slot(p, 5), bytes32(prev));
        assertEq(eng.playMode(p), r.mode, "loaded play mode");
        assertEq(eng.shownGuard(p), r.shown, "loaded: the Engine shows the row's guard");
    }

    // ------------------------------------------------------------------ expectation from the row ONLY

    function _expect(Row memory r) internal pure returns (uint256 e, uint256[11] memory f) {
        uint256[] memory ev = r.ev;
        f[0] = r.sb[2]; // turn before the move
        f[1] = r.mode;
        f[2] = r.shown; // 3 = none
        f[3] = ev[5] | (ev[6] << 1) | (ev[7] << 2); // stunNew G1..G3
        f[4] = ev[8]; // catchers mask (G1, G2, G3, G1b)
        f[5] = ev[1]; // near
        f[6] = ev[45] | (ev[48] << 1) | (ev[51] << 2) | (ev[54] << 3); // random-placement mask
        // placed rooms (255 = absent) x4
        uint256 placed;
        for (uint256 g; g < 4; g++) {
            uint256 isPlaced = ev[43 + 3 * g];
            uint256 room = isPlaced == 1 ? ev[44 + 3 * g] : 255;
            placed |= room << (8 * g);
        }
        f[7] = placed;
        f[8] = r.p1[0] | (r.p1[1] << 8) | (r.p1[2] << 16);
        f[9] = r.topF[0] | (r.topF[1] << 2) | (r.topF[2] << 4);
        f[10] = r.rolls[0] | (r.rolls[1] << 17) | (r.rolls[2] << 34);
        e = f[0] | (f[1] << 8) | (f[2] << 10) | (f[3] << 12) | (f[4] << 15) | (f[5] << 19) | (f[6] << 20) | (f[7] << 24) | (f[8] << 56)
            | (f[9] << 80) | (f[10] << 86);
    }

    function _got(uint256 d) internal pure returns (uint256[11] memory g) {
        g[0] = d & 0xff;
        g[1] = (d >> 8) & 3;
        g[2] = (d >> 10) & 3;
        g[3] = (d >> 12) & 7;
        g[4] = (d >> 15) & 15;
        g[5] = (d >> 19) & 1;
        g[6] = (d >> 20) & 15;
        g[7] = (d >> 24) & 0xffffffff;
        g[8] = (d >> 56) & 0xffffff;
        g[9] = (d >> 80) & 0x3f;
        g[10] = (d >> 86) & ((uint256(1) << 51) - 1);
    }

    function _run(uint256 playModeWanted) internal {
        Cov memory cov;
        uint256 n = _n();
        for (uint256 i; i < n; i++) {
            Row memory r = _load(i);
            if (r.mode != playModeWanted || r.nChip != 0 || r.sb[14] != R.ACTIVE) continue;
            address p = _load2(r, i);
            uint32 rid = eng.snapshot(p).runId;
            vm.recordLogs();
            eng.step(p, r.move, r.seed, none);
            Vm.Log[] memory logs = vm.getRecordedLogs();
            uint256 packed;
            uint256 nEv;
            for (uint256 j; j < logs.length; j++) {
                if (logs[j].emitter == address(eng) && logs[j].topics[0] == TD) {
                    packed = abi.decode(logs[j].data, (uint256));
                    nEv++;
                    assertEq(address(uint160(uint256(logs[j].topics[1]))), p, "indexed player");
                    assertEq(uint256(logs[j].topics[2]), rid, "indexed runId");
                }
            }
            assertEq(nEv, 1, "exactly one TurnDetail per Medium / Hard step");
            (uint256 exp, uint256[11] memory f) = _expect(r);
            uint256[11] memory g = _got(packed);
            string memory tag = string.concat("row ", vm.toString(i), " field ");
            assertEq(g[0], f[0], string.concat(tag, "turn"));
            assertEq(g[1], f[1], string.concat(tag, "playMode"));
            assertEq(g[2], f[2], string.concat(tag, "shown"));
            assertEq(g[3], f[3], string.concat(tag, "stunNew"));
            assertEq(g[4], f[4], string.concat(tag, "catchers mask"));
            assertEq(g[5], f[5], string.concat(tag, "near"));
            assertEq(g[6], f[6], string.concat(tag, "random mask"));
            assertEq(g[7], f[7], string.concat(tag, "placed rooms (255 = G1b absent)"));
            assertEq(g[8], f[8], string.concat(tag, "pass-1 planned rooms"));
            assertEq(g[9], f[9], string.concat(tag, "final tops"));
            assertEq(g[10], f[10], string.concat(tag, "hide rolls (65536 = none)"));
            assertEq(packed, exp, string.concat(tag, "whole word"));
            assertEq(packed >> 137, 0, "no stray bits above 136");
            // coverage of what the rows can distinguish
            cov.rows++;
            for (uint256 g2; g2 < 3; g2++) {
                if (r.rolls[g2] == 65536) cov.sentinel++;
                else cov.rolled++;
            }
            if (r.ev[52] == 1) cov.g1bPresent++;
            else cov.g1bAbsent++;
            if (r.ev[8] != 0) cov.catchers++;
            if (r.ev[1] == 1) cov.near++;
            if (f[6] != 0) cov.random++;
            if (f[3] != 0) cov.stunNew++;
            cov.shownCnt[r.shown]++;
            if (r.topF[0] | (r.topF[1] << 2) | (r.topF[2] << 4) != 0) cov.finalDiffers++;
        }
        assertGt(cov.rows, 60, "enough rows");
        assertGt(cov.sentinel, 0, "rows with the 65536 sentinel");
        assertGt(cov.rolled, 0, "rows with real rolls");
        assertGt(cov.g1bAbsent, 0, "rows with G1b absent (255)");
        assertGt(cov.g1bPresent, 0, "rows with G1b present (lockdown)");
        assertGt(cov.catchers, 0, "rows with a catch mask");
        assertGt(cov.near, 0, "rows with near");
        assertGt(cov.random, 0, "rows with a random placement");
        assertGt(cov.stunNew, 0, "rows with a new stun");
        if (playModeWanted == 1) {
            assertGt(cov.shownCnt[0], 0, "Medium shown = G1");
            assertGt(cov.shownCnt[1], 0, "Medium shown = G2");
            assertGt(cov.shownCnt[2], 0, "Medium shown = G3");
            assertGt(cov.shownCnt[3], 0, "Medium shown = none (all stunned)");
        } else {
            assertEq(cov.shownCnt[0] + cov.shownCnt[1] + cov.shownCnt[2], 0, "Hard shows nothing");
        }
    }

    function test_T6_turnDetail_everyField_medium() public {
        _run(1);
    }

    function test_T6_turnDetail_everyField_hard() public {
        _run(2);
    }

    /// Easy emits no TurnDetail (documented, Codex r25 D1): every Easy house row steps without the event
    function test_T6_easy_noTurnDetail() public {
        uint256 n = _n();
        uint256 done;
        for (uint256 i; i < n && done < 20; i++) {
            Row memory r = _load(i);
            if (r.mode != 0 || r.nChip != 0 || r.sb[14] != R.ACTIVE) continue;
            address p = address(uint160(0x9000 + i));
            r.mode = 0;
            vm.store(address(eng), _slot(p, 1), bytes32(_worldWord(r, 1)));
            vm.store(address(eng), _slot(p, 2), bytes32(r.nb[1]));
            vm.store(address(eng), _slot(p, 3), bytes32(r.nb[0] | (r.nb[2] << 128)));
            vm.recordLogs();
            eng.step(p, r.move, r.seed, none);
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 j; j < logs.length; j++) {
                assertTrue(logs[j].topics[0] != TD, "Easy emits no TurnDetail");
            }
            done++;
        }
        assertEq(done, 20);
    }
}

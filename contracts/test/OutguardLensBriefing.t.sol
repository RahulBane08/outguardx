// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";
import {OutguardEngine} from "../src/OutguardEngine.sol";
import {OutguardLens} from "../src/OutguardLens.sol";
import {IOutguardEngine} from "../src/IOutguardEngine.sol";
import {ModesKernelBase} from "./OutguardKernelModes.t.sol";
import {ridOf, turnOf, prevRun} from "./RunIdOf.sol";

/// Stand-ins for the two Kernel reads the briefing makes (engine(), brains()) and the one Brains read (forecasts()).
contract LensKernelMock {
    address public engine;
    address public brains;

    constructor(address e, address b) {
        engine = e;
        brains = b;
    }
}

contract LensBrainsMock {
    uint8 public ready;
    IOutguardEngine.Forecasts internal f;

    function set(uint8 r, uint256 c0, uint256 c1, uint256 c2) external {
        ready = r;
        uint256[3] memory c = [c0, c1, c2];
        for (uint256 g; g < 3; g++) {
            f.top[g] = uint8(c[g] & 3);
            f.second[g] = uint8((c[g] >> 2) & 3);
            f.conf[g] = uint8((c[g] >> 4) & 3);
        }
    }

    function forecasts(address) external view returns (uint8, IOutguardEngine.Forecasts memory) {
        return (ready, f);
    }
}

/// flat view of a Briefing: the 47 ints of the vector `out` array (modes_briefing.json), so one loop compares every field
library BriefFlat {
    function flat(OutguardLens.Briefing memory b) internal pure returns (uint256[47] memory o) {
        for (uint256 g; g < 3; g++) {
            o[g] = b.pos[g];
            o[8 + g] = b.top[g];
            o[11 + g] = b.second[g];
            o[14 + g] = b.conf[g];
            o[17 + g] = b.T[g];
            o[20 + g] = b.confident[g] ? 1 : 0;
        }
        o[3] = b.room;
        o[4] = b.mask;
        o[5] = b.alert;
        o[6] = b.lockdown ? 1 : 0;
        o[7] = b.opening;
        for (uint256 g; g < 4; g++) {
            OutguardLens.Arrow memory a = b.arrows[g];
            o[23 + 6 * g] = a.present ? 1 : 0;
            o[24 + 6 * g] = a.room;
            o[25 + 6 * g] = a.q;
            o[26 + 6 * g] = a.n;
            o[27 + 6 * g] = a.num;
            o[28 + 6 * g] = a.den;
        }
    }
}

/// S6e B1..B3, B5v: Lens.briefing against the vectors of sim modes.public_briefing (test/vectors/modes_briefing.json, made by
/// runs/s23/work/s6e_briefing_vectors.py). Every row is loaded into a REAL Engine proxy by raw storage writes (the way the T6 test does),
/// the Lens reads it through a mock Kernel / Brains, and all 47 output ints are compared with the sim's.
contract OutguardLensBriefingVectorsTest is Test {
    using BriefFlat for OutguardLens.Briefing;

    bytes32 internal constant EBASE = 0xe9a90263238fa7a85f776beaec685b28a00b6f8d89e205836565944578943d00;
    string internal bj;
    OutguardEngine internal eng;
    LensBrainsMock internal br;
    OutguardLens internal lens;
    uint256 internal n;

    function setUp() public {
        vm.roll(1000);
        address impl = address(new OutguardEngine());
        eng = OutguardEngine(
            address(new ERC1967Proxy(impl, abi.encodeCall(OutguardEngine.initialize, (address(this), address(this)))))
        );
        br = new LensBrainsMock();
        lens = new OutguardLens(address(new LensKernelMock(address(eng), address(br))), address(0));
        bj = vm.readFile("test/vectors/modes_briefing.json");
        n = abi.decode(vm.parseJson(bj, ".rows[*].id"), (uint256[])).length;
    }

    struct Row {
        uint256[] inp;
        uint256[] nb;
        uint256[] out;
    }

    function _k(uint256 i, string memory f) internal pure returns (string memory) {
        return string.concat(".rows[", vm.toString(i), "].", f);
    }

    function _row(uint256 i) internal view returns (Row memory r) {
        r.inp = vm.parseJsonUintArray(bj, _k(i, "in"));
        r.nb = vm.parseJsonUintArray(bj, _k(i, "nb"));
        r.out = vm.parseJsonUintArray(bj, _k(i, "out"));
    }

    function _slot(address p, uint256 off) internal pure returns (bytes32) {
        return keccak256(abi.encode(p, uint256(EBASE) + off));
    }

    function _recSlot(address p, uint8 pm) internal pure returns (uint256) {
        uint256 inner = uint256(keccak256(abi.encode(p, uint256(EBASE) + 4)));
        return uint256(keccak256(abi.encode(uint256(pm), inner)));
    }

    /// Engine World word from the row's state (inp[6..26], export_rules_vectors order); layout per OutguardEngine.World
    function _worldWord(Row memory r, uint32 runId, uint8 pm) internal pure returns (uint256 w) {
        uint256[] memory s = new uint256[](21);
        for (uint256 k; k < 21; k++) {
            s[k] = r.inp[6 + k];
        }
        uint256 stun = s[6] | (s[7] << 1) | (s[8] << 2);
        uint256 last4 = s[17] | (s[18] << 2) | (s[19] << 4) | (s[20] << 6);
        w = s[0] | (s[1] << 8) | (s[2] << 16) | (s[3] << 24) | (s[4] << 32) | (s[5] << 40) | (stun << 48);
        w |= (s[9] << 56) | (s[10] << 64) | (s[11] << 72) | (s[12] << 80) | (s[13] << 88);
        w |= (s[14] << 96) | (s[15] << 104) | (s[16] << 112) | (last4 << 120);
        w |= uint256(r.inp[2] == 0 ? 0 : 1) << 152; // execution mode: chips if the row carries chip bytes
        w |= uint256(1) << 176; // exists
        w |= uint256(runId) << 184;
        w |= uint256(1) << 216; // revision
        w |= uint256(pm) << 248; // play mode
    }

    /// load row r as play mode `pm` (the row's own, or 0 for the Easy twin) into player slot `idx`; the Engine itself must show the row's guard
    function _put(Row memory r, uint256 idx, uint8 pm) internal returns (address p) {
        p = address(uint160(0x7000 + idx));
        uint8 stunMask = uint8(r.inp[12] | (r.inp[13] << 1) | (r.inp[14] << 2));
        uint8 turn = uint8(r.inp[8]);
        uint8 shown = r.inp[1] == 255 ? 3 : uint8(r.inp[1]);
        uint32 runId = 1;
        uint256 prev = 1;
        if (pm == 1 && shown != 3) {
            bool found;
            for (uint256 c = 1; c < 400 && !found; c++) {
                if (turn == 0) {
                    runId = uint32(c);
                    found = R.shownGuard(p, runId, 0, 0, stunMask, 1) == shown;
                } else {
                    prev = uint256(keccak256(abi.encode("prev", idx, c)));
                    found = R.shownGuard(p, 1, turn, prev, stunMask, 1) == shown;
                }
            }
            require(found, "no runId / prevSeed shows the row's guard");
        }
        vm.store(address(eng), _slot(p, 1), bytes32(_worldWord(r, runId, pm)));
        if (pm == 0) {
            vm.store(address(eng), _slot(p, 2), bytes32(r.nb[1]));
            vm.store(address(eng), _slot(p, 3), bytes32(r.nb[0] | (r.nb[2] << 128)));
        } else {
            vm.store(address(eng), bytes32(_recSlot(p, pm)), bytes32(r.nb[1]));
            vm.store(address(eng), bytes32(_recSlot(p, pm) + 1), bytes32(r.nb[0] | (r.nb[2] << 128) | (uint256(1) << 160) | (uint256(1) << 192)));
        }
        if (pm == 1) vm.store(address(eng), _slot(p, 5), bytes32(prev));
        // chips rows: the mock Brains answers with the row's three chip bytes, all three thought
        if (r.inp[2] != 0) br.set(7, r.inp[3], r.inp[4], r.inp[5]);
        assertEq(eng.playMode(p), pm, "loaded play mode");
        assertEq(eng.shownGuard(p), pm == 1 ? shown : 3, "loaded: the Engine shows the row's guard");
    }

    // ------------------------------------------------------------------ B1: every field of every row

    function test_B1_everyRow_everyField_equalsSim() public {
        uint256[3] memory byMode;
        uint256 chips;
        uint256 g1bEasy;
        uint256 g1bMedium;
        uint256 allStunned;
        uint256 stunnedMedium;
        uint256[4] memory shownCnt;
        uint256 opening;
        for (uint256 i; i < n; i++) {
            Row memory r = _row(i);
            address p = _put(r, i, uint8(r.inp[0]));
            uint256[47] memory got = lens.briefing(p).flat();
            for (uint256 j; j < 47; j++) {
                assertEq(got[j], r.out[j], string.concat("row ", vm.toString(i), " out[", vm.toString(j), "]"));
            }
            OutguardLens.Briefing memory b = lens.briefing(p);
            assertEq(b.playMode, r.inp[0], "playMode");
            assertEq(b.shown, r.inp[1] == 255 ? 3 : r.inp[1], "shown index (3 = none)");
            byMode[r.inp[0]]++;
            if (r.inp[2] != 0) chips++;
            if (r.inp[0] == 0 && b.arrows[3].present) g1bEasy++;
            if (r.inp[0] == 1 && b.arrows[3].present) g1bMedium++;
            if (r.inp[0] == 1 && r.inp[12] + r.inp[13] + r.inp[14] == 3) allStunned++;
            if (r.inp[0] == 1 && r.inp[12] + r.inp[13] + r.inp[14] >= 1) stunnedMedium++;
            shownCnt[b.shown]++;
            if (r.inp[21] != 0) opening++;
        }
        assertGt(byMode[0], 60, "Easy rows");
        assertGt(byMode[1], 100, "Medium rows");
        assertGt(byMode[2], 100, "Hard rows");
        assertGt(chips, 40, "chips rows");
        assertGt(g1bEasy, 10, "Easy lockdown G1b arrows");
        assertGt(g1bMedium, 5, "Medium lockdown with G1 shown: G1b arrow");
        assertGt(allStunned, 10, "Medium shown = none because every guard is stunned");
        assertGt(stunnedMedium, 30, "Medium rows with stunned guards (shown is never one of them)");
        assertGt(shownCnt[0] + shownCnt[1] + shownCnt[2], 100, "rows with a shown guard");
        assertGt(shownCnt[0], 10, "shown G1");
        assertGt(shownCnt[1], 10, "shown G2");
        assertGt(shownCnt[2], 10, "shown G3");
        assertGt(opening, 5, "rows with the gate half open");
    }

    // ------------------------------------------------------------------ B2: hidden fields are exactly zero

    /// from (playMode, shown) ALONE: who is visible. Easy all; Medium only the shown guard; Hard nobody. G1b follows G1.
    function _visible(uint256 mode, uint256 shown, uint256 slot) internal pure returns (bool) {
        if (mode == 0) return true;
        if (mode == 2) return false;
        return shown == (slot == 3 ? 0 : slot);
    }

    function test_B2_hiddenFieldsExactlyZero_visibleEqualEasyTwin() public {
        uint256 hiddenNonZeroInEasy;
        uint256 visibleCompared;
        for (uint256 i; i < n; i++) {
            Row memory r = _row(i);
            if (r.inp[0] == 0) continue;
            address pm = _put(r, i, uint8(r.inp[0]));
            uint256[47] memory m = lens.briefing(pm).flat();
            // the SAME state as an Easy run: the full, unhidden briefing
            address pe = _put(r, 5000 + i, 0);
            uint256[47] memory e = lens.briefing(pe).flat();
            uint256 shown = r.inp[1] == 255 ? 3 : r.inp[1];
            for (uint256 g; g < 4; g++) {
                bool vis = _visible(r.inp[0], shown, g);
                for (uint256 f; f < 6; f++) {
                    uint256 got = m[23 + 6 * g + f];
                    if (vis) {
                        assertEq(got, e[23 + 6 * g + f], "a visible arrow is exactly the Easy arrow of the same state");
                        if (f == 0 && got != 0) visibleCompared++;
                    } else {
                        assertEq(got, 0, string.concat("hidden arrow field row ", vm.toString(i)));
                        if (e[23 + 6 * g + f] != 0) hiddenNonZeroInEasy++;
                    }
                }
                if (g == 3) continue;
                uint256[5] memory idx = [8 + g, 11 + g, 14 + g, 17 + g, 20 + g];
                for (uint256 f; f < 5; f++) {
                    if (vis) {
                        assertEq(m[idx[f]], e[idx[f]], "a visible guard's forecast fields equal the Easy ones");
                    } else {
                        assertEq(m[idx[f]], 0, string.concat("hidden guard field row ", vm.toString(i)));
                        if (e[idx[f]] != 0) hiddenNonZeroInEasy++;
                    }
                }
            }
            // the non-guard fields are the same in every mode
            for (uint256 j; j < 8; j++) {
                assertEq(m[j], e[j], "positions / room / mask / alert / lockdown / opening do not depend on the mode");
            }
        }
        // discriminating: hiding really removed something in most rows (the Easy twin has non-zero values where Medium / Hard show 0)
        assertGt(hiddenNonZeroInEasy, 1000, "the hidden fields were non-zero in the Easy twin (zero is not just emptiness)");
        assertGt(visibleCompared, 30, "Medium rows whose shown arrow was compared with the Easy arrow");
    }

    // ------------------------------------------------------------------ B3: odds exactness

    function _bruteK(uint16 optMask, uint8 planned) internal pure returns (uint256 k) {
        uint8[16] memory o;
        uint256 cnt;
        for (uint8 r; r < 16; r++) {
            if ((optMask >> r) & 1 == 1) o[cnt++] = r;
        }
        for (uint256 v; v < 65536; v++) {
            if (o[v % cnt] == planned) k++;
        }
    }

    function test_B3_oddsTable_equalsSim() public view {
        uint256 cnt = abi.decode(vm.parseJson(bj, ".odds[*][0]"), (uint256[])).length;
        assertGt(cnt, 400, "odds rows");
        for (uint256 i; i < cnt; i++) {
            uint256[] memory o = vm.parseJsonUintArray(bj, string.concat(".odds[", vm.toString(i), "]"));
            (uint64 num, uint64 den, uint8 nn) = lens.arrowOdds(uint16(o[0]), uint16(o[1]), uint8(o[2]));
            assertEq(nn, o[3], "n options");
            assertEq(num, o[5], string.concat("odds num row ", vm.toString(i)));
            assertEq(den, o[6], "odds den");
            assertEq(den, uint256(1) << 32, "den = 2^32");
        }
    }

    function test_B3_oddsExactAtExtremes() public view {
        // q = 0: the guard never goes random: odds exactly 1 whatever the options
        (uint64 num, uint64 den, uint8 nn) = lens.arrowOdds(0, 0x7c, 4);
        assertEq(num, den, "q = 0: odds exactly 1");
        assertEq(nn, 5, "n = 5 options");
        // q = 0 and the planned room is not an option: still 1 (the planned room is what it plays; k only matters for the random share)
        (num, den,) = lens.arrowOdds(0, 0x7c, 9);
        assertEq(num, den, "q = 0, planned outside the options: 1");
        // q = 65535: random almost always. 4 options, planned = first: k = 16384
        (num,,) = lens.arrowOdds(65535, 0x3c, 2);
        assertEq(num, uint256(1) * 65536 + uint256(65535) * 16384, "q = 65535, n = 4, first option");
        // q = 65535, planned outside the options: only the 1/65536 non-random share counts
        (num,,) = lens.arrowOdds(65535, 0x3c, 9);
        assertEq(num, 65536, "q = 65535, planned not an option: exactly 65536 / 2^32");
        // n = 1: the only option is the planned room: odds exactly 1 for every q
        for (uint256 q; q < 65536; q += 4099) {
            (num, den, nn) = lens.arrowOdds(uint16(q), uint16(1 << 7), 7);
            assertEq(nn, 1, "n = 1");
            assertEq(num, den, "n = 1: odds exactly 1");
        }
        (num, den,) = lens.arrowOdds(65535, uint16(1 << 7), 7);
        assertEq(num, den, "n = 1, q = 65535: exactly 1");
        // the headline row: q 29491, 4 options, planned = first => 66.25%
        (num, den, nn) = lens.arrowOdds(29491, 0x3c, 2);
        assertEq(nn, 4);
        assertEq(num, (65536 - 29491) * 65536 + 29491 * 16384, "66.25% numerator");
        assertEq(uint256(num) * 10000 / den, 6625, "66.25%");
        // k is NOT the same for every option when n does not divide 65536 (n = 3, 5): first options get the extra pick value
        (uint64 n0,,) = lens.arrowOdds(29491, 0x0e, 1);
        (uint64 n1,,) = lens.arrowOdds(29491, 0x0e, 2);
        (uint64 n2,,) = lens.arrowOdds(29491, 0x0e, 3);
        assertEq(n0, (65536 - 29491) * 65536 + 29491 * 21846, "n = 3, option 0: k = 21846");
        assertEq(n1, (65536 - 29491) * 65536 + 29491 * 21845, "n = 3, option 1: k = 21845");
        assertEq(n2, (65536 - 29491) * 65536 + 29491 * 21845, "n = 3, option 2: k = 21845");
    }

    /// the closed form against a brute-force count of the 65536 pick values (independent of the formula), n = 1..5 and 8
    function test_B3_closedFormEqualsBruteForce() public view {
        uint16[7] memory masks = [uint16(0x0004), 0x0006, 0x000e, 0x003c, 0x007c, 0x01fe, 0x0a95];
        for (uint256 mi; mi < masks.length; mi++) {
            uint16 m = masks[mi];
            for (uint8 pl; pl < 16; pl++) {
                (uint64 num,, uint8 nn) = lens.arrowOdds(29491, m, pl);
                uint256 k = (m >> pl) & 1 == 1 ? _bruteK(m, pl) : 0;
                assertEq(num, (65536 - 29491) * 65536 + 29491 * k, string.concat("mask ", vm.toString(m), " planned ", vm.toString(pl)));
                assertGt(nn, 0);
            }
        }
    }

    // ------------------------------------------------------------------ B5v: the briefing never reads a seed

    function test_B5v_vectors_sameStateTwoBlockContexts_identicalBriefing() public {
        uint256 checked;
        for (uint256 i; i < n; i += 2) {
            Row memory r = _row(i);
            address p = _put(r, i, uint8(r.inp[0]));
            vm.setBlockhash(block.number - 1, bytes32(uint256(keccak256(abi.encode("A", i))) & ~uint256(1)));
            vm.prevrandao(bytes32(uint256(0xAAAA)));
            bytes32 a = keccak256(abi.encode(lens.briefing(p)));
            uint256 here = block.number;
            vm.roll(here + 5);
            vm.setBlockhash(block.number - 1, bytes32(uint256(keccak256(abi.encode("B", i))) | 1));
            vm.prevrandao(bytes32(uint256(0xBBBB)));
            bytes32 b = keccak256(abi.encode(lens.briefing(p)));
            vm.roll(here);
            assertEq(a, b, string.concat("briefing depends on the block context, row ", vm.toString(i)));
            checked++;
        }
        assertGt(checked, 150);
    }
}

/// S6e live: the real Kernel + Engine + Brains stack (mock chips). House (M0) and chips editions, all three play modes.
contract OutguardLensBriefingLiveTest is ModesKernelBase {
    using BriefFlat for OutguardLens.Briefing;

    OutguardLens internal lens;

    function setUp() public override {
        super.setUp();
        lens = new OutguardLens(address(game), address(0));
    }

    function _thinkOk(address p) internal returns (bool) {
        for (uint8 g; g < 3; g++) {
            vm.prank(p);
            try brains.think(p, g, ridOf(address(game), p), turnOf(address(game), p)) {} catch {
                return false;
            }
        }
        return true;
    }

    function _p1(uint256 d, uint256 g) internal pure returns (uint256) {
        return (d >> (56 + 8 * g)) & 0xff;
    }

    /// what the turn's Rules call says about the Easy plan (plan does not depend on move or seed)
    function _easyPlan(address p, bool chips) internal view returns (uint256[55] memory ev) {
        IOutguardEngine.Snapshot memory sn = engine.snapshot(p);
        uint8 mv = _firstLegal(p);
        uint8[3] memory z;
        if (chips) {
            (, IOutguardEngine.Forecasts memory f) = brains.forecasts(p);
            (,, ev) = R.resolveMode(sn.s, sn.nb, mv, 12345, true, f.top, f.second, f.conf);
        } else {
            (,, ev) = R.resolveMode(sn.s, sn.nb, mv, 12345, false, z, z, z);
        }
    }

    /// walk up to `turns` turns of one run; at every turn check the briefing against the Engine / Rules / TurnDetail. Returns turns checked.
    function _walk(uint16 ed, uint8 pm, bool chips, uint8 turns) internal returns (uint256 checked) {
        address p = _newRun(ed, pm);
        for (uint8 t; t < turns && _active(p); t++) {
            if (chips && !_thinkOk(p)) return checked;
            OutguardLens.Briefing memory b = lens.briefing(p);
            IOutguardEngine.Snapshot memory sn = engine.snapshot(p);
            assertEq(b.playMode, pm, "briefing playMode");
            assertEq(b.shown, engine.shownGuard(p), "briefing shown == Engine.shownGuard");
            assertEq(b.room, sn.s.room, "room");
            assertEq(b.mask, game.legalMoves(p), "mask == legal moves");
            assertEq(b.alert, sn.s.alert, "alert");
            assertEq(b.lockdown, sn.s.alert == 3, "lockdown");
            assertEq(b.pos[0], sn.s.pos1);
            assertEq(b.pos[1], sn.s.pos2);
            assertEq(b.pos[2], sn.s.pos3);
            uint256[55] memory ev;
            if (pm == 0) ev = _easyPlan(p, chips);
            if (chips) {
                (uint8 rm, IOutguardEngine.Forecasts memory f) = brains.forecasts(p);
                assertEq(rm, 7);
                if (pm == 0) {
                    for (uint256 g; g < 3; g++) {
                        assertEq(b.top[g], f.top[g], "Easy chips: the briefing shows the Brains forecast (top)");
                        assertEq(b.second[g], f.second[g], "second");
                        assertEq(b.conf[g], f.conf[g], "conf");
                    }
                }
            }
            if (pm == 0) {
                for (uint256 g; g < 4; g++) {
                    assertEq(b.arrows[g].present ? 1 : 0, ev[27 + 4 * g], "Easy: arrow present == Rules plan present");
                    if (b.arrows[g].present) {
                        assertEq(b.arrows[g].room, ev[28 + 4 * g], "Easy: arrow room == Rules planned room");
                        assertEq(b.arrows[g].q, ev[29 + 4 * g], "Easy: q == Rules q");
                        assertEq(b.arrows[g].n, ev[30 + 4 * g], "Easy: n == Rules option count");
                    }
                }
            }
            vm.recordLogs();
            _turn(p, _firstLegal(p), keccak256(abi.encode("bhL", p, t)));
            Vm.Log[] memory logs = vm.getRecordedLogs();
            if (pm != 0) {
                (bool ok, uint256 d) = _detail(logs);
                assertTrue(ok, "TurnDetail emitted");
                for (uint256 g; g < 3; g++) {
                    if (b.shown == g) {
                        assertTrue(b.arrows[g].present, "the shown guard has an arrow");
                        assertEq(b.arrows[g].room, _p1(d, g), "the shown arrow room == the guard's real pass-1 plan (TurnDetail)");
                    } else {
                        assertFalse(b.arrows[g].present, "no arrow for a hidden guard");
                    }
                }
            }
            checked++;
        }
    }

    function test_L1_house_M0_path_allModes() public {
        for (uint8 pm; pm < 3; pm++) {
            assertGe(_walk(edHouse, pm, false, 8), 3, "house turns checked (a run may end early on a catch)");
        }
    }

    function test_L2_chips_path_allModes() public {
        for (uint8 pm; pm < 3; pm++) {
            assertGt(_walk(edChips, pm, true, 3), 0, "chips turns checked");
        }
    }

    function test_L3_chips_notReady_named() public {
        address p = _newRun(edChips, 1);
        vm.expectRevert(abi.encodeWithSelector(OutguardLens.NotReady.selector, uint8(0)));
        lens.briefing(p);
        uint8 mask;
        // think one guard at a time: 1 (G1), 3 (G1+G2), 7 (all)
        for (uint8 k; k < 3; k++) {
            vm.prank(p);
            brains.think(p, k, ridOf(address(game), p), turnOf(address(game), p));
            mask |= uint8(1 << k);
            if (mask != 7) {
                vm.expectRevert(abi.encodeWithSelector(OutguardLens.NotReady.selector, mask));
                lens.briefing(p);
            }
        }
        assertEq(lens.briefing(p).playMode, 1, "all three thought: briefing works");
        // another player: only G3 thought -> mask 4
        address q = _newRun(edChips, 2);
        vm.prank(q);
        brains.think(q, 2, ridOf(address(game), q), turnOf(address(game), q));
        vm.expectRevert(abi.encodeWithSelector(OutguardLens.NotReady.selector, uint8(4)));
        lens.briefing(q);
        // the turn is played: the cache is stale -> not ready again
        _turn(p, _firstLegal(p), keccak256("nr"));
        vm.expectRevert(abi.encodeWithSelector(OutguardLens.NotReady.selector, uint8(0)));
        lens.briefing(p);
    }

    function test_L4_house_needsNoThink_and_noLiveRun_named() public {
        // never begun
        vm.expectRevert(abi.encodeWithSelector(OutguardLens.NoLiveRun.selector));
        lens.briefing(address(0xF00D));
        // house run: no think needed, any mode
        for (uint8 pm; pm < 3; pm++) {
            address p = _newRun(edHouse, pm);
            assertEq(lens.briefing(p).playMode, pm);
            // ended (forfeited) run: no briefing
            _forfeit(p);
            vm.expectRevert(abi.encodeWithSelector(OutguardLens.NoLiveRun.selector));
            lens.briefing(p);
        }
        // paused on a rescue offer (the Engine holds it CAUGHT): no briefing either
        address q = _toPending(1);
        vm.expectRevert(abi.encodeWithSelector(OutguardLens.NoLiveRun.selector));
        lens.briefing(q);
    }

    /// H6b: same stored state, different blockhashes / randomness: the briefing is identical before, during and after the seed block is known
    function test_B5_H6b_liveBriefingIndependentOfSeed() public {
        for (uint8 kind; kind < 2; kind++) {
            for (uint8 pm; pm < 3; pm++) {
                address p = _newRun(kind == 0 ? edHouse : edChips, pm);
                if (kind == 1) _thinkAll(p);
                uint8 mv = _firstLegal(p);
                bytes32 before_ = keccak256(abi.encode(lens.briefing(p)));
                uint256 cb = _commitAt(p, mv);
                assertEq(keccak256(abi.encode(lens.briefing(p))), before_, "commit does not change the briefing");
                vm.roll(cb + 2);
                vm.setBlockhash(cb + 1, _bhLow("seedA", 0));
                vm.prevrandao(bytes32(uint256(1)));
                bytes32 a = keccak256(abi.encode(lens.briefing(p)));
                vm.setBlockhash(cb + 1, _bhLow("seedB", 1));
                vm.setBlockhash(cb + 1 + 0, _bhLow("seedB", 1));
                vm.prevrandao(bytes32(uint256(2)));
                bytes32 b = keccak256(abi.encode(lens.briefing(p)));
                assertEq(a, b, "same state, two seeds: identical briefing");
                assertEq(a, before_, "and equal to the one before the seed existed");
                // the reveal then consumes whichever seed; (the next turn's briefing is a new state, not compared)
                vm.prank(p);
                game.reveal(p, mv, SALT);
            }
        }
    }

    /// Medium / Hard live: every hidden field is exactly zero while the Easy twin of the same state shows them
    function test_B2_live_hardHidesEverything_mediumShowsOne() public {
        address ph = _newRun(edHouse, 2);
        OutguardLens.Briefing memory h = lens.briefing(ph);
        assertEq(h.shown, 3, "Hard shows nobody");
        uint256[47] memory f = h.flat();
        for (uint256 j = 8; j < 47; j++) {
            assertEq(f[j], 0, string.concat("Hard: field ", vm.toString(j), " is exactly 0"));
        }
        address pm = _newRun(edHouse, 1);
        OutguardLens.Briefing memory m = lens.briefing(pm);
        assertLt(m.shown, 3, "Medium turn 0 shows one guard");
        for (uint256 g; g < 3; g++) {
            if (g == m.shown) {
                assertTrue(m.arrows[g].present);
                assertGt(m.arrows[g].num, 0);
            } else {
                assertEq(m.top[g] + m.second[g] + m.conf[g] + m.T[g], 0, "hidden guard forecast fields are 0");
                assertFalse(m.confident[g]);
                assertFalse(m.arrows[g].present);
                assertEq(uint256(m.arrows[g].room) + m.arrows[g].q + m.arrows[g].n + m.arrows[g].num + m.arrows[g].den, 0);
            }
        }
        assertFalse(m.arrows[3].present, "no lockdown at turn 0");
    }
}

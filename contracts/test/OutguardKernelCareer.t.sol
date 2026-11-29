// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OutguardRules as R} from "../src/OutguardRules.sol";
import {OutguardKernel} from "../src/OutguardKernel.sol";
import {OutguardLens} from "../src/OutguardLens.sol";
import {ChipCall} from "../src/ChipCall.sol";
import {IRescueRun} from "../src/IOutguardRescue.sol";
import {MultiCPUOther} from "./mocks/ChipMocks.sol";
import {BrainsV2} from "./OutguardBrains.t.sol";
import {ModesKernelBase} from "./OutguardKernelModes.t.sol";
import {OutguardKernelV2} from "./OutguardKernelUUPS.t.sol";
import {OutguardKernelV90ce17c} from "./fixtures/OutguardKernelV90ce17c.sol";
import {ridOf, turnOf, prevRun, untilOf} from "./RunIdOf.sol";

/// S26 C1 (spec S25 spec-counters.txt, D1-D9, T1-T10): the Kernel career counters + Lens.careerView.
/// Fixtures: ModesKernelBase = real Kernel + Engine + Brains proxies with mock chips, the rescue module 0xB0B, edHouse (v2 house), edChips (v2 chips).
/// Every revert test names its error. Turn helpers THINK automatically on a chips edition (reveal needs all three forecasts).
abstract contract CareerHelpers is ModesKernelBase {
    bytes32 internal constant LAYOUT = 0xc5285411a2d1a837c110a4d857f831cc12c5a960e6c9522d226ec155a9d38700;
    bytes32 internal constant IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    uint40 internal constant FAR = type(uint40).max;
    address internal constant SK = address(0x5E55);
    address internal constant STRANGER = address(0xBAD);

    // find kinds
    uint8 internal constant K_CATCH = 0; // catches went up
    uint8 internal constant K_ESCAPE = 1; // run ESCAPED
    uint8 internal constant K_OFFER = 2; // run PENDING (rescue offered)
    uint8 internal constant K_DEAD = 3; // run CAUGHT (terminal catch)
    uint8 internal constant K_ANY = 4; // any outcome

    // ------------------------------------------------------------------ career reads / writes

    function _c(address p) internal view returns (OutguardKernel.Career memory) {
        return game.career(p);
    }

    function _sum(OutguardKernel.Career memory c) internal pure returns (uint256) {
        return uint256(c.a) + c.r + c.s + c.h;
    }

    function _sameCareer(OutguardKernel.Career memory x, OutguardKernel.Career memory y, string memory m) internal pure {
        assertEq(x.escapes, y.escapes, string.concat(m, ": escapes"));
        assertEq(x.best, y.best, string.concat(m, ": best"));
        assertEq(x.a, y.a, string.concat(m, ": a"));
        assertEq(x.r, y.r, string.concat(m, ": r"));
        assertEq(x.s, y.s, string.concat(m, ": s"));
        assertEq(x.h, y.h, string.concat(m, ": h"));
        assertEq(x.curE, y.curE, string.concat(m, ": curE"));
        assertEq(x.curM, y.curM, string.concat(m, ": curM"));
        assertEq(x.curH, y.curH, string.concat(m, ": curH"));
        assertEq(x.bestE, y.bestE, string.concat(m, ": bestE"));
        assertEq(x.bestM, y.bestM, string.concat(m, ": bestM"));
        assertEq(x.bestH, y.bestH, string.concat(m, ": bestH"));
        assertEq(x.lastMode, y.lastMode, string.concat(m, ": lastMode"));
        assertEq(x.hintE, y.hintE, string.concat(m, ": hintE"));
        assertEq(x.hintM, y.hintM, string.concat(m, ": hintM"));
        assertEq(x.hintH, y.hintH, string.concat(m, ": hintH"));
    }

    /// careers is Layout field #8 (engine+open+closedAt = slot 0, rescueModule 1, runs 2, commitHash 3, keys 4, until 5, editions 6,
    /// rescueModuleSet+brains+brainsSet 7, careers 8)
    function _careerSlot(address p) internal pure returns (bytes32) {
        return keccak256(abi.encode(p, uint256(LAYOUT) + 8));
    }

    function _setCareer(address p, OutguardKernel.Career memory c) internal {
        uint256 w = uint256(c.escapes) | (uint256(c.best) << 32) | (uint256(c.a) << 40) | (uint256(c.r) << 72) | (uint256(c.s) << 104)
            | (uint256(c.h) << 136) | (uint256(c.curE) << 168) | (uint256(c.curM) << 176) | (uint256(c.curH) << 184)
            | (uint256(c.bestE) << 192) | (uint256(c.bestM) << 200) | (uint256(c.bestH) << 208) | (uint256(c.lastMode) << 216)
            | (uint256(c.hintE) << 224) | (uint256(c.hintM) << 232) | (uint256(c.hintH) << 240);
        vm.store(address(game), _careerSlot(p), bytes32(w));
    }

    function _newEasy() internal returns (address p) {
        p = _pl();
        _startPM(p, 0, 0);
    }

    // ------------------------------------------------------------------ turns (auto-think on chips editions)

    function _turnA(address p, uint8 mv, uint256 sk) internal {
        vm.roll(vm.getBlockNumber() + sk);
        if (game.getEdition(game.runEdition(p)).brainsSetId != 0) _thinkAll(p);
        _commit(p, mv);
        _reveal(p, mv);
    }

    function _hit(IRescueRun.Run memory r, uint8 pre, uint8 kind) internal pure returns (bool) {
        if (kind == K_ANY) return true;
        if (kind == K_CATCH) return r.catches > pre;
        if (kind == K_ESCAPE) return r.status == R.ESCAPED;
        if (kind == K_OFFER) return r.status == 4;
        return r.status == R.CAUGHT;
    }

    /// first (legal move, commit-block shift) attempt whose turn ends as `kind`; the state is rolled back either way
    function _findA(address p, uint8 kind, uint256 maxTry) internal returns (bool, uint8, uint256) {
        uint8 pre = game.getRun(p).catches;
        uint256 blk = vm.getBlockNumber();
        for (uint256 i; i < maxTry; i++) {
            (uint8 mv, uint256 sk) = _pick(p, i);
            uint256 snap = vm.snapshotState();
            _turnA(p, mv, sk);
            bool hit = _hit(game.getRun(p), pre, kind);
            vm.revertToState(snap);
            vm.roll(blk);
            if (hit) return (true, mv, sk);
        }
        return (false, 0, 0);
    }

    /// advance one turn and KEEP it: with `wantCatch` the first attempt that catches, else the first that stays ACTIVE and uncaught
    function _stepB(address p, bool wantCatch) internal returns (bool) {
        uint8 pre = game.getRun(p).catches;
        uint256 blk = vm.getBlockNumber();
        for (uint256 i; i < 400; i++) {
            (uint8 mv, uint256 sk) = _pick(p, i);
            uint256 snap = vm.snapshotState();
            _turnA(p, mv, sk);
            IRescueRun.Run memory r = game.getRun(p);
            bool good = wantCatch ? r.catches > pre : (r.catches == pre && r.status == R.ACTIVE);
            if (good) return true;
            vm.revertToState(snap);
            vm.roll(blk);
        }
        return false;
    }

    function _stepA(address p, bool wantCatch) internal {
        require(_stepB(p, wantCatch), "no step found");
    }

    /// play move `mv` (some commit-block shift) without a catch and keep the run ACTIVE; false if no shift works
    function _playMove(address p, uint8 mv) internal returns (bool) {
        uint8 pre = game.getRun(p).catches;
        uint256 blk = vm.getBlockNumber();
        for (uint256 sk; sk < 60; sk++) {
            uint256 snap = vm.snapshotState();
            _turnA(p, mv, sk);
            IRescueRun.Run memory r = game.getRun(p);
            if (r.catches == pre && r.status == R.ACTIVE) return true;
            vm.revertToState(snap);
            vm.roll(blk);
        }
        return false;
    }

    /// walk without catches until ONE move from the exit: that escaping (move, shift). The run stays ACTIVE, the escape is not played.
    /// false when the walk ran out of turns first (TIMEOUT) or got stuck: use another player (_escapeRun).
    function _tryEscapeReady(address p) internal returns (bool, uint8, uint256) {
        for (uint256 i; i < 30; i++) {
            (bool ok, uint8 m, uint256 s) = _findA(p, K_ESCAPE, 16);
            if (ok) return (true, m, s);
            if (game.getRun(p).status != R.ACTIVE || !_stepB(p, false)) return (false, 0, 0);
        }
        return (false, 0, 0);
    }

    /// a fresh Easy player one move from the exit (the blind walk times out for some addresses, so up to 8 players are tried)
    function _escapeRun() internal returns (address p, uint8 mv, uint256 sk) {
        for (uint256 i; i < 8; i++) {
            p = _newEasy();
            bool ok;
            (ok, mv, sk) = _tryEscapeReady(p);
            if (ok) return (p, mv, sk);
        }
        revert("no escape position");
    }

    /// walk without catches until the run ends as TIMEOUT or ESCAPED (`want`); ESCAPED prefers an escaping move, TIMEOUT refuses one
    function _toTimeout(address p) internal {
        while (game.getRun(p).status == R.ACTIVE) {
            uint8 pre = game.getRun(p).catches;
            uint256 blk = vm.getBlockNumber();
            bool done;
            for (uint256 i; i < 400 && !done; i++) {
                (uint8 mv, uint256 sk) = _pick(p, i);
                uint256 snap = vm.snapshotState();
                _turnA(p, mv, sk);
                IRescueRun.Run memory r = game.getRun(p);
                if (r.catches == pre && (r.status == R.ACTIVE || r.status == R.TIMEOUT)) {
                    done = true;
                } else {
                    vm.revertToState(snap);
                    vm.roll(blk);
                }
            }
            require(done, "no step found");
        }
    }

    /// a catch twice, out of the Cell: the next catch is the 3rd
    function _toTwoCatches(address p) internal {
        while (game.getRun(p).catches < 2) _stepA(p, true);
        while (game.getRun(p).room == 0) _stepA(p, false);
    }

    // ------------------------------------------------------------------ gas

    function _cool(address p) internal {
        address[7] memory a = [
            address(game), address(engine), address(brains),
            address(uint160(uint256(vm.load(address(game), IMPL_SLOT)))),
            address(uint160(uint256(vm.load(address(engine), IMPL_SLOT)))),
            address(uint160(uint256(vm.load(address(brains), IMPL_SLOT)))), p
        ];
        for (uint256 i; i < a.length; i++) vm.cool(a[i]);
    }

    /// gas of ONE startRun, measured from a cold start (every touched contract cooled) and rolled back afterwards, so measurements are independent
    function _gasStart(address p, uint8 pm, uint16 ed, bool fourArg) internal returns (uint256 used) {
        uint256 snap = vm.snapshotState();
        _cool(p);
        vm.prank(p);
        uint32 pv = prevRun(address(game)); // cheatcodes outside the measured window
        bool lg = _legacyNow();
        uint256 g0 = gasleft();
        _startCompatPv(address(0), 0, ed, pm, fourArg, pv, lg);
        used = g0 - gasleft();
        vm.revertToState(snap);
    }

    /// start + forfeit, so the player's NEXT start is a "later" start
    function _startAndForfeit(address p, uint16 ed) internal {
        vm.prank(p);
        _startCompat(address(0), 0, ed, 0, false);
        _forfeit(p);
    }
}

// ====================================================================================================
// T1-T7, T9: counters on the current implementation
// ====================================================================================================
contract OutguardKernelCareerTest is CareerHelpers {
    OutguardLens internal lens;

    function setUp() public override {
        super.setUp();
        lens = new OutguardLens(address(game), address(0));
    }

    function _view(address p) internal view returns (uint32 runs, uint32 esc, uint8 best, uint32[4] memory mv) {
        return lens.careerView(p);
    }

    function _runs(address p) internal view returns (uint32 runs) {
        (runs,,,) = lens.careerView(p);
    }

    // ------------------------------------------------------------------ layout / sizes

    /// careers sits at Layout slot 8: a raw write at that slot is what career() reads (a wrong offset would read zero)
    function test_layout_careerIsLastField_slot8() public {
        address p = address(0xC0FFEE);
        _setCareer(p, OutguardKernel.Career({escapes: 7, best: 12, a: 1, r: 2, s: 3, h: 4, curE: 0, curM: 0, curH: 0, bestE: 0, bestM: 0, bestH: 0, lastMode: 0, hintE: 0, hintM: 0, hintH: 0}));
        _sameCareer(_c(p), OutguardKernel.Career({escapes: 7, best: 12, a: 1, r: 2, s: 3, h: 4, curE: 0, curM: 0, curH: 0, bestE: 0, bestM: 0, bestH: 0, lastMode: 0, hintE: 0, hintM: 0, hintH: 0}), "slot 8, packed 168 bits");
        (uint32 runs, uint32 esc, uint8 best, uint32[4] memory mv) = _view(p);
        assertEq(runs, 0);
        assertEq(esc, 7);
        assertEq(best, 12);
        assertEq(mv[0], 1);
        assertEq(mv[1], 2);
        assertEq(mv[2], 3);
        assertEq(mv[3], 4);
    }

    function test_sizes_kernelAndLens() public view {
        assertLe(kernelImpl.code.length, 23_000, "Kernel runtime <= 23,000 B"); // S34 streaks + packed top-10 boards (slot hints, rank word) + bound declineRescue: 22,533 B (+2,723); 23,000 keeps 1,576 B under EIP-170 for later fixes. Before: H7: was 19,000 (18,577 B); the 4 identity checks + the new arg cost ~465 B; no-ambush (rules v3 edition + beginNoAmbush branch): 19,721 B; commit expected run / turn: 19,810 B (EIP-170 limit 24,576)
        assertLe(address(lens).code.length, 24_576, "Lens runtime <= 24,576 B (EIP-170)");
    }

    // ------------------------------------------------------------------ T1

    /// T1: every move id counts in its OWN field (A=0 r, R=1, S=2, H=3), checked on all four fields after every reveal
    function test_T1_everyMoveIdCountsItsOwnField() public {
        address p = _newEasy();
        uint32[4] memory exp;
        for (uint256 turn; turn < 22; turn++) {
            if (exp[0] >= 2 && exp[1] >= 2 && exp[2] >= 2 && exp[3] >= 2) break;
            uint8 mask = game.legalMoves(p);
            uint8 tried; // bitmask of moves already refused this turn
            bool played;
            for (uint8 k; k < 4 && !played; k++) {
                uint8 pick = 4;
                for (uint8 m; m < 4; m++) {
                    if ((mask >> m) & 1 == 1 && (tried >> m) & 1 == 0 && (pick == 4 || exp[m] < exp[pick])) pick = m;
                }
                if (pick == 4) break;
                if (_playMove(p, pick)) {
                    exp[pick]++;
                    played = true;
                } else {
                    tried |= uint8(1 << pick);
                }
            }
            require(played, "T1: no move playable");
            OutguardKernel.Career memory c = _c(p);
            assertEq(c.a, exp[0], "a = moves id 0");
            assertEq(c.r, exp[1], "r = moves id 1");
            assertEq(c.s, exp[2], "s = moves id 2");
            assertEq(c.h, exp[3], "h = moves id 3");
            assertEq(c.escapes, 0);
            assertEq(c.best, 255);
            (,,, uint32[4] memory mv) = _view(p);
            assertEq(mv[0], exp[0], "view a");
            assertEq(mv[1], exp[1], "view r");
            assertEq(mv[2], exp[2], "view s");
            assertEq(mv[3], exp[3], "view h");
        }
        assertTrue(exp[0] >= 1 && exp[1] >= 1 && exp[2] >= 1 && exp[3] >= 1, "T1 fixture exercised every move id");
    }

    // ------------------------------------------------------------------ T2

    /// T2: an escape counts +1 escape and best = the run's turn count = the PRE-move turn + 1
    function test_T2_escape_countsEscapeAndBestIsTurns() public {
        (address p, uint8 mv, uint256 sk) = _escapeRun();
        uint8 pre = game.getRun(p).turn;
        assertEq(_c(p).escapes, 0);
        assertEq(_c(p).best, 255, "no escape yet");
        _turnA(p, mv, sk);
        IRescueRun.Run memory r = game.getRun(p);
        assertEq(r.status, R.ESCAPED);
        assertEq(r.turn, pre + 1, "the run took pre + 1 turns");
        OutguardKernel.Career memory c = _c(p);
        assertEq(c.escapes, 1, "escapes + 1");
        assertEq(c.best, pre + 1, "best = pre-move turn + 1 (NOT o.turn + 1)");
        assertEq(_sum(c), uint256(pre) + 1, "every reveal counted once");
        (uint32 runs, uint32 esc, uint8 best,) = _view(p);
        assertEq(runs, 1, "the escaped run is finished");
        assertEq(esc, 1);
        assertEq(best, pre + 1);
    }

    // ------------------------------------------------------------------ T3

    /// T3: a slower escape keeps best; an equal one keeps it; a faster one replaces it. The escape turn count T is fixed by the run, so
    /// "best 12, escape at 17 / 12 / 9" becomes best = T - gap / T / T + 3 with the REAL T printed (the career slot is set with vm.store).
    function test_T3_bestKeepsFastest_slowerKeeps_equalKeeps_fasterReplaces() public {
        (address p, uint8 mv, uint256 sk) = _escapeRun();
        uint8 pre = game.getRun(p).turn;
        uint8 t = pre + 1;
        emit log_named_uint("T3: escape turn count T", t);
        require(t >= 3, "T3: escape too early to place a faster best below it");
        uint256 s0 = vm.snapshotState();

        // best 12 (here T - 2), escape at T: the OLD best is faster -> keeps it
        _setCareer(p, OutguardKernel.Career({escapes: 3, best: t - 2, a: 0, r: 0, s: 0, h: 0, curE: 0, curM: 0, curH: 0, bestE: 0, bestM: 0, bestH: 0, lastMode: 0, hintE: 0, hintM: 0, hintH: 0}));
        _turnA(p, mv, sk);
        assertEq(_c(p).best, t - 2, "slower escape keeps the faster best");
        assertEq(_c(p).escapes, 4, "but it still counts as an escape");
        vm.revertToState(s0);

        // best == T: equal keeps
        _setCareer(p, OutguardKernel.Career({escapes: 3, best: t, a: 0, r: 0, s: 0, h: 0, curE: 0, curM: 0, curH: 0, bestE: 0, bestM: 0, bestH: 0, lastMode: 0, hintE: 0, hintM: 0, hintH: 0}));
        _turnA(p, mv, sk);
        assertEq(_c(p).best, t, "equal keeps");
        assertEq(_c(p).escapes, 4);
        vm.revertToState(s0);

        // best T + 3 (slower old best), escape at T -> replaces with T
        _setCareer(p, OutguardKernel.Career({escapes: 3, best: t + 3, a: 0, r: 0, s: 0, h: 0, curE: 0, curM: 0, curH: 0, bestE: 0, bestM: 0, bestH: 0, lastMode: 0, hintE: 0, hintM: 0, hintH: 0}));
        _turnA(p, mv, sk);
        assertEq(_c(p).best, t, "faster escape replaces the best");
        vm.revertToState(s0);

        // best 255 (started, no escape): the first escape sets it
        _setCareer(p, OutguardKernel.Career({escapes: 0, best: 255, a: 0, r: 0, s: 0, h: 0, curE: 0, curM: 0, curH: 0, bestE: 0, bestM: 0, bestH: 0, lastMode: 0, hintE: 0, hintM: 0, hintH: 0}));
        _turnA(p, mv, sk);
        assertEq(_c(p).best, t, "first escape beats 255");
        vm.revertToState(s0);
    }

    // ------------------------------------------------------------------ T4

    function _assertNoEscape(address p, string memory m) internal view {
        OutguardKernel.Career memory c = _c(p);
        assertEq(c.escapes, 0, string.concat(m, ": escapes unchanged"));
        assertEq(c.best, 255, string.concat(m, ": best unchanged"));
        assertEq(_sum(c), game.getRun(p).turn, string.concat(m, ": one move counted per reveal"));
    }

    /// T4: normal turn, non-terminal catch, rescue offer, terminal catch, timeout: moves count, escapes / best do not move
    function test_T4_nonEscapeOutcomes_leaveEscapesAndBest() public {
        // normal turn
        address p1 = _newEasy();
        _stepA(p1, false);
        assertEq(game.getRun(p1).status, R.ACTIVE);
        _assertNoEscape(p1, "normal");
        // non-terminal catch (the 1st)
        address p2 = _newEasy();
        _stepA(p2, true);
        assertEq(game.getRun(p2).catches, 1);
        assertEq(game.getRun(p2).status, R.ACTIVE);
        _assertNoEscape(p2, "catch 1");
        // 3rd catch with the module set: rescue OFFER (PENDING)
        address p3 = _newEasy();
        _toTwoCatches(p3);
        (bool ok3, uint8 m3, uint256 s3) = _findA(p3, K_OFFER, 400);
        require(ok3, "no offer");
        _turnA(p3, m3, s3);
        assertEq(game.getRun(p3).status, PENDING);
        _assertNoEscape(p3, "rescue offer");
        // terminal catch: an edition with rescuePolicy 0 (the 3rd catch ends the run CAUGHT)
        uint16 edNo = game.addEdition(game.RULES_VERSION_V4(), game.MODE_PLAY_HASH(), 0, 0);
        game.setEditionOpen(edNo, true);
        address p4 = _newRun(edNo, 0);
        _toTwoCatches(p4);
        (bool ok4, uint8 m4, uint256 s4) = _findA(p4, K_DEAD, 400);
        require(ok4, "no terminal catch");
        _turnA(p4, m4, s4);
        assertEq(game.getRun(p4).status, R.CAUGHT);
        _assertNoEscape(p4, "terminal catch");
        // timeout
        address p5 = _newEasy();
        _toTimeout(p5);
        assertEq(game.getRun(p5).status, R.TIMEOUT);
        assertEq(game.getRun(p5).turn, 24);
        _assertNoEscape(p5, "timeout");
        assertEq(_c(p5).a + _c(p5).r + _c(p5).s + _c(p5).h, 24);
    }

    // ------------------------------------------------------------------ T5

    function _assertEndsUntouched(address p, OutguardKernel.Career memory before, uint32 runsWant, string memory m) internal view {
        _sameCareer(_c(p), before, m);
        assertEq(_runs(p), runsWant, string.concat(m, ": careerView.runs"));
    }

    /// T5: forfeit after some turns
    function test_T5_forfeit_countersUnchanged_runsCounted() public {
        address p = _newEasy();
        _toTurnMaybeChips(p, 2, false);
        assertEq(_runs(p), 0, "active run is not finished");
        OutguardKernel.Career memory before = _c(p);
        assertEq(before.a + before.r + before.s + before.h, 2);
        _forfeit(p);
        assertEq(game.getRun(p).status, R.CAUGHT);
        _assertEndsUntouched(p, before, 1, "forfeit");
    }

    /// T5: zero-turn forfeit (start, commit, nobody reveals)
    function test_T5_zeroTurnForfeit_countersUnchanged() public {
        address p = _newEasy();
        OutguardKernel.Career memory before = _c(p);
        assertEq(before.best, 255);
        assertEq(_sum(before), 0);
        _forfeit(p);
        assertEq(game.getRun(p).turn, 0);
        _assertEndsUntouched(p, before, 1, "zero-turn forfeit");
    }

    /// T5: declineRescue (player) and the lazy expiry (a stranger finalises after the window; and a new startRun finalises it)
    function test_T5_declineRescue_andLazyExpiry_countersUnchanged() public {
        address p = _toPending(0);
        assertEq(_runs(p), 0, "PENDING is unfinished");
        OutguardKernel.Career memory before = _c(p);
        vm.prank(p);
        game.declineRescue(p, ridOf(address(game), p), untilOf(address(game), p));
        assertEq(game.getRun(p).status, R.CAUGHT);
        _assertEndsUntouched(p, before, 1, "declineRescue");

        address q = _toPending(0);
        OutguardKernel.Career memory bq = _c(q);
        vm.roll(uint256(game.pendingUntil(q)) + 1);
        assertEq(_runs(q), 0, "expired but not finalised: still unfinished");
        vm.prank(STRANGER);
        game.declineRescue(q, ridOf(address(game), q), untilOf(address(game), q)); // anyone, after the window
        _assertEndsUntouched(q, bq, 1, "lazy expiry via declineRescue");

        address r = _toPending(0);
        OutguardKernel.Career memory br = _c(r);
        vm.roll(uint256(game.pendingUntil(r)) + 1);
        _startPM(r, edHouse, 0); // the next start finalises the expired offer first
        _sameCareer(_c(r), br, "lazy expiry via startRun");
        assertEq(game.getRun(r).runId, 2);
        assertEq(_runs(r), 1, "run 1 finished, run 2 active");
    }

    /// T5: repeated rescues: every accept leaves escapes/best alone and runs unchanged; each revealed move still counts once
    function test_T5_repeatedRescues_countersUnchanged_runsUnchanged() public {
        address p = _toPending(0);
        for (uint256 i; i < 2; i++) {
            OutguardKernel.Career memory before = _c(p);
            vm.prank(module);
            game.acceptRescue(p);
            assertEq(game.getRun(p).status, R.ACTIVE);
            _sameCareer(_c(p), before, "payRescue / accept");
            assertEq(_runs(p), 0, "PENDING -> ACTIVE leaves runs unchanged");
            while (game.getRun(p).room == 0) _stepA(p, false);
            (bool ok, uint8 mv, uint256 sk) = _findA(p, K_OFFER, 400);
            require(ok, "no repeated offer");
            _turnA(p, mv, sk);
            assertEq(game.getRun(p).status, PENDING);
            assertEq(_runs(p), 0);
        }
        OutguardKernel.Career memory c = _c(p);
        assertEq(c.escapes, 0);
        assertEq(c.best, 255);
        assertEq(_sum(c), game.getRun(p).turn, "moves = reveals");
    }

    /// T5: abandonRetired ends the run CAUGHT without a counter change
    function test_T5_abandonRetired_countersUnchanged() public {
        address p = _newRun(edChips, 0);
        _toTurnMaybeChips(p, 1, true);
        OutguardKernel.Career memory before = _c(p);
        assertEq(_sum(before), 1);
        MultiCPUOther cpu2 = new MultiCPUOther();
        cpu2.add(11, ANS0, 186, 4149);
        cpu2.add(12, ANS1, 186, 4150);
        cpu2.add(13, ANS2, 186, 4151);
        BrainsV2 v2 = new BrainsV2(address(cpu2), address(beacon), SETTLE_RESERVE);
        game.setOpen(false);
        vm.roll(game.closedAt() + 401);
        brains.upgradeToAndCall(address(v2), "");
        game.setOpen(true);
        vm.prank(p);
        game.abandonRetired(p, ridOf(address(game), p));
        assertEq(game.getRun(p).status, R.CAUGHT);
        _assertEndsUntouched(p, before, 1, "abandonRetired");
    }

    // ------------------------------------------------------------------ T6

    /// T6: the first start of a player sets best 255; the second leaves it; a start after a real escape keeps that best
    function test_T6_firstStartSets255_laterStartsKeep_escapeBestSurvivesStart() public {
        address p = _pl();
        address other = _pl();
        assertEq(_c(p).best, 0, "never started = 0");
        _startPM(p, 0, 0);
        assertEq(_c(p).best, 255, "first start: 255");
        assertEq(_c(other).best, 0, "another player is not touched");
        _forfeit(p);
        _startPM(p, 0, 0);
        assertEq(_c(p).best, 255, "second start leaves 255");
        _forfeit(p);
        // a real escape, then a new start
        (address q, uint8 mv, uint256 sk) = _escapeRun();
        _turnA(q, mv, sk);
        uint8 b = _c(q).best;
        assertEq(b, game.getRun(q).turn);
        assertTrue(b != 255 && b != 0);
        _startPM(q, 0, 0);
        assertEq(_c(q).best, b, "start after a real escape keeps best");
        assertEq(_c(q).escapes, 1);
    }

    // ------------------------------------------------------------------ T7

    /// T7: careerView.runs: none 0 / active 0 / after the end 1 / PENDING unfinished / expired PENDING before and after finalisation
    function test_T7_careerViewRuns() public {
        address p = _pl();
        assertEq(_runs(p), 0, "never started");
        _startPM(p, 0, 0);
        assertEq(_runs(p), 0, "active run: not finished");
        _forfeit(p);
        assertEq(_runs(p), 1, "after the end");
        _startPM(p, 0, 0);
        assertEq(_runs(p), 1, "second run active: only the first is finished");

        address q = _toPending(0);
        assertEq(_runs(q), 0, "PENDING is unfinished");
        vm.roll(uint256(game.pendingUntil(q)) + 1);
        assertEq(game.getRun(q).status, PENDING);
        assertEq(_runs(q), 0, "expired but unfinalised PENDING still counts as unfinished");
        vm.prank(STRANGER);
        game.declineRescue(q, ridOf(address(game), q), untilOf(address(game), q));
        assertEq(_runs(q), 1, "after the lazy finalisation");

        address r = _toPending(0);
        vm.prank(module);
        game.acceptRescue(r);
        assertEq(_runs(r), 0, "PENDING -> ACTIVE unchanged");
    }

    // ------------------------------------------------------------------ T9

    function _threeTurns() internal returns (address p) {
        p = _newEasy();
        _toTurnMaybeChips(p, 3, false);
    }

    /// T9: BadReveal (wrong salt) -> counters unchanged
    function test_T9_badReveal_countersUnchanged() public {
        address p = _threeTurns();
        OutguardKernel.Career memory before = _c(p);
        uint8 mv = _firstLegal(p);
        _commit(p, mv);
        vm.roll(vm.getBlockNumber() + 2);
        vm.prank(p);
        vm.expectRevert(OutguardKernel.BadReveal.selector);
        game.reveal(p, mv, keccak256("wrong salt"));
        _sameCareer(_c(p), before, "BadReveal");
        // the right reveal then counts exactly once
        vm.prank(p);
        game.reveal(p, mv, SALT);
        assertEq(_sum(_c(p)), _sum(before) + 1);
    }

    /// T9: an illegal committed move makes the Engine revert IllegalMove(room, move) -> counters unchanged
    function test_T9_illegalMove_countersUnchanged() public {
        address p = _newEasy();
        uint8 bad = 4;
        for (uint256 i; i < 20 && bad == 4; i++) {
            uint8 mask = game.legalMoves(p);
            for (uint8 m; m < 4; m++) {
                if ((mask >> m) & 1 == 0) {
                    bad = m;
                    break;
                }
            }
            if (bad == 4) _stepA(p, false);
        }
        require(bad != 4, "no illegal move found");
        OutguardKernel.Career memory before = _c(p);
        uint8 room = game.getRun(p).room;
        _commit(p, bad);
        vm.roll(vm.getBlockNumber() + 2);
        vm.prank(p);
        vm.expectRevert(abi.encodeWithSelector(R.IllegalMove.selector, room, bad));
        game.reveal(p, bad, SALT);
        _sameCareer(_c(p), before, "IllegalMove");
    }

    /// T9: a LATE revert (Brains.learn at the end of Engine.step fails with ChipCall.PinMismatch) -> counters unchanged; the retry counts once
    function test_T9_lateLearnRevert_countersUnchanged_retryCountsOnce() public {
        address p = _newRun(edChips, 0);
        _toTurnMaybeChips(p, 1, true);
        _thinkAll(p);
        uint8 mv = _firstLegal(p);
        uint256 cb = _commitAt(p, mv);
        vm.roll(cb + 2);
        OutguardKernel.Career memory before = _c(p);
        bytes memory code = address(encM3L).code;
        vm.etch(address(encM3L), hex"60006000fd");
        vm.prank(p);
        vm.expectRevert(ChipCall.PinMismatch.selector);
        game.reveal(p, mv, SALT);
        _sameCareer(_c(p), before, "late learn revert");
        vm.etch(address(encM3L), code);
        vm.prank(p);
        game.reveal(p, mv, SALT);
        assertEq(_sum(_c(p)), _sum(before) + 1, "the retry counted exactly once");
    }
}

// ====================================================================================================
// T8, T10, startRun gas bounds: the FROZEN 90ce17c Kernel behind the proxy, then the upgrade
// ====================================================================================================
contract OutguardKernelCareerUpgradeTest is CareerHelpers {
    OutguardLens internal lens;

    /// the proxy starts on the FROZEN 90ce17c Kernel (test/fixtures copy, contract name changed only)
    function _newKernelImpl() internal override returns (address) {
        legacyKernel = true; // pre-H7 ABI until the proxy is upgraded
        return address(new OutguardKernelV90ce17c());
    }

    function setUp() public override {
        super.setUp();
        lens = new OutguardLens(address(game), address(0));
    }

    function _upgradeNow() internal {
        address cur = address(new OutguardKernel());
        game.setOpen(false);
        vm.roll(vm.getBlockNumber() + 401);
        assertTrue(game.drained());
        game.upgradeToAndCall(cur, "");
        game.setOpen(true);
    }

    function _slots(address p, address q) internal view returns (bytes32[] memory s) {
        uint256 L = uint256(LAYOUT);
        uint256 n = game.editionCount();
        s = new bytes32[](4 + 2 * 4 + 3 * n);
        uint256 k;
        s[k++] = bytes32(L); // engine + open + closedAt
        s[k++] = bytes32(L + 1); // rescueModule
        s[k++] = bytes32(L + 6); // editions.length
        s[k++] = bytes32(L + 7); // rescueModuleSet + brains + brainsSet
        address[2] memory who = [p, q];
        for (uint256 w; w < 2; w++) {
            for (uint256 f = 2; f <= 5; f++) s[k++] = keccak256(abi.encode(who[w], L + f)); // runs, commitHash, keys, until
        }
        uint256 base = uint256(keccak256(abi.encode(L + 6)));
        for (uint256 i; i < 3 * n; i++) s[k++] = bytes32(base + i);
    }

    function _read(bytes32[] memory slots) internal view returns (bytes32[] memory v) {
        v = new bytes32[](slots.length);
        for (uint256 i; i < slots.length; i++) v[i] = vm.load(address(game), slots[i]);
    }

    // ------------------------------------------------------------------ T8

    /// T8: upgrade FROZEN 90ce17c -> current with a live run (and a PENDING one): every old Layout slot identical, careers zero, then the
    /// first post-upgrade escape records through the best == 0 path; then current -> test-V2 keeps the populated counters.
    function test_T8_upgradeFromFrozenImpl_slotsIdentical_careerZero_thenRecords_thenV2Keeps() public {
        address p = _pl();
        vm.prank(p);
        _startCompat(SK, FAR, 0, 0, false); // live run with a session key
        for (uint256 i; i < 3; i++) _stepA(p, false);
        address q = _toPending(0); // an open rescue offer (until slot non-zero)
        uint8 turnAtUpgrade = game.getRun(p).turn;
        bytes32[] memory slots = _slots(p, q);
        bytes32[] memory before = _read(slots);
        assertTrue(before[4] != bytes32(0), "p runs slot is populated");
        assertTrue(before[6] != bytes32(0), "p key slot populated");
        assertTrue(before[11] != bytes32(0), "q until slot populated (open rescue offer)");

        _upgradeNow();

        bytes32[] memory after_ = _read(slots);
        for (uint256 i; i < slots.length; i++) assertEq(after_[i], before[i], "old Layout slot identical after the upgrade");
        _sameCareer(_c(p), OutguardKernel.Career(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0), "p career zero");
        _sameCareer(_c(q), OutguardKernel.Career(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0), "q career zero");
        assertEq(game.getRun(p).turn, turnAtUpgrade);
        assertEq(game.getRun(q).status, PENDING);
        (uint32 runs0,,,) = lens.careerView(p);
        assertEq(runs0, 0, "the live run is unfinished");

        // the live run escapes AFTER the upgrade: best == 0 path
        (bool okE, uint8 mv, uint256 sk) = _tryEscapeReady(p);
        require(okE, "T8: no escape position for p");
        assertEq(_c(p).best, 0, "no startRun ran under the new impl: best is still 0");
        uint8 pre = game.getRun(p).turn;
        _turnA(p, mv, sk);
        assertEq(game.getRun(p).status, R.ESCAPED);
        OutguardKernel.Career memory c = _c(p);
        assertEq(c.escapes, 1, "escape recorded");
        assertEq(c.best, pre + 1, "best recorded through the best == 0 path");
        assertEq(_sum(c), uint256(pre) + 1 - turnAtUpgrade, "only post-upgrade reveals are counted (D9)");

        // a start under the new impl: best 12-style value survives (not 255, not 0)
        _startPM(p, 0, 0);
        assertEq(_c(p).best, pre + 1, "start keeps the recorded best");

        // current -> test-V2: populated counters survive
        OutguardKernel.Career memory populated = _c(p);
        OutguardKernel.Career memory popQ = _c(q);
        game.setOpen(false);
        vm.roll(vm.getBlockNumber() + 401);
        game.upgradeToAndCall(address(new OutguardKernelV2()), "");
        assertEq(OutguardKernelV2(address(game)).version(), 2);
        _sameCareer(_c(p), populated, "V2 keeps the populated career");
        _sameCareer(_c(q), popQ, "V2 keeps q");
    }

    // ------------------------------------------------------------------ T4 gas

    /// T4 (replaces test_T4_gas_easyStartRun_within2pct): startRun gas, cold, NEW vs the FROZEN impl on the same stack.
    /// first-ever start delta <= 23,500 (the ~22k zero -> non-zero write of best 255, 22.6k isolated / 20.1k not) and >= 18,000 (so the bound cannot pass vacuously);
    /// later start delta <= 3,300 (one cold SLOAD of the career slot + the H7 prev-run identity check and its calldata word: measured +532 over the old 2,600 bound; no-ambush rules-v3 check: house +3,276).
    function test_T4_gas_startRunDeltaBounds_vsFrozenImpl() public {
        uint16 edC = edChips;
        uint256 s0 = vm.snapshotState();
        // OLD (frozen): first-ever
        uint256 oldFirstH = _gasStart(address(0xF101), 0, 0, false);
        uint256 oldFirstC = _gasStart(address(0xF102), 0, edC, false);
        // OLD: later (a player that already ended a run)
        address l1 = address(0xF111);
        address l2 = address(0xF112);
        _startAndForfeit(l1, 0);
        _startAndForfeit(l2, edC);
        uint256 oldLaterH = _gasStart(l1, 0, 0, false);
        uint256 oldLaterC = _gasStart(l2, 0, edC, false);
        vm.revertToState(s0);

        _upgradeNow();
        uint256 newFirstH = _gasStart(address(0xF101), 0, 0, false);
        uint256 newFirstC = _gasStart(address(0xF102), 0, edC, false);
        _startAndForfeit(l1, 0);
        _startAndForfeit(l2, edC);
        uint256 newLaterH = _gasStart(l1, 0, 0, false);
        uint256 newLaterC = _gasStart(l2, 0, edC, false);

        emit log_named_uint("GAS startRun first-ever house  OLD", oldFirstH);
        emit log_named_uint("GAS startRun first-ever house  NEW", newFirstH);
        emit log_named_uint("GAS startRun first-ever chips  OLD", oldFirstC);
        emit log_named_uint("GAS startRun first-ever chips  NEW", newFirstC);
        emit log_named_uint("GAS startRun later house       OLD", oldLaterH);
        emit log_named_uint("GAS startRun later house       NEW", newLaterH);
        emit log_named_uint("GAS startRun later chips       OLD", oldLaterC);
        emit log_named_uint("GAS startRun later chips       NEW", newLaterC);
        assertLe(newFirstH, oldFirstH + 23_500, "first-ever start (house) delta <= 23,500");
        assertLe(newFirstC, oldFirstC + 23_500, "first-ever start (chips) delta <= 23,500");
        assertGe(newFirstH, oldFirstH + 18_000, "first-ever start (house) pays the zero -> non-zero write at START");
        assertGe(newFirstC, oldFirstC + 18_000, "first-ever start (chips) pays the zero -> non-zero write at START");
        assertLe(newLaterH, oldLaterH + 4_500, "later start (house) delta <= 4,500"); // S34: every start now writes lastMode (+ a lost run's streak reset) into the career slot: measured +3,980; client START limit 1,500,000
        assertLe(newLaterC, oldLaterC + 4_500, "later start (chips) delta <= 4,500");
        assertGe(newLaterH, oldLaterH, "later start (house) is not cheaper");
        assertGe(newLaterC, oldLaterC, "later start (chips) is not cheaper");
    }

    // ------------------------------------------------------------------ T10

    /// the reveal of (mv, sk) on `p`: gas used cold, and the complete tx limit estimate = the smallest call gas that still reaches the same
    /// outcome + 21,000 + 1,600 (100 calldata bytes at 16, the worst case). Returns also the used gas of a CONTROL reveal whose career slot is
    /// already non-zero (so used - control = what the legacy zero -> non-zero write cost).
    function _measure(address p, uint8 mv, uint256 sk, uint8 kind)
        internal
        returns (uint256 used, uint256 control, uint256 txLimit)
    {
        vm.roll(vm.getBlockNumber() + sk);
        if (game.getEdition(game.runEdition(p)).brainsSetId != 0) _thinkAll(p);
        _commit(p, mv);
        vm.roll(vm.getBlockNumber() + 2);
        bytes memory cd = abi.encodeCall(OutguardKernel.reveal, (p, mv, SALT));
        uint8 pre = game.getRun(p).catches;
        assertEq(vm.load(address(game), _careerSlot(p)), bytes32(0), "T10: the legacy run starts with a ZERO career slot (whole slot)");

        uint256 snap = vm.snapshotState();
        _cool(p);
        vm.prank(p);
        uint256 g0 = gasleft();
        (bool ok,) = address(game).call(cd);
        used = g0 - gasleft();
        assertTrue(ok, "T10: reveal succeeds");
        assertTrue(_hit(game.getRun(p), pre, kind), "T10: the reveal reaches the intended outcome");
        vm.revertToState(snap);

        // control: the slot already non-zero (best 255), same everything else
        vm.store(address(game), _careerSlot(p), bytes32(uint256(255) << 32));
        _cool(p);
        vm.prank(p);
        g0 = gasleft();
        (ok,) = address(game).call(cd);
        control = g0 - gasleft();
        assertTrue(ok);
        vm.revertToState(snap);

        // smallest call gas that still reaches the same outcome
        uint256 lo = 50_000; // fails
        uint256 hi = 1_500_000; // succeeds
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            uint256 sn = vm.snapshotState();
            _cool(p);
            vm.prank(p);
            (bool ok2,) = address(game).call{gas: mid}(cd);
            bool good = ok2 && _hit(game.getRun(p), pre, kind);
            vm.revertToState(sn);
            if (good) hi = mid;
            else lo = mid;
        }
        txLimit = hi + 21_000 + 1_600;
    }

    /// T10 LEGACY COLD-SLOT REVEAL: a run STARTED UNDER THE FROZEN IMPL (so startRun never wrote its career slot) has its first post-upgrade
    /// reveal pay the zero -> non-zero write. WHAT IS MEASURED (non-fork suite, mock chips; the real Hard JOINT chips + Encoder219 need the fork = C2):
    ///   A = Hard play mode, HOUSE edition (KernelBase has no real chips; a mock-chip run cannot be walked past the opening room: BadChipOutput),
    ///       first post-upgrade reveal = the rescue OFFER (3rd catch);
    ///   B = same, first post-upgrade reveal = the ESCAPE (best == 0 path);
    ///   C = Hard CHIPS edition (mock chips, Brains.learn runs), first post-upgrade reveal = a normal turn at turn 1.
    /// "control" = the same reveal with the career slot already non-zero; used - control is the legacy cost.
    function test_T10_legacyColdSlotFirstReveal_underClientLimit() public {
        address a = _newRun(edHouse, 2);
        _toTwoCatches(a);
        address b;
        for (uint256 i; i < 8; i++) {
            b = _newRun(edHouse, 2);
            bool found;
            for (uint256 k; k < 30; k++) {
                (bool okB,,) = _findA(b, K_ESCAPE, 16);
                if (okB) {
                    found = true;
                    break;
                }
                if (game.getRun(b).status != R.ACTIVE || !_stepB(b, false)) break;
            }
            if (found) break;
            b = address(0);
        }
        require(b != address(0), "T10 B: no escape position");
        address c = _newRun(edChips, 2);
        _toTurnMaybeChips(c, 1, true);
        _upgradeNow();
        assertEq(_c(a).best, 0);
        assertEq(_c(b).best, 0);
        assertEq(_c(c).best, 0);

        (bool oka, uint8 ma, uint256 sa) = _findA(a, K_OFFER, 400);
        require(oka, "T10 A: no rescue offer after the upgrade");
        (uint256 usedA, uint256 ctlA, uint256 limA) = _measure(a, ma, sa, K_OFFER);

        (bool okb, uint8 mb, uint256 sb) = _findA(b, K_ESCAPE, 400);
        require(okb, "T10 B: no escape after the upgrade");
        (uint256 usedB, uint256 ctlB, uint256 limB) = _measure(b, mb, sb, K_ESCAPE);

        (uint256 usedC, uint256 ctlC, uint256 limC) = _measure(c, _firstLegal(c), 0, K_ANY);

        emit log_named_uint("T10 A rescue offer (Hard house): gas used cold, legacy zero slot", usedA);
        emit log_named_uint("T10 A control (slot already non-zero)", ctlA);
        emit log_named_uint("T10 A tx limit estimate (min call gas + 21,000 + 1,600)", limA);
        emit log_named_uint("T10 B escape (Hard house): gas used cold, legacy zero slot", usedB);
        emit log_named_uint("T10 B control (slot already non-zero)", ctlB);
        emit log_named_uint("T10 B tx limit estimate", limB);
        emit log_named_uint("T10 C normal turn (Hard chips, mock): gas used cold, legacy zero slot", usedC);
        emit log_named_uint("T10 C control (slot already non-zero)", ctlC);
        emit log_named_uint("T10 C tx limit estimate", limC);
        assertGt(usedA, ctlA + 15_000, "T10 A: the fixture really pays the zero -> non-zero write");
        assertGt(usedB, ctlB + 15_000, "T10 B: the fixture really pays the zero -> non-zero write");
        assertGt(usedC, ctlC + 15_000, "T10 C: the fixture really pays the zero -> non-zero write");
        assertLt(limA, 500_000, "T10 A: under the 500,000 client limit");
        assertLt(limB, 500_000, "T10 B: under the 500,000 client limit");
        assertLt(limC, 500_000, "T10 C: under the 500,000 client limit");
    }
}

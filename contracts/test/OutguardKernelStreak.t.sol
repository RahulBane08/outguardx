// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OutguardRules as R} from "../src/OutguardRules.sol";
import {OutguardKernel} from "../src/OutguardKernel.sol";
import {OutguardLens} from "../src/OutguardLens.sol";
import {MultiCPUOther} from "./mocks/ChipMocks.sol";
import {BrainsV2} from "./OutguardBrains.t.sol";
import {CareerHelpers} from "./OutguardKernelCareer.t.sol";
import {ridOf, untilOf} from "./RunIdOf.sol";

/// S34: per-mode WINNING STREAKS (Career curE/M/H, bestE/M/H, lastMode) + the per-mode TOP-10 board (Kernel boards, Lens.leaderboard)
/// + declineRescue bound to one offer. Rules (Rahul): an escape adds 1 to its mode's streak; a lost run (CAUGHT in any way, TIMEOUT)
/// zeroes it, lazily at the player's next start; best is kept; a paid rescue continues the run (and the streak); modes are isolated.
/// Streak / board starting values are planted with vm.store, then ONE real escape (or loss) exercises the Kernel code.
contract OutguardKernelStreakTest is CareerHelpers {
    OutguardLens internal lens;
    uint8 internal constant E = 0;
    uint8 internal constant M = 1;
    uint8 internal constant H = 2;

    function setUp() public override {
        super.setUp();
        lens = new OutguardLens(address(game), address(0));
    }

    // ------------------------------------------------------------------ reads / plants

    function _cur(address p, uint8 m) internal view returns (uint8) {
        OutguardKernel.Career memory c = _c(p);
        return m == 0 ? c.curE : m == 1 ? c.curM : c.curH;
    }

    function _best(address p, uint8 m) internal view returns (uint8) {
        OutguardKernel.Career memory c = _c(p);
        return m == 0 ? c.bestE : m == 1 ? c.bestM : c.bestH;
    }

    function _lensCur(address p, uint8 m) internal view returns (uint8) {
        (uint8[3] memory cur,,) = lens.streakView(p);
        return cur[m];
    }

    /// plant cur / best of mode m, keeping every other byte of the career slot
    function _setStreak(address p, uint8 m, uint8 cur, uint8 best) internal {
        uint256 w = uint256(vm.load(address(game), _careerSlot(p)));
        w &= ~((uint256(0xff) << (168 + 8 * uint256(m))) | (uint256(0xff) << (192 + 8 * uint256(m))));
        w |= (uint256(cur) << (168 + 8 * uint256(m))) | (uint256(best) << (192 + 8 * uint256(m)));
        vm.store(address(game), _careerSlot(p), bytes32(w));
    }

    /// boardAddr is Layout field #9: boardAddr[m][s] at LAYOUT + 9 + 10 m + s; boardRank (field #10) at LAYOUT + 39 + m
    function _boardSlot(uint8 m, uint256 i) internal pure returns (bytes32) {
        return bytes32(uint256(LAYOUT) + 9 + 10 * uint256(m) + i);
    }

    function _rankSlot(uint8 m) internal pure returns (bytes32) {
        return bytes32(uint256(LAYOUT) + 39 + uint256(m));
    }

    /// plant rank i+1 = who[i] in slot 9 - i (slots deliberately NOT equal to ranks), with its slot hint; other slots stay seeded (1).
    /// The Kernel hands out slots 0..n-1 in order, so a planted board of n < 10 entries must use slots 0..n-1: reversed within them.
    function _setBoard(uint8 m, address[] memory who, uint8[] memory sc) internal {
        uint256 n = who.length;
        uint256 w = 1 << 255 | (n << 120);
        for (uint256 i; i < 10; i++) vm.store(address(game), _boardSlot(m, i), bytes32(uint256(1)));
        for (uint256 i; i < n; i++) {
            uint256 slot = n - 1 - i;
            vm.store(address(game), _boardSlot(m, slot), bytes32(uint256(uint160(who[i]))));
            w |= ((uint256(sc[i]) << 4) | slot) << (12 * i);
            _setHint(who[i], m, uint8(slot + 1));
        }
        vm.store(address(game), _rankSlot(m), bytes32(w));
    }

    function _setHint(address p, uint8 m, uint8 h) internal {
        uint256 w = uint256(vm.load(address(game), _careerSlot(p)));
        w &= ~(uint256(0xff) << (224 + 8 * uint256(m)));
        w |= uint256(h) << (224 + 8 * uint256(m));
        vm.store(address(game), _careerSlot(p), bytes32(w));
    }

    function _assertBoard(uint8 m, address[] memory who, uint8[] memory sc, string memory tag) internal view {
        (address[10] memory a, uint8[10] memory s) = lens.leaderboard(m);
        for (uint256 i; i < 10; i++) {
            address wa = i < who.length ? who[i] : address(0);
            uint8 ws = i < who.length ? sc[i] : 0;
            assertEq(a[i], wa, string.concat(tag, ": rank ", vm.toString(i + 1), " player"));
            assertEq(s[i], ws, string.concat(tag, ": rank ", vm.toString(i + 1), " score"));
        }
    }

    function _f(uint256 i) internal pure returns (address) {
        return address(uint160(0xF000 + i));
    }

    /// fillers _f(0).. with the given scores
    function _fill(uint8[] memory sc) internal pure returns (address[] memory who) {
        who = new address[](sc.length);
        for (uint256 i; i < sc.length; i++) who[i] = _f(i);
    }

    function _u8(uint256[] memory v) internal pure returns (uint8[] memory o) {
        o = new uint8[](v.length);
        for (uint256 i; i < v.length; i++) o[i] = uint8(v[i]);
    }

    // ------------------------------------------------------------------ run helpers

    /// a fresh player in (ed, pm) one move from the exit
    function _escapeReadyIn(uint16 ed, uint8 pm) internal returns (address p, uint8 mv, uint256 sk) {
        for (uint256 i; i < 12; i++) {
            p = _pl();
            _startPM(p, ed, pm);
            bool ok;
            (ok, mv, sk) = _tryEscapeReady(p);
            if (ok) return (p, mv, sk);
        }
        revert("no escape position");
    }

    /// drive p's ACTIVE run (house edition) to a rescue offer (third catch, outside the Cell)
    function _toPendingP(address p) internal {
        while (game.getRun(p).catches < 2) _step(p, true);
        while (game.getRun(p).room == 0) _step(p, false);
        (bool ok, uint8 mv, uint256 sk) = _findCatch(p, 400);
        require(ok, "no third catch");
        _doTurn(p, mv, sk);
        require(game.getRun(p).status == PENDING, "not pending");
    }

    function _decline(address p) internal {
        game.declineRescue(p, ridOf(address(game), p), untilOf(address(game), p));
    }

    /// after a loss in mode m (stored cur 3 / best 5 before it): the stored cur is untouched until the next start (lazy), the Lens
    /// already reads 0, best is kept; the next start (in ANOTHER mode, so the reset must follow lastMode, not the new mode) zeroes it
    function _assertLostThenReset(address p, uint8 m, string memory tag) internal {
        assertEq(_cur(p, m), 3, string.concat(tag, ": stored cur untouched until the next start (lazy)"));
        assertEq(_lensCur(p, m), 0, string.concat(tag, ": Lens shows 0 before any new start"));
        uint8 next = m == H ? E : H;
        _setStreak(p, next, 2, 2);
        _startPM(p, edHouse, next);
        assertEq(_cur(p, m), 0, string.concat(tag, ": next start zeroes the lost mode's streak"));
        assertEq(_best(p, m), 5, string.concat(tag, ": best kept"));
        assertEq(_cur(p, next), 2, string.concat(tag, ": the new run's mode is untouched"));
        assertEq(_c(p).lastMode, next + 1, string.concat(tag, ": lastMode = 1 + the new run's mode"));
        assertEq(_lensCur(p, m), 0, string.concat(tag, ": Lens 0 after the start too"));
    }

    // ------------------------------------------------------------------ layout

    /// the 7 streak bytes sit at bytes 21..27 of the career slot (a uint8[3] would have started a new slot)
    function test_S0_layout_careerPacks28Bytes_oneSlot() public {
        address p = address(0xC0FFEE);
        OutguardKernel.Career memory c = OutguardKernel.Career({
            escapes: 7, best: 12, a: 1, r: 2, s: 3, h: 4, curE: 21, curM: 22, curH: 23, bestE: 24, bestM: 25, bestH: 26, lastMode: 3,
            hintE: 7, hintM: 8, hintH: 9
        });
        _setCareer(p, c);
        _sameCareer(_c(p), c, "one slot, 248 bits");
        assertEq(uint256(vm.load(address(game), bytes32(uint256(_careerSlot(p)) + 1))), 0, "nothing in the next slot");
        (uint8[3] memory cur, uint8[3] memory best, uint8 lm) = lens.streakView(p);
        assertEq(cur[0], 21);
        assertEq(cur[1], 22);
        assertEq(cur[2], 23);
        assertEq(best[0], 24);
        assertEq(best[1], 25);
        assertEq(best[2], 26);
        assertEq(lm, 2, "stored 1 + mode");
    }

    /// initialize seeds all 33 board words non-zero (empty boards read as empty); boardAddr / boardRank sit at LAYOUT + 9.. / + 39..;
    /// board(m) follows the rank word (rank 1 = record 0) to the slot; board(3) is refused
    function test_S0_layout_seeded_boardSlots_andBadMode() public {
        for (uint8 m; m < 3; m++) {
            assertEq(uint256(vm.load(address(game), _rankSlot(m))), 1 << 255, "rank word seeded, count 0");
            for (uint256 i; i < 10; i++) assertEq(uint256(vm.load(address(game), _boardSlot(m, i))), 1, "address slot seeded");
            assertEq(game.board(m)[0], 0, "a seeded board reads empty");
        }
        assertEq(uint256(vm.load(address(game), bytes32(uint256(LAYOUT) + 42))), 0, "nothing after boardRank");
        address q = address(0xABCDEF);
        address q2 = address(0xBCDEF1);
        vm.store(address(game), _boardSlot(2, 3), bytes32(uint256(uint160(q))));
        vm.store(address(game), _boardSlot(2, 5), bytes32(uint256(uint160(q2))));
        // rank 1 = slot 5 score 80, rank 2 = slot 3 score 77
        vm.store(address(game), _rankSlot(2), bytes32(uint256(1 << 255 | (2 << 120) | (((77 << 4) | 3) << 12) | ((80 << 4) | 5))));
        uint256[10] memory raw = game.board(2);
        assertEq(raw[0], (uint256(uint160(q2)) << 8) | 80);
        assertEq(raw[1], (uint256(uint160(q)) << 8) | 77);
        assertEq(raw[2], 0);
        assertEq(game.board(1)[0], 0, "other mode untouched");
        (address[10] memory a, uint8[10] memory s) = lens.leaderboard(2);
        assertEq(a[1], q);
        assertEq(s[1], 77);
        vm.expectRevert(abi.encodeWithSelector(R.BadPlayMode.selector, uint8(3)));
        game.board(3);
    }

    // ------------------------------------------------------------------ streak rules

    /// escape: +1, new best, first board entry; the other modes and the start of the next run leave it
    function test_S1_escape_plusOne_newBest_keptByNextStart() public {
        (address p, uint8 mv, uint256 sk) = _escapeReadyIn(edHouse, E);
        assertEq(_cur(p, E), 0);
        _turnA(p, mv, sk);
        assertEq(game.getRun(p).status, R.ESCAPED);
        assertEq(_cur(p, E), 1, "escape +1");
        assertEq(_best(p, E), 1, "new best");
        assertEq(_lensCur(p, E), 1, "Lens: an escaped run keeps its streak");
        assertEq(_cur(p, M) + _cur(p, H) + _best(p, M) + _best(p, H), 0, "other modes untouched");
        _startPM(p, edHouse, E);
        assertEq(_cur(p, E), 1, "a start after an escape keeps the streak");
    }

    /// a second escape: 3 -> 4 with best 6 stays 6 (not a new best)
    function test_S1_escape_belowBest_counts_bestStays() public {
        (address p, uint8 mv, uint256 sk) = _escapeReadyIn(edHouse, M);
        _setStreak(p, M, 3, 6);
        _turnA(p, mv, sk);
        assertEq(_cur(p, M), 4);
        assertEq(_best(p, M), 6);
        (address[10] memory a,) = lens.leaderboard(M);
        assertEq(a[0], address(0), "not a new best: the board is not touched");
    }

    function test_S2_loss_revealCaught() public {
        // an edition with rescuePolicy 0: the third catch ends the run in reveal (no offer)
        uint16 edNoRescue = game.addEdition(game.RULES_VERSION_V4(), game.MODE_PLAY_HASH(), 0, 0);
        game.setEditionOpen(edNoRescue, true);
        address p = _newRun(edNoRescue, M);
        _setStreak(p, M, 3, 5);
        _toTwoCatches(p);
        (bool ok, uint8 mv, uint256 sk) = _findA(p, K_DEAD, 400);
        require(ok, "no terminal catch");
        _turnA(p, mv, sk);
        assertEq(game.getRun(p).status, R.CAUGHT);
        _assertLostThenReset(p, M, "reveal CAUGHT");
    }

    function test_S2_loss_timeout() public {
        address p;
        for (uint256 i; i < 8; i++) {
            p = _newRun(edHouse, E);
            _setStreak(p, E, 3, 5);
            uint256 snap = vm.snapshotState();
            (bool ok,) = address(this).call(abi.encodeCall(this.timeoutHelper, (p)));
            if (ok && game.getRun(p).status == R.TIMEOUT) break;
            vm.revertToState(snap);
            p = address(0);
        }
        require(p != address(0), "no timeout");
        _assertLostThenReset(p, E, "TIMEOUT");
    }

    function timeoutHelper(address p) external {
        _toTimeout(p);
    }

    function test_S2_loss_forfeit() public {
        address p = _newRun(edHouse, H);
        _setStreak(p, H, 3, 5);
        _forfeit(p);
        assertEq(game.getRun(p).status, R.CAUGHT);
        _assertLostThenReset(p, H, "forfeit");
    }

    function test_S2_loss_abandonRetired() public {
        address p = _newRun(edChips, E);
        _toTurnMaybeChips(p, 1, true);
        _setStreak(p, E, 3, 5);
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
        _assertLostThenReset(p, E, "abandonRetired");
    }

    function test_S2_loss_declineByPlayer_pendingKeepsStreakInsideWindow() public {
        address p = _toPending(M);
        _setStreak(p, M, 3, 5);
        assertEq(_lensCur(p, M), 3, "PENDING inside the window: the streak is alive");
        vm.roll(untilOf(address(game), p));
        assertEq(_lensCur(p, M), 3, "still alive on the last block of the window");
        vm.prank(p);
        _decline(p);
        assertEq(game.getRun(p).status, R.CAUGHT);
        _assertLostThenReset(p, M, "decline by the player");
    }

    function test_S2_loss_declineByKey() public {
        address p = _pl();
        vm.prank(p);
        _startCompat(SK, FAR, edHouse, H, true);
        _toPendingP(p);
        _setStreak(p, H, 3, 5);
        vm.prank(SK);
        _decline(p);
        assertEq(game.getRun(p).status, R.CAUGHT);
        _assertLostThenReset(p, H, "decline by the key");
    }

    function test_S2_loss_declineByAnyoneAfterWindow() public {
        address p = _toPending(E);
        _setStreak(p, E, 3, 5);
        vm.roll(uint256(untilOf(address(game), p)) + 1);
        assertEq(_lensCur(p, E), 0, "expired offer: Lens 0 before anyone finalises");
        vm.prank(STRANGER);
        _decline(p);
        _assertLostThenReset(p, E, "decline by anyone after the window");
    }

    /// nobody finalises: the next start does (_finaliseExpired) and the reset follows
    function test_S2_loss_expiredPendingFinalisedAtNextStart() public {
        address p = _toPending(H);
        _setStreak(p, H, 3, 5);
        vm.roll(uint256(untilOf(address(game), p)) + 1);
        assertEq(game.getRun(p).status, PENDING, "not finalised yet");
        _assertLostThenReset(p, H, "expired PENDING at the next start");
    }

    /// a start inside the window is refused (RunPending) and changes nothing
    function test_S2_pendingInsideWindow_startRefused_streakKept() public {
        address p = _toPending(E);
        _setStreak(p, E, 3, 5);
        uint32 pv = ridOf(address(game), p);
        vm.prank(p);
        vm.expectRevert(OutguardKernel.RunPending.selector);
        game.startRun(address(0), 0, edHouse, H, pv);
        assertEq(_cur(p, E), 3);
    }

    /// paid rescue, then an escape in the SAME run: +1 (the pause did not break the streak)
    function test_S3_paidThenEscape_plusOne() public {
        for (uint256 i; i < 8; i++) {
            uint256 snap = vm.snapshotState();
            address p = _toPending(E);
            _setStreak(p, E, 3, 5);
            vm.prank(module);
            game.acceptRescue(p);
            assertEq(_lensCur(p, E), 3, "rescued: streak alive");
            (bool ok, uint8 mv, uint256 sk) = _tryEscapeReady(p);
            if (ok) {
                _turnA(p, mv, sk);
                assertEq(game.getRun(p).status, R.ESCAPED);
                assertEq(game.getRun(p).runId, 1, "the same run");
                assertEq(_cur(p, E), 4, "paid then escaped: +1");
                assertEq(_best(p, E), 5);
                return;
            }
            vm.revertToState(snap);
            vm.roll(vm.getBlockNumber() + 97);
        }
        revert("no escape after a rescue");
    }

    /// paid rescue, then caught again and declined: 0 at the next start
    function test_S3_paidThenCaught_zero() public {
        address p = _toPending(M);
        _setStreak(p, M, 3, 5);
        vm.prank(module);
        game.acceptRescue(p);
        while (game.getRun(p).room == 0) _stepA(p, false);
        (bool ok, uint8 mv, uint256 sk) = _findA(p, K_OFFER, 400);
        require(ok, "no second offer");
        _turnA(p, mv, sk);
        assertEq(game.getRun(p).status, PENDING);
        assertEq(_lensCur(p, M), 3, "second offer, inside the window: alive");
        vm.prank(p);
        _decline(p);
        _assertLostThenReset(p, M, "paid then caught");
    }

    /// a loss in Easy never touches Medium / Hard; an Easy escape never touches them either
    function test_S4_modeIsolation() public {
        address p = _newRun(edHouse, E);
        _setStreak(p, E, 3, 5);
        _setStreak(p, M, 6, 7);
        _setStreak(p, H, 4, 9);
        _forfeit(p);
        _startPM(p, edHouse, H);
        assertEq(_cur(p, E), 0, "Easy lost");
        assertEq(_cur(p, M), 6, "Medium untouched");
        assertEq(_cur(p, H), 4, "Hard untouched (the new run's mode)");
        assertEq(_best(p, M), 7);
        assertEq(_best(p, H), 9);

        (address q, uint8 mv, uint256 sk) = _escapeReadyIn(edHouse, E);
        _setStreak(q, M, 3, 3);
        _setStreak(q, H, 4, 4);
        _turnA(q, mv, sk);
        assertEq(_cur(q, E), 1);
        assertEq(_cur(q, M), 3, "Easy escape: Medium untouched");
        assertEq(_cur(q, H), 4, "Easy escape: Hard untouched");
        assertEq(_best(q, M), 3);
        assertEq(_best(q, H), 4);
        (address[10] memory a,) = lens.leaderboard(M);
        assertEq(a[0], address(0), "Medium board untouched");
        (a,) = lens.leaderboard(H);
        assertEq(a[0], address(0), "Hard board untouched");
        (a,) = lens.leaderboard(E);
        assertEq(a[0], q, "Easy board got it");
    }

    /// a Hard escape goes to the Hard streak and the Hard board only
    function test_S4_hardEscape_onlyHard() public {
        (address p, uint8 mv, uint256 sk) = _escapeReadyIn(edHouse, H);
        _setStreak(p, E, 2, 2);
        _turnA(p, mv, sk);
        assertEq(_cur(p, H), 1);
        assertEq(_best(p, H), 1);
        assertEq(_cur(p, E), 2);
        (address[10] memory a,) = lens.leaderboard(H);
        assertEq(a[0], p);
        (a,) = lens.leaderboard(E);
        assertEq(a[0], address(0));
    }

    /// 255 saturates (= 255 or more): 254 -> 255 (a new best, on the board at 255); 255 -> 255 (no new best, board untouched)
    function test_S5_saturation255() public {
        (address p, uint8 mv, uint256 sk) = _escapeReadyIn(edHouse, E);
        uint256 snap = vm.snapshotState();
        _setStreak(p, E, 254, 254);
        _turnA(p, mv, sk);
        assertEq(_cur(p, E), 255);
        assertEq(_best(p, E), 255);
        (address[10] memory a, uint8[10] memory s) = lens.leaderboard(E);
        assertEq(a[0], p);
        assertEq(s[0], 255);
        vm.revertToState(snap);
        _setStreak(p, E, 255, 255);
        _turnA(p, mv, sk);
        assertEq(_cur(p, E), 255, "no overflow");
        assertEq(_best(p, E), 255);
        (a,) = lens.leaderboard(E);
        assertEq(a[0], address(0), "255 -> 255 is not a new best");
    }

    // ------------------------------------------------------------------ board (one escape-ready player, rolled back per case)

    /// plants (board, p's streak cur = best = score - 1), plays the escape, returns nothing; caller checks
    function _escapeWith(address p, uint8 mv, uint256 sk, uint8 cur, uint8 best, address[] memory who, uint8[] memory sc)
        internal
    {
        _setBoard(E, who, sc);
        _setStreak(p, E, cur, best);
        _turnA(p, mv, sk);
        require(game.getRun(p).status == R.ESCAPED, "escape");
    }

    function _arr(address a0) internal pure returns (address[] memory o) {
        o = new address[](1);
        o[0] = a0;
    }

    function test_B1_firstFill() public {
        (address p, uint8 mv, uint256 sk) = _escapeReadyIn(edHouse, E);
        _escapeWith(p, mv, sk, 0, 0, new address[](0), new uint8[](0));
        uint8[] memory s1 = new uint8[](1);
        s1[0] = 1;
        _assertBoard(E, _arr(p), s1, "first fill");
    }

    function _desc10() internal pure returns (uint8[] memory s) {
        s = new uint8[](10);
        for (uint256 i; i < 10; i++) s[i] = uint8(10 - i); // 10, 9, .., 1
    }

    function test_B2_rank1InsertOnFullBoard_lastDropped() public {
        (address p, uint8 mv, uint256 sk) = _escapeReadyIn(edHouse, E);
        uint8[] memory sc = _desc10();
        address[] memory who = _fill(sc);
        _escapeWith(p, mv, sk, 10, 10, who, sc); // score 11
        address[] memory w2 = new address[](10);
        uint8[] memory s2 = new uint8[](10);
        w2[0] = p;
        s2[0] = 11;
        for (uint256 i = 1; i < 10; i++) {
            w2[i] = who[i - 1];
            s2[i] = sc[i - 1];
        }
        _assertBoard(E, w2, s2, "rank-1 insert");
    }

    /// p at rank 10 with 1 climbs to 5: behind the incumbent 5, nobody dropped, p listed once
    function test_B3_promotionFromRank10_behindIncumbent_noDuplicate() public {
        (address p, uint8 mv, uint256 sk) = _escapeReadyIn(edHouse, E);
        uint8[] memory sc = _desc10();
        address[] memory who = _fill(sc);
        who[9] = p; // p holds rank 10 with score 1
        _escapeWith(p, mv, sk, 4, 1, who, sc); // score 5
        uint256[] memory e = new uint256[](10);
        (e[0], e[1], e[2], e[3], e[4], e[5], e[6], e[7], e[8], e[9]) = (10, 9, 8, 7, 6, 5, 5, 4, 3, 2);
        address[] memory w2 = new address[](10);
        for (uint256 i; i < 6; i++) w2[i] = _f(i);
        w2[6] = p;
        for (uint256 i = 7; i < 10; i++) w2[i] = _f(i - 1);
        _assertBoard(E, w2, _u8(e), "promotion from rank 10");
    }

    /// in place: [9, p 4, 2] -> [9, p 5, 2] (not full, no duplicate); full board [9, 8, p 7, ..] -> p 8 stays rank 3 behind the 8
    function test_B4_inPlaceUpdate() public {
        (address p, uint8 mv, uint256 sk) = _escapeReadyIn(edHouse, E);
        uint256 snap = vm.snapshotState();
        address[] memory who = new address[](3);
        (who[0], who[1], who[2]) = (_f(0), p, _f(2));
        uint256[] memory s = new uint256[](3);
        (s[0], s[1], s[2]) = (9, 4, 2);
        _escapeWith(p, mv, sk, 4, 4, who, _u8(s));
        s[1] = 5;
        _assertBoard(E, who, _u8(s), "in place, not full");

        vm.revertToState(snap);
        uint8[] memory sc = new uint8[](10);
        (sc[0], sc[1], sc[2]) = (9, 8, 7);
        for (uint256 i = 3; i < 10; i++) sc[i] = uint8(10 - i); // 7, 6, .., 1 below p's 7
        address[] memory w = _fill(sc);
        w[2] = p;
        _escapeWith(p, mv, sk, 7, 7, w, sc); // score 8
        sc[2] = 8;
        _assertBoard(E, w, sc, "in place, full, behind the equal 8");
    }

    /// full board, last 1: a score of 1 is rejected (the incumbent keeps it); 2 enters at rank 10 behind the 2, the 1 is dropped
    function test_B5_tieAtCutoffRejected_aboveCutoffEnters() public {
        (address p, uint8 mv, uint256 sk) = _escapeReadyIn(edHouse, E);
        uint256 snap = vm.snapshotState();
        uint8[] memory sc = _desc10();
        address[] memory who = _fill(sc);
        _escapeWith(p, mv, sk, 0, 0, who, sc); // score 1 == cutoff
        _assertBoard(E, who, sc, "tie at the cutoff rejected");
        assertEq(_best(p, E), 1, "the personal best still counts");

        vm.revertToState(snap);
        _escapeWith(p, mv, sk, 1, 1, who, sc); // score 2
        address[] memory w2 = new address[](10);
        uint8[] memory s2 = new uint8[](10);
        for (uint256 i; i < 9; i++) (w2[i], s2[i]) = (who[i], sc[i]);
        (w2[9], s2[9]) = (p, 2);
        _assertBoard(E, w2, s2, "above the cutoff: rank 10 behind the incumbent 2");
    }

    /// a full board of 255s: another 255 is a tie at the cutoff and stays out (saturation cannot reorder ties)
    function test_B10_fullBoardOf255_tieRejected() public {
        (address p, uint8 mv, uint256 sk) = _escapeReadyIn(edHouse, E);
        uint8[] memory sc = new uint8[](10);
        for (uint256 i; i < 10; i++) sc[i] = 255;
        address[] memory who = _fill(sc);
        _escapeWith(p, mv, sk, 254, 254, who, sc);
        assertEq(_best(p, E), 255);
        _assertBoard(E, who, sc, "255 ties stay out");
    }

    /// equal scores: incumbents ahead ([7, 7] + p 7 -> rank 3)
    function test_B6_incumbentsAheadOnEqualScores() public {
        (address p, uint8 mv, uint256 sk) = _escapeReadyIn(edHouse, E);
        uint8[] memory sc = new uint8[](2);
        (sc[0], sc[1]) = (7, 7);
        address[] memory who = _fill(sc);
        _escapeWith(p, mv, sk, 6, 6, who, sc);
        address[] memory w2 = new address[](3);
        uint8[] memory s2 = new uint8[](3);
        (w2[0], w2[1], w2[2]) = (who[0], who[1], p);
        (s2[0], s2[1], s2[2]) = (7, 7, 7);
        _assertBoard(E, w2, s2, "behind both 7s");
    }

    /// boards of other modes are never touched by an Easy escape, even full ones
    function test_B7_perModeBoards() public {
        (address p, uint8 mv, uint256 sk) = _escapeReadyIn(edHouse, E);
        uint8[] memory sc = _desc10();
        address[] memory who = _fill(sc);
        _setBoard(M, who, sc);
        _setBoard(H, who, sc);
        _escapeWith(p, mv, sk, 20, 20, new address[](0), new uint8[](0));
        _assertBoard(M, who, sc, "Medium board");
        _assertBoard(H, who, sc, "Hard board");
        _assertBoard(E, _arr(p), _u8One(21), "Easy board");
    }

    function _u8One(uint8 v) internal pure returns (uint8[] memory o) {
        o = new uint8[](1);
        o[0] = v;
    }

    /// a player dropped off the board keeps a stale hint; another player now holds that slot; the dropped player's next best
    /// enters as a NEWCOMER (no duplicate, the other player untouched)
    function test_B8_staleHint_reenterAsNewcomer() public {
        (address p, uint8 mv, uint256 sk) = _escapeReadyIn(edHouse, E);
        uint8[] memory sc = _desc10(); // 10..1
        address[] memory who = _fill(sc);
        _setBoard(E, who, sc);
        // reachable state (Codex r-cd160b01): p was dropped when the cutoff reached its best 1 (the cutoff never falls), its hint
        // still points at slot 9, now held by _f(0); p's next escape makes 2
        _setHint(p, E, 10);
        _setStreak(p, E, 1, 1); // score 2
        _turnA(p, mv, sk);
        uint256[] memory e = new uint256[](10);
        (e[0], e[1], e[2], e[3], e[4], e[5], e[6], e[7], e[8], e[9]) = (10, 9, 8, 7, 6, 5, 4, 3, 2, 2);
        address[] memory w2 = new address[](10);
        for (uint256 i; i < 9; i++) w2[i] = _f(i);
        w2[9] = p;
        _assertBoard(E, w2, _u8(e), "stale hint: newcomer behind the incumbent 2, the 1 dropped");
        assertEq(_c(p).hintE, 1, "p took the dropped rank-10 player's slot (slot 0)");
    }

    /// the hint the KERNEL writes is the one it reads back: two real escapes in a row on a board with one other entry ->
    /// p listed once, promoted in its own slot
    function test_B9_twoRealEscapes_promoteViaOwnHint() public {
        (address p, uint8 mv, uint256 sk) = _escapeReadyIn(edHouse, E);
        uint8[] memory sc = new uint8[](1);
        sc[0] = 1;
        address[] memory who = _fill(sc); // _f(0) with 1, slot 0
        _setBoard(E, who, sc);
        _turnA(p, mv, sk); // 1: behind the incumbent 1, slot 1
        assertEq(_c(p).hintE, 2, "slot 1");
        for (uint256 i; i < 12; i++) {
            uint256 snap = vm.snapshotState();
            _startPM(p, edHouse, E);
            (bool ok, uint8 mv2, uint256 sk2) = _tryEscapeReady(p);
            if (ok) {
                _turnA(p, mv2, sk2); // 2: promoted to rank 1
                address[] memory w2 = new address[](2);
                uint8[] memory s2 = new uint8[](2);
                (w2[0], w2[1], s2[0], s2[1]) = (p, _f(0), 2, 1);
                _assertBoard(E, w2, s2, "promoted in place, listed once");
                assertEq(uint256(vm.load(address(game), _boardSlot(E, 2))), 1, "no third slot used");
                return;
            }
            vm.revertToState(snap);
            vm.roll(vm.getBlockNumber() + 97);
        }
        revert("no second escape");
    }

    /// a run started before S34 (lastMode 0) is not counted: its mode is unknown
    function test_S6_legacyRun_lastModeZero_notCounted() public {
        (address p, uint8 mv, uint256 sk) = _escapeReadyIn(edHouse, H);
        uint256 w = uint256(vm.load(address(game), _careerSlot(p)));
        vm.store(address(game), _careerSlot(p), bytes32(w & ~(uint256(0xff) << 216)));
        _turnA(p, mv, sk);
        assertEq(game.getRun(p).status, R.ESCAPED);
        assertEq(_cur(p, E) + _cur(p, M) + _cur(p, H), 0, "no streak counted");
        (uint8[3] memory cur,, uint8 lm) = lens.streakView(p);
        assertEq(cur[0] + cur[1] + cur[2] + lm, 0);
        (address[10] memory a,) = lens.leaderboard(E);
        assertEq(a[0], address(0), "and no board entry");
    }

    /// a LOST run from before S34 (lastMode 0): the Kernel cannot tell its mode, so it resets nothing at the next start, and the Lens
    /// masks nothing either (they agree)
    function test_S7_legacyLostRun_noMask_noReset() public {
        address p = _newRun(edHouse, H);
        _setStreak(p, E, 3, 5);
        uint256 w = uint256(vm.load(address(game), _careerSlot(p)));
        vm.store(address(game), _careerSlot(p), bytes32(w & ~(uint256(0xff) << 216))); // lastMode 0
        _forfeit(p);
        assertEq(game.getRun(p).status, R.CAUGHT);
        (uint8[3] memory cur,, uint8 lm) = lens.streakView(p);
        assertEq(cur[0], 3, "Lens: no mask for an unknown mode");
        assertEq(lm, 0);
        _startPM(p, edHouse, M);
        assertEq(_cur(p, E), 3, "Kernel: no reset for an unknown mode");
        assertEq(_c(p).lastMode, 2, "the new run is Medium");
        (cur,,) = lens.streakView(p);
        assertEq(cur[0], 3, "Lens agrees after the start");
    }

    // ------------------------------------------------------------------ declineRescue bound to one offer

    /// a decline signed for run 1's offer cannot end run 2's offer
    function test_D1_staleDecline_laterRun_WrongRun() public {
        address p = _toPending(E);
        uint32 r1 = ridOf(address(game), p);
        uint40 u1 = untilOf(address(game), p);
        vm.roll(uint256(u1) + 1);
        _startPM(p, edHouse, E); // finalises run 1, starts run 2
        _toPendingP(p);
        uint32 r2 = ridOf(address(game), p);
        assertEq(r2, r1 + 1);
        vm.prank(p);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.WrongRun.selector, r1, r2));
        game.declineRescue(p, r1, u1);
        assertEq(game.getRun(p).status, PENDING, "run 2's offer stands");
    }

    /// same run: decline signed for offer 1, the player paid, got caught again (offer 2): WrongOffer; the live offer's ids work
    function test_D2_staleDecline_sameRunLaterOffer_WrongOffer() public {
        address p = _toPending(E);
        uint32 r = ridOf(address(game), p);
        uint40 u1 = untilOf(address(game), p);
        vm.prank(module);
        game.acceptRescue(p);
        while (game.getRun(p).room == 0) _stepA(p, false);
        (bool ok, uint8 mv, uint256 sk) = _findA(p, K_OFFER, 400);
        require(ok, "no second offer");
        _turnA(p, mv, sk);
        uint40 u2 = untilOf(address(game), p);
        assertTrue(u2 != u1);
        vm.prank(p);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.WrongOffer.selector, u1, u2));
        game.declineRescue(p, r, u1);
        vm.roll(uint256(u2) + 1);
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.WrongOffer.selector, u1, u2));
        game.declineRescue(p, r, u1); // also after the window
        vm.prank(STRANGER);
        game.declineRescue(p, r, u2);
        assertEq(game.getRun(p).status, R.CAUGHT);
    }
}

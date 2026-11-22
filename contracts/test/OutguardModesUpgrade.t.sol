// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Test.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";
import {OutguardKernel} from "../src/OutguardKernel.sol";
import {OutguardEngine} from "../src/OutguardEngine.sol";
import {IOutguardEngine} from "../src/IOutguardEngine.sol";
import {IOutguardRescue, IRescueRun} from "../src/IOutguardRescue.sol";
import {MultiCPU} from "./mocks/ChipMocks.sol";
import {ModesKernelBase} from "./OutguardKernelModes.t.sol";
import {LegacyKernel} from "./legacy/LegacyKernel.sol";
import {LegacyEngine} from "./legacy/LegacyEngine.sol";

/// S6d T4 (Codex r25 D4): upgrade compatibility with a REAL proxy upgrade OLD (76fb879 Kernel + Engine, copied to test/legacy with the 4-arg `begin`)
/// -> NEW (this build). The old stack is populated (Easy runs, notebooks, a think cache, an ACTIVE run, an expired commit, an expired rescue
/// offer, an expired session key), drained, upgraded, and everything is checked on the same proxies.
///   * `begin`'s selector changed: Kernel and Engine are upgraded TOGETHER while globally closed; either one alone cannot start runs.
///   * spare World byte 0 reads as Easy; the appended nbPlay / prevSeed mappings are isolated from the legacy notebook words.
///   * a run started before the upgrade (ACTIVE across the drain) FINISHES AS EASY under its v1 edition: no TurnDetail, no epoch, legacy notebooks.
contract OutguardModesUpgradeTest is ModesKernelBase {
    address internal constant A = address(0xA001); // finished Easy house run, dense notebooks
    address internal constant B = address(0xA002); // chips run, all three forecasts thought for the current turn
    address internal constant C = address(0xA003); // ACTIVE with an expired commit
    address internal constant D = address(0xA004); // rescue offered, window expired
    address internal constant E = address(0xA005); // ACTIVE house run with an expired session key
    address internal constant SK = address(0x5E55);
    uint16 internal edV1Chips;

    bytes32 internal preNbA;
    bytes32 internal preNbC;
    bytes32 internal preNbD;
    bytes32 internal preEd0;
    bytes32 internal preEd1;
    bytes32 internal preForecastB;
    bytes32 internal preLegacyA;

    function _newKernelImpl() internal override returns (address) {
        return address(new LegacyKernel());
    }

    function _newEngineImpl() internal override returns (address) {
        return address(new LegacyEngine());
    }

    function setUp() public override {
        multi = new MultiCPU();
        multi.add(11, ANS0, 186, 4149);
        multi.add(12, ANS1, 186, 4150);
        multi.add(13, ANS2, 186, 4151);
        _fixtureBase(address(multi)); // OLD stack: Legacy Kernel + Legacy Engine behind the proxies, current Brains
        setM = _addSet([uint256(11), 12, 13], [address(encM3L), address(encM3L), address(encM3L)], EVAL_GAS);
        edV1Chips = _addChipsEdition(setM); // rules v1
        game.setRescueModule(module);

        // A: Easy house run, 5 turns, ended (forfeit) -> dense legacy notebooks
        _old(A, 0);
        _toTurn(A, 5, 0);
        _forfeit(A);
        // B: chips run, one learned turn, then the next turn's three forecasts cached
        _old(B, edV1Chips);
        _toTurnMaybeChips(B, 1, true);
        _thinkAll(B);
        // D: 3rd catch -> PENDING
        _old(D, 0);
        while (game.getRun(D).catches < 2) _step(D, true);
        while (game.getRun(D).room == 0) _step(D, false);
        (bool ok, uint8 mv, uint256 sk) = _findCatch(D, 400);
        require(ok, "no third catch");
        _doTurn(D, mv, sk);
        require(game.getRun(D).status == PENDING, "D pending");
        // E: ACTIVE run, session key that will have expired
        vm.prank(E);
        game.startRun(SK, uint40(vm.getBlockNumber() + 50), 0);
        _toTurn(E, 2, 0);
        // C: ACTIVE run with a commit that nobody reveals
        _old(C, 0);
        _toTurn(C, 2, 0);
        _commitAt(C, _firstLegal(C));

        // capture what must survive
        preNbA = _nbOld(A);
        preNbC = _nbOld(C);
        preNbD = _nbOld(D);
        preEd0 = keccak256(abi.encode(game.getEdition(0)));
        preEd1 = keccak256(abi.encode(game.getEdition(edV1Chips)));
        (uint8 mk, IOutguardEngine.Forecasts memory f) = brains.forecasts(B);
        assertEq(mk, 7, "B has a full think cache");
        preForecastB = keccak256(abi.encode(mk, f, _cacheRaw(B)));
        preLegacyA = _legacyWords(A);
        assertTrue(_nbOld(A) != keccak256(abi.encode(uint256(0), uint256(0), uint256(0))), "A learned");

        // drain: close, run out every commit / rescue window
        game.setOpen(false);
        vm.roll(vm.getBlockNumber() + 401);
        assertTrue(game.drained());
    }

    function _old(address p, uint16 ed) internal {
        vm.prank(p);
        game.startRun(address(0), 0, ed); // the only startRun the OLD Kernel has
    }

    function _nbOld(address p) internal view returns (bytes32) {
        (uint256 a, uint256 b, uint256 c) = game.getNotebooks(p);
        return keccak256(abi.encode(a, b, c));
    }

    /// the Easy set of `p` after the upgrade (getNotebooks(p) is the set of the player's CURRENT / last play mode)
    function _nbE(address p) internal view returns (bytes32) {
        (uint256 a, uint256 b, uint256 c) = game.getNotebooks(p, 0);
        return keccak256(abi.encode(a, b, c));
    }

    function _legacyWords(address p) internal view returns (bytes32) {
        return keccak256(abi.encode(_ld(keccak256(abi.encode(p, uint256(EBASE) + 2))), _ld(keccak256(abi.encode(p, uint256(EBASE) + 3)))));
    }

    function _upgradeEngineNew() internal {
        engine.upgradeToAndCall(address(new OutguardEngine()), "");
    }

    function _upgradeKernelNew() internal {
        game.upgradeToAndCall(address(new OutguardKernel()), "");
    }

    function _upgradeBoth() internal {
        _upgradeEngineNew();
        _upgradeKernelNew();
    }

    function _ed4() internal returns (uint16 ed) {
        ed = game.addEdition(game.RULES_VERSION_V4(), game.MODE_PLAY_HASH(), 0, 1);
        game.setEditionOpen(ed, true);
    }

    // ------------------------------------------------------------------ selector change: coordinated upgrade

    function test_T4_beginSelectorChanged_partialUpgradeCannotStartRuns_coordinatedCan() public {
        uint256 s0 = vm.snapshotState();

        // (1) Engine only: the OLD Kernel calls begin(address,uint32,uint16,uint8), which the new Engine does not have
        _upgradeEngineNew();
        vm.prank(address(0xF001));
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.GameClosed.selector));
        game.startRun(address(0), 0, 0); // still closed: nobody can start while the pair is incompatible
        game.setOpen(true);
        vm.prank(address(0xF001));
        vm.expectRevert(bytes("")); // missing selector on the new Engine: empty revert data
        game.startRun(address(0), 0, 0);
        assertEq(game.getRun(address(0xF001)).runId, 0, "no run was created");

        // (2) Kernel only: the NEW Kernel calls the 5-arg begin, which the old Engine does not have
        vm.revertToState(s0);
        _upgradeKernelNew();
        game.setOpen(true);
        vm.prank(address(0xF001));
        vm.expectRevert(bytes(""));
        game.startRun(address(0), 0, 0);
        vm.prank(address(0xF001));
        vm.expectRevert(bytes(""));
        game.startRun(address(0), 0, 0, 0);

        // (3) both upgraded while closed, reopened only after: every start path works
        vm.revertToState(s0);
        _upgradeBoth();
        assertFalse(game.isOpen(), "the game stayed closed across the upgrade");
        vm.prank(address(0xF001));
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.GameClosed.selector));
        game.startRun(address(0), 0, 0);
        game.setOpen(true);
        vm.prank(address(0xF001));
        game.startRun(address(0), 0, 0);
        uint16 ed4 = _ed4();
        vm.prank(address(0xF002));
        game.startRun(address(0), 0, ed4, 1);
        assertEq(engine.playMode(address(0xF001)), 0);
        assertEq(engine.playMode(address(0xF002)), 1);
    }

    /// the upgrade itself is drain-gated for BOTH proxies (named NotDrained) and owner-gated
    function test_T4_upgradeNeedsDrain_namedError() public {
        game.setOpen(true); // reopen: no longer drained
        address k = address(new OutguardKernel());
        address e = address(new OutguardEngine());
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.NotDrained.selector));
        game.upgradeToAndCall(k, "");
        vm.expectRevert(abi.encodeWithSelector(OutguardEngine.NotDrained.selector));
        engine.upgradeToAndCall(e, "");
    }

    /// after the upgrade the NEW implementations keep the same gates (the first upgrade ran the OLD code's gate)
    function test_T4_upgradeNeedsDrain_newImplsKeepTheGate() public {
        _upgradeBoth();
        game.setOpen(true);
        address k = address(new OutguardKernel());
        address e = address(new OutguardEngine());
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.NotDrained.selector));
        game.upgradeToAndCall(k, "");
        vm.expectRevert(abi.encodeWithSelector(OutguardEngine.NotDrained.selector));
        engine.upgradeToAndCall(e, "");
        vm.prank(address(0xBAD));
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", address(0xBAD)));
        engine.upgradeToAndCall(e, "");
    }

    // ------------------------------------------------------------------ Easy through a real upgrade is bit-identical

    function _grab(address p) internal view returns (bytes32 raw, bytes32 views) {
        raw = keccak256(abi.encode(_ld(_worldSlot(p)), _legacyWords(p), _cacheRaw(p), _persDigest(p)));
        views = keccak256(abi.encode(game.getRun(p), engine.snapshot(p)));
    }

    function _persDigest(address p) internal view returns (bytes32 h) {
        uint256[8] memory w;
        for (uint256 i; i < 8; i++) w[i] = brains.personalWord(p, keccak256("BrainM3L.personal.v1"), i);
        return keccak256(abi.encode(w));
    }

    function _logsDigest(Vm.Log[] memory l) internal pure returns (bytes32 h) {
        for (uint256 i; i < l.length; i++) {
            h = keccak256(abi.encode(h, l[i].emitter, l[i].topics, l[i].data));
        }
    }

    /// play B's cached chips turn and E's house turn on the stack as it is NOW, with fixed blocks / blockhashes; digest everything
    function _playBoth() internal returns (bytes32 rawB, bytes32 viewB, bytes32 logsB, bytes32 rawE, bytes32 viewE, bytes32 logsE) {
        uint256 cb = vm.getBlockNumber();
        // B: the think cache made BEFORE the upgrade is spent by this reveal
        bytes32 ch = _commitHash(B, 0);
        uint8 mvB = _firstLegal(B);
        ch = _commitHash(B, mvB);
        vm.prank(B);
        game.commit(B, ch);
        uint8 mvE = _firstLegal(E);
        ch = _commitHash(E, mvE);
        vm.prank(E);
        game.commit(E, ch);
        vm.roll(cb + 2);
        vm.setBlockhash(cb + 1, keccak256("bh-upgrade"));
        vm.recordLogs();
        vm.prank(B);
        game.reveal(B, mvB, SALT);
        logsB = _logsDigest(vm.getRecordedLogs());
        vm.recordLogs();
        vm.prank(E);
        game.reveal(E, mvE, SALT);
        logsE = _logsDigest(vm.getRecordedLogs());
        (rawB, viewB) = _grab(B);
        (rawE, viewE) = _grab(E);
    }

    function test_T4_easyRunsThroughRealUpgrade_bitIdentical() public {
        uint256 s0 = vm.snapshotState();
        // OLD stack, reopened: B reveals with its cache, E (ACTIVE across the drain) plays on
        game.setOpen(true);
        vm.prank(E);
        game.setSessionKey(address(0), 0); // E's old key expired: the player acts alone
        (bytes32 rB0, bytes32 vB0, bytes32 lB0, bytes32 rE0, bytes32 vE0, bytes32 lE0) = _playBoth();
        // NEW stack from the same drained state
        vm.revertToState(s0);
        _upgradeBoth();
        game.setOpen(true);
        vm.prank(E);
        game.setSessionKey(address(0), 0);
        (bytes32 rB1, bytes32 vB1, bytes32 lB1, bytes32 rE1, bytes32 vE1, bytes32 lE1) = _playBoth();
        assertEq(rB1, rB0, "B (chips Easy): world word, legacy notebooks, brains cache, personal notebooks bit-identical old vs new");
        assertEq(vB1, vB0, "B: run record + snapshot bit-identical");
        assertEq(lB1, lB0, "B: every event bit-identical (no TurnDetail for Easy)");
        assertEq(rE1, rE0, "E (house Easy, started before the upgrade): raw state bit-identical");
        assertEq(vE1, vE0, "E: views bit-identical");
        assertEq(lE1, lE0, "E: events bit-identical");
        // the think cache written BEFORE the upgrade was valid for the reveal AFTER it (revision / runId stamps survived)
        assertEq(game.getRun(B).turn, 2, "B resolved turn 1 with the pre-upgrade cache");
        // a run started before the upgrade finishes as Easy: playMode 0, no epoch record
        assertEq(engine.playMode(E), 0, "E is Easy");
        assertEq(engine.playMode(B), 0, "B is Easy");
        assertEq(_epoch(E, 1) | _epoch(E, 2), 0, "no epoch record for a pre-upgrade run");
    }

    // ------------------------------------------------------------------ spare byte, appended fields, old editions

    function test_T4_spareByteReadsAsEasy_appendedMappingsIsolated_editionsPreserved() public {
        _upgradeBoth();
        game.setOpen(true);
        // old data reads as Easy
        assertEq(uint256(_ld(_worldSlot(A))) >> 248, 0, "World byte 31 of an old world is 0");
        assertEq(engine.playMode(A), 0);
        assertEq(engine.shownGuard(E), R.SHOWN_NONE, "Easy shows no arrow");
        assertEq(_nbOld(A), preNbA, "A's notebooks survived the upgrade");
        (uint256 e1, uint256 e2, uint256 e3) = game.getNotebooks(A, 0);
        assertEq(keccak256(abi.encode(e1, e2, e3)), preNbA, "getNotebooks(A, Easy) == the old getNotebooks(A)");
        // nothing in the appended mappings
        for (uint256 i; i < 5; i++) {
            address q = i == 0 ? A : (i == 1 ? B : (i == 2 ? C : (i == 3 ? D : E)));
            assertEq(_nbDigest(q) == _legacyOnly(q), true, "appended nbPlay / prevSeed all zero for every old player");
        }
        // old edition records preserved byte for byte; v1 stays Easy only
        assertEq(keccak256(abi.encode(game.getEdition(0))), preEd0, "edition 0 preserved");
        assertEq(keccak256(abi.encode(game.getEdition(edV1Chips))), preEd1, "old chips edition preserved");
        vm.prank(A);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.PlayModeNotInEdition.selector, uint16(0), uint8(1)));
        game.startRun(address(0), 0, 0, 1);
        // A starts a MEDIUM run on a new v2 edition: the dense Easy notebooks are NOT its Medium set
        uint16 ed4 = _ed4();
        vm.prank(A);
        game.startRun(address(0), 0, ed4, 1);
        assertEq(_nbE(A), preNbA, "Easy set unchanged by starting Medium");
        assertEq(_nbOr(A, 1), 0, "Medium set starts empty (isolated from the legacy mapping)");
        assertEq(_legacyWords(A), preLegacyA, "legacy words byte-identical");
        _step(A, false);
        assertEq(_legacyWords(A), preLegacyA, "a Medium step leaves the legacy words untouched");
        assertTrue(_nbOr(A, 1) != 0, "Medium learned into nbPlay[1]");
        assertEq(_nbE(A), preNbA, "Easy view unchanged after a Medium step");
        assertEq(_recG2(A, 2) | _recW(A, 2), 0, "Hard record untouched");
        assertEq(_epoch(A, 1), 1);
    }

    function _legacyOnly(address p) internal view returns (bytes32) {
        // the digest of an all-zero appended region with the player's legacy words
        return keccak256(
            abi.encode(
                _ld(keccak256(abi.encode(p, uint256(EBASE) + 2))), _ld(keccak256(abi.encode(p, uint256(EBASE) + 3))),
                uint256(0), uint256(0), uint256(0), uint256(0), uint256(0)
            )
        );
    }

    // ------------------------------------------------------------------ ACTIVE run + expired records across the drain

    function test_T4_expiredCommit_forfeitsAfterUpgrade_notebooksUntouched() public {
        _upgradeBoth();
        game.setOpen(true);
        assertTrue(game.getRun(C).committed, "C's commit survived");
        vm.prank(address(0xBAD)); // anyone
        game.forfeit(C);
        assertEq(game.getRun(C).status, R.CAUGHT);
        assertEq(_nbOld(C), preNbC, "forfeit leaves the notebooks as they were");
        assertEq(_epoch(C, 1) | _epoch(C, 2), 0);
    }

    function test_T4_expiredRescue_finalisedByStartRun_andByDecline_afterUpgrade() public {
        _upgradeBoth();
        game.setOpen(true);
        assertEq(game.getRun(D).status, PENDING, "offer survived the drain");
        assertTrue(block.number > game.pendingUntil(D), "...and its window expired during it");
        uint16 ed4 = _ed4();
        uint256 s = vm.snapshotState();
        // (1) a stranger finalises
        vm.prank(address(0xBAD));
        game.declineRescue(D);
        assertEq(game.getRun(D).status, R.CAUGHT);
        assertEq(_nbOld(D), preNbD, "decline leaves the notebooks");
        // (2) the player's own startRun finalises and begins a Medium run (epoch 1, only from begin)
        vm.revertToState(s);
        vm.recordLogs();
        vm.prank(D);
        game.startRun(address(0), 0, ed4, 1);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool declined;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == IOutguardRescue.RescueDeclined.selector) {
                (, bool expired) = abi.decode(logs[i].data, (uint32, bool));
                declined = expired;
            }
        }
        assertTrue(declined, "RescueDeclined(expired = true)");
        assertEq(engine.playMode(D), 1);
        assertEq(_epoch(D, 1), 1);
        assertEq(_nbE(D), preNbD, "the old Easy notebooks of D are not touched");
        assertEq(_nbOr(D, 1), 0);
    }

    function test_T4_expiredKey_staysExpired_playerStillActs() public {
        _upgradeBoth();
        game.setOpen(true);
        uint8 mv = _firstLegal(E);
        bytes32 ch = _commitHash(E, mv);
        vm.prank(SK);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.KeyExpired.selector));
        game.commit(E, ch);
        vm.prank(E);
        game.commit(E, ch);
        assertTrue(game.getRun(E).committed);
    }

    // ------------------------------------------------------------------ gas: Easy startRun within +2%

    bytes32 internal constant IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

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
        uint256 g0 = gasleft();
        if (fourArg) game.startRun(address(0), 0, ed, pm);
        else game.startRun(address(0), 0, ed);
        used = g0 - gasleft();
        vm.revertToState(snap);
    }

    function test_T4_gas_easyStartRun_within2pct() public {
        uint256 s0 = vm.snapshotState();
        game.setOpen(true);
        uint256 oldHouse = _gasStart(address(0xF101), 0, 0, false);
        uint256 oldChips = _gasStart(address(0xF102), 0, edV1Chips, false);
        vm.revertToState(s0);
        _upgradeBoth();
        game.setOpen(true);
        uint256 newHouse = _gasStart(address(0xF101), 0, 0, false);
        uint256 newChips = _gasStart(address(0xF102), 0, edV1Chips, false);
        uint16 ed4 = _ed4();
        uint256 newHouse4 = _gasStart(address(0xF103), 0, ed4, true);
        uint256 med = _gasStart(address(0xF104), 1, ed4, true);
        uint256 hard = _gasStart(address(0xF105), 2, ed4, true);
        emit log_named_uint("GAS startRun OLD house (3-arg)", oldHouse);
        emit log_named_uint("GAS startRun NEW house Easy (3-arg)", newHouse);
        emit log_named_uint("GAS startRun OLD chips (3-arg)", oldChips);
        emit log_named_uint("GAS startRun NEW chips Easy (3-arg)", newChips);
        emit log_named_uint("GAS startRun NEW v2 house Easy (4-arg)", newHouse4);
        emit log_named_uint("GAS startRun NEW Medium first (4-arg)", med);
        emit log_named_uint("GAS startRun NEW Hard first (4-arg)", hard);
        assertLe(newHouse * 100, oldHouse * 102, "Easy house startRun within +2%");
        assertLe(newChips * 100, oldChips * 102, "Easy chips startRun within +2%");
    }
}

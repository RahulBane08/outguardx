// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Test.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";
import {OutguardKernel} from "../src/OutguardKernel.sol";
import {OutguardBrains} from "../src/OutguardBrains.sol";
import {ChipCall} from "../src/ChipCall.sol";
import {IOutguardEngine} from "../src/IOutguardEngine.sol";
import {OutguardEngine} from "../src/OutguardEngine.sol";
import {IOutguardRescue, IRescueRun} from "../src/IOutguardRescue.sol";
import {MultiCPU, MultiCPUOther} from "./mocks/ChipMocks.sol";
import {BrainsFixture, BrainsV2} from "./OutguardBrains.t.sol";
import {ridOf, turnOf, prevRun, untilOf} from "./RunIdOf.sol";

/// S6d: play modes at the KERNEL level (real Kernel + Engine + Brains proxies, mock chips).
///   K  startRun(.., playMode), BadPlayMode, RunMode event, v1 / v2 edition identity, getNotebooks(player, playMode)
///   T1 H6 a,b,c,d,e,g   T2 terminal paths   T3 Medium -> Hard -> Medium career + learn-failure rollback   T5 epoch overflow
/// Every revert test names its expected error. One group = one set of test functions (prefix K / T1a.. / T2 / T3 / T5) so a mutation shows which group went RED.
abstract contract ModesKernelBase is BrainsFixture {
    bytes32 internal constant EBASE = 0xe9a90263238fa7a85f776beaec685b28a00b6f8d89e205836565944578943d00;
    uint256 internal constant BRAINS_BASE = 0x8fc1a321c736a2479f9e22119f93443037c2febd355ce4393e86d5b4939d2400;
    bytes32 internal constant TD = keccak256("TurnDetail(address,uint32,uint256)");
    uint8 internal constant ANS0 = 0 | (2 << 2) | (1 << 4);
    uint8 internal constant ANS1 = 2 | (3 << 2) | (2 << 4);
    uint8 internal constant ANS2 = 3 | (0 << 2) | (3 << 4);
    uint8 internal constant PENDING = 4;

    MultiCPU internal multi;
    uint16 internal setM;
    uint16 internal edHouse; // rules v2, house M0
    uint16 internal edChips; // rules v2, chips set M
    address internal module = address(0xB0B);
    uint256 internal nPl;

    function setUp() public virtual {
        multi = new MultiCPU();
        multi.add(11, ANS0, 186, 4149);
        multi.add(12, ANS1, 186, 4150);
        multi.add(13, ANS2, 186, 4151);
        _fixtureBase(address(multi));
        setM = _addSet([uint256(11), 12, 13], [address(encM3L), address(encM3L), address(encM3L)], EVAL_GAS);
        edHouse = _addV4(0);
        edChips = _addV4(setM);
        game.setRescueModule(module);
    }

    // ------------------------------------------------------------------ editions / starts

    function _addV4(uint16 setId) internal returns (uint16 ed) {
        ed = game.addEdition(game.RULES_VERSION_V4(), game.MODE_PLAY_HASH(), setId, 1);
        game.setEditionOpen(ed, true);
    }

    function _pl() internal returns (address p) {
        p = address(uint160(0xB000 + nPl++));
    }

    function _startPM(address p, uint16 ed, uint8 pm) internal {
        vm.prank(p);
        _startCompat(address(0), 0, ed, pm, true);
    }

    function _newRun(uint16 ed, uint8 pm) internal returns (address p) {
        p = _pl();
        _startPM(p, ed, pm);
    }

    // ------------------------------------------------------------------ turns

    function _commitAt(address p, uint8 mv) internal returns (uint256 cb) {
        cb = vm.getBlockNumber();
        _commit(p, mv);
    }

    function _revealBh(address p, uint8 mv, uint256 cb, bytes32 bh) internal {
        vm.roll(cb + 2);
        vm.setBlockhash(cb + 1, bh);
        vm.prank(p);
        game.reveal(p, mv, SALT);
    }

    function _turn(address p, uint8 mv, bytes32 bh) internal {
        uint256 cb = _commitAt(p, mv);
        _revealBh(p, mv, cb, bh);
    }

    /// a pseudo-random blockhash whose low two bits are `low` (so two of them are guaranteed to differ in parity)
    function _bhLow(string memory tag, uint256 low) internal pure returns (bytes32) {
        return bytes32((uint256(keccak256(abi.encode(tag, low))) & ~uint256(3)) | low);
    }

    function _active(address p) internal view returns (bool) {
        return game.getRun(p).status == R.ACTIVE;
    }

    /// play first-legal moves until the run is at `turn` (still ACTIVE)
    function _toTurn(address p, uint8 turn, uint256) internal {
        while (game.getRun(p).turn < turn) _step(p, false);
    }

    function _doTurn(address p, uint8 move, uint256 skip) internal {
        vm.roll(vm.getBlockNumber() + skip);
        _commit(p, move);
        _reveal(p, move);
    }

    /// end an ACTIVE run through the commit-window forfeit
    function _forfeit(address p) internal {
        uint256 cb = _commitAt(p, _firstLegal(p));
        vm.roll(cb + game.WINDOW() + 1);
        _forfeitCompat(p);
    }

    function _detail(Vm.Log[] memory logs) internal view returns (bool ok, uint256 packed) {
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(engine) && logs[i].topics[0] == TD) return (true, abi.decode(logs[i].data, (uint256)));
        }
    }

    function _seedOf(Vm.Log[] memory logs) internal view returns (uint256 seed) {
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(game) && logs[i].topics[0] == OutguardKernel.TurnResolved.selector) {
                (,,,,,,, seed) = abi.decode(logs[i].data, (uint32, uint8, uint8, uint8, uint8, uint8, uint8, uint256));
            }
        }
    }

    // ------------------------------------------------------------------ raw Engine / Brains storage

    function _worldSlot(address p) internal pure returns (bytes32) {
        return keccak256(abi.encode(p, uint256(EBASE) + 1));
    }

    function _recSlot(address p, uint8 pm) internal pure returns (uint256) {
        uint256 inner = uint256(keccak256(abi.encode(p, uint256(EBASE) + 4)));
        return uint256(keccak256(abi.encode(uint256(pm), inner)));
    }

    function _ld(bytes32 slot) internal view returns (bytes32) {
        return vm.load(address(engine), slot);
    }

    function _recG2(address p, uint8 pm) internal view returns (uint256) {
        return uint256(_ld(bytes32(_recSlot(p, pm))));
    }

    function _recW(address p, uint8 pm) internal view returns (uint256) {
        return uint256(_ld(bytes32(_recSlot(p, pm) + 1)));
    }

    function _epoch(address p, uint8 pm) internal view returns (uint32) {
        return uint32(_recW(p, pm) >> 192);
    }

    function _stamp(address p, uint8 pm) internal view returns (uint32) {
        return uint32(_recW(p, pm) >> 160);
    }

    function _prevSeed(address p) internal view returns (uint256) {
        return uint256(_ld(keccak256(abi.encode(p, uint256(EBASE) + 5))));
    }

    /// every notebook word of the player in the Engine (legacy mappings, both play-mode records, prevSeed): NOT the world word
    function _nbDigest(address p) internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                _ld(keccak256(abi.encode(p, uint256(EBASE) + 2))),
                _ld(keccak256(abi.encode(p, uint256(EBASE) + 3))),
                _recG2(p, 1), _recW(p, 1), _recG2(p, 2), _recW(p, 2), _prevSeed(p)
            )
        );
    }

    function _rawAll(address p) internal view returns (bytes32) {
        return keccak256(abi.encode(_ld(_worldSlot(p)), _nbDigest(p)));
    }

    function _cacheRaw(address p) internal view returns (bytes32) {
        return vm.load(address(brains), keccak256(abi.encode(p, uint256(BRAINS_BASE) + 4)));
    }

    function _nbv(address p, uint8 pm) internal view returns (bytes32) {
        (uint256 a, uint256 b, uint256 c) = game.getNotebooks(p, pm);
        return keccak256(abi.encode(a, b, c));
    }

    function _nbOr(address p, uint8 pm) internal view returns (uint256) {
        (uint256 a, uint256 b, uint256 c) = game.getNotebooks(p, pm);
        return a | b | c;
    }

    function _toTurnMaybeChips(address p, uint8 turn, bool chips) internal {
        while (game.getRun(p).turn < turn) {
            require(_active(p), "run ended early");
            if (chips) _thinkAll(p);
            _turn(p, _firstLegal(p), keccak256(abi.encode("bhC", game.getRun(p).turn, p)));
        }
    }

    // ------------------------------------------------------------------ catches (copy of the Rescue suite's search, on the v2 house edition)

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

    /// advance one turn and KEEP it: with `wantCatch` the first attempt that catches, else the first that stays ACTIVE and uncaught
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

    /// a fresh player on the v2 house edition in play mode pm, played to the 3rd catch: PENDING (rescue offered)
    function _toPending(uint8 pm) internal returns (address p) {
        p = _newRun(edHouse, pm);
        while (game.getRun(p).catches < 2) _step(p, true);
        while (game.getRun(p).room == 0) _step(p, false);
        (bool ok, uint8 mv, uint256 sk) = _findCatch(p, 400);
        require(ok, "no third catch");
        _doTurn(p, mv, sk);
        require(game.getRun(p).status == PENDING, "not pending");
    }
}

contract OutguardKernelModesTest is ModesKernelBase {
    function _addV3(uint16 setId) internal returns (uint16 ed) {
        ed = game.addEdition(game.RULES_VERSION_NO_AMBUSH(), game.MODE_NO_AMBUSH_HASH(), setId, 1);
        game.setEditionOpen(ed, true);
    }

    /// rules v3 (no ambush) is registered only with its own hash; its hash is refused under v1 / v2, and the v2 hash under v3
    function test_noAmbush_editionIdentity_crossPairsRefused() public {
        bytes32 noAmb = game.MODE_NO_AMBUSH_HASH();
        uint16 v3 = game.RULES_VERSION_NO_AMBUSH();
        assertEq(v3, 3);
        uint16 ed = _addV3(0);
        OutguardKernel.Edition memory e = game.getEdition(ed);
        assertEq(e.rulesVersion, 3, "v3 edition stored");
        assertEq(e.modeConfigHash, noAmb, "no-ambush hash stored");
        assertEq(e.mode, 1, "v3 plays the PLAY mode id (Easy / Medium / Hard)");
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.UnsupportedEdition.selector, uint16(1), noAmb));
        game.addEdition(1, noAmb, 0, 1);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.UnsupportedEdition.selector, uint16(2), noAmb));
        game.addEdition(2, noAmb, 0, 1);
        bytes32 play = game.MODE_PLAY_HASH();
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.UnsupportedEdition.selector, v3, play));
        game.addEdition(v3, play, 0, 1);
        bytes32 junk = keccak256("outguardx.mode.play.no-ambush.typo");
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.UnsupportedEdition.selector, v3, junk));
        game.addEdition(v3, junk, 0, 1);
    }

    /// only the Kernel may begin a no-ambush run: the player, a stranger and the owner are refused before any write
    function test_noAmbush_beginOnlyKernel() public {
        address p = _newRun(edHouse, 0);
        assertFalse(engine.noAmbushOf(p), "fixture: a v2 run");
        address[3] memory who = [p, address(0xBAD), address(this)];
        for (uint256 i; i < 3; i++) {
            vm.prank(who[i]);
            vm.expectRevert(OutguardEngine.NotKernel.selector);
            engine.beginNoAmbush(p, 99, edHouse, 0, 1);
        }
        assertFalse(engine.noAmbushOf(p), "nothing written");
        assertEq(engine.playMode(p), 0, "play mode unchanged");
    }

    /// the flag follows the edition of EACH run of the same player: v3 -> v2 -> v3, every play mode
    function test_noAmbush_flagFollowsEditionAcrossRuns() public {
        uint16 ed3 = _addV3(0);
        for (uint8 pm; pm <= 2; pm++) {
            address p = _pl();
            _startPM(p, ed3, pm);
            assertTrue(engine.noAmbushOf(p), "v3 run: no ambush");
            _forfeit(p);
            _startPM(p, edHouse, pm);
            assertFalse(engine.noAmbushOf(p), "v2 run after a v3 run: ambush back (flag reset by begin)");
            _forfeit(p);
            _startPM(p, ed3, pm);
            assertTrue(engine.noAmbushOf(p), "v3 again");
        }
    }

    // ================================================================== K: startRun / events / editions / views

    function test_K1_badPlayMode_named() public {
        for (uint8 pm = 3; pm < 6; pm++) {
            vm.prank(address(0xAAA1));
            vm.expectRevert(abi.encodeWithSelector(R.BadPlayMode.selector, pm));
            game.startRun(address(0), 0, edHouse, pm, prevRun(address(game)));
        }
        vm.prank(address(0xAAA1));
        vm.expectRevert(abi.encodeWithSelector(R.BadPlayMode.selector, uint8(255)));
        game.startRun(address(0), 0, edHouse, 255, prevRun(address(game)));
        // nothing started
        assertEq(game.getRun(address(0xAAA1)).runId, 0, "no run after a BadPlayMode");
    }

    function test_K1_playModeStored_andRunModeEvent_allModes_houseAndChips() public {
        for (uint8 pm; pm < 3; pm++) {
            for (uint8 kind; kind < 2; kind++) {
                address p = _pl();
                uint16 ed = kind == 0 ? edHouse : edChips;
                vm.recordLogs();
                _startPM(p, ed, pm);
                Vm.Log[] memory logs = vm.getRecordedLogs();
                bool seen;
                for (uint256 i; i < logs.length; i++) {
                    if (logs[i].emitter == address(game) && logs[i].topics[0] == OutguardKernel.RunMode.selector) {
                        assertEq(address(uint160(uint256(logs[i].topics[1]))), p, "RunMode player");
                        (uint32 runId, uint8 gotPm) = abi.decode(logs[i].data, (uint32, uint8));
                        assertEq(runId, 1, "RunMode runId");
                        assertEq(gotPm, pm, "RunMode playMode");
                        seen = true;
                    }
                }
                assertTrue(seen, "RunMode emitted");
                assertEq(engine.playMode(p), pm, "Engine world playMode (house and chips runs both get play modes)");
                assertEq(engine.snapshot(p).mode, kind, "execution mode independent of the play mode");
            }
        }
    }

    function test_K1_threeArg_isEasy_andIdenticalTo_fourArgZero() public {
        // same edition (v1 edition 0), two players with the same history of calls -> same raw words except the player-keyed slots
        address a = address(0xE001);
        address b = address(0xE002);
        vm.recordLogs();
        vm.prank(a);
        game.startRun(address(0), 0, 0, prevRun(address(game)));
        Vm.Log[] memory la = vm.getRecordedLogs();
        vm.prank(b);
        game.startRun(address(0), 0, 0, 0, prevRun(address(game)));
        Vm.Log[] memory lb = vm.getRecordedLogs();
        assertEq(uint256(_ld(_worldSlot(a))), uint256(_ld(_worldSlot(b))) , "3-arg == 4-arg(.., 0): same world word (runId 1 both)");
        assertEq(engine.playMode(a), 0);
        assertEq(la.length, lb.length, "same event count");
        for (uint256 i; i < la.length; i++) {
            assertEq(la[i].topics[0], lb[i].topics[0], "same event kinds");
            if (la[i].emitter == address(game) && la[i].topics[0] == OutguardKernel.RunMode.selector) {
                (, uint8 pm) = abi.decode(la[i].data, (uint32, uint8));
                assertEq(pm, 0, "3-arg emits RunMode(.., 0)");
            }
        }
        // the 3-arg call works on a v2 edition too (Easy)
        vm.prank(address(0xE003));
        game.startRun(address(0), 0, edHouse, prevRun(address(game)));
        assertEq(engine.playMode(address(0xE003)), 0);
    }

    function test_K3_v1EditionIsEasyOnly_named() public {
        // edition 0 (house) and any v1 edition: Medium / Hard are refused
        for (uint8 pm = 1; pm < 3; pm++) {
            vm.prank(address(0xE010));
            vm.expectRevert(abi.encodeWithSelector(OutguardKernel.PlayModeNotInEdition.selector, uint16(0), pm));
            game.startRun(address(0), 0, 0, pm, prevRun(address(game)));
        }
        uint16 v1Chips = _addChipsEdition(setM); // rules v1 (ChipsBase)
        vm.prank(address(0xE010));
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.PlayModeNotInEdition.selector, v1Chips, uint8(2)));
        game.startRun(address(0), 0, v1Chips, 2, prevRun(address(game)));
        // Easy on v1 still works
        vm.prank(address(0xE010));
        game.startRun(address(0), 0, v1Chips, 0, prevRun(address(game)));
        assertEq(game.getRun(address(0xE010)).runId, 1);
    }

    function test_K3_editionIdentity_v1Preserved_v2Added() public {
        OutguardKernel.Edition memory e0 = game.getEdition(0);
        assertEq(e0.rulesVersion, 1, "edition 0 keeps rules v1");
        assertEq(e0.modeConfigHash, game.MODE_EASY_HASH(), "edition 0 keeps the easy hash");
        assertEq(e0.mode, 0);
        OutguardKernel.Edition memory e = game.getEdition(edHouse);
        assertEq(e.rulesVersion, 2, "new edition: rules v2 (Rules v4 play modes)");
        assertEq(e.modeConfigHash, keccak256("outguardx.mode.play.v4"), "new mode hash");
        assertEq(e.mode, 1, "mode id PLAY");
        assertTrue(game.RULES_VERSION_V4() != game.RULES_VERSION());
        assertTrue(game.MODE_PLAY_HASH() != game.MODE_EASY_HASH());
        // cross pairs are refused, named
        bytes32 easy = game.MODE_EASY_HASH();
        bytes32 play = game.MODE_PLAY_HASH();
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.UnsupportedEdition.selector, uint16(1), play));
        game.addEdition(1, play, 0, 1);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.UnsupportedEdition.selector, uint16(2), easy));
        game.addEdition(2, easy, 0, 1);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.UnsupportedEdition.selector, uint16(3), play));
        game.addEdition(3, play, 0, 1);
        // a v2 edition also plays Easy
        address p = _newRun(edHouse, 0);
        assertEq(engine.playMode(p), 0);
    }

    /// K2: getNotebooks(player, pm) = the lazily faded set of mode pm; the snapshot of a run of that mode shows the same words
    function test_K2_getNotebooks_perMode_fadedView() public {
        address p = _newRun(edHouse, 2); // Hard: FULL fade
        _toTurn(p, 20, 31);
        // run 1 learned a dense Hard set; end it and start run 2 (epoch 2, stamp 1): the view is faded, the stored words are not
        _forfeit(p);
        uint256 stored = _recG2(p, 2) | (_recW(p, 2) & type(uint160).max);
        assertTrue(stored != 0, "Hard notebooks learned");
        bytes32 storedDigest = keccak256(abi.encode(_recG2(p, 2), _recW(p, 2) & type(uint160).max));
        vm.prank(p);
        game.startRun(address(0), 0, edHouse, 2, prevRun(address(game)));
        assertEq(_epoch(p, 2), 2);
        assertEq(_stamp(p, 2), 1);
        (uint256 a, uint256 b, uint256 c) = game.getNotebooks(p, 2);
        uint256[3] memory snapNb = engine.snapshot(p).nb;
        assertEq(a, snapNb[0], "view == snapshot nb (G1)");
        assertEq(b, snapNb[1], "view == snapshot nb (G2)");
        assertEq(c, snapNb[2], "view == snapshot nb (G3)");
        uint256[3] memory faded = R.fadeNb([_recW(p, 2) & type(uint128).max, _recG2(p, 2), (_recW(p, 2) >> 128) & type(uint32).max], 2, 1);
        assertEq(a, faded[0], "G1 = fade(full, missed 1)");
        assertEq(b, faded[1], "G2 = fade(full, missed 1)");
        assertEq(c, faded[2], "G3 = fade(full, missed 1)");
        assertTrue(a != (_recW(p, 2) & type(uint128).max) || b != _recG2(p, 2), "the fade changed the words (test discriminates)");
        assertTrue(a | b | c != 0, "the faded view is not empty: the full-fade value itself is pinned (test discriminates a wrong mode / policy)");
        assertEq(keccak256(abi.encode(_recG2(p, 2), _recW(p, 2) & type(uint160).max)), storedDigest, "the view changed no stored payload word");
        // the other modes are separate sets: empty
        assertEq(_nbOr(p, 0), 0, "Easy set untouched");
        assertEq(_nbOr(p, 1), 0, "Medium set untouched");
        // an unplayed player: zeros in every mode
        assertEq(_nbOr(address(0xDEAD), 1) | _nbOr(address(0xDEAD), 2) | _nbOr(address(0xDEAD), 0), 0);
        // named error
        vm.expectRevert(abi.encodeWithSelector(R.BadPlayMode.selector, uint8(3)));
        game.getNotebooks(p, 3);
    }

    function test_K2_easyView_equalsLegacyGetNotebooks() public {
        address p = _newRun(0, 0);
        _toTurn(p, 4, 5);
        (uint256 a, uint256 b, uint256 c) = game.getNotebooks(p);
        (uint256 x, uint256 y, uint256 z) = game.getNotebooks(p, 0);
        assertEq(a, x);
        assertEq(b, y);
        assertEq(c, z);
        assertTrue(a | b | c != 0, "Easy learned");
    }

    // ================================================================== T1 (H6 a,b,c,d,e,g)

    /// a: same state, different seeds -> same shown guard and same pass-1 plan; the hidden part (rolls / finals) differs.
    function _t1a(uint8 pm) internal {
        address p = _newRun(edHouse, pm);
        uint256 turnsHidden;
        for (uint256 t; t < 8 && _active(p); t++) {
            uint8 mv = _firstLegal(p);
            uint8 shownView = engine.shownGuard(p);
            if (pm == 2) assertEq(shownView, R.SHOWN_NONE, "Hard shows nothing");
            uint256 cb = _commitAt(p, mv);
            uint256 s = vm.snapshotState();
            uint256 firstP1;
            uint256 firstHidden;
            uint256 firstSeed;
            bool hiddenDiffers;
            bool seedsDiffer;
            for (uint256 k; k < 6; k++) {
                vm.revertToState(s);
                s = vm.snapshotState();
                vm.recordLogs();
                _revealBh(p, mv, cb, keccak256(abi.encode("bhA", t, k)));
                Vm.Log[] memory logs = vm.getRecordedLogs();
                (bool ok, uint256 d) = _detail(logs);
                assertTrue(ok, "TurnDetail emitted for Medium / Hard");
                assertEq((d >> 10) & 3, shownView, "T1a: shown guard (event) == shown guard read BEFORE the reveal, whatever the seed");
                uint256 p1 = (d >> 56) & 0xFFFFFF;
                uint256 hidden = d >> 80; // final tops + hide rolls
                uint256 seed = _seedOf(logs);
                if (k == 0) {
                    firstP1 = p1;
                    firstHidden = hidden;
                    firstSeed = seed;
                } else {
                    assertEq(p1, firstP1, "T1a: pass-1 plan does not depend on seed[t]");
                    if (hidden != firstHidden) hiddenDiffers = true;
                    if (seed != firstSeed) seedsDiffer = true;
                }
            }
            assertTrue(seedsDiffer, "the timelines really had different seeds");
            if (hiddenDiffers) turnsHidden++;
            // keep going: really play this turn
            vm.revertToState(s);
            _revealBh(p, mv, cb, keccak256(abi.encode("bhA-real", t)));
        }
        assertGt(turnsHidden, 0, "T1a: the hidden part (rolls / final tops) DOES depend on the seed in some state (test discriminates)");
    }

    function test_T1a_sameState_twoSeeds_sameShownAndPlan_hiddenDiffer_medium() public {
        _t1a(1);
    }

    function test_T1a_sameState_twoSeeds_sameShownAndPlan_hiddenDiffer_hard() public {
        _t1a(2);
    }

    /// b: no view and no event before the reveal depends on seed[t] (the seed block is only known after the commit; views read only stored state)
    function _views(address p, uint8 pm) internal view returns (bytes32) {
        (uint8 mask, IOutguardEngine.Forecasts memory f) = brains.forecasts(p);
        (bytes32 ch, uint40 cbk) = game.getCommit(p);
        return keccak256(
            abi.encode(
                engine.shownGuard(p), engine.snapshot(p), game.getRun(p), game.legalMoves(p), ch, cbk, _nbv(p, pm),
                engine.playMode(p), mask, f, _rawAll(p)
            )
        );
    }

    function _t1b(uint16 ed, uint8 pm, bool chips) internal {
        address p = _newRun(ed, pm);
        _toTurnMaybeChips(p, 2, chips);
        if (chips) _thinkAll(p);
        uint8 mv = _firstLegal(p);
        vm.recordLogs();
        uint256 cb = _commitAt(p, mv);
        Vm.Log[] memory commitLogs = vm.getRecordedLogs();
        uint256 s = vm.snapshotState();
        bytes32[4] memory before;
        bytes32[4] memory afterV;
        for (uint256 k; k < 4; k++) {
            vm.revertToState(s);
            s = vm.snapshotState();
            vm.roll(cb + 2);
            vm.setBlockhash(cb + 1, _bhLow("bhB", k)); // low 2 bits = k: the four seeds really differ in what a bug could read
            before[k] = _views(p, pm);
            vm.prank(p);
            game.reveal(p, mv, SALT);
            afterV[k] = _views(p, pm);
        }
        for (uint256 k = 1; k < 4; k++) {
            assertEq(before[k], before[0], "T1b: no pre-reveal view depends on seed[t]");
        }
        bool moved;
        for (uint256 k = 1; k < 4; k++) {
            if (afterV[k] != afterV[0]) moved = true;
        }
        assertTrue(moved, "T1b: after the reveal the views DO depend on the seed (test discriminates)");
        // the only event before the reveal is Committed (no seed in it)
        assertEq(commitLogs.length, 1);
        assertEq(commitLogs[0].topics[0], OutguardKernel.Committed.selector);
    }

    function test_T1b_noViewDependsOnSeed_medium_house() public {
        _t1b(edHouse, 1, false);
    }

    function test_T1b_noViewDependsOnSeed_hard_house() public {
        _t1b(edHouse, 2, false);
    }

    function test_T1b_noViewDependsOnSeed_medium_chips() public {
        _t1b(edChips, 1, true);
    }

    function test_T1b_noViewDependsOnSeed_hard_chips() public {
        _t1b(edChips, 2, true);
    }

    /// c: think before or after the commit -> identical cache bytes; the seed (blockhash) never enters the forecasts
    function _t1c(uint8 pm, uint8 turn) internal {
        address p = _newRun(edChips, pm);
        _toTurnMaybeChips(p, turn, true);
        uint8 mv = _firstLegal(p);
        uint256 s0 = vm.snapshotState();
        bytes32 refCache;
        bytes32 refLogs;
        for (uint256 v; v < 4; v++) {
            vm.revertToState(s0);
            s0 = vm.snapshotState();
            bool thinkAfter = v >= 2; // v 0,1: think then commit ; v 2,3: commit then think (at the first revealable block)
            bytes32 bh = _bhLow("bhD", v & 1);
            vm.recordLogs();
            uint256 cb = vm.getBlockNumber();
            if (thinkAfter) {
                _commit(p, mv);
                vm.roll(cb + 2);
                vm.setBlockhash(cb + 1, bh); // the seed block is known: thinking may not depend on it
                _thinkAll(p);
            } else {
                _thinkAll(p);
                _commit(p, mv);
                vm.roll(cb + 2);
                vm.setBlockhash(cb + 1, bh);
            }
            Vm.Log[] memory logs = vm.getRecordedLogs();
            bytes32 thoughts;
            for (uint256 i; i < logs.length; i++) {
                if (logs[i].emitter == address(brains)) thoughts = keccak256(abi.encode(thoughts, logs[i].topics[0], logs[i].data));
            }
            bytes32 cache = _cacheRaw(p);
            (uint8 mask, IOutguardEngine.Forecasts memory f) = brains.forecasts(p);
            assertEq(mask, 7, "all three guards thought");
            bytes32 cacheAll = keccak256(abi.encode(cache, f));
            if (v == 0) {
                refCache = cacheAll;
                refLogs = thoughts;
                assertTrue(uint256(cache) != 0, "a real cache word");
            } else {
                assertEq(cacheAll, refCache, "T1c: identical cache bytes, think before / after the commit, any seed");
                assertEq(thoughts, refLogs, "T1c: identical Thought events");
            }
        }
    }

    function test_T1c_thinkBeforeAfterCommit_identicalCache_medium_turn0() public {
        _t1c(1, 0);
    }

    function test_T1c_thinkBeforeAfterCommit_identicalCache_hard_turn2() public {
        _t1c(2, 2);
    }

    /// d: the session key expiring changes neither the shown guard nor the seed (and the key cannot reveal after expiry, named)
    function _t1dRun(uint8 pm) internal {
        address p = _pl();
        address sk = address(0x5E55);
        vm.prank(p);
        game.startRun(sk, uint40(vm.getBlockNumber() + 5), edHouse, pm, prevRun(address(game)));
        uint8 mv = _firstLegal(p);
        uint8 shownView = engine.shownGuard(p);
        uint256 cb = vm.getBlockNumber();
        bytes32 ch = _commitHash(p, mv);
        vm.prank(sk);
        game.commit(p, ch, ridOf(address(game), p), turnOf(address(game), p));
        bytes32 bh = keccak256("bhE");
        uint256 s = vm.snapshotState();
        // timeline A: the key reveals inside its expiry
        vm.roll(cb + 2);
        vm.setBlockhash(cb + 1, bh);
        vm.recordLogs();
        vm.prank(sk);
        game.reveal(p, mv, SALT);
        Vm.Log[] memory la = vm.getRecordedLogs();
        // timeline B: the key is expired (named), the player reveals later
        vm.revertToState(s);
        vm.roll(cb + 40);
        vm.setBlockhash(cb + 1, bh);
        vm.prank(sk);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.KeyExpired.selector));
        game.reveal(p, mv, SALT);
        vm.recordLogs();
        vm.prank(p);
        game.reveal(p, mv, SALT);
        Vm.Log[] memory lb = vm.getRecordedLogs();
        (bool okA, uint256 da) = _detail(la);
        (bool okB, uint256 db) = _detail(lb);
        assertTrue(okA && okB);
        assertEq(da, db, "T1d: same TurnDetail whether the key was live or expired");
        assertEq((da >> 10) & 3, shownView, "T1d: shown guard unchanged by the key");
        assertEq(_seedOf(la), _seedOf(lb), "T1d: seed unchanged by the key / the reveal block");
    }

    function test_T1d_keyExpiry_leavesShownAndSeedUnchanged_medium() public {
        _t1dRun(1);
    }

    function test_T1d_keyExpiry_leavesShownAndSeedUnchanged_hard() public {
        _t1dRun(2);
    }

    /// e: retries change nothing: a refused think (BadChipOutput) and a second think (AlreadyThought) leave the cache as a clean think would;
    /// refused reveals (TooEarly, BadReveal) leave the state alone and a later successful reveal gives the same result as an immediate one.
    function test_T1e_retry_think() public {
        address p = _newRun(edChips, 1);
        uint256 s = vm.snapshotState();
        // clean timeline
        _thinkAll(p);
        bytes32 clean = _cacheRaw(p);
        vm.revertToState(s);
        // retry timeline: guard 0 answers badly first (illegal top: R in the opening room), then legally
        multi.setByte(11, 1 | (2 << 2) | (1 << 4));
        vm.prank(p);
        vm.expectRevert(abi.encodeWithSelector(ChipCall.BadChipOutput.selector));
        brains.think(p, 0, ridOf(address(game), p), turnOf(address(game), p));
        multi.setByte(11, ANS0);
        _thinkAll(p);
        assertEq(_cacheRaw(p), clean, "T1e: a refused think left no trace");
        // a second think of the same guard is refused, named, and changes nothing
        vm.prank(p);
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.AlreadyThought.selector, uint8(1)));
        brains.think(p, 1, ridOf(address(game), p), turnOf(address(game), p));
        assertEq(_cacheRaw(p), clean);
    }

    function test_T1e_retry_reveal() public {
        address p = _newRun(edHouse, 1);
        _toTurn(p, 1, 9);
        uint8 mv = _firstLegal(p);
        uint256 cb = _commitAt(p, mv);
        uint256 s = vm.snapshotState();
        bytes32 bh = keccak256("bhF");
        // straight reveal
        vm.recordLogs();
        _revealBh(p, mv, cb, bh);
        Vm.Log[] memory l0 = vm.getRecordedLogs();
        bytes32 raw0 = _rawAll(p);
        // retried reveal: too early, wrong salt, then 30 blocks later
        vm.revertToState(s);
        vm.roll(cb + 1);
        vm.prank(p);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.TooEarly.selector));
        game.reveal(p, mv, SALT);
        vm.roll(cb + 2);
        vm.setBlockhash(cb + 1, bh);
        vm.prank(p);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.BadReveal.selector));
        game.reveal(p, mv, keccak256("other salt"));
        vm.roll(cb + 30);
        vm.recordLogs();
        vm.prank(p);
        game.reveal(p, mv, SALT);
        Vm.Log[] memory l1 = vm.getRecordedLogs();
        (bool o0, uint256 d0) = _detail(l0);
        (bool o1, uint256 d1) = _detail(l1);
        assertTrue(o0 && o1);
        assertEq(d1, d0, "T1e: same TurnDetail after refused reveals and a later reveal");
        assertEq(_seedOf(l1), _seedOf(l0), "T1e: same seed (blockhash(commitBlock + 1) is fixed)");
        assertEq(_rawAll(p), raw0, "T1e: same world, notebooks and prevSeed");
    }

    /// g: shown uniformity. Kernel level: many players, turn 0, no stun: the three guards are shown about equally often.
    function test_T1g_shownUniform_kernel_turn0_n3() public {
        uint256[3] memory cnt;
        for (uint256 i; i < 300; i++) {
            address p = _newRun(edHouse, 1);
            uint8 sh = engine.shownGuard(p);
            assertTrue(sh < 3, "a guard is shown");
            cnt[sh]++;
        }
        for (uint256 g; g < 3; g++) {
            assertGt(cnt[g], 60, "T1g: every guard is shown a fair share (n = 3)");
            assertLt(cnt[g], 140, "T1g: no guard is shown too often (n = 3)");
        }
        // Hard shows nothing, whatever the player
        for (uint256 i; i < 20; i++) {
            assertEq(engine.shownGuard(_newRun(edHouse, 2)), R.SHOWN_NONE);
        }
    }

    function test_T1g_shownUniform_library_n2_n1_andPrevSeedForm() public pure {
        // n = 2: each stun mask with one stunned guard; the shown guard is one of the two eligible, about half each
        for (uint8 stun = 1; stun < 8; stun <<= 1) {
            uint256[3] memory cnt;
            for (uint32 id = 1; id <= 400; id++) {
                uint8 sh = R.shownGuard(address(0xABC), id, 0, 0, stun, 1);
                assertTrue((stun >> sh) & 1 == 0, "never a stunned guard");
                cnt[sh]++;
            }
            for (uint8 g; g < 3; g++) {
                if ((stun >> g) & 1 == 1) {
                    assertEq(cnt[g], 0);
                } else {
                    assertGt(cnt[g], 150, "T1g: fair share (n = 2)");
                    assertLt(cnt[g], 250, "T1g: fair share (n = 2)");
                }
            }
        }
        // n = 1: the only eligible guard; n = 0: none
        assertEq(R.shownGuard(address(1), 1, 0, 0, 3, 1), 2);
        assertEq(R.shownGuard(address(1), 1, 0, 0, 5, 1), 1);
        assertEq(R.shownGuard(address(1), 1, 0, 0, 6, 1), 0);
        assertEq(R.shownGuard(address(1), 1, 0, 0, 7, 1), R.SHOWN_NONE);
        // turn > 0 form: uniform over previous seeds
        uint256[3] memory c3;
        for (uint256 i; i < 300; i++) {
            c3[R.shownGuard(address(0xABC), 5, 3, uint256(keccak256(abi.encode("ps", i))), 0, 1)]++;
        }
        for (uint8 g; g < 3; g++) {
            assertGt(c3[g], 60, "T1g: prevSeed form fair (n = 3)");
            assertLt(c3[g], 140, "T1g: prevSeed form fair (n = 3)");
        }
    }

    // ================================================================== T2: terminal paths never bump the epoch, never re-fade

    /// commit-window forfeit and (chips) retired abandon: notebooks / epoch / stamp untouched; the NEXT begin bumps by exactly one
    function _t2forfeit(uint8 pm) internal {
        address p = _newRun(edHouse, pm);
        _toTurn(p, 3, 200 + pm);
        bytes32 nb0 = _nbDigest(p);
        bytes32 view0 = _nbv(p, pm);
        uint32 e0 = _epoch(p, pm);
        assertEq(e0, pm == 0 ? 0 : 1, "epoch 1 after the first begin (Easy has none)");
        _forfeit(p);
        assertEq(game.getRun(p).status, R.CAUGHT, "forfeit ends CAUGHT");
        assertEq(_nbDigest(p), nb0, "T2 forfeit: every notebook word, epoch, stamp and prevSeed untouched");
        assertEq(_epoch(p, pm), e0, "T2 forfeit: epoch bumped ONLY at begin");
        assertEq(_nbv(p, pm), view0, "T2 forfeit: notebooks view unchanged");
        vm.prank(p);
        game.startRun(address(0), 0, edHouse, pm, prevRun(address(game)));
        assertEq(_epoch(p, pm), pm == 0 ? 0 : e0 + 1, "the next begin bumps by exactly one");
    }

    function test_T2_forfeit_easy() public {
        _t2forfeit(0);
    }

    function test_T2_forfeit_medium() public {
        _t2forfeit(1);
    }

    function test_T2_forfeit_hard() public {
        _t2forfeit(2);
    }

    function _upgradeBrainsTo(address proc2) internal {
        BrainsV2 v2 = new BrainsV2(proc2, address(beacon), SETTLE_RESERVE);
        game.setOpen(false);
        vm.roll(game.closedAt() + 401);
        brains.upgradeToAndCall(address(v2), "");
        game.setOpen(true);
    }

    function _t2retired(uint8 pm) internal {
        address p = _newRun(edChips, pm);
        _toTurnMaybeChips(p, 2, true);
        bytes32 nb0 = _nbDigest(p);
        bytes32 view0 = _nbv(p, pm);
        uint32 e0 = _epoch(p, pm);
        MultiCPUOther cpu2 = new MultiCPUOther();
        cpu2.add(11, ANS0, 186, 4149);
        cpu2.add(12, ANS1, 186, 4150);
        cpu2.add(13, ANS2, 186, 4151);
        _upgradeBrainsTo(address(cpu2));
        // the retired run leaves through abandonRetired (named errors for the refusals)
        vm.prank(address(0xBAD));
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.NotAuthorized.selector));
        game.abandonRetired(p, ridOf(address(game), p));
        vm.prank(p);
        game.abandonRetired(p, ridOf(address(game), p));
        assertEq(game.getRun(p).status, R.CAUGHT);
        assertEq(_nbDigest(p), nb0, "T2 retired abandon: notebooks / epoch / stamp / prevSeed untouched");
        assertEq(_epoch(p, pm), e0, "T2 retired abandon: no epoch bump");
        assertEq(_nbv(p, pm), view0, "T2 retired abandon: notebooks view unchanged");
    }

    function test_T2_retiredAbandon_easy() public {
        _t2retired(0);
    }

    function test_T2_retiredAbandon_medium() public {
        _t2retired(1);
    }

    function test_T2_retiredAbandon_hard() public {
        _t2retired(2);
    }

    /// a run that already learned in an earlier run (so the next start MISSES one epoch), then paused at the 3rd catch
    function _densePending(uint8 pm) internal returns (address p) {
        p = _newRun(edHouse, pm);
        _toTurn(p, 5, 300 + pm);
        _forfeit(p); // run 1 learned, ended
        vm.prank(p);
        game.startRun(address(0), 0, edHouse, pm, prevRun(address(game))); // run 2: missed = 1
        while (game.getRun(p).catches < 2) _step(p, true);
        while (game.getRun(p).room == 0) _step(p, false);
        (bool ok, uint8 mv, uint256 sk) = _findCatch(p, 400);
        require(ok, "no third catch");
        _doTurn(p, mv, sk);
        require(game.getRun(p).status == PENDING, "not pending");
    }

    function _t2accept(uint8 pm) internal {
        address p = _densePending(pm);
        uint32 e0 = _epoch(p, pm);
        uint32 st0 = _stamp(p, pm);
        bytes32 nb0 = _nbDigest(p);
        bytes32 view0 = _nbv(p, pm);
        if (pm != 0) {
            assertEq(e0, 2, "two runs of this mode started");
            assertEq(st0, 2, "the run stamped its set");
            assertTrue(_nbOr(p, pm) != 0, "dense notebooks (a re-fade would show)");
        }
        vm.prank(module);
        game.acceptRescue(p);
        assertEq(game.getRun(p).status, R.ACTIVE, "rescued: ACTIVE again");
        assertEq(_epoch(p, pm), e0, "T2 accept: epoch not bumped");
        assertEq(_stamp(p, pm), st0, "T2 accept: stamp not rewritten");
        assertEq(_nbDigest(p), nb0, "T2 accept: notebooks untouched");
        assertEq(_nbv(p, pm), view0, "T2 accept: the resumed run is NOT re-faded");
        // the resumed run plays on: still the same epoch, still no extra fade
        _step(p, false);
        assertEq(_epoch(p, pm), e0, "T2 accept: epoch unchanged by later turns");
        if (pm != 0) assertEq(_stamp(p, pm), e0, "stamp == epoch while the run plays");
    }

    function test_T2_rescueAccept_easy() public {
        _t2accept(0);
    }

    function test_T2_rescueAccept_medium() public {
        _t2accept(1);
    }

    function test_T2_rescueAccept_hard() public {
        _t2accept(2);
    }

    function _t2decline(uint8 pm) internal {
        address p = _densePending(pm);
        uint32 e0 = _epoch(p, pm);
        bytes32 nb0 = _nbDigest(p);
        bytes32 view0 = _nbv(p, pm);
        vm.prank(p);
        game.declineRescue(p, ridOf(address(game), p), untilOf(address(game), p));
        assertEq(game.getRun(p).status, R.CAUGHT);
        assertEq(_epoch(p, pm), e0, "T2 decline: no epoch bump");
        assertEq(_nbDigest(p), nb0, "T2 decline: notebooks untouched");
        assertEq(_nbv(p, pm), view0, "T2 decline: view unchanged");
        vm.prank(p);
        game.startRun(address(0), 0, edHouse, pm, prevRun(address(game)));
        assertEq(_epoch(p, pm), pm == 0 ? 0 : e0 + 1, "bumped only by the next begin");
    }

    function test_T2_rescueDecline_easy() public {
        _t2decline(0);
    }

    function test_T2_rescueDecline_medium() public {
        _t2decline(1);
    }

    function test_T2_rescueDecline_hard() public {
        _t2decline(2);
    }

    /// expiry: finalised by anyone's decline after the window, or by the player's next startRun; neither bumps by itself
    function _t2expiry(uint8 pm) internal {
        address p = _densePending(pm);
        address q = _densePending(pm == 0 ? 0 : pm); // a second paused player for the startRun path
        uint32 e0 = _epoch(p, pm);
        bytes32 nb0 = _nbDigest(p);
        uint32 eq0 = _epoch(q, pm);
        bytes32 nbq0 = _nbDigest(q);
        vm.roll(vm.getBlockNumber() + game.RESCUE_WINDOW() + 1);
        // (1) a stranger finalises after the window
        vm.prank(address(0xBAD));
        game.declineRescue(p, ridOf(address(game), p), untilOf(address(game), p));
        assertEq(game.getRun(p).status, R.CAUGHT);
        assertEq(_epoch(p, pm), e0, "T2 expiry (decline by anyone): no epoch bump");
        assertEq(_nbDigest(p), nb0, "T2 expiry: notebooks untouched");
        // (2) the player's startRun finalises and begins: the epoch moves by exactly one, from begin alone
        assertEq(game.getRun(q).status, PENDING);
        vm.prank(q);
        game.startRun(address(0), 0, edHouse, pm, prevRun(address(game)));
        assertEq(_nbDigest(q) == nbq0, pm == 0, "only begin touched the epoch record");
        assertEq(_epoch(q, pm), pm == 0 ? 0 : eq0 + 1, "T2 expiry (startRun): exactly one bump");
        // an accept after the window is refused, named
        vm.prank(module);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.NotPending.selector));
        game.acceptRescue(p);
    }

    function test_T2_rescueExpiry_easy() public {
        _t2expiry(0);
    }

    function test_T2_rescueExpiry_medium() public {
        _t2expiry(1);
    }

    function test_T2_rescueExpiry_hard() public {
        _t2expiry(2);
    }

    /// an accept after the window is refused with the named error (the run was finalised by expiry, not resumed)
    function test_T2_acceptAfterWindow_RescueExpired() public {
        address p = _densePending(1);
        vm.roll(game.pendingUntil(p) + 1);
        vm.prank(module);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.RescueExpired.selector));
        game.acceptRescue(p);
    }

    // ================================================================== T3: Medium -> Hard -> Medium (Codex r25 D2)

    function test_T3_mediumHardMedium_staleSeedIgnored_newSeedUsed() public {
        address p = _pl();
        // run 1 (Medium): one turn, prevSeed = seed of that turn. Pick the blockhash so that "stale seed" would show a DIFFERENT guard
        // than the turn-0 rule does in run 3, otherwise the test could not tell right from wrong.
        bytes32 bh1;
        uint256 stale;
        for (uint256 k; k < 64; k++) {
            bh1 = keccak256(abi.encode("bh-stale", k));
            stale = uint256(keccak256(abi.encode(bh1, p, uint32(1), uint8(0))));
            if (R.shownGuard(p, 3, 1, stale, 0, 1) != R.shownGuard(p, 3, 0, 0, 0, 1)) break;
        }
        assertTrue(R.shownGuard(p, 3, 1, stale, 0, 1) != R.shownGuard(p, 3, 0, 0, 0, 1), "discriminating stale seed found");
        _startPM(p, edHouse, 1); // run 1
        _turn(p, _firstLegal(p), bh1);
        assertEq(_prevSeed(p), stale, "run 1 stored its seed");
        _forfeit(p);
        vm.prank(p);
        game.startRun(address(0), 0, edHouse, 2, prevRun(address(game))); // run 2 (Hard)
        _turn(p, _firstLegal(p), keccak256("hard-turn"));
        assertEq(_prevSeed(p), stale, "Hard neither reads nor writes prevSeed");
        assertEq(engine.shownGuard(p), R.SHOWN_NONE, "Hard shows nothing");
        _forfeit(p);
        vm.prank(p);
        game.startRun(address(0), 0, edHouse, 1, prevRun(address(game))); // run 3 (Medium)
        assertEq(game.getRun(p).runId, 3);
        assertEq(_prevSeed(p), stale, "the stale seed is still in storage");
        // turn 0 ignores it: H(player, runId, "show0")
        uint8 expect0 = R.shownGuard(p, 3, 0, 0, 0, 1);
        assertEq(engine.shownGuard(p), expect0, "T3: new Medium turn 0 uses H(player, runId, show0)");
        assertTrue(engine.shownGuard(p) != R.shownGuard(p, 3, 1, stale, 0, 1), "T3: ... and not the stale prevSeed");
        // pick the turn-0 blockhash so that run 3's own seed shows a different guard at turn 1 than the stale one would
        uint8 mv = _firstLegal(p);
        uint256 cb = _commitAt(p, mv);
        bytes32 bh3;
        uint256 seed3;
        for (uint256 k; k < 64; k++) {
            bh3 = keccak256(abi.encode("bh-new", k));
            seed3 = uint256(keccak256(abi.encode(bh3, p, uint32(3), uint8(0))));
            if (R.shownGuard(p, 3, 1, seed3, 0, 1) != R.shownGuard(p, 3, 1, stale, 0, 1)) break;
        }
        vm.recordLogs();
        _revealBh(p, mv, cb, bh3);
        (bool ok, uint256 d) = _detail(vm.getRecordedLogs());
        assertTrue(ok);
        assertEq((d >> 10) & 3, expect0, "T3: the turn-0 event shows the show0 guard");
        assertEq(_prevSeed(p), seed3, "T3: the new run's seed replaced the stale one");
        if (game.getRun(p).status == R.ACTIVE) {
            IRescueRun.Run memory r = game.getRun(p);
            uint8 want = R.shownGuard(p, 3, 1, seed3, r.stun, 1);
            assertEq(engine.shownGuard(p), want, "T3: turn 1 uses the NEW run's seed");
            if (r.stun == 0) assertTrue(want != R.shownGuard(p, 3, 1, stale, 0, 1), "T3: and that differs from the stale one (discriminates)");
        }
    }

    // ------------------------------------------------------------------ T3b: a failing learn rolls back prevSeed AND TurnDetail (and everything else)

    bytes32 internal constant PERSONAL = keccak256("BrainM3L.personal.v1");

    function _persDigest(address p) internal view returns (bytes32 h) {
        uint256[8] memory w;
        for (uint256 i; i < 8; i++) w[i] = brains.personalWord(p, PERSONAL, i);
        return keccak256(abi.encode(w));
    }

    function _t3fail(uint8 pm) internal {
        address p = _newRun(edChips, pm);
        _toTurnMaybeChips(p, 2, true);
        _thinkAll(p);
        uint8 mv = _firstLegal(p);
        uint256 cb = _commitAt(p, mv);
        vm.roll(cb + 2);
        vm.setBlockhash(cb + 1, keccak256("bhG"));
        bytes32 rawBefore = _rawAll(p);
        bytes32 cacheBefore = _cacheRaw(p);
        bytes32 persBefore = _persDigest(p);
        uint256 ps0 = _prevSeed(p);
        if (pm == 1) assertTrue(ps0 != 0, "Medium stored a seed in turn 0 / 1");
        bytes memory code = address(encM3L).code;
        // the guard encoder's code changes: Brains.learn (called by the Engine at the END of step) reverts PinMismatch
        vm.etch(address(encM3L), hex"60006000fd");
        vm.recordLogs();
        vm.prank(p);
        (bool called, bytes memory ret) = address(game).call(abi.encodeCall(OutguardKernel.reveal, (p, mv, SALT)));
        assertFalse(called, "the reveal reverts");
        assertEq(bytes4(ret), ChipCall.PinMismatch.selector, "named error: ChipCall.PinMismatch");
        // NOTE: forge's log recorder keeps the logs of a REVERTED frame, so "no event" cannot be read from it; the event is emitted inside the same
        // frame as the failing learn, so the EVM drops it with everything else. What is checked here is the state, and below that the retry emits ONCE.
        vm.getRecordedLogs();
        assertEq(_rawAll(p), rawBefore, "T3: world, revision, notebooks, epoch, prevSeed rolled back");
        assertEq(_prevSeed(p), ps0, "T3: prevSeed rolled back");
        assertEq(_cacheRaw(p), cacheBefore, "T3: forecast cache not spent");
        assertEq(_persDigest(p), persBefore, "T3: personal notebooks untouched");
        assertTrue(game.getRun(p).committed, "T3: the commit is still waiting");
        // restore the encoder: the very same reveal now succeeds, once
        vm.etch(address(encM3L), code);
        vm.recordLogs();
        vm.prank(p);
        game.reveal(p, mv, SALT);
        Vm.Log[] memory lr = vm.getRecordedLogs();
        (bool ok2,) = _detail(lr);
        assertTrue(ok2, "TurnDetail after the retry");
        uint256 nDetail;
        for (uint256 i; i < lr.length; i++) {
            if (lr[i].topics[0] == TD) nDetail++;
        }
        assertEq(nDetail, 1, "exactly one TurnDetail (the failed attempt left none on chain)");
        assertTrue(_prevSeed(p) != ps0 || pm == 2, "the retry stored the new seed (Medium)");
    }

    function test_T3_learnFailure_rollsBackPrevSeedAndDetail_medium() public {
        _t3fail(1);
    }

    function test_T3_learnFailure_rollsBackPrevSeedAndDetail_hard() public {
        _t3fail(2);
    }

    // ================================================================== T5: epoch overflow (uint32 at max): checked increment, panic 0x11, atomic rollback

    function _t5(uint8 pm) internal {
        address p = _newRun(0, 0); // an Easy run on edition 0, so the player has a world, a Kernel record and a revision
        _toTurn(p, 2, 1);
        _forfeit(p);
        bytes32 runDigest = keccak256(abi.encode(game.getRun(p), game.runEdition(p)));
        // epoch of mode pm sits at the maximum (vm.store: 2^32 - 1 starts of this mode)
        vm.store(address(engine), bytes32(_recSlot(p, pm) + 1), bytes32(uint256(type(uint32).max) << 192));
        assertEq(_epoch(p, pm), type(uint32).max);
        bytes32 raw = _rawAll(p);
        vm.prank(p);
        vm.expectRevert(abi.encodeWithSignature("Panic(uint256)", 0x11));
        game.startRun(address(0), 0, edHouse, pm, prevRun(address(game)));
        assertEq(_rawAll(p), raw, "T5: World / revision / record rolled back by the panic");
        assertEq(_epoch(p, pm), type(uint32).max, "T5: epoch did not wrap");
        assertEq(_recW(p, pm) >> 224, 0, "T5: no carry into bit 224");
        assertEq(keccak256(abi.encode(game.getRun(p), game.runEdition(p))), runDigest, "T5: Kernel run record rolled back");
        // the other modes are unaffected, and the failed start consumed no run id
        uint8 other = pm == 1 ? 2 : 1;
        vm.prank(p);
        game.startRun(address(0), 0, edHouse, other, prevRun(address(game)));
        assertEq(game.getRun(p).runId, 2, "T5: run id 2 (the panic start used none)");
        assertEq(_epoch(p, other), 1);
        _forfeit(p);
        // one below the maximum still starts, landing exactly on it; the next start panics again
        vm.store(address(engine), bytes32(_recSlot(p, pm) + 1), bytes32(uint256(type(uint32).max - 1) << 192));
        vm.prank(p);
        game.startRun(address(0), 0, edHouse, pm, prevRun(address(game)));
        assertEq(_epoch(p, pm), type(uint32).max, "T5: max - 1 -> max");
        _forfeit(p);
        vm.prank(p);
        vm.expectRevert(abi.encodeWithSignature("Panic(uint256)", 0x11));
        game.startRun(address(0), 0, edHouse, pm, prevRun(address(game)));
    }

    function test_T5_epochOverflow_medium() public {
        _t5(1);
    }

    function test_T5_epochOverflow_hard() public {
        _t5(2);
    }
}

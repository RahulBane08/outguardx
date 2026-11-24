// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {console} from "forge-std/console.sol";
import {VectorBase} from "./VectorBase.sol";
import {ChipsBase} from "./ChipsBase.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";
import {OutguardEngine} from "../src/OutguardEngine.sol";
import {IRescueRun} from "../src/IOutguardRescue.sol";
import {EncoderM3L} from "../src/EncoderM3L.sol";
import {MockCPU} from "./mocks/MockCPU.sol";
import {MockBeacon} from "./mocks/MockBeacon.sol";
import {ridOf, turnOf, prevRun} from "./RunIdOf.sol";

/// The Engine implementation behind the proxy in this suite: production code with TWO test-only deviations.
/// (1) the turn seed is injected (`forcedSeed`) instead of the blockhash-derived one (that derivation has its own
/// tests); the emitted TurnResolved.seed is checked against the derived seed, the outcome is resolved with the vector
/// seed, so this suite does not show the emitted seed reproduces the tested outcome (checked separately).
/// (2) setters (no auth) that build the constructed vector rows. It also records the ev[55] the rules library computes
/// for the same inputs. Everything else (Kernel, Brains, EncoderM3L, learn path) is the real production code.
contract ChipsDiffEngine is OutguardEngine {
    uint256 public forcedSeed;
    uint256 public seedIn; // the seed reveal derived from blockhash (NOT used for resolving; forcedSeed is)
    uint256[55] public lastEv;

    function setForcedSeed(uint256 s) external {
        forcedSeed = s;
    }

    function step(address player, uint8 move, uint256 seed, Forecasts calldata f)
        public
        override
        onlyKernel
        returns (Outcome memory)
    {
        seedIn = seed;
        Snapshot memory sn = this.snapshot(player);
        uint256[3] memory nbCopy = [sn.nb[0], sn.nb[1], sn.nb[2]]; // the library learns IN PLACE
        (,, uint256[55] memory ev) = R.resolveWithChips(sn.s, nbCopy, move, forcedSeed, f.top, f.second, f.conf);
        lastEv = ev;
        return super.step(player, move, forcedSeed, f);
    }

    function getLastEv() external view returns (uint256[55] memory) {
        return lastEv;
    }

    function setRunState(address player, R.State memory s) external {
        World storage r = _L().world[player];
        r.room = s.room;
        r.hist = s.hist;
        r.turn = s.turn;
        r.catches = s.catches;
        r.alert = s.alert;
        r.lock = s.lock;
        r.stun = s.stun1 | (s.stun2 << 1) | (s.stun3 << 2);
        r.pos1 = s.pos1;
        r.pos2 = s.pos2;
        r.pos3 = s.pos3;
        r.w1 = s.w1;
        r.w3 = s.w3;
        r.status = s.status;
        r.opening = s.opening;
        r.last4Len = s.last4Len;
        r.last4 = s.l0 | (s.l1 << 2) | (s.l2 << 4) | (s.l3 << 6);
    }

    function setNotebooks(address player, uint256[3] memory nb) external {
        _L().nbG2[player] = nb[1];
        _L().nbG1G3[player] = nb[0] | (nb[2] << 128);
    }
}

/// Base of the two differential suites: the REAL stack (Kernel + Engine + Brains proxies, EncoderM3L x3, chip answers from the vectors)
/// against rules3.json exported from the Python reference. Every think/commit/reveal/forfeit goes through the Kernel
/// and Brains public API; the Engine's learn call into the Brains is the production path.
abstract contract ChipsDiffBase is VectorBase, ChipsBase {
    uint256 constant REAL_ID = 5;
    uint256 constant N_CAREERS = 18;
    /// Brains layout base slot (ERC-7201 "outguardx.brains.v1"); fields: kernel 0, engine 1, sets 2, personal 3, cache 4
    uint256 constant BRAINS_BASE = 0x8fc1a321c736a2479f9e22119f93443037c2febd355ce4393e86d5b4939d2400;
    /// Kernel layout base slot; fields: engine+open+closedAt 0, rescueModule 1, runs 2
    uint256 constant KERNEL_BASE = 0xc5285411a2d1a837c110a4d857f831cc12c5a960e6c9522d226ec155a9d38700;

    bytes32 constant T_THOUGHT = keccak256("Thought(address,uint32,uint8,uint8,uint8,uint8,uint8)");
    bytes32 constant T_RESOLVED = keccak256("TurnResolved(address,uint32,uint8,uint8,uint8,uint8,uint8,uint8,uint256)");
    bytes32 constant T_FORFEIT = keccak256("Forfeited(address,uint32,uint8)");

    MockCPU cpu;
    MockBeacon beacon;
    EncoderM3L enc;
    ChipsDiffEngine dEngine;
    uint16 chipsEdition;
    bytes32 layout;

    uint256 total; // rows checked by the running test
    uint32 expRunId; // runId the row's events must carry (career: run + 1; constructed: 1)
    int256[N_CAREERS] curRun; // run index each career is in (-2 = not started)

    function _newEngineImpl() internal override returns (address) {
        return address(new ChipsDiffEngine());
    }

    /// the vector file this suite replays
    function _vectorPath() internal view virtual returns (string memory);

    function setUp() public {
        vm.roll(1000);
        json = vm.readFile(_vectorPath());
        vm.etch(IMPL, hex"6000");
        beacon = new MockBeacon(IMPL);
        enc = new EncoderM3L();
        layout = enc.layoutId();
        cpu = new MockCPU(REAL_ID);
        // chip table: every guard's (chip_in -> chip_out) of every resolve row (forfeit rows have none)
        uint256[] memory outsAll = abi.decode(vm.parseJson(json, ".vectors[*].chip_out[0]"), (uint256[]));
        for (uint256 g; g < 3; g++) {
            string memory gs = vm.toString(g);
            bytes[] memory ins =
                abi.decode(vm.parseJson(json, string.concat(".vectors[*].chip_in[", gs, "]")), (bytes[]));
            uint256[] memory outs =
                abi.decode(vm.parseJson(json, string.concat(".vectors[*].chip_out[", gs, "]")), (uint256[]));
            require(ins.length == outs.length && ins.length == outsAll.length, "chip table len");
            cpu.load(ins, outs);
        }
        _deployStack(address(this));
        dEngine = ChipsDiffEngine(address(engine));
        _deployBrains(address(cpu), address(beacon));
        uint16 setId = _addSet([REAL_ID, REAL_ID, REAL_ID], [address(enc), address(enc), address(enc)], EVAL_GAS);
        chipsEdition = _addChipsEdition(setId);
        for (uint256 c; c < N_CAREERS; c++) {
            curRun[c] = -2;
        }
    }

    // ---------------------------------------------------------------- helpers

    function _tag(uint256 id) internal pure returns (string memory) {
        return string.concat("row ", vm.toString(id));
    }

    function _runState(address p) internal view returns (uint256[21] memory) {
        return _flat(engine.snapshot(p).s);
    }

    function _pword(address p, uint8 g, uint256 idx) internal view returns (uint256) {
        return brains.personalWord(p, layout, idx);
    }

    /// contract state / notebooks / personal x3 of `p` against the vector's `suffix` fields ("" before, "_after")
    function _assertWorld(uint256 i, uint256 id, address p, bool after_) internal view {
        string memory tag = string.concat(_tag(id), after_ ? " AFTER " : " BEFORE ");
        uint256[21] memory got = _runState(p);
        uint256[] memory want = vm.parseJsonUintArray(json, _k(i, after_ ? "state_after" : "state_before"));
        string[21] memory sf = _stateFields();
        for (uint256 k; k < 21; k++) {
            assertEq(got[k], want[k], string.concat(tag, "state.", sf[k]));
        }
        (uint256 n0, uint256 n1, uint256 n2) = game.getNotebooks(p);
        uint256[] memory wnb = vm.parseJsonUintArray(json, _k(i, after_ ? "notebooks_after" : "notebooks"));
        assertEq(n0, wnb[0], string.concat(tag, "notebooks.G1"));
        assertEq(n1, wnb[1], string.concat(tag, "notebooks.G2"));
        assertEq(n2, wnb[2], string.concat(tag, "notebooks.G3"));
        uint256[] memory wp = vm.parseJsonUintArray(json, _k(i, after_ ? "personal_after" : "personal"));
        require(wp.length == 21, "personal len");
        for (uint8 g; g < 3; g++) {
            for (uint256 k; k < 7; k++) {
                assertEq(
                    _pword(p, g, k),
                    wp[uint256(g) * 7 + k],
                    string.concat(tag, "personal guard ", vm.toString(g), " word ", vm.toString(k))
                );
            }
        }
    }

    /// the call emitted exactly one log, it is event `t` from `emitter`, indexed player `p`; returns its data
    function _one(Vm.Log[] memory logs, bytes32 t, address emitter, address p, string memory tag)
        internal
        pure
        returns (bytes memory)
    {
        assertEq(logs.length, 1, string.concat(tag, " log count"));
        assertEq(logs[0].topics[0], t, string.concat(tag, " event signature"));
        assertEq(logs[0].emitter, emitter, string.concat(tag, " emitter"));
        assertEq(logs[0].topics.length, 2, string.concat(tag, " topic count"));
        assertEq(logs[0].topics[1], bytes32(uint256(uint160(p))), string.concat(tag, " indexed player"));
        return logs[0].data;
    }

    function _thinkRow(uint256 i, uint256 id, address p) internal {
        uint256[] memory outs = vm.parseJsonUintArray(json, _k(i, "chip_out"));
        string memory tag = _tag(id);
        for (uint8 g; g < 3; g++) {
            vm.getRecordedLogs();
            vm.prank(p);
            try brains.think(p, g, ridOf(address(game), p), turnOf(address(game), p)) {}
            catch (bytes memory e) {
                revert(
                    string.concat(
                        tag,
                        " guard ",
                        vm.toString(g),
                        ": think reverted (chip input not in vector table? encoder mismatch) ",
                        vm.toString(e)
                    )
                );
            }
            string memory gt = string.concat(tag, " guard ", vm.toString(g), " Thought.");
            (uint32 rid, uint8 turn, uint8 lg, uint8 top, uint8 second, uint8 conf) = abi.decode(
                _one(vm.getRecordedLogs(), T_THOUGHT, address(brains), p, gt), (uint32, uint8, uint8, uint8, uint8, uint8)
            );
            uint256 o = outs[g];
            assertEq(rid, expRunId, string.concat(gt, "runId"));
            assertEq(turn, vm.parseJsonUintArray(json, _k(i, "state_before"))[2], string.concat(gt, "turn"));
            assertEq(lg, g, string.concat(gt, "guard"));
            assertEq(top, o & 3, string.concat(gt, "top"));
            assertEq(second, (o >> 2) & 3, string.concat(gt, "second"));
            assertEq(conf, o >> 4, string.concat(gt, "conf"));
        }
    }

    function _resolveRow(uint256 i, uint256 id, address p) internal {
        string memory tag = _tag(id);
        _thinkRow(i, id, p);
        uint8 move = u8(vm.parseJsonUint(json, _k(i, "move")));
        _commit(p, move);
        vm.roll(vm.getBlockNumber() + 2);
        uint256 seed = uint256(vm.parseJsonBytes32(json, _k(i, "seed")));
        dEngine.setForcedSeed(seed);
        IRescueRun.Run memory r = game.getRun(p);
        bytes32 derived = keccak256(abi.encode(blockhash(uint256(r.commitBlock) + 1), p, r.runId, r.turn));
        vm.getRecordedLogs();
        vm.prank(p);
        game.reveal(p, move, SALT);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        _assertWorld(i, id, p, true);

        uint256[55] memory ev = dEngine.getLastEv();
        uint256[] memory wev = vm.parseJsonUintArray(json, _k(i, "events"));
        require(wev.length == 55, "ev len");
        for (uint256 k; k < 55; k++) {
            assertEq(ev[k], wev[k], string.concat(tag, " events.", _evName(k)));
        }
        assertEq(dEngine.seedIn(), uint256(derived), string.concat(tag, " seed derived by reveal"));

        _checkResolved(i, id, p, move, derived, logs);
    }

    /// the turn of row `i`'s state_before
    function _turnBefore(uint256 i) internal view returns (uint256) {
        return vm.parseJsonUintArray(json, _k(i, "state_before"))[2];
    }

    function _checkResolved(uint256 i, uint256 id, address p, uint8 move, bytes32 derived, Vm.Log[] memory logs)
        internal
        view
    {
        string memory et = string.concat(_tag(id), " TurnResolved.");
        bytes memory d = _one(logs, T_RESOLVED, address(game), p, et);
        _checkResolvedHead(i, move, d, et);
        _checkResolvedTail(i, derived, d, et);
    }

    function _checkResolvedHead(uint256 i, uint8 move, bytes memory d, string memory et) internal view {
        uint256[] memory sa = vm.parseJsonUintArray(json, _k(i, "state_after"));
        (uint32 rid, uint8 turn, uint8 mv, uint8 status, uint8 room,,,) =
            abi.decode(d, (uint32, uint8, uint8, uint8, uint8, uint8, uint8, uint256));
        assertEq(rid, expRunId, string.concat(et, "runId"));
        assertEq(uint256(turn), _turnBefore(i), string.concat(et, "turn"));
        assertEq(mv, move, string.concat(et, "move"));
        assertEq(uint256(status), sa[14], string.concat(et, "status"));
        assertEq(uint256(room), sa[0], string.concat(et, "room"));
    }

    function _checkResolvedTail(uint256 i, bytes32 derived, bytes memory d, string memory et) internal view {
        uint256[] memory sa = vm.parseJsonUintArray(json, _k(i, "state_after"));
        (,,,,, uint8 catches, uint8 alert, uint256 evSeed) =
            abi.decode(d, (uint32, uint8, uint8, uint8, uint8, uint8, uint8, uint256));
        assertEq(uint256(catches), sa[3], string.concat(et, "catches"));
        assertEq(uint256(alert), sa[4], string.concat(et, "alert"));
        assertEq(evSeed, uint256(derived), string.concat(et, "seed"));
    }

    function _forfeitRow(uint256 i, uint256 id, address p) internal {
        string memory tag = _tag(id);
        _commit(p, 0);
        IRescueRun.Run memory r = game.getRun(p);
        vm.roll(uint256(r.commitBlock) + game.WINDOW() + 1);
        vm.getRecordedLogs();
        game.forfeit(p, ridOf(address(game), p));
        string memory ft = string.concat(tag, " Forfeited.");
        (uint32 rid, uint8 turn) =
            abi.decode(_one(vm.getRecordedLogs(), T_FORFEIT, address(game), p, ft), (uint32, uint8));
        assertEq(rid, expRunId, string.concat(ft, "runId"));
        assertEq(turn, vm.parseJsonUintArray(json, _k(i, "state_before"))[2], string.concat(ft, "turn"));
        _assertWorld(i, id, p, true);
    }

    function _isCareerIn(int256 career, uint256 lo, uint256 hi) internal pure returns (bool) {
        return career >= 0 && uint256(career) >= lo && uint256(career) < hi;
    }

    /// play every career in [lo, hi) continuously through the real flow
    function _careers(uint256 lo, uint256 hi) internal {
        int256[] memory careers = abi.decode(vm.parseJson(json, ".vectors[*].career"), (int256[]));
        for (uint256 i; i < careers.length; i++) {
            if (!_isCareerIn(careers[i], lo, hi)) continue;
            uint256 c = uint256(careers[i]);
            uint256 id = vm.parseJsonUint(json, _k(i, "id"));
            assertEq(id, i, "id is index");
            address p = address(uint160(0xC000 + c));
            int256 run = int256(vm.parseJsonInt(json, _k(i, "run")));
            if (run != curRun[c]) {
                _startOn(p, chipsEdition);
                curRun[c] = run;
            }
            expRunId = uint32(uint256(run) + 1);
            _assertWorld(i, id, p, false);
            string memory kind = vm.parseJsonString(json, _k(i, "kind"));
            if (keccak256(bytes(kind)) == keccak256("forfeit")) _forfeitRow(i, id, p);
            else _resolveRow(i, id, p);
            total++;
        }
    }

    /// the Kernel mirrors the Engine's turn in its own run record (low byte of runs[p]); set it for constructed rows
    function _setKernelTurn(address p, uint8 turn) internal {
        bytes32 slot = keccak256(abi.encode(p, KERNEL_BASE + 2));
        uint256 w = uint256(vm.load(address(game), slot));
        vm.store(address(game), slot, bytes32((w & ~uint256(0xff)) | turn));
        assertEq(game.getRun(p).turn, turn, "kernel turn set");
    }

    /// E1 (shared personal notebook, one triple per player for all three guards, as the sim's brain_m3l / brain_p4 keep it):
    /// the 60 CONSTRUCTED rows were made with a DIFFERENT personal notebook per guard ("personal[g] from 3 different career
    /// snapshots"), a state the shared storage cannot hold, so they cannot be replayed through the Brains (guards 1 and 2
    /// would be fed guard 0's notebook and their chip inputs would differ from the table). They are accounted for here, the
    /// reason is CHECKED (every one has unequal per-guard personal words), and their rules-level resolution stays covered
    /// by OutguardRulesChips.t.sol (rules3.json events from the vector chip outputs). Career rows: the three copies are equal.
    function _constructedSkipped() internal {
        int256[] memory careers = abi.decode(vm.parseJson(json, ".vectors[*].career"), (int256[]));
        for (uint256 i; i < careers.length; i++) {
            if (careers[i] >= 0) continue;
            uint256[] memory wp = vm.parseJsonUintArray(json, _k(i, "personal"));
            require(wp.length == 21, "personal len");
            bool same = true;
            for (uint256 k; k < 7; k++) {
                if (wp[k] != wp[7 + k] || wp[k] != wp[14 + k]) same = false;
            }
            assertFalse(same, string.concat(_tag(i), " constructed row has equal per-guard personal: it could be replayed"));
            total++;
        }
    }

    function _rowsIn(uint256 lo, uint256 hi, bool constructed_) internal view returns (uint256 n) {
        int256[] memory careers = abi.decode(vm.parseJson(json, ".vectors[*].career"), (int256[]));
        for (uint256 i; i < careers.length; i++) {
            if (constructed_ ? careers[i] < 0 : _isCareerIn(careers[i], lo, hi)) n++;
        }
    }

    function _pslot(address p, uint256 idx) internal view returns (bytes32) {
        bytes32 s1 = keccak256(abi.encode(p, BRAINS_BASE + 3));
        bytes32 s2 = keccak256(abi.encode(layout, s1));
        return keccak256(abi.encode(idx, s2));
    }
}

/// The ORIGINAL rules3.json (60 constructed rows with unequal per-guard personal notebooks are skipped, count checked).
contract OutguardChipsDiffTest is ChipsDiffBase {
    function _vectorPath() internal view override returns (string memory) {
        return vm.envOr("RULES3_PATH", string("test/vectors/rules3.json"));
    }


    function test_chipsDiff_careers_00_05() public {
        _careers(0, 6);
        assertEq(total, _rowsIn(0, 6, false), "careers 0..5 rows");
        assertGt(total, 0, "rows");
        console.log("checked rows (careers 0-5):", total);
    }

    function test_chipsDiff_careers_06_11() public {
        _careers(6, 12);
        assertEq(total, _rowsIn(6, 12, false), "careers 6..11 rows");
        assertGt(total, 0, "rows");
        console.log("checked rows (careers 6-11):", total);
    }

    function test_chipsDiff_careers_12_17() public {
        _careers(12, 18);
        assertEq(total, _rowsIn(12, 18, false), "careers 12..17 rows");
        assertGt(total, 0, "rows");
        console.log("checked rows (careers 12-17):", total);
    }

    function test_chipsDiff_constructed_skippedPerGuardPersonal() public {
        _constructedSkipped();
        assertEq(total, _rowsIn(0, 0, true), "constructed rows");
        assertEq(total, 60, "60 constructed rows, all with per-guard personal that differ");
        console.log("constructed rows skipped (per-guard personal cannot be held by the shared notebook):", total);
    }

    /// every guard's chip_in of every row answers its own chip_out: no conflicting duplicate input in the table
    function test_chipsDiff_chipTableConsistent() public view {
        uint256 n;
        for (uint256 g; g < 3; g++) {
            string memory gs = vm.toString(g);
            bytes[] memory ins =
                abi.decode(vm.parseJson(json, string.concat(".vectors[*].chip_in[", gs, "]")), (bytes[]));
            uint256[] memory outs =
                abi.decode(vm.parseJson(json, string.concat(".vectors[*].chip_out[", gs, "]")), (uint256[]));
            for (uint256 k; k < ins.length; k++) {
                (bool known, uint8 out) = cpu.answerOf(ins[k]);
                string memory t = string.concat("chip table guard ", gs, " entry ", vm.toString(k));
                assertTrue(known, string.concat(t, " unknown"));
                assertEq(out, outs[k], string.concat(t, " conflicting answer"));
                n++;
            }
        }
        assertEq(n, 3 * 810, "chip table entries (810 resolve rows x 3 guards)");
    }

    /// an input the vectors never produced is refused, so a wrongly built encoder input cannot get an answer
    function test_chipsDiff_unknownInputReverts() public {
        bytes[] memory ins = abi.decode(vm.parseJson(json, ".vectors[*].chip_in[0]"), (bytes[]));
        bytes memory bad = ins[0];
        bad[0] = bad[0] ^ 0x01; // feature 0 (a real input bit, not padding)
        (bool known,) = cpu.answerOf(bad);
        assertFalse(known, "mutated input must not be in the table");
        vm.expectRevert(bytes("mock: unknown input"));
        cpu.eval(REAL_ID, bad);
    }

    function test_chipsDiff_rangesCoverAllRows() public {
        uint256 n = abi.decode(vm.parseJson(json, ".vectors[*].id"), (uint256[])).length;
        assertEq(n, 816, "vectors length");
        uint256 sum = _rowsIn(0, 6, false) + _rowsIn(6, 12, false) + _rowsIn(12, 18, false) + _rowsIn(0, 0, true);
        assertEq(sum, n, "ranges cover all rows exactly once");
        int256[] memory careers = abi.decode(vm.parseJson(json, ".vectors[*].career"), (int256[]));
        for (uint256 i; i < careers.length; i++) {
            assertTrue(careers[i] < int256(N_CAREERS), "career index within ranges");
        }
        console.log("rows covered:", sum);
    }
}

/// J3 (Codex round 6): the 60 constructed rows rebuilt with ONE shared personal notebook (sim/export_rules3_shared.py), every
/// expected result recomputed by the simulator. Each row is played through Kernel -> Engine -> Brains (think x3, commit, reveal,
/// learn) from a constructed world + shared notebook, and every state / notebook / personal word / event is compared.
contract OutguardChipsDiffSharedTest is ChipsDiffBase {
    function _vectorPath() internal view override returns (string memory) {
        return vm.envOr("RULES3_SHARED_PATH", string("test/vectors/rules3_shared.json"));
    }

    /// build row `i`'s world on a fresh player: constructed state, notebooks, the ONE shared personal triple
    function _loadRow(uint256 i, uint256 id, address p) internal {
        uint256[] memory sb = vm.parseJsonUintArray(json, _k(i, "state_before"));
        dEngine.setRunState(p, _state(sb));
        _setKernelTurn(p, u8(sb[2]));
        dEngine.setNotebooks(p, _nb(vm.parseJsonUintArray(json, _k(i, "notebooks"))));
        uint256[] memory wp = vm.parseJsonUintArray(json, _k(i, "personal"));
        require(wp.length == 21, "personal len");
        for (uint256 k; k < 7; k++) {
            // the property that makes the row replayable: all three guards hold the same words
            assertEq(wp[7 + k], wp[k], string.concat(_tag(id), " guard 1 personal != guard 0"));
            assertEq(wp[14 + k], wp[k], string.concat(_tag(id), " guard 2 personal != guard 0"));
            vm.store(address(brains), _pslot(p, k), bytes32(wp[k]));
        }
    }

    function _constructedShared() internal {
        uint256 n = abi.decode(vm.parseJson(json, ".vectors[*].id"), (uint256[])).length;
        for (uint256 i; i < n; i++) {
            uint256 id = vm.parseJsonUint(json, _k(i, "id"));
            assertEq(id, i, "id is index");
            assertEq(vm.parseJsonInt(json, _k(i, "career")), -1, "constructed row");
            assertEq(vm.parseJsonString(json, _k(i, "kind")), "resolve", "resolve row");
            address p = address(uint160(0xD000 + id));
            _startOn(p, chipsEdition);
            expRunId = 1;
            _loadRow(i, id, p);
            _assertWorld(i, id, p, false);
            _resolveRow(i, id, p);
            total++;
        }
    }

    function test_chipsDiffShared_constructedRowsReplay() public {
        _constructedShared();
        assertEq(total, 60, "60 constructed rows replayed (checked count)");
        console.log("shared-notebook constructed rows replayed through Kernel/Engine/Brains:", total);
    }

    /// the chip table of the shared file is consistent: every row's input answers its own output
    function test_chipsDiffShared_chipTableConsistent() public view {
        uint256 n;
        for (uint256 g; g < 3; g++) {
            string memory gs = vm.toString(g);
            bytes[] memory ins =
                abi.decode(vm.parseJson(json, string.concat(".vectors[*].chip_in[", gs, "]")), (bytes[]));
            uint256[] memory outs =
                abi.decode(vm.parseJson(json, string.concat(".vectors[*].chip_out[", gs, "]")), (uint256[]));
            for (uint256 k; k < ins.length; k++) {
                (bool known, uint8 out) = cpu.answerOf(ins[k]);
                assertTrue(known, "shared chip table entry unknown");
                assertEq(out, outs[k], "shared chip table conflicting answer");
                n++;
            }
        }
        assertEq(n, 3 * 60, "shared chip table entries (60 rows x 3 guards)");
    }
}

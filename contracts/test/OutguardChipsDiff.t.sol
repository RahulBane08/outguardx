// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {console} from "forge-std/console.sol";
import {VectorBase} from "./VectorBase.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";
import {OutguardX} from "../src/OutguardX.sol";
import {OutguardChips} from "../src/OutguardChips.sol";
import {GuardBrains} from "../src/GuardBrains.sol";
import {EncoderM3L} from "../src/EncoderM3L.sol";
import {MockCPU} from "./mocks/MockCPU.sol";
import {MockBeacon} from "./mocks/MockBeacon.sol";

/// OutguardChips with ONE deviation from production: the turn seed is injected (`forcedSeed`) instead of being
/// derived from blockhash (that derivation has its own tests). Limitation, by design: the outcome is resolved with the
/// vector seed, while the emitted TurnResolved.seed is checked against the blockhash-derived seed; this suite does
/// not show that the emitted seed reproduces the tested outcome (the two paths are checked separately).
/// Chip answers come from MockCPU's exact-input table (chip_in -> chip_out); chip computation itself was proven
/// equal to the real TapeOut processor on the X Layer fork (sim/check_fork_chips.py, P2). It also records the ev[55] the library computes
/// from the cached forecasts, and checks that the production _resolveTurn agrees with the library call.
/// The setters exist ONLY to build the constructed vector rows.
contract ChipsDiffHarness is OutguardChips {
    uint256 public forcedSeed;
    uint256 public seedIn; // the seed reveal derived from blockhash (NOT used for resolving; forcedSeed is)
    uint256[55] public lastEv;

    constructor(address brains) OutguardChips(brains) {}

    function setForcedSeed(uint256 s) external {
        forcedSeed = s;
    }

    function _resolveTurn(address player, R.State memory before, uint256[3] memory nb, uint8 move, uint256 seed)
        internal
        override
        returns (R.State memory a, uint256[3] memory nbA)
    {
        seedIn = seed;
        // the library returns nbAfter ALIASING nb (it learns in place): keep a pristine copy for the second call
        uint256[3] memory nbCopy = [nb[0], nb[1], nb[2]];
        (a, nbA) = super._resolveTurn(player, before, nb, move, forcedSeed);
        uint256 c = cache[player];
        uint8[3] memory top;
        uint8[3] memory second;
        uint8[3] memory conf;
        for (uint8 g; g < 3; g++) {
            uint256 b = (c >> (48 + 8 * g)) & 0xff;
            top[g] = uint8(b & 3);
            second[g] = uint8((b >> 2) & 3);
            conf[g] = uint8((b >> 4) & 3);
        }
        (R.State memory a2, uint256[3] memory nb2, uint256[55] memory ev) =
            R.resolveWithChips(before, nbCopy, move, forcedSeed, top, second, conf);
        require(keccak256(abi.encode(a)) == keccak256(abi.encode(a2)), "harness: state differs from library");
        require(keccak256(abi.encode(nbA)) == keccak256(abi.encode(nb2)), "harness: notebooks differ from library");
        lastEv = ev;
    }

    function getLastEv() external view returns (uint256[55] memory) {
        return lastEv;
    }

    function setRunState(address player, R.State memory s) external {
        Run storage r = runs[player];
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
        nbG2[player] = nb[1];
        nbG1G3[player] = nb[0] | (nb[2] << 128);
    }

    function setPersonal(address player, uint8 g, uint256[7] memory w) external {
        personal[player][sets[runs[player].brainsSet].layout[g]][g] = w;
    }
}

/// Differential test: the REAL stack (OutguardChips + GuardBrains + EncoderM3L x3, chip answers from the vectors)
/// against rules3.json exported from the Python reference.
contract OutguardChipsDiffTest is VectorBase {
    uint256 constant REAL_ID = 5;
    uint256 constant EVAL_GAS = 10_500_000;
    uint256 constant SETTLE_RESERVE = 700_000;
    bytes32 constant SALT = keccak256("salt");
    address constant IMPL = 0x977f217887E085D298Cb3819cDAD5A0ee35F29B2;
    uint256 constant N_CAREERS = 18;

    bytes32 constant T_THOUGHT = keccak256("Thought(address,uint32,uint8,uint8,uint8,uint8,uint8)");
    bytes32 constant T_RESOLVED = keccak256("TurnResolved(address,uint32,uint8,uint8,uint8,uint8,uint8,uint8,uint256)");
    bytes32 constant T_FORFEIT = keccak256("Forfeited(address,uint32,uint8)");

    MockCPU cpu;
    MockBeacon beacon;
    EncoderM3L enc;
    GuardBrains brains;
    ChipsDiffHarness chips;

    uint256 total; // rows checked by the running test
    uint32 expRunId; // runId the row's events must carry (career: run + 1; constructed: 1)
    int256[N_CAREERS] curRun; // run index each career is in (-2 = not started)

    function setUp() public {
        vm.roll(1000);
        string memory path = vm.envOr("RULES3_PATH", string("test/vectors/rules3.json"));
        json = vm.readFile(path);
        vm.etch(IMPL, hex"6000");
        beacon = new MockBeacon(IMPL);
        enc = new EncoderM3L();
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
        brains = new GuardBrains(
            address(cpu),
            address(beacon),
            [REAL_ID, REAL_ID, REAL_ID],
            [address(enc), address(enc), address(enc)],
            [EVAL_GAS, EVAL_GAS, EVAL_GAS],
            SETTLE_RESERVE
        );
        chips = new ChipsDiffHarness(address(brains));
        for (uint256 c; c < N_CAREERS; c++) {
            curRun[c] = -2;
        }
    }

    // ---------------------------------------------------------------- helpers

    function _tag(uint256 id) internal pure returns (string memory) {
        return string.concat("row ", vm.toString(id));
    }

    function _runState(address p) internal view returns (uint256[21] memory) {
        OutguardX.Run memory r = chips.getRun(p);
        R.State memory s;
        s.room = r.room;
        s.hist = r.hist;
        s.turn = r.turn;
        s.catches = r.catches;
        s.alert = r.alert;
        s.lock = r.lock;
        s.stun1 = r.stun & 1;
        s.stun2 = (r.stun >> 1) & 1;
        s.stun3 = (r.stun >> 2) & 1;
        s.pos1 = r.pos1;
        s.pos2 = r.pos2;
        s.pos3 = r.pos3;
        s.w1 = r.w1;
        s.w3 = r.w3;
        s.status = r.status;
        s.opening = r.opening;
        s.last4Len = r.last4Len;
        s.l0 = r.last4 & 3;
        s.l1 = (r.last4 >> 2) & 3;
        s.l2 = (r.last4 >> 4) & 3;
        s.l3 = (r.last4 >> 6) & 3;
        return _flat(s);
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
        (uint256 n0, uint256 n1, uint256 n2) = chips.getNotebooks(p);
        uint256[] memory wnb = vm.parseJsonUintArray(json, _k(i, after_ ? "notebooks_after" : "notebooks"));
        assertEq(n0, wnb[0], string.concat(tag, "notebooks.G1"));
        assertEq(n1, wnb[1], string.concat(tag, "notebooks.G2"));
        assertEq(n2, wnb[2], string.concat(tag, "notebooks.G3"));
        uint256[] memory wp = vm.parseJsonUintArray(json, _k(i, after_ ? "personal_after" : "personal"));
        require(wp.length == 21, "personal len");
        for (uint8 g; g < 3; g++) {
            uint256[7] memory pg = chips.getPersonal(p, g);
            for (uint256 k; k < 7; k++) {
                assertEq(
                    pg[k],
                    wp[uint256(g) * 7 + k],
                    string.concat(tag, "personal guard ", vm.toString(g), " word ", vm.toString(k))
                );
            }
        }
    }

    /// the call emitted exactly one log, it is event `t`, from `chips`, indexed player `p`; returns its data
    function _one(Vm.Log[] memory logs, bytes32 t, address p, string memory tag) internal view returns (bytes memory) {
        assertEq(logs.length, 1, string.concat(tag, " log count"));
        assertEq(logs[0].topics[0], t, string.concat(tag, " event signature"));
        assertEq(logs[0].emitter, address(chips), string.concat(tag, " emitter"));
        assertEq(logs[0].topics.length, 2, string.concat(tag, " topic count"));
        assertEq(logs[0].topics[1], bytes32(uint256(uint160(p))), string.concat(tag, " indexed player"));
        return logs[0].data;
    }

    function _commit(address p, uint8 move) internal {
        OutguardX.Run memory r = chips.getRun(p);
        vm.prank(p);
        chips.commit(p, keccak256(abi.encode(p, r.runId, r.turn, move, SALT)));
    }

    function _think(uint256 i, uint256 id, address p) internal {
        uint256[] memory outs = vm.parseJsonUintArray(json, _k(i, "chip_out"));
        string memory tag = _tag(id);
        for (uint8 g; g < 3; g++) {
            vm.getRecordedLogs();
            vm.prank(p);
            try chips.think(p, g) {}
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
            (uint32 rid, uint8 turn, uint8 lg, uint8 top, uint8 second, uint8 conf) =
                abi.decode(_one(vm.getRecordedLogs(), T_THOUGHT, p, gt), (uint32, uint8, uint8, uint8, uint8, uint8));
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
        _think(i, id, p);
        uint8 move = u8(vm.parseJsonUint(json, _k(i, "move")));
        _commit(p, move);
        vm.roll(vm.getBlockNumber() + 2);
        uint256 seed = uint256(vm.parseJsonBytes32(json, _k(i, "seed")));
        chips.setForcedSeed(seed);
        OutguardX.Run memory r = chips.getRun(p);
        bytes32 derived = keccak256(abi.encode(blockhash(uint256(r.commitBlock) + 1), p, r.runId, r.turn));
        vm.getRecordedLogs();
        vm.prank(p);
        chips.reveal(p, move, SALT);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        _assertWorld(i, id, p, true);

        uint256[55] memory ev = chips.getLastEv();
        uint256[] memory wev = vm.parseJsonUintArray(json, _k(i, "events"));
        require(wev.length == 55, "ev len");
        for (uint256 k; k < 55; k++) {
            assertEq(ev[k], wev[k], string.concat(tag, " events.", _evName(k)));
        }
        assertEq(chips.seedIn(), uint256(derived), string.concat(tag, " seed derived by reveal"));

        uint256[] memory sa = vm.parseJsonUintArray(json, _k(i, "state_after"));
        string memory et = string.concat(tag, " TurnResolved.");
        (uint32 rid, uint8 turn, uint8 mv, uint8 status, uint8 room, uint8 catches, uint8 alert, uint256 evSeed) =
            abi.decode(_one(logs, T_RESOLVED, p, et), (uint32, uint8, uint8, uint8, uint8, uint8, uint8, uint256));
        assertEq(rid, expRunId, string.concat(et, "runId"));
        assertEq(turn, vm.parseJsonUintArray(json, _k(i, "state_before"))[2], string.concat(et, "turn"));
        assertEq(mv, move, string.concat(et, "move"));
        assertEq(status, sa[14], string.concat(et, "status"));
        assertEq(room, sa[0], string.concat(et, "room"));
        assertEq(catches, sa[3], string.concat(et, "catches"));
        assertEq(alert, sa[4], string.concat(et, "alert"));
        assertEq(evSeed, uint256(derived), string.concat(et, "seed"));
    }

    function _forfeitRow(uint256 i, uint256 id, address p) internal {
        string memory tag = _tag(id);
        _commit(p, 0);
        OutguardX.Run memory r = chips.getRun(p);
        vm.roll(uint256(r.commitBlock) + chips.WINDOW() + 1);
        vm.getRecordedLogs();
        chips.forfeit(p);
        string memory ft = string.concat(tag, " Forfeited.");
        (uint32 rid, uint8 turn) = abi.decode(_one(vm.getRecordedLogs(), T_FORFEIT, p, ft), (uint32, uint8));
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
                vm.prank(p);
                chips.startRun(address(0), 0, 0);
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

    function _constructed() internal {
        int256[] memory careers = abi.decode(vm.parseJson(json, ".vectors[*].career"), (int256[]));
        for (uint256 i; i < careers.length; i++) {
            if (careers[i] >= 0) continue;
            uint256 id = vm.parseJsonUint(json, _k(i, "id"));
            address p = address(uint160(0xD000 + id));
            vm.prank(p);
            chips.startRun(address(0), 0, 0);
            expRunId = 1;
            chips.setRunState(p, _state(vm.parseJsonUintArray(json, _k(i, "state_before"))));
            chips.setNotebooks(p, _nb(vm.parseJsonUintArray(json, _k(i, "notebooks"))));
            uint256[] memory wp = vm.parseJsonUintArray(json, _k(i, "personal"));
            for (uint8 g; g < 3; g++) {
                uint256[7] memory w;
                for (uint256 k; k < 7; k++) {
                    w[k] = wp[uint256(g) * 7 + k];
                }
                chips.setPersonal(p, g, w);
            }
            _assertWorld(i, id, p, false);
            assertEq(vm.parseJsonString(json, _k(i, "kind")), "resolve", string.concat(_tag(id), " constructed kind"));
            _resolveRow(i, id, p);
            total++;
        }
    }

    function _rowsIn(uint256 lo, uint256 hi, bool constructed_) internal view returns (uint256 n) {
        int256[] memory careers = abi.decode(vm.parseJson(json, ".vectors[*].career"), (int256[]));
        for (uint256 i; i < careers.length; i++) {
            if (constructed_ ? careers[i] < 0 : _isCareerIn(careers[i], lo, hi)) n++;
        }
    }

    // ---------------------------------------------------------------- the differential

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

    function test_chipsDiff_constructed() public {
        _constructed();
        assertEq(total, _rowsIn(0, 0, true), "constructed rows");
        assertGt(total, 0, "rows");
        console.log("checked rows (constructed):", total);
    }

    /// the three career ranges (0,6) (6,12) (12,18) and the constructed test cover every row exactly once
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
        assertEq(n, 3 * 577, "chip table entries (577 resolve rows x 3 guards)");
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
        assertEq(n, 582, "vectors length");
        uint256 sum = _rowsIn(0, 6, false) + _rowsIn(6, 12, false) + _rowsIn(12, 18, false) + _rowsIn(0, 0, true);
        assertEq(sum, n, "ranges cover all rows exactly once");
        int256[] memory careers = abi.decode(vm.parseJson(json, ".vectors[*].career"), (int256[]));
        for (uint256 i; i < careers.length; i++) {
            assertTrue(careers[i] < int256(N_CAREERS), "career index within ranges");
        }
        console.log("rows covered:", sum);
    }
}

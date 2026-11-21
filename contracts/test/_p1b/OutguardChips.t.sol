// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, Vm, console2} from "forge-std/Test.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";
import {BrainM3L as B} from "../src/BrainM3L.sol";
import {OutguardX} from "../src/OutguardX.sol";
import {OutguardChips} from "../src/OutguardChips.sol";
import {GuardBrains} from "../src/GuardBrains.sol";
import {EncoderM3L} from "../src/EncoderM3L.sol";
import {IGuardEncoder} from "../src/IGuard.sol";
import {MockBeacon} from "./mocks/MockBeacon.sol";

/// Test-only encoder, NIN 8: the chip input is the 1-byte M0 view of guard `g` (top | second << 2 | conf << 4), taken
/// from R.baseView. Paired with EchoCPU (answer = input byte) the "trained" guard reproduces M0 exactly, so a
/// OutguardChips game must equal the plain OutguardX game move for move. learn keeps the personal notebook unchanged.
abstract contract EncoderM0Echo is IGuardEncoder {
    function _g() internal pure virtual returns (uint8);

    function NIN() external pure returns (uint32) {
        return 8;
    }

    function MEM_LAYOUT() external pure returns (bytes32) {
        return keccak256("EchoM0.personal.v1");
    }

    function encode(R.State calldata s, uint256[3] calldata nb, uint256[7] calldata)
        external
        pure
        returns (bytes memory input)
    {
        R.State memory sm = s;
        uint256[3] memory nbm = nb;
        (uint8[3] memory top, uint8[3] memory second, uint8[3] memory conf,,) = R.baseView(sm, nbm);
        input = new bytes(1);
        input[0] = bytes1(top[_g()] | (second[_g()] << 2) | (conf[_g()] << 4));
    }

    function learn(uint256[7] calldata personal, R.State calldata, uint8) external pure returns (uint256[7] memory) {
        return personal;
    }
}

contract EncoderM0Echo0 is EncoderM0Echo {
    function _g() internal pure override returns (uint8) {
        return 0;
    }
}

contract EncoderM0Echo1 is EncoderM0Echo {
    function _g() internal pure override returns (uint8) {
        return 1;
    }
}

contract EncoderM0Echo2 is EncoderM0Echo {
    function _g() internal pure override returns (uint8) {
        return 2;
    }
}

/// Mock chip processor. Default: the answer is the low 6 bits of the first input byte (echo). Per id it can instead
/// answer a fixed byte, revert, or burn (almost) all the gas it is given and then still answer.
contract EchoCPU {
    mapping(uint256 => bool) public exists;
    mapping(uint256 => uint32) public nInOf;
    mapping(uint256 => uint32) public gatesOf;
    mapping(uint256 => uint256) public fixedAns; // byte | 0x100
    mapping(uint256 => bool) public failId;
    mapping(uint256 => bool) public burnId;

    function add(uint256 id, uint32 nIn, uint32 gates) external {
        exists[id] = true;
        nInOf[id] = nIn;
        gatesOf[id] = gates;
    }

    function setFixed(uint256 id, uint8 b) external {
        fixedAns[id] = uint256(b) | 0x100;
    }

    function setFail(uint256 id, bool v) external {
        failId[id] = v;
    }

    function setBurn(uint256 id, bool v) external {
        burnId[id] = v;
    }

    function circuitInfo(uint256 id) external view returns (uint32, uint32, uint32, uint32) {
        require(exists[id], "no circuit");
        return (nInOf[id], 6, 0, gatesOf[id]);
    }

    function eval(uint256 id, bytes calldata input) external view returns (bytes memory o) {
        require(exists[id], "no circuit");
        if (failId[id]) revert("mock: chip fails");
        if (burnId[id]) {
            assembly {
                for {} gt(gas(), 6000) {} {}
            }
        }
        o = new bytes(1);
        uint256 f = fixedAns[id];
        o[0] = f != 0 ? bytes1(uint8(f)) : bytes1(uint8(input[0]) & 0x3f);
    }
}

contract OutguardChipsTest is Test {
    uint256 constant EVAL_GAS = 10_500_000;
    uint256 constant SETTLE_RESERVE = 700_000;
    uint256 constant CACHE_SLOT = 8; // forge inspect OutguardChips storage-layout
    bytes32 constant SALT = keccak256("salt");
    address constant IMPL = 0x977f217887E085D298Cb3819cDAD5A0ee35F29B2;
    /// Hall-legal and legal in every active room (rooms 0..7 all allow A and S): top A, second S, conf 1
    uint8 constant FIXED = 0 | (2 << 2) | (1 << 4);

    EchoCPU cpu;
    MockBeacon beacon;
    EncoderM3L encM3L;
    GuardBrains brains;
    OutguardChips chips;
    OutguardX plain;
    address player = address(0xBEEF);

    function setUp() public {
        vm.roll(1000);
        vm.etch(IMPL, hex"6000");
        beacon = new MockBeacon(IMPL);
        cpu = new EchoCPU();
        cpu.add(1, 8, 100);
        cpu.add(2, 8, 100);
        cpu.add(3, 8, 100);
        cpu.add(4, 186, 4149);
        encM3L = new EncoderM3L();
        (chips, brains) = _mk(_echoEncoders(), [uint256(1), 2, 3]);
        plain = new OutguardX();
    }

    // ------------------------------------------------------------------ helpers

    function _echoEncoders() internal returns (address[3] memory e) {
        e = [address(new EncoderM0Echo0()), address(new EncoderM0Echo1()), address(new EncoderM0Echo2())];
    }

    function _mk(address[3] memory encs, uint256[3] memory ids) internal returns (OutguardChips c, GuardBrains b) {
        b = new GuardBrains(address(cpu), address(beacon), ids, encs, [EVAL_GAS, EVAL_GAS, EVAL_GAS], SETTLE_RESERVE);
        c = new OutguardChips(address(b));
    }

    function _err(bytes4 sel) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(sel);
    }

    function _slot(address p) internal pure returns (bytes32) {
        return keccak256(abi.encode(p, CACHE_SLOT));
    }

    function _raw(OutguardChips c, address p) internal view returns (uint256) {
        return uint256(vm.load(address(c), _slot(p)));
    }

    function _start(OutguardX g, address p) internal {
        vm.prank(p);
        g.startRun(address(0), 0);
    }

    /// OutguardChips: the 2-arg startRun reverts PickASet, so chips runs start on set 0 (open at deploy)
    function _startChips(OutguardChips g, address p) internal {
        vm.prank(p);
        g.startRun(address(0), 0, 0);
    }

    function _commit(OutguardX g, address p, uint8 move) internal {
        OutguardX.Run memory r = g.getRun(p);
        vm.prank(p);
        g.commit(p, keccak256(abi.encode(p, r.runId, r.turn, move, SALT)));
    }

    function _reveal(OutguardX g, address p, uint8 move) internal {
        vm.roll(vm.getBlockNumber() + 2);
        vm.prank(p);
        g.reveal(p, move, SALT);
    }

    function _think(OutguardChips c, address p, uint8 g) internal {
        vm.prank(p);
        c.think(p, g);
    }

    function _thinkAll(OutguardChips c, address p) internal {
        for (uint8 g; g < 3; g++) {
            _think(c, p, g);
        }
    }

    function _legal(OutguardX g, address p, uint256 k) internal view returns (uint8) {
        return _legalBiased(g, p, k, 6);
    }

    /// `bias` of 10 turns walk Attack (towards the exit), the rest a random legal move
    function _legalBiased(OutguardX g, address p, uint256 k, uint256 bias) internal view returns (uint8) {
        uint8 mask = g.legalMoves(p);
        uint256 h = uint256(keccak256(abi.encode("mv", k)));
        // "most of the time walk towards the exit (Attack), otherwise any legal move" -> reads h % 10, mask bit 0
        // -> branch -> h%10=3, A legal => A ; h%10=8 => the (h/10 % n)-th legal move
        if (h % 10 < bias && mask & 1 == 1) return 0;
        uint8 n;
        for (uint8 m; m < 4; m++) {
            if ((mask >> m) & 1 == 1) n++;
        }
        uint256 pick = (h / 10) % n;
        for (uint8 m; m < 4; m++) {
            if ((mask >> m) & 1 == 1) {
                if (pick == 0) return m;
                pick--;
            }
        }
        revert("no legal move");
    }

    function _active(OutguardX g, address p) internal view returns (bool) {
        return g.getRun(p).status == R.ACTIVE;
    }

    function _nbHash(OutguardX g, address p) internal view returns (bytes32) {
        (uint256 a, uint256 b, uint256 c) = g.getNotebooks(p);
        return keccak256(abi.encode(a, b, c));
    }

    function _runHash(OutguardX g, address p) internal view returns (bytes32) {
        return keccak256(abi.encode(g.getRun(p)));
    }

    /// the TurnResolved log of the last recorded reveal: (topics hash, data)
    function _resolvedLog() internal returns (bytes32 topicsHash, bytes memory data) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = OutguardX.TurnResolved.selector;
        for (uint256 i; i < logs.length; i++) {
            // "keep only the TurnResolved log" -> reads logs[i].topics[0] vs the event selector -> branch
            // -> Thought event => skipped ; TurnResolved => returned
            if (logs[i].topics[0] == sig) return (keccak256(abi.encode(logs[i].topics)), logs[i].data);
        }
        revert("no TurnResolved");
    }

    function _order(uint256 i) internal pure returns (uint8[3] memory o) {
        uint8[3][6] memory all = [
            [uint8(0), 1, 2], [uint8(0), 2, 1], [uint8(1), 0, 2], [uint8(1), 2, 0], [uint8(2), 0, 1], [uint8(2), 1, 0]
        ];
        return all[i];
    }

    function _thinkOrder(OutguardChips c, address p, uint8[3] memory o) internal {
        for (uint256 i; i < 3; i++) {
            _think(c, p, o[i]);
        }
    }

    // ------------------------------------------------------------------ the M0 question

    /// Can M0 give top == second (with >= 2 legal moves) or an illegal second? GuardBrains rejects both.
    /// Over every active room (0..7), every counter pattern of the 3 legal-or-not moves, answer: NEVER.
    /// (the 2nd pick loop skips `top`, and a legal move outranks an illegal one: key = legal << 2 | counter.)
    /// The only M0 "illegal second" would be a room with ONE legal move, and no active room has one:
    /// legalMask popcount is 3 (Cell: A S H) or 4 (Hall..Office) or 3 (stairs: A R S). Rooms 8, 9 have mask 0 but a
    /// run that stands there is ESCAPED and cannot play.
    function test_m0_neverTopEqualsSecondNeverIllegalSecond() public pure {
        uint256 checked;
        for (uint8 room; room < 8; room++) {
            checked += _m0Room(room);
        }
        assertEq(checked, 8 * 256 * 3);
    }

    function _m0Room(uint8 room) internal pure returns (uint256 checked) {
        R.State memory s;
        s.room = room;
        s.hist = 15;
        uint8 mask = R.legalMask(room);
        // every notebook context byte (4 counters of 2 bits) in the context each guard uses
        for (uint256 pat; pat < 256; pat++) {
            uint256[3] memory nb;
            nb[0] = pat << (8 * 15); // G1 ctx = hist 15
            nb[1] = pat << (8 * (uint256(room) * 4 + 3)); // G2 ctx = room*4 + last (hist & 3 = 3)
            nb[2] = pat << (8 * 3); // G3 ctx = last move 3
            (uint8[3] memory top, uint8[3] memory second,,,) = R.baseView(s, nb);
            for (uint256 g; g < 3; g++) {
                require((mask >> top[g]) & 1 == 1, "top legal");
                require((mask >> second[g]) & 1 == 1, "second legal");
                require(top[g] != second[g], "top != second");
                checked++;
            }
        }
    }

    // ------------------------------------------------------------------ (a) differential

    function test_a_differentialAgainstPlainOutguardX_multiRun() public {
        address p = player;
        uint256 turns;
        uint256 catchesSeen;
        uint256 lockdownSeen;
        uint256 escapes;
        uint256 caught;
        uint256 timeouts;
        uint256 k;
        for (uint256 run; run < 60; run++) {
            // "stop once every situation was covered over at least 8 runs and 40 turns" -> reads the counters
            // -> branch -> run 9, escapes 2, lockdown 30, catches 25, turns 90 => stop ; escapes 0 => play on
            if (run >= 8 && turns >= 40 && escapes > 0 && lockdownSeen > 0 && catchesSeen > 0) break;
            _start(plain, p);
            _startChips(chips, p);
            // a new run keeps the notebooks (no decay): both games must agree on them too
            assertEq(_nbHash(plain, p), _nbHash(chips, p), "notebooks at run start");
            while (_active(plain, p)) {
                uint8 move = _legalBiased(plain, p, k++, 4 + run % 6);
                _commit(plain, p, move);
                _commit(chips, p, move);
                // the thinking order varies turn by turn (see (b)); half the thoughts come BEFORE the commit
                _thinkOrder(chips, p, _order(k % 6));
                vm.roll(vm.getBlockNumber() + 2);
                vm.recordLogs();
                vm.prank(p);
                plain.reveal(p, move, SALT);
                (bytes32 tp, bytes memory dp) = _resolvedLog();
                vm.recordLogs();
                vm.prank(p);
                chips.reveal(p, move, SALT);
                (bytes32 tc, bytes memory dc) = _resolvedLog();
                assertEq(tc, tp, "TurnResolved topics");
                assertEq(dc, dp, "TurnResolved data");
                assertEq(_runHash(chips, p), _runHash(plain, p), "run");
                assertEq(_nbHash(chips, p), _nbHash(plain, p), "notebooks");
                OutguardX.Run memory r = plain.getRun(p);
                // "count the turns that END in lockdown" -> reads r.alert -> branch -> alert 3 => counted ; alert 1 => not
                if (r.alert == 3) lockdownSeen++;
                turns++;
            }
            OutguardX.Run memory e = plain.getRun(p);
            catchesSeen += e.catches;
            // "tally how the run ended" -> reads e.status -> branch -> ESCAPED(1) => escapes++ ; CAUGHT(2) => caught++ ;
            // TIMEOUT(3) => timeouts++
            if (e.status == R.ESCAPED) escapes++;
            if (e.status == R.CAUGHT) caught++;
            if (e.status == R.TIMEOUT) timeouts++;
            // personal memory stays zero with the echo encoder (learn returns it unchanged)
            for (uint8 g; g < 3; g++) {
                uint256[7] memory pers = chips.getPersonal(p, g);
                for (uint256 w; w < 7; w++) {
                    assertEq(pers[w], 0, "personal unchanged by echo learn");
                }
            }
        }
        console2.log("differential turns", turns);
        console2.log("catches", catchesSeen, "lockdown turns", lockdownSeen);
        console2.log("escapes", escapes, "caught runs", caught);
        console2.log("timeouts", timeouts);
        assertGe(turns, 40, "turns");
        assertGt(catchesSeen, 0, "catches covered");
        assertGt(lockdownSeen, 0, "lockdown covered");
        assertGt(escapes, 0, "escape covered");
    }

    // ------------------------------------------------------------------ (b) think order

    function test_b_allSixThinkOrdersGiveTheSameResult() public {
        address p = player;
        _startChips(chips, p);
        for (uint256 t; t < 6 && _active(chips, p); t++) {
            uint8 move = _legal(chips, p, 100 + t);
            _commit(chips, p, move);
            bytes32 refRun;
            bytes32 refNb;
            bytes memory refLog;
            for (uint256 o; o < 6; o++) {
                uint256 snap = vm.snapshotState();
                _thinkOrder(chips, p, _order(o));
                (uint8 mask,,,) = chips.getForecasts(p);
                assertEq(mask, 7, "all thought");
                vm.roll(vm.getBlockNumber() + 2);
                vm.recordLogs();
                vm.prank(p);
                chips.reveal(p, move, SALT);
                (, bytes memory d) = _resolvedLog();
                // "the first order is the reference, the other five must equal it" -> reads o -> branch
                // -> o=0 => store run/notebook/event hashes ; o=3 => assert equal to the stored ones
                if (o == 0) {
                    refRun = _runHash(chips, p);
                    refNb = _nbHash(chips, p);
                    refLog = d;
                } else {
                    assertEq(_runHash(chips, p), refRun, "run");
                    assertEq(_nbHash(chips, p), refNb, "notebooks");
                    assertEq(d, refLog, "event");
                }
                vm.revertToState(snap);
            }
            _thinkAll(chips, p);
            _reveal(chips, p, move);
        }
    }

    // ------------------------------------------------------------------ (c) duplicate

    function test_c_duplicateThinkReverts_beforeAndAfterCommit() public {
        address p = player;
        _startChips(chips, p);
        for (uint8 g; g < 3; g++) {
            _think(chips, p, g);
            vm.expectRevert(abi.encodeWithSelector(OutguardChips.AlreadyThought.selector, g));
            _think(chips, p, g);
        }
        _commit(chips, p, 0);
        for (uint8 g; g < 3; g++) {
            vm.expectRevert(abi.encodeWithSelector(OutguardChips.AlreadyThought.selector, g));
            _think(chips, p, g);
        }
        // thinking after the commit is allowed for a guard not yet thought
        address q = address(0xCAFE);
        _startChips(chips, q);
        _commit(chips, q, 0);
        _think(chips, q, 1);
        (uint8 mask,,,) = chips.getForecasts(q);
        assertEq(mask, 2, "guard 1 only");
    }

    // ------------------------------------------------------------------ (d) missing forecasts

    function test_d_revealWithMissingSlots_exactMask() public {
        address p = player;
        _startChips(chips, p);
        _commit(chips, p, 0);
        vm.roll(vm.getBlockNumber() + 2);
        // thought so far -> expected readyMask
        _revealFails(p, 0);
        _think(chips, p, 0); // 0b001
        _revealFails(p, 1);
        _think(chips, p, 2); // 0b101
        _revealFails(p, 5);
        _think(chips, p, 1); // 0b111
        vm.prank(p);
        chips.reveal(p, 0, SALT);
        assertEq(chips.getRun(p).turn, 1, "turn resolved");
        // the other single / pair masks on later turns: 2, 4, 3, 6 (each _maskCase starts a fresh turn)
        _maskCase(p, _arr(1), 2);
        _maskCase(p, _arr(2), 4);
        _maskCase(p, _arr2(0, 1), 3);
        _maskCase(p, _arr2(1, 2), 6);
    }

    function _arr(uint8 a) internal pure returns (uint8[] memory x) {
        x = new uint8[](1);
        x[0] = a;
    }

    function _arr2(uint8 a, uint8 b) internal pure returns (uint8[] memory x) {
        x = new uint8[](2);
        x[0] = a;
        x[1] = b;
    }

    function _revealFails(address p, uint8 mask) internal {
        vm.expectRevert(abi.encodeWithSelector(OutguardChips.ForecastsMissing.selector, mask));
        vm.prank(p);
        chips.reveal(p, 0, SALT);
    }

    /// on the player's current turn: commit move 0 (A, always legal in the early rooms), think only `gs`, expect
    /// ForecastsMissing(mask), then complete and reveal
    function _maskCase(address p, uint8[] memory gs, uint8 mask) internal {
        uint8 move = _legal(chips, p, 7);
        _commit(chips, p, move);
        for (uint256 i; i < gs.length; i++) {
            _think(chips, p, gs[i]);
        }
        vm.roll(vm.getBlockNumber() + 2);
        vm.expectRevert(abi.encodeWithSelector(OutguardChips.ForecastsMissing.selector, mask));
        vm.prank(p);
        chips.reveal(p, move, SALT);
        for (uint8 g; g < 3; g++) {
            (uint8 m,,,) = chips.getForecasts(p);
            // "think only the guards that have not thought yet" -> reads readyMask bit g -> branch
            // -> mask 0b010, g=1 => skipped (would be AlreadyThought) ; g=0 => thought
            if ((m >> g) & 1 == 0) _think(chips, p, g);
        }
        vm.prank(p);
        chips.reveal(p, move, SALT);
    }

    // ------------------------------------------------------------------ (e) stale caches

    function test_e_staleCacheFromPreviousTurnIsNotReused() public {
        address p = player;
        _startChips(chips, p);
        _commit(chips, p, 0);
        _thinkAll(chips, p);
        uint256 turn0Word = _raw(chips, p);
        _reveal(chips, p, 0);
        assertEq(_raw(chips, p), 0, "reveal spends the cache");
        // plant the finished turn-0 cache into turn 1 (same run): it must count as EMPTY
        vm.store(address(chips), _slot(p), bytes32(turn0Word));
        (uint8 m,,,) = chips.getForecasts(p);
        assertEq(m, 0, "view: stale is empty");
        uint8 move = _legal(chips, p, 3);
        _commit(chips, p, move);
        vm.roll(vm.getBlockNumber() + 2);
        vm.expectRevert(abi.encodeWithSelector(OutguardChips.ForecastsMissing.selector, uint8(0)));
        vm.prank(p);
        chips.reveal(p, move, SALT);
        // think is needed again for every guard, and none is AlreadyThought
        _thinkAll(chips, p);
        vm.prank(p);
        chips.reveal(p, move, SALT);
    }

    function test_e_staleCacheFromPreviousRunSameTurnIsNotReused() public {
        address p = player;
        _startChips(chips, p);
        uint8 move0 = _legal(chips, p, 11);
        _commit(chips, p, move0);
        _thinkAll(chips, p);
        _reveal(chips, p, move0); // run 1 -> turn 1
        uint8 move1 = _legal(chips, p, 12);
        _commit(chips, p, move1);
        _thinkAll(chips, p);
        uint256 run1Turn1 = _raw(chips, p); // run 1, turn 1, mask 7
        assertEq(uint32(run1Turn1), 1, "run 1");
        assertEq(uint8(run1Turn1 >> 32), 1, "turn 1");
        // end run 1 by forfeit (a pending commit that is never revealed)
        vm.roll(vm.getBlockNumber() + 201);
        chips.forfeit(p);
        _startChips(chips, p); // run 2
        uint8 move2 = _legal(chips, p, 13);
        _commit(chips, p, move2);
        _thinkAll(chips, p);
        _reveal(chips, p, move2); // run 2 -> turn 1
        assertEq(chips.getRun(p).runId, 2);
        assertEq(chips.getRun(p).turn, 1);
        // plant run 1's turn-1 cache into run 2's turn 1: identical turn, other runId
        vm.store(address(chips), _slot(p), bytes32(run1Turn1));
        (uint8 m,,,) = chips.getForecasts(p);
        assertEq(m, 0, "view: other run is empty");
        uint8 move3 = _legal(chips, p, 14);
        _commit(chips, p, move3);
        vm.roll(vm.getBlockNumber() + 2);
        vm.expectRevert(abi.encodeWithSelector(OutguardChips.ForecastsMissing.selector, uint8(0)));
        vm.prank(p);
        chips.reveal(p, move3, SALT);
        _thinkAll(chips, p);
        vm.prank(p);
        chips.reveal(p, move3, SALT);
    }

    // ------------------------------------------------------------------ (f) forfeit

    function test_f_forfeitClearsTheCache() public {
        address p = player;
        _startChips(chips, p);
        _commit(chips, p, 0);
        _think(chips, p, 0);
        _think(chips, p, 2);
        assertTrue(_raw(chips, p) != 0, "cache filled");
        vm.roll(vm.getBlockNumber() + 201);
        vm.prank(address(0xABCD)); // anyone
        chips.forfeit(p);
        assertEq(_raw(chips, p), 0, "cache cleared by forfeit");
        assertEq(chips.getRun(p).status, R.CAUGHT);
        // think on a finished run is refused, then a new run starts with an empty cache
        vm.expectRevert(_err(OutguardX.NoActiveRun.selector));
        _think(chips, p, 1);
        _startChips(chips, p);
        (uint8 m,,,) = chips.getForecasts(p);
        assertEq(m, 0, "new run: nothing thought");
    }

    // ------------------------------------------------------------------ (g) auth

    function test_g_strangerAndExpiredKey() public {
        address p = player;
        address key = address(0x5E55);
        vm.prank(p);
        chips.startRun(key, uint40(vm.getBlockNumber() + 10), 0);
        vm.expectRevert(_err(OutguardX.NotAuthorized.selector));
        vm.prank(address(0xBAD));
        chips.think(p, 0);
        // the live key may think
        vm.prank(key);
        chips.think(p, 0);
        (uint8 m,,,) = chips.getForecasts(p);
        assertEq(m, 1);
        // expiry inclusive: at expiry ok, one block later KeyExpired
        vm.roll(vm.getBlockNumber() + 10);
        vm.prank(key);
        chips.think(p, 1);
        vm.roll(vm.getBlockNumber() + 1);
        vm.expectRevert(_err(OutguardX.KeyExpired.selector));
        vm.prank(key);
        chips.think(p, 2);
        // the player herself is never blocked by an expired key
        _think(chips, p, 2);
    }

    function test_g_keyOfAnOldRunIsWrongRun() public {
        address p = player;
        address key = address(0x5E55);
        vm.prank(p);
        chips.startRun(key, uint40(vm.getBlockNumber() + 1000), 0);
        _commit(chips, p, 0);
        vm.roll(vm.getBlockNumber() + 201);
        chips.forfeit(p);
        _startChips(chips, p); // run 2, key stays bound to run 1
        vm.expectRevert(_err(OutguardX.KeyWrongRun.selector));
        vm.prank(key);
        chips.think(p, 0);
    }

    // ------------------------------------------------------------------ small checks

    function test_k_thinkRefusals() public {
        address p = player;
        vm.expectRevert(_err(OutguardX.NoActiveRun.selector));
        _think(chips, p, 0); // never started
        _startChips(chips, p);
        vm.expectRevert(_err(OutguardChips.BadGuard.selector));
        _think(chips, p, 3);
        vm.expectRevert(_err(OutguardChips.BadGuard.selector));
        chips.getPersonal(p, 3);
        // the executor's code changed: both think and the learn in reveal are refused
        bytes memory good = address(brains).code;
        vm.etch(address(brains), bytes.concat(good, hex"00"));
        vm.expectRevert(_err(OutguardChips.PinMismatch.selector));
        _think(chips, p, 0);
        vm.etch(address(brains), good);
        _thinkAll(chips, p);
        _commit(chips, p, 0);
        vm.roll(vm.getBlockNumber() + 2);
        vm.etch(address(brains), bytes.concat(good, hex"00"));
        vm.expectRevert(_err(OutguardChips.PinMismatch.selector));
        vm.prank(p);
        chips.reveal(p, 0, SALT);
        vm.etch(address(brains), good);
        vm.prank(p);
        chips.reveal(p, 0, SALT);
    }

    function test_k_constructorNoCode() public {
        vm.expectRevert(abi.encodeWithSelector(OutguardChips.NoCode.selector, address(0xE0A)));
        new OutguardChips(address(0xE0A));
    }

    // ------------------------------------------------------------------ (h) failed think

    function test_h_failedThinkKeepsEverythingAndRetrySucceeds() public {
        address p = player;
        _startChips(chips, p);
        _commit(chips, p, 0);
        _think(chips, p, 0);
        _think(chips, p, 2);
        uint256 before_ = _raw(chips, p);
        bytes32 runH = _runHash(chips, p);
        bytes32 nbH = _nbHash(chips, p);
        (bytes32 ch0, uint40 cb0) = chips.getCommit(p);
        cpu.setFail(2, true); // chip id 2 = guard 1
        vm.expectRevert(_err(GuardBrains.ChipUnavailable.selector));
        _think(chips, p, 1);
        assertEq(_raw(chips, p), before_, "cache word byte-identical");
        (uint8 m,,,) = chips.getForecasts(p);
        assertEq(m, 5, "slots 0 and 2 kept");
        assertEq(_runHash(chips, p), runH, "run");
        assertEq(_nbHash(chips, p), nbH, "notebooks");
        (bytes32 ch1, uint40 cb1) = chips.getCommit(p);
        assertEq(ch1, ch0, "commit hash");
        assertEq(cb1, cb0, "commit block");
        for (uint8 g; g < 3; g++) {
            uint256[7] memory pers = chips.getPersonal(p, g);
            for (uint256 w; w < 7; w++) {
                assertEq(pers[w], 0, "personal");
            }
        }
        // reveal is still refused with the exact mask
        vm.roll(vm.getBlockNumber() + 2);
        vm.expectRevert(abi.encodeWithSelector(OutguardChips.ForecastsMissing.selector, uint8(5)));
        vm.prank(p);
        chips.reveal(p, 0, SALT);
        // fix the chip, retry
        cpu.setFail(2, false);
        _think(chips, p, 1);
        vm.prank(p);
        chips.reveal(p, 0, SALT);
        assertEq(chips.getRun(p).turn, 1);
    }

    // ------------------------------------------------------------------ (i) personal memory

    /// guard k uses EncoderM3L (chip id 4 answers a fixed legal byte), the other two echo-M0. Personal memory of
    /// guard k changes in reveal and ONLY there, to exactly BrainM3L.learn(.., before, move); the others stay zero.
    function test_i_personalMemoryChangesOnlyInReveal_perGuard() public {
        cpu.setFixed(4, FIXED);
        for (uint8 k; k < 3; k++) {
            address[3] memory encs = _echoEncoders();
            uint256[3] memory ids = [uint256(1), 2, 3];
            encs[k] = address(encM3L);
            ids[k] = 4;
            (OutguardChips c,) = _mk(encs, ids);
            address p = address(uint160(0xA000 + k));
            _startChips(c, p);
            B.Personal memory expected; // zero
            for (uint256 t; t < 4; t++) {
                uint8 move = _legal(c, p, 50 + t + 10 * k);
                OutguardX.Run memory r = c.getRun(p);
                R.State memory before = _toState(r);
                _commit(c, p, move);
                _thinkAll(c, p);
                _assertPersonal(c, p, k, expected, "after commit + think");
                vm.roll(vm.getBlockNumber() + 2);
                vm.prank(p);
                c.reveal(p, move, SALT);
                expected = B.learn(expected, before, move);
                _assertPersonal(c, p, k, expected, "after reveal");
                if (!_active(c, p)) break;
            }
            // something really was learned (the test would pass vacuously on zeros)
            uint256[7] memory got = c.getPersonal(p, k);
            uint256 acc;
            for (uint256 w; w < 7; w++) {
                acc |= got[w];
            }
            assertTrue(acc != 0, "guard learned something");
        }
    }

    function _assertPersonal(OutguardChips c, address p, uint8 k, B.Personal memory exp, string memory tag)
        internal
        view
    {
        for (uint8 g; g < 3; g++) {
            uint256[7] memory got = c.getPersonal(p, g);
            for (uint256 w; w < 7; w++) {
                assertEq(got[w], g == k ? exp.w[w] : 0, string.concat(tag, ": guard ", vm.toString(g)));
            }
        }
    }

    function _toState(OutguardX.Run memory r) internal pure returns (R.State memory s) {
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
    }

    // ------------------------------------------------------------------ (j) burn then good

    function _coolAll() internal {
        vm.cool(address(chips));
        vm.cool(address(brains));
        vm.cool(address(cpu));
        vm.cool(address(beacon));
        vm.cool(IMPL);
        vm.cool(brainsEnc(0));
        vm.cool(brainsEnc(1));
        vm.cool(brainsEnc(2));
    }

    function brainsEnc(uint8 g) internal view returns (address) {
        return brains.encoder(g);
    }

    function _probeThink(address p, uint8 g, uint256 gas_) internal returns (bool ok, bytes memory ret) {
        uint256 id = vm.snapshotState();
        _coolAll();
        vm.prank(p);
        (ok, ret) = address(chips).call{gas: gas_}(abi.encodeCall(OutguardChips.think, (p, g)));
        vm.revertToState(id);
    }

    function test_j_burnAllEvalGasThenGood_minimalGasAndNamedFailure() public {
        address p = player;
        uint8 g = 1;
        _startChips(chips, p);
        _commit(chips, p, 0);
        cpu.setBurn(2, true); // guard 1's chip burns (almost) all of its evalGas, then still answers
        uint256 floor = brains.gasFloor(g);
        uint256 hi = floor * 65 / 64 + 400_000;
        (bool ok,) = _probeThink(p, g, hi);
        assertTrue(ok, "a generous budget succeeds");
        uint256 lo = floor / 2;
        (ok,) = _probeThink(p, g, lo);
        assertTrue(!ok, "half the floor fails");
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            (ok,) = _probeThink(p, g, mid);
            // "binary search for the smallest gas that succeeds" -> reads ok -> branch
            // -> ok at mid => the answer is <= mid (hi = mid) ; failed at mid => the answer is > mid (lo = mid)
            if (ok) hi = mid;
            else lo = mid;
        }
        uint256 minimal = hi;
        console2.log("burn-then-good: gasFloor(guard)", floor);
        console2.log("burn-then-good: minimal tx gas at which think succeeds", minimal);

        // at the minimum the slot IS written (run it for real with exactly that gas)
        uint256 snap = vm.snapshotState();
        _coolAll();
        vm.prank(p);
        (bool done,) = address(chips).call{gas: minimal}(abi.encodeCall(OutguardChips.think, (p, g)));
        assertTrue(done, "succeeds at the minimum");
        (uint8 mask, uint8[3] memory top,,) = chips.getForecasts(p);
        assertEq(mask, 2, "slot 1 written at the minimal gas");
        assertTrue(top[1] <= 3);
        // one gas below the minimum: InsufficientGas, NOT an out-of-gas in the core after the chip ran
        // (the scan covers 128 budgets below the minimum, every one must fail with the named executor error)
        vm.revertToState(snap);
        for (uint256 i = 1; i <= 128; i++) {
            // "first 64 budgets step by 1 gas, the rest by 150" -> reads i -> branch -> i=3 => minimal-3 ; i=100 => minimal-15000
            uint256 gas_ = minimal - i * (i <= 64 ? 1 : 150);
            _assertInsufficient(p, g, gas_);
        }
        console2.log("burn-then-good: floor minus minimal", floor > minimal ? floor - minimal : 0);
        console2.log("burn-then-good: minimal minus floor", minimal > floor ? minimal - floor : 0);
    }

    function _assertInsufficient(address p, uint8 g, uint256 gas_) internal {
        (bool ok, bytes memory ret) = _probeThink(p, g, gas_);
        assertTrue(!ok, "below the minimum must fail");
        assertEq(ret.length, 68, "InsufficientGas(need, have) is 4 + 2 words");
        assertEq(bytes4(ret), GuardBrains.InsufficientGas.selector, "named InsufficientGas");
    }

    // ------------------------------------------------------------------ gas numbers

    function test_gas_thinkAndReveal() public {
        // think with the M0 echo
        address p = player;
        _startChips(chips, p);
        _commit(chips, p, 0);
        _coolAll();
        uint256 g0 = gasleft();
        _think(chips, p, 0);
        uint256 first = g0 - gasleft();
        g0 = gasleft();
        _think(chips, p, 1);
        uint256 second = g0 - gasleft();
        console2.log("think (M0 echo), first of the turn", first);
        console2.log("think (M0 echo), second of the turn", second);

        // reveal with three EncoderM3L learns
        cpu.setFixed(4, FIXED);
        cpu.add(5, 186, 4149);
        cpu.add(6, 186, 4149);
        cpu.setFixed(5, FIXED);
        cpu.setFixed(6, FIXED);
        (OutguardChips c, GuardBrains b) = _mk([address(encM3L), address(encM3L), address(encM3L)], [uint256(4), 5, 6]);
        address q = address(0xD00D);
        _startChips(c, q);
        uint256 revealMax;
        uint256 revealFirst;
        uint256 revealTurns;
        for (uint256 t; t < 5 && _active(c, q); t++) {
            uint8 move = _legalBiased(c, q, 900 + t, 2);
            _commit(c, q, move);
            _thinkAll(c, q);
            vm.roll(vm.getBlockNumber() + 2);
            vm.cool(address(c));
            vm.cool(address(b));
            vm.cool(address(encM3L));
            vm.prank(q);
            g0 = gasleft();
            c.reveal(q, move, SALT);
            uint256 used = g0 - gasleft();
            // "remember the first turn and the largest turn" -> reads t, used, revealMax -> branch
            // -> t=0 => first ; used 410,000 > max 380,000 => new max
            revealTurns++;
            if (t == 0) revealFirst = used;
            if (used > revealMax) revealMax = used;
        }
        console2.log("reveal (3 EncoderM3L learns), first turn", revealFirst);
        console2.log("reveal (3 EncoderM3L learns), max of turns", revealMax);
        console2.log("reveal turns measured", revealTurns);
        // the plain G2 core, same turns, for scale
        OutguardX s = new OutguardX();
        address r2 = address(0xD00E);
        _start(s, r2);
        uint8 mv = _legal(s, r2, 900);
        _commit(s, r2, mv);
        vm.roll(vm.getBlockNumber() + 2);
        vm.cool(address(s));
        vm.prank(r2);
        g0 = gasleft();
        s.reveal(r2, mv, SALT);
        console2.log("reveal, plain OutguardX, first turn", g0 - gasleft());
    }
}

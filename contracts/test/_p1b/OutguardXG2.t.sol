// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";
import {BrainM3L as B} from "../src/BrainM3L.sol";
import {OutguardX} from "../src/OutguardX.sol";
import {OutguardXG2} from "../src/OutguardXG2.sol";
import {MockCPU} from "./mocks/MockCPU.sol";
import {MockBeacon} from "./mocks/MockBeacon.sol";

/// OutguardXG2 against a mock CPU: parity with OutguardRules.resolveWithG2 + BrainM3L.learn, every chip failure mode,
/// the gas floor, and the pins. The mock answers by exact input bytes, so a wrongly built input shows up as a revert.
contract OutguardXG2Test is Test {
    uint256 constant CHIP_ID = 5;
    uint256 constant EVAL_GAS = 10_500_000;
    uint256 constant SETTLE_RESERVE = 700_000;
    bytes32 constant SALT = keccak256("salt");
    address constant IMPL = 0x977f217887E085D298Cb3819cDAD5A0ee35F29B2;

    MockCPU cpu;
    MockBeacon beacon;
    OutguardXG2 game;
    address player = address(0xBEEF);

    function setUp() public {
        vm.roll(1000);
        cpu = new MockCPU(CHIP_ID);
        vm.etch(IMPL, hex"6000"); // stand-in implementation with real (non-empty) code
        beacon = new MockBeacon(IMPL);
        game = _deploy(EVAL_GAS, SETTLE_RESERVE);
        string memory j = vm.readFile("test/vectors/m3l.json");
        bytes[] memory ins = abi.decode(vm.parseJson(j, ".vectors[*].bits_packed"), (bytes[]));
        uint256[] memory outs = abi.decode(vm.parseJson(j, ".vectors[*].out"), (uint256[]));
        cpu.load(ins, outs);
    }

    function _deploy(uint256 evalGas, uint256 reserve) internal returns (OutguardXG2) {
        return new OutguardXG2(address(cpu), address(beacon), CHIP_ID, evalGas, reserve);
    }

    // ------------------------------------------------------------------ helpers

    struct T {
        uint8 move;
        uint256 cb;
        uint256 seed;
        bytes input;
        uint8 b;
        R.State before;
        uint256[3] nb;
        B.Personal pers;
        uint32 runId;
    }

    function _st(OutguardX.Run memory r) internal pure returns (R.State memory s) {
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

    /// OutguardRules.resolve learns INTO the notebook array it is given: always hand it a copy
    function _cp(uint256[3] memory nb) internal pure returns (uint256[3] memory c) {
        c = [nb[0], nb[1], nb[2]];
    }

    function _nb(OutguardXG2 g, address p) internal view returns (uint256[3] memory nb) {
        (uint256 a, uint256 b, uint256 c) = g.getNotebooks(p);
        nb = [a, b, c];
    }

    /// a chip byte for an input the table does not know: legal top and second, conf from the turn
    function _synth(R.State memory s, uint256 salt) internal pure returns (uint8) {
        uint8 mask = R.legalMask(s.room);
        uint8[] memory legal = new uint8[](4);
        uint256 n;
        for (uint8 m; m < 4; m++) {
            if ((mask >> m) & 1 == 1) legal[n++] = m;
        }
        uint256 t = uint256(keccak256(abi.encode(s.turn, s.room, salt)));
        uint8 top = legal[t % n];
        uint8 second = legal[(t / 4 + 1) % n];
        if (second == top) second = legal[(t + 1) % n];
        return top | (second << 2) | uint8((t / 16) % 4) << 4;
    }

    function _legalMove(OutguardXG2 g, address p, uint256 k) internal view returns (uint8) {
        uint8 mask = g.legalMoves(p);
        uint8 n;
        for (uint8 m; m < 4; m++) {
            if ((mask >> m) & 1 == 1) n++;
        }
        uint256 want = k % n;
        for (uint8 m; m < 4; m++) {
            if ((mask >> m) & 1 == 1) {
                if (want == 0) return m;
                want--;
            }
        }
        revert("no legal move");
    }

    /// register the chip's answer for this turn's input (the table's own answer when it has one), commit, mine
    function _prepare(OutguardXG2 g, address p, uint8 move, uint256 k) internal returns (T memory t) {
        return _prepareAs(g, p, p, move, k);
    }

    /// same as _prepare, the commit is sent by `caller` (the player or a session key)
    function _prepareAs(OutguardXG2 g, address p, address caller, uint8 move, uint256 k) internal returns (T memory t) {
        OutguardX.Run memory r = g.getRun(p);
        t.move = move;
        t.runId = r.runId;
        t.before = _st(r);
        t.nb = _nb(g, p);
        t.pers.w = g.getPersonal(p);
        t.input = B.features(t.before, t.nb, t.pers);
        require(t.input.length == 24, "24 bytes");
        (bool known, uint8 b) = cpu.answerOf(t.input);
        if (!known) {
            b = _synth(t.before, k);
            cpu.setAnswer(t.input, b);
        }
        t.b = b;
        t.cb = vm.getBlockNumber();
        vm.prank(caller);
        g.commit(p, keccak256(abi.encode(p, r.runId, r.turn, move, SALT)));
        _arm(t, p);
    }

    /// mine to commitBlock+2 with a known blockhash (call again after a snapshot revert)
    function _arm(T memory t, address p) internal {
        vm.roll(t.cb + 2);
        bytes32 bh = keccak256(abi.encode("bh", t.cb));
        vm.setBlockhash(t.cb + 1, bh);
        t.seed = uint256(keccak256(abi.encode(bh, p, t.runId, t.before.turn)));
    }

    function _reveal(OutguardXG2 g, address p, T memory t) internal {
        vm.prank(p);
        g.reveal(p, t.move, SALT);
    }

    function _stateHash(OutguardXG2 g, address p) internal view returns (bytes32) {
        (bytes32 h, uint40 cb) = g.getCommit(p);
        (uint256 a, uint256 b, uint256 c) = g.getNotebooks(p);
        return keccak256(abi.encode(g.getRun(p), h, cb, a, b, c, g.getPersonal(p)));
    }

    /// the game after the turn equals OutguardRules.resolveWithG2 with the chip byte, and the personal notebooks
    /// equal BrainM3L.learn on the PRE-move state
    function _assertTurn(OutguardXG2 g, address p, T memory t) internal view {
        (R.State memory a, uint256[3] memory nbA,) =
            R.resolveWithG2(t.before, _cp(t.nb), t.move, t.seed, t.b & 3, (t.b >> 2) & 3, (t.b >> 4) & 3);
        OutguardX.Run memory r = g.getRun(p);
        assertEq(keccak256(abi.encode(_st(r))), keccak256(abi.encode(a)), "run state != resolveWithG2");
        assertEq(r.committed, false, "commit cleared");
        uint256[3] memory nb = _nb(g, p);
        assertEq(nb[0], nbA[0], "nb G1");
        assertEq(nb[1], nbA[1], "nb G2");
        assertEq(nb[2], nbA[2], "nb G3");
        B.Personal memory exp = B.learn(t.pers, t.before, t.move);
        uint256[7] memory w = g.getPersonal(p);
        for (uint256 i; i < 7; i++) {
            assertEq(w[i], exp.w[i], "personal word");
        }
    }

    function _playTurn(OutguardXG2 g, address p, uint256 k) internal returns (T memory t) {
        t = _prepare(g, p, _legalMove(g, p, k), k);
        _expectTurnEvent(g, p, t);
        _reveal(g, p, t);
        _assertTurn(g, p, t);
    }

    function _expectTurnEvent(OutguardXG2 g, address p, T memory t) internal {
        (R.State memory a,,) =
            R.resolveWithG2(t.before, _cp(t.nb), t.move, t.seed, t.b & 3, (t.b >> 2) & 3, (t.b >> 4) & 3);
        vm.expectEmit(true, false, false, true, address(g));
        emit OutguardX.TurnResolved(p, t.runId, t.before.turn, t.move, a.status, a.room, a.catches, a.alert, t.seed);
    }

    function _start(OutguardXG2 g, address p) internal {
        vm.prank(p);
        g.startRun(address(0), 0);
    }

    // ------------------------------------------------------------------ parity

    /// (a) the first turn of a fresh wallet is the table's own real-chip vector: input is vector 0's bits, answer 24
    function test_firstTurnUsesRealChipVector() public {
        _start(game, player);
        T memory t = _prepare(game, player, 0, 0);
        // the freshly built input is in the table (the chip's real answer, decimal 24 = top A, second S, conf 1)
        assertEq(t.b, 24, "table answer for the opening state");
        _expectTurnEvent(game, player, t);
        _reveal(game, player, t);
        _assertTurn(game, player, t);
    }

    /// (b) several full runs: every turn equals resolveWithG2 + learn; personal persists across startRun
    function test_parityManyTurnsAndPersonalPersistsAcrossRuns() public {
        uint256 turns;
        for (uint256 run; run < 3; run++) {
            _start(game, player);
            if (run > 0) {
                // startRun did not touch the personal notebooks
                assertEq(keccak256(abi.encode(game.getPersonal(player))), personalBefore, "startRun kept personal");
            }
            for (uint256 k; k < 40; k++) {
                if (game.getRun(player).status != R.ACTIVE) break;
                _playTurn(game, player, uint256(keccak256(abi.encode(run, k))));
                turns++;
            }
            assertTrue(game.getRun(player).status != R.ACTIVE, "run finished");
            personalBefore = keccak256(abi.encode(game.getPersonal(player)));
        }
        assertGt(turns, 6, "played several turns");
        // personal is non-trivial after real play
        uint256[7] memory w = game.getPersonal(player);
        uint256 any;
        for (uint256 i; i < 7; i++) {
            any |= w[i];
        }
        assertTrue(any != 0, "personal learned something");
    }

    bytes32 personalBefore;

    /// (c) notebooks are per wallet
    function test_personalIsPerWallet() public {
        address other = address(0xCAFE);
        _start(game, player);
        _start(game, other);
        _playTurn(game, player, 1);
        uint256[7] memory w = game.getPersonal(other);
        for (uint256 i; i < 7; i++) {
            assertEq(w[i], 0, "other wallet untouched");
        }
        _playTurn(game, other, 2);
        _playTurn(game, player, 3);
    }

    // ------------------------------------------------------------------ chip failure modes

    function _failThenRetry(MockCPU.Mode m, uint8 forced, bytes memory err) internal {
        _start(game, player);
        T memory t = _prepare(game, player, 0, 0);
        bytes32 before = _stateHash(game, player);
        cpu.setMode(m);
        cpu.setForced(forced);
        vm.expectRevert(err);
        _reveal(game, player, t);
        // nothing changed: run, commit, notebooks, personal
        assertEq(_stateHash(game, player), before, "state changed by a failed reveal");
        // the chip comes back: the SAME reveal (same salt, same blocks) now resolves the turn with the chip's answer
        cpu.setMode(MockCPU.Mode.GOOD);
        _expectTurnEvent(game, player, t);
        _reveal(game, player, t);
        _assertTurn(game, player, t);
    }

    function test_cpuReverts() public {
        _failThenRetry(MockCPU.Mode.REVERT, 0, abi.encodeWithSelector(OutguardXG2.ChipUnavailable.selector));
    }

    function test_cpuBurnsAllGas() public {
        _failThenRetry(MockCPU.Mode.BURN, 0, abi.encodeWithSelector(OutguardXG2.ChipUnavailable.selector));
    }

    function test_answerTwoBytes() public {
        _failThenRetry(MockCPU.Mode.TWO_BYTES, 0x18, abi.encodeWithSelector(OutguardXG2.BadChipOutput.selector));
    }

    function test_answerZeroBytes() public {
        _failThenRetry(MockCPU.Mode.ZERO_BYTES, 0x18, abi.encodeWithSelector(OutguardXG2.BadChipOutput.selector));
    }

    function test_answerEmptyReturndata() public {
        _failThenRetry(MockCPU.Mode.EMPTY, 0, abi.encodeWithSelector(OutguardXG2.BadChipOutput.selector));
    }

    function test_answerTrailingWord() public {
        _failThenRetry(MockCPU.Mode.TRAILING, 0x18, abi.encodeWithSelector(OutguardXG2.BadChipOutput.selector));
    }

    function test_answerLength33() public {
        _failThenRetry(MockCPU.Mode.LONG, 0x18, abi.encodeWithSelector(OutguardXG2.BadChipOutput.selector));
    }

    function test_answerWrongOffset() public {
        _failThenRetry(MockCPU.Mode.WRONG_OFFSET, 0, abi.encodeWithSelector(OutguardXG2.BadChipOutput.selector));
    }

    function test_answerNonzeroPadding() public {
        _failThenRetry(MockCPU.Mode.PAD_NONZERO, 0, abi.encodeWithSelector(OutguardXG2.BadChipOutput.selector));
    }

    /// 0x58 = 0x40 | 0x18: the answer of the opening state with bit 6 set (low six bits are legal)
    function test_answerHighBitSet() public {
        _failThenRetry(MockCPU.Mode.FORCED, 0x58, abi.encodeWithSelector(OutguardXG2.BadChipOutput.selector));
        // and bit 7
    }

    function test_answerHighBit7Set() public {
        _failThenRetry(MockCPU.Mode.FORCED, 0x98, abi.encodeWithSelector(OutguardXG2.BadChipOutput.selector));
    }

    /// Hall: legal A(0), S(2), H(3); R(1) is illegal. top=R second=S conf=1
    function test_answerIllegalTop() public {
        _failThenRetry(
            MockCPU.Mode.FORCED, 1 | (2 << 2) | (1 << 4), abi.encodeWithSelector(OutguardXG2.BadChipOutput.selector)
        );
    }

    /// top=A second=R(illegal)
    function test_answerIllegalSecond() public {
        _failThenRetry(
            MockCPU.Mode.FORCED, 0 | (1 << 2) | (1 << 4), abi.encodeWithSelector(OutguardXG2.BadChipOutput.selector)
        );
    }

    /// Hall offers 3 moves, so top == second (S, S) is refused
    function test_answerTopEqualsSecond() public {
        _failThenRetry(
            MockCPU.Mode.FORCED, 2 | (2 << 2) | (1 << 4), abi.encodeWithSelector(OutguardXG2.BadChipOutput.selector)
        );
    }

    /// a well-formed forced byte equal to the table answer resolves like the table (the forced path is not broken)
    function test_forcedWellFormedByteResolves() public {
        _start(game, player);
        T memory t = _prepare(game, player, 0, 0);
        cpu.setMode(MockCPU.Mode.FORCED);
        cpu.setForced(t.b);
        _reveal(game, player, t);
        _assertTurn(game, player, t);
    }

    /// a failed reveal in the MIDDLE of a run leaves a non-empty personal notebook untouched too
    function test_failureMidRunKeepsPersonal() public {
        _start(game, player);
        for (uint256 k; k < 4; k++) {
            _playTurn(game, player, k + 11);
        }
        assertTrue(game.getRun(player).status == R.ACTIVE, "still active");
        T memory t = _prepare(game, player, _legalMove(game, player, 7), 7);
        bytes32 before = _stateHash(game, player);
        cpu.setMode(MockCPU.Mode.REVERT);
        vm.expectRevert(abi.encodeWithSelector(OutguardXG2.ChipUnavailable.selector));
        _reveal(game, player, t);
        assertEq(_stateHash(game, player), before, "mid-run state changed");
        cpu.setMode(MockCPU.Mode.GOOD);
        _reveal(game, player, t);
        _assertTurn(game, player, t);
    }

    // ------------------------------------------------------------------ pins

    function test_pinBeaconImplementationChanged() public {
        _start(game, player);
        T memory t = _prepare(game, player, 0, 0);
        bytes32 before = _stateHash(game, player);
        beacon.setImplementation(address(0xBAD));
        vm.expectRevert(abi.encodeWithSelector(OutguardXG2.PinMismatch.selector));
        _reveal(game, player, t);
        assertEq(_stateHash(game, player), before, "state changed");
        beacon.setImplementation(IMPL);
        _reveal(game, player, t);
        _assertTurn(game, player, t);
    }

    function test_pinProcessorCodeChanged() public {
        _start(game, player);
        T memory t = _prepare(game, player, 0, 0);
        bytes memory good = address(cpu).code;
        bytes32 before = _stateHash(game, player);
        vm.etch(address(cpu), hex"00");
        vm.expectRevert(abi.encodeWithSelector(OutguardXG2.PinMismatch.selector));
        _reveal(game, player, t);
        assertEq(_stateHash(game, player), before, "state changed");
        vm.etch(address(cpu), good);
        _reveal(game, player, t);
        _assertTurn(game, player, t);
    }

    /// same address, different code: a trailing byte that never runs, so the contract still answers the same way
    function test_pinImplementationCodeChanged() public {
        _start(game, player);
        T memory t = _prepare(game, player, 0, 0);
        bytes32 before = _stateHash(game, player);
        vm.etch(IMPL, hex"600000");
        vm.expectRevert(abi.encodeWithSelector(OutguardXG2.PinMismatch.selector));
        _reveal(game, player, t);
        assertEq(_stateHash(game, player), before, "state changed");
        vm.etch(IMPL, hex"6000");
        _reveal(game, player, t);
        _assertTurn(game, player, t);
    }

    /// beacon code changed but implementation() still returns IMPL: only the code-hash pin can catch it
    function test_pinBeaconCodeChanged() public {
        _start(game, player);
        T memory t = _prepare(game, player, 0, 0);
        bytes memory good = address(beacon).code;
        bytes32 before = _stateHash(game, player);
        vm.etch(address(beacon), bytes.concat(good, hex"00"));
        assertEq(beacon.implementation(), IMPL, "mutated beacon must still answer IMPL");
        vm.expectRevert(abi.encodeWithSelector(OutguardXG2.PinMismatch.selector));
        _reveal(game, player, t);
        assertEq(_stateHash(game, player), before, "state changed");
        vm.etch(address(beacon), good);
        _reveal(game, player, t);
        _assertTurn(game, player, t);
    }

    function test_constructorRejectsNoCode() public {
        // implementation without code
        MockBeacon b2 = new MockBeacon(address(0xBAD));
        vm.expectRevert(abi.encodeWithSelector(OutguardXG2.NoCode.selector, address(0xBAD)));
        new OutguardXG2(address(cpu), address(b2), CHIP_ID, EVAL_GAS, SETTLE_RESERVE);
        // beacon that is an EOA
        vm.expectRevert(abi.encodeWithSelector(OutguardXG2.NoCode.selector, address(0xBEEF)));
        new OutguardXG2(address(cpu), address(0xBEEF), CHIP_ID, EVAL_GAS, SETTLE_RESERVE);
        // processor that is an EOA
        vm.expectRevert(abi.encodeWithSelector(OutguardXG2.NoCode.selector, address(0xC0DE)));
        new OutguardXG2(address(0xC0DE), address(beacon), CHIP_ID, EVAL_GAS, SETTLE_RESERVE);
    }

    function test_pinCircuitShapeChanged() public {
        _start(game, player);
        T memory t = _prepare(game, player, 0, 0);
        cpu.setInfo(186, 6, 4150);
        vm.expectRevert(abi.encodeWithSelector(OutguardXG2.PinMismatch.selector));
        _reveal(game, player, t);
        cpu.setInfo(186, 6, 4149);
        _reveal(game, player, t);
        _assertTurn(game, player, t);
    }

    function test_constructorRejectsWrongCircuit() public {
        cpu.setInfo(48, 1, 91);
        vm.expectRevert(abi.encodeWithSelector(OutguardXG2.WrongCircuit.selector));
        _deploy(EVAL_GAS, SETTLE_RESERVE);
    }

    function test_constructorPins() public view {
        assertEq(game.PROC(), address(cpu));
        assertEq(game.PROC_CODEHASH(), address(cpu).codehash);
        assertEq(game.BEACON(), address(beacon));
        assertEq(game.IMPL(), IMPL);
        assertEq(game.IMPL_CODEHASH(), IMPL.codehash);
        assertEq(game.BEACON_CODEHASH(), address(beacon).codehash);
        assertEq(game.CHIP_ID(), CHIP_ID);
        assertEq(game.CHIP_NIN(), 186);
        assertEq(game.CHIP_NOUT(), 6);
        assertEq(game.CHIP_GATES(), 4149);
    }

    // ------------------------------------------------------------------ gas floor

    /// result of one reveal with a given amount of caller gas, on a state that is rolled back afterwards
    function _probe(OutguardXG2 g, T memory t, uint256 callerGas) internal returns (bool ok, bytes memory ret) {
        uint256 id = vm.snapshotState();
        vm.prank(player);
        (ok, ret) = address(g).call{gas: callerGas}(abi.encodeCall(OutguardX.reveal, (player, t.move, SALT)));
        vm.revertToState(id);
        _arm(t, player);
    }

    function _isInsufficient(bytes memory ret) internal pure returns (bool) {
        return ret.length == 68 && bytes4(ret) == OutguardXG2.InsufficientGas.selector;
    }

    /// smallest caller gas for which reveal does not stop with InsufficientGas
    function _boundary(OutguardXG2 g, T memory t) internal returns (uint256 lo) {
        lo = g.gasFloor() - 1; // gas() inside reveal is always below the gas given to it: certainly too little
        (bool ok, bytes memory ret) = _probe(g, t, lo);
        assertTrue(!ok && _isInsufficient(ret), "lo must be insufficient");
        uint256 hi = g.gasFloor() + 3_000_000;
        (ok,) = _probe(g, t, hi);
        assertTrue(ok, "hi must succeed");
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            (ok, ret) = _probe(g, t, mid);
            if (!ok && _isInsufficient(ret)) lo = mid;
            else hi = mid;
        }
        return hi;
    }

    /// gas the mock spends before its gas check (dispatch + 2 cold SLOADs; measured 3000 on a bare call), rounded up
    uint256 constant MOCK_ENTRY = 5000;

    function _floorScenario(OutguardXG2 g) internal {
        _start(g, player);
        T memory t = _prepare(g, player, 0, 0);
        // the child must really receive EVAL_GAS (minus the mock's own dispatch)
        cpu.setWantGas(g.EVAL_GAS() - MOCK_ENTRY);
        uint256 gStar = _boundary(g, t);
        uint256 need = g.gasFloor();

        // just below the floor: InsufficientGas(need, need - 1), exactly (gas() inside reveal is need - 1)
        (bool ok, bytes memory ret) = _probe(g, t, gStar - 1);
        assertTrue(!ok, "below floor reverts");
        assertEq(ret, abi.encodeWithSelector(OutguardXG2.InsufficientGas.selector, need, need - 1), "below: exact args");
        // at the floor: the child received its full EVAL_GAS and the turn resolves
        (ok,) = _probe(g, t, gStar);
        assertTrue(ok, "at floor succeeds");

        // sweep +-50k around the floor: only "resolved with the chip answer" or "reverted, nothing changed"
        bytes32 before = _stateHash(g, player);
        for (uint256 d = 0; d <= 100_000; d += 1000) {
            uint256 cg = gStar - 50_000 + d;
            uint256 id = vm.snapshotState();
            vm.prank(player);
            (ok, ret) = address(g).call{gas: cg}(abi.encodeCall(OutguardX.reveal, (player, t.move, SALT)));
            if (ok) {
                assertGe(cg, gStar, "success below the floor");
                _assertTurn(g, player, t);
            } else {
                assertLt(cg, gStar, "revert at or above the floor");
                assertTrue(_isInsufficient(ret), "revert is not InsufficientGas");
                assertEq(_stateHash(g, player), before, "state changed by a reverting reveal");
            }
            vm.revertToState(id);
            _arm(t, player);
        }
        cpu.setWantGas(0);
    }

    /// prod-like numbers: the settle reserve (700k) dominates 64/63 (EVAL_GAS/63 = 166,667)
    function test_gasFloor_prodNumbers() public {
        assertEq(game.gasFloor(), EVAL_GAS + SETTLE_RESERVE + 200, "floor = eval + reserve + overhead");
        _floorScenario(game);
    }

    /// reserve smaller than EVAL_GAS/63: the 64/63 term rules, a floor without it would starve the child
    function test_gasFloor_sixtyFourSixtyThirdsRules() public {
        OutguardXG2 g = _deploy(63_000_000, 400_000);
        // behaviour first: the boundary search, the exact InsufficientGas args and "the child got its EVAL_GAS at the floor"
        _floorScenario(g);
        // then the formula: forward = ceil(63,000,000 * 64 / 63) = 64,000,000 > settle = 63,400,000
        assertEq(g.gasFloor(), 64_000_000 + 200, "64/63 term");
    }

    /// at the floor, a child that burns ALL its gas still leaves enough to finish the turn
    function test_gasFloor_reserveCoversSettleWhenChipBurnsAllGas() public {
        _start(game, player);
        T memory t = _prepare(game, player, _legalMove(game, player, 0), 0);
        cpu.setMode(MockCPU.Mode.BURN_THEN_GOOD);
        uint256 gStar = _boundary(game, t);
        (bool ok,) = _probe(game, t, gStar);
        assertTrue(ok, "turn 0 settles at the floor after a gas-hungry chip");
        // later turns write more (personal words already warm in slots, richer state): check a mid-run turn too
        cpu.setMode(MockCPU.Mode.GOOD);
        _reveal(game, player, t);
        for (uint256 k; k < 6; k++) {
            _playTurn(game, player, k + 100);
        }
        if (game.getRun(player).status != R.ACTIVE) return;
        T memory u = _prepare(game, player, _legalMove(game, player, 3), 3);
        cpu.setMode(MockCPU.Mode.BURN_THEN_GOOD);
        uint256 g2 = _boundary(game, u);
        (ok,) = _probe(game, u, g2);
        assertTrue(ok, "mid-run turn settles at the floor");
    }

    /// reveal gas of the base logic (chip free): the number SETTLE_RESERVE has to beat
    function test_logSettleGas() public {
        _start(game, player);
        uint256 worst;
        for (uint256 k; k < 30; k++) {
            if (game.getRun(player).status != R.ACTIVE) {
                _start(game, player);
            }
            T memory t = _prepare(game, player, _legalMove(game, player, k * 7 + 1), k);
            // a real transaction starts with every account and slot cold; a test is one big transaction
            vm.cool(address(game));
            vm.cool(address(cpu));
            vm.cool(address(beacon));
            uint256 g0 = gasleft();
            _reveal(game, player, t);
            uint256 used = g0 - gasleft();
            if (used > worst) worst = used;
        }
        console2.log("worst reveal gas with a free mock chip", worst);
        assertLt(worst, SETTLE_RESERVE, "SETTLE_RESERVE must exceed the whole reveal with a free chip");
    }

    // ------------------------------------------------------------------ cold-state SETTLE_RESERVE

    enum Goal {
        AVOID,
        LOCKDOWN,
        CATCH,
        THIRD,
        EXIT,
        TIMEOUT
    }

    uint256 internal worstSettle;

    function _cool() internal {
        vm.cool(address(game));
        vm.cool(address(cpu));
        vm.cool(address(beacon));
    }

    /// one cold reveal with `cg` caller gas on a state that is rolled back afterwards
    function _cprobe(address p, address caller, T memory t, uint256 cg)
        internal
        returns (bool ok, bytes memory ret, bytes32 hAfter)
    {
        uint256 id = vm.snapshotState();
        _cool();
        vm.prank(caller);
        (ok, ret) = address(game).call{gas: cg}(abi.encodeCall(OutguardX.reveal, (p, t.move, SALT)));
        hAfter = _stateHash(game, p);
        vm.revertToState(id);
        _arm(t, p);
    }

    /// smallest caller gas that passes the floor. The floor test happens before the chip call, so the search runs
    /// with a free chip (cheap); the burning chip is then checked at exactly that boundary.
    function _cboundary(address p, address caller, T memory t) internal returns (uint256 lo) {
        cpu.setMode(MockCPU.Mode.GOOD);
        lo = game.gasFloor() - 1;
        (bool ok, bytes memory ret,) = _cprobe(p, caller, t, lo);
        assertTrue(!ok && _isInsufficient(ret), "lo must be insufficient");
        uint256 hi = game.gasFloor() + 3_000_000;
        (ok,,) = _cprobe(p, caller, t, hi);
        assertTrue(ok, "hi must succeed");
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            (ok, ret,) = _cprobe(p, caller, t, mid);
            if (!ok && _isInsufficient(ret)) lo = mid;
            else hi = mid;
        }
        return hi;
    }

    /// the core check: cold, burning chip, caller gas = the floor. Performs the REAL reveal at the floor (the state
    /// advances); the caller then runs _assertTurn. Returns the whole-reveal gas with a free chip (cold).
    function _core(address p, address caller, T memory t, string memory name) internal returns (uint256 used) {
        uint256 gStar = _cboundary(p, caller, t);
        cpu.setMode(MockCPU.Mode.BURN_THEN_GOOD);
        (bool ok,,) = _cprobe(p, caller, t, gStar);
        assertTrue(ok, string.concat(name, ": burning chip + floor gas must settle (reserve too small?)"));
        bytes32 h0 = _stateHash(game, p);
        bytes memory ret;
        bytes32 h1;
        (ok, ret, h1) = _cprobe(p, caller, t, gStar - 1);
        assertTrue(!ok && _isInsufficient(ret), string.concat(name, ": floor-1 must be InsufficientGas"));
        assertEq(h1, h0, string.concat(name, ": floor-1 changed state"));
        // whole reveal with a free chip, cold, same state
        uint256 id = vm.snapshotState();
        cpu.setMode(MockCPU.Mode.GOOD);
        _cool();
        vm.prank(caller);
        uint256 g0 = gasleft();
        game.reveal(p, t.move, SALT);
        used = g0 - gasleft();
        vm.revertToState(id);
        _arm(t, p);
        console2.log(string.concat(name, " settle gas"), used, "reserve", SETTLE_RESERVE);
        assertLt(used, SETTLE_RESERVE, string.concat(name, ": free-chip reveal exceeds reserve"));
        if (used > worstSettle) worstSettle = used;
        // the real thing
        cpu.setMode(MockCPU.Mode.BURN_THEN_GOOD);
        _cool();
        vm.prank(caller);
        (ok,) = address(game).call{gas: gStar}(abi.encodeCall(OutguardX.reveal, (p, t.move, SALT)));
        assertTrue(ok, string.concat(name, ": real reveal at the floor"));
        cpu.setMode(MockCPU.Mode.GOOD);
    }

    function _hit(Goal gl, R.State memory s, R.State memory a) internal pure returns (bool) {
        if (gl == Goal.LOCKDOWN) return a.status == R.ACTIVE && s.alert < 3 && a.alert == 3;
        if (gl == Goal.CATCH) return a.status == R.ACTIVE && s.catches < 2 && a.catches == s.catches + 1;
        if (gl == Goal.THIRD) return a.status == R.CAUGHT && a.catches == 3;
        if (gl == Goal.EXIT) return a.status == R.ESCAPED;
        if (gl == Goal.TIMEOUT) return a.status == R.TIMEOUT;
        return false;
    }

    /// steering score for turns that are not the target. `want` = bitmask of personal words still to cover.
    function _soft(Goal gl, R.State memory s, R.State memory a, uint8 move, uint256 want)
        internal
        pure
        returns (uint256 sc)
    {
        if (a.status != R.ACTIVE) return 0;
        sc = 1;
        if (want != 0) {
            if (move < 2 && want & 1 != 0) sc += 2;
            if (a.room <= 7 && (want >> (2 + (a.room >> 1))) & 1 != 0) sc += 4;
        } else if (gl == Goal.CATCH || gl == Goal.THIRD) {
            if (a.catches > s.catches) sc += 2;
        } else if (gl == Goal.LOCKDOWN) {
            if (a.alert > s.alert) sc += 2;
            if (a.catches == s.catches) sc += 1;
        } else if (a.catches == s.catches) {
            sc += 2;
        }
    }

    struct Pick {
        bool found;
        bool disc; // chip result differs from the M0 result
        uint8 move;
        uint8 b;
    }

    /// search every legal move x every legal chip byte on the predicted state (bounded: 4 x 64)
    function _pick(address p, Goal gl, bool wantHit, uint256 want, uint256 k) internal view returns (Pick memory out) {
        OutguardX.Run memory r = game.getRun(p);
        R.State memory s = _st(r);
        uint256[3] memory nb = _nb(game, p);
        uint256 seed = uint256(keccak256(abi.encode(keccak256(abi.encode("bh", block.number)), p, r.runId, s.turn)));
        uint8 mask = game.legalMoves(p);
        uint8 lm = R.legalMask(s.room);
        uint256[] memory cand = new uint256[](256);
        uint256 n;
        uint256 best;
        for (uint8 m; m < 4; m++) {
            if ((mask >> m) & 1 == 0) continue;
            (R.State memory o0, uint256[3] memory nb0,) = R.resolve(s, _cp(nb), m, seed);
            bytes32 h0 = keccak256(abi.encode(o0, nb0));
            for (uint8 b; b < 64; b++) {
                if (!_validByte(lm, b)) continue;
                (R.State memory a, uint256[3] memory nbA,) =
                    R.resolveWithG2(s, _cp(nb), m, seed, b & 3, (b >> 2) & 3, (b >> 4) & 3);
                bool d = keccak256(abi.encode(a, nbA)) != h0;
                uint256 sc = wantHit ? (_hit(gl, s, a) ? 2 : 0) : _soft(gl, s, a, m, want);
                if (sc == 0) continue;
                sc = sc * 2 + (d ? 1 : 0);
                if (sc < best) continue;
                if (sc > best) {
                    best = sc;
                    n = 0;
                }
                cand[n++] = (uint256(d ? 1 : 0) << 16) | (uint256(m) << 8) | b;
            }
        }
        if (n == 0) return out;
        uint256 c = cand[k % n];
        out = Pick(true, (c >> 16) & 1 == 1, uint8(c >> 8), uint8(c));
    }

    function _validByte(uint8 lm, uint8 b) internal pure returns (bool) {
        uint8 top = b & 3;
        uint8 second = (b >> 2) & 3;
        if ((lm >> top) & 1 == 0 || (lm >> second) & 1 == 0) return false;
        uint256 pc;
        for (uint8 x = lm; x != 0; x &= x - 1) {
            pc++;
        }
        return !(top == second && pc >= 2);
    }

    function _chipPrep(address p, address caller, Pick memory pk) internal returns (T memory t) {
        t = _prepareAs(game, p, caller, pk.move, 0);
        cpu.setAnswer(t.input, pk.b);
        t.b = pk.b;
    }

    /// find the target on fresh players (steering the non-target turns), run the core check on it
    function _hunt(Goal gl, string memory name, uint256 salt) internal {
        for (uint256 att; att < 16; att++) {
            address p = address(uint160(0xD000 + salt * 100 + att));
            _start(game, p);
            for (uint256 i; i < 26; i++) {
                if (game.getRun(p).status != R.ACTIVE) break;
                uint256 k = i + att * 3;
                Pick memory pk = _pick(p, gl, true, 0, k);
                if (pk.found) {
                    T memory t = _chipPrep(p, p, pk);
                    uint256 used = _core(p, p, t, name);
                    _assertTurn(game, p, t);
                    assertTrue(_hit(gl, t.before, _st(game.getRun(p))), string.concat(name, ": target not reached"));
                    console2.log(
                        string.concat(name, " reached on attempt ", vm.toString(att), " turn ", vm.toString(i))
                    );
                    console2.log(string.concat(name, " M0-discriminating: ", pk.disc ? "yes" : "no"));
                    assertGt(used, 0);
                    return;
                }
                pk = _pick(p, gl, false, 0, k);
                if (!pk.found) break;
                T memory u = _chipPrep(p, p, pk);
                _reveal(game, p, u);
                _assertTurn(game, p, u);
            }
        }
        fail(string.concat(name, ": target not found in 16 fresh runs"));
    }

    function test_coldReserve_allWordsFirstWrite() public {
        bool[7] memory covered;
        uint256 ncov;
        uint256 checks;
        uint256 discN;
        for (uint256 att; att < 8 && ncov < 7; att++) {
            address p = address(uint160(0xC100 + att));
            _start(game, p);
            for (uint256 i; i < 26 && ncov < 7; i++) {
                if (game.getRun(p).status != R.ACTIVE) break;
                uint256 want;
                for (uint256 w; w < 7; w++) {
                    if (!covered[w]) want |= 1 << w;
                }
                Pick memory pk = _pick(p, Goal.AVOID, false, want, i + att);
                if (!pk.found) break;
                T memory t = _chipPrep(p, p, pk);
                bool[7] memory fw = _firstWrites(t);
                bool any;
                for (uint256 w; w < 7; w++) {
                    any = any || fw[w];
                }
                if (any) {
                    _core(p, p, t, "allWordsFirstWrite");
                    checks++;
                    if (pk.disc) discN++;
                    for (uint256 w; w < 7; w++) {
                        if (fw[w] && !covered[w]) {
                            covered[w] = true;
                            ncov++;
                        }
                    }
                } else {
                    _reveal(game, p, t);
                }
                _assertTurn(game, p, t);
            }
        }
        console2.log("allWordsFirstWrite: words covered", ncov, "floor checks", checks);
        console2.log("allWordsFirstWrite: M0-discriminating checks", discN);
        assertEq(ncov, 7, "all 7 personal words must see a 0->nonzero write at the floor");
        console2.log("allWordsFirstWrite max settle gas", worstSettle, "reserve", SETTLE_RESERVE);
    }

    /// which personal words this turn writes from zero
    function _firstWrites(T memory t) internal pure returns (bool[7] memory fw) {
        uint256[3] memory c = B.pctx(t.before);
        uint256[3] memory base = [uint256(0), 2, 6];
        for (uint256 k; k < 3; k++) {
            uint256 wi = base[k] + (c[k] >> 5);
            if (t.pers.w[wi] == 0) fw[wi] = true;
        }
    }

    function test_coldReserve_lockdown() public {
        _hunt(Goal.LOCKDOWN, "lockdown", 1);
    }

    function test_coldReserve_catch() public {
        _hunt(Goal.CATCH, "catch", 2);
    }

    function test_coldReserve_thirdCatch() public {
        _hunt(Goal.THIRD, "thirdCatch", 3);
    }

    function test_coldReserve_exit() public {
        _hunt(Goal.EXIT, "exit", 4);
    }

    function test_coldReserve_timeout() public {
        _hunt(Goal.TIMEOUT, "timeout", 5);
    }

    function test_coldReserve_sessionKey() public {
        address p = address(0xE001);
        address key = address(0x5E55);
        vm.prank(p);
        game.startRun(key, uint40(block.number + 100_000));
        uint256 discN;
        for (uint256 i; i < 6; i++) {
            Pick memory pk = _pick(p, Goal.AVOID, false, 0, i);
            assertTrue(pk.found, "session key: a live move exists");
            T memory t = _chipPrep(p, key, pk);
            if (i == 0 || i == 5) {
                _core(p, key, t, "sessionKey");
                if (pk.disc) discN++;
            } else {
                vm.prank(key);
                game.reveal(p, t.move, SALT);
            }
            _assertTurn(game, p, t);
        }
        console2.log("sessionKey: M0-discriminating checks", discN);
    }
}

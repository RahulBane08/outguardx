// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {console2} from "forge-std/Test.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";
import {BrainM3L as B} from "../src/BrainM3L.sol";
import {OutguardBrains} from "../src/OutguardBrains.sol";
import {ChipCall} from "../src/ChipCall.sol";
import {IOutguardEngine} from "../src/IOutguardEngine.sol";
import {IRescueRun} from "../src/IOutguardRescue.sol";
import {BrainsFixture} from "./OutguardBrains.t.sol";
import {MockCPU} from "./mocks/MockCPU.sol";
import {EchoCPU, EchoEncA, EchoEncB, EchoEncC, EchoEncD, KnobEnc} from "./mocks/ChipMocks.sol";
import {ChipsDiffEngine} from "./OutguardChipsDiff.t.sol";
import {ridOf, turnOf, prevRun} from "./RunIdOf.sol";

// ====================================================================================================
// EchoCPU + echo encoders: the guards reproduce M0 (shift 0), so notebooks and sets can be told apart
// ====================================================================================================
contract OutguardBrainsEchoTest is BrainsFixture {
    EchoCPU internal cpu;
    address internal encA;
    address internal encB;
    address internal encC;
    address internal encD;
    uint16 internal setA;
    uint16 internal setB;
    uint16 internal setC;
    uint16 internal edA;
    uint16 internal edB;
    uint16 internal edC;
    bytes32 internal constant LAY1 = keccak256("Echo.personal.v1");
    bytes32 internal constant LAY2 = keccak256("Echo.personal.v2");
    bytes32 internal constant LAY3 = keccak256("Echo.personal.v3");

    function setUp() public {
        cpu = new EchoCPU();
        cpu.add(1, 8, 100);
        cpu.add(2, 8, 100);
        cpu.add(3, 8, 100);
        _fixtureBase(address(cpu));
        encA = address(new EchoEncA());
        encB = address(new EchoEncB());
        encC = address(new EchoEncC());
        encD = address(new EchoEncD());
        setA = _addSet([uint256(1), 2, 3], [encA, encA, encA], EVAL_GAS);
        setB = _addSet([uint256(1), 2, 3], [encD, encD, encD], EVAL_GAS);
        setC = _addSet([uint256(1), 2, 3], [encC, encC, encC], EVAL_GAS);
        edA = _addChipsEdition(setA);
        edB = _addChipsEdition(setB);
        edC = _addChipsEdition(setC);
    }

    function _word(address p, bytes32 lay, uint256 idx) internal view returns (uint256) {
        return brains.personalWord(p, lay, idx);
    }

    function _turn(address p) internal returns (uint8 mv) {
        _thinkAll(p);
        mv = _firstLegal(p);
        _commit(p, mv);
        _reveal(p, mv);
    }

    /// learn writes exactly [w0 + inc, w1 + 1, w2 + move + 1] at the encoder's slots 10, 11, 12 of the player's ONE
    /// notebook for this layout (the three guards share it, so ONE learn, not three), and nothing anywhere else
    function test_learn_writesOnlyTheNamedSlots_onceNotPerGuard() public {
        address p = _fresh(edA);
        uint8 mv = _turn(p);
        assertEq(_word(p, LAY1, 10), 1, "w0 += inc, once");
        assertEq(_word(p, LAY1, 11), 1, "w1 += 1, once");
        assertEq(_word(p, LAY1, 12), uint256(mv) + 1, "w2 += move + 1, once");
        for (uint256 k; k < 20; k++) {
            if (k >= 10 && k <= 12) continue;
            assertEq(_word(p, LAY1, k), 0, "no other word is touched");
        }
        assertEq(_word(p, LAY2, 10), 0, "another layout is untouched");
        assertEq(_word(p, LAY3, 10), 0, "another layout is untouched");
    }

    /// which guards learn for each layout pattern of a set: one learn per DISTINCT layout. Echo A = v1 (+1), C = v2
    /// (+100), D = v3 (+10): the word at slot 10 of a layout is its inc times the number of learns
    function test_learn_oncePerDistinctLayout_patterns() public {
        // (A, A, C): guard 1 repeats guard 0's layout, guard 2 is new
        _patternRun([encA, encA, encC], 1, 100, 0);
        // (A, C, C): guard 2 repeats guard 1's layout
        _patternRun([encA, encC, encC], 1, 100, 0);
        // (A, C, A): guard 2 repeats guard 0's layout (not the one right before it)
        _patternRun([encA, encC, encA], 1, 100, 0);
        // (A, C, D): three layouts, three learns
        _patternRun([encA, encC, encD], 1, 100, 10);
        // (A, A, A): one learn
        _patternRun([encA, encA, encA], 1, 0, 0);
    }

    function _patternRun(address[3] memory encs, uint256 want1, uint256 want2, uint256 want3) internal {
        uint256 snap = vm.snapshotState();
        uint16 s = _addSet([uint256(1), 2, 3], encs, EVAL_GAS);
        address p = _fresh(_addChipsEdition(s));
        _turn(p);
        assertEq(_word(p, LAY1, 10), want1, "layout v1 learns");
        assertEq(_word(p, LAY2, 10), want2, "layout v2 learns");
        assertEq(_word(p, LAY3, 10), want3, "layout v3 learns");
        vm.revertToState(snap);
    }

    /// guards or sets that share a layoutId but not the encoder code (or not the learning policy) are refused, in
    /// either order, within a set or across sets; the failed addSet leaves no trace (the registry is rolled back)
    function test_layoutConflict_codehash_withinSetAndAcrossSets() public {
        uint256[3] memory ids = [uint256(1), 2, 3];
        uint256[3] memory gs = [EVAL_GAS, EVAL_GAS, EVAL_GAS];
        bytes32[3] memory nls = _nls(ids);
        // within one set: A then B on layout v1 (either order)
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.LayoutConflict.selector, LAY1));
        brains.addSet(ids, [encA, encB, encA], gs, nls);
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.LayoutConflict.selector, LAY1));
        brains.addSet(ids, [encB, encB, encA], gs, nls);
        // across sets: setA (encA) already holds v1, so a set with encB on v1 is refused ...
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.LayoutConflict.selector, LAY1));
        brains.addSet(ids, [encB, encB, encB], gs, nls);
        // ... and the refused set left nothing behind: the set count did not move and v1 still belongs to A
        uint256 n = brains.setCount();
        (bool used,, bytes32 ch) = brains.layoutRecord(LAY1);
        assertTrue(used);
        assertEq(ch, encA.codehash, "v1 is still A's");
        // the same code on the same layout is fine (setA2), and so is a new layout with other code (setB did that)
        brains.addSet(ids, [encA, encA, encA], gs, nls);
        assertEq(brains.setCount(), n + 1);
        (used,, ch) = brains.layoutRecord(LAY3);
        assertTrue(used);
        assertEq(ch, encD.codehash);
    }

    /// same layout, same code, other learning policy: refused (the knob encoder lets the policy id change)
    function test_layoutConflict_learningPolicy() public {
        KnobEnc k1 = new KnobEnc();
        KnobEnc k2 = new KnobEnc();
        k1.set(8, keccak256("Knob.input.v1"), keccak256("Knob.personal.v9"), keccak256("Knob.learn.v1"));
        k2.set(8, keccak256("Knob.input.v1"), keccak256("Knob.personal.v9"), keccak256("Knob.learn.v2"));
        uint256[3] memory ids = [uint256(1), 2, 3];
        uint256[3] memory gs = [EVAL_GAS, EVAL_GAS, EVAL_GAS];
        assertEq(address(k1).codehash, address(k2).codehash, "same code");
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.LayoutConflict.selector, keccak256("Knob.personal.v9")));
        brains.addSet(ids, [address(k1), address(k1), address(k2)], gs, _nls(ids));
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.LayoutConflict.selector, keccak256("Knob.personal.v9")));
        brains.addSet(ids, [address(k2), address(k1), address(k1)], gs, _nls(ids));
        brains.addSet(ids, [address(k1), address(k1), address(k1)], gs, _nls(ids));
        // a later set that reuses the layout with the OTHER policy is refused as well
        vm.expectRevert(abi.encodeWithSelector(OutguardBrains.LayoutConflict.selector, keccak256("Knob.personal.v9")));
        brains.addSet(ids, [address(k2), address(k2), address(k2)], gs, _nls(ids));
    }

    /// same layout shared across sets (a new set keeps what the guards learned); a new layout starts blank
    function test_notebook_sameLayoutShared_newLayoutBlank() public {
        address p = _fresh(edA);
        _turn(p); // set A: +1
        assertEq(_word(p, LAY1, 10), 1);
        // forfeit, then a new run on another set that uses the same layout and code (A again): continues from 1, +1
        _commit(p, 0);
        vm.roll(vm.getBlockNumber() + 201);
        game.forfeit(p, ridOf(address(game), p));
        uint16 setA2 = _addSet([uint256(1), 2, 3], [encA, encA, encA], EVAL_GAS);
        _startOn(p, _addChipsEdition(setA2));
        _turn(p);
        assertEq(_word(p, LAY1, 10), 2, "set A2 shares layout v1: 1 + 1");
        assertEq(_word(p, LAY2, 10), 0, "layout v2 still blank");
        _commit(p, 0);
        vm.roll(vm.getBlockNumber() + 201);
        game.forfeit(p, ridOf(address(game), p));
        _startOn(p, edC);
        _turn(p);
        assertEq(_word(p, LAY2, 10), 100, "set C is a new layout: starts blank");
        assertEq(_word(p, LAY1, 10), 2, "layout v1 untouched by set C");
        assertEq(_word(p, LAY3, 10), 0, "layout v3 (set B) never played");
        // another player's notebooks are separate
        assertEq(_word(address(0x1234), LAY1, 10), 0);
    }

    /// two sets answer differently for the same state (shift 0 vs 1 on conf): the run is locked to ITS edition's set
    function test_set_runUsesItsEditionsSet() public {
        address a = _fresh(edA);
        address b = _fresh(edB);
        _thinkAll(a);
        _thinkAll(b);
        (, IOutguardEngine.Forecasts memory fa) = _fc(a);
        (, IOutguardEngine.Forecasts memory fb) = _fc(b);
        for (uint8 g; g < 3; g++) {
            assertEq(fa.top[g], fb.top[g], "same M0 move");
            assertEq((fa.conf[g] + 1) & 3, fb.conf[g], "set B shifts conf by 1");
        }
        // closing a set does not touch the run already on it
        brains.setSetOpen(setA, false);
        uint8 mv = _firstLegal(a);
        _commit(a, mv);
        _reveal(a, mv);
        assertEq(_word(a, LAY1, 10), 1, "run on a closed set still learns");
    }

    // ------------------------------------------------------------------ 63/64: burn all evalGas, still settle

    function _coolAll() internal {
        vm.cool(address(game));
        vm.cool(address(engine));
        vm.cool(address(brains));
        vm.cool(brainsImpl);
        vm.cool(address(cpu));
        vm.cool(address(beacon));
        vm.cool(IMPL);
        vm.cool(encA);
    }

    function _probeThink(address p, uint8 g, uint256 gas_) internal returns (bool ok, bytes memory ret) {
        uint256 id = vm.snapshotState();
        _coolAll();
        vm.prank(p);
        (ok, ret) = address(brains).call{gas: gas_}(abi.encodeCall(OutguardBrains.think, (p, g, ridOf(address(game), p), turnOf(address(game), p))));
        vm.revertToState(id);
    }

    function test_gas_burnAllEvalGasThenGood_minimalGasAndNamedFailure() public {
        address p = _fresh(edA);
        uint8 g = 1;
        _commit(p, 0);
        cpu.setBurn(2, true); // guard 1's chip burns (almost) all of its evalGas, then still answers
        uint256 floor = brains.gasFloor(setA, g);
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
        console2.log("burn-then-good: minimal tx gas at which think succeeds (through the proxy)", minimal);
        // at the minimum the slot IS written
        uint256 snap = vm.snapshotState();
        _coolAll();
        vm.prank(p);
        (bool done,) = address(brains).call{gas: minimal}(abi.encodeCall(OutguardBrains.think, (p, g, ridOf(address(game), p), turnOf(address(game), p))));
        assertTrue(done, "succeeds at the minimum");
        (uint8 mask,) = _fc(p);
        assertEq(mask, 2, "slot 1 written at the minimal gas");
        // below the minimum: InsufficientGas, NOT an out-of-gas in the Brains after the chip ran
        vm.revertToState(snap);
        for (uint256 i = 1; i <= 100; i++) {
            // "first 64 budgets step by 1 gas, the rest by 150" -> reads i -> branch -> i=3 => minimal-3 ; i=100 => minimal-5,400
            uint256 gas_ = minimal - i * (i <= 64 ? 1 : 150);
            (bool ok2, bytes memory ret) = _probeThink(p, g, gas_);
            assertTrue(!ok2, "below the minimum must fail");
            assertEq(ret.length, 68, "InsufficientGas(need, have) is 4 + 2 words");
            assertEq(bytes4(ret), ChipCall.InsufficientGas.selector, "named InsufficientGas");
        }
        console2.log("burn-then-good: minimal minus floor", minimal > floor ? minimal - floor : 0);
    }

    // ------------------------------------------------------------------ gas numbers

    function test_gas_thinkAndReveal_numbers() public {
        address p = _fresh(edA);
        _commit(p, 0);
        _coolAll();
        uint256 g0 = gasleft();
        _think(p, 0);
        console2.log("think (M0 echo), first of the turn", g0 - gasleft());
        g0 = gasleft();
        _think(p, 1);
        console2.log("think (M0 echo), second of the turn", g0 - gasleft());
        _think(p, 2);
        vm.roll(vm.getBlockNumber() + 2);
        _coolAll();
        vm.prank(p);
        g0 = gasleft();
        game.reveal(p, 0, SALT);
        console2.log("reveal (chips, 1 echo learn), first turn", g0 - gasleft());
    }
}

// ====================================================================================================
// Real EncoderM3L x3 with FIXED chip answers: reveal gas with the heavy learner, and learn == BrainM3L
// ====================================================================================================
contract OutguardBrainsM3LTest is BrainsFixture {
    EchoCPU internal cpu;
    uint16 internal ed;
    uint8 constant FIXED = 0 | (2 << 2) | (1 << 4);

    function setUp() public {
        cpu = new EchoCPU();
        for (uint256 id = 4; id <= 6; id++) {
            cpu.add(id, 186, 4149);
            cpu.setFixed(id, FIXED);
        }
        _fixtureBase(address(cpu));
        ed = _addChipsEdition(_addSet([uint256(4), 5, 6], [address(encM3L), address(encM3L), address(encM3L)], EVAL_GAS));
    }

    /// every turn of a run: the player's ONE personal notebook equals BrainM3L.learn applied once to the PRE-move state
    /// (all 7 words, so nothing else is written and the three guards did not learn three times)
    function test_learnEqualsBrainM3L_overARun() public {
        address p = _fresh(ed);
        bytes32 lay = keccak256("BrainM3L.personal.v1");
        B.Personal memory model;
        uint256 revealMax;
        for (uint256 t; t < 6 && game.legalMoves(p) != 0; t++) {
            IOutguardEngine.Snapshot memory pre = engine.snapshot(p);
            uint8 mask = game.legalMoves(p);
            uint8 mv = uint8((t + 1) % 4);
            while ((mask >> mv) & 1 == 0) mv = (mv + 1) % 4;
            _thinkAll(p);
            _commit(p, mv);
            vm.roll(vm.getBlockNumber() + 2);
            vm.cool(address(game));
            vm.cool(address(brains));
            vm.cool(address(encM3L));
            vm.prank(p);
            uint256 g0 = gasleft();
            game.reveal(p, mv, SALT);
            uint256 used = g0 - gasleft();
            // "remember the largest reveal" -> reads used, revealMax -> branch -> 410,000 > 380,000 => new max
            if (used > revealMax) revealMax = used;
            model = B.learn(model, pre.s, mv);
            for (uint256 k; k < 7; k++) {
                assertEq(
                    brains.personalWord(p, lay, k),
                    model.w[k],
                    string.concat("turn ", vm.toString(t), " word ", vm.toString(k))
                );
            }
        }
        assertGt(revealMax, 0, "turns were played");
        console2.log("reveal (1 EncoderM3L learn, shared notebook), max of turns", revealMax);
    }
}

// ====================================================================================================
// Real M3-L chip table (m3l.json): the opening state's input is in the table, answer 24
// ====================================================================================================
contract OutguardBrainsRealChipTest is BrainsFixture {
    MockCPU internal real;
    uint16 internal ed;

    function setUp() public {
        real = new MockCPU(5);
        string memory j = vm.readFile("test/vectors/m3l.json");
        bytes[] memory ins = abi.decode(vm.parseJson(j, ".vectors[*].bits_packed"), (bytes[]));
        uint256[] memory outs = abi.decode(vm.parseJson(j, ".vectors[*].out"), (uint256[]));
        real.load(ins, outs);
        _fixtureBase(address(real));
        ed = _addChipsEdition(_addSet([uint256(5), 5, 5], [address(encM3L), address(encM3L), address(encM3L)], EVAL_GAS));
    }

    /// the opening state's chip input (built by the V2 encoder through the real Engine snapshot) is vector 0 of the
    /// real chip; every guard answers 24 = A, S, conf 1
    function test_opening_realChipVector() public {
        address p = _fresh(ed);
        _thinkAll(p);
        (uint8 mask, IOutguardEngine.Forecasts memory f) = _fc(p);
        assertEq(mask, 7);
        for (uint8 g; g < 3; g++) {
            assertEq(f.top[g] | (f.second[g] << 2) | (f.conf[g] << 4), 24, "table answer");
        }
        _commit(p, 0);
        _reveal(p, 0);
        assertEq(game.getRun(p).turn, 1);
    }
}

// ====================================================================================================
// Chips with M0-echo guards == the house game, turn by turn (same seed injected into both)
// ====================================================================================================
contract OutguardBrainsEchoDiffTest is BrainsFixture {
    EchoCPU internal cpu;
    ChipsDiffEngine internal dEngine;
    uint16 internal edChips;

    function _newEngineImpl() internal override returns (address) {
        return address(new ChipsDiffEngine());
    }

    function setUp() public {
        cpu = new EchoCPU();
        cpu.add(1, 8, 100);
        cpu.add(2, 8, 100);
        cpu.add(3, 8, 100);
        _fixtureBase(address(cpu));
        dEngine = ChipsDiffEngine(address(engine));
        address e = address(new EchoEncA());
        edChips = _addChipsEdition(_addSet([uint256(1), 2, 3], [e, e, e], EVAL_GAS));
    }

    /// top == second is refused in every decision room (all offer 3+ legal moves on the house map)
    function test_think_topEqualsSecond_byLegalCount() public {
        uint256 seen2;
        uint256 seen3;
        uint256 seen1;
        for (uint8 room; room < 8; room++) {
            uint8 mask = R.legalMask(room);
            uint256 n;
            for (uint8 m; m < 4; m++) {
                if ((mask >> m) & 1 == 1) n++;
            }
            if (n == 0) continue;
            uint8 only = 0;
            while ((mask >> only) & 1 == 0) only++;
            address p = _fresh(edChips);
            R.State memory st = engine.snapshot(p).s;
            st.room = room;
            dEngine.setRunState(p, st);
            cpu.setFixed(1, only | (only << 2) | (1 << 4));
            if (n >= 2) {
                vm.expectRevert(abi.encodeWithSelector(ChipCall.BadChipOutput.selector));
                vm.prank(p);
                brains.think(p, 0, ridOf(address(game), p), turnOf(address(game), p));
                if (n == 2) seen2++;
                else seen3++;
            } else {
                vm.prank(p);
                brains.think(p, 0, ridOf(address(game), p), turnOf(address(game), p));
                seen1++;
            }
        }
        assertGt(seen3 + seen2, 0, "a room with 2+ legal moves was checked (refused)");
        // on the house map every decision room (0..7) offers 3+ legal moves: the ">= 2" bound itself cannot be probed
        // (">= 1/2/3" are equivalent here); what is pinned is that EVERY decision room refuses top == second
        assertEq(seen1 + seen2, 0, "map assumption: no decision room with 1 or 2 legal moves");
        assertEq(seen3, 8, "all 8 decision rooms refuse top == second");
    }

    /// the house game (edition 0, M0 brain) and a chips game whose guards echo M0 must produce the SAME world, move for
    /// move, over several runs: states, shared notebooks. (Both get the same injected seed each turn.)
    function test_chipsEchoEqualsHouse_multiRun() public {
        address h = address(0xA1);
        address c = address(0xA2);
        uint256 turns;
        for (uint256 run; run < 4; run++) {
            _startOn(h, 0);
            _startOn(c, edChips);
            for (uint256 t; t < 24; t++) {
                uint8 mask = game.legalMoves(h);
                if (mask == 0) break;
                assertEq(game.legalMoves(c), mask, "same legal moves");
                uint8 mv = uint8((t + run) % 4);
                while ((mask >> mv) & 1 == 0) mv = (mv + 1) % 4;
                dEngine.setForcedSeed(uint256(keccak256(abi.encode(run, t))));
                _commit(h, mv);
                _thinkAll(c);
                _commit(c, mv);
                vm.roll(vm.getBlockNumber() + 2);
                vm.prank(h);
                game.reveal(h, mv, SALT);
                vm.prank(c);
                game.reveal(c, mv, SALT);
                IOutguardEngine.Snapshot memory a = engine.snapshot(h);
                IOutguardEngine.Snapshot memory b = engine.snapshot(c);
                assertEq(keccak256(abi.encode(a.s)), keccak256(abi.encode(b.s)), "same state");
                assertEq(keccak256(abi.encode(a.nb)), keccak256(abi.encode(b.nb)), "same shared notebooks");
                assertEq(a.last6, b.last6);
                turns++;
            }
            if (game.legalMoves(h) != 0) {
                // an unfinished run (24 turns max, so this is only an early break): nothing to do
            }
        }
        assertGt(turns, 20, "turns compared");
    }
}

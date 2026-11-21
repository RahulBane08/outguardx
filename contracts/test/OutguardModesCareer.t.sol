// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, stdError} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";
import {OutguardEngine} from "../src/OutguardEngine.sol";
import {IOutguardEngine} from "../src/IOutguardEngine.sol";

/// Production Engine with ONE test-only deviation: the Medium / Hard fade policy can be set per test (the constant table is the real
/// production one until setPolicy is called). Easy is never overridden (frozen: Easy = NONE, asserted).
contract ModesEngine is OutguardEngine {
    bool internal over;
    uint8 internal polM;
    uint8 internal polH;

    function setPolicy(uint8 m, uint8 h) external {
        over = true;
        polM = m;
        polH = h;
    }

    function fadePolicy(uint8 pm) public view override returns (uint8) {
        if (!over || pm == 0) return super.fadePolicy(pm);
        return pm == 1 ? polM : polH;
    }
}

/// S6c: Engine storage + lazy fade per play mode, replayed against the S6a vectors (sim/export_modes_vectors.py, modes_career.json /
/// modes_fade.json). This test contract IS the Kernel of the Engine (it can call every writer). House edition (execMode 0), so no Brains.
///   C1  every career row: epoch / lastEpoch words, effective notebooks at run START and END, stored words at END == sim.
///       Policy matrix: Easy NONE x Medium/Hard ANY (the 27-combo matrix restricted by r17) on a harness engine, plus the FROZEN production
///       table {Easy NONE, Medium SOFT, Hard FULL} on the unmodified Engine.
///   C2  (Codex r17) the same moves replayed through an independent model (Rules.resolveModes called directly + a naive per-counter fade):
///       world state, shown guard, notebooks, stamps after EVERY turn and at run END.
///   C3  stamp / epoch bits never inside the payload mask.   C4  epoch bump at START (zero-turn, forfeit, resume).
contract OutguardModesCareerTest is Test {
    bytes32 internal constant BASE = 0xe9a90263238fa7a85f776beaec685b28a00b6f8d89e205836565944578943d00;

    string internal cj;
    string internal fj;
    ModesEngine internal harness; // policy settable
    ModesEngine internal prod; // production policy table (setPolicy never called)
    IOutguardEngine.Forecasts internal none;

    uint256 internal skippedEasyPolicy;
    uint256 internal playedCareers;
    uint256 internal playedRuns;

    function setUp() public {
        cj = vm.readFile("test/vectors/modes_career.json");
        fj = vm.readFile("test/vectors/modes_fade.json");
        harness = _deploy();
        prod = _deploy();
    }

    function _deploy() internal returns (ModesEngine e) {
        address impl = address(new ModesEngine());
        e = ModesEngine(
            address(new ERC1967Proxy(impl, abi.encodeCall(OutguardEngine.initialize, (address(this), address(this)))))
        );
    }

    // ------------------------------------------------------------------ raw slots (layout: see OutguardEngineLayout.t.sol)

    function _rec(ModesEngine e, address p, uint8 pm) internal view returns (uint256 g2, uint256 g1g3rec) {
        uint256 inner = uint256(keccak256(abi.encode(p, uint256(BASE) + 4)));
        uint256 s = uint256(keccak256(abi.encode(uint256(pm), inner)));
        g2 = uint256(vm.load(address(e), bytes32(s)));
        g1g3rec = uint256(vm.load(address(e), bytes32(s + 1)));
    }

    function _setRec(ModesEngine e, address p, uint8 pm, uint256 g2, uint256 g1g3rec) internal {
        uint256 inner = uint256(keccak256(abi.encode(p, uint256(BASE) + 4)));
        uint256 s = uint256(keccak256(abi.encode(uint256(pm), inner)));
        vm.store(address(e), bytes32(s), bytes32(g2));
        vm.store(address(e), bytes32(s + 1), bytes32(g1g3rec));
    }

    /// the STORED words of a play mode: [G1, G2, G3, lastEpoch, epoch, bits >= 224 of the G1G3 word]. Easy: legacy words, no stamps.
    function _stored(ModesEngine e, address p, uint8 pm) internal view returns (uint256[6] memory o) {
        if (pm == 0) {
            uint256 g2 = uint256(vm.load(address(e), keccak256(abi.encode(p, uint256(BASE) + 2))));
            uint256 g = uint256(vm.load(address(e), keccak256(abi.encode(p, uint256(BASE) + 3))));
            o = [g & type(uint128).max, g2, (g >> 128) & type(uint32).max, 0, 0, g >> 160]; // legacy bits 160.. must be 0
        } else {
            (uint256 g2, uint256 g) = _rec(e, p, pm);
            o = [g & type(uint128).max, g2, (g >> 128) & type(uint32).max, uint32(g >> 160), uint32(g >> 192), g >> 224];
        }
    }

    // ------------------------------------------------------------------ naive reference fade (per counter, independent of Rules.fadeNb)

    function _naive(uint256 x, uint256 nbits, uint8 policy, uint256 missed) internal pure returns (uint256 y) {
        uint256 k = policy == 2 ? (missed < 3 ? missed : 3) : 0;
        for (uint256 i; i < nbits / 2; i++) {
            uint256 c = (x >> (2 * i)) & 3;
            if (policy == 2) c = c > k ? c - k : 0;
            else if (policy == 1 && missed >= 1 && c == 3) c = 2;
            y |= c << (2 * i);
        }
    }

    function _naiveNb(uint256[3] memory nb, uint8 policy, uint256 missed) internal pure returns (uint256[3] memory o) {
        o = [_naive(nb[0], 128, policy, missed), _naive(nb[1], 256, policy, missed), _naive(nb[2], 32, policy, missed)];
    }

    // ------------------------------------------------------------------ vector access

    function _cp(uint256 ci, string memory f) internal pure returns (string memory) {
        return string.concat(".careers[", vm.toString(ci), "].", f);
    }

    function _rp(uint256 ci, uint256 r, uint256 k) internal pure returns (string memory) {
        return string.concat(".careers[", vm.toString(ci), "].runs[", vm.toString(r), "][", vm.toString(k), "]");
    }

    function _nCareers() internal view returns (uint256) {
        return abi.decode(vm.parseJson(cj, ".careers[*].id"), (uint256[])).length;
    }

    struct Run {
        uint8 mode;
        int256 abandon;
        uint256 turns;
        uint8 status;
        bytes moves;
        uint256 missed;
        uint256 lastBefore;
        uint256 epoch;
        uint256[] startNb;
        uint256[] endStored;
        uint256 lastAfter;
    }

    function _run(uint256 ci, uint256 r) internal view returns (Run memory x) {
        x.mode = uint8(vm.parseJsonUint(cj, _rp(ci, r, 1)));
        x.abandon = vm.parseJsonInt(cj, _rp(ci, r, 2));
        x.turns = vm.parseJsonUint(cj, _rp(ci, r, 3));
        x.status = uint8(vm.parseJsonUint(cj, _rp(ci, r, 4)));
        x.moves = bytes(vm.parseJsonString(cj, _rp(ci, r, 5)));
        x.missed = vm.parseJsonUint(cj, _rp(ci, r, 6));
        x.lastBefore = vm.parseJsonUint(cj, _rp(ci, r, 7));
        x.epoch = vm.parseJsonUint(cj, _rp(ci, r, 8));
        x.startNb = vm.parseJsonUintArray(cj, _rp(ci, r, 9));
        x.endStored = vm.parseJsonUintArray(cj, _rp(ci, r, 10));
        x.lastAfter = vm.parseJsonUint(cj, _rp(ci, r, 11));
    }

    function _seed(uint256 cid, uint256 run, uint256 turn) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(cid, run, turn)));
    }

    // ------------------------------------------------------------------ the replay

    struct Model {
        uint256[3][3] stored; // [pm][G1,G2,G3]
        uint32[3] epoch;
        uint32[3] last;
        uint8[3] pol; // fade policy per play mode, from the vector
    }

    /// Replay career `ci` through engine `e`. checkSim: C1 equalities with the sim vectors. checkModel: C2 equalities with the independent
    /// model. `frozenOnly`: run only if the vector's policy is the production table (Easy NONE, Medium SOFT, Hard FULL).
    /// Returns false if the career was skipped (Easy policy not NONE, or not the frozen table).
    function _replay(ModesEngine e, uint256 ci, bool useHarnessPolicy, bool checkSim, bool checkModel) internal returns (bool) {
        uint256[] memory pol = vm.parseJsonUintArray(cj, _cp(ci, "policy"));
        // "Easy is NONE in the frozen table; careers whose sim policy fades Easy are not Engine-reachable (r17) and are skipped"
        if (pol[0] != 0) {
            skippedEasyPolicy++;
            return false;
        }
        if (!useHarnessPolicy && !(pol[1] == 1 && pol[2] == 2)) return false;
        if (useHarnessPolicy) e.setPolicy(uint8(pol[1]), uint8(pol[2]));
        uint256 cid = vm.parseJsonUint(cj, _cp(ci, "id"));
        address player = address(uint160(vm.parseJsonUint(cj, _cp(ci, "player"))));
        uint256 nRuns = abi.decode(vm.parseJson(cj, string.concat(".careers[", vm.toString(ci), "].runs[*][0]")), (uint256[])).length;
        Model memory m;
        m.pol = [0, uint8(pol[1]), uint8(pol[2])];
        for (uint256 r; r < nRuns; r++) {
            _replayRun(e, player, cid, ci, r, m, checkSim, checkModel);
            playedRuns++;
        }
        playedCareers++;
        return true;
    }

    function _replayRun(
        ModesEngine e,
        address player,
        uint256 cid,
        uint256 ci,
        uint256 r,
        Model memory m,
        bool checkSim,
        bool checkModel
    ) internal {
        Run memory x = _run(ci, r);
        uint8 pm = x.mode;
        e.begin(player, uint32(r), 0, 0, pm);
        // ---- model: one more run of this play mode started
        uint256[3] memory eff;
        if (pm != 0) {
            m.epoch[pm]++;
            eff = _naiveNb(m.stored[pm], m.pol[pm], m.epoch[pm] - m.last[pm]);
        } else {
            eff = m.stored[0];
        }
        IOutguardEngine.Snapshot memory sn = e.snapshot(player);
        uint256[6] memory raw = _stored(e, player, pm);
        if (checkSim) {
            // C1: effective notebooks at run START, epoch words BEFORE the first move
            for (uint256 k; k < 3; k++) {
                assertEq(sn.nb[k], x.startNb[k], string.concat("C1 start nb G", vm.toString(k + 1), " run ", vm.toString(r)));
            }
            if (pm != 0) {
                assertEq(raw[4], x.epoch, "C1 epoch at start");
                assertEq(raw[3], x.lastBefore, "C1 lastEpoch at start");
                assertEq(raw[4] - raw[3], x.missed, "C1 missed at start");
            }
        }
        if (checkModel) {
            for (uint256 k; k < 3; k++) {
                assertEq(sn.nb[k], eff[k], string.concat("C2 start nb G", vm.toString(k + 1)));
            }
            assertEq(raw[3], m.last[pm], "C2 lastEpoch at start");
            assertEq(raw[4], m.epoch[pm], "C2 epoch at start");
            assertEq(raw[5], 0, "C2 bits >= 224 at start");
        }
        R.State memory st = sn.s;
        uint256 prevSeed;
        uint256[3] memory cur = eff;
        for (uint256 t; t < x.turns; t++) {
            uint8 mv = uint8(x.moves[t]) - 48;
            uint256 sd = _seed(cid, r, t);
            if (checkModel) {
                // the Engine's stored-state shown guard == Rules.shownGuard(stun now, previous seed of THIS run)
                uint8 sh = R.shownGuard(
                    player, uint32(r), st.turn, prevSeed, uint8(st.stun1 | (st.stun2 << 1) | (st.stun3 << 2)), pm
                );
                assertEq(e.shownGuard(player), sh, "C2 shown guard from stored state");
                uint8[3] memory z;
                (R.State memory a, uint256[3] memory nbA,,) = R.resolveModes(st, _cp3(cur), mv, sd, false, z, z, z, pm, sh);
                e.step(player, mv, sd, none);
                IOutguardEngine.Snapshot memory s2 = e.snapshot(player);
                assertEq(keccak256(abi.encode(s2.s)), keccak256(abi.encode(a)), "C2 world state after every turn");
                for (uint256 k; k < 3; k++) assertEq(s2.nb[k], nbA[k], "C2 notebooks after every turn");
                st = a;
                cur = nbA;
                prevSeed = sd;
                m.stored[pm] = nbA;
                m.last[pm] = m.epoch[pm];
            } else {
                e.step(player, mv, sd, none);
            }
        }
        sn = e.snapshot(player);
        // ---- end of run: a run still ACTIVE after its recorded moves is a forfeit (abandon_turn == turns)
        if (sn.s.status == R.ACTIVE) {
            assertTrue(x.abandon >= 0 && uint256(x.abandon) == x.turns, "run still ACTIVE: must be a recorded forfeit");
            e.end(player);
            sn = e.snapshot(player);
        } else {
            assertTrue(x.turns > 0, "ended without a move");
        }
        raw = _stored(e, player, pm);
        if (checkSim) {
            assertEq(sn.s.status, x.status, "C1 end status");
            for (uint256 k; k < 3; k++) {
                // C1: STORED words at END (0-turn run: the UNFADED stored set)
                assertEq(raw[k], x.endStored[k], string.concat("C1 end stored G", vm.toString(k + 1), " run ", vm.toString(r)));
                // C1: effective view at END: after a played turn it is the stored set; a 0-turn run still shows the start set
                assertEq(sn.nb[k], x.turns > 0 ? x.endStored[k] : x.startNb[k], "C1 end effective nb");
            }
            if (pm != 0) {
                assertEq(raw[3], x.lastAfter, "C1 lastEpoch at end");
                assertEq(raw[4], x.epoch, "C1 epoch at end");
            }
            assertEq(raw[5], 0, "C1 bits >= 224 at end");
        }
        if (checkModel) {
            assertEq(sn.s.status, st.status == R.ACTIVE ? R.CAUGHT : st.status, "C2 end status");
            for (uint256 k; k < 3; k++) assertEq(raw[k], m.stored[pm][k], "C2 stored notebooks at END");
            assertEq(raw[3], pm == 0 ? 0 : m.last[pm], "C2 lastEpoch at end");
            assertEq(raw[4], m.epoch[pm], "C2 epoch at end");
            assertEq(keccak256(abi.encode(sn.s)), keccak256(abi.encode(_endState(st))), "C2 END world state");
        }
    }

    function _endState(R.State memory s) internal pure returns (R.State memory o) {
        o = s;
        if (o.status == R.ACTIVE) o.status = R.CAUGHT; // Engine.end (forfeit): status CAUGHT, nothing else changes
    }

    function _cp3(uint256[3] memory a) internal pure returns (uint256[3] memory c) {
        c = [a[0], a[1], a[2]];
    }

    function _chunk(uint256 lo, uint256 hi, bool harnessPolicy, bool sim, bool model) internal returns (uint256 played) {
        uint256 n = _nCareers();
        if (hi > n) hi = n;
        for (uint256 ci = lo; ci < hi; ci++) {
            ModesEngine e = harnessPolicy ? harness : prod;
            if (_replay(e, ci, harnessPolicy, sim, model)) played++;
        }
    }

    // ------------------------------------------------------------------ C1 (sim vectors), policy matrix Easy NONE x Medium/Hard any

    function test_C1_careers_matrix_0() public {
        assertGt(_chunk(0, 55, true, true, false), 0);
    }

    function test_C1_careers_matrix_1() public {
        assertGt(_chunk(55, 110, true, true, false), 0);
    }

    function test_C1_careers_matrix_2() public {
        assertGt(_chunk(110, 165, true, true, false), 0);
    }

    function test_C1_careers_matrix_3() public {
        assertGt(_chunk(165, 1000, true, true, false), 0);
    }

    /// the frozen deploy table on the UNMODIFIED Engine constant: every career whose sim policy is [NONE, SOFT, FULL]
    function test_C1_careers_frozenTable_productionConstant() public {
        assertEq(prod.fadePolicy(0), 0, "Easy = NONE");
        assertEq(prod.fadePolicy(1), 1, "Medium = SOFT");
        assertEq(prod.fadePolicy(2), 2, "Hard = FULL");
        uint256 n = _chunk(0, 1000, false, true, true);
        assertGe(n, 13, "frozen-table careers replayed (>= 13: 6 patterns + gap careers + 6 permutations)");
    }

    /// the full matrix actually exercised: 3 x 3 Medium/Hard combos are all present among the played careers, Easy policy != NONE skipped
    function test_C1_matrixCoverage() public {
        uint256 n = _nCareers();
        assertEq(n, 219, "career count");
        bool[9] memory seen;
        uint256 easyNone;
        for (uint256 ci; ci < n; ci++) {
            uint256[] memory pol = vm.parseJsonUintArray(cj, _cp(ci, "policy"));
            if (pol[0] != 0) continue;
            easyNone++;
            seen[pol[1] * 3 + pol[2]] = true;
        }
        for (uint256 k; k < 9; k++) assertTrue(seen[k], "every Medium x Hard policy combo has an Easy-NONE career");
        assertEq(easyNone, 81, "Easy NONE careers");
    }

    // ------------------------------------------------------------------ fade function vs the exported table (all 27 generic cases)

    function test_C1_fadeTable_rulesFadeNbEqualsSim() public view {
        uint256 n = abi.decode(vm.parseJson(fj, ".vectors[*][1]"), (uint256[])).length;
        assertEq(n, 12 * 3 * 7, "fade rows: 12 notebook patterns x 3 policies x missed 0..6");
        for (uint256 i; i < n; i++) {
            string memory p = string.concat(".vectors[", vm.toString(i), "]");
            uint256[] memory st = vm.parseJsonUintArray(fj, string.concat(p, "[0]"));
            uint8 pol = uint8(vm.parseJsonUint(fj, string.concat(p, "[1]")));
            uint256 missed = vm.parseJsonUint(fj, string.concat(p, "[2]"));
            uint256[] memory want = vm.parseJsonUintArray(fj, string.concat(p, "[3]"));
            uint256[3] memory got = R.fadeNb([st[0], st[1], st[2]], pol, missed);
            for (uint256 k; k < 3; k++) assertEq(got[k], want[k], string.concat("fade row ", vm.toString(i)));
            uint256[3] memory nv = _naiveNb([st[0], st[1], st[2]], pol, missed);
            for (uint256 k; k < 3; k++) assertEq(nv[k], want[k], "naive model == sim (model sanity)");
        }
    }

    function test_C1_easyPolicyIsNone() public {
        assertEq(prod.fadePolicy(0), 0, "frozen: Easy fade policy = NONE");
        assertEq(harness.fadePolicy(0), 0, "harness cannot change Easy");
        harness.setPolicy(2, 2);
        assertEq(harness.fadePolicy(0), 0, "Easy stays NONE whatever Medium / Hard are");
        // an Easy run never creates an epoch record and never fades, however many runs pass
        address p = address(0xE45E);
        for (uint256 r; r < 4; r++) {
            harness.begin(p, uint32(r), 0, 0, 0);
            if (harness.legalMoves(p) != 0) harness.step(p, _firstLegal(harness, p), uint256(keccak256(abi.encode(r))), none);
        }
        (uint256 g2, uint256 g) = _rec(harness, p, 0);
        assertEq(g2 | g, 0, "Easy: no nbPlay record, no epoch");
        uint256[6] memory raw = _stored(harness, p, 0);
        IOutguardEngine.Snapshot memory sn = harness.snapshot(p);
        assertTrue(raw[0] | raw[1] | raw[2] != 0, "Easy learned something");
        assertEq(sn.nb[0], raw[0]);
        assertEq(sn.nb[1], raw[1]);
        assertEq(sn.nb[2], raw[2]);
    }

    function _firstLegal(ModesEngine e, address p) internal view returns (uint8 mv) {
        uint8 mk = e.legalMoves(p);
        while ((mk >> mv) & 1 == 0) mv++;
    }

    // ------------------------------------------------------------------ C2 (independent model, end state + notebooks)

    function test_C2_modelReplay_matrix_0() public {
        assertGt(_chunk(0, 55, true, false, true), 0);
    }

    function test_C2_modelReplay_matrix_1() public {
        assertGt(_chunk(55, 110, true, false, true), 0);
    }

    function test_C2_modelReplay_matrix_2() public {
        assertGt(_chunk(110, 165, true, false, true), 0);
    }

    function test_C2_modelReplay_matrix_3() public {
        assertGt(_chunk(165, 1000, true, false, true), 0);
    }

    // ------------------------------------------------------------------ C3: stamp / epoch bits never inside the payload mask

    /// A record whose stamp and epoch bits are LOADED (neighbours of G3 at bit 160) is faded and learned: the effective notebooks are the
    /// payload only (G1 < 2^128, G3 < 2^32), the fade is exactly the payload's, and the step rewrites the stamps without touching the payload
    function test_C3_stampBitsNeverInsidePayloadMask() public {
        address p = address(0x57A4);
        // Hard = FULL (production): payload dense, lastEpoch = epoch - 2 after the begin bump, both near 2^32
        uint256 g1 = 0xE4E4E4E4E4E4E4E4FFFFFFFFFFFFFFFF; // mixed 3/2/1/0 counters
        uint256 g2 = uint256(keccak256("g2dense"));
        uint256 g3 = 0xE4FFB4FF;
        uint256 epoch0 = 0xFFFFFFEF; // begin bumps to 0xFFFFFFF0
        uint256 last = 0xFFFFFFEE; // missed = 2 after the bump
        _setRec(prod, p, 2, g2, g1 | (g3 << 128) | (last << 160) | (epoch0 << 192));
        prod.begin(p, 1, 0, 0, 2);
        IOutguardEngine.Snapshot memory sn = prod.snapshot(p);
        uint256[3] memory want = _naiveNb([g1, g2, g3], 2, 2);
        assertEq(sn.nb[0], want[0], "G1 effective = payload faded by 2");
        assertEq(sn.nb[1], want[1], "G2 effective");
        assertEq(sn.nb[2], want[2], "G3 effective: stamp bits must not leak into G3");
        assertLt(sn.nb[0], 1 << 128, "G1 within 128 bits");
        assertLt(sn.nb[2], 1 << 32, "G3 within 32 bits");
        assertTrue(want[2] != g3, "the fade is discriminating (G3 changes)");
        prod.step(p, _firstLegal(prod, p), uint256(keccak256("c3")), none);
        uint256[6] memory raw = _stored(prod, p, 2);
        assertEq(raw[3], 0xFFFFFFF0, "lastEpoch stamped = epoch");
        assertEq(raw[4], 0xFFFFFFF0, "epoch kept");
        assertEq(raw[5], 0, "bits >= 224 zero");
        IOutguardEngine.Snapshot memory s2 = prod.snapshot(p);
        assertEq(s2.nb[0], raw[0], "G1 stored == effective after the step");
        assertEq(s2.nb[1], raw[1]);
        assertEq(s2.nb[2], raw[2]);
        assertLt(raw[2], 1 << 32);
    }

    /// the epoch counter is checked: 2^32 runs of one play mode would revert, never carry into the unused high bits
    function test_C3_epochOverflowRevertsNotCarries() public {
        address p = address(0x0FF1);
        _setRec(prod, p, 1, 0, uint256(type(uint32).max) << 192);
        vm.expectRevert(stdError.arithmeticError);
        prod.begin(p, 1, 0, 0, 1);
    }

    // ------------------------------------------------------------------ C4: epoch bump at START

    function _lastEpoch(ModesEngine e, address p, uint8 pm) internal view returns (uint256 last, uint256 ep) {
        uint256[6] memory r = _stored(e, p, pm);
        return (r[3], r[4]);
    }

    /// a zero-turn / abandoned run still bumps the epoch (it counts as played from its start) and stamps nothing
    function test_C4_zeroTurnRunStillBumpsEpoch() public {
        address p = address(0xC401);
        for (uint256 r = 1; r <= 4; r++) {
            prod.begin(p, uint32(r), 0, 0, 2);
            prod.end(p); // forfeit with zero turns
            (uint256 last, uint256 ep) = _lastEpoch(prod, p, 2);
            assertEq(ep, r, "epoch counts every started run");
            assertEq(last, 0, "nothing stamped: no step wrote the set");
        }
        // Medium untouched by Hard's runs
        (uint256 l1, uint256 e1) = _lastEpoch(prod, p, 1);
        assertEq(l1 | e1, 0, "play modes keep separate epochs");
        // the missed count at the next start is 5: FULL caps the fade at 3 decays
        prod.begin(p, 5, 0, 0, 2);
        (uint256 l5, uint256 e5) = _lastEpoch(prod, p, 2);
        assertEq(e5 - l5, 5, "missed = 5 at the 5th start");
    }

    /// a rescue of the SAME run (Engine.resume) is not a new run start: epoch, stamp and notebooks unchanged, no re-fade
    function test_C4_resumeOfSameRunDoesNotBumpEpoch() public {
        address p = address(0xC402);
        // run 1 learns; run 2 starts (missed 1), steps, is held CAUGHT (end), resumed
        prod.begin(p, 1, 0, 0, 2);
        for (uint256 t; t < 3; t++) prod.step(p, _firstLegal(prod, p), uint256(keccak256(abi.encode("r1", t))), none);
        prod.begin(p, 2, 0, 0, 2);
        prod.step(p, _firstLegal(prod, p), uint256(keccak256("r2")), none);
        (uint256 lastBefore, uint256 epBefore) = _lastEpoch(prod, p, 2);
        assertEq(epBefore, 2);
        assertEq(lastBefore, 2, "stamped by run 2's step");
        uint256[6] memory rawBefore = _stored(prod, p, 2);
        IOutguardEngine.Snapshot memory snBefore = prod.snapshot(p);
        if (snBefore.s.status != R.ACTIVE) return; // the scripted move ended the run: nothing to rescue (seeds are fixed; checked below)
        prod.end(p);
        prod.resume(p);
        (uint256 lastAfter, uint256 epAfter) = _lastEpoch(prod, p, 2);
        assertEq(epAfter, epBefore, "resume must not bump the epoch");
        assertEq(lastAfter, lastBefore, "resume must not restamp");
        uint256[6] memory rawAfter = _stored(prod, p, 2);
        for (uint256 k; k < 6; k++) assertEq(rawAfter[k], rawBefore[k], "stored words untouched by resume");
        IOutguardEngine.Snapshot memory snAfter = prod.snapshot(p);
        for (uint256 k; k < 3; k++) assertEq(snAfter.nb[k], rawAfter[k], "no re-fade after resume (missed 0)");
        // and the resumed run still steps with the same effective set
        prod.step(p, _firstLegal(prod, p), uint256(keccak256("r2b")), none);
        (, uint256 epEnd) = _lastEpoch(prod, p, 2);
        assertEq(epEnd, epBefore, "epoch still 2 after the resumed step");
    }

    function test_C4_resumeScenarioIsActuallyReached() public {
        address p = address(0xC402);
        prod.begin(p, 1, 0, 0, 2);
        for (uint256 t; t < 3; t++) prod.step(p, _firstLegal(prod, p), uint256(keccak256(abi.encode("r1", t))), none);
        prod.begin(p, 2, 0, 0, 2);
        prod.step(p, _firstLegal(prod, p), uint256(keccak256("r2")), none);
        assertEq(prod.snapshot(p).s.status, R.ACTIVE, "guard for the resume test: run 2 is ACTIVE after one step");
    }

    function test_C4_badPlayModeNamed() public {
        vm.expectRevert(abi.encodeWithSelector(R.BadPlayMode.selector, uint8(3)));
        prod.begin(address(0xBAD), 1, 0, 0, 3);
        vm.expectRevert(abi.encodeWithSelector(R.BadPlayMode.selector, uint8(255)));
        prod.begin(address(0xBAD), 1, 0, 0, 255);
    }

    /// a Medium run steps with the Medium set only; a Hard run with the Hard set only
    function test_C4_playModesDoNotShareNotebooks() public {
        address p = address(0xC403);
        prod.begin(p, 1, 0, 0, 1);
        for (uint256 t; t < 4; t++) {
            if (prod.legalMoves(p) == 0) break;
            prod.step(p, _firstLegal(prod, p), uint256(keccak256(abi.encode("m", t))), none);
        }
        uint256[6] memory med = _stored(prod, p, 1);
        assertTrue(med[0] | med[1] | med[2] != 0, "Medium learned");
        prod.begin(p, 2, 0, 0, 2);
        IOutguardEngine.Snapshot memory sn = prod.snapshot(p);
        assertEq(sn.nb[0] | sn.nb[1] | sn.nb[2], 0, "Hard starts with its own empty set");
        prod.begin(p, 3, 0, 0, 0);
        sn = prod.snapshot(p);
        assertEq(sn.nb[0] | sn.nb[1] | sn.nb[2], 0, "Easy starts with its own empty set");
    }
}

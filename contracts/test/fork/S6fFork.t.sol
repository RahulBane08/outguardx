// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {console2} from "forge-std/Test.sol";
import {P3ThinkForkTest, P3RevealBase, P3Engine} from "./P3Fork.t.sol";
import {P3Consts} from "./P3Consts.sol";
import {OutguardRules as R} from "../../src/OutguardRules.sol";
import {OutguardKernel} from "../../src/OutguardKernel.sol";
import {OutguardBrains} from "../../src/OutguardBrains.sol";
import {ChipCall} from "../../src/ChipCall.sol";
import {IOutguardEngine} from "../../src/IOutguardEngine.sol";
import {IGuardEncoder} from "../../src/IGuardEncoder.sol";
import {S6fPins} from "./S6fPins.sol";
import {ridOf, turnOf, prevRun} from "../RunIdOf.sol";

/// S6f (Codex r27 items 1 and 2): the FULL and JOINT think path in every play mode on the X Layer fork (real chips, Encoder219).
/// The mode contracts inherit every P3 think test (equality of every p4 record with the sim through Kernel / Engine / Brains, the
/// exhaustive boundary search, the pinned boundary) and run them with the run STARTED in the play mode and the record's notebooks
/// stored in the mode's own notebook record (missed 0 = the rules see exactly the record, so the sim chip output is the right answer).
abstract contract S6fThinkBase is P3ThinkForkTest {
    function _mode() internal pure virtual returns (uint8);

    function setUp() public virtual override {
        curMode = _mode();
        curMissed = uint32(vm.envOr("S6F_MISSED", uint256(0)));
        curDense = vm.envOr("S6F_DENSE", false);
        curWordsDense = vm.envOr("S6F_WORDS", false);
        super.setUp();
    }

    function _pinB(uint8 m) internal pure override returns (uint256[6] memory b) {
        return S6fPins.b(m);
    }

    function _pinWordsDense() internal pure override returns (bool) {
        return S6fPins.WORDS_DENSE;
    }

    function _pinCtx(uint8 m) internal pure override returns (uint32 missed, bool dense) {
        return S6fPins.ctx(m);
    }

    // ---------------------------------------------------------------- helpers

    /// smallest call gas at which think(p, g) succeeds, searched between the floor and floor + 1.5M (state restored by _probe)
    function _bisect(address p, uint8 g, uint256 set) internal returns (uint256 b) {
        uint256 lo = brains.gasFloor(uint16(set), g);
        uint256 hi = lo + 1_500_000;
        (bool okHi,) = _probe(p, g, hi);
        require(okHi, "think fails 1.5M above the floor");
        (bool okLo,) = _probe(p, g, lo);
        require(!okLo, "think succeeds at the floor");
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            (bool ok,) = _probe(p, g, mid);
            if (ok) hi = mid;
            else lo = mid;
        }
        return hi;
    }

    function _worstRec(uint256 set, uint256 g) internal view returns (uint256) {
        return _pinRec(curMode)[(set - 1) * 3 + g];
    }

    function _pinRec(uint8 m) internal pure override returns (uint256[6] memory r) {
        return S6fPins.rec(m);
    }

    function _fileOf(uint256 set) internal pure returns (string memory) {
        return set == 1 ? "p4_full.json" : "p4_joint.json";
    }

    function _nbs(address p) internal view returns (uint256[3] memory n) {
        (n[0], n[1], n[2]) = game.getNotebooks(p);
    }

    function _chainState(address p) internal view returns (bytes32) {
        (uint8 mask, IOutguardEngine.Forecasts memory f) = brains.forecasts(p);
        (bytes32 ch, uint40 cb) = game.getCommit(p);
        uint256[3] memory idx = enc.slots(engine.snapshot(p));
        uint256[3] memory w;
        for (uint256 k; k < 3; k++) {
            w[k] = uint256(vm.load(address(brains), _pslot(p, idx[k])));
        }
        (uint256 r2, uint256 r1) = engine.nbRaw(p, 1);
        (uint256 h2, uint256 h1) = engine.nbRaw(p, 2);
        return keccak256(abi.encode(mask, f, ch, cb, game.getRun(p), engine.snapshot(p), w, r1, r2, h1, h2, _nbs(p)));
    }

    // ---------------------------------------------------------------- item 1: failure at B-1, state unchanged, retry succeeds

    /// the worst record of every guard of every set: at B - 1 the call fails with the NAMED InsufficientGas, emits NO log and changes
    /// nothing (cache, world, commitment, notebooks, personal words); the retry at B succeeds with exactly one Thought. Before AND after
    /// the commit; as the 1st, 2nd and 3rd forecast of the turn (the others already cached).
    function test_s6f_failRetry() public {
        _requireIsolation();
        string memory out = string.concat("think B / B-1 / retry, play mode ", vm.toString(uint256(curMode)), " (worst record per guard, others thought first: 0 / 1 / 2, before + after commit)\n");
        for (uint256 set = vm.envOr("S6F_SET", uint256(1)); set <= vm.envOr("S6F_SET", uint256(2)); set++) {
            _loadP4(_fileOf(set));
            for (uint8 g = uint8(vm.envOr("S6F_G", uint256(0))); g <= uint8(vm.envOr("S6F_G", uint256(2))); g++) {
                Rec memory r = _rec(_worstRec(set, g));
                uint256 bmax;
                for (uint256 pos; pos < 3; pos++) {
                    for (uint256 after_ = 0; after_ < 2; after_++) {
                        address p = _place(r, uint16(set));
                        // the guards thought BEFORE g (pos of them), in order, never g itself
                        uint8 n;
                        for (uint8 o; o < 3 && n < pos; o++) {
                            if (o == g) continue;
                            vm.prank(p);
                            brains.think(p, o, ridOf(address(game), p), turnOf(address(game), p));
                            n++;
                        }
                        if (after_ == 1) {
                            vm.prank(p);
                            game.commit(p, keccak256("c"), ridOf(address(game), p), turnOf(address(game), p));
                        }
                        uint256 b = _bisect(p, g, set);
                        if (b > bmax) bmax = b;
                        bytes32 st0 = _chainState(p);
                        vm.getRecordedLogs();
                        vm.recordLogs();
                        _cool();
                        vm.prank(p);
                        (bool ok, bytes memory ret) = address(brains).call{gas: b - 1}(abi.encodeCall(OutguardBrains.think, (p, g, ridOf(address(game), p), turnOf(address(game), p))));
                        assertTrue(!ok, "B-1 fails");
                        assertEq(bytes4(ret), ChipCall.InsufficientGas.selector, "B-1: the named InsufficientGas");
                        assertEq(vm.getRecordedLogs().length, 0, "failed think: zero logs");
                        assertEq(_chainState(p), st0, "failed think: nothing changed");
                        vm.recordLogs();
                        _cool();
                        vm.prank(p);
                        (ok,) = address(brains).call{gas: b}(abi.encodeCall(OutguardBrains.think, (p, g, ridOf(address(game), p), turnOf(address(game), p))));
                        assertTrue(ok, "retry at B succeeds");
                        Vm.Log[] memory lg = vm.getRecordedLogs();
                        assertEq(lg.length, 1, "retry emits exactly one log");
                        assertEq(lg[0].topics[0], T_THOUGHT, "the log is Thought");
                        (uint8 mask,) = brains.forecasts(p);
                        assertTrue((mask >> g) & 1 == 1, "forecast cached");
                    }
                }
                out = string.concat(out, "set ", vm.toString(set), " g", vm.toString(uint256(g)), " max B over positions/commit states ", vm.toString(bmax), "\n");
            }
        }
        console2.log(out);
        vm.writeFile(string.concat("test/fork/out/s6f-failretry-m", vm.toString(uint256(curMode)), "-s", vm.toString(vm.envOr("S6F_SET", uint256(0))), "g", vm.toString(vm.envOr("S6F_G", uint256(9))), ".txt"), out);
    }

    // ---------------------------------------------------------------- item 1: think gas, first / remaining writes, before / after commit

    function test_s6f_thinkGas() public {
        _requireIsolation();
        string memory out = string.concat("think gasUsed (cold tx, incl. intrinsic + calldata), play mode ", vm.toString(uint256(curMode)), ": 1st / 2nd / 3rd forecast of the turn, before | after the commit\n");
        for (uint256 set = 1; set <= 2; set++) {
            _loadP4(_fileOf(set));
            for (uint8 g; g < 3; g++) {
                Rec memory r = _rec(_worstRec(set, g));
                for (uint256 after_ = 0; after_ < 2; after_++) {
                    address p = _place(r, uint16(set));
                    if (after_ == 1) {
                        vm.prank(p);
                        game.commit(p, keccak256("c"), ridOf(address(game), p), turnOf(address(game), p));
                    }
                    uint256[3] memory used;
                    uint8 n;
                    uint8 first = g; // g thought FIRST here; the other two follow
                    for (uint8 o = first; n < 3; o = (o + 1) % 3) {
                        (uint32 rid_, uint8 tn_) = (ridOf(address(game), p), turnOf(address(game), p)); // read outside the measured window
                        _cool();
                        uint256 g0 = gasleft();
                        vm.prank(p);
                        brains.think(p, o, rid_, tn_);
                        used[n] = g0 - gasleft();
                        assertLe(used[n], 9_800_000, "think gasUsed above the documented 9.8M (evalGas 10.5M is the cap, measured max 9.76M)");
                        n++;
                    }
                    out = string.concat(
                        out, "set ", vm.toString(set), " first guard ", vm.toString(uint256(g)), after_ == 1 ? " after commit: " : " before commit: ",
                        vm.toString(used[0]), " / ", vm.toString(used[1]), " / ", vm.toString(used[2]), "\n"
                    );
                }
            }
        }
        console2.log(out);
        vm.writeFile(string.concat("test/fork/out/s6f-thinkgas-m", vm.toString(uint256(curMode)), ".txt"), out);
    }

    // ---------------------------------------------------------------- item 2: fade context scan (worst record per guard)

    /// B and think gasUsed over notebook contexts: missed 0,1,2,3,4,7,100 x payload (the record's own, dense all-ones, all zero), on the
    /// worst record of every guard. B(ctx) - B(0, record) is the cost of the fade in the pre-chip path. Prints the table, returns nothing.
    function test_s6f_fadeScan() public {
        _requireIsolation();
        uint32[7] memory ms = [uint32(0), 1, 2, 3, 4, 7, 100];
        string memory out = string.concat("think B (call gas) and gasUsed by notebook context, play mode ", vm.toString(uint256(curMode)), " (missed run starts x payload: rec / dense / zero)\n");
        uint256 worst;
        uint32 worstMissed;
        bool worstDense;
        for (uint256 set = vm.envOr("S6F_SET", uint256(1)); set <= vm.envOr("S6F_SET", uint256(2)); set++) {
            _loadP4(_fileOf(set));
            for (uint8 g = uint8(vm.envOr("S6F_G", uint256(0))); g <= uint8(vm.envOr("S6F_G", uint256(2))); g++) {
                Rec memory r = _rec(_worstRec(set, g));
                string memory line = string.concat("set ", vm.toString(set), " g", vm.toString(uint256(g)), ":");
                for (uint256 mi; mi < ms.length; mi++) {
                    for (uint256 pl; pl < 3; pl++) {
                        curMissed = ms[mi];
                        curDense = pl == 1;
                        address p = _place(r, uint16(set));
                        if (pl == 2) _putNbX(p, [uint256(0), 0, 0], ms[mi], false);
                        uint256 b = _bisect(p, g, set);
                        if (b > worst) {
                            worst = b;
                            worstMissed = ms[mi];
                            worstDense = pl == 1;
                        }
                        line = string.concat(line, " [m", vm.toString(uint256(ms[mi])), pl == 0 ? " rec " : (pl == 1 ? " dense " : " zero "), vm.toString(b), "]");
                    }
                }
                out = string.concat(out, line, "\n");
            }
        }
        {
            uint256[6] memory pb = _pinB(curMode);
            uint256 pmax;
            for (uint256 i; i < 6; i++) {
                if (pb[i] > pmax) pmax = pb[i];
            }
            if (vm.envOr("S6F_SET", uint256(0)) == 0) assertLe(worst, pmax, "fade scan: B above the pinned maximum");
            else assertLe(worst, pb[(vm.envOr("S6F_SET", uint256(1)) - 1) * 3 + vm.envOr("S6F_G", uint256(0))], "fade scan: B above the pinned B of this guard");
        }
        out = string.concat(out, "WORST B ", vm.toString(worst), " at missed ", vm.toString(uint256(worstMissed)), worstDense ? " dense" : " record payload", "\n");
        console2.log(out);
        vm.writeFile(string.concat("test/fork/out/s6f-fadescan-m", vm.toString(uint256(curMode)), "-s", vm.toString(vm.envOr("S6F_SET", uint256(0))), "g", vm.toString(vm.envOr("S6F_G", uint256(9))), ".txt"), out);
        curMissed = 0;
        curDense = false;
    }

    // ---------------------------------------------------------------- item 2: worst encoder contexts

    /// the encoder (slots + encode) over EVERY p4 record of both sets x personal words {record, all ones, zero}: the record with the largest gas.
    /// The Brains reads the words and calls the encoder BEFORE the chip, so this gas is inside B. Then B of that record with dense words is searched.
    function test_s6f_encoderContexts() public {
        string memory out = string.concat("encoder gas (slots + encode, cold view), play mode ", vm.toString(uint256(curMode)), "\n");
        for (uint256 set = vm.envOr("S6F_SET", uint256(1)); set <= vm.envOr("S6F_SET", uint256(2)); set++) {
            _loadP4(_fileOf(set));
            uint256 mx;
            uint256 at;
            uint256 mn = type(uint256).max;
            uint256 nSeen;
            for (uint256 i = vm.envOr("S6F_OFF", uint256(0)); i < pN; i += vm.envOr("S6F_STRIDE", uint256(1))) {
                nSeen++;
                Rec memory r = _rec(i);
                for (uint256 v; v < 3; v++) {
                    uint256[3] memory ww = v == 0 ? r.wb : (v == 1 ? [type(uint256).max, type(uint256).max, type(uint256).max] : [uint256(0), 0, 0]);
                    vm.cool(address(enc));
                    uint256 g0 = gasleft();
                    enc.slots(_snap(r));
                    enc.encode(_snap(r), r.g, ww);
                    uint256 u = g0 - gasleft();
                    if (u > mx) {
                        mx = u;
                        at = i * 3 + v;
                    }
                    if (u < mn) mn = u;
                }
            }
            out = string.concat(out, "set ", vm.toString(set), ": records scanned ", vm.toString(nSeen), " of ", vm.toString(pN), " encoder gas min ", vm.toString(mn), " max ", vm.toString(mx), " at record ", vm.toString(at / 3), " words variant ", vm.toString(at % 3), "\n");
            // the worst-encoder record: search its B (record words, then all-ones words written into its personal slots)
            Rec memory wr = _rec(at / 3);
            address p = _place(wr, uint16(set));
            uint256 b0 = _bisect(p, wr.g, set);
            uint256[3] memory idx = enc.slots(engine.snapshot(p));
            for (uint256 k; k < 3; k++) {
                vm.store(address(brains), _pslot(p, idx[k]), bytes32(type(uint256).max));
            }
            uint256 b1 = _bisect(p, wr.g, set);
            assertLe(b1, _pinB(curMode)[(set - 1) * 3 + wr.g], "worst-encoder record with all-ones words: B above the pinned B of its guard");
            out = string.concat(out, "  its B with the record's words ", vm.toString(b0), ", with all-ones personal words ", vm.toString(b1), "\n");
        }
        console2.log(out);
        vm.writeFile(string.concat("test/fork/out/s6f-encoder-m", vm.toString(uint256(curMode)), "-s", vm.toString(vm.envOr("S6F_SET", uint256(0))), "o", vm.toString(vm.envOr("S6F_OFF", uint256(0))), ".txt"), out);
    }
}

contract S6fThinkEasy is S6fThinkBase {
    function _mode() internal pure override returns (uint8) {
        return 0;
    }
}

contract S6fThinkMedium is S6fThinkBase {
    function _mode() internal pure override returns (uint8) {
        return 1;
    }
}

contract S6fThinkHard is S6fThinkBase {
    function _mode() internal pure override returns (uint8) {
        return 2;
    }
}

/// S6f item 3: the reveal sweep of both sets in one play mode over nine outcomes (normal, non-terminal catch, terminal catch, rescue offer,
/// escape, timeout, lockdown entry, lockdown expiry, stairs opening) x candidate states (fixed layouts + random: shown G1/G2/G3/none, stun masks,
/// top / second roll branches via the 12 block hashes) x notebook variants (fresh zero -> non-zero, warm, half, dense with the full fade).
abstract contract S6fRevealBase is P3RevealBase {
    function _mode() internal pure virtual returns (uint8);

    function setUp() public virtual override {
        curMode = _mode();
        super.setUp();
    }

    /// diagnostic: the gas a reveal USES at a 30M cap against the smallest limit at which it still reaches the same outcome
    function test_s6f_gasAccounting() public {
        ed = 1;
        vm.prank(player);
        game.startRun(address(0), 0, 1, curMode, prevRun(address(game)));
        Setup memory u = _setupsFor(7)[20];
        _put(u);
        _variant(0, 20);
        bytes32 h0 = _hash(player, 0);
        vm.prank(player);
        game.commit(player, h0, ridOf(address(game), player), turnOf(address(game), player));
        for (uint8 g; g < 3; g++) {
            vm.prank(player);
            brains.think(player, g, ridOf(address(game), player), turnOf(address(game), player));
        }
        (, uint40 cb) = game.getCommit(player);
        vm.roll(uint256(cb) + 2);
        string memory out;
        for (uint256 b; b < 12; b++) {
            bytes32 bh = keccak256(abi.encode("bh", uint256(7), uint256(20), uint8(0), b));
            uint256 s0 = vm.snapshotState();
            engine.shownGuard(player);
            brains.forecasts(player);
            vm.getRecordedLogs();
            vm.recordLogs();
            (bool ok, uint256 used) = _revealOnce(0, 30_000_000, bh, cb);
            bool hit = ok && _is(7, u.alert, u.catches);
            vm.revertToStateAndDelete(s0);
            if (!hit) continue;
            out = string.concat(out, "hash ", vm.toString(b), " used at 30M ", vm.toString(used), " minCall ", vm.toString(_minCall(7, 0, bh, cb, u.alert, u.catches, used)), "\n");
        }
        console2.log(out);
        vm.writeFile(string.concat("test/fork/out/s6f-gasacct-m", vm.toString(uint256(curMode)), ".txt"), out);
    }

    function test_s6f_sweep_full() public {
        _outcomes(1, string.concat("full-m", vm.toString(uint256(curMode))));
    }

    function test_s6f_sweep_joint() public {
        _outcomes(2, string.concat("joint-m", vm.toString(uint256(curMode))));
    }
}

contract S6fRevealEasy is S6fRevealBase {
    function _mode() internal pure override returns (uint8) {
        return 0;
    }
}

contract S6fRevealMedium is S6fRevealBase {
    function _mode() internal pure override returns (uint8) {
        return 1;
    }
}

contract S6fRevealHard is S6fRevealBase {
    function _mode() internal pure override returns (uint8) {
        return 2;
    }
}

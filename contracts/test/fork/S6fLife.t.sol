// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {console2} from "forge-std/Test.sol";
import {P3Base, P3Stack, P3RevealBase, P3Engine} from "./P3Fork.t.sol";
import {P3Consts} from "./P3Consts.sol";
import {OutguardRules as R} from "../../src/OutguardRules.sol";
import {OutguardKernel} from "../../src/OutguardKernel.sol";
import {OutguardEngine} from "../../src/OutguardEngine.sol";
import {OutguardBrains} from "../../src/OutguardBrains.sol";
import {OutguardBribes} from "../../src/OutguardBribes.sol";
import {OutguardDeployer} from "../../src/OutguardDeployer.sol";
import {Encoder219} from "../../src/Encoder219.sol";
import {IOutguardEngine} from "../../src/IOutguardEngine.sol";
import {RESCUE_PENDING} from "../../src/IOutguardRescue.sol";
import {ridOf, turnOf, prevRun, usedOf, untilOf} from "../RunIdOf.sol";

/// S6f items 2 (real-flow snapshot / fade cost) and 5 (lifecycle gas) on the fork with the real chips. Every number is a COMPLETE cold tx
/// (forge --isolate, incl. intrinsic + calldata).
contract S6fLifeTest is P3RevealBase {
    uint256 internal np;
    bytes32 internal constant HEAD = keccak256("x");

    function _np() internal returns (address p) {
        p = address(uint160(0x2222222222222222222222222222222222222222) + uint160(np++));
        vm.deal(p, 10 ether);
    }

    function _start(address p, uint16 e, uint8 mode, address key) internal returns (uint256 used) {
        // the expiry is computed BEFORE the prank and from vm.getBlockNumber(): under --isolate the inline block.number + 1000
        // panicked 0x11 in the Medium keyed start (Codex r-3452ed90; a constant expiry passed)
        uint40 expiry = key == address(0) ? 0 : uint40(vm.getBlockNumber() + 1000);
        vm.prank(p);
        uint256 g0 = gasleft();
        game.startRun(key, expiry, e, mode, prevRun(address(game)));
        used = g0 - gasleft();
    }

    /// commit with the live run / turn as the expected identity (own frame: the lifecycle test is at the stack limit)
    function _commitLive(address p, bytes32 h) internal {
        game.commit(p, h, ridOf(address(game), p), turnOf(address(game), p));
    }

    function _endForfeit(address p) internal returns (uint256 used) {
        vm.prank(p);
        _commitLive(p, keccak256("c"));
        (, uint40 cb) = game.getCommit(p);
        vm.roll(uint256(cb) + game.WINDOW() + 1);
        uint256 g0 = gasleft();
        vm.prank(address(0xBEEF)); // anyone
        game.forfeit(p, ridOf(address(game), p));
        used = g0 - gasleft();
    }

    struct Turn {
        uint256 commit;
        uint256[3] think;
        uint256 reveal;
        uint256 snapshot;
        uint256 missed;
    }

    /// one whole turn of p by a legal move (first legal), real txs, returns the gas of every tx
    function _turn(address p) internal returns (Turn memory t) {
        uint8 mask = game.legalMoves(p);
        uint8 mv;
        while ((mask >> mv) & 1 == 0) mv++;
        uint8 pm = engine.playMode(p);
        if (pm != 0) {
            (, uint256 rec) = engine.nbRaw(p, pm);
            t.missed = uint32(rec >> 192) - uint32(rec >> 160);
        }
        _cool();
        uint256 g0 = gasleft();
        engine.snapshot(p);
        t.snapshot = g0 - gasleft();
        bytes32 h = keccak256(abi.encode(p, game.getRun(p).runId, game.getRun(p).turn, mv, SALT, block.chainid, address(game), game.runEdition(p)));
        _cool();
        g0 = gasleft();
        vm.prank(p);
        game.commit(p, h, ridOf(address(game), p), turnOf(address(game), p));
        t.commit = g0 - gasleft();
        IOutguardEngine.Snapshot memory sn = engine.snapshot(p);
        for (uint8 g; g < 3; g++) {
            uint32 rid_ = ridOf(address(game), p);
            uint8 tn_ = turnOf(address(game), p); // read outside the measured window
            _cool();
            g0 = gasleft();
            vm.prank(p);
            brains.think(p, g, rid_, tn_);
            t.think[g] = g0 - gasleft();
        }
        (, uint40 cb) = game.getCommit(p);
        vm.roll(uint256(cb) + 2);
        vm.setBlockhash(uint256(cb) + 1, keccak256(abi.encode("life", np, cb)));
        // the snapshot the Brains learns from in step() is exactly the one the forecasts were made from (nb included)
        vm.expectCall(address(brains), abi.encodeCall(OutguardBrains.learn, (p, sn, mv)));
        _cool();
        g0 = gasleft();
        vm.prank(p);
        game.reveal(p, mv, SALT);
        t.reveal = g0 - gasleft();
    }

    function _line(string memory tag, Turn memory t) internal pure returns (string memory) {
        return string.concat(
            tag, ": snapshot view ", vm.toString(t.snapshot), " commit ", vm.toString(t.commit), " think ", vm.toString(t.think[0]), "/",
            vm.toString(t.think[1]), "/", vm.toString(t.think[2]), " reveal ", vm.toString(t.reveal), " (missed run starts ", vm.toString(t.missed), ")\n"
        );
    }

    /// independent expectation of the effective notebooks: the stored payload faded by the Rules library with the missed count
    function _expectedNb(address p, uint8 pm) internal view returns (uint256[3] memory nb) {
        (uint256 g2, uint256 rec) = engine.nbRaw(p, pm);
        nb = [rec & type(uint128).max, g2, (rec >> 128) & type(uint32).max];
        nb = R.fadeNb(nb, engine.fadePolicy(pm), uint32(rec >> 192) - uint32(rec >> 160));
    }

    // ---------------------------------------------------------------- item 2: first use / own-mode repeat / interleaved / missed 0..5

    function test_s6f_snapshotFlows() public {
        string memory out = "snapshot / fade cost in REAL flows (set 1 = FULL chips), complete cold txs\n";
        for (uint8 pm = 1; pm <= 2; pm++) {
            address p = _np();
            string memory nm = pm == 1 ? "Medium" : "Hard";
            // first use of the mode: the record is all zero, epoch 0 -> 1 at begin, nothing written yet
            uint256 sg = _start(p, 1, pm, address(0));
            Turn memory t = _turn(p);
            out = string.concat(out, nm, " FIRST use: startRun ", vm.toString(sg), "\n", _line("  run1 turn1", t));
            assertEq(keccak256(abi.encode(_expectedNb(p, pm))), keccak256(abi.encode(engine.notebooksOf(p, pm))), "effective nb == independent fade");
            t = _turn(p);
            out = string.concat(out, _line("  run1 turn2 (missed 0)", t));
            // own-mode repeat + missed 0..5: k empty runs (start + forfeit) between two played turns
            for (uint256 k; k <= 5; k++) {
                // k empty runs (start + forfeit, no turn played) since the last write of this mode's notebooks = k missed run starts
                for (uint256 j; j < k; j++) {
                    _endForfeit(p);
                    _start(p, 1, pm, address(0));
                }
                // k == 0: a later turn of the same run is missed 0 (above); here every k >= 1 adds run starts without a write
                uint256[3] memory exp = _expectedNb(p, pm);
                uint256[3] memory got = engine.notebooksOf(p, pm);
                assertEq(keccak256(abi.encode(exp)), keccak256(abi.encode(got)), "effective nb == independent fade");
                assertEq(keccak256(abi.encode(engine.snapshot(p).nb)), keccak256(abi.encode(got)), "snapshot nb == notebooksOf");
                if (k >= 1) {
                    t = _turn(p);
                    assertEq(t.missed, k, "missed run starts == empty runs");
                    out = string.concat(out, _line(string.concat("  ", nm, " repeat, empty runs before this turn ", vm.toString(k)), t));
                }
            }
        }
        // interleaved: Medium, Hard, Medium: missed counts only the OWN mode's run starts
        address q = _np();
        _start(q, 1, 1, address(0));
        Turn memory a = _turn(q);
        _endForfeit(q);
        _start(q, 1, 2, address(0));
        _turn(q);
        _endForfeit(q);
        _start(q, 1, 1, address(0));
        Turn memory b = _turn(q);
        assertEq(b.missed, 1, "interleaved: Medium missed only its own one run start (Hard starts do not count)");
        out = string.concat(out, _line("interleaved M, H, M: first Medium turn", a), _line("interleaved M, H, M: second Medium turn", b));
        console2.log(out);
        vm.writeFile("test/fork/out/s6f-snapshot-flows.txt", out);
    }

    /// pure view cost of the snapshot by context: missed 0..7, 100 x payload (record-like random / dense / zero), per mode
    function test_s6f_snapshotScan() public {
        string memory out = "Engine.snapshot gas (cold view) by notebook context\n";
        for (uint8 pm; pm <= 2; pm++) {
            curMode = pm;
            string memory line = string.concat("mode ", vm.toString(uint256(pm)), ":");
            uint32[7] memory ms = [uint32(0), 1, 2, 3, 4, 7, 100];
            for (uint256 mi; mi < ms.length; mi++) {
                for (uint256 pl; pl < 3; pl++) {
                    address p = _np();
                    vm.prank(p);
                    game.startRun(address(0), 0, 1, pm, prevRun(address(game)));
                    uint256[3] memory nb = pl == 0 ? [uint256(keccak256("a")), uint256(keccak256("b")), uint256(keccak256("c"))] : [uint256(0), 0, 0];
                    _putNbX(p, nb, ms[mi], pl == 1);
                    _cool();
                    uint256 g0 = gasleft();
                    engine.snapshot(p);
                    uint256 u = g0 - gasleft();
                    line = string.concat(line, " [m", vm.toString(uint256(ms[mi])), pl == 0 ? " rec " : (pl == 1 ? " dense " : " zero "), vm.toString(u), "]");
                }
            }
            out = string.concat(out, line, "\n");
        }
        console2.log(out);
        vm.writeFile("test/fork/out/s6f-snapshot-scan.txt", out);
    }

    // ---------------------------------------------------------------- item 7 (forge side): common personal memory, separate shared notebooks

    function _personalHash(address p) internal view returns (bytes32 h) {
        bytes32 lay = enc.layoutId();
        for (uint256 i; i < 133; i++) {
            h = keccak256(abi.encode(h, brains.personalWord(p, lay, i)));
        }
    }

    function _nbHash(address p, uint8 pm) internal view returns (bytes32) {
        return keccak256(abi.encode(engine.notebooksOf(p, pm)));
    }

    /// The guards' PERSONAL notebook (Brains, keyed by layout, not by play mode) is common to the three modes: an Easy turn writes it, the next run in
    /// Medium starts from the same words and updates the same words, Hard likewise. The SHARED notebooks (Engine, one per play mode) stay separate:
    /// a turn in one mode never touches another mode's notebooks.
    function test_s6f_commonPersonalMemory() public {
        address p = _np();
        _start(p, 1, 0, address(0));
        bytes32 empty = _personalHash(p);
        _turn(p);
        bytes32 hE = _personalHash(p);
        assertTrue(hE != empty, "an Easy turn wrote the personal words");
        bytes32 nbE = _nbHash(p, 0);
        _endForfeit(p);
        _start(p, 1, 1, address(0));
        assertEq(_personalHash(p), hE, "a Medium run starts from the same personal memory");
        bytes32 nbH0 = _nbHash(p, 2);
        _turn(p);
        bytes32 hM = _personalHash(p);
        assertTrue(hM != hE, "the Medium turn updated the SAME personal words");
        assertEq(_nbHash(p, 0), nbE, "Medium turn: Easy notebooks untouched");
        assertEq(_nbHash(p, 2), nbH0, "Medium turn: Hard notebooks untouched");
        bytes32 nbM = _nbHash(p, 1);
        _endForfeit(p);
        _start(p, 1, 2, address(0));
        assertEq(_personalHash(p), hM, "a Hard run starts from the same personal memory");
        _turn(p);
        assertTrue(_personalHash(p) != hM, "the Hard turn updated the SAME personal words");
        assertEq(_nbHash(p, 0), nbE, "Hard turn: Easy notebooks untouched");
        assertEq(_nbHash(p, 1), nbM, "Hard turn: Medium notebooks untouched");
        assertTrue(_nbHash(p, 2) != nbH0, "Hard turn: Hard notebooks changed");
    }

    // ---------------------------------------------------------------- item 5: lifecycle gas

    function test_s6f_lifeStartForfeit() public {
        string memory out = "startRun gas (complete cold tx): first epoch | repeat | with session key; commit; forfeit (anyone, after the window)\n";
        for (uint16 e = 1; e <= 2; e++) {
            for (uint8 m; m <= 2; m++) {
                address p = _np();
                uint256 first = _start(p, e, m, address(0));
                assertEq(engine.playMode(p), m, "the run is in the requested play mode");
                uint256 g0 = gasleft();
                vm.prank(p);
                _commitLive(p, keccak256("c"));
                uint256 cm = g0 - gasleft();
                (, uint40 cb) = game.getCommit(p);
                vm.roll(uint256(cb) + game.WINDOW() + 1);
                g0 = gasleft();
                vm.prank(address(0xBEEF));
                game.forfeit(p, ridOf(address(game), p));
                uint256 ff = g0 - gasleft();
                uint256 rep = _start(p, e, m, address(0));
                _endForfeit(p);
                uint256 key = _start(p, e, m, address(0x5E55));
                uint256 three;
                if (m == 0) {
                    _endForfeit(p);
                    vm.prank(p);
                    g0 = gasleft();
                    game.startRun(address(0), 0, e, prevRun(address(game))); // the 3-arg overload (Easy)
                    three = g0 - gasleft();
                }
                out = string.concat(
                    out, "set ", vm.toString(uint256(e)), " mode ", vm.toString(uint256(m)), ": first ", vm.toString(first), " repeat ", vm.toString(rep),
                    " +session key ", vm.toString(key), m == 0 ? string.concat(" 3-arg ", vm.toString(three)) : "", " | commit ", vm.toString(cm),
                    " forfeit ", vm.toString(ff), "\n"
                );
            }
        }
        console2.log(out);
        vm.writeFile("test/fork/out/s6f-life-start.txt", out);
    }

    function _findOffer(uint16 e, uint8 mode) internal returns (bytes32 found, uint8 mvFound) {
        ed = e;
        vm.prank(player);
        game.startRun(address(0), 0, e, mode, prevRun(address(game)));
        Setup[] memory su = _setupsFor(3);
        for (uint256 si; si < su.length; si++) {
            uint256 s0 = vm.snapshotState();
            _put(su[si]);
            uint8 mask = game.legalMoves(player);
            for (uint8 mv; mv < 4; mv++) {
                if ((mask >> mv) & 1 == 0) continue;
                uint256 s1 = vm.snapshotState();
                bytes32 hh = _hash(player, mv);
                vm.prank(player);
                game.commit(player, hh, ridOf(address(game), player), turnOf(address(game), player));
                for (uint8 g; g < 3; g++) {
                    vm.prank(player);
                    brains.think(player, g, ridOf(address(game), player), turnOf(address(game), player));
                }
                (, uint40 cb) = game.getCommit(player);
                vm.roll(uint256(cb) + 2);
                for (uint256 b; b < 12; b++) {
                    uint256 s2 = vm.snapshotState();
                    bytes32 bh = keccak256(abi.encode("offer", si, mv, b));
                    (bool ok,) = _revealOnce(mv, 30_000_000, bh, cb);
                    if (ok && game.getRun(player).status == RESCUE_PENDING) {
                        vm.revertToState(s2);
                        _revealOnce(mv, 30_000_000, bh, cb); // keep this state
                        return (bh, mv);
                    }
                    vm.revertToState(s2);
                }
                vm.revertToState(s1);
            }
            vm.revertToState(s0);
        }
        revert("no rescue offer found");
    }

    function test_s6f_lifeRescue() public {
        string memory out = "rescue lifecycle gas (complete cold tx) after a catch with an offer: pay (player) | accept via pay | decline (player) | decline after expiry (stranger) | startRun finalising an expired offer\n";
        for (uint16 e = 1; e <= 2; e++) {
            for (uint8 m; m <= 2; m++) {
                _findOffer(e, m);
                IOutguardEngine.Snapshot memory before_ = engine.snapshot(player);
                uint8 pm = engine.playMode(player);
                uint256 price = OutguardBribes(address(bribes)).price(player);
                uint256 until = game.pendingUntil(player);
                uint32 rid = game.getRun(player).runId;
                vm.deal(player, 10 ether);
                uint256 nbRec;
                if (pm != 0) (, nbRec) = engine.nbRaw(player, pm);
                // pay -> acceptRescue -> engine.resume: no begin, so no epoch bump and no re-fade
                uint256 s = vm.snapshotState();
                _cool();
                uint256 g0 = gasleft();
                vm.prank(player);
                bribes.pay{value: price}(player, rid, usedOf(address(bribes), player, rid));
                uint256 payG = g0 - gasleft();
                assertEq(game.getRun(player).status, R.ACTIVE, "paid: ACTIVE");
                if (pm != 0) {
                    (, uint256 nbRec2) = engine.nbRaw(player, pm);
                    assertEq(nbRec2, nbRec, "resume: the notebook record (payload, stamp, epoch) is untouched: no re-fade, no epoch bump");
                }
                assertEq(keccak256(abi.encode(engine.snapshot(player).nb)), keccak256(abi.encode(before_.nb)), "resume: effective notebooks unchanged");
                vm.revertToState(s);
                s = vm.snapshotState();
                _cool();
                uint32 dRid = ridOf(address(game), player);
                g0 = gasleft();
                vm.prank(player);
                game.declineRescue(player, dRid, uint40(until));
                uint256 decG = g0 - gasleft();
                assertEq(game.getRun(player).status, R.CAUGHT, "declined");
                vm.revertToState(s);
                vm.roll(until + 1);
                s = vm.snapshotState();
                _cool();
                g0 = gasleft();
                vm.prank(address(0xBEEF));
                game.declineRescue(player, dRid, uint40(until));
                uint256 expG = g0 - gasleft();
                vm.revertToState(s);
                s = vm.snapshotState();
                _cool();
                g0 = gasleft();
                vm.prank(player);
                game.startRun(address(0), 0, e, m, prevRun(address(game)));
                uint256 finG = g0 - gasleft();
                vm.revertToState(s);
                out = string.concat(
                    out, "set ", vm.toString(uint256(e)), " mode ", vm.toString(uint256(m)), ": pay ", vm.toString(payG), " decline ", vm.toString(decG),
                    " expiry-decline ", vm.toString(expG), " startRun-finalises ", vm.toString(finG), "\n"
                );
            }
        }
        console2.log(out);
        vm.writeFile("test/fork/out/s6f-life-rescue.txt", out);
    }

    /// abandonRetired: the pins change (the processor implementation's code differs when a new Brains is built), the old set is retired
    function test_s6f_lifeAbandonRetired() public {
        string memory out = "abandonRetired gas (complete cold tx)\n";
        for (uint8 m; m <= 2; m++) {
            address p = _np();
            _start(p, 1, m, address(0));
            if (m == 0) {
                vm.prank(p);
                vm.expectRevert(OutguardKernel.NotRetired.selector);
                game.abandonRetired(p, ridOf(address(game), p));
            }
            // retire: a Brains built after the implementation's code changed has other pins (every set of the old Brains is then retired)
            address impl = 0x977f217887E085D298Cb3819cDAD5A0ee35F29B2;
            if (m == 0) {
                vm.etch(impl, bytes.concat(impl.code, hex"00"));
                OutguardBrains nb = new OutguardBrains(address(PROC), BEACON, P3Consts.SETTLE_RESERVE);
                game.setOpen(false);
                vm.roll(game.closedAt() + 401);
                brains.upgradeToAndCall(address(nb), "");
                game.setOpen(true);
            }
            assertTrue(brains.isRetired(1), "set 1 retired");
            _cool();
            uint256 g0 = gasleft();
            vm.prank(p);
            game.abandonRetired(p, ridOf(address(game), p));
            uint256 u = g0 - gasleft();
            assertEq(game.getRun(p).status, R.CAUGHT, "abandoned: CAUGHT");
            out = string.concat(out, "mode ", vm.toString(uint256(m)), ": ", vm.toString(u), "\n");
        }
        console2.log(out);
        vm.writeFile("test/fork/out/s6f-life-abandon.txt", out);
    }
}

/// S6f item 6: the one-transaction deployment with the REAL chips (both sets) on the fork.
contract S6fDeployTest is P3Base {
    Encoder219 internal enc;
    OutguardDeployer.Impls internal im;

    function setUp() public {
        _tape();
        enc = new Encoder219();
        im = OutguardDeployer.Impls(
            address(new OutguardKernel()), address(new OutguardEngine()),
            address(new OutguardBrains(address(PROC), BEACON, P3Consts.SETTLE_RESERVE)), address(new OutguardBribes())
        );
    }

    function _sets(bool badHash) internal view returns (OutguardDeployer.GuardSet[] memory sets) {
        sets = new OutguardDeployer.GuardSet[](2);
        uint256[4] memory ev = [P3Consts.EV_FULL_G0, P3Consts.EV_FULL_G1, P3Consts.EV_FULL_G2, P3Consts.EV_JOINT];
        for (uint256 g; g < 3; g++) {
            sets[0].chipIds[g] = chipId[g];
            sets[0].encoders[g] = address(enc);
            sets[0].evalGas[g] = ev[g];
            sets[0].netlistHashes[g] = badHash && g == 2 ? bytes32(uint256(1)) : nlHash[g];
            sets[1].chipIds[g] = chipId[3];
            sets[1].encoders[g] = address(enc);
            sets[1].evalGas[g] = ev[3];
            sets[1].netlistHashes[g] = nlHash[3];
        }
    }

    function test_s6f_deploySizeGas() public {
        OutguardDeployer.GuardSet[] memory sets = _sets(false);
        bytes memory init = bytes.concat(type(OutguardDeployer).creationCode, abi.encode(im, address(this), address(0x7EA5), uint256(1e14), sets));
        console2.log("OutguardDeployer initcode incl. exact constructor args (bytes)", init.length);
        console2.log("  creation code alone", type(OutguardDeployer).creationCode.length, "constructor args", init.length - type(OutguardDeployer).creationCode.length);
        assertLt(init.length, 49_152, "initcode above the EIP-3860 limit 49,152");
        uint256 g0 = gasleft();
        OutguardDeployer d = new OutguardDeployer(im, address(this), address(0x7EA5), 1e14, sets);
        uint256 used = g0 - gasleft();
        console2.log("deployment tx gas (forge --isolate, incl. 21000 + 32000 create + initcode calldata + code deposit)", used);
        string memory s = string.concat("initcode ", vm.toString(init.length), " bytes (limit 49152), deploy gas ", vm.toString(used), "\nruntime sizes (bytes, limit 24576): deployer ", vm.toString(address(d).code.length));
        s = string.concat(s, " kernel proxy ", vm.toString(d.kernel().code.length), " engine proxy ", vm.toString(d.engine().code.length));
        s = string.concat(s, " | impl kernel ", vm.toString(im.kernel.code.length), " engine ", vm.toString(im.engine.code.length), " brains ", vm.toString(im.brains.code.length), " bribes ", vm.toString(im.bribes.code.length), " encoder219 ", vm.toString(address(enc).code.length), "\n");
        for (uint256 i; i < 4; i++) {
            assertLt(i == 0 ? im.kernel.code.length : i == 1 ? im.engine.code.length : i == 2 ? im.brains.code.length : im.bribes.code.length, 24_576, "runtime size");
        }
        console2.log(s);
        vm.writeFile("test/fork/out/s6f-deploy.txt", s);
    }

    function test_s6f_deployAtomic() public {
        // a failure in the MIDDLE of the constructor (the Brains refuses a set whose netlist hash is wrong, after the proxies exist)
        address dAddr = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        OutguardDeployer.GuardSet[] memory bad = _sets(true);
        vm.expectRevert();
        new OutguardDeployer(im, address(this), address(0x7EA5), 1e14, bad);
        assertEq(dAddr.code.length, 0, "no deployer left behind");
        for (uint64 n = 1; n <= 4; n++) {
            assertEq(vm.computeCreateAddress(dAddr, n).code.length, 0, "no proxy left behind");
        }
        // an implementation without code is refused before anything is created
        OutguardDeployer.Impls memory im2 = im;
        im2.brains = address(0xdead);
        address d2 = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.expectRevert(abi.encodeWithSelector(OutguardDeployer.NoCode.selector, address(0xdead)));
        new OutguardDeployer(im2, address(this), address(0x7EA5), 1e14, _sets(false));
        assertEq(vm.computeCreateAddress(d2, 1).code.length, 0, "no proxy left behind (no-code impl)");
    }

    function test_s6f_deployIdentitiesAndOwnership() public {
        OutguardDeployer d = new OutguardDeployer(im, address(this), address(0x7EA5), 1e14, _sets(false));
        OutguardKernel g = OutguardKernel(d.kernel());
        OutguardBrains b = OutguardBrains(d.brains());
        // bindings (atomic: read back inside the constructor, re-read here)
        assertEq(g.engine(), d.engine(), "kernel.engine");
        assertEq(OutguardEngine(d.engine()).kernel(), address(g), "engine.kernel");
        assertEq(g.brains(), address(b), "kernel.brains");
        assertEq(b.kernel(), address(g), "brains.kernel");
        assertEq(b.engine(), d.engine(), "brains.engine");
        assertEq(OutguardBribes(d.bribes()).kernel(), address(g), "bribes.kernel");
        assertEq(g.rescueModule(), d.bribes(), "rescue module");
        // v2 sets / editions: edition 0 legacy v1 house; edition i = rules v2 on set i, rescue ON, open
        assertEq(g.editionCount(), 3);
        assertEq(g.getEdition(0).rulesVersion, g.RULES_VERSION(), "edition 0 legacy v1");
        for (uint16 i = 1; i <= 2; i++) {
            OutguardKernel.Edition memory e = g.getEdition(i);
            assertEq(e.rulesVersion, g.RULES_VERSION_NO_AMBUSH(), "edition rules v3");
            assertEq(e.modeConfigHash, g.MODE_NO_AMBUSH_HASH(), "edition play-mode hash");
            assertEq(e.brainsSetId, i, "edition id == set id");
            assertEq(e.rescuePolicy, g.RESCUE_ON(), "rescue on");
            assertTrue(e.open && b.isSetOpen(i), "edition + set open");
            (, OutguardBrains.GuardCfg[3] memory gc) = b.getSet(i);
            for (uint256 k; k < 3; k++) {
                assertEq(gc[k].chipId, i == 1 ? chipId[k] : chipId[3], "set chip");
                assertEq(gc[k].netlistHash, i == 1 ? nlHash[k] : nlHash[3], "set netlist");
            }
        }
        // accept ALL owners before open: closed until then; the deployer contract is owner, this test the pending owner
        address[4] memory mods = [address(g), d.engine(), address(b), d.bribes()];
        assertTrue(!g.isOpen(), "deployer leaves the Kernel closed");
        vm.expectRevert(OutguardKernel.GameClosed.selector);
        g.startRun(address(0), 0, 1, 0, prevRun(address(g)));
        for (uint256 i; i < 4; i++) {
            assertEq(OutguardEngine(mods[i]).owner(), address(d), "deployer owns until acceptance");
            assertEq(OutguardEngine(mods[i]).pendingOwner(), address(this), "owner nominated");
        }
        vm.expectRevert(); // not the owner yet: OwnableUnauthorizedAccount
        g.setOpen(true);
        g.acceptOwnership();
        OutguardEngine(mods[1]).acceptOwnership();
        b.acceptOwnership();
        OutguardBribes(mods[3]).acceptOwnership();
        for (uint256 i; i < 4; i++) assertEq(OutguardEngine(mods[i]).owner(), address(this), "owner after accept");
        g.setOpen(true);
        for (uint8 m; m <= 2; m++) {
            for (uint16 e = 1; e <= 2; e++) {
                address p = address(uint160(0x3333) + uint160(m * 10 + e));
                vm.prank(p);
                g.startRun(address(0), 0, e, m, prevRun(address(g)));
                assertEq(g.getRun(p).status, R.ACTIVE);
            }
        }
        vm.prank(address(0x4444));
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.PlayModeNotInEdition.selector, uint16(0), uint8(1)));
        g.startRun(address(0), 0, 0, 1, prevRun(address(g)));
    }
}

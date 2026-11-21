// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";
import {OutguardEngine} from "../src/OutguardEngine.sol";
import {IOutguardEngine} from "../src/IOutguardEngine.sol";

/// The Engine on its own: this test contract IS its Kernel (so it can call every writer directly).
contract OutguardEngineTest is Test {
    OutguardEngine internal eng;
    address internal player = address(0xBEEF);
    address internal stranger = address(0xBAD);

    function setUp() public {
        address impl = address(new OutguardEngine());
        eng = OutguardEngine(
            address(new ERC1967Proxy(impl, abi.encodeCall(OutguardEngine.initialize, (address(this), address(this)))))
        );
    }

    IOutguardEngine.Forecasts internal none;

    function _step(uint8 move, uint256 seed) internal returns (IOutguardEngine.Outcome memory) {
        return eng.step(player, move, seed, none);
    }

    function _cp(uint256[3] memory a) internal pure returns (uint256[3] memory c) {
        c = [a[0], a[1], a[2]];
    }

    function _first(uint8 mask) internal pure returns (uint8 m) {
        while ((mask >> m) & 1 == 0) m++;
    }

    /// reference last-6, written the way sim/brain_p4.py:96-101 does it: l6 = (tuple(l6) + (move,))[-6:]
    function _model(uint8[] memory h) internal pure returns (uint16 packed, uint8 len) {
        uint256 start = h.length > 6 ? h.length - 6 : 0;
        for (uint256 i = start; i < h.length; i++) {
            packed |= uint16(uint256(h[i]) << (2 * (i - start)));
            len++;
        }
    }

    // ------------------------------------------------------------------ last6

    /// plays 40 turns (new runs when one ends); after EVERY step the engine's last6 equals the model
    function test_last6_matchesSimSemantics_acrossRuns() public {
        eng.begin(player, 0, 0);
        uint8[] memory h = new uint8[](0);
        for (uint256 t; t < 40; t++) {
            uint8 mask = eng.legalMoves(player);
            if (mask == 0) {
                // the run ended: a new run resets the history, notebooks stay
                eng.begin(player, 0, 0);
                IOutguardEngine.Snapshot memory fresh = eng.snapshot(player);
                assertEq(fresh.last6, 0);
                assertEq(fresh.last6Len, 0);
                h = new uint8[](0);
                mask = eng.legalMoves(player);
            }
            // spread the picks over the legal moves so the history is not constant
            uint8 pick = uint8(t % 4);
            while ((mask >> pick) & 1 == 0) pick = (pick + 1) % 4;
            _step(pick, uint256(keccak256(abi.encode("s", t))));
            uint8[] memory h2 = new uint8[](h.length + 1);
            for (uint256 i; i < h.length; i++) h2[i] = h[i];
            h2[h.length] = pick;
            h = h2;
            (uint16 want, uint8 wantLen) = _model(h);
            IOutguardEngine.Snapshot memory sn = eng.snapshot(player);
            assertEq(sn.last6, want, "last6 packed");
            assertEq(sn.last6Len, wantLen, "last6 len");
            assertLe(sn.last6Len, 6);
        }
    }

    /// pinned vector: moves A,A,H,H,A,H,H,A (computed outside Solidity with the sim's rule (l6 + (m,))[-6:])
    ///   after 1: [0]            after 3: [0,0,3]
    ///   after 6: [0,0,3,3,0,3]  -> 0|0<<2|3<<4|3<<6|0<<8|3<<10
    ///   after 8: [3,3,0,3,3,0]  -> 3|3<<2|0<<4|3<<6|3<<8|0<<10
    function test_last6_pinnedVector() public {
        // Cell --A--> Hall --A--> Engine Room, then H (stay) repeatedly; seeds chosen so no catch ends the run
        eng.begin(player, 0, 0);
        uint8[8] memory mv = [uint8(0), 0, 3, 3, 0, 3, 3, 0];
        for (uint256 t; t < 8; t++) {
            _step(mv[t], uint256(keccak256(abi.encode("pin", t))));
            if (t == 0) {
                assertEq(eng.snapshot(player).last6, 0);
                assertEq(eng.snapshot(player).last6Len, 1);
            }
            if (t == 2) {
                assertEq(eng.snapshot(player).last6, uint16(0 | (0 << 2) | (3 << 4)));
                assertEq(eng.snapshot(player).last6Len, 3);
            }
            if (t == 5) {
                assertEq(eng.snapshot(player).last6, uint16(0 | (0 << 2) | (3 << 4) | (3 << 6) | (0 << 8) | (3 << 10)));
                assertEq(eng.snapshot(player).last6Len, 6);
            }
        }
        assertEq(eng.snapshot(player).last6, uint16(3 | (3 << 2) | (0 << 4) | (3 << 6) | (3 << 8) | (0 << 10)));
        assertEq(eng.snapshot(player).last6Len, 6);
    }

    /// a catch does NOT reset last6 (same rule as last4, OutguardRules.sol:635); the caught move is the newest entry
    function test_last6_keptThroughCatch() public {
        bool found;
        for (uint256 seedBase; seedBase < 200 && !found; seedBase++) {
            eng.begin(player, 0, 0);
            for (uint256 t; t < 6; t++) {
                uint8 mask = eng.legalMoves(player);
                if (mask == 0) break;
                uint8 mv = _first(mask);
                IOutguardEngine.Snapshot memory b = eng.snapshot(player);
                IOutguardEngine.Outcome memory o = _step(mv, uint256(keccak256(abi.encode(seedBase, t))));
                IOutguardEngine.Snapshot memory a = eng.snapshot(player);
                if (a.s.catches > b.s.catches && o.status == R.ACTIVE && b.last6Len >= 1) {
                    // caught (1st or 2nd catch): history kept and grown, newest = the move just played
                    assertEq(a.s.room, 0, "caught -> Cell");
                    assertEq(a.last6Len, b.last6Len < 6 ? b.last6Len + 1 : 6);
                    assertEq((a.last6 >> (2 * (a.last6Len - 1))) & 3, mv, "newest = the move just played");
                    if (b.last6Len < 6) assertEq(a.last6 & ((uint16(1) << (2 * b.last6Len)) - 1), b.last6, "older kept");
                    found = true;
                    break;
                }
            }
        }
        assertTrue(found, "a non-final catch with history was found");
    }

    function test_last6_resetAtRunStart_notebooksKept() public {
        eng.begin(player, 0, 0);
        _step(0, 1);
        _step(0, 2);
        IOutguardEngine.Snapshot memory a = eng.snapshot(player);
        assertGt(a.last6Len, 0);
        assertTrue(a.nb[0] != 0 || a.nb[1] != 0 || a.nb[2] != 0, "learned something");
        eng.begin(player, 0, 0);
        IOutguardEngine.Snapshot memory b = eng.snapshot(player);
        assertEq(b.last6, 0);
        assertEq(b.last6Len, 0);
        assertEq(b.nb[0], a.nb[0]);
        assertEq(b.nb[1], a.nb[1]);
        assertEq(b.nb[2], a.nb[2]);
        assertEq(b.s.hist, 15);
        assertEq(b.s.turn, 0);
    }

    // ------------------------------------------------------------------ modes

    function test_mode0_resolvesLikeRulesAndIgnoresForecasts() public {
        eng.begin(player, 0, 0);
        IOutguardEngine.Snapshot memory b = eng.snapshot(player);
        IOutguardEngine.Forecasts memory junk = IOutguardEngine.Forecasts([uint8(7), 7, 7], [uint8(7), 7, 7], [uint8(7), 7, 7]);
        (R.State memory want, uint256[3] memory nbWant,) = R.resolve(b.s, b.nb, 0, 77);
        eng.step(player, 0, 77, junk); // junk forecasts would revert BadChipOutput if they were read
        IOutguardEngine.Snapshot memory a = eng.snapshot(player);
        assertEq(keccak256(abi.encode(a.s)), keccak256(abi.encode(want)));
        assertEq(a.nb[0], nbWant[0]);
        assertEq(a.nb[1], nbWant[1]);
        assertEq(a.nb[2], nbWant[2]);
    }

    /// mode 1 must equal R.resolveWithChips turn by turn, and the inputs must be able to tell it from R.resolve
    /// (at least one turn where the chips' forecast changes the outcome)
    function test_mode1_resolvesWithChipsForecasts() public {
        uint256 differed;
        uint256 turns;
        for (uint256 run; run < 6; run++) {
            eng.begin(player, 0, 1);
            assertEq(eng.snapshot(player).mode, 1);
            for (uint256 t; t < 24; t++) {
                uint8 mask = eng.legalMoves(player);
                if (mask == 0) break;
                IOutguardEngine.Snapshot memory b = eng.snapshot(player);
                IOutguardEngine.Forecasts memory f;
                uint8 hi = 3;
                while ((mask >> hi) & 1 == 0) hi--;
                for (uint8 g; g < 3; g++) {
                    // top = the LAST legal move, second = the first, conf 3 (M0 on thin notebooks rarely says that)
                    f.top[g] = hi;
                    f.second[g] = _first(mask);
                    f.conf[g] = 3;
                }
                uint8 mv = uint8((t + run) % 4);
                while ((mask >> mv) & 1 == 0) mv = (mv + 1) % 4;
                uint256 seed = uint256(keccak256(abi.encode(run, t)));
                // resolve() updates its notebook argument IN PLACE (memory aliasing): each call gets its own copies
                (R.State memory chips, uint256[3] memory nbC,) =
                    R.resolveWithChips(_cpS(b.s), _cp(b.nb), mv, seed, f.top, f.second, f.conf);
                (R.State memory house,,) = R.resolve(_cpS(b.s), _cp(b.nb), mv, seed);
                eng.step(player, mv, seed, f);
                IOutguardEngine.Snapshot memory a = eng.snapshot(player);
                assertEq(keccak256(abi.encode(a.s)), keccak256(abi.encode(chips)), "engine == resolveWithChips");
                assertEq(a.nb[0], nbC[0]);
                assertEq(a.nb[1], nbC[1]);
                assertEq(a.nb[2], nbC[2]);
                if (keccak256(abi.encode(chips)) != keccak256(abi.encode(house))) differed++;
                turns++;
            }
        }
        assertGt(turns, 20, "turns compared");
        assertGt(differed, 0, "inputs discriminate: chips and house differ on some turn");
    }

    function _cpS(R.State memory a) internal pure returns (R.State memory) {
        return abi.decode(abi.encode(a), (R.State));
    }

    function test_mode1_badForecastReverts_namedRulesError() public {
        eng.begin(player, 0, 1);
        IOutguardEngine.Forecasts memory bad = IOutguardEngine.Forecasts([uint8(0), 0, 0], [uint8(0), 0, 0], [uint8(0), 0, 4]);
        vm.expectRevert(abi.encodeWithSelector(R.BadChipOutput.selector, uint8(0), uint8(0), uint8(4)));
        eng.step(player, 0, 1, bad);
    }

    function test_begin_badMode() public {
        vm.expectRevert(abi.encodeWithSelector(OutguardEngine.BadMode.selector, uint8(2)));
        eng.begin(player, 0, 2);
    }

    // ------------------------------------------------------------------ guards

    function test_onlyKernel_everyWriterRevertsNotKernel() public {
        eng.begin(player, 0, 0);
        vm.startPrank(stranger);
        vm.expectRevert(OutguardEngine.NotKernel.selector);
        eng.begin(player, 0, 0);
        vm.expectRevert(OutguardEngine.NotKernel.selector);
        eng.step(player, 0, 1, none);
        vm.expectRevert(OutguardEngine.NotKernel.selector);
        eng.resume(player);
        vm.expectRevert(OutguardEngine.NotKernel.selector);
        eng.end(player);
        vm.stopPrank();
        // and nothing changed
        assertEq(eng.snapshot(player).s.turn, 0);
        assertEq(eng.snapshot(player).s.status, R.ACTIVE);
    }

    function test_step_needsActiveRun() public {
        vm.expectRevert(OutguardEngine.NotActive.selector);
        eng.step(player, 0, 1, none); // never begun (status 0 == ACTIVE must not fool it)
        eng.begin(player, 0, 0);
        eng.end(player);
        vm.expectRevert(OutguardEngine.NotActive.selector);
        eng.step(player, 0, 1, none); // CAUGHT
    }

    function test_resume_needsCaught() public {
        vm.expectRevert(OutguardEngine.NotResumable.selector);
        eng.resume(player); // never begun
        eng.begin(player, 0, 0);
        vm.expectRevert(OutguardEngine.NotResumable.selector);
        eng.resume(player); // ACTIVE
        eng.end(player);
        eng.resume(player);
        IOutguardEngine.Snapshot memory a = eng.snapshot(player);
        assertEq(a.s.status, R.ACTIVE);
        assertEq(a.s.room, 0);
        assertEq(a.s.pos2, R.G2_HOME);
    }

    function test_legalMoves_zeroWhenNotActive() public {
        assertEq(eng.legalMoves(player), 0, "never begun");
        eng.begin(player, 0, 0);
        assertTrue(eng.legalMoves(player) != 0);
        eng.end(player);
        assertEq(eng.legalMoves(player), 0, "CAUGHT");
    }

    function test_illegalMove_revertsRulesError_stateUntouched() public {
        eng.begin(player, 0, 0);
        vm.expectRevert(abi.encodeWithSelector(R.IllegalMove.selector, uint8(0), uint8(1)));
        eng.step(player, 1, 1, none); // Cell has no R
        assertEq(eng.snapshot(player).last6Len, 0);
        assertEq(eng.snapshot(player).s.turn, 0);
    }

    function test_initialize_zeroKernelReverts() public {
        address impl = address(new OutguardEngine());
        vm.expectRevert(OutguardEngine.ZeroAddress.selector);
        new ERC1967Proxy(impl, abi.encodeCall(OutguardEngine.initialize, (address(this), address(0))));
    }

    function test_layoutSlotIsErc7201() public pure {
        bytes32 id = keccak256("outguardx.engine.v1");
        bytes32 slot = keccak256(abi.encode(uint256(id) - 1)) & ~bytes32(uint256(0xff));
        assertEq(slot, 0xe9a90263238fa7a85f776beaec685b28a00b6f8d89e205836565944578943d00);
    }
}

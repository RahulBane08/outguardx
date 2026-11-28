// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {console2} from "forge-std/Test.sol";
import {VectorBase} from "./VectorBase.sol";
import {KernelBase} from "./KernelBase.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";
import {OutguardKernel} from "../src/OutguardKernel.sol";
import {IRescueRun} from "../src/IOutguardRescue.sol";
import {ridOf, turnOf, prevRun} from "./RunIdOf.sol";

/// Per-rule unit tests (each reuses a Python vector found by tag) + contract commit/reveal flow + gas.
contract OutguardXTest is VectorBase, KernelBase {
    address internal player = address(0xBEEF);

    function setUp() public {
        _loadVectors();
        _deployStack(address(this));
        vm.roll(1000);
    }

    // ---------------------------------------------------------------- unit tests, one per rule

    function test_rule_illegalMove_revertsWithRoomAndMove() public {
        // hand-built: Cell (0) has no R door
        R.State memory s = _fresh();
        vm.expectRevert(abi.encodeWithSelector(R.IllegalMove.selector, uint8(0), uint8(1)));
        this.ext(s, 1);
        // and a vector tagged illegal_move
        uint256 i = _find("illegal_move", 0);
        V memory v = _vec(i);
        vm.expectRevert(abi.encodeWithSelector(R.IllegalMove.selector, v.before.room, v.move));
        this.extV(v);
    }

    function test_rule_chute_oneWay() public {
        // Yard (4) -S-> Office (5)
        assertEq(R.dest(4, 2), 5, "Yard S -> Office");
        // Office (5) has no door back to the Yard: none of A,R,S,H lands on 4
        for (uint8 m; m < 4; m++) {
            assertTrue(R.dest(5, m) != 4, "Office has no way to the Yard");
        }
        (V memory v, R.State memory a,,) = _run(_find("chute", 0));
        assertEq(v.before.room, 4);
        assertEq(a.room, 5);
    }

    function test_rule_stairsNoHide() public {
        assertEq(R.dest(6, 3), R.NONE, "no Hide on West Stairs");
        assertEq(R.dest(7, 3), R.NONE, "no Hide on East Stairs");
        assertEq(R.dest(3, 3), 3, "Hide is fine in the Engine Room");
        uint256 i = _find("stairs_no_hide", 0);
        V memory v = _vec(i);
        assertEq(v.move, 3);
        vm.expectRevert(abi.encodeWithSelector(R.IllegalMove.selector, v.before.room, uint8(3)));
        this.extV(v);
    }

    function test_rule_gateOpen_firstAStaysOnStairs() public {
        (V memory v, R.State memory a,,) = _run(_find("gate_open", 0));
        assertEq(v.before.opening, 0);
        assertEq(v.move, 0);
        assertEq(a.room, v.before.room, "first A stays on the stairs");
        assertEq(a.opening, 1, "gate half-open");
        assertEq(a.status, 0, "still ACTIVE");
    }

    function test_rule_gateCancel_RorSClosesGate() public {
        (V memory v, R.State memory a,,) = _run(_find("gate_cancel", 0));
        assertEq(v.before.opening, 1);
        assertTrue(v.move == 1 || v.move == 2, "R or S");
        assertEq(a.opening, 0);
        assertTrue(a.room != v.before.room, "the prisoner really moved");
    }

    function test_rule_gateExit_secondAEscapes() public {
        (V memory v, R.State memory a,,) = _run(_find("gate_exit", 0));
        assertEq(v.before.opening, 1);
        assertEq(v.move, 0);
        assertEq(a.status, R.ESCAPED);
        assertTrue(a.room >= 8, "ends on a gate room");
    }

    function test_rule_endCatch() public {
        (V memory v,,, uint256[55] memory ev) = _run(_find("end_catch", 0));
        assertEq(ev[0], 1, "caught");
        // some catcher guard was placed on the prisoner's destination
        bool found;
        for (uint256 g; g < 4; g++) {
            if (ev[43 + 3 * g] == 1 && ev[44 + 3 * g] == ev[4] && (ev[8] >> g) & 1 == 1) found = true;
        }
        assertTrue(found, "a catcher ended on dest");
        assertLt(v.before.catches, 3);
    }

    function test_rule_swapCatch() public {
        (V memory v,,, uint256[55] memory ev) = _run(_find("swap_catch", 0));
        assertEq(ev[0], 1, "caught");
        assertTrue(ev[9] != 0, "a swap catcher exists");
        for (uint256 g; g < 3; g++) {
            if ((ev[9] >> g) & 1 == 1) {
                uint8[3] memory p = [v.before.pos1, v.before.pos2, v.before.pos3];
                assertEq(p[g], ev[4], "guard started on the prisoner's destination");
                assertEq(ev[44 + 3 * g], v.before.room, "guard ended on the prisoner's start room");
                assertTrue(ev[44 + 3 * g] != ev[4], "swap-only: not an endpoint catch");
            }
        }
    }

    function test_rule_catchSendsToCellAndG2Home() public {
        (, R.State memory a,,) = _run(_find("catch_to_cell_g2_home", 0));
        assertEq(a.room, 0, "Cell");
        assertEq(a.pos2, R.G2_HOME, "G2 back at the Office");
        assertEq(a.status, R.ACTIVE);
        assertEq(a.stun1 + a.stun2 + a.stun3, 0, "stun cleared by a catch");
    }

    function test_rule_threeCatchesEndTheRun() public {
        (V memory v, R.State memory a,,) = _run(_find("three_catches", 0));
        assertEq(v.before.catches, 2);
        assertEq(a.catches, 3);
        assertEq(a.status, R.CAUGHT);
    }

    function test_rule_timeoutAt24() public {
        (V memory v, R.State memory a,,) = _run(_find("timeout_24", 0));
        assertEq(v.before.turn, 23);
        assertEq(a.turn, 24);
        assertEq(a.status, R.TIMEOUT);
    }

    function test_rule_escape() public {
        (, R.State memory a,,) = _run(_find("escape", 0));
        assertEq(a.status, R.ESCAPED);
    }

    function test_rule_dangerAndStun() public {
        (V memory v, R.State memory a,,) = _run(_find("danger_up", 0));
        assertGt(a.alert, v.before.alert);
        (, R.State memory b,,) = _run(_find("stun", 0));
        assertGt(uint256(b.stun1) + b.stun2 + b.stun3, 0, "some guard stunned");
    }

    function test_rule_lockdown() public {
        (, R.State memory a,, uint256[55] memory ev) = _run(_find("lockdown", 0));
        assertEq(ev[2], 1, "lockdown_started");
        assertEq(a.alert, 3);
        assertEq(a.lock, R.LOCK_TURNS);
    }

    function test_rule_lockdownAddsG1bAmbusher() public {
        // a vector played at alert 3: the 4th plan slot (G1b) is present with q = 8192
        uint256 n = _count();
        bool seen;
        for (uint256 i; i < n && !seen; i++) {
            if (vm.parseJsonUint(json, _k(i, "map")) != 0 || vm.parseJsonBool(json, _k(i, "illegal"))) continue;
            uint256[] memory sb = vm.parseJsonUintArray(json, _k(i, "state_before"));
            if (sb[4] != 3) continue;
            (,,, uint256[55] memory ev) = _run(i);
            assertEq(ev[39], 1, "G1b present in lockdown");
            assertEq(ev[41], 8192, "G1b q");
            seen = true;
        }
        assertTrue(seen, "found a lockdown-turn vector");
    }

    function test_rule_last4NotResetByCatch() public {
        (V memory v, R.State memory a,,) = _run(_find("last4_across_catch", 0));
        assertTrue(v.before.last4Len >= 1);
        uint8[4] memory b = [v.before.l0, v.before.l1, v.before.l2, v.before.l3];
        uint8[4] memory c = [a.l0, a.l1, a.l2, a.l3];
        uint256 len = v.before.last4Len;
        uint256 wantLen = len < 4 ? len + 1 : 4;
        assertEq(a.last4Len, wantLen, "length grew (or stayed 4)");
        // the new move is the newest entry
        assertEq(c[wantLen - 1], v.move, "newest = the move just played, even though caught");
        // earlier entries kept (shifted by one when full)
        if (len < 4) {
            for (uint256 k; k < len; k++) {
                assertEq(c[k], b[k]);
            }
        } else {
            for (uint256 k; k < 3; k++) {
                assertEq(c[k], b[k + 1]);
            }
        }
    }

    function test_rule_notebookLearnPlusOneOthersMinusOne() public {
        // fresh notebooks (0): playing move A from hist 15 raises only A's counter in ctx 15 for G1
        R.State memory s = _fresh();
        uint256[3] memory nb;
        (, uint256[3] memory nbA,) = R.resolve(s, nb, 0, uint256(keccak256("x")));
        assertEq((nbA[0] >> (8 * 15)) & 0xFF, 1, "G1 ctx15: A=1, R,S,H stay 0 (saturate at 0)");
        // G2 ctx = room*4 + last = 0*4 + 3 (hist 15 -> last = 3)
        assertEq((nbA[1] >> (8 * 3)) & 0xFF, 1);
        // G3 ctx = last = 3
        assertEq((nbA[2] >> (8 * 3)) & 0xFF, 1);
        // learn again from a saturated state: 3 stays 3, others 0 stay 0
        uint256[3] memory sat = [uint256(3) << (8 * 15), uint256(3) << (8 * 3), uint256(3) << (8 * 3)];
        (, uint256[3] memory nb2,) = R.resolve(s, sat, 0, uint256(keccak256("y")));
        assertEq((nb2[0] >> (8 * 15)) & 0xFF, 3, "saturates at 3");
        // the other move R was 2 -> 1
        uint256[3] memory two = [uint256(2) << (8 * 15 + 2), uint256(0), uint256(0)];
        (, uint256[3] memory nb3,) = R.resolve(s, two, 0, uint256(keccak256("z")));
        assertEq((nb3[0] >> (8 * 15)) & 0xFF, 1 | (1 << 2), "A 0->1, R 2->1");
    }

    // ---------------------------------------------------------------- contract flow

    address internal sk = address(0x5E55);
    address internal stranger = address(0xBAD);
    bytes32 internal constant SALT = keccak256("salt");
    bytes32 internal constant PINNED = 0x5d32070d55091a68f9aeff282d4c4d2bbb4635b4e555f7f04a4a5984f7d476ea;

    uint40 internal constant FAR = type(uint40).max;
    address internal sk2 = address(0x5E56);

    /// frontend hash: abi.encode(player, runId, turn, move, salt, chainid, kernel, editionId) = 8 words = 256 bytes
    function _h(address p, uint32 runId, uint8 turn, uint8 move, bytes32 salt) internal view returns (bytes32) {
        return keccak256(abi.encode(p, runId, turn, move, salt, block.chainid, address(game), uint16(0)));
    }

    /// the hash for `move` at the player's CURRENT run and turn (makes an external call: compute it BEFORE vm.prank)
    function _hNow(uint8 move) internal view returns (bytes32) {
        IRescueRun.Run memory r = game.getRun(player);
        return _h(player, r.runId, r.turn, move, SALT);
    }

    function _start() internal {
        vm.prank(player);
        game.startRun(sk, FAR, 0, prevRun(address(game)));
    }

    function _startKey(address key, uint40 exp) internal {
        vm.prank(player);
        game.startRun(key, exp, 0, prevRun(address(game)));
    }

    function _commit(uint8 move) internal returns (uint256 cb) {
        cb = vm.getBlockNumber();
        bytes32 h = _hNow(move);
        vm.prank(player);
        game.commit(player, h, ridOf(address(game), player), turnOf(address(game), player));
    }

    function _commitAs(address who, uint8 move) internal returns (uint256 cb) {
        cb = vm.getBlockNumber();
        bytes32 h = _hNow(move);
        vm.prank(who);
        game.commit(player, h, ridOf(address(game), player), turnOf(address(game), player));
    }

    /// commit, run out the window, forfeit: the run ends CAUGHT
    function _endRun() internal {
        _commit(0);
        vm.roll(vm.getBlockNumber() + 201);
        game.forfeit(player, ridOf(address(game), player));
        assertEq(game.getRun(player).status, R.CAUGHT);
    }

    /// mine to commitBlock+2 and give the seed block a hash
    function _mineToReveal(uint256 cb) internal {
        vm.roll(cb + 2);
        vm.setBlockhash(cb + 1, keccak256("x"));
    }

    function _firstLegal(address p) internal view returns (uint8 mv) {
        uint8 mask = game.legalMoves(p);
        while ((mask >> mv) & 1 == 0) mv++;
    }

    /// commit `move`, mine to commitBlock+2 with a chosen blockhash, reveal. Returns the seed the contract must use.
    function _play(uint8 move, uint256 bhSeed) internal returns (uint256 seed) {
        IRescueRun.Run memory before = game.getRun(player);
        uint256 cb = _commit(move);
        vm.roll(cb + 2);
        bytes32 bh = keccak256(abi.encode("bh", bhSeed));
        vm.setBlockhash(cb + 1, bh);
        vm.prank(player);
        game.reveal(player, move, SALT);
        seed = uint256(keccak256(abi.encode(bh, player, before.runId, before.turn)));
    }

    function test_flow_multiTurnRunMatchesLibrary() public {
        _start();
        R.State memory s = _fresh();
        uint256[3] memory nb;
        uint256 t;
        for (; t < 30; t++) {
            IRescueRun.Run memory r = game.getRun(player);
            if (r.status != R.ACTIVE) break;
            uint8 mv = _firstLegal(player);
            uint256 seed = _play(mv, t);
            (s, nb,) = R.resolve(s, nb, mv, seed);
            _assertRunEqState(game.getRun(player), s, t);
            (uint256 g1, uint256 g2, uint256 g3) = game.getNotebooks(player);
            assertEq(g1, nb[0], "nb G1");
            assertEq(g2, nb[1], "nb G2");
            assertEq(g3, nb[2], "nb G3");
        }
        assertGt(t, 0);
        assertTrue(game.getRun(player).status != R.ACTIVE, "run reached escape / caught / timeout");
    }

    function _assertRunEqState(IRescueRun.Run memory r, R.State memory s, uint256 t) internal pure {
        string memory m = string.concat("turn ", vm.toString(t), " ");
        assertEq(r.room, s.room, string.concat(m, "room"));
        assertEq(r.hist, s.hist, string.concat(m, "hist"));
        assertEq(r.turn, s.turn, string.concat(m, "turn"));
        assertEq(r.catches, s.catches, string.concat(m, "catches"));
        assertEq(r.alert, s.alert, string.concat(m, "alert"));
        assertEq(r.lock, s.lock, string.concat(m, "lock"));
        assertEq(r.stun, s.stun1 | (s.stun2 << 1) | (s.stun3 << 2), string.concat(m, "stun mask"));
        assertEq(r.pos1, s.pos1, string.concat(m, "pos1"));
        assertEq(r.pos2, s.pos2, string.concat(m, "pos2"));
        assertEq(r.pos3, s.pos3, string.concat(m, "pos3"));
        assertEq(r.w1, s.w1, string.concat(m, "w1"));
        assertEq(r.w3, s.w3, string.concat(m, "w3"));
        assertEq(r.status, s.status, string.concat(m, "status"));
        assertEq(r.opening, s.opening, string.concat(m, "opening"));
        assertEq(r.last4Len, s.last4Len, string.concat(m, "last4Len"));
        // last4: oldest move in the LOW bits
        assertEq(r.last4 & 3, s.l0, string.concat(m, "last4[0]"));
        assertEq((r.last4 >> 2) & 3, s.l1, string.concat(m, "last4[1]"));
        assertEq((r.last4 >> 4) & 3, s.l2, string.concat(m, "last4[2]"));
        assertEq((r.last4 >> 6) & 3, s.l3, string.concat(m, "last4[3]"));
        assertFalse(r.committed);
        assertEq(r.commitBlock, 0);
        assertTrue(r.started);
    }

    function test_flow_last4PackedOldestLow() public {
        _start();
        // moves from the Cell: A (->Hall 1), A (->Engine 3), H (stay), H -> last4 = A,A,H,H
        _play(0, 1);
        _play(0, 2);
        _play(3, 3);
        _play(3, 4);
        IRescueRun.Run memory r = game.getRun(player);
        if (r.status != 0) return; // a catch ended the run: nothing to assert (library test covers packing)
        assertEq(r.last4Len, 4);
        assertEq(r.last4, uint8(0 | (0 << 2) | (3 << 4) | (3 << 6)), "A,A,H,H oldest low");
    }

    function test_flow_startRunSetsRunIdAndKey() public {
        _start();
        assertEq(game.getRun(player).runId, 1);
        (address k, uint40 ke, uint32 kr) = game.sessionKey(player);
        assertEq(k, sk);
        assertEq(ke, FAR);
        assertEq(kr, 1, "key bound to run 1");
        assertTrue(game.getRun(player).started);
        assertEq(game.getRun(stranger).runId, 0, "ids are per player");
    }

    // ---------------------------------------------------------------- reverts, named selectors

    function test_revert_noActiveRun_beforeStart() public {
        vm.prank(player);
        vm.expectRevert(OutguardKernel.NoActiveRun.selector);
        game.commit(player, _h(player, 0, 0, 0, SALT), ridOf(address(game), player), turnOf(address(game), player));
    }

    function test_revert_noActiveRun_afterEnd() public {
        _start();
        _endRun();
        bytes32 h = _hNow(0);
        vm.prank(player);
        vm.expectRevert(OutguardKernel.NoActiveRun.selector);
        game.commit(player, h, ridOf(address(game), player), turnOf(address(game), player));
    }

    function test_revert_alreadyCommitted() public {
        _start();
        _commit(0);
        bytes32 h = _hNow(0);
        vm.prank(player);
        vm.expectRevert(OutguardKernel.AlreadyCommitted.selector);
        game.commit(player, h, ridOf(address(game), player), turnOf(address(game), player));
    }

    /// a delayed duplicate of turn N's commit (wallet retry / key + wallet race) that lands after turn N resolved must
    /// revert, not park N's hash at turn N+1 (unrevealable: BadReveal forever, forfeit = CAUGHT the only exit)
    function test_revert_staleCommit_wrongTurn() public {
        _start();
        IRescueRun.Run memory r0 = game.getRun(player);
        uint8 mv = _firstLegal(player);
        bytes32 h0 = _hNow(mv); // the hash the duplicate carries: made for turn r0.turn
        _play(mv, 1);
        IRescueRun.Run memory r1 = game.getRun(player);
        assertEq(r1.status, R.ACTIVE, "fixture: the run continues after turn 0");
        assertEq(r1.turn, r0.turn + 1, "fixture: turn advanced");
        vm.prank(player);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.WrongTurn.selector, r0.turn, r1.turn));
        game.commit(player, h0, r0.runId, r0.turn);
        // nothing was parked: the player can still commit turn 1 with the hash made for turn 1
        _commit(_firstLegal(player));
        (bytes32 stored,) = game.getCommit(player);
        assertEq(stored, _hNow(_firstLegal(player)), "turn-1 commit stored");
    }

    /// a commit made in an earlier run cannot land on the next run
    function test_revert_staleCommit_wrongRun() public {
        _start();
        IRescueRun.Run memory r0 = game.getRun(player);
        bytes32 h0 = _hNow(0);
        _endRun();
        _start();
        IRescueRun.Run memory r1 = game.getRun(player);
        assertEq(r1.turn, r0.turn, "fixture: same turn number (0) in the new run, so only the run id differs");
        vm.prank(player);
        vm.expectRevert(abi.encodeWithSelector(OutguardKernel.WrongRun.selector, r0.runId, r1.runId));
        game.commit(player, h0, r0.runId, r0.turn);
    }

    function test_revert_notCommitted_reveal() public {
        vm.startPrank(player);
        vm.expectRevert(OutguardKernel.NotCommitted.selector); // never started
        game.reveal(player, 0, SALT);
        game.startRun(sk, FAR, 0, prevRun(address(game)));
        vm.expectRevert(OutguardKernel.NotCommitted.selector); // started, nothing committed
        game.reveal(player, 0, SALT);
        vm.stopPrank();
    }

    function test_revert_notAuthorized_commitAndReveal() public {
        _start();
        bytes32 h = _hNow(0);
        vm.prank(stranger);
        vm.expectRevert(OutguardKernel.NotAuthorized.selector);
        game.commit(player, h, ridOf(address(game), player), turnOf(address(game), player));
        uint256 cb = _commit(0);
        vm.roll(cb + 2);
        vm.setBlockhash(cb + 1, keccak256("x"));
        vm.prank(stranger);
        vm.expectRevert(OutguardKernel.NotAuthorized.selector);
        game.reveal(player, 0, SALT);
    }

    function test_revert_badReveal_wrongSaltAndWrongMove() public {
        _start();
        uint256 cb = _commit(0);
        vm.roll(cb + 2);
        vm.setBlockhash(cb + 1, keccak256("x"));
        vm.startPrank(player);
        vm.expectRevert(OutguardKernel.BadReveal.selector);
        game.reveal(player, 0, keccak256("other salt"));
        vm.expectRevert(OutguardKernel.BadReveal.selector);
        game.reveal(player, 3, SALT); // H instead of A
        game.reveal(player, 0, SALT); // the true pair works
        vm.stopPrank();
        assertEq(game.getRun(player).turn, 1);
    }

    function test_hashFormat_isDomainBoundAbiEncode256Bytes() public {
        vm.chainId(196); // X Layer
        // literal 8 x 32-byte words, built by hand: player, runId, turn, move, salt, chainid, kernel, editionId
        bytes memory lit = bytes.concat(
            bytes32(uint256(uint160(player))),
            bytes32(uint256(1)),
            bytes32(uint256(0)),
            bytes32(uint256(2)),
            SALT,
            bytes32(uint256(196)),
            bytes32(uint256(uint160(address(game)))),
            bytes32(uint256(0))
        );
        assertEq(lit.length, 256);
        assertEq(_h(player, 1, 0, 2, SALT), keccak256(lit));
        // pinned value computed outside Solidity (kernel proxy = 0xF62849F9A0B5Bf2913b396098F7c7019b51A820a: the default test contract's 3rd create):
        // cast keccak $(cast abi-encode "f(address,uint32,uint8,uint8,bytes32,uint256,address,uint16)" 0xBEEF 1 0 2 keccak("salt") 196 0xF62849F9A0B5Bf2913b396098F7c7019b51A820a 0)
        assertEq(_h(player, 1, 0, 2, SALT), PINNED);
        assertTrue(_h(player, 1, 0, 2, SALT) != keccak256(abi.encode(player, uint32(1), uint8(0), uint8(2), SALT)), "not the old 5-word hash");
        // the contract accepts exactly this hash at run 1, turn 0
        _start();
        vm.prank(player);
        game.commit(player, keccak256(lit), ridOf(address(game), player), turnOf(address(game), player));
        _mineToReveal(vm.getBlockNumber());
        vm.prank(player);
        game.reveal(player, 2, SALT);
    }

    function test_domain_chainBound_hashFromOtherChainIsBadReveal() public {
        vm.chainId(196);
        _start();
        bytes32 other = keccak256(abi.encode(player, uint32(1), uint8(0), uint8(0), SALT, uint256(1), address(game), uint16(0)));
        vm.prank(player);
        game.commit(player, other, ridOf(address(game), player), turnOf(address(game), player));
        _mineToReveal(vm.getBlockNumber());
        vm.prank(player);
        vm.expectRevert(OutguardKernel.BadReveal.selector);
        game.reveal(player, 0, SALT);
    }

    function test_domain_kernelBound_hashOfAnotherDeploymentIsBadReveal() public {
        _start();
        bytes32 other = keccak256(abi.encode(player, uint32(1), uint8(0), uint8(0), SALT, block.chainid, address(0xDEAD), uint16(0)));
        vm.prank(player);
        game.commit(player, other, ridOf(address(game), player), turnOf(address(game), player));
        _mineToReveal(vm.getBlockNumber());
        vm.prank(player);
        vm.expectRevert(OutguardKernel.BadReveal.selector);
        game.reveal(player, 0, SALT);
    }

    function test_domain_editionBound_hashOfAnotherEditionIsBadReveal() public {
        _start(); // edition 0
        bytes32 other = keccak256(abi.encode(player, uint32(1), uint8(0), uint8(0), SALT, block.chainid, address(game), uint16(1)));
        vm.prank(player);
        game.commit(player, other, ridOf(address(game), player), turnOf(address(game), player));
        _mineToReveal(vm.getBlockNumber());
        vm.prank(player);
        vm.expectRevert(OutguardKernel.BadReveal.selector);
        game.reveal(player, 0, SALT);
    }

    function test_revert_tooEarly_and_windowBoundaries() public {
        _start();
        vm.roll(100);
        _commit(0); // commitBlock 100
        vm.startPrank(player);
        vm.expectRevert(OutguardKernel.TooEarly.selector); // same block
        game.reveal(player, 0, SALT);
        vm.roll(101);
        vm.expectRevert(OutguardKernel.TooEarly.selector);
        game.reveal(player, 0, SALT);
        vm.roll(301);
        vm.expectRevert(OutguardKernel.WindowClosed.selector);
        game.reveal(player, 0, SALT);
        vm.roll(300); // last revealable block
        vm.setBlockhash(101, keccak256("h101"));
        game.reveal(player, 0, SALT);
        vm.stopPrank();
        assertEq(game.getRun(player).turn, 1);
    }

    function test_boundary_102_ok() public {
        _start();
        vm.roll(100);
        _commit(0);
        vm.roll(102);
        vm.setBlockhash(101, keccak256("h101"));
        vm.prank(player);
        game.reveal(player, 0, SALT);
        assertEq(game.getRun(player).turn, 1);
    }

    function test_revert_seedUnavailable() public {
        _start();
        uint256 cb = _commit(0);
        vm.roll(cb + 2);
        vm.setBlockhash(cb + 1, bytes32(0));
        vm.prank(player);
        vm.expectRevert(OutguardKernel.SeedUnavailable.selector);
        game.reveal(player, 0, SALT);
    }

    function test_revert_runActive_startedActiveEvenAtTurn0() public {
        _start();
        vm.prank(player);
        vm.expectRevert(OutguardKernel.RunActive.selector);
        game.startRun(sk, FAR, 0, prevRun(address(game)));
    }

    function test_revert_runActive_midRun() public {
        _start();
        _play(0, 5);
        if (game.getRun(player).status == R.ACTIVE) {
            vm.prank(player);
            vm.expectRevert(OutguardKernel.RunActive.selector);
            game.startRun(sk, FAR, 0, prevRun(address(game)));
        }
    }

    function test_revert_pendingCommit_startRun() public {
        _start();
        _commit(0);
        vm.prank(player);
        vm.expectRevert(OutguardKernel.PendingCommit.selector);
        game.startRun(sk, FAR, 0, prevRun(address(game)));
        // after the window it is still pending until forfeit clears it
        vm.roll(vm.getBlockNumber() + 500);
        vm.prank(player);
        vm.expectRevert(OutguardKernel.PendingCommit.selector);
        game.startRun(sk, FAR, 0, prevRun(address(game)));
        game.forfeit(player, ridOf(address(game), player));
        vm.prank(player);
        game.startRun(sk, FAR, 0, prevRun(address(game))); // now allowed
        assertEq(game.getRun(player).runId, 2);
    }

    function test_setSessionKey_doesNotTouchPendingCommit() public {
        _start();
        uint256 cb = _commit(0);
        (bytes32 h0, uint40 b0) = game.getCommit(player);
        vm.prank(player);
        game.setSessionKey(address(0x1234), FAR, prevRun(address(game)));
        (bytes32 h1, uint40 b1) = game.getCommit(player);
        assertEq(h1, h0);
        assertEq(b1, b0);
        assertEq(b1, cb);
        assertTrue(game.getRun(player).committed);
        // the old key is out, the new one is in; the player can still reveal
        vm.roll(cb + 2);
        vm.setBlockhash(cb + 1, keccak256("x"));
        vm.prank(sk);
        vm.expectRevert(OutguardKernel.NotAuthorized.selector);
        game.reveal(player, 0, SALT);
        vm.prank(address(0x1234));
        game.reveal(player, 0, SALT);
    }

    // ---------------------------------------------------------------- session key

    function test_sessionKey_canCommitAndReveal_strangerCannot() public {
        _start();
        uint256 cb = vm.getBlockNumber();
        _commitAs(sk, 0);
        vm.roll(cb + 2);
        vm.setBlockhash(cb + 1, keccak256("x"));
        vm.prank(stranger);
        vm.expectRevert(OutguardKernel.NotAuthorized.selector);
        game.reveal(player, 0, SALT);
        vm.prank(sk);
        game.reveal(player, 0, SALT);
        assertEq(game.getRun(player).turn, 1);
    }

    // ---------------------------------------------------------------- forfeit

    function test_forfeit_boundaries_anyoneCanCall() public {
        _start();
        vm.roll(100);
        _commit(0);
        vm.roll(300);
        vm.prank(stranger);
        vm.expectRevert(OutguardKernel.ForfeitTooEarly.selector);
        game.forfeit(player, ridOf(address(game), player));
        vm.roll(301);
        vm.prank(stranger);
        game.forfeit(player, ridOf(address(game), player));
        assertEq(game.getRun(player).status, R.CAUGHT);
    }

    function test_revert_forfeit_notCommitted_andOnlyOnce() public {
        vm.expectRevert(OutguardKernel.NotCommitted.selector);
        game.forfeit(player, ridOf(address(game), player)); // never started
        _start();
        vm.expectRevert(OutguardKernel.NotCommitted.selector);
        game.forfeit(player, ridOf(address(game), player)); // started, nothing pending
        _commit(0);
        vm.roll(vm.getBlockNumber() + 201);
        vm.expectEmit(true, false, false, true);
        emit OutguardKernel.Forfeited(player, 1, 0);
        game.forfeit(player, ridOf(address(game), player));
        vm.expectRevert(OutguardKernel.NotCommitted.selector); // second call
        game.forfeit(player, ridOf(address(game), player));
    }

    function test_forfeit_endsRun_leavesEverythingElse() public {
        _start();
        // play a few turns so hist / notebooks / catches have content
        for (uint256 t; t < 3; t++) {
            if (game.getRun(player).status != R.ACTIVE) break;
            _play(_firstLegal(player), 40 + t);
        }
        IRescueRun.Run memory b = game.getRun(player);
        assertEq(b.status, R.ACTIVE, "fixed seeds keep the run alive; change them if the rules change");
        assertGt(b.turn, 0);
        (uint256 n1, uint256 n2, uint256 n3) = game.getNotebooks(player);
        _commit(_firstLegal(player));
        vm.roll(vm.getBlockNumber() + 201);
        vm.prank(stranger);
        game.forfeit(player, ridOf(address(game), player));
        IRescueRun.Run memory a = game.getRun(player);
        assertEq(a.status, R.CAUGHT, "run over");
        assertEq(a.catches, b.catches, "catches unchanged");
        assertEq(a.hist, b.hist, "hist unchanged");
        assertEq(a.turn, b.turn, "turn unchanged");
        assertEq(a.room, b.room);
        assertEq(a.alert, b.alert);
        assertEq(a.pos1, b.pos1);
        assertEq(a.pos2, b.pos2);
        assertEq(a.pos3, b.pos3);
        assertEq(a.last4, b.last4);
        assertFalse(a.committed, "commit cleared");
        (bytes32 h,) = game.getCommit(player);
        assertEq(h, bytes32(0));
        (uint256 m1, uint256 m2, uint256 m3) = game.getNotebooks(player);
        assertEq(m1, n1);
        assertEq(m2, n2);
        assertEq(m3, n3);
    }

    function test_forfeit_endsRunEvenWithZeroCatches() public {
        // the discriminating case for "ends the run" vs "counts one catch": fresh run, catches 0
        _start();
        _commit(0);
        vm.roll(vm.getBlockNumber() + 201);
        game.forfeit(player, ridOf(address(game), player));
        IRescueRun.Run memory r = game.getRun(player);
        assertEq(r.catches, 0);
        assertEq(r.status, R.CAUGHT);
        assertEq(game.legalMoves(player), 0);
    }

    function test_illegalCommittedMove_revealReverts_forfeitEndsRun() public {
        _start();
        // Cell has no R (move 1): the commit is hidden, so it is accepted
        uint256 cb = _commit(1);
        vm.roll(cb + 2);
        vm.setBlockhash(cb + 1, keccak256("x"));
        vm.prank(player);
        vm.expectRevert(abi.encodeWithSelector(R.IllegalMove.selector, uint8(0), uint8(1)));
        game.reveal(player, 1, SALT);
        assertTrue(game.getRun(player).committed, "commit stays after the reverted reveal");
        // no way to commit another move
        bytes32 h = _hNow(0);
        vm.prank(player);
        vm.expectRevert(OutguardKernel.AlreadyCommitted.selector);
        game.commit(player, h, ridOf(address(game), player), turnOf(address(game), player));
        // window runs out: reveal closed, forfeit open
        vm.roll(cb + 201);
        vm.prank(player);
        vm.expectRevert(OutguardKernel.WindowClosed.selector);
        game.reveal(player, 1, SALT);
        game.forfeit(player, ridOf(address(game), player));
        assertEq(game.getRun(player).status, R.CAUGHT);
    }

    function test_flow_notebooksPersistAcrossRuns() public {
        _start();
        uint256 t;
        while (game.getRun(player).status == R.ACTIVE && t < 40) {
            _play(_firstLegal(player), 100 + t);
            t++;
        }
        assertTrue(game.getRun(player).status != R.ACTIVE, "run ended");
        (uint256 a1, uint256 a2, uint256 a3) = game.getNotebooks(player);
        assertTrue(a1 != 0 || a2 != 0 || a3 != 0, "learned something");
        _start();
        (uint256 b1, uint256 b2, uint256 b3) = game.getNotebooks(player);
        assertEq(b1, a1, "G1 notebook kept");
        assertEq(b2, a2, "G2 notebook kept");
        assertEq(b3, a3, "G3 notebook kept");
        IRescueRun.Run memory n = game.getRun(player);
        assertEq(n.turn, 0);
        assertEq(n.hist, 15);
        assertEq(n.last4Len, 0);
        assertEq(n.catches, 0);
        assertEq(n.status, 0);
        assertEq(n.room, 0);
        assertEq(n.runId, 2);
    }

    // ---------------------------------------------------------------- session key: expiry (inclusive), run binding

    function test_key_expiry_commitAtExpiryBlock_ok() public {
        // "the key is live through its expiry block": expiry 1500: block 1500 => ok
        _startKey(sk, 1500);
        vm.roll(1500);
        uint256 cb = _commitAs(sk, 0);
        assertEq(cb, 1500);
        assertTrue(game.getRun(player).committed);
    }

    function test_key_expiry_commitAfterExpiry_KeyExpired() public {
        // expiry 1500: block 1501 => KeyExpired; the player's own wallet is unaffected
        _startKey(sk, 1500);
        vm.roll(1501);
        bytes32 h = _hNow(0);
        vm.prank(sk);
        vm.expectRevert(OutguardKernel.KeyExpired.selector);
        game.commit(player, h, ridOf(address(game), player), turnOf(address(game), player));
        vm.prank(player);
        game.commit(player, h, ridOf(address(game), player), turnOf(address(game), player));
    }

    function test_key_expiry_revealAtExpiryBlockOk() public {
        _startKey(sk, 1003); // commit at 1000, reveal block 1002 and 1003 are inside the key life
        uint256 cb = _commitAs(sk, 0);
        vm.roll(cb + 3); // 1003 == expiry
        vm.setBlockhash(cb + 1, keccak256("x"));
        vm.prank(sk);
        game.reveal(player, 0, SALT);
        assertEq(game.getRun(player).turn, 1);
    }

    function test_key_expiry_betweenCommitAndReveal_keyExpired_playerStillOk() public {
        _startKey(sk, 1005);
        uint256 cb = _commitAs(sk, 0); // block 1000, key live
        vm.roll(1006); // key dead (1006 > 1005), reveal window open until 1200
        vm.setBlockhash(cb + 1, keccak256("x"));
        vm.prank(sk);
        vm.expectRevert(OutguardKernel.KeyExpired.selector);
        game.reveal(player, 0, SALT);
        assertTrue(game.getRun(player).committed, "failed key reveal changed nothing");
        vm.prank(player);
        game.reveal(player, 0, SALT);
        assertEq(game.getRun(player).turn, 1);
    }

    function test_key_runId_startRunZeroKillsOldKey_KeyWrongRun() public {
        _start(); // run 1, key sk
        _endRun();
        vm.prank(player);
        game.startRun(address(0), 0, 0, prevRun(address(game))); // run 2, key slot NOT written
        (address k, uint40 ke, uint32 kr) = game.sessionKey(player);
        assertEq(k, sk, "old key still stored");
        assertEq(ke, FAR);
        assertEq(kr, 1, "but bound to run 1");
        assertEq(game.getRun(player).runId, 2);
        bytes32 h = _hNow(0);
        vm.prank(sk);
        vm.expectRevert(OutguardKernel.KeyWrongRun.selector);
        game.commit(player, h, ridOf(address(game), player), turnOf(address(game), player));
        vm.prank(player); // the wallet still plays
        game.commit(player, h, ridOf(address(game), player), turnOf(address(game), player));
    }

    function test_key_runId_newKeyAtNewRun_oldKeyNotAuthorized() public {
        _start(); // run 1, key sk
        _endRun();
        _startKey(sk2, FAR); // run 2, key sk2
        bytes32 h = _hNow(0);
        vm.prank(sk);
        vm.expectRevert(OutguardKernel.NotAuthorized.selector);
        game.commit(player, h, ridOf(address(game), player), turnOf(address(game), player));
        vm.prank(sk2);
        game.commit(player, h, ridOf(address(game), player), turnOf(address(game), player));
        assertTrue(game.getRun(player).committed);
    }

    function test_key_runId_setAfterRunEndedThenStartZero_KeyWrongRun() public {
        _start(); // run 1
        _endRun();
        vm.prank(player);
        game.setSessionKey(sk2, FAR, prevRun(address(game))); // bound to run 1 (the ended run)
        (,, uint32 kr) = game.sessionKey(player);
        assertEq(kr, 1);
        vm.prank(player);
        game.startRun(address(0), 0, 0, prevRun(address(game))); // run 2
        bytes32 h = _hNow(0);
        vm.prank(sk2);
        vm.expectRevert(OutguardKernel.KeyWrongRun.selector);
        game.commit(player, h, ridOf(address(game), player), turnOf(address(game), player));
    }

    function test_key_setSessionKey_bindsToCurrentRun() public {
        _start();
        _endRun();
        _startKey(address(0), 0); // run 2, no key
        vm.prank(player);
        game.setSessionKey(sk2, FAR, prevRun(address(game)));
        (address k,, uint32 kr) = game.sessionKey(player);
        assertEq(k, sk2);
        assertEq(kr, 2);
        bytes32 h = _hNow(0);
        vm.prank(sk2);
        game.commit(player, h, ridOf(address(game), player), turnOf(address(game), player));
    }

    // ---------------------------------------------------------------- hash domain separation

    function test_domain_turnBound_hashOfPreviousTurnIsBadReveal() public {
        _start();
        _play(0, 1); // turn 0 -> 1 (A from the Cell is legal)
        IRescueRun.Run memory r = game.getRun(player);
        assertEq(r.turn, 1);
        assertEq(r.status, R.ACTIVE);
        bytes32 old = _h(player, r.runId, 0, 0, SALT); // same move/salt/run, turn t-1
        vm.prank(player);
        game.commit(player, old, ridOf(address(game), player), turnOf(address(game), player));
        _mineToReveal(vm.getBlockNumber());
        vm.prank(player);
        vm.expectRevert(OutguardKernel.BadReveal.selector);
        game.reveal(player, 0, SALT);
    }

    function test_domain_runBound_hashOfPreviousRunIsBadReveal() public {
        _start();
        _endRun(); // run 1 over
        _start(); // run 2, turn 0
        bytes32 old = _h(player, 1, 0, 0, SALT); // same move/salt/turn, run n-1
        vm.prank(player);
        game.commit(player, old, ridOf(address(game), player), turnOf(address(game), player));
        _mineToReveal(vm.getBlockNumber());
        vm.prank(player);
        vm.expectRevert(OutguardKernel.BadReveal.selector);
        game.reveal(player, 0, SALT);
    }

    function test_domain_playerBound_hashOfAnotherPlayerIsBadReveal() public {
        _start();
        bytes32 other = _h(stranger, 1, 0, 0, SALT); // same run/turn/move/salt, other player
        vm.prank(player);
        game.commit(player, other, ridOf(address(game), player), turnOf(address(game), player));
        _mineToReveal(vm.getBlockNumber());
        vm.prank(player);
        vm.expectRevert(OutguardKernel.BadReveal.selector);
        game.reveal(player, 0, SALT);
    }

    // ---------------------------------------------------------------- gas

    function test_gas_reveal_and_commit() public {
        _start();
        // first reveal ever: notebooks are zero slots (SSTORE 0 -> nonzero), cold
        (uint256 c1, uint256 g1) = _turnGas(0, 1);
        console2.log("commit gas (cold, first):", c1);
        console2.log("reveal gas, FIRST turn (cold, fresh notebook slots):", g1);
        uint256 total;
        uint256 ctotal;
        uint256 n;
        for (uint256 t = 2; t < 8; t++) {
            if (game.getRun(player).status != R.ACTIVE) break;
            (uint256 c, uint256 g) = _turnGas(_firstLegal(player), t);
            total += g;
            ctotal += c;
            n++;
        }
        if (n > 0) {
            console2.log("commit gas, typical later turn (cold, avg of n):", ctotal / n, n);
            console2.log("reveal gas, typical later turn (cold, avg of n):", total / n, n);
        }
        // same state, same hash: player path vs live-key path (key path reads the key slot)
        if (game.getRun(player).status == R.ACTIVE) {
            bytes32 h = _hNow(0);
            uint256 snap = vm.snapshotState();
            vm.cool(address(game));
            vm.prank(player);
            uint256 g0 = gasleft();
            game.commit(player, h, ridOf(address(game), player), turnOf(address(game), player));
            uint256 pGas = g0 - gasleft();
            vm.revertToState(snap);
            vm.cool(address(game));
            vm.prank(sk);
            g0 = gasleft();
            game.commit(player, h, ridOf(address(game), player), turnOf(address(game), player));
            uint256 kGas = g0 - gasleft();
            console2.log("commit gas, player path (cold):", pGas);
            console2.log("commit gas, key path (cold):", kGas);
        }
    }

    function _turnGas(uint8 move, uint256 salt) internal returns (uint256 cgas, uint256 rgas) {
        bytes32 h = _hNow(move);
        vm.cool(address(game));
        vm.prank(player);
        uint256 b0 = gasleft();
        game.commit(player, h, ridOf(address(game), player), turnOf(address(game), player));
        cgas = b0 - gasleft();
        uint256 cb = vm.getBlockNumber();
        vm.roll(cb + 2);
        vm.setBlockhash(cb + 1, keccak256(abi.encode("g", salt)));
        vm.cool(address(game)); // storage + account cold, like a fresh transaction
        vm.prank(player);
        uint256 before = gasleft();
        game.reveal(player, move, SALT);
        rgas = before - gasleft();
    }

    // ---------------------------------------------------------------- helpers

    function _fresh() internal pure returns (R.State memory s) {
        // new run: Cell, hist 15, guards at WGate/Office/Engine, waypoint indices 1
        s = R.State(0, 15, 0, 0, 0, 0, 0, 0, 0, 8, 5, 3, 1, 1, 0, 0, 0, 0, 0, 0, 0);
    }

    function ext(R.State memory s, uint8 move) external pure {
        uint256[3] memory nb;
        R.resolve(s, nb, move, 0);
    }

    function extV(V memory v) external pure {
        R.resolve(v.before, v.nb, v.move, v.seed);
    }
}

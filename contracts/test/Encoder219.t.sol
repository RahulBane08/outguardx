// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {console2} from "forge-std/Test.sol";
import {P4Base} from "./P4Base.sol";
import {NetlistEval} from "./mocks/NetlistCPU.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";
import {BrainM3L as B} from "../src/BrainM3L.sol";
import {BrainP4} from "../src/BrainP4.sol";
import {Encoder219} from "../src/Encoder219.sol";
import {IOutguardEngine} from "../src/IOutguardEngine.sol";

/// Differential test of the 219-bit encoder against the simulator: every record of p4_full.json and p4_joint.json
/// (made by sim/export_p4_vectors.py from ChipsP4.live_bits / learn): slots, chip input bits, words after the move,
/// and the chip's answer through a Solidity netlist evaluator. Records the sim made with a counterfactual legal mask
/// (mask_override: the chain's legalMask cannot produce it) are SKIPPED for the full input, but their role block is
/// still checked against BrainP4.roleBits with that mask (the old-rule Hide branch).
contract Encoder219DiffTest is P4Base {
    Encoder219 internal enc;
    string internal pc;

    uint256 internal nSkip;
    uint256 internal nFull;
    uint256 internal nOverrideRole;

    function setUp() public {
        enc = new Encoder219();
        pc = vm.readFile("test/vectors/p4_chips.json");
    }

    function _netlist(string memory name) internal view returns (bytes memory nl) {
        string memory cj = vm.readFile(string.concat("test/vectors/", name, ".json"));
        nl = vm.parseJsonBytes(cj, ".netlist");
        bytes32 want = vm.parseJsonBytes32(pc, string.concat(".chips.", name, ".netlist_keccak256"));
        assertEq(keccak256(nl), want, string.concat("keccak256(netlist) == p4_chips.json for ", name));
        assertEq(nl.length, 7 * vm.parseJsonUint(pc, string.concat(".chips.", name, ".gates")), "7 bytes per gate");
    }

    function _int(bytes memory b) internal pure returns (uint256 f) {
        for (uint256 j; j < b.length; j++) {
            f |= uint256(uint8(b[j])) << (8 * j);
        }
    }

    function _check(Rec memory r, bytes memory nl) internal {
        IOutguardEngine.Snapshot memory sn = _snap(r);
        string memory tag = string.concat("record ", vm.toString(r.id), " g", vm.toString(r.g));
        uint256[3] memory sl = enc.slots(sn);
        for (uint256 k; k < 3; k++) {
            assertEq(sl[k], r.slotWord[k], string.concat(tag, " slots[", vm.toString(k), "]"));
        }
        uint256[3] memory wa = enc.learn(sn, r.wb, r.move);
        for (uint256 k; k < 3; k++) {
            assertEq(wa[k], r.wa[k], string.concat(tag, " words_after[", vm.toString(k), "]"));
        }
        // the chip answers the vector's own input bits exactly as the sim recorded (nl = this guard's netlist)
        assertEq(NetlistEval.eval(nl, 219, r.bits, 6), r.out, string.concat(tag, " chip(vector bits) == out"));
        if (r.override_) {
            // the full input needs R.legalMask, which cannot give the forced mask: check only the role block
            uint256 f = _int(r.bits);
            assertEq(BrainP4.roleBits(r.st, r.g, r.mask), (f >> 194) & ((1 << 22) - 1), string.concat(tag, " JR with the forced mask"));
            assertEq((f >> 216) & 7, uint256(1) << r.g, string.concat(tag, " role one-hot in the vector"));
            nSkip++;
            return;
        }
        assertEq(r.mask, R.legalMask(r.st.room), string.concat(tag, " the vector mask is the chain's mask"));
        bytes memory got = enc.encode(sn, r.g, r.wb);
        assertEq(got.length, 28, string.concat(tag, " 28 bytes"));
        assertEq(got, r.bits, string.concat(tag, " bits_packed"));
        assertEq(NetlistEval.eval(nl, 219, got, 6), r.out, string.concat(tag, " chip(encode()) == out"));
        nFull++;
    }

    function _run(string memory file, string[3] memory names, uint256 want, uint256 wantSkips) internal {
        _loadP4(file);
        assertEq(pN, want, "record count");
        bytes[3] memory nls = [_netlist(names[0]), _netlist(names[1]), _netlist(names[2])];
        for (uint256 i; i < pN; i++) {
            Rec memory r = _rec(i);
            _check(r, nls[r.g]);
        }
        assertEq(nSkip, wantSkips, "mask_override records skipped");
        assertEq(nFull + nSkip, want, "every record accounted for");
        console2.log("records checked in full (encode == bits_packed, chip == out):", nFull);
        console2.log("mask_override records (JR role block only):", nSkip);
    }

    function test_diff_full_set() public {
        _run("p4_full.json", ["chip_C2_G1_s2", "chip_C3_G2_s2", "chip_C2_G3_s2"], 303, 18);
    }

    function test_diff_joint_set() public {
        _run("p4_joint.json", ["chip_C0_J_s3", "chip_C0_J_s3", "chip_C0_J_s3"], 305, 18);
    }

    function test_chipsFile_pins() public view {
        assertEq(vm.parseJsonUint(pc, ".chips.chip_C0_J_s3.nIn"), 219);
        assertEq(vm.parseJsonUint(pc, ".chips.chip_C2_G1_s2.nIn"), 219);
    }
}

/// Unit tests for the encoder's edges (ids, named reverts, the turn-0 history rule, the old-rule Hide branch, slots).
contract Encoder219UnitTest is P4Base {
    Encoder219 internal enc;

    function setUp() public {
        enc = new Encoder219();
        _loadP4("p4_full.json");
    }

    function test_ids_and_width() public view {
        assertEq(enc.inputSchemaId(), keccak256("outguardx.input.p4joint219.v1"));
        assertEq(enc.layoutId(), keccak256("outguardx.notebook.p4.v1"));
        assertEq(enc.learningPolicyId(), keccak256("outguardx.learn.sat2.v1"));
        assertEq(enc.nIn(), 219);
        assertEq((uint256(enc.nIn()) + 7) / 8, 28, "28 input bytes");
    }

    /// The Engine resets last6 at run start, so turn 0 never carries a history on chain; the sim still ignores one
    /// (ChipsP4._l6): a stale history at turn 0 must give the SAME input, slots and learn as the empty one.
    function test_staleHistoryAtTurn0IsIgnored() public view {
        uint256 n;
        for (uint256 i; i < pN; i++) {
            Rec memory r = _rec(i);
            if (r.st.turn != 0 || r.rawLen == 0 || r.override_) continue;
            IOutguardEngine.Snapshot memory sn = _snap(r);
            sn.last6 = r.rawLast6;
            sn.last6Len = r.rawLen;
            assertEq(enc.encode(sn, r.g, r.wb), r.bits, "input ignores the stale history");
            uint256[3] memory sl = enc.slots(sn);
            for (uint256 k; k < 3; k++) {
                assertEq(sl[k], r.slotWord[k], "slots ignore the stale history");
            }
            uint256[3] memory wa = enc.learn(sn, r.wb, r.move);
            for (uint256 k; k < 3; k++) {
                assertEq(wa[k], r.wa[k], "learn ignores the stale history");
            }
            n++;
        }
        assertGt(n, 10, "stale turn-0 records exercised");
    }

    /// the same stale history but turn 1: it DOES count (so the test above discriminates the turn rule)
    function test_historyCountsFromTurn1() public view {
        for (uint256 i; i < pN; i++) {
            Rec memory r = _rec(i);
            if (r.st.turn != 0 || r.rawLen == 0 || r.override_) continue;
            IOutguardEngine.Snapshot memory a = _snap(r);
            IOutguardEngine.Snapshot memory b = _snap(r);
            b.s.turn = 1;
            b.last6 = r.rawLast6;
            b.last6Len = r.rawLen;
            // turn 1 (+ the non-empty history) cannot equal the turn-0 input
            assertTrue(keccak256(enc.encode(a, r.g, r.wb)) != keccak256(enc.encode(b, r.g, r.wb)), "history counts at turn 1");
            return;
        }
        revert("no stale record");
    }

    function test_reverts_named() public {
        Rec memory r = _rec(0);
        IOutguardEngine.Snapshot memory sn = _snap(r);
        // a guard index above 2
        vm.expectRevert(abi.encodeWithSelector(BrainP4.BadGuard.selector, uint8(3)));
        enc.encode(sn, 3, r.wb);
        // guard 2 is fine
        enc.encode(sn, 2, r.wb);
        // a history longer than 6
        sn.last6Len = 7;
        vm.expectRevert(abi.encodeWithSelector(BrainP4.BadLast6Len.selector, uint8(7)));
        enc.slots(sn);
        sn.last6Len = 6;
        sn.s.turn = 5;
        enc.slots(sn); // 6 is fine
        // an exit room is never a decision room
        sn.s.room = 8;
        vm.expectRevert(abi.encodeWithSelector(B.BadRoom.selector, uint8(8)));
        enc.slots(sn);
        vm.expectRevert(abi.encodeWithSelector(B.BadRoom.selector, uint8(8)));
        enc.encode(sn, 0, r.wb);
        sn.s.room = 7;
        enc.slots(sn); // room 7 is fine
        // a move id above 3
        vm.expectRevert(abi.encodeWithSelector(B.BadMove.selector, uint8(4)));
        enc.learn(sn, r.wb, 4);
        enc.learn(sn, r.wb, 3); // 3 (Hide) is fine
        // the role block asks for a real guard too
        vm.expectRevert(abi.encodeWithSelector(BrainP4.BadGuard.selector, uint8(3)));
        this.roleBitsExt(sn.s, 3, 15);
    }

    function roleBitsExt(R.State memory s, uint8 g, uint8 mask) external pure returns (uint256) {
        return BrainP4.roleBits(s, g, mask);
    }

    /// the slots are in range and three different words for every decision room, history and hist
    function test_slotsRangeAndDistinct() public view {
        IOutguardEngine.Snapshot memory sn;
        for (uint256 room; room < 8; room++) {
            for (uint256 hist; hist < 16; hist++) {
                sn.s.room = uint8(room);
                sn.s.hist = uint8(hist);
                sn.s.turn = 3;
                for (uint256 h6 = 0; h6 < 4096; h6 += 273) {
                    sn.last6 = uint16(h6);
                    sn.last6Len = 6;
                    uint256[3] memory sl = enc.slots(sn);
                    assertLe(sl[0], 127);
                    assertTrue(sl[1] >= 128 && sl[1] <= 131, "nb1 words 128..131");
                    assertEq(sl[2], 132);
                }
            }
        }
    }

    /// ctx0: the six moves oldest-HIGH, H padded on the left: history [A, R] (stored 0 | 1 << 2) -> H H H H A R
    /// = 3,3,3,3,0,1 -> 0b11_11_11_11_00_01 = 0xFF1 = 4081 -> word 127
    function test_ctx0_chronologicalAndPadded() public view {
        IOutguardEngine.Snapshot memory sn;
        sn.s.room = 1;
        sn.s.hist = 15;
        sn.s.turn = 2;
        sn.last6Len = 2;
        sn.last6 = 0 | (1 << 2);
        uint256[3] memory c = BrainP4.pctx(sn.s, sn.last6, sn.last6Len);
        assertEq(c[0], 0xFF1, "H H H H A R");
        // a full history [A, R, S, H, A, R] (stored low to high): ctx = 0,1,2,3,0,1 = 0b00_01_10_11_00_01
        sn.last6Len = 6;
        sn.last6 = uint16(0 | (1 << 2) | (2 << 4) | (3 << 6) | (0 << 8) | (1 << 10));
        c = BrainP4.pctx(sn.s, sn.last6, sn.last6Len);
        assertEq(c[0], 0x1B1, "A R S H A R");
        assertEq(c[1], 1 * 16 + 15);
        assertEq(c[2], 1);
        // one move [S]: H H H H H S
        sn.last6Len = 1;
        sn.last6 = 2;
        c = BrainP4.pctx(sn.s, sn.last6, sn.last6Len);
        assertEq(c[0], 0xFFE, "H H H H H S");
    }

    /// OLD-RULE BRANCH: on the house map dest3 rejects a move only where legalMask also has no bit for it, so the
    /// "Hide that dest3 rejects but the mask allows" fallback can never fire from the chain's own mask
    function test_oldRuleBranch_unreachableOnHouse() public pure {
        for (uint8 room; room < 10; room++) {
            uint8 mask = R.legalMask(room);
            for (uint8 opening; opening < 2; opening++) {
                for (uint8 m; m < 4; m++) {
                    if (R.dest3(room, m, opening) == R.NONE) {
                        assertEq((mask >> m) & 1, 0, "dest3 NONE => legalMask bit clear");
                    }
                }
            }
        }
    }

    /// ... but the branch is implemented as in the sim: with a forced mask the rejected Hide on the stairs becomes
    /// "stay in the room": own_at / own_r1 / own_r2 of the H block turn on for a guard standing there
    function test_oldRuleBranch_implemented() public pure {
        R.State memory s;
        s.room = 6; // West Stairs: Hide is illegal (dest3 NONE)
        s.pos1 = 6;
        s.pos2 = 0;
        s.pos3 = 0;
        s.w1 = 1;
        s.w3 = 1;
        uint256 legal = BrainP4.roleBits(s, 0, R.legalMask(6));
        uint256 forced = BrainP4.roleBits(s, 0, R.legalMask(6) | 8);
        // the H block is bits 9..11 of the role block: the guard at 6 stands on the room (own_at), reaches it, within 2
        assertEq((legal >> 9) & 7, 0, "legal mask: Hide leads nowhere");
        assertEq((forced >> 9) & 7, 7, "forced mask: Hide = stay put, guard 1 at 6 is on it");
        assertEq(legal & 0x1ff, forced & 0x1ff, "other moves unchanged");
        // a guard far away: own_at 0, own_r1 0, own_r2 0 (Cell guard vs room 6: distance 4)
        uint256 far = BrainP4.roleBits(s, 1, R.legalMask(6) | 8);
        assertEq((far >> 9) & 7, 0, "guard 2 in the Cell is far from West Stairs");
    }

    /// the three roles: g1 waypoint one-hot at 12 + G1_CYCLE[w1], g3 at 12 + G3_PATROL[w3], g2 none
    function test_roleBlock_waypoints() public pure {
        R.State memory s;
        s.room = 0;
        s.w1 = 2; // G1_CYCLE[2] = 5
        s.w3 = 3; // G3_PATROL[3] = 7
        assertEq(BrainP4.roleBits(s, 0, R.legalMask(0)) >> 12, uint256(1) << 5, "g1 waypoint room 5");
        assertEq(BrainP4.roleBits(s, 1, R.legalMask(0)) >> 12, 0, "g2 has no waypoint");
        assertEq(BrainP4.roleBits(s, 2, R.legalMask(0)) >> 12, uint256(1) << 7, "g3 waypoint room 7");
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";
import {BrainM3L as B} from "../src/BrainM3L.sol";
import {EncoderM3L} from "../src/EncoderM3L.sol";
import {IOutguardEngine, SNAPSHOT_SCHEMA} from "../src/IOutguardEngine.sol";

/// BrainM3L against test/vectors/m3l.json (1935 house-map decisions made by the Python M3LBrain):
/// T1 feature bits, T2 personal learn (cross-word), T3 full turn parity through resolveWithG2.
contract BrainM3LTest is Test {
    string internal json;
    uint256 internal N;
    /// byte offset of each record's opening brace inside the one-line JSON (+ one past the end as a sentinel)
    uint256[] internal starts;

    function setUp() public {
        json = vm.readFile("test/vectors/m3l.json");
        bytes memory j = bytes(json);
        bytes memory pat = bytes('{"map":');
        for (uint256 x; x + 7 <= j.length; x++) {
            if (j[x] != pat[0]) continue;
            bool hit = true;
            for (uint256 y = 1; y < 7; y++) {
                if (j[x + y] != pat[y]) {
                    hit = false;
                    break;
                }
            }
            if (hit) starts.push(x);
        }
        N = starts.length;
        assertEq(N, 1935, "vector count");
        starts.push(j.length - 2); // the file ends with ]} after the last record
    }

    struct Rec {
        R.State before;
        R.State after_;
        uint256[3] nb;
        uint256[3] nbAfter;
        B.Personal cs;
        B.Personal csAfter;
        uint8 move;
        uint256 out;
        uint256 seed;
        bytes packed;
        uint256[] ev;
    }

    /// record i as its own small JSON string (comma between records dropped)
    function _rec(uint256 i) internal view returns (string memory) {
        bytes memory j = bytes(json);
        uint256 from = starts[i];
        uint256 to = i + 1 < N ? starts[i + 1] - 1 : starts[i + 1];
        bytes memory r = new bytes(to - from);
        for (uint256 k; k < r.length; k++) {
            r[k] = j[from + k];
        }
        return string(r);
    }

    function _get(uint256 i, bool events) internal view returns (Rec memory r) {
        string memory s = _rec(i);
        r.before = _state(vm.parseJsonUintArray(s, ".state_before"));
        r.after_ = _state(vm.parseJsonUintArray(s, ".state_after"));
        uint256[] memory a = vm.parseJsonUintArray(s, ".notebooks");
        uint256[] memory b = vm.parseJsonUintArray(s, ".notebooks_after");
        for (uint256 k; k < 3; k++) {
            r.nb[k] = a[k];
            r.nbAfter[k] = b[k];
            _load(r.cs, k, vm.parseJsonString(s, string.concat(".cs[", vm.toString(k), "]")));
            _load(r.csAfter, k, vm.parseJsonString(s, string.concat(".cs_after[", vm.toString(k), "]")));
        }
        r.move = u8(vm.parseJsonUint(s, ".move"));
        r.out = vm.parseJsonUint(s, ".out");
        r.seed = uint256(vm.parseJsonBytes32(s, ".seed"));
        r.packed = vm.parseBytes(vm.parseJsonString(s, ".bits_packed"));
        if (events) r.ev = vm.parseJsonUintArray(s, ".events");
    }

    function _state(uint256[] memory a) internal pure returns (R.State memory s) {
        require(a.length == 21, "state len");
        s = R.State(
            u8(a[0]),
            u8(a[1]),
            u8(a[2]),
            u8(a[3]),
            u8(a[4]),
            u8(a[5]),
            u8(a[6]),
            u8(a[7]),
            u8(a[8]),
            u8(a[9]),
            u8(a[10]),
            u8(a[11]),
            u8(a[12]),
            u8(a[13]),
            u8(a[14]),
            u8(a[15]),
            u8(a[16]),
            u8(a[17]),
            u8(a[18]),
            u8(a[19]),
            u8(a[20])
        );
    }

    function u8(uint256 x) internal pure returns (uint8) {
        require(x < 256, "u8");
        return uint8(x);
    }

    /// JSON hex big int of notebook k -> the 32-byte words (low word first) inside Personal.w
    function _load(B.Personal memory p, uint256 k, string memory hx) internal pure {
        bytes memory s = bytes(hx);
        uint256 nw = k == 0 ? 2 : (k == 1 ? 4 : 1);
        uint256 base = k == 0 ? 0 : (k == 1 ? 2 : 6);
        uint256 end = s.length;
        for (uint256 w; w < nw; w++) {
            uint256 v;
            for (uint256 d; d < 64 && end > 2; d++) {
                end--;
                v |= _nib(s[end]) << (4 * d);
            }
            p.w[base + w] = v;
        }
        require(end <= 2, "notebook wider than its slot");
    }

    function _nib(bytes1 c) private pure returns (uint256) {
        uint8 x = uint8(c);
        if (x >= 48 && x <= 57) return x - 48;
        if (x >= 97 && x <= 102) return x - 87;
        revert("hex");
    }

    /// Per-record scratch (parsed JSON, strings) is dead after each iteration: rewind the free-memory pointer so
    /// memory (and its quadratic expansion cost) stays flat, which also keeps gasleft() deltas honest.
    function _mark() internal pure returns (uint256 fmp) {
        assembly ("memory-safe") {
            fmp := mload(0x40)
        }
    }

    function _release(uint256 fmp) internal pure {
        assembly ("memory-safe") {
            mstore(0x40, fmp)
        }
    }

    function _same(B.Personal memory a, B.Personal memory b) internal pure returns (bool) {
        for (uint256 k; k < 7; k++) {
            if (a.w[k] != b.w[k]) return false;
        }
        return true;
    }

    function _median(uint256[] memory a) internal pure returns (uint256 med, uint256 mx) {
        for (uint256 i = 1; i < a.length; i++) {
            uint256 x = a[i];
            uint256 j = i;
            while (j > 0 && a[j - 1] > x) {
                a[j] = a[j - 1];
                j--;
            }
            a[j] = x;
        }
        return (a[a.length / 2], a[a.length - 1]);
    }

    // ------------------------------------------------------------------ T1

    function test_T1_featuresMatchAllVectors() public {
        uint256[] memory gas = new uint256[](N);
        for (uint256 i; i < N; i++) {
            uint256 fmp = _mark();
            Rec memory r = _get(i, false);
            uint256 g0 = gasleft();
            bytes memory got = B.features(r.before, r.nb, r.cs);
            gas[i] = g0 - gasleft();
            assertEq(got, r.packed, string.concat("bits_packed vector ", vm.toString(i)));
            // the packed form and the 0/1 string describe the same 186 bits, top 6 bits zero
            bytes memory s = bytes(vm.parseJsonString(_rec(i), ".bits"));
            assertEq(s.length, 186, "bits len");
            for (uint256 b; b < 186; b++) {
                if (uint8(got[b >> 3] >> (b & 7)) & 1 != uint8(s[b]) - 48) {
                    assertEq(uint8(got[b >> 3] >> (b & 7)) & 1, uint8(s[b]) - 48, string.concat("bit ", vm.toString(b)));
                }
            }
            assertEq(uint8(got[23]) >> 2, 0, "top 6 bits");
            _release(fmp);
        }
        (uint256 med, uint256 mx) = _median(gas);
        console2.log("features gas median", med);
        console2.log("features gas max", mx);
    }

    // ------------------------------------------------------------------ T2

    function test_T2_learnMatchesAllVectors() public {
        uint256[] memory gas = new uint256[](N);
        uint256 hi31;
        uint256 hi63;
        for (uint256 i; i < N; i++) {
            uint256 fmp = _mark();
            Rec memory r = _get(i, false);
            uint256 g0 = gasleft();
            B.Personal memory q = B.learn(r.cs, r.before, r.move);
            gas[i] = g0 - gasleft();
            assertTrue(_same(q, r.csAfter), string.concat("cs_after vector ", vm.toString(i)));
            uint256[3] memory c = B.pctx(r.before);
            if (c[1] > 31) hi31++;
            if (c[1] > 63) hi63++;
            _release(fmp);
        }
        // the vectors really exercise the cross-word contexts
        assertGt(hi31, 0, "no ctx>31");
        assertGt(hi63, 0, "no ctx>63");
        (uint256 med, uint256 mx) = _median(gas);
        console2.log("learn gas median", med);
        console2.log("learn gas max", mx);
        console2.log("vectors with nb1 ctx>31", hi31);
        console2.log("vectors with nb1 ctx>63", hi63);
    }

    function _st(uint8 room, uint8 hist, uint8 a, uint8 b, uint8 c) internal pure returns (R.State memory s) {
        s.room = room;
        s.hist = hist;
        s.last4Len = 3;
        s.l0 = a;
        s.l1 = b;
        s.l2 = c;
    }

    /// learn changes only the three context bytes; everything else (incl. neighbours across words) is untouched
    function _checkWrite(R.State memory s, uint8 move, uint256 e0, uint256 e1, uint256 e2) internal pure {
        B.Personal memory p;
        for (uint256 k; k < 7; k++) {
            p.w[k] = uint256(keccak256(abi.encode("fill", k)));
        }
        uint256[3] memory c = B.pctx(s);
        assertEq(c[0], e0, "nb0 ctx");
        assertEq(c[1], e1, "nb1 ctx");
        assertEq(c[2], e2, "nb2 ctx");
        B.Personal memory q = B.learn(p, s, move);
        uint256[3] memory at = [e0, 64 + e1, 192 + e2]; // global byte index across the 7 words
        for (uint256 g; g < 224; g++) {
            uint8 was = uint8(p.w[g >> 5] >> (8 * (g & 31)));
            uint8 now_ = uint8(q.w[g >> 5] >> (8 * (g & 31)));
            if (g == at[0] || g == at[1] || g == at[2]) {
                uint8 exp;
                for (uint256 m; m < 4; m++) {
                    uint8 v = (was >> (2 * m)) & 3;
                    uint8 nv = m == move ? (v < 3 ? v + 1 : 3) : (v > 0 ? v - 1 : 0);
                    exp |= nv << uint8(2 * m);
                }
                assertEq(now_, exp, string.concat("written byte ", vm.toString(g)));
            } else {
                assertEq(now_, was, string.concat("neighbour byte ", vm.toString(g)));
            }
        }
    }

    function test_T2_unit_boundaryContextsOnlyTouchTheirByte() public pure {
        // (room, hist, last3) -> nb0 = l0*16+l1*4+l2, nb1 = room*16+hist, nb2 = room
        _checkWrite(_st(1, 15, 1, 3, 3), 0, 31, 31, 1); // 31: last word-0 byte
        _checkWrite(_st(2, 0, 2, 0, 0), 1, 32, 32, 2); // 32: first word-1 byte (cross-word)
        _checkWrite(_st(3, 15, 3, 3, 3), 2, 63, 63, 3); // 63: last nb0 byte, last nb1 byte of word 3
        _checkWrite(_st(4, 0, 0, 0, 0), 3, 0, 64, 4); // 64: first nb1 byte of word 4
        _checkWrite(_st(7, 15, 3, 0, 1), 3, 49, 127, 7); // 127: last nb1 byte, then nb2 word follows
    }

    function test_T2_learnNeverDecaysAndSaturates() public pure {
        B.Personal memory p;
        R.State memory s = _st(0, 15, 3, 3, 3);
        for (uint256 i; i < 10; i++) {
            p = B.learn(p, s, 0);
        }
        assertEq(B.ctr(p, 0, 63, 0), 3, "A saturates at 3");
        assertEq(B.ctr(p, 0, 63, 1), 0, "others stay 0");
        // many unrelated learns elsewhere never touch ctx 63 (no decay)
        R.State memory t = _st(5, 3, 0, 0, 0);
        for (uint256 i; i < 20; i++) {
            p = B.learn(p, t, 2);
        }
        assertEq(B.ctr(p, 0, 63, 0), 3, "no decay");
    }

    function test_T2_badInputsRevertWithNamedErrors() public {
        B.Personal memory p;
        vm.expectRevert(abi.encodeWithSelector(B.BadRoom.selector, uint8(8)));
        this.extLearn(p, _st(8, 0, 0, 0, 0), 0);
        vm.expectRevert(abi.encodeWithSelector(B.BadMove.selector, uint8(4)));
        this.extLearn(p, _st(1, 0, 0, 0, 0), 4);
    }

    function extLearn(B.Personal memory p, R.State memory s, uint8 m) external pure returns (B.Personal memory) {
        return B.learn(p, s, m);
    }

    // ------------------------------------------------------------------ V2 encoder path (same vectors, byte-identical)

    function _snapOf(Rec memory r) internal pure returns (IOutguardEngine.Snapshot memory sn) {
        sn.schemaId = SNAPSHOT_SCHEMA;
        sn.s = r.before;
        sn.nb = r.nb;
    }

    /// the 3 sparse words the encoder asks for, taken out of the vector's 7-word personal notebook
    function _words(B.Personal memory p, uint256[3] memory sl) internal pure returns (uint256[3] memory w) {
        for (uint256 k; k < 3; k++) {
            w[k] = p.w[sl[k]];
        }
    }

    /// IGuardEncoder V2: slots -> encode must give the SAME 24 bytes as the vectors for all 1935 decisions
    function test_V2_encodeMatchesAllVectors() public {
        EncoderM3L enc = new EncoderM3L();
        assertEq(enc.nIn(), 186);
        assertEq(enc.layoutId(), keccak256("BrainM3L.personal.v1"), "same layout id as the old encoder");
        for (uint256 i; i < N; i++) {
            uint256 fmp = _mark();
            Rec memory r = _get(i, false);
            IOutguardEngine.Snapshot memory sn = _snapOf(r);
            uint256[3] memory sl = enc.slots(sn);
            assertTrue(sl[0] != sl[1] && sl[0] != sl[2] && sl[1] != sl[2], "slots distinct");
            bytes memory got = enc.encode(sn, 0, _words(r.cs, sl));
            assertEq(got, r.packed, string.concat("V2 bits_packed vector ", vm.toString(i)));
            _release(fmp);
        }
    }

    /// IGuardEncoder V2: learn returns exactly the three words the vectors' cs_after has at the slots, and the
    /// words NOT in the slots are unchanged in the vectors (so nothing else had to be written)
    function test_V2_learnMatchesAllVectors() public {
        EncoderM3L enc = new EncoderM3L();
        for (uint256 i; i < N; i++) {
            uint256 fmp = _mark();
            Rec memory r = _get(i, false);
            IOutguardEngine.Snapshot memory sn = _snapOf(r);
            uint256[3] memory sl = enc.slots(sn);
            uint256[3] memory got = enc.learn(sn, _words(r.cs, sl), r.move);
            for (uint256 k; k < 3; k++) {
                assertEq(got[k], r.csAfter.w[sl[k]], string.concat("V2 learn word ", vm.toString(k), " vector ", vm.toString(i)));
            }
            for (uint256 w; w < 7; w++) {
                if (w != sl[0] && w != sl[1] && w != sl[2]) {
                    assertEq(r.csAfter.w[w], r.cs.w[w], "vectors: a word outside the slots never changes");
                }
            }
            _release(fmp);
        }
    }

    function test_V2_exitRoomRevertsBadRoom() public {
        EncoderM3L enc = new EncoderM3L();
        IOutguardEngine.Snapshot memory sn;
        sn.s = _st(8, 0, 0, 0, 0);
        vm.expectRevert(abi.encodeWithSelector(B.BadRoom.selector, uint8(8)));
        enc.slots(sn);
    }

    // ------------------------------------------------------------------ T3

    function test_T3_fullTurnParityThroughChipOutput() public {
        // Keep the deployed chip's manifest-pinned inputs and answers intact.
        string memory cellHold = vm.readFile("test/vectors/m3l_cell_hold.json");
        uint256 updated;
        for (uint256 i; i < N; i++) {
            uint256 fmp = _mark();
            Rec memory r = _get(i, true);
            if (r.before.room == 0 && r.move == 3 && r.ev[0] == 1) {
                string memory key = string.concat(".row_", vm.toString(i));
                r.after_ = _state(vm.parseJsonUintArray(cellHold, string.concat(key, "[0]")));
                r.ev = vm.parseJsonUintArray(cellHold, string.concat(key, "[1]"));
                updated++;
            }
            (R.State memory a, uint256[3] memory nbA, uint256[55] memory evA) = R.resolveWithG2(
                r.before, r.nb, r.move, r.seed, u8(r.out & 3), u8((r.out >> 2) & 3), u8((r.out >> 4) & 3)
            );
            _eqState(a, r.after_, i);
            for (uint256 k; k < 3; k++) {
                assertEq(nbA[k], r.nbAfter[k], string.concat("notebooks_after vector ", vm.toString(i)));
            }
            assertEq(r.ev.length, 55, "events len");
            for (uint256 k; k < 55; k++) {
                if (evA[k] != r.ev[k]) {
                    assertEq(evA[k], r.ev[k], string.concat("event ", vm.toString(k), " vector ", vm.toString(i)));
                }
            }
            _release(fmp);
        }
        assertGt(updated, 0, "Cell Hold overlays exercised");
    }

    function _eqState(R.State memory a, R.State memory b, uint256 i) internal pure {
        uint256[21] memory fa = _flat(a);
        uint256[21] memory fb = _flat(b);
        for (uint256 k; k < 21; k++) {
            assertEq(fa[k], fb[k], string.concat("state_after field ", vm.toString(k), " vector ", vm.toString(i)));
        }
    }

    function _flat(R.State memory s) internal pure returns (uint256[21] memory a) {
        a = [
            uint256(s.room),
            s.hist,
            s.turn,
            s.catches,
            s.alert,
            s.lock,
            s.stun1,
            s.stun2,
            s.stun3,
            s.pos1,
            s.pos2,
            s.pos3,
            s.w1,
            s.w3,
            s.status,
            s.opening,
            s.last4Len,
            s.l0,
            s.l1,
            s.l2,
            s.l3
        ];
    }
}

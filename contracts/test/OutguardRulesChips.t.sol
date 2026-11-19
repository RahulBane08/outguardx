// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {VectorBase} from "./VectorBase.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";

/// 3-chip seam: resolveWithChips against the house vectors.
contract OutguardRulesChipsTest is VectorBase {
    function setUp() public {
        _loadVectors();
    }

    function _skip(uint256 i) internal view returns (bool) {
        // "skip ladder-map and illegal vectors" -> reads vector map, illegal -> branch
        // -> map 1 => skipped; illegal => skipped (resolve reverts); map 0 legal => used
        return vm.parseJsonUint(json, _k(i, "map")) != 0 || vm.parseJsonBool(json, _k(i, "illegal"));
    }

    /// resolve aliases its nb argument, so every call gets its own copy
    function _cp(uint256[3] memory nb) internal pure returns (uint256[3] memory) {
        return [nb[0], nb[1], nb[2]];
    }

    function _same(
        R.State memory a,
        uint256[3] memory nbA,
        uint256[55] memory evA,
        R.State memory b,
        uint256[3] memory nbB,
        uint256[55] memory evB
    ) internal pure returns (bool) {
        uint256[21] memory fa = _flat(a);
        uint256[21] memory fb = _flat(b);
        for (uint256 k; k < 21; k++) {
            if (fa[k] != fb[k]) return false;
        }
        for (uint256 k; k < 3; k++) {
            if (nbA[k] != nbB[k]) return false;
        }
        for (uint256 k; k < 55; k++) {
            if (evA[k] != evB[k]) return false;
        }
        return true;
    }

    function _base(V memory v) internal pure returns (uint8[3] memory t, uint8[3] memory s, uint8[3] memory c) {
        (t, s, c,,) = R.baseView(v.before, _cp(v.nb));
    }

    /// first legal move in the room that differs from `not`, or 255
    function _otherLegal(uint8 room, uint8 not_) internal pure returns (uint8) {
        uint8 mask = R.legalMask(room);
        for (uint8 m; m < 4; m++) {
            // "a legal move other than the M0 one" -> reads mask bit m, m vs not_ -> branch
            // -> mask 0b0111, m=1, not_=0 => take it; m == not_ => keep looking
            if ((mask >> m) & 1 == 1 && m != not_) return m;
        }
        return 255;
    }

    // (a) feeding M0's own values to all three chips == resolve
    function test_identityChipsEqualResolveAllVectors() public {
        uint256 n = _count();
        uint256 used;
        for (uint256 i; i < n; i++) {
            if (_skip(i)) continue;
            used++;
            V memory v = _vec(i);
            (uint8[3] memory t, uint8[3] memory s, uint8[3] memory c) = _base(v);
            (R.State memory a, uint256[3] memory nbA, uint256[55] memory evA) =
                R.resolve(v.before, _cp(v.nb), v.move, v.seed);
            (R.State memory b, uint256[3] memory nbB, uint256[55] memory evB) =
                R.resolveWithChips(v.before, _cp(v.nb), v.move, v.seed, t, s, c);
            assertTrue(_same(a, nbA, evA, b, nbB, evB), string.concat("vector ", vm.toString(v.id)));
        }
        assertGt(used, 300, "vectors used");
    }

    // (b) M0 for G1/G3 + an arbitrary legal G2 value == resolveWithG2
    function test_g2OnlyChipsEqualResolveWithG2AllVectors() public {
        uint256 n = _count();
        for (uint256 i; i < n; i++) {
            if (_skip(i)) continue;
            V memory v = _vec(i);
            (uint8[3] memory t, uint8[3] memory s, uint8[3] memory c) = _base(v);
            uint8 alt = _otherLegal(v.before.room, t[1]);
            t[1] = alt;
            s[1] = 2;
            c[1] = 3;
            (R.State memory a, uint256[3] memory nbA, uint256[55] memory evA) =
                R.resolveWithG2(v.before, _cp(v.nb), v.move, v.seed, alt, 2, 3);
            (R.State memory b, uint256[3] memory nbB, uint256[55] memory evB) =
                R.resolveWithChips(v.before, _cp(v.nb), v.move, v.seed, t, s, c);
            assertTrue(_same(a, nbA, evA, b, nbB, evB), string.concat("vector ", vm.toString(v.id)));
        }
    }

    // (c) override one guard g alone: its fields change, the others' stay, and some outcome moves
    function _aloneCheck(uint256 g) internal returns (uint256 changed) {
        uint256 n = _count();
        uint256 checked;
        for (uint256 i; i < n; i++) {
            if (_skip(i)) continue;
            V memory v = _vec(i);
            (uint8[3] memory t, uint8[3] memory s, uint8[3] memory c) = _base(v);
            uint8 alt = _otherLegal(v.before.room, t[g]);
            // "need a different legal move to override with" -> reads alt -> branch -> 255 => skip; else use it
            // -> single-door room (only M0's move legal) => skip; Hall => use
            if (alt == 255) continue;
            (R.State memory a,, uint256[55] memory evA) = R.resolve(v.before, _cp(v.nb), v.move, v.seed);
            t[g] = alt;
            c[g] = 3;
            (R.State memory b,, uint256[55] memory evB) =
                R.resolveWithChips(v.before, _cp(v.nb), v.move, v.seed, t, s, c);
            checked++;
            assertEq(evB[11 + g], alt, "top reported");
            assertEq(evB[17 + g], 3, "conf reported");
            assertEq(evB[24 + g], R.dest3(v.before.room, alt, v.before.opening), "T reported");
            for (uint256 h; h < 3; h++) {
                // "guards other than g keep their M0 view" -> reads h, g -> branch -> h != g => equal to resolve
                // -> g=0: h=1,2 compared; h=0 skipped
                if (h == g) continue;
                assertEq(evB[11 + h], evA[11 + h], "other top");
                assertEq(evB[14 + h], evA[14 + h], "other second");
                assertEq(evB[17 + h], evA[17 + h], "other conf");
            }
            // "outcome changed" -> reads guard positions, status, alert, catches, placed words vs resolve -> flag
            // -> any differs => counted
            bool diff = b.pos1 != a.pos1 || b.pos2 != a.pos2 || b.pos3 != a.pos3 || b.status != a.status
                || b.alert != a.alert || b.catches != a.catches;
            for (uint256 k = 27; k < 55; k++) {
                if (evA[k] != evB[k]) diff = true;
            }
            if (diff) changed++;
        }
        assertGt(checked, 300, "overrides checked");
    }

    function test_overrideG1AloneChangesOutcome() public {
        assertGt(_aloneCheck(0), 0, "G1 override must change some plan/outcome");
    }

    function test_overrideG3AloneChangesOutcome() public {
        assertGt(_aloneCheck(2), 0, "G3 override must change some plan/outcome");
    }

    // (d) named reverts through an external wrapper
    function ext(
        R.State memory s,
        uint256[3] memory nb,
        uint8 move,
        uint256 seed,
        uint8[3] memory t,
        uint8[3] memory sc,
        uint8[3] memory c
    ) external pure {
        R.resolveWithChips(s, nb, move, seed, t, sc, c);
    }

    function _firstLegal() internal view returns (V memory v) {
        uint256 n = _count();
        for (uint256 i; i < n; i++) {
            if (!_skip(i)) return _vec(i);
        }
        revert("none");
    }

    function test_badChipOutputEachGuardEachField() public {
        V memory v = _firstLegal();
        v.before.room = 1; // Hall: A,R,S,H legal
        for (uint8 g; g < 3; g++) {
            for (uint8 f; f < 3; f++) {
                uint8[3] memory t = [uint8(0), 0, 0];
                uint8[3] memory s = [uint8(1), 1, 1];
                uint8[3] memory c = [uint8(1), 1, 1];
                if (f == 0) t[g] = 4;
                if (f == 1) s[g] = 4;
                if (f == 2) c[g] = 4;
                vm.expectRevert(abi.encodeWithSelector(R.BadChipOutput.selector, t[g], s[g], c[g]));
                this.ext(v.before, v.nb, v.move, v.seed, t, s, c);
            }
        }
    }

    function test_illegalChipTopEachGuard() public {
        V memory v = _firstLegal();
        v.before.room = 6; // west stairs: Hide illegal
        v.before.opening = 0;
        for (uint8 g; g < 3; g++) {
            uint8[3] memory t = [uint8(0), 0, 0];
            uint8[3] memory s = [uint8(0), 0, 0];
            uint8[3] memory c = [uint8(2), 2, 2];
            t[g] = 3;
            vm.expectRevert(abi.encodeWithSelector(R.IllegalChipTop.selector, g, uint8(6), uint8(3)));
            this.ext(v.before, v.nb, v.move, v.seed, t, s, c);
        }
    }
}

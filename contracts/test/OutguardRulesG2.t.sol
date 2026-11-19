// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {VectorBase} from "./VectorBase.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";

/// G2 override seam: resolveWithG2 / baseView / ctxOf against the 363 house vectors.
contract OutguardRulesG2Test is VectorBase {
    uint256 constant G2I = 1;

    function setUp() public {
        _loadVectors();
    }

    function _skip(uint256 i) internal view returns (bool) {
        // "skip ladder-map and illegal vectors" -> reads vector map, illegal -> branch
        // -> map 1 => skipped; illegal => skipped (resolve reverts); map 0 legal => used
        return vm.parseJsonUint(json, _k(i, "map")) != 0 || vm.parseJsonBool(json, _k(i, "illegal"));
    }

    function _same(
        R.State memory a,
        uint256[3] memory nbA,
        uint256[55] memory evA,
        R.State memory b,
        uint256[3] memory nbB,
        uint256[55] memory evB,
        string memory tag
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
        tag;
        return true;
    }

    /// resolve aliases its nb argument (nbAfter = nb, then writes in place), so every call gets its own copy
    function _cp(uint256[3] memory nb) internal pure returns (uint256[3] memory) {
        return [nb[0], nb[1], nb[2]];
    }

    // (a) identity override == resolve, (b) baseView == recorded ev[11..26]
    function test_identityOverrideAndBaseViewMatchAllVectors() public {
        uint256 n = _count();
        uint256 used;
        for (uint256 i; i < n; i++) {
            if (_skip(i)) continue;
            used++;
            V memory v = _vec(i);
            string memory tag = string.concat("vector ", vm.toString(v.id));
            (uint8[3] memory top, uint8[3] memory sec, uint8[3] memory conf, bool[3] memory sp, uint8[3] memory T) =
                R.baseView(v.before, _cp(v.nb));

            uint256[] memory wev = vm.parseJsonUintArray(json, _k(i, "events"));
            for (uint256 g; g < 3; g++) {
                assertEq(top[g], wev[11 + g], string.concat(tag, " top"));
                assertEq(sec[g], wev[14 + g], string.concat(tag, " second"));
                assertEq(conf[g], wev[17 + g], string.concat(tag, " conf"));
                assertEq(sp[g] ? 1 : 0, wev[21 + g], string.concat(tag, " speaks"));
                assertEq(T[g], wev[24 + g], string.concat(tag, " T"));
            }

            (R.State memory a, uint256[3] memory nbA, uint256[55] memory evA) =
                R.resolve(v.before, _cp(v.nb), v.move, v.seed);
            (R.State memory b, uint256[3] memory nbB, uint256[55] memory evB) =
                R.resolveWithG2(v.before, _cp(v.nb), v.move, v.seed, top[G2I], sec[G2I], conf[G2I]);
            assertTrue(_same(a, nbA, evA, b, nbB, evB, tag), string.concat(tag, " identity override differs"));
        }
        assertGt(used, 300, "vectors used");
    }

    // (c) a different legal G2 top with conf 3 shows up in ev[12], ev[25], ev[22]; and sometimes moves a guard
    function test_overrideChangesTopTSpeaksAndOutcome() public {
        uint256 n = _count();
        uint256 checked;
        uint256 changedOutcome;
        for (uint256 i; i < n; i++) {
            if (_skip(i)) continue;
            V memory v = _vec(i);
            (R.State memory a,, uint256[55] memory evA) = R.resolve(v.before, _cp(v.nb), v.move, v.seed);
            uint8 mask = R.legalMask(v.before.room);
            for (uint8 alt; alt < 4; alt++) {
                // "try each legal move other than M0's G2 top" -> reads mask bit alt, alt vs evA[12]
                // -> branch -> mask 0b0111, alt 3 => skipped; alt == M0 top => skipped
                if ((mask >> alt) & 1 == 0 || alt == evA[12]) continue;
                (R.State memory b,, uint256[55] memory evB) =
                    R.resolveWithG2(v.before, _cp(v.nb), v.move, v.seed, alt, uint8(evA[15]), 3);
                checked++;
                assertEq(evB[12], alt, "ev[12] G2 top");
                assertEq(evB[17 + G2I], 3, "ev[18] G2 conf");
                assertEq(evB[25], R.dest3(v.before.room, alt, v.before.opening), "ev[25] G2 T");
                // "G2 speaks iff conf 3 >= thr and not stunned" -> reads thr evB[20], stun2 -> branch
                // -> thr 2, not stunned => 1; stunned => 0
                assertEq(evB[22], v.before.stun2 == 0 ? 1 : 0, "ev[22] G2 speaks");
                // "outcome changed" -> reads placed/state fields vs resolve -> flag
                // -> G2 placed elsewhere or stun/alert differs => counted
                if (
                    b.pos2 != a.pos2 || b.status != a.status || b.alert != a.alert || b.catches != a.catches
                        || b.stun2 != a.stun2 || b.pos1 != a.pos1 || b.pos3 != a.pos3
                ) changedOutcome++;
            }
        }
        assertGt(checked, 300, "overrides checked");
        assertGt(changedOutcome, 0, "override must change some outcome");
    }

    // (d) named reverts through an external wrapper
    function ext(R.State memory s, uint256[3] memory nb, uint8 move, uint256 seed, uint8 t, uint8 sc, uint8 c)
        external
        pure
    {
        R.resolveWithG2(s, nb, move, seed, t, sc, c);
    }

    function _firstLegal() internal view returns (V memory v) {
        uint256 n = _count();
        for (uint256 i; i < n; i++) {
            if (!_skip(i)) return _vec(i);
        }
        revert("none");
    }

    function test_badChipOutputEachField() public {
        V memory v = _firstLegal();
        uint8 t = 0; // any legal top: Cell has A
        v.before.room = 1; // Hall has A,R,S,H
        vm.expectRevert(abi.encodeWithSelector(R.BadChipOutput.selector, uint8(4), uint8(1), uint8(1)));
        this.ext(v.before, v.nb, v.move, v.seed, 4, 1, 1);
        vm.expectRevert(abi.encodeWithSelector(R.BadChipOutput.selector, t, uint8(4), uint8(1)));
        this.ext(v.before, v.nb, v.move, v.seed, t, 4, 1);
        vm.expectRevert(abi.encodeWithSelector(R.BadChipOutput.selector, t, uint8(1), uint8(4)));
        this.ext(v.before, v.nb, v.move, v.seed, t, 1, 4);
    }

    function test_illegalG2Top() public {
        V memory v = _firstLegal();
        // Hide on the west stairs (room 6)
        v.before.room = 6;
        v.before.opening = 0;
        vm.expectRevert(abi.encodeWithSelector(R.IllegalG2Top.selector, uint8(6), uint8(3)));
        this.ext(v.before, v.nb, v.move, v.seed, 3, 0, 2);
        // a missing door: find a room/move pair with the move absent from the mask
        for (uint8 room; room < 8; room++) {
            uint8 mask = R.legalMask(room);
            for (uint8 m; m < 4; m++) {
                if ((mask >> m) & 1 == 0) {
                    v.before.room = room;
                    vm.expectRevert(abi.encodeWithSelector(R.IllegalG2Top.selector, room, m));
                    this.ext(v.before, v.nb, v.move, v.seed, m, 0, 2);
                    return;
                }
            }
        }
        revert("no missing door found");
    }

    // (e) stunned G2 stays silent even with chip conf 3
    function test_stunnedG2StaysSilent() public {
        uint256 n = _count();
        uint256 found;
        for (uint256 i; i < n; i++) {
            if (_skip(i)) continue;
            V memory v = _vec(i);
            // "only stunned-G2 vectors" -> reads stun2 -> branch -> 0 => skipped; 1 => checked
            if (v.before.stun2 == 0) continue;
            uint8 mask = R.legalMask(v.before.room);
            uint8 top;
            while ((mask >> top) & 1 == 0) top++;
            (,, uint256[55] memory ev) = R.resolveWithG2(v.before, _cp(v.nb), v.move, v.seed, top, 0, 3);
            assertEq(ev[22], 0, "stunned G2 must not speak");
            assertEq(ev[18], 3, "conf still reported");
            found++;
        }
        assertGt(found, 0, "no stunned-G2 vector");
    }

    function test_ctxOfMatchesPerGuardContext() public pure {
        assertEq(R.ctxOf(0, 13, 4), 13);
        assertEq(R.ctxOf(1, 13, 4), 4 * 4 + 1);
        assertEq(R.ctxOf(2, 13, 4), 1);
    }
}

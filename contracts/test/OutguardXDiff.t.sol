// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {VectorBase} from "./VectorBase.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";

/// Differential test: OutguardRules.resolve vs every house vector exported from the Python reference
/// (hive6.resolve, brain M0, planner hive3). Map 1 (ladder) vectors are skipped.
contract OutguardXDiffTest is VectorBase {
    function setUp() public {
        _loadVectors();
    }

    /// Run one vector through the library and compare everything. `id` and tags go in every message.
    function _check(uint256 i) internal {
        uint256 id = vm.parseJsonUint(json, _k(i, "id"));
        uint256[] memory sb = vm.parseJsonUintArray(json, _k(i, "state_before"));
        uint256[3] memory nb = _nb(vm.parseJsonUintArray(json, _k(i, "notebooks")));
        uint8 move = u8(vm.parseJsonUint(json, _k(i, "move")));
        uint256 seed = uint256(vm.parseJsonBytes32(json, _k(i, "seed")));
        R.State memory s = _state(sb);
        string memory tag = string.concat("vector ", vm.toString(id));

        if (vm.parseJsonBool(json, _k(i, "illegal"))) {
            // an illegal vector must revert with IllegalMove(room, move) -- named, not a bare expectRevert
            vm.expectRevert(abi.encodeWithSelector(R.IllegalMove.selector, s.room, move));
            this.ext(s, nb, move, seed);
            return;
        }

        (R.State memory a, uint256[3] memory nbA, uint256[55] memory ev) = R.resolve(s, nb, move, seed);

        uint256[21] memory got = _flat(a);
        uint256[] memory want = vm.parseJsonUintArray(json, _k(i, "state_after"));
        string[21] memory sf = _stateFields();
        for (uint256 k; k < 21; k++) {
            assertEq(got[k], want[k], string.concat(tag, " state_after.", sf[k]));
        }
        uint256[] memory wnb = vm.parseJsonUintArray(json, _k(i, "notebooks_after"));
        string[3] memory nn = ["G1", "G2", "G3"];
        for (uint256 k; k < 3; k++) {
            assertEq(nbA[k], wnb[k], string.concat(tag, " notebooks_after.", nn[k]));
        }
        uint256[] memory wev = vm.parseJsonUintArray(json, _k(i, "events"));
        require(wev.length == 55, "ev len");
        for (uint256 k; k < 55; k++) {
            assertEq(ev[k], wev[k], string.concat(tag, " events.", _evName(k)));
        }
    }

    /// external wrapper so expectRevert sees a call boundary
    function ext(R.State memory s, uint256[3] memory nb, uint8 move, uint256 seed) external pure {
        R.resolve(s, nb, move, seed);
    }

    // ---------------------------------------------------------------- the differential

    function test_differential_allHouseVectors() public {
        uint256[] memory ids = abi.decode(vm.parseJson(json, ".vectors[*].id"), (uint256[]));
        uint256 n;
        for (uint256 i; i < ids.length; i++) {
            // "skip every vector that is not on the house map" -> reads the vector's `map` (0 house, 1 ladder)
            // -> branch -> map=1 => skipped; map=0 => checked
            if (vm.parseJsonUint(json, _k(i, "map")) != 0) continue;
            _check(i);
            n++;
        }
        assertGt(n, 300, "house vectors checked");
    }
}

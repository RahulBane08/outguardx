// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";

/// Shared helpers: read rules.json vectors into OutguardRules structs.
abstract contract VectorBase is Test {
    string internal json;

    function _loadVectors() internal {
        json = vm.readFile("test/vectors/rules.json");
    }

    function _count() internal view returns (uint256) {
        return abi.decode(vm.parseJson(json, ".vectors[*].id"), (uint256[])).length;
    }

    function _has(uint256 i, string memory tag) internal view returns (bool) {
        string[] memory t = vm.parseJsonStringArray(json, _k(i, "tags"));
        for (uint256 k; k < t.length; k++) {
            if (keccak256(bytes(t[k])) == keccak256(bytes(tag))) return true;
        }
        return false;
    }

    /// n-th (0-based) house (map 0) vector index carrying `tag`; reverts the test if there is none.
    function _find(string memory tag, uint256 nth) internal view returns (uint256) {
        uint256 n = _count();
        uint256 seen;
        for (uint256 i; i < n; i++) {
            if (vm.parseJsonUint(json, _k(i, "map")) != 0) continue;
            if (_has(i, tag)) {
                if (seen == nth) return i;
                seen++;
            }
        }
        revert(string.concat("no house vector with tag ", tag));
    }

    struct V {
        uint256 id;
        R.State before;
        uint256[3] nb;
        uint8 move;
        uint256 seed;
        bool illegal;
    }

    function _vec(uint256 i) internal view returns (V memory v) {
        v.id = vm.parseJsonUint(json, _k(i, "id"));
        v.before = _state(vm.parseJsonUintArray(json, _k(i, "state_before")));
        v.nb = _nb(vm.parseJsonUintArray(json, _k(i, "notebooks")));
        v.move = u8(vm.parseJsonUint(json, _k(i, "move")));
        v.seed = uint256(vm.parseJsonBytes32(json, _k(i, "seed")));
        v.illegal = vm.parseJsonBool(json, _k(i, "illegal"));
    }

    /// resolve vector i through the library; returns (vector, after, nbAfter, events)
    function _run(uint256 i)
        internal
        view
        returns (V memory v, R.State memory a, uint256[3] memory nbA, uint256[55] memory ev)
    {
        v = _vec(i);
        (a, nbA, ev) = R.resolve(v.before, v.nb, v.move, v.seed);
    }

    function _k(uint256 i, string memory f) internal pure returns (string memory) {
        return string.concat(".vectors[", vm.toString(i), "].", f);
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

    function u8(uint256 x) internal pure returns (uint8) {
        require(x < 256, "u8");
        return uint8(x);
    }

    function _nb(uint256[] memory a) internal pure returns (uint256[3] memory n) {
        require(a.length == 3, "nb len");
        n = [a[0], a[1], a[2]];
    }

    function _stateFields() internal pure returns (string[21] memory f) {
        f = [
            "room",
            "hist",
            "turn",
            "catches",
            "alert",
            "lock",
            "stun_G1",
            "stun_G2",
            "stun_G3",
            "pos_G1",
            "pos_G2",
            "pos_G3",
            "w1",
            "w3",
            "status",
            "opening",
            "last4_len",
            "last4_0",
            "last4_1",
            "last4_2",
            "last4_3"
        ];
    }

    function _evName(uint256 i) internal pure returns (string memory) {
        string[27] memory head = [
            "caught",
            "near",
            "lockdown_started",
            "opening_after",
            "dest",
            "stunned_G1",
            "stunned_G2",
            "stunned_G3",
            "catchers_mask",
            "swap_mask",
            "view_mask",
            "top_G1",
            "top_G2",
            "top_G3",
            "second_G1",
            "second_G2",
            "second_G3",
            "conf_G1",
            "conf_G2",
            "conf_G3",
            "thr",
            "confident_G1",
            "confident_G2",
            "confident_G3",
            "T_G1",
            "T_G2",
            "T_G3"
        ];
        if (i < 27) return head[i];
        if (i < 43) {
            string[4] memory k = ["present", "planned", "q", "n_options"];
            return string.concat("plan_g", vm.toString((i - 27) / 4), "_", k[(i - 27) % 4]);
        }
        string[3] memory k2 = ["placed", "room", "random"];
        return string.concat("place_g", vm.toString((i - 43) / 3), "_", k2[(i - 43) % 3]);
    }
}

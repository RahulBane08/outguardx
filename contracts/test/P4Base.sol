// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";
import {IOutguardEngine, SNAPSHOT_SCHEMA} from "../src/IOutguardEngine.sol";

/// Reader for test/vectors/p4_full.json and p4_joint.json (record layout: see sim/export_p4_vectors.py docstring).
/// The file is ONE line; records are cut out by their opening `{"g":` so each record is parsed on its own.
abstract contract P4Base is Test {
    string internal pj;
    uint256 internal pN;
    uint256[] internal pStarts;

    struct Rec {
        uint256 id;
        uint8 g;
        bool override_; // the sim forced a base mask the chain cannot produce
        uint8 mask;
        R.State st;
        uint256[3] nb;
        uint16 last6; // EFFECTIVE history (empty at turn 0), oldest in the low bits
        uint8 len;
        uint16 rawLast6; // what cs[1] held before the turn-0 reset
        uint8 rawLen;
        uint256[3] slotWord;
        uint256[3] wb;
        uint256[3] wa;
        bytes bits; // 28 bytes
        uint8 out;
        uint8 move;
    }

    function _loadP4(string memory file) internal {
        pj = vm.readFile(string.concat("test/vectors/", file));
        bytes memory j = bytes(pj);
        bytes memory pat = bytes('{"g":');
        delete pStarts;
        for (uint256 x; x + 5 <= j.length; x++) {
            if (j[x] != pat[0]) continue;
            bool hit = true;
            for (uint256 y = 1; y < 5; y++) {
                if (j[x + y] != pat[y]) {
                    hit = false;
                    break;
                }
            }
            if (hit) pStarts.push(x);
        }
        pN = pStarts.length;
        pStarts.push(j.length - 2); // the file ends with ]} after the last record
    }

    function _recStr(uint256 i) internal view returns (string memory) {
        bytes memory j = bytes(pj);
        uint256 from = pStarts[i];
        uint256 to = i + 1 < pN ? pStarts[i + 1] - 1 : pStarts[i + 1];
        bytes memory r = new bytes(to - from);
        for (uint256 k; k < r.length; k++) {
            r[k] = j[from + k];
        }
        return string(r);
    }

    function _rec(uint256 i) internal view returns (Rec memory r) {
        string memory s = _recStr(i);
        r.id = vm.parseJsonUint(s, ".id");
        require(r.id == i, "record id is its index");
        r.g = uint8(vm.parseJsonUint(s, ".g"));
        r.override_ = vm.parseJsonBool(s, ".mask_override");
        r.mask = uint8(vm.parseJsonUint(s, ".mask"));
        r.st = _state(vm.parseJsonUintArray(s, ".state_before"));
        uint256[] memory nb = vm.parseJsonUintArray(s, ".notebooks");
        r.nb = [nb[0], nb[1], nb[2]];
        r.last6 = uint16(vm.parseJsonUint(s, ".last6_packed"));
        r.len = uint8(vm.parseJsonUint(s, ".last6_len"));
        uint256[] memory raw = vm.parseJsonUintArray(s, ".cs_last6_raw");
        r.rawLen = uint8(raw.length);
        for (uint256 k; k < raw.length; k++) {
            r.rawLast6 |= uint16(raw[k] << (2 * k));
        }
        uint256[] memory sw = vm.parseJsonUintArray(s, ".slot_word");
        bytes32[] memory wb = vm.parseJsonBytes32Array(s, ".words_before");
        bytes32[] memory wa = vm.parseJsonBytes32Array(s, ".words_after");
        for (uint256 k; k < 3; k++) {
            r.slotWord[k] = sw[k];
            r.wb[k] = uint256(wb[k]);
            r.wa[k] = uint256(wa[k]);
        }
        r.bits = vm.parseBytes(vm.parseJsonString(s, ".bits_packed"));
        require(r.bits.length == 28, "bits_packed is 28 bytes");
        r.out = uint8(vm.parseJsonUint(s, ".out"));
        r.move = uint8(vm.parseJsonUint(s, ".move"));
    }

    /// the Engine snapshot the record stands for (house map, chips run)
    function _snap(Rec memory r) internal pure returns (IOutguardEngine.Snapshot memory sn) {
        sn.schemaId = SNAPSHOT_SCHEMA;
        sn.runId = 1;
        sn.editionId = 1;
        sn.revision = 1;
        sn.s = r.st;
        sn.nb = r.nb;
        sn.last6 = r.last6;
        sn.last6Len = r.len;
        sn.mode = 1;
    }

    function _state(uint256[] memory a) internal pure returns (R.State memory s) {
        require(a.length == 21, "state len");
        s = R.State(
            u8(a[0]), u8(a[1]), u8(a[2]), u8(a[3]), u8(a[4]), u8(a[5]), u8(a[6]), u8(a[7]), u8(a[8]), u8(a[9]),
            u8(a[10]), u8(a[11]), u8(a[12]), u8(a[13]), u8(a[14]), u8(a[15]), u8(a[16]), u8(a[17]), u8(a[18]), u8(a[19]), u8(a[20])
        );
    }

    function u8(uint256 x) internal pure returns (uint8) {
        require(x < 256, "u8");
        return uint8(x);
    }
}

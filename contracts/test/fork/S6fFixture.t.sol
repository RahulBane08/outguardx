// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {VmSafe} from "forge-std/Vm.sol";
import {P3RevealBase} from "./P3Fork.t.sol";
import {S6fPins} from "./S6fPins.sol";
import {ridOf, turnOf, prevRun} from "../RunIdOf.sol";

/// S6f (items 4): the P3b L3 helper with the PLAY MODE (P3B_MODE 0..2): the run is started in the mode and the notebook record carries the mode's worst fade context.
/// P3b L3 helper (NOT a check): writes the storage a worst-case think / reveal state needs as lines "<contract> <slot> <value>"
/// into test/fork/out/p3b-fixture-*.txt, for a given player address. script/p3b-limits.sh applies the lines to the deployed
/// stack on an anvil fork with anvil_setStorageAt (the same writes the P3 tests make with the test-only P3Engine setters and
/// vm.store), then sends REAL signed transactions at the claimed limit and at limit - 1. Skipped unless P3B_DUMP=true.
///   P3B_PLAYER  the anvil player address   P3B_SET 1|2   think: P3B_REC (record id)   reveal: P3B_K, P3B_SI, P3B_V
contract S6fFixture is P3RevealBase {
    function _engineLines(VmSafe.AccountAccess[] memory acc) internal view returns (string memory s) {
        for (uint256 i; i < acc.length; i++) {
            for (uint256 j; j < acc[i].storageAccesses.length; j++) {
                VmSafe.StorageAccess memory a = acc[i].storageAccesses[j];
                if (a.account != address(engine) || !a.isWrite || a.reverted) continue;
                s = string.concat(s, "engine ", vm.toString(a.slot), " ", vm.toString(a.newValue), "\n");
            }
        }
    }

    function test_dumpThink() public {
        vm.skip(!vm.envOr("P3B_DUMP", false));
        address p = vm.envAddress("P3B_PLAYER");
        uint16 set = uint16(vm.envUint("P3B_SET"));
        _loadP4(set == 1 ? "p4_full.json" : "p4_joint.json");
        Rec memory r = _rec(vm.envUint("P3B_REC"));
        vm.prank(p);
        curMode = uint8(vm.envUint("P3B_MODE"));
        (curMissed, curDense) = S6fPins.ctx(curMode);
        game.startRun(address(0), 0, set, curMode, prevRun(address(game)));
        vm.startStateDiffRecording();
        _setState(r, p);
        VmSafe.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        string memory s = _engineLines(acc);
        s = string.concat(s, "kernel_turn ", vm.toString(uint256(r.st.turn)), "\n");
        for (uint256 k; k < 3; k++) {
            s = string.concat(s, "brains ", vm.toString(_pslot(p, r.slotWord[k])), " ", vm.toString(bytes32(r.wb[k])), "\n");
        }
        vm.writeFile("test/fork/out/s6f-fixture-think.txt", s);
    }

    function test_dumpReveal() public {
        vm.skip(!vm.envOr("P3B_DUMP", false));
        player = vm.envAddress("P3B_PLAYER");
        ed = uint16(vm.envUint("P3B_SET"));
        uint256 k = vm.envUint("P3B_K");
        uint256 si = vm.envUint("P3B_SI");
        uint256 v = vm.envUint("P3B_V");
        vm.prank(player);
        curMode = uint8(vm.envUint("P3B_MODE"));
        game.startRun(address(0), 0, ed, curMode, prevRun(address(game)));
        Setup memory u = _setupsFor(k)[si];
        vm.startStateDiffRecording();
        _put(u);
        _variant(v, si);
        VmSafe.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        string memory s = _engineLines(acc);
        s = string.concat(s, "kernel_turn ", vm.toString(uint256(u.turn)), "\n");
        if (v == 1) {
            uint256[3] memory idx = enc.slots(engine.snapshot(player));
            for (uint256 j; j < 3; j++) {
                bytes32 sl = _pslot(player, idx[j]);
                s = string.concat(s, "brains ", vm.toString(sl), " ", vm.toString(vm.load(address(brains), sl)), "\n");
            }
        }
        s = string.concat(s, "alert ", vm.toString(uint256(u.alert)), "\ncatches ", vm.toString(uint256(u.catches)), "\n");
        vm.writeFile("test/fork/out/s6f-fixture-reveal.txt", s);
    }
}

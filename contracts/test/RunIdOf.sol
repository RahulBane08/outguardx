// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";

// H7 test helpers: read the player's LIVE run identity straight from the Kernel proxy's storage with vm.load.
// A storage read is not a call, so it never consumes a pending vm.prank (a getRun() call would).
// Layout: Kernel LAYOUT_SLOT; slot+0 = engine/open/closedAt, slot+1 = rescueModule, slot+2 = runs mapping.
// RunData packs turn (byte 0), status, started, committed, commitBlock (5 bytes), runId (bytes 9..12), edition.
Vm constant _vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
bytes32 constant _KERNEL_LAYOUT = 0xc5285411a2d1a837c110a4d857f831cc12c5a960e6c9522d226ec155a9d38700;

function _runWord(address kernel, address p) view returns (uint256) {
    bytes32 slot = bytes32(uint256(_KERNEL_LAYOUT) + 2);
    return uint256(_vm.load(kernel, keccak256(abi.encode(p, slot))));
}

function ridOf(address kernel, address p) view returns (uint32) {
    return uint32(_runWord(kernel, p) >> 72);
}

function turnOf(address kernel, address p) view returns (uint8) {
    return uint8(_runWord(kernel, p));
}

// the run id of whoever will be msg.sender of the next call (honours vm.prank / vm.startPrank)
function prevRun(address kernel) returns (uint32) {
    (, address sender,) = _vm.readCallers();
    return ridOf(kernel, sender);
}

// Bribes layout: slot+4 = used mapping (player => runId => uint8)
bytes32 constant _BRIBES_LAYOUT = 0x5f99ad5bd6989c4fc4cbad75ef92eaa30a03c22fccb4ba7ba6a6aeea88985e00;

function usedOf(address bribes, address p, uint32 runId) view returns (uint8) {
    bytes32 outer = keccak256(abi.encode(p, bytes32(uint256(_BRIBES_LAYOUT) + 4)));
    return uint8(uint256(_vm.load(bribes, keccak256(abi.encode(runId, outer)))));
}

// S34: the live rescue offer's pendingUntil (Kernel slot+5 = until mapping), for declineRescue(player, runId, until)
function untilOf(address kernel, address p) view returns (uint40) {
    return uint40(uint256(_vm.load(kernel, keccak256(abi.encode(p, bytes32(uint256(_KERNEL_LAYOUT) + 5))))));
}

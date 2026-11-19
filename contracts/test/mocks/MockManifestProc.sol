// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// Stand-in for the TapeOut processor as ManifestCheck sees it: netlist, circuitInfo, eval, initialize.
/// The beacon slot is set from the test with vm.store.
contract MockManifestProc {
    uint256 public chipId;
    bytes public nl;
    uint32 public nIn = 186;
    uint32 public nOut = 6;
    uint32 public gates = 4149;
    bool public reinitOpen;
    uint8 public delta; // added to every eval answer (0 = faithful)
    mapping(bytes32 => uint8) internal ans;

    constructor(uint256 id, bytes memory netlist_) {
        chipId = id;
        nl = netlist_;
    }

    function setInfo(uint32 i, uint32 o, uint32 g) external {
        nIn = i;
        nOut = o;
        gates = g;
    }

    function setNetlist(bytes calldata n) external {
        nl = n;
    }

    function setReinitOpen(bool b) external {
        reinitOpen = b;
    }

    function setDelta(uint8 d) external {
        delta = d;
    }

    function setAnswer(bytes calldata input, uint8 out) external {
        ans[keccak256(input)] = out;
    }

    function netlist(uint256) external view returns (bytes memory) {
        return nl;
    }

    function circuitInfo(uint256) external view returns (uint32, uint32, uint32, uint32) {
        return (nIn, nOut, 0, gates);
    }

    function eval(uint256, bytes calldata input) external view returns (bytes memory o) {
        o = new bytes(1);
        o[0] = bytes1(ans[keccak256(input)] + delta);
    }

    error InvalidInitialization();

    function initialize(string calldata, string calldata, address, address) external view {
        if (!reinitOpen) revert InvalidInitialization();
    }
}

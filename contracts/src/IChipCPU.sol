// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface IProcessor {
    function eval(uint256 id, bytes calldata input) external view returns (bytes memory);
    /// (nIn, nOut, unused 0, gates) as measured on X Layer after taping out the M3-L chip: (186, 6, 0, 4149)
    function circuitInfo(uint256 id) external view returns (uint32, uint32, uint32, uint32);
}

interface IBeacon {
    function implementation() external view returns (address);
}

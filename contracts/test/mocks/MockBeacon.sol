// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

contract MockBeacon {
    address public implementation;

    constructor(address impl) {
        implementation = impl;
    }

    function setImplementation(address impl) external {
        implementation = impl;
    }
}

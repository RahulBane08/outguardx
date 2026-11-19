// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// Beacon with the OZ v5 UpgradeableBeacon surface. `guarded` false = upgradeTo / transferOwnership accept anyone
/// (an open upgrade path although owner() may read 0).
contract MockOwnableBeacon {
    address public implementation;
    address public owner;
    bool public guardUpgrade = true;
    bool public guardTransfer = true;

    error OwnableUnauthorizedAccount(address account);

    constructor(address impl, address owner_) {
        implementation = impl;
        owner = owner_;
    }

    function setGuards(bool up, bool tr) external {
        guardUpgrade = up;
        guardTransfer = tr;
    }

    function upgradeTo(address impl) external {
        if (guardUpgrade && msg.sender != owner) revert OwnableUnauthorizedAccount(msg.sender);
        implementation = impl;
    }

    function transferOwnership(address o) external {
        if (guardTransfer && msg.sender != owner) revert OwnableUnauthorizedAccount(msg.sender);
        owner = o;
    }
}

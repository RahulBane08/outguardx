// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Manifest, ManifestCheck} from "../../script/ManifestCheck.sol";
import {OutguardBrains} from "../../src/OutguardBrains.sol";

/// External wrapper so vm.expectRevert sees the library's reverts as a call that fails.
contract ManifestHarness {
    function check(Manifest memory m) external {
        ManifestCheck.check(m);
    }

    function postDeploy(OutguardBrains g, uint16 setId, Manifest memory m) external view {
        ManifestCheck.postDeploy(g, setId, m);
    }
}

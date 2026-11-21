// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Manifest, ManifestCheck} from "../../script/ManifestCheck.sol";
import {OutguardXG2} from "../../src/OutguardXG2.sol";

/// External wrapper so vm.expectRevert sees the library's reverts as a call that fails.
contract ManifestHarness {
    function check(Manifest memory m) external {
        ManifestCheck.check(m);
    }

    function postDeploy(OutguardXG2 g, Manifest memory m) external view {
        ManifestCheck.postDeploy(g, m);
    }
}

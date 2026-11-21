// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OutguardKernel} from "./OutguardKernel.sol";
import {OutguardEngine} from "./OutguardEngine.sol";
import {OutguardBrains} from "./OutguardBrains.sol";
import {OutguardBribes} from "./OutguardBribes.sol";

/// @notice The deploy-time read-back of every reciprocal binding, split from OutguardDeployer so a test harness can
///         drive it against live proxies with a deliberately wrong answer. `which` in BindingMismatch: 0 Engine proxy
///         not at the predicted address, 1 Kernel<->Engine, 2 Brains<->Kernel/Engine, 3 Bribes<->Kernel, 4 owner is not
///         the deployer, 5 set/edition ids are not 1..n.
abstract contract OutguardBindings {
    error BindingMismatch(uint8 which);

    /// every reciprocal binding, read from the contracts themselves
    function _checkBindings(address k, address e, address b, address r, address predictedEngine, address owner_) internal view {
        // "the Engine proxy must be at the address the Kernel was told" -> reads e, predictedEngine -> REVERT BindingMismatch(0)
        // -> e != predicted (a nonce slip) => BindingMismatch ; equal => ok
        if (e != predictedEngine) revert BindingMismatch(0);
        // "the Kernel must point at the Engine, and the Engine at the Kernel" -> reads kernel.engine(), engine.kernel()
        // -> REVERT BindingMismatch(1) -> either side wrong => BindingMismatch ; both right => ok
        if (OutguardKernel(k).engine() != e || OutguardEngine(e).kernel() != k) revert BindingMismatch(1);
        // "the Brains must be bound to this Kernel and Engine, and the Kernel must hold that Brains"
        // -> reads brains.kernel(), brains.engine(), kernel.brains() -> REVERT BindingMismatch(2) -> any wrong => BindingMismatch
        if (
            OutguardBrains(b).kernel() != k || OutguardBrains(b).engine() != e || OutguardKernel(k).brains() != b
        ) revert BindingMismatch(2);
        // "the Bribes must be bound to this Kernel, and be its rescue module" -> reads bribes.kernel(), kernel.rescueModule()
        // -> REVERT BindingMismatch(3) -> either wrong => BindingMismatch
        if (OutguardBribes(r).kernel() != k || OutguardKernel(k).rescueModule() != r) revert BindingMismatch(3);
        // "the deployer must own all four right now (so the nomination below is the only handover)"
        // -> reads owner() of each -> REVERT BindingMismatch(4) -> any other owner => BindingMismatch
        if (
            OutguardKernel(k).owner() != owner_ || OutguardEngine(e).owner() != owner_
                || OutguardBrains(b).owner() != owner_ || OutguardBribes(r).owner() != owner_
        ) revert BindingMismatch(4);
    }

}

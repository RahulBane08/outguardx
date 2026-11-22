// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {OutguardKernel} from "../src/OutguardKernel.sol";
import {OutguardEngine} from "../src/OutguardEngine.sol";

/// Deploys the Kernel + Engine as UUPS proxies bound to each other (the way a real deploy does it: the Kernel proxy is
/// created first with the PREDICTED Engine proxy address, then the Engine proxy with the real Kernel proxy address).
abstract contract KernelBase is Test {
    OutguardKernel internal game;
    OutguardEngine internal engine;
    address internal kernelImpl;
    address internal engineImpl;

    /// a test may deploy a (legacy) Kernel implementation behind the proxy
    function _newKernelImpl() internal virtual returns (address) {
        return address(new OutguardKernel());
    }

    /// a test may deploy a harness Engine implementation behind the proxy
    function _newEngineImpl() internal virtual returns (address) {
        return address(new OutguardEngine());
    }

    function _deployStack(address owner_) internal {
        kernelImpl = _newKernelImpl();
        engineImpl = _newEngineImpl();
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        game = OutguardKernel(
            address(new ERC1967Proxy(kernelImpl, abi.encodeCall(OutguardKernel.initialize, (owner_, predicted))))
        );
        engine = OutguardEngine(
            address(new ERC1967Proxy(engineImpl, abi.encodeCall(OutguardEngine.initialize, (owner_, address(game)))))
        );
        assertEq(address(engine), predicted, "engine proxy address predicted");
    }
}

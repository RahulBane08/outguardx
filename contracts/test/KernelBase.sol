// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {OutguardKernel} from "../src/OutguardKernel.sol";
import {OutguardEngine} from "../src/OutguardEngine.sol";
import {prevRun, ridOf, turnOf} from "./RunIdOf.sol";

/// the Kernel ABI BEFORE H7 (frozen 90ce17c and the legacy test Kernel): no expected-identity args
interface IOldKernel {
    function startRun(address key, uint40 keyExpiry, uint16 editionId) external;
    function startRun(address key, uint40 keyExpiry, uint16 editionId, uint8 playMode) external;
    function forfeit(address player) external;
    function commit(address player, bytes32 h) external;
    function setSessionKey(address key, uint40 keyExpiry) external;
}

/// Deploys the Kernel + Engine as UUPS proxies bound to each other (the way a real deploy does it: the Kernel proxy is
/// created first with the PREDICTED Engine proxy address, then the Engine proxy with the real Kernel proxy address).
abstract contract KernelBase is Test {
    OutguardKernel internal game;
    OutguardEngine internal engine;
    address internal kernelImpl;
    address internal engineImpl;
    /// true while the proxy may still run a pre-H7 Kernel (set by a test that overrides _newKernelImpl with one)
    bool internal legacyKernel;
    bytes32 private constant _IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    /// the proxy still points at the pre-H7 implementation it was deployed with
    function _legacyNow() internal view returns (bool) {
        return legacyKernel && address(uint160(uint256(vm.load(address(game), _IMPL_SLOT)))) == kernelImpl;
    }

    /// commit as the CURRENT msg.sender (honours vm.prank) on either Kernel generation: the frozen pre-fix Kernel has the 2-arg commit,
    /// the current one takes the expected run / turn (read here with cheatcodes, which do not consume the prank)
    function _commitAny(address p, bytes32 h) internal {
        if (_legacyNow()) IOldKernel(address(game)).commit(p, h);
        else game.commit(p, h, ridOf(address(game), p), turnOf(address(game), p));
    }

    /// startRun as the CURRENT msg.sender (honours vm.prank) on either Kernel generation; `fourArg` picks the play-mode overload
    function _startCompat(address key, uint40 exp, uint16 ed, uint8 pm, bool fourArg) internal {
        _startCompatPv(key, exp, ed, pm, fourArg, prevRun(address(game)), _legacyNow());
    }

    /// same with the previous run id given (a gas test reads it and `legacy` BEFORE its gasleft() window: cheatcode calls are not part of the measured tx)
    function _startCompatPv(address key, uint40 exp, uint16 ed, uint8 pm, bool fourArg, uint32 pv, bool legacy) internal {
        if (legacy) {
            if (fourArg) IOldKernel(address(game)).startRun(key, exp, ed, pm);
            else IOldKernel(address(game)).startRun(key, exp, ed);
        } else if (fourArg) {
            game.startRun(key, exp, ed, pm, pv);
        } else {
            game.startRun(key, exp, ed, pv);
        }
    }

    function _forfeitCompat(address p) internal {
        if (_legacyNow()) IOldKernel(address(game)).forfeit(p);
        else game.forfeit(p, ridOf(address(game), p));
    }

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

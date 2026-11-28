// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {KernelBase, IOldKernel} from "./KernelBase.sol";
import {IRescueRun} from "../src/IOutguardRescue.sol";
import {OutguardBrains} from "../src/OutguardBrains.sol";
import {ridOf, turnOf, prevRun} from "./RunIdOf.sol";

/// Kernel + Engine + Brains as three UUPS proxies, the way a deploy wires them: Brains is created after the other
/// two (it needs both proxy addresses) and then handed to the Kernel with setBrains.
abstract contract ChipsBase is KernelBase {
    uint256 internal constant EVAL_GAS = 10_500_000;
    uint256 internal constant SETTLE_RESERVE = 700_000;
    /// the implementation address the beacon mock points at (the real TapeOut one on X Layer)
    address internal constant IMPL = 0x977f217887E085D298Cb3819cDAD5A0ee35F29B2;
    bytes32 internal constant SALT = keccak256("salt");

    OutguardBrains internal brains;
    address internal brainsImpl;

    function _deployBrains(address proc, address beacon_) internal {
        brainsImpl = address(new OutguardBrains(proc, beacon_, SETTLE_RESERVE));
        brains = OutguardBrains(
            address(
                new ERC1967Proxy(
                    brainsImpl,
                    abi.encodeCall(OutguardBrains.initialize, (address(this), address(game), address(engine)))
                )
            )
        );
        game.setBrains(address(brains));
    }

    /// the expected netlist hash of mock chip `id` (the mock processors return abi.encodePacked("mock-netlist", id))
    function _nl(uint256 id) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked("mock-netlist", id));
    }

    function _nls(uint256[3] memory ids) internal pure returns (bytes32[3] memory h) {
        for (uint256 i; i < 3; i++) {
            h[i] = _nl(ids[i]);
        }
    }

    /// addSet with the right expected netlist hashes
    function _addRaw(OutguardBrains b, uint256[3] memory ids, address[3] memory encs, uint256[3] memory gs)
        internal
        returns (uint16)
    {
        return b.addSet(ids, encs, gs, _nls(ids));
    }

    /// a set of three guards with the same gas; added CLOSED by the registry, opened here
    function _addSet(uint256[3] memory ids, address[3] memory encs, uint256 gas_) internal returns (uint16 setId) {
        setId = _addRaw(brains, ids, encs, [gas_, gas_, gas_]);
        brains.setSetOpen(setId, true);
    }

    /// a chips edition on `setId`, open, rescue pause on
    function _addChipsEdition(uint16 setId) internal returns (uint16 ed) {
        ed = game.addEdition(1, game.MODE_EASY_HASH(), setId, 1);
        game.setEditionOpen(ed, true);
    }

    function _startOn(address p, uint16 ed) internal {
        vm.prank(p);
        game.startRun(address(0), 0, ed, prevRun(address(game)));
    }

    function _commitHash(address p, uint8 move) internal view returns (bytes32) {
        IRescueRun.Run memory r = game.getRun(p);
        return keccak256(abi.encode(p, r.runId, r.turn, move, SALT, block.chainid, address(game), game.runEdition(p)));
    }

    function _commit(address p, uint8 move) internal {
        bytes32 h = _commitHash(p, move);
        // the frozen pre-fix Kernel (upgrade tests) has the 2-arg commit; the current one takes the expected run / turn
        bool legacy = _legacyNow();
        (uint32 rid, uint8 tn) = (ridOf(address(game), p), turnOf(address(game), p));
        vm.prank(p);
        if (legacy) IOldKernel(address(game)).commit(p, h);
        else game.commit(p, h, rid, tn);
    }

    function _reveal(address p, uint8 move) internal {
        vm.roll(vm.getBlockNumber() + 2);
        vm.prank(p);
        game.reveal(p, move, SALT);
    }

    function _think(address p, uint8 g) internal {
        vm.prank(p);
        brains.think(p, g, ridOf(address(game), p), turnOf(address(game), p));
    }

    function _thinkAll(address p) internal {
        for (uint8 g; g < 3; g++) {
            _think(p, g);
        }
    }
}

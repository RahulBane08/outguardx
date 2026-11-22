// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {OutguardKernel} from "./OutguardKernel.sol";
import {OutguardEngine} from "./OutguardEngine.sol";
import {OutguardBrains} from "./OutguardBrains.sol";
import {OutguardBribes} from "./OutguardBribes.sol";
import {OutguardBindings} from "./OutguardBindings.sol";

/// @title OutguardDeployer
/// @notice ONE transaction brings up the whole game: the constructor creates the four ERC1967 proxies (Kernel, Engine,
///         Brains, Bribes) with their initialize calldata INSIDE the proxy constructor (so a proxy is never live and
///         uninitialised), wires them, adds the guard sets and editions, reads every binding back, and nominates the final
///         owner. The four IMPLEMENTATIONS are deployed beforehand by the caller (their initcode is too big to embed
///         here); this contract only checks that each has code.
///         PREDICTED ADDRESSES: the Kernel and the Engine need each other's PROXY address at initialize time. A contract's
///         CREATE addresses follow its nonce (1, 2, ...): the Kernel proxy is created first (nonce 1) and is told the
///         Engine proxy's address (nonce 2); the Engine proxy is then created with the real Kernel address. The
///         reciprocal bindings are read back afterwards (revert BindingMismatch), so a wrong prediction cannot ship.
///         LAYOUT OF THE GAME IT BUILDS: edition 0 = the house game (made by the Kernel's initialize: LEGACY rules v1, Easy only, open, no
///         chips; no v2 house edition is registered here); for every set i (1-based, in the order passed) one chips edition i on set i,
///         rescue pause ON, registered as a RULES v2 edition (RULES_VERSION_V4 + MODE_PLAY_HASH): it plays Easy (3-arg startRun, or
///         play mode 0), Medium and Hard (4-arg startRun). Edition id i == set id i, as before (no v1 chips edition is registered: it
///         would add nothing a v2 edition does not offer). A v2 house edition is one owner call addEdition(2, MODE_PLAY_HASH, 0, 1). Sets and editions
///         are added CLOSED, the wiring is checked, and only then opened (all inside this one transaction). The KERNEL
///         itself is left globally CLOSED (`setOpen(false)`): nothing is playable until the final owner has accepted
///         ownership of all four modules and then calls `kernel.setOpen(true)` (launch order: accept x4, verify owners, open).
///         OWNERSHIP: every module is owned by THIS contract during construction; at the end each gets
///         transferOwnership(finalOwner). The modules are Ownable2Step: finalOwner is only NOMINATED and must call
///         acceptOwnership() on each of the four proxies (until then the deployer, which has no function to use it, is the
///         owner and the game cannot be upgraded or reconfigured), and then open the Kernel. Rescue module, Brains and the sets are wired here, once.
///         After the constructor this contract holds no state except the four proxy addresses (public immutables).
contract OutguardDeployer is OutguardBindings {
    /// the four already-deployed implementations
    struct Impls {
        address kernel;
        address engine;
        address brains;
        address bribes;
    }

    /// one guard set (3 guards): chip ids on the TapeOut CPU, stateless encoders, think gas, expected netlist hashes
    struct GuardSet {
        uint256[3] chipIds;
        address[3] encoders;
        uint256[3] evalGas;
        bytes32[3] netlistHashes;
    }

    address public immutable kernel;
    address public immutable engine;
    address public immutable brains;
    address public immutable bribes;

    event Deployed(
        address kernel, address engine, address brains, address bribes, address indexed finalOwner, uint256 sets
    );

    error ZeroAddress();
    error NoCode(address at);
    error NoSets();

    /// @param impls      the four implementation contracts (each must have code).
    /// @param finalOwner nominated owner of all four proxies (must call acceptOwnership on each).
    /// @param treasury   Bribes treasury.
    /// @param basePrice  Bribes base price in wei.
    /// @param sets       guard sets to add (at least one); set i gets chips edition i.
    constructor(
        Impls memory impls,
        address finalOwner,
        address treasury,
        uint256 basePrice,
        GuardSet[] memory sets
    ) {
        // "the final owner must be a real address" -> reads finalOwner -> REVERT ZeroAddress -> 0x0 => ZeroAddress ; 0xA => ok
        if (finalOwner == address(0)) revert ZeroAddress();
        // "at least one guard set must be passed (a chips game needs one)" -> reads sets.length -> REVERT NoSets
        // -> 0 sets => NoSets ; 1 set => ok
        if (sets.length == 0) revert NoSets();
        _hasCode(impls.kernel);
        _hasCode(impls.engine);
        _hasCode(impls.brains);
        _hasCode(impls.bribes);

        // Kernel = nonce 1, Engine = nonce 2 (the Kernel is told the Engine's predicted address)
        address predictedEngine = _create(address(this), 2);
        address k = _proxy(impls.kernel, abi.encodeCall(OutguardKernel.initialize, (address(this), predictedEngine)));
        address e = _proxy(impls.engine, abi.encodeCall(OutguardEngine.initialize, (address(this), k)));
        address b = _proxy(impls.brains, abi.encodeCall(OutguardBrains.initialize, (address(this), k, e)));
        address r = _proxy(impls.bribes, abi.encodeCall(OutguardBribes.initialize, (address(this), k, treasury, basePrice)));

        OutguardKernel kern = OutguardKernel(k);
        kern.setBrains(b);
        kern.setRescueModule(r);
        OutguardBrains br = OutguardBrains(b);
        for (uint256 i; i < sets.length; i++) {
            uint16 sid = br.addSet(sets[i].chipIds, sets[i].encoders, sets[i].evalGas, sets[i].netlistHashes);
            // rules v2 (Easy / Medium / Hard): the v1 identity would make every chips edition Easy-only (PlayModeNotInEdition)
            uint16 eid = kern.addEdition(kern.RULES_VERSION_V4(), kern.MODE_PLAY_HASH(), sid, kern.RESCUE_ON());
            // "set i must get id i and edition i (ids are append-only, 1-based)" -> reads sid, eid, i
            // -> REVERT BindingMismatch(5) -> sid 2 at i 0 => BindingMismatch ; sid 1, eid 1 at i 0 => ok
            if (sid != i + 1 || eid != i + 1) revert BindingMismatch(5);
        }

        _checkBindings(k, e, b, r, predictedEngine, address(this));

        // wiring is read back: now open the sets and the editions
        for (uint256 i = 1; i <= sets.length; i++) {
            br.setSetOpen(uint16(i), true);
            kern.setEditionOpen(uint16(i), true);
        }

        // "the game is not playable while nobody can yet administer it" -> closes the Kernel globally
        // (startRun and commit revert GameClosed) until the final owner accepted all four and calls setOpen(true)
        kern.setOpen(false);

        OutguardKernel(k).transferOwnership(finalOwner);
        OutguardEngine(e).transferOwnership(finalOwner);
        br.transferOwnership(finalOwner);
        OutguardBribes(r).transferOwnership(finalOwner);

        kernel = k;
        engine = e;
        brains = b;
        bribes = r;
        emit Deployed(k, e, b, r, finalOwner, sets.length);
    }

    function _hasCode(address a) private view {
        // "an implementation must be a real contract" -> reads a.code.length -> REVERT NoCode(a)
        // -> an EOA or 0x0 => NoCode ; a deployed implementation => ok
        if (a.code.length == 0) revert NoCode(a);
    }

    /// the one `new` site of the proxy (initialize runs inside the proxy constructor)
    function _proxy(address impl, bytes memory data) private returns (address) {
        return address(new ERC1967Proxy(impl, data));
    }

    /// address of the contract `deployer` creates with its nonce-th CREATE (nonce 1..127), per the RLP rule
    function _create(address deployer, uint8 nonce) private pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xd6), bytes1(0x94), deployer, bytes1(nonce))))));
    }
}

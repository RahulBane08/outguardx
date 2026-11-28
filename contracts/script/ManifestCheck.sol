// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {OutguardBrains} from "../src/OutguardBrains.sol";

interface IProcCheck {
    function netlist(uint256 id) external view returns (bytes memory);
    function circuitInfo(uint256 id) external view returns (uint32, uint32, uint32, uint32);
    function eval(uint256 id, bytes calldata input) external view returns (bytes memory);
    function initialize(string calldata, string calldata, address, address) external;
}

interface IBeaconCheck {
    function implementation() external view returns (address);
    function owner() external view returns (address);
    function upgradeTo(address) external;
    function transferOwnership(address) external;
}

/// Everything the deploy is pinned to. Built from deploy/manifest.json by ManifestCheck.load.
struct Manifest {
    uint256 chainId;
    address proc;
    address beacon;
    address impl;
    bytes32 procCodehash;
    bytes32 beaconCodehash;
    bytes32 implCodehash;
    uint256 chipId;
    uint32 nIn;
    uint32 nOut;
    uint32 gates;
    bytes32 netlistKeccak; // keccak256 of the netlist bytes in test/vectors/chip_M3-L_guard.json
    uint256 evalGas;
    uint256 settleReserve;
    uint256 gasFloor;
    uint256[] parityIdx; // record numbers in m3l.json
    bytes[] parityIn; // bits_packed of those records
    uint256[] parityOut; // the model byte of those records
}

/// Pre-deploy checks (check) and post-deploy checks (postDeploy). READ-ONLY on chain: the only state-changing
/// calls are probes that must revert, and they run inside a snapshot that is always rolled back.
library ManifestCheck {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// EIP-1967 slots
    bytes32 internal constant BEACON_SLOT = 0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50;
    bytes32 internal constant IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    /// "no chip id yet" marker (chip id 0 is a real id)
    uint256 internal constant NO_CHIP = type(uint256).max;
    /// the caller used for probes. Nobody can sign as address(0), so a probe from address(0) proves nothing:
    /// with owner() == address(0) the check "msg.sender == owner" would PASS for a zero-address caller.
    address internal constant PROBE = address(0xBAD1);

    error WrongChain();
    error CodeMissing(address at);
    error CodehashMismatch(address at, bytes32 want, bytes32 got);
    error BeaconSlotMismatch(address want, address got);
    error ImplSlotNotEmpty();
    error ImplMismatch(address want, address got);
    error WrongShape(uint32 nIn, uint32 nOut, uint32 gates);
    error NetlistMismatch(bytes32 want, bytes32 got);
    error UpgradePathOpen(address at);
    error ReinitOpen();
    error ParityMismatch(uint256 index, uint256 want, uint256 got);
    error ImmutableMismatch(string field, bytes32 want, bytes32 got);
    error ChipIdMissing();
    error LocalFileChanged(string path, bytes32 want, bytes32 got);

    // ------------------------------------------------------------------ pre-deploy

    /// The X Layer infrastructure only: chain, processor / beacon / implementation code hashes, proxy slots, closed upgrade
    /// and re-initialisation paths. No chip fields are read, so DeployStack (which tapes out its own FULL / JOINT chips) can run it.
    function checkInfra(Manifest memory m) internal {
        // "we must be on the chain the manifest was written for" -> reads block.chainid, m.chainId
        // -> revert WrongChain -> chain 1 vs manifest 196 => WrongChain ; 196 vs 196 => ok
        if (block.chainid != m.chainId) revert WrongChain();

        _code(m.proc, m.procCodehash);
        _code(m.beacon, m.beaconCodehash);
        _code(m.impl, m.implCodehash);

        // "the processor must read its implementation from OUR beacon" -> reads the proxy's beacon slot, m.beacon
        // -> revert BeaconSlotMismatch -> slot holds 0xAAAA, manifest 0xf70d... => revert ; both 0xf70d... => ok
        address slotBeacon = address(uint160(uint256(vm.load(m.proc, BEACON_SLOT))));
        if (slotBeacon != m.beacon) revert BeaconSlotMismatch(m.beacon, slotBeacon);

        // "a beacon proxy keeps nothing in the implementation slot (else it is a different kind of proxy)"
        // -> reads the proxy's impl slot -> revert ImplSlotNotEmpty -> slot 0 => ok ; slot 0xAAAA => revert
        if (vm.load(m.proc, IMPL_SLOT) != bytes32(0)) revert ImplSlotNotEmpty();

        // "the beacon must point at the implementation we hashed" -> reads beacon.implementation(), m.impl
        // -> revert ImplMismatch -> beacon says 0xBAD, manifest 0x977f... => revert ; both 0x977f... => ok
        address liveImpl = IBeaconCheck(m.beacon).implementation();
        if (liveImpl != m.impl) revert ImplMismatch(m.impl, liveImpl);

        _upgradePath(m);
        _reinit(m);
    }

    /// The whole manifest: the X Layer infrastructure (checkInfra) + the M3-L chip (shape, netlist, parity).
    function check(Manifest memory m) internal {
        checkInfra(m);

        (uint32 nIn, uint32 nOut, uint32 zero, uint32 gates) = IProcCheck(m.proc).circuitInfo(m.chipId);
        // "the chip must have exactly the measured shape (186 in, 6 out, 0, 4149 gates)"
        // -> reads nIn, nOut, zero, gates against m.nIn, m.nOut, m.gates -> revert WrongShape(got values)
        // -> chip reports (48, 1, 0, 100) => WrongShape(48, 1, 100) ; (186, 6, 0, 4149) => ok
        if (nIn != m.nIn || nOut != m.nOut || zero != 0 || gates != m.gates) revert WrongShape(nIn, nOut, gates);

        // "the netlist on chain must be the netlist we hold locally" -> reads keccak256(proc.netlist(chipId)),
        // m.netlistKeccak -> revert NetlistMismatch(want, got) -> chain hash 0x11.. vs local 0x7c81.. => revert ; equal => ok
        bytes32 liveNl = keccak256(IProcCheck(m.proc).netlist(m.chipId));
        if (liveNl != m.netlistKeccak) revert NetlistMismatch(m.netlistKeccak, liveNl);

        _parity(m);
    }

    function _code(address at, bytes32 want) private view {
        // "every pinned address must hold code" -> reads at.code.length -> revert CodeMissing(at)
        // -> an EOA (length 0) => CodeMissing(it) ; a contract (length > 0) => ok
        if (at.code.length == 0) revert CodeMissing(at);
        bytes32 got = at.codehash;
        // "the code must be the exact code we hashed" -> reads at.codehash, want -> revert CodehashMismatch
        // -> got 0xaa.. want 0x8c79.. => revert ; got == want => ok
        if (got != want) revert CodehashMismatch(at, want, got);
    }

    function _upgradePath(Manifest memory m) private {
        // "nobody owns the beacon, so nobody can ever swap the implementation" -> reads beacon.owner()
        // -> revert UpgradePathOpen(beacon) -> owner 0x0000 => ok ; owner 0xA11CE => revert
        if (IBeaconCheck(m.beacon).owner() != address(0)) revert UpgradePathOpen(m.beacon);

        uint256 snap = vm.snapshotState();
        vm.prank(PROBE);
        (bool upOk,) = m.beacon.call(abi.encodeCall(IBeaconCheck.upgradeTo, (address(0xBAD2))));
        // rolled back whatever happened: a probe that SUCCEEDED must not leave the fork changed
        vm.revertToState(snap);
        // "a stranger must not be able to upgrade the beacon" -> reads upOk (did upgradeTo succeed)
        // -> revert UpgradePathOpen(beacon) -> call reverted (upOk false) => ok ; call succeeded => revert
        if (upOk) revert UpgradePathOpen(m.beacon);

        snap = vm.snapshotState();
        vm.prank(PROBE);
        (bool toOk,) = m.beacon.call(abi.encodeCall(IBeaconCheck.transferOwnership, (PROBE)));
        vm.revertToState(snap);
        // "a stranger must not be able to take ownership of the beacon" -> reads toOk
        // -> revert UpgradePathOpen(beacon) -> reverted (toOk false) => ok ; succeeded => revert
        if (toOk) revert UpgradePathOpen(m.beacon);
    }

    function _reinit(Manifest memory m) private {
        uint256 snap = vm.snapshotState();
        vm.prank(PROBE);
        (bool ok,) = m.proc.call(abi.encodeCall(IProcCheck.initialize, ("", "", PROBE, PROBE)));
        vm.revertToState(snap);
        // "the processor must refuse a second initialize()" -> reads ok (did initialize succeed)
        // -> revert ReinitOpen -> call reverted (ok false, InvalidInitialization) => ok ; succeeded => revert
        if (ok) revert ReinitOpen();
    }

    function _parity(Manifest memory m) private view {
        for (uint256 i; i < m.parityIn.length; i++) {
            bytes memory o = IProcCheck(m.proc).eval(m.chipId, m.parityIn[i]);
            // "a bad answer length counts as a mismatch, never a pass" -> reads o.length
            // -> got = max uint if length != 1 -> length 2 => got = max ; length 1 => got = the byte
            uint256 got = o.length == 1 ? uint256(uint8(o[0])) : type(uint256).max;
            // "the chip must give the model's byte for each sampled record" -> reads got, m.parityOut[i]
            // -> revert ParityMismatch(record, want, got) -> record 60: model 24, chip 25 => revert ; 24 vs 24 => ok
            if (got != m.parityOut[i]) revert ParityMismatch(m.parityIdx[i], m.parityOut[i], got);
        }
    }

    // ------------------------------------------------------------------ post-deploy

    /// The Brains PROXY (pins are implementation immutables, read through the proxy) and one set: every pinned value
    /// equals the manifest, and all three guards of the set are the manifest's chip (the stand-in set; a trained set
    /// has its own chips and is checked by its own manifest).
    function postDeploy(OutguardBrains g, uint16 setId, Manifest memory m) internal view {
        _eq("PROC", bytes32(uint256(uint160(g.PROC()))), bytes32(uint256(uint160(m.proc))));
        _eq("PROC_CODEHASH", g.PROC_CODEHASH(), m.procCodehash);
        _eq("BEACON", bytes32(uint256(uint160(g.BEACON()))), bytes32(uint256(uint160(m.beacon))));
        _eq("BEACON_CODEHASH", g.BEACON_CODEHASH(), m.beaconCodehash);
        _eq("IMPL", bytes32(uint256(uint160(g.IMPL()))), bytes32(uint256(uint160(m.impl))));
        _eq("IMPL_CODEHASH", g.IMPL_CODEHASH(), m.implCodehash);
        _eq("SETTLE_RESERVE", bytes32(g.SETTLE_RESERVE()), bytes32(m.settleReserve));
        (, OutguardBrains.GuardCfg[3] memory cfg) = g.getSet(setId);
        for (uint8 i; i < 3; i++) {
            _eq("CHIP_ID", bytes32(cfg[i].chipId), bytes32(m.chipId));
            _eq("CHIP_NIN", bytes32(uint256(cfg[i].nIn)), bytes32(uint256(m.nIn)));
            _eq("CHIP_GATES", bytes32(uint256(cfg[i].gates)), bytes32(uint256(m.gates)));
            _eq("NETLIST_HASH", cfg[i].netlistHash, m.netlistKeccak);
            _eq("EVAL_GAS", bytes32(cfg[i].evalGas), bytes32(m.evalGas));
            _eq("gasFloor", bytes32(g.gasFloor(setId, i)), bytes32(m.gasFloor));
        }
    }

    function _eq(string memory field, bytes32 got, bytes32 want) private pure {
        // "every pinned value in the deployed contract must equal the manifest" -> reads got (contract), want (manifest)
        // -> revert ImmutableMismatch(field, want, got) -> EVAL_GAS 9,000,000 vs 10,500,000 => revert ; equal => ok
        if (got != want) revert ImmutableMismatch(field, want, got);
    }

    // ------------------------------------------------------------------ loading

    /// Reads the manifest and the two local vector files. chipId: env CHIP_ID wins, else manifest.chipId, else NO_CHIP.
    function load(string memory manifestPath) internal view returns (Manifest memory m) {
        string memory j = vm.readFile(manifestPath);
        m.chainId = vm.parseJsonUint(j, ".chainId");
        m.proc = vm.parseJsonAddress(j, ".proc.address");
        m.beacon = vm.parseJsonAddress(j, ".beacon.address");
        m.impl = vm.parseJsonAddress(j, ".impl.address");
        m.procCodehash = vm.parseJsonBytes32(j, ".proc.codehash");
        m.beaconCodehash = vm.parseJsonBytes32(j, ".beacon.codehash");
        m.implCodehash = vm.parseJsonBytes32(j, ".impl.codehash");
        m.nIn = uint32(vm.parseJsonUint(j, ".shape.nIn"));
        m.nOut = uint32(vm.parseJsonUint(j, ".shape.nOut"));
        m.gates = uint32(vm.parseJsonUint(j, ".shape.gates"));
        m.netlistKeccak = vm.parseJsonBytes32(j, ".netlistKeccak");
        m.evalGas = vm.parseJsonUint(j, ".evalGas");
        m.settleReserve = vm.parseJsonUint(j, ".settleReserve");
        m.gasFloor = vm.parseJsonUint(j, ".gasFloor");

        // chip id: a JSON null cannot be parsed as a number, so the parse failing means "not set"
        m.chipId = NO_CHIP;
        try vm.parseJsonUint(j, ".chipId") returns (uint256 id) {
            m.chipId = id;
        } catch {}
        m.chipId = vm.envOr("CHIP_ID", m.chipId);

        // the local files must be the ones the manifest hashed
        string memory chipPath = vm.parseJsonString(j, ".files.chip.path");
        string memory vecPath = vm.parseJsonString(j, ".files.vectors.path");
        string memory chip = vm.readFile(chipPath);
        string memory vec = vm.readFile(vecPath);
        _file(chipPath, sha256(bytes(chip)), vm.parseJsonBytes32(j, ".files.chip.sha256"));
        _file(vecPath, sha256(bytes(vec)), vm.parseJsonBytes32(j, ".files.vectors.sha256"));
        bytes32 nlHash = keccak256(vm.parseJsonBytes(chip, ".netlist"));
        _file(string.concat(chipPath, "#netlist"), nlHash, m.netlistKeccak);

        // fixed parity sample: records 0, stride, 2*stride, ...
        uint256 count = vm.parseJsonUint(j, ".paritySample.count");
        uint256 stride = vm.parseJsonUint(j, ".paritySample.stride");
        bytes[] memory ins = abi.decode(vm.parseJson(vec, ".vectors[*].bits_packed"), (bytes[]));
        uint256[] memory outs = abi.decode(vm.parseJson(vec, ".vectors[*].out"), (uint256[]));
        m.parityIdx = new uint256[](count);
        m.parityIn = new bytes[](count);
        m.parityOut = new uint256[](count);
        for (uint256 i; i < count; i++) {
            uint256 r = i * stride;
            m.parityIdx[i] = r;
            m.parityIn[i] = ins[r];
            m.parityOut[i] = outs[r];
        }
    }

    function _file(string memory path, bytes32 got, bytes32 want) private pure {
        // "a local file must hash to what the manifest says" -> reads got (file), want (manifest)
        // -> revert LocalFileChanged(path, want, got) -> one byte edited in m3l.json => revert ; unchanged => ok
        if (got != want) revert LocalFileChanged(path, want, got);
    }
}

/// DeployStack's pre-broadcast check in its own contract (own code + stack: inlining load() into the deploy script overflows the stack).
/// Created and called before vm.startBroadcast, so it is never sent on chain.
contract ManifestInfraCheck {
    function run(string calldata path, address proc, address beacon) external {
        Manifest memory m = ManifestCheck.load(path);
        require(m.proc == proc && m.beacon == beacon, "DeployStack PROC / BEACON != manifest");
        ManifestCheck.checkInfra(m);
    }
}

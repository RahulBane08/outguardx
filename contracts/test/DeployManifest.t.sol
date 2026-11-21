// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {KernelBase} from "./KernelBase.sol";
import {Manifest, ManifestCheck as MC} from "../script/ManifestCheck.sol";
import {OutguardBrains} from "../src/OutguardBrains.sol";
import {EncoderM3L} from "../src/EncoderM3L.sol";
import {MockBeacon} from "./mocks/MockBeacon.sol";
import {MockManifestProc} from "./mocks/MockManifestProc.sol";
import {MockOwnableBeacon} from "./mocks/MockOwnableBeacon.sol";
import {ManifestHarness} from "./mocks/ManifestHarness.sol";

/// Offline: every ManifestCheck failure, with its exact error and args.
contract DeployManifestTest is KernelBase {
    uint256 constant CHIP = 7;
    bytes constant NL = hex"0000008e00008e";
    bytes constant IN0 = hex"01";
    bytes constant IN1 = hex"02";

    ManifestHarness h;
    MockManifestProc proc;
    MockOwnableBeacon beacon;
    MockBeacon impl; // any contract with its own code stands in for the implementation
    Manifest m;

    function setUp() public {
        h = new ManifestHarness();
        impl = new MockBeacon(address(0));
        beacon = new MockOwnableBeacon(address(impl), address(0));
        proc = new MockManifestProc(CHIP, NL);
        proc.setAnswer(IN0, 24);
        proc.setAnswer(IN1, 9);
        vm.store(address(proc), MC.BEACON_SLOT, bytes32(uint256(uint160(address(beacon)))));

        m.chainId = block.chainid;
        m.proc = address(proc);
        m.beacon = address(beacon);
        m.impl = address(impl);
        m.procCodehash = address(proc).codehash;
        m.beaconCodehash = address(beacon).codehash;
        m.implCodehash = address(impl).codehash;
        m.chipId = CHIP;
        m.nIn = 186;
        m.nOut = 6;
        m.gates = 4149;
        m.netlistKeccak = keccak256(NL);
        m.evalGas = 10_500_000;
        m.settleReserve = 700_000;
        m.gasFloor = 11_200_200;
        m.parityIdx = new uint256[](2);
        m.parityIdx[0] = 0;
        m.parityIdx[1] = 60;
        m.parityIn = new bytes[](2);
        m.parityIn[0] = IN0;
        m.parityIn[1] = IN1;
        m.parityOut = new uint256[](2);
        m.parityOut[0] = 24;
        m.parityOut[1] = 9;
    }

    /// the real OutguardBrains behind a proxy on the mock processor, with one set of three guards on the manifest's chip
    function _deploy() internal returns (OutguardBrains b, uint16 setId) {
        _deployStack(address(this));
        address impl_ = address(new OutguardBrains(m.proc, m.beacon, m.settleReserve));
        b = OutguardBrains(
            address(
                new ERC1967Proxy(
                    impl_, abi.encodeCall(OutguardBrains.initialize, (address(this), address(game), address(engine)))
                )
            )
        );
        address e = address(new EncoderM3L());
        setId = b.addSet(
            [m.chipId, m.chipId, m.chipId],
            [e, e, e],
            [m.evalGas, m.evalGas, m.evalGas],
            [m.netlistKeccak, m.netlistKeccak, m.netlistKeccak]
        );
    }

    function test_happyPath() public {
        h.check(m);
        (OutguardBrains b, uint16 sid) = _deploy();
        h.postDeploy(b, sid, m);
    }

    function test_wrongChain() public {
        m.chainId = 196;
        vm.expectRevert(abi.encodeWithSelector(MC.WrongChain.selector));
        h.check(m);
    }

    function test_codeMissing() public {
        m.impl = address(0xDEAD);
        vm.expectRevert(abi.encodeWithSelector(MC.CodeMissing.selector, address(0xDEAD)));
        h.check(m);
    }

    function test_codehashMismatchProc() public {
        m.procCodehash = bytes32(uint256(1));
        vm.expectRevert(
            abi.encodeWithSelector(
                MC.CodehashMismatch.selector, address(proc), bytes32(uint256(1)), address(proc).codehash
            )
        );
        h.check(m);
    }

    function test_codehashMismatchBeacon() public {
        m.beaconCodehash = bytes32(uint256(2));
        vm.expectRevert(
            abi.encodeWithSelector(
                MC.CodehashMismatch.selector, address(beacon), bytes32(uint256(2)), address(beacon).codehash
            )
        );
        h.check(m);
    }

    function test_codehashMismatchImpl() public {
        m.implCodehash = bytes32(uint256(3));
        vm.expectRevert(
            abi.encodeWithSelector(
                MC.CodehashMismatch.selector, address(impl), bytes32(uint256(3)), address(impl).codehash
            )
        );
        h.check(m);
    }

    function test_beaconSlotWrong() public {
        vm.store(address(proc), MC.BEACON_SLOT, bytes32(uint256(uint160(address(0xAAAA)))));
        vm.expectRevert(abi.encodeWithSelector(MC.BeaconSlotMismatch.selector, address(beacon), address(0xAAAA)));
        h.check(m);
    }

    function test_implSlotNonzero() public {
        vm.store(address(proc), MC.IMPL_SLOT, bytes32(uint256(uint160(address(impl)))));
        vm.expectRevert(abi.encodeWithSelector(MC.ImplSlotNotEmpty.selector));
        h.check(m);
    }

    function test_beaconPointsElsewhere() public {
        MockOwnableBeacon other = new MockOwnableBeacon(address(0xBAD), address(0));
        // same code as the manifest beacon, so the codehash check passes and the implementation check is the one that fires
        vm.etch(address(beacon), address(other).code);
        vm.store(address(beacon), bytes32(0), bytes32(uint256(uint160(address(0xBAD)))));
        vm.expectRevert(abi.encodeWithSelector(MC.ImplMismatch.selector, address(impl), address(0xBAD)));
        h.check(m);
    }

    function test_wrongShape() public {
        proc.setInfo(48, 1, 100);
        vm.expectRevert(abi.encodeWithSelector(MC.WrongShape.selector, uint32(48), uint32(1), uint32(100)));
        h.check(m);
    }

    /// each shape field alone must trip WrongShape (a test that changes all three at once can't tell which check exists)
    function test_wrongShapeOneFieldAtATime() public {
        uint32[3][3] memory cases = [[uint32(185), 6, 4149], [uint32(186), 5, 4149], [uint32(186), 6, 4148]];
        for (uint256 i; i < 3; i++) {
            proc.setInfo(cases[i][0], cases[i][1], cases[i][2]);
            vm.expectRevert(abi.encodeWithSelector(MC.WrongShape.selector, cases[i][0], cases[i][1], cases[i][2]));
            h.check(m);
        }
    }

    function test_netlistMismatch() public {
        proc.setNetlist(hex"deadbeef");
        vm.expectRevert(abi.encodeWithSelector(MC.NetlistMismatch.selector, keccak256(NL), keccak256(hex"deadbeef")));
        h.check(m);
    }

    function test_beaconOwnerLive() public {
        MockOwnableBeacon owned = new MockOwnableBeacon(address(impl), address(0xA11CE));
        m.beacon = address(owned);
        m.beaconCodehash = address(owned).codehash;
        vm.store(address(proc), MC.BEACON_SLOT, bytes32(uint256(uint160(address(owned)))));
        vm.expectRevert(abi.encodeWithSelector(MC.UpgradePathOpen.selector, address(owned)));
        h.check(m);
    }

    /// owner() reads 0 but upgradeTo accepts a stranger: the probe, not the owner read, must catch it
    function test_upgradeToOpenFromStranger() public {
        beacon.setGuards(false, true);
        vm.expectRevert(abi.encodeWithSelector(MC.UpgradePathOpen.selector, address(beacon)));
        h.check(m);
        // and the probe left nothing behind (snapshot rolled back)
        assertEq(beacon.implementation(), address(impl));
    }

    function test_transferOwnershipOpenFromStranger() public {
        beacon.setGuards(true, false);
        vm.expectRevert(abi.encodeWithSelector(MC.UpgradePathOpen.selector, address(beacon)));
        h.check(m);
        assertEq(beacon.owner(), address(0));
    }

    function test_reinitOpen() public {
        proc.setReinitOpen(true);
        vm.expectRevert(abi.encodeWithSelector(MC.ReinitOpen.selector));
        h.check(m);
    }

    function test_parityMismatch() public {
        // record 60 (second sample): model says 9, chip answers 9 + 1
        proc.setAnswer(IN1, 10);
        vm.expectRevert(abi.encodeWithSelector(MC.ParityMismatch.selector, uint256(60), uint256(9), uint256(10)));
        h.check(m);
    }

    function test_postDeployImmutableMismatch() public {
        (OutguardBrains g, uint16 sid) = _deploy();
        m.evalGas = 9_000_000;
        vm.expectRevert(
            abi.encodeWithSelector(
                MC.ImmutableMismatch.selector, "EVAL_GAS", bytes32(uint256(9_000_000)), bytes32(uint256(10_500_000))
            )
        );
        h.postDeploy(g, sid, m);
    }

    function test_postDeployGasFloorMismatch() public {
        (OutguardBrains g, uint16 sid) = _deploy();
        m.gasFloor = 11_200_201;
        vm.expectRevert(
            abi.encodeWithSelector(
                MC.ImmutableMismatch.selector, "gasFloor", bytes32(uint256(11_200_201)), bytes32(uint256(11_200_200))
            )
        );
        h.postDeploy(g, sid, m);
    }

    function _expectField(string memory field, bytes32 want, bytes32 got, OutguardBrains g, uint16 sid) internal {
        vm.expectRevert(abi.encodeWithSelector(MC.ImmutableMismatch.selector, field, want, got));
        h.postDeploy(g, sid, m);
    }

    /// every checked field fires on its own (the deployed Brains is untouched, the manifest is changed one field at a time)
    function test_postDeployEachField() public {
        (OutguardBrains g, uint16 sid) = _deploy();
        Manifest memory ok = m;
        m.proc = address(0xAA);
        _expectField("PROC", bytes32(uint256(uint160(address(0xAA)))), bytes32(uint256(uint160(address(proc)))), g, sid);
        m = ok;
        m.procCodehash = bytes32(uint256(7));
        _expectField("PROC_CODEHASH", bytes32(uint256(7)), ok.procCodehash, g, sid);
        m = ok;
        m.beacon = address(0xBB);
        _expectField("BEACON", bytes32(uint256(uint160(address(0xBB)))), bytes32(uint256(uint160(address(beacon)))), g, sid);
        m = ok;
        m.beaconCodehash = bytes32(uint256(8));
        _expectField("BEACON_CODEHASH", bytes32(uint256(8)), ok.beaconCodehash, g, sid);
        m = ok;
        m.impl = address(0xCC);
        _expectField("IMPL", bytes32(uint256(uint160(address(0xCC)))), bytes32(uint256(uint160(address(impl)))), g, sid);
        m = ok;
        m.implCodehash = bytes32(uint256(9));
        _expectField("IMPL_CODEHASH", bytes32(uint256(9)), ok.implCodehash, g, sid);
        m = ok;
        m.settleReserve = 1;
        _expectField("SETTLE_RESERVE", bytes32(uint256(1)), bytes32(uint256(700_000)), g, sid);
        m = ok;
        m.chipId = 8;
        _expectField("CHIP_ID", bytes32(uint256(8)), bytes32(CHIP), g, sid);
        m = ok;
        m.nIn = 187;
        _expectField("CHIP_NIN", bytes32(uint256(187)), bytes32(uint256(186)), g, sid);
        m = ok;
        m.gates = 4148;
        _expectField("CHIP_GATES", bytes32(uint256(4148)), bytes32(uint256(4149)), g, sid);
        m = ok;
        m.netlistKeccak = bytes32(uint256(5));
        _expectField("NETLIST_HASH", bytes32(uint256(5)), keccak256(NL), g, sid);
        m = ok;
        h.postDeploy(g, sid, m); // and the untouched manifest still passes
    }
}

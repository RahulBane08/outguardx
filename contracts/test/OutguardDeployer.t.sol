// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";
import {OutguardKernel} from "../src/OutguardKernel.sol";
import {OutguardEngine} from "../src/OutguardEngine.sol";
import {OutguardBrains} from "../src/OutguardBrains.sol";
import {OutguardBribes} from "../src/OutguardBribes.sol";
import {OutguardDeployer} from "../src/OutguardDeployer.sol";
import {OutguardBindings} from "../src/OutguardBindings.sol";
import {OutguardLens} from "../src/OutguardLens.sol";
import {EncoderM3L} from "../src/EncoderM3L.sol";
import {IOutguardEngine} from "../src/IOutguardEngine.sol";
import {IRescueRun, RESCUE_PENDING} from "../src/IOutguardRescue.sol";
import {MockBeacon} from "./mocks/MockBeacon.sol";
import {MultiCPU} from "./mocks/ChipMocks.sol";
import {ridOf, turnOf, prevRun, usedOf} from "./RunIdOf.sol";

contract BindingsHarness is OutguardBindings {
    function check(address k, address e, address b, address r, address predicted, address owner_) external view {
        _checkBindings(k, e, b, r, predicted, owner_);
    }
}

/// The one-transaction deployer and the Lens, on mocks of the TapeOut processor (the real one is in the fork suite).
contract OutguardDeployerTest is Test {
    uint8 constant ANS0 = 0 | (2 << 2) | (1 << 4);
    uint8 constant ANS1 = 2 | (3 << 2) | (2 << 4);
    uint8 constant ANS2 = 3 | (0 << 2) | (3 << 4);
    address constant IMPL = 0x977f217887E085D298Cb3819cDAD5A0ee35F29B2;
    bytes32 constant SALT = keccak256("salt");
    uint256 constant BASE = 1e14;

    MultiCPU cpu;
    MockBeacon beacon;
    EncoderM3L enc;
    OutguardDeployer.Impls impls;
    address finalOwner = address(0xF1A1);
    address treasury = address(0x7EA5);
    address player = address(0xBEEF);

    function setUp() public {
        vm.roll(1000);
        vm.etch(IMPL, hex"6000");
        beacon = new MockBeacon(IMPL);
        cpu = new MultiCPU();
        cpu.add(11, ANS0, 186, 4149);
        cpu.add(12, ANS1, 186, 4150);
        cpu.add(13, ANS2, 186, 4151);
        cpu.add(14, ANS0, 186, 4152);
        cpu.add(15, ANS1, 186, 4153);
        cpu.add(16, ANS2, 186, 4154);
        enc = new EncoderM3L();
        impls = OutguardDeployer.Impls(
            address(new OutguardKernel()),
            address(new OutguardEngine()),
            address(new OutguardBrains(address(cpu), address(beacon), 700_000)),
            address(new OutguardBribes())
        );
    }

    function _nl(uint256 id) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked("mock-netlist", id));
    }

    function _set(uint256 a, uint256 b, uint256 c) internal view returns (OutguardDeployer.GuardSet memory s) {
        s.chipIds = [a, b, c];
        s.encoders = [address(enc), address(enc), address(enc)];
        s.evalGas = [uint256(10_500_000), 10_500_000, 10_500_000];
        s.netlistHashes = [_nl(a), _nl(b), _nl(c)];
    }

    function _sets2() internal view returns (OutguardDeployer.GuardSet[] memory s) {
        s = new OutguardDeployer.GuardSet[](2);
        s[0] = _set(11, 12, 13);
        s[1] = _set(14, 15, 16);
    }

    function _deploy() internal returns (OutguardDeployer d) {
        d = new OutguardDeployer(impls, finalOwner, treasury, BASE, _sets2());
    }

    /// the launch order: the final owner accepts all four nominations, then opens the Kernel
    function _acceptAll(OutguardDeployer d) internal {
        address[4] memory all = [d.kernel(), d.engine(), d.brains(), d.bribes()];
        for (uint256 i; i < 4; i++) {
            vm.prank(finalOwner);
            Ownable2Step(all[i]).acceptOwnership();
            assertEq(Ownable(all[i]).owner(), finalOwner, "accepted");
        }
    }

    function _deployOpen() internal returns (OutguardDeployer d) {
        d = _deploy();
        _acceptAll(d);
        OutguardKernel k = OutguardKernel(d.kernel()); // read BEFORE the prank (a prank covers only the next call)
        vm.prank(finalOwner);
        k.setOpen(true);
    }

    // ------------------------------------------------------------------ the happy path

    function test_oneTx_buildsAndWiresEverything() public {
        uint256 g0 = gasleft();
        OutguardDeployer d = _deploy();
        console2.log("deploy gas (Deployer constructor incl. 4 proxies, 2 sets)", g0 - gasleft());
        OutguardKernel k = OutguardKernel(d.kernel());
        OutguardEngine e = OutguardEngine(d.engine());
        OutguardBrains b = OutguardBrains(d.brains());
        OutguardBribes r = OutguardBribes(d.bribes());
        // the Deployer itself holds no code besides the getters and no state to attack
        // bindings
        assertEq(k.engine(), address(e));
        assertEq(e.kernel(), address(k));
        assertEq(b.kernel(), address(k));
        assertEq(b.engine(), address(e));
        assertEq(k.brains(), address(b));
        assertEq(r.kernel(), address(k));
        assertEq(k.rescueModule(), address(r));
        assertEq(r.treasury(), treasury);
        assertEq(r.basePrice(), BASE);
        // sets + editions: ids 1, 2 open; edition 0 (house) open; edition i is a chips edition on set i, rescue on
        assertEq(b.setCount(), 3);
        assertTrue(b.isSetOpen(1) && b.isSetOpen(2));
        assertEq(k.editionCount(), 3);
        for (uint16 i = 1; i <= 2; i++) {
            OutguardKernel.Edition memory ed = k.getEdition(i);
            assertTrue(ed.open, "edition open");
            assertEq(ed.brainsSetId, i);
            assertEq(ed.rescuePolicy, 1);
        }
        assertTrue(k.getEdition(0).open);
        assertEq(k.getEdition(0).brainsSetId, 0);
        // ownership: nominated, not yet handed over; the Deployer is still the owner of all four
        address[4] memory all = [address(k), address(e), address(b), address(r)];
        for (uint256 i; i < 4; i++) {
            assertEq(Ownable(all[i]).owner(), address(d), "deployer owns until acceptance");
            (bool ok, bytes memory ret) = all[i].staticcall(abi.encodeWithSignature("pendingOwner()"));
            assertTrue(ok);
            assertEq(abi.decode(ret, (address)), finalOwner, "nominated");
            vm.prank(finalOwner);
            (ok,) = all[i].call(abi.encodeWithSignature("acceptOwnership()"));
            assertTrue(ok, "accept");
            assertEq(Ownable(all[i]).owner(), finalOwner);
        }
        // the Kernel is still CLOSED after the acceptance: opening is the owner's own, last step
        assertFalse(k.isOpen(), "closed until the owner opens it");
        vm.prank(finalOwner);
        k.setOpen(true);
        assertTrue(k.isOpen());
        // and the game works on every edition
        _playOneTurn(k, b, 1);
        _playOneTurn(k, b, 2);
    }

    // ------------------------------------------------------------------ S6e A3: rules-v3 chips editions (Easy / Medium / Hard)

    /// the Deployer registers the chips editions as rules v3 (they also serve Easy); edition 0 stays the legacy v1 house game
    function test_A3_chipsEditionsRemoveAmbush_houseStaysLegacy() public {
        OutguardDeployer d = _deploy();
        OutguardKernel k = OutguardKernel(d.kernel());
        assertEq(k.editionCount(), 3, "no extra edition: edition id == set id still holds");
        for (uint16 i = 1; i <= 2; i++) {
            OutguardKernel.Edition memory ed = k.getEdition(i);
            assertEq(ed.rulesVersion, k.RULES_VERSION_NO_AMBUSH(), "rules v3");
            assertEq(ed.modeConfigHash, k.MODE_NO_AMBUSH_HASH(), "play hash");
            assertEq(ed.mode, k.MODE_PLAY(), "mode id 1");
            assertEq(ed.brainsSetId, i, "edition id == set id");
            assertTrue(ed.open && ed.rescuePolicy == 1);
        }
        OutguardKernel.Edition memory h = k.getEdition(0);
        assertEq(h.rulesVersion, k.RULES_VERSION(), "house edition 0 stays legacy v1");
        assertEq(h.modeConfigHash, k.MODE_EASY_HASH());
        assertEq(h.mode, 0);
    }

    /// deploy -> accept -> open -> Medium and Hard (and Easy, both overloads) on a deployed v3 chips edition, one full turn each;
    /// the v1 house edition plays Easy only (named PlayModeNotInEdition for Medium / Hard)
    function test_A3_endToEnd_deployToMediumAndHard() public {
        OutguardDeployer d = _deployOpen();
        OutguardKernel k = OutguardKernel(d.kernel());
        OutguardBrains b = OutguardBrains(d.brains());
        OutguardEngine e = OutguardEngine(d.engine());
        uint160 who = 0xD000;
        for (uint16 ed = 1; ed <= 2; ed++) {
            for (uint8 pm; pm < 3; pm++) {
                address p = address(who++);
                vm.prank(p);
                k.startRun(address(0), 0, ed, pm, prevRun(address(k)));
                assertEq(e.playMode(p), pm, "run plays the requested mode");
                assertEq(e.snapshot(p).mode, 1, "chips edition: execution mode 1");
                _turnOn(k, b, p, ed);
            }
            // the 3-arg overload is Easy on the same v2 edition
            address q = address(who++);
            vm.prank(q);
            k.startRun(address(0), 0, ed, prevRun(address(k)));
            assertEq(e.playMode(q), 0, "3-arg startRun = Easy");
            _turnOn(k, b, q, ed);
        }
        // v1 house edition 0: Easy only
        address h = address(who++);
        for (uint8 pm = 1; pm < 3; pm++) {
            vm.prank(h);
            vm.expectRevert(abi.encodeWithSelector(OutguardKernel.PlayModeNotInEdition.selector, uint16(0), pm));
            k.startRun(address(0), 0, 0, pm, prevRun(address(k)));
        }
        vm.prank(h);
        k.startRun(address(0), 0, 0, prevRun(address(k)));
        assertEq(e.playMode(h), 0, "the legacy house edition still plays Easy");
    }

    function _turnOn(OutguardKernel k, OutguardBrains b, address p, uint16 ed) internal {
        IRescueRun.Run memory run = k.getRun(p);
        vm.prank(p);
        k.commit(p, keccak256(abi.encode(p, run.runId, run.turn, uint8(0), SALT, block.chainid, address(k), ed)), ridOf(address(k), p), turnOf(address(k), p));
        for (uint8 g; g < 3; g++) {
            vm.prank(p);
            b.think(p, g, ridOf(address(k), p), turnOf(address(k), p));
        }
        vm.roll(vm.getBlockNumber() + 2);
        vm.prank(p);
        k.reveal(p, 0, SALT);
        assertEq(k.getRun(p).turn, 1, "one turn played");
    }

    /// H2: the Deployer leaves the Kernel CLOSED. Nothing is playable until the final owner has accepted ownership of
    /// all four modules and opened the game (sets / editions are registered and open all along)
    function test_launch_closedUntilOwnerAcceptsAndOpens() public {
        OutguardDeployer d = _deploy();
        OutguardKernel k = OutguardKernel(d.kernel());
        assertFalse(k.isOpen(), "closed at deploy");
        assertEq(k.closedAt(), block.number, "the close is recorded");
        assertTrue(k.getEdition(1).open && k.getEdition(2).open && k.getEdition(0).open, "editions registered and open");
        assertTrue(OutguardBrains(d.brains()).isSetOpen(1), "set registered and open");
        // no run can start, on any edition, and no commit can be made
        for (uint16 ed; ed <= 2; ed++) {
            vm.prank(player);
            vm.expectRevert(OutguardKernel.GameClosed.selector);
            k.startRun(address(0), 0, ed, prevRun(address(k)));
        }
        vm.prank(player);
        vm.expectRevert(OutguardKernel.GameClosed.selector);
        k.commit(player, bytes32(uint256(1)), ridOf(address(k), player), turnOf(address(k), player));
        // nominated is not accepted: the final owner cannot open yet (the Deployer still owns the Kernel)
        vm.prank(finalOwner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, finalOwner));
        k.setOpen(true);
        // accepting all four still does not open it
        _acceptAll(d);
        assertFalse(k.isOpen(), "accepting does not open");
        vm.prank(player);
        vm.expectRevert(OutguardKernel.GameClosed.selector);
        k.startRun(address(0), 0, 1, prevRun(address(k)));
        // a stranger cannot open it, the owner can
        vm.prank(player);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, player));
        k.setOpen(true);
        vm.prank(finalOwner);
        k.setOpen(true);
        assertTrue(k.isOpen());
        assertEq(k.closedAt(), 0, "reopening clears the drain clock");
        _playOneTurn(k, OutguardBrains(d.brains()), 1);
    }

    function _playOneTurn(OutguardKernel k, OutguardBrains b, uint16 ed) internal {
        address p = address(uint160(0xC000 + ed));
        vm.prank(p);
        k.startRun(address(0), 0, ed, prevRun(address(k)));
        IRescueRun.Run memory run = k.getRun(p);
        vm.prank(p);
        k.commit(p, keccak256(abi.encode(p, run.runId, run.turn, uint8(0), SALT, block.chainid, address(k), ed)), ridOf(address(k), p), turnOf(address(k), p));
        for (uint8 g; g < 3; g++) {
            vm.prank(p);
            b.think(p, g, ridOf(address(k), p), turnOf(address(k), p));
        }
        vm.roll(vm.getBlockNumber() + 2);
        vm.prank(p);
        k.reveal(p, 0, SALT);
        assertEq(k.getRun(p).turn, 1, "one turn played");
    }

    function test_implementationsAreTheOnesPassed_andProxiesAreNotImplementations() public {
        OutguardDeployer d = _deploy();
        bytes32 implSlot = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
        assertEq(address(uint160(uint256(vm.load(d.kernel(), implSlot)))), impls.kernel);
        assertEq(address(uint160(uint256(vm.load(d.engine(), implSlot)))), impls.engine);
        assertEq(address(uint160(uint256(vm.load(d.brains(), implSlot)))), impls.brains);
        assertEq(address(uint160(uint256(vm.load(d.bribes(), implSlot)))), impls.bribes);
    }

    function test_deterministicAddresses_nonceOrder() public {
        address expected = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        OutguardDeployer d = _deploy();
        assertEq(address(d), expected);
        assertEq(d.kernel(), vm.computeCreateAddress(address(d), 1));
        assertEq(d.engine(), vm.computeCreateAddress(address(d), 2));
        assertEq(d.brains(), vm.computeCreateAddress(address(d), 3));
        assertEq(d.bribes(), vm.computeCreateAddress(address(d), 4));
    }

    // ------------------------------------------------------------------ argument checks

    function test_zeroFinalOwnerReverts() public {
        vm.expectRevert(OutguardDeployer.ZeroAddress.selector);
        new OutguardDeployer(impls, address(0), treasury, BASE, _sets2());
    }

    function test_noSetsReverts() public {
        OutguardDeployer.GuardSet[] memory none = new OutguardDeployer.GuardSet[](0);
        vm.expectRevert(OutguardDeployer.NoSets.selector);
        new OutguardDeployer(impls, finalOwner, treasury, BASE, none);
    }

    function test_implWithoutCodeReverts_eachOne() public {
        address dead = address(0xDEAD0);
        OutguardDeployer.Impls memory bad = impls;
        bad.kernel = dead;
        vm.expectRevert(abi.encodeWithSelector(OutguardDeployer.NoCode.selector, dead));
        new OutguardDeployer(bad, finalOwner, treasury, BASE, _sets2());
        bad = impls;
        bad.engine = dead;
        vm.expectRevert(abi.encodeWithSelector(OutguardDeployer.NoCode.selector, dead));
        new OutguardDeployer(bad, finalOwner, treasury, BASE, _sets2());
        bad = impls;
        bad.brains = dead;
        vm.expectRevert(abi.encodeWithSelector(OutguardDeployer.NoCode.selector, dead));
        new OutguardDeployer(bad, finalOwner, treasury, BASE, _sets2());
        bad = impls;
        bad.bribes = dead;
        vm.expectRevert(abi.encodeWithSelector(OutguardDeployer.NoCode.selector, dead));
        new OutguardDeployer(bad, finalOwner, treasury, BASE, _sets2());
    }

    /// a wrong initialize argument inside a proxy constructor reverts the whole deployment (atomic)
    function test_badBribesPriceRevertsWholeDeployment() public {
        address would = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.expectRevert(OutguardBribes.BadPrice.selector);
        new OutguardDeployer(impls, finalOwner, treasury, 0, _sets2());
        assertEq(would.code.length, 0, "nothing was created");
        assertEq(vm.computeCreateAddress(would, 1).code.length, 0, "no proxy survived");
    }

    function test_badSetRevertsWholeDeployment() public {
        OutguardDeployer.GuardSet[] memory s = _sets2();
        s[1].netlistHashes[2] = bytes32(uint256(1));
        vm.expectRevert(); // OutguardBrains.NetlistMismatch (guard 2) bubbles out of the constructor
        new OutguardDeployer(impls, finalOwner, treasury, BASE, s);
    }

    // ------------------------------------------------------------------ BindingMismatch, forced by mocking one read

    /// the read-back is the Deployer's own code (OutguardBindings); here it runs against a LIVE stack with one read mocked
    function _expectMismatch(OutguardDeployer d, uint8 which, address target, bytes memory callData, bytes memory answer)
        internal
    {
        BindingsHarness h = new BindingsHarness();
        h.check(d.kernel(), d.engine(), d.brains(), d.bribes(), d.engine(), address(d)); // clean stack passes
        (address k, address e, address b, address r) = (d.kernel(), d.engine(), d.brains(), d.bribes());
        vm.mockCall(target, callData, answer);
        vm.expectRevert(abi.encodeWithSelector(OutguardBindings.BindingMismatch.selector, which));
        h.check(k, e, b, r, e, address(d));
        vm.clearMockedCalls();
    }

    function test_bindingMismatch_predictedEngineIsWrong() public {
        OutguardDeployer d = _deploy();
        BindingsHarness h = new BindingsHarness();
        (address k, address e, address b, address r) = (d.kernel(), d.engine(), d.brains(), d.bribes());
        vm.expectRevert(abi.encodeWithSelector(OutguardBindings.BindingMismatch.selector, uint8(0)));
        h.check(k, e, b, r, address(0xBAD), address(d));
    }

    function test_bindingMismatch_kernelEngine_kernelSide() public {
        OutguardDeployer d = _deploy();
        _expectMismatch(d, 1, d.kernel(), abi.encodeCall(OutguardKernel.engine, ()), abi.encode(address(0xBAD)));
    }

    function test_bindingMismatch_kernelEngine_engineSide() public {
        OutguardDeployer d = _deploy();
        _expectMismatch(d, 1, d.engine(), abi.encodeCall(OutguardEngine.kernel, ()), abi.encode(address(0xBAD)));
    }

    function test_bindingMismatch_brains_kernelHoldsOther() public {
        OutguardDeployer d = _deploy();
        _expectMismatch(d, 2, d.kernel(), abi.encodeCall(OutguardKernel.brains, ()), abi.encode(address(0xBAD)));
    }

    function test_bindingMismatch_brains_brainsKernelWrong() public {
        OutguardDeployer d = _deploy();
        _expectMismatch(d, 2, d.brains(), abi.encodeCall(OutguardBrains.kernel, ()), abi.encode(address(0xBAD)));
    }

    function test_bindingMismatch_brains_brainsEngineWrong() public {
        OutguardDeployer d = _deploy();
        _expectMismatch(d, 2, d.brains(), abi.encodeCall(OutguardBrains.engine, ()), abi.encode(address(0xBAD)));
    }

    function test_bindingMismatch_bribes_notTheRescueModule() public {
        OutguardDeployer d = _deploy();
        _expectMismatch(d, 3, d.kernel(), abi.encodeCall(OutguardKernel.rescueModule, ()), abi.encode(address(0xBAD)));
    }

    function test_bindingMismatch_bribes_wrongKernel() public {
        OutguardDeployer d = _deploy();
        _expectMismatch(d, 3, d.bribes(), abi.encodeCall(OutguardBribes.kernel, ()), abi.encode(address(0xBAD)));
    }

    function test_bindingMismatch_ownerNotTheDeployer_eachModule() public {
        OutguardDeployer d = _deploy();
        BindingsHarness h = new BindingsHarness();
        (address k, address e, address b, address r) = (d.kernel(), d.engine(), d.brains(), d.bribes());
        address[4] memory all = [k, e, b, r];
        for (uint256 i; i < 4; i++) {
            // the module's owner is now the final owner (after acceptance), not the deployer: the check wants the deployer
            vm.mockCall(all[i], abi.encodeWithSignature("owner()"), abi.encode(address(0xBAD)));
            vm.expectRevert(abi.encodeWithSelector(OutguardBindings.BindingMismatch.selector, uint8(4)));
            h.check(k, e, b, r, e, address(d));
            vm.clearMockedCalls();
        }
    }

    // ------------------------------------------------------------------ Lens

    function test_lens_zeroKernelReverts() public {
        vm.expectRevert(OutguardLens.ZeroAddress.selector);
        new OutguardLens(address(0), address(0));
    }

    function test_lens_fullView() public {
        OutguardDeployer d = _deploy();
        OutguardKernel k = OutguardKernel(d.kernel());
        OutguardBrains b = OutguardBrains(d.brains());
        OutguardLens lens = new OutguardLens(d.kernel(), d.bribes());

        // freshly deployed: the Kernel is closed (nothing playable until the owner accepted and opened)
        assertFalse(lens.playerView(player).gameOpen, "closed at deploy");
        _acceptAll(d);
        vm.prank(finalOwner);
        k.setOpen(true);

        // never begun: zeros, but the game flags and the price are there
        OutguardLens.PlayerView memory v = lens.playerView(player);
        assertEq(v.run.runId, 0);
        assertEq(v.snap.runId, 0);
        assertEq(v.legalMoves, 0);
        assertEq(v.readyMask, 0);
        assertEq(v.pendingUntil, 0);
        assertEq(v.rescuePrice, BASE);
        assertEq(v.rescueRunId, 0, "never begun: quote for run 0");
        assertTrue(v.gameOpen);
        assertFalse(v.drained);
        assertEq(v.editionId, 0);
        assertEq(v.setOpen, false);

        // a chips run on edition 2 with a key: everything lines up with the contracts it reads
        vm.prank(player);
        k.startRun(address(0x5E55), 123_456, 2, prevRun(address(k)));
        IRescueRun.Run memory run = k.getRun(player);
        vm.prank(player);
        k.commit(player, keccak256(abi.encode(player, run.runId, run.turn, uint8(0), SALT, block.chainid, address(k), uint16(2))), ridOf(address(k), player), turnOf(address(k), player));
        vm.prank(player);
        b.think(player, 1, ridOf(address(k), player), turnOf(address(k), player));
        v = lens.playerView(player);
        assertEq(v.run.runId, 1);
        assertEq(v.run.brainsSet, 2);
        assertTrue(v.run.committed);
        assertEq(v.snap.runId, 1);
        assertEq(v.snap.editionId, 2);
        assertEq(v.legalMoves, k.legalMoves(player));
        assertEq(v.sessionKey, address(0x5E55));
        assertEq(v.keyExpiry, 123_456);
        assertEq(v.keyRunId, 1);
        (bytes32 h,) = k.getCommit(player);
        assertEq(v.commitHash, h);
        assertTrue(v.commitHash != bytes32(0));
        assertEq(v.readyMask, 2, "guard 1 thought");
        (uint8 mask, IOutguardEngine.Forecasts memory f) = b.forecasts(player);
        assertEq(mask, 2);
        assertEq(v.forecasts.top[1], f.top[1]);
        assertEq(v.forecasts.second[1], f.second[1]);
        assertEq(v.forecasts.conf[1], f.conf[1]);
        assertEq(v.forecasts.top[1], ANS1 & 3);
        assertEq(v.rescueRunId, 1, "the quote belongs to the player's current run");
        assertEq(v.editionId, 2);
        assertEq(v.edition.brainsSetId, 2);
        assertTrue(v.edition.open);
        assertTrue(v.setOpen);
        assertEq(v.chipIds[0], 14);
        assertEq(v.chipIds[1], 15);
        assertEq(v.chipIds[2], 16);
        for (uint8 g; g < 3; g++) {
            assertEq(v.thinkGasFloor[g], b.gasFloor(2, g));
            assertGt(v.thinkGasFloor[g], 10_500_000);
        }
        assertEq(v.rescuePrice, BASE);
        assertEq(v.snap.mode, 1);
    }

    function test_lens_houseRunHasNoSetInfo_andNoBribesMeansPriceZero() public {
        OutguardDeployer d = _deployOpen();
        OutguardKernel k = OutguardKernel(d.kernel());
        OutguardLens lens = new OutguardLens(d.kernel(), address(0));
        vm.prank(player);
        k.startRun(address(0), 0, 0, prevRun(address(k)));
        OutguardLens.PlayerView memory v = lens.playerView(player);
        assertEq(v.editionId, 0);
        assertEq(v.snap.mode, 0);
        assertEq(v.setOpen, false);
        assertEq(v.chipIds[0], 0);
        assertEq(v.thinkGasFloor[2], 0);
        assertEq(v.rescuePrice, 0);
        assertEq(v.readyMask, 0);
    }

    function test_lens_editionsPaging() public {
        OutguardDeployer d = _deployOpen(); // 3 editions: 0 house, 1, 2
        OutguardLens lens = new OutguardLens(d.kernel(), d.bribes());
        assertEq(lens.editions(0, 10).length, 3);
        assertEq(lens.editions(0, 2).length, 2);
        assertEq(lens.editions(1, 9).length, 2);
        assertEq(lens.editions(1, 9)[1].brainsSetId, 2);
        assertEq(lens.editions(3, 5).length, 0);
        assertEq(lens.editions(9, 5).length, 0);
        assertEq(lens.editions(2, 1).length, 1);
        assertEq(lens.editions(2, 0).length, 0);
    }

    function test_lens_pendingOfferShowsDeadlineAndDoubledPrice() public {
        OutguardDeployer d = _deployOpen();
        OutguardKernel k = OutguardKernel(d.kernel());
        OutguardBribes r = OutguardBribes(d.bribes());
        OutguardLens lens = new OutguardLens(d.kernel(), d.bribes());
        // mock a PENDING run with one bribe already paid: the Lens must report what the contracts say
        IRescueRun.Run memory run;
        run.status = RESCUE_PENDING;
        run.runId = 7;
        vm.mockCall(address(k), abi.encodeWithSelector(IRescueRun.getRun.selector, player), abi.encode(run));
        vm.mockCall(address(k), abi.encodeWithSignature("pendingUntil(address)", player), abi.encode(uint40(4242)));
        vm.deal(player, 1 ether);
        vm.mockCall(address(k), abi.encodeWithSignature("acceptRescue(address)", player), "");
        vm.prank(player);
        r.pay{value: BASE}(player, 7, usedOf(address(r), player, 7));
        OutguardLens.PlayerView memory v = lens.playerView(player);
        assertEq(v.run.status, RESCUE_PENDING);
        assertEq(v.pendingUntil, 4242);
        assertEq(v.rescueRunId, 7, "pay(player, rescueRunId)");
        assertEq(v.rescuePrice, 2 * BASE);
    }
}

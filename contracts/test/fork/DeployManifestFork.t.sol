// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {OutguardKernel} from "../../src/OutguardKernel.sol";
import {OutguardEngine} from "../../src/OutguardEngine.sol";
import {OutguardBrains} from "../../src/OutguardBrains.sol";
import {OutguardBribes} from "../../src/OutguardBribes.sol";
import {OutguardDeployer} from "../../src/OutguardDeployer.sol";
import {EncoderM3L} from "../../src/EncoderM3L.sol";
import {Manifest, ManifestCheck as MC} from "../../script/ManifestCheck.sol";
import {ManifestHarness} from "../mocks/ManifestHarness.sol";
import {ridOf, turnOf, prevRun} from "../RunIdOf.sol";

interface IProcTap {
    function tapeout(bytes calldata nl, uint32 nIn, uint32 nOut) external payable returns (uint256 id);
    function TAPEOUT_FEE() external view returns (uint256);
    function transistorsContract() external view returns (address);
}

interface ITransTap {
    function BEM() external view returns (address);
    function mint(uint256, uint256) external;
}

interface IErcTap {
    function approve(address, uint256) external returns (bool);
}

/// deploy/manifest.json against the real X Layer contracts, with the M3-L chip taped out on the fork only.
contract DeployManifestForkTest is Test {
    using stdJson for string;

    function onERC1155Received(address, address, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC1155Received.selector;
    }

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC721Received.selector;
    }

    function _tapeoutOnFork(Manifest memory m) internal returns (uint256 id) {
        string memory c = vm.readFile("test/vectors/chip_M3-L_guard.json");
        IProcTap p = IProcTap(m.proc);
        ITransTap t = ITransTap(p.transistorsContract());
        vm.deal(address(this), 1 ether);
        deal(t.BEM(), address(this), 1e9);
        IErcTap(t.BEM()).approve(address(t), type(uint256).max);
        t.mint(0, c.readUint(".gates"));
        id = p.tapeout{value: p.TAPEOUT_FEE()}(c.readBytes(".netlist"), 186, 6);
    }

    function test_manifestCheckDeployPostDeployAndOneTurn() public {
        vm.createSelectFork("xlayer", 76_447_400);
        Manifest memory m = MC.load("deploy/manifest.json");
        m.chipId = _tapeoutOnFork(m);

        // the real contracts pass every check (run through the harness: same code path as the script)
        ManifestHarness h = new ManifestHarness();
        h.check(m);

        // the whole game through the one-tx deployer, one stand-in set on the manifest's chip
        EncoderM3L e = new EncoderM3L();
        OutguardDeployer.Impls memory im = OutguardDeployer.Impls(
            address(new OutguardKernel()),
            address(new OutguardEngine()),
            address(new OutguardBrains(m.proc, m.beacon, m.settleReserve)),
            address(new OutguardBribes())
        );
        OutguardDeployer.GuardSet[] memory sets = new OutguardDeployer.GuardSet[](1);
        sets[0].chipIds = [m.chipId, m.chipId, m.chipId];
        sets[0].encoders = [address(e), address(e), address(e)];
        sets[0].evalGas = [m.evalGas, m.evalGas, m.evalGas];
        sets[0].netlistHashes = [m.netlistKeccak, m.netlistKeccak, m.netlistKeccak];
        OutguardDeployer d = new OutguardDeployer(im, address(this), address(0x7EA5), 1e14, sets);
        OutguardKernel g = OutguardKernel(d.kernel());
        OutguardBrains b = OutguardBrains(d.brains());
        h.postDeploy(b, 1, m);
        // the Deployer leaves the Kernel closed: accept all four nominations, then open
        g.acceptOwnership();
        OutguardEngine(d.engine()).acceptOwnership();
        b.acceptOwnership();
        OutguardBribes(d.bribes()).acceptOwnership();
        g.setOpen(true);

        // one full turn on the real chip
        bytes32 salt = keccak256("salt");
        address p = address(0xBEEF);
        vm.prank(p);
        g.startRun(address(0), 0, 1, prevRun(address(g)));
        uint256 cb = vm.getBlockNumber();
        vm.prank(p);
        g.commit(p, keccak256(abi.encode(p, uint32(1), uint8(0), uint8(0), salt, block.chainid, address(g), uint16(1))), ridOf(address(g), p), turnOf(address(g), p));
        for (uint8 i; i < 3; i++) {
            vm.prank(p);
            b.think(p, i, ridOf(address(g), p), turnOf(address(g), p));
        }
        vm.roll(cb + 2);
        vm.setBlockhash(cb + 1, keccak256("bh"));
        vm.prank(p);
        g.reveal(p, 0, salt);
        assertEq(g.getRun(p).turn, 1, "one turn played");
    }

    /// a chip id nobody taped out is refused with the processor's own error
    function test_unknownChipRefused() public {
        vm.createSelectFork("xlayer", 76_447_400);
        Manifest memory m = MC.load("deploy/manifest.json");
        m.chipId = 9999;
        ManifestHarness h = new ManifestHarness();
        vm.expectRevert(bytes("no circuit")); // the real processor's own error for an id nobody taped out
        h.check(m);
    }
}

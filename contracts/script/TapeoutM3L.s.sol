// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

// The deployer runs with --broadcast; then put chipId in manifest.json.
//
// Dry run (no --broadcast, nothing is sent):  forge script script/TapeoutM3L.s.sol --fork-url xlayer
// The wallet must hold enough BEM to mint `gates` transistors and enough OKB for TAPEOUT_FEE. This script holds no
// key and never sends anything by itself: the sender is whatever the deployer passes on the command line.
// The steps (approve BEM, mint transistors, tapeout) are the ones test/fork/OutguardXG2Fork.t.sol runs on the fork.

import {Script, console2} from "forge-std/Script.sol";

interface IProcTap {
    function tapeout(bytes calldata nl, uint32 nIn, uint32 nOut) external payable returns (uint256 id);
    function TAPEOUT_FEE() external view returns (uint256);
    function transistorsContract() external view returns (address);
    function nextId() external view returns (uint256);
}

interface ITransTap {
    function BEM() external view returns (address);
    function mint(uint256, uint256) external;
}

interface IErcTap {
    function approve(address, uint256) external returns (bool);
}

contract TapeoutM3L is Script {
    address constant PROC = 0x0f096F9669b082Df098Db16157Aeb848BD59d504;

    function run() external returns (uint256 id) {
        // "only ever tape out on X Layer" -> reads block.chainid -> revert -> chain 1 => revert ; 196 => ok
        require(block.chainid == 196, "not X Layer");
        string memory c = vm.readFile("test/vectors/chip_M3-L_guard.json");
        bytes memory nl = vm.parseJsonBytes(c, ".netlist");
        uint256 gates = vm.parseJsonUint(c, ".gates");
        IProcTap proc = IProcTap(PROC);
        ITransTap t = ITransTap(proc.transistorsContract());
        uint256 fee = proc.TAPEOUT_FEE();
        console2.log("nextId before", proc.nextId());

        vm.startBroadcast();
        IErcTap(t.BEM()).approve(address(t), type(uint256).max);
        t.mint(0, gates);
        id = proc.tapeout{value: fee}(nl, 186, 6);
        vm.stopBroadcast();

        console2.log("M3-L chipId (put this in deploy/manifest.json)", id);
    }
}

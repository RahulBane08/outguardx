// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

// P3 tape-out of the four real FULL/JOINT netlists on X Layer (chain 196) or a local anvil fork of it. This script holds no
// key and sends nothing by itself: the sender is whatever the deployer passes on the command line, and it never runs
// against mainnet unless someone adds --broadcast AND a real key. Dry run: forge script script/TapeoutP3.s.sol --fork-url xlayer
// For each chip it reads TAPEOUT_FEE() from the chain (never assumed), mints `gates` transistors, tapes out with 219 inputs
// and 6 outputs, then checks circuitInfo == (219, 6, 0, gates) and keccak256(netlist(id)) == test/vectors/p4_chips.json.
// Order of ids printed = chip_C2_G1_s2, chip_C3_G2_s2, chip_C2_G3_s2, chip_C0_J_s3 (FULL = first three, JOINT = the fourth x3).

import {Script, console2} from "forge-std/Script.sol";

interface IProcP3 {
    function tapeout(bytes calldata nl, uint32 nIn, uint32 nOut) external payable returns (uint256 id);
    function TAPEOUT_FEE() external view returns (uint256);
    function transistors() external view returns (address);
    function circuitInfo(uint256) external view returns (uint32, uint32, uint32, uint32);
    function netlist(uint256) external view returns (bytes memory);
}

interface ITransP3 {
    function BEM() external view returns (address);
    function mint(uint256, uint256) external;
}

interface IErcP3 {
    function approve(address, uint256) external returns (bool);
    function allowance(address, address) external view returns (uint256);
    function balanceOf(address) external view returns (uint256);
}

contract TapeoutP3 is Script {
    address constant PROC = 0x0f096F9669b082Df098Db16157Aeb848BD59d504;
    /// BEM (raw units) one mint may pull: measured on the fork (exactly 1,000,000 per chip); the allowance is reset to 0 after
    uint256 constant BEM_CAP = 1_000_000;

    function run() external returns (uint256[4] memory ids) {
        // "only ever tape out on X Layer" -> reads block.chainid -> revert -> chain 1 => revert ; 196 => ok
        require(block.chainid == 196, "not X Layer");
        string[4] memory names = ["chip_C2_G1_s2", "chip_C3_G2_s2", "chip_C2_G3_s2", "chip_C0_J_s3"];
        string memory pc = vm.readFile("test/vectors/p4_chips.json");
        IProcP3 proc = IProcP3(PROC);
        ITransP3 t = ITransP3(proc.transistors());
        IErcP3 bem = IErcP3(t.BEM());
        uint256 fee = proc.TAPEOUT_FEE();
        console2.log("TAPEOUT_FEE (wei, read from chain)", fee);
        console2.log("nextId reference: chip ids are printed below");
        vm.startBroadcast();
        for (uint256 i; i < 4; i++) {
            ids[i] = _one(names[i], pc, proc, t, bem, fee);
        }
        vm.stopBroadcast();
    }

    function _one(string memory name, string memory pc, IProcP3 proc, ITransP3 t, IErcP3 bem, uint256 fee)
        internal
        returns (uint256 id)
    {
        string memory c = vm.readFile(string.concat("test/vectors/", name, ".json"));
        bytes memory nl = vm.parseJsonBytes(c, ".netlist");
        uint256 gates = vm.parseJsonUint(c, ".gates");
        bytes32 want = vm.parseJsonBytes32(pc, string.concat(".chips.", name, ".netlist_keccak256"));
        // "the netlist file must be the one the exporter hashed" -> reads keccak256(nl) vs p4_chips.json -> revert -> other bytes => revert
        require(keccak256(nl) == want, "netlist != p4_chips.json");
        bem.approve(address(t), BEM_CAP);
        t.mint(0, gates);
        bem.approve(address(t), 0);
        id = proc.tapeout{value: fee}(nl, 219, 6);
        (uint32 nIn, uint32 nOut, uint32 third, uint32 g) = proc.circuitInfo(id);
        // "the chain must hold exactly (219 in, 6 out, 0, gates) and the netlist we sent" -> reads circuitInfo, netlist hash
        // -> revert -> gates 4095 vs 4096 => revert ; equal => ok
        require(nIn == 219 && nOut == 6 && third == 0 && g == gates, "circuitInfo");
        require(keccak256(proc.netlist(id)) == want, "on-chain netlist hash");
        console2.log(name, "chipId", id);
    }
}

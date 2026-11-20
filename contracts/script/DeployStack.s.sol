// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

// Local full-stack deploy on an anvil fork of X Layer (chainid 196). Reads deploy/stack-config.json, writes
// deploy/local-stack.json. Run by script/stack.sh (anvil, funded account 0). PK = deployer private key (anvil key 0).
// Chip list comes from the config: chipFiles[i] is a vector json (netlist, gates), chipEncoders[i] is "EncoderM3L"
// (deployed here) or the address of an already deployed encoder; setGuards[s] = chip index per guard slot.
// STAND-IN: until trained sets have a Solidity encoder, the one M3-L chip fills every slot of both sets.

import {Script, console2} from "forge-std/Script.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {OutguardChips} from "../src/OutguardChips.sol";
import {OutguardBribes} from "../src/OutguardBribes.sol";
import {GuardBrains} from "../src/GuardBrains.sol";
import {EncoderM3L} from "../src/EncoderM3L.sol";

interface IProcS {
    function tapeout(bytes calldata nl, uint32 nIn, uint32 nOut) external payable returns (uint256 id);
    function TAPEOUT_FEE() external view returns (uint256);
    function transistors() external view returns (address);
}

interface ITransS {
    function BEM() external view returns (address);
    function mint(uint256, uint256) external;
}

interface IErcS {
    function approve(address, uint256) external returns (bool);
}

contract DeployStack is Script {
    using stdJson for string;

    address constant PROC = 0x0f096F9669b082Df098Db16157Aeb848BD59d504;
    address constant BEACON = 0xf70d1ed4f62CF3780157B0b421b7E2F45bD0991C;

    struct Cfg {
        uint256 evalGas;
        uint256 settleReserve;
        uint256 bribeBase;
        string[] chipLabels;
        string[] chipFiles;
        uint256[] nIn;
        uint256[] nOut;
        string[] chipEncoders;
        string[] setLabels;
    }

    function run() external {
        require(block.chainid == 196, "not an X Layer fork");
        uint256 pk = vm.envUint("PK");
        address deployer = vm.addr(pk);
        string memory c = vm.readFile("deploy/stack-config.json");
        Cfg memory g;
        g.evalGas = c.readUint(".evalGas");
        g.settleReserve = c.readUint(".settleReserve");
        g.bribeBase = c.readUint(".bribeBase");
        g.chipLabels = c.readStringArray(".chipLabels");
        g.chipFiles = c.readStringArray(".chipFiles");
        g.nIn = c.readUintArray(".chipNIn");
        g.nOut = c.readUintArray(".chipNOut");
        g.chipEncoders = c.readStringArray(".chipEncoders");
        g.setLabels = c.readStringArray(".setLabels");
        uint256 nChips = g.chipFiles.length;
        require(nChips > 0 && g.nIn.length == nChips && g.nOut.length == nChips && g.chipEncoders.length == nChips, "chip arrays");
        require(g.setLabels.length > 0, "no sets");

        IProcS proc = IProcS(PROC);
        ITransS t = ITransS(proc.transistors());
        uint256 fee = proc.TAPEOUT_FEE();

        uint256[] memory chipIds = new uint256[](nChips);
        address[] memory encs = new address[](nChips);

        vm.startBroadcast(pk);
        IErcS(t.BEM()).approve(address(t), type(uint256).max);
        for (uint256 i; i < nChips; i++) {
            string memory v = vm.readFile(g.chipFiles[i]);
            t.mint(0, v.readUint(".gates"));
            chipIds[i] = proc.tapeout{value: fee}(v.readBytes(".netlist"), uint32(g.nIn[i]), uint32(g.nOut[i]));
            encs[i] = _encoder(g.chipEncoders[i]);
            console2.log("chip", g.chipLabels[i], chipIds[i]);
        }

        OutguardChips chips;
        address[] memory brainsAddr = new address[](g.setLabels.length);
        for (uint256 s; s < g.setLabels.length; s++) {
            uint256[] memory gd = c.readUintArray(string.concat(".setGuards[", vm.toString(s), "]"));
            require(gd.length == 3, "3 guards per set");
            GuardBrains b = new GuardBrains(
                PROC,
                BEACON,
                [chipIds[gd[0]], chipIds[gd[1]], chipIds[gd[2]]],
                [encs[gd[0]], encs[gd[1]], encs[gd[2]]],
                [g.evalGas, g.evalGas, g.evalGas],
                g.settleReserve
            );
            brainsAddr[s] = address(b);
            if (s == 0) {
                chips = new OutguardChips(address(b)); // set 0 open from the constructor
            } else {
                uint16 id = chips.addSet(address(b));
                chips.setOpen(id, true);
            }
            console2.log("set", s, g.setLabels[s], address(b));
        }
        OutguardBribes bribes = new OutguardBribes(address(chips), deployer, g.bribeBase);
        chips.setRescueModule(address(bribes));
        vm.stopBroadcast();

        string memory k = "stack";
        vm.serializeAddress(k, "deployer", deployer);
        vm.serializeAddress(k, "outguardChips", address(chips));
        vm.serializeAddress(k, "outguardBribes", address(bribes));
        vm.serializeAddress(k, "brains", brainsAddr);
        vm.serializeAddress(k, "encoders", encs);
        vm.serializeUint(k, "chipIds", chipIds);
        vm.serializeString(k, "chipLabels", g.chipLabels);
        vm.serializeString(k, "setLabels", g.setLabels);
        vm.serializeString(k, "note", "STAND-IN: M3-L chip in all slots of all sets, not trained FULL/JOINT");
        vm.serializeUint(k, "bribeBase", g.bribeBase);
        string memory out = vm.serializeUint(k, "block", block.number);
        vm.writeJson(out, "deploy/local-stack.json");
        console2.log("OutguardChips", address(chips));
        console2.log("OutguardBribes", address(bribes));
    }

    function _encoder(string memory s) internal returns (address) {
        if (keccak256(bytes(s)) == keccak256("EncoderM3L")) return address(new EncoderM3L());
        return vm.parseAddress(s);
    }
}

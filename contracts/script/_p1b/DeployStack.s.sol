// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

// Full-stack deploy (X Layer chainid 196, mainnet or an anvil fork of it). Reads deploy/stack-config.json.
// Two steps, both safe to reuse on mainnet; every local cheat (setBalance, BEM storage writes, relaxed gas) lives in stack.sh only.
//   run():    deploy, close set 0 (the OutguardChips constructor opens it; open for ~1 block on a real chain), add the other sets CLOSED, wire the rescue module, read the wiring back, THEN open the sets, bounded BEM
//             approval (reset to 0), hand ownership to OWNER; writes deploy/stack-pending.json.
//   verify(): (plain `forge script --sig 'verify()'`, no broadcast) re-reads the CHAIN state against the pending file and
//             only then writes deploy/local-stack.json.
// Env: PK deployer key. OWNER, TREASURY addresses (default = deployer ONLY when FORK=1 or chainid 31337).
//      FORK=1 = this is a local fork. Otherwise (mainnet): CONFIRM_MAINNET=1 AND PK must not be an anvil default key.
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
    function allowance(address, address) external view returns (uint256);
    function balanceOf(address) external view returns (uint256);
}

interface IChipsS {
    function owner() external view returns (address);
    function rescueModule() external view returns (address);
    function setCount() external view returns (uint256);
    function getSet(uint16) external view returns (address, bool, bytes32, bytes32[3] memory);
    function addSet(address) external returns (uint16);
    function setOpen(uint16, bool) external;
    function setRescueModule(address) external;
    function transferOwnership(address) external;
}

interface IBribesS {
    function owner() external view returns (address);
    function treasury() external view returns (address);
    function game() external view returns (address);
    function basePrice() external view returns (uint256);
    function transferOwnership(address) external;
}

interface IBrainsS {
    function chipId(uint8) external view returns (uint256);
    function encoder(uint8) external view returns (address);
}

contract DeployStack is Script {
    using stdJson for string;

    address constant PROC = 0x0f096F9669b082Df098Db16157Aeb848BD59d504;
    address constant BEACON = 0xf70d1ed4f62CF3780157B0b421b7E2F45bD0991C;
    string constant PENDING = "deploy/stack-pending.json";
    string constant FINAL = "deploy/local-stack.json";

    struct Cfg {
        uint256 evalGas;
        uint256 settleReserve;
        uint256 bribeBase;
        string[] chipLabels;
        string[] chipFiles;
        uint256[] nIn;
        uint256[] nOut;
        uint256[] bemApprove;
        string[] chipEncoders;
        string[] setLabels;
    }

    struct Ctx {
        address deployer;
        address owner;
        address treasury;
        IChipsS chips;
        IBribesS bribes;
        address[] brains;
        address[] encs;
        uint256[] chipIds;
        uint256[][] guards; // per set: chip index per guard slot
    }

    /// guard rails: who may run this and as whom. Returns (deployer, owner, treasury).
    function _actors(uint256 pk) internal view returns (address deployer, address owner_, address treasury_) {
        require(block.chainid == 196, "not X Layer (196)");
        deployer = vm.addr(pk);
        bool local = vm.envOr("FORK", uint256(0)) == 1 || block.chainid == 31337;
        if (!local) {
            require(vm.envOr("CONFIRM_MAINNET", uint256(0)) == 1, "mainnet: set CONFIRM_MAINNET=1");
            require(!_isAnvilKey(deployer), "mainnet: PK is an anvil default key");
        }
        owner_ = vm.envOr("OWNER", local ? deployer : address(0));
        treasury_ = vm.envOr("TREASURY", local ? deployer : address(0));
        require(owner_ != address(0), "OWNER required");
        require(treasury_ != address(0), "TREASURY required");
        if (!local) require(!_isAnvilKey(owner_) && !_isAnvilKey(treasury_), "mainnet: OWNER/TREASURY is an anvil address");
    }

    function _isAnvilKey(address a) internal pure returns (bool) {
        address[10] memory k = [
            0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266,
            0x70997970C51812dc3A010C7d01b50e0d17dc79C8,
            0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC,
            0x90F79bf6EB2c4f870365E785982E1f101E93b906,
            0x15d34AAf54267DB7D7c367839AAf71A00a2C6A65,
            0x9965507D1a55bcC2695C58ba16FB37d819B0A4dc,
            0x976EA74026E726554dB657fA54763abd0C3a0aa9,
            0x14dC79964da2C08b23698B3D3cc7Ca32193d9955,
            0x23618e81E3f5cdF7f54C3d65f7FBc0aBf5B21E8f,
            0xa0Ee7A142d267C1f36714E4a8F75612F20a79720
        ];
        for (uint256 i; i < 10; i++) {
            if (k[i] == a) return true;
        }
        return false;
    }

    function _cfg(string memory c) internal view returns (Cfg memory g) {
        g.evalGas = c.readUint(".evalGas");
        g.settleReserve = c.readUint(".settleReserve");
        g.bribeBase = c.readUint(".bribeBase");
        g.chipLabels = c.readStringArray(".chipLabels");
        g.chipFiles = c.readStringArray(".chipFiles");
        g.nIn = c.readUintArray(".chipNIn");
        g.nOut = c.readUintArray(".chipNOut");
        g.bemApprove = c.readUintArray(".chipBemApprove");
        g.chipEncoders = c.readStringArray(".chipEncoders");
        g.setLabels = c.readStringArray(".setLabels");
        uint256 n = g.chipFiles.length;
        require(
            n > 0 && g.nIn.length == n && g.nOut.length == n && g.chipEncoders.length == n && g.bemApprove.length == n,
            "chip arrays"
        );
        require(g.setLabels.length > 0, "no sets");
    }

    function run() external {
        uint256 pk = vm.envUint("PK");
        (address deployer, address owner_, address treasury_) = _actors(pk);
        string memory c = vm.readFile("deploy/stack-config.json");
        Cfg memory g = _cfg(c);
        uint256 nChips = g.chipFiles.length;

        IProcS proc = IProcS(PROC);
        ITransS t = ITransS(proc.transistors());
        IErcS bem = IErcS(t.BEM());
        uint256 fee = proc.TAPEOUT_FEE();

        Ctx memory x;
        x.deployer = deployer;
        x.owner = owner_;
        x.treasury = treasury_;
        x.chipIds = new uint256[](nChips);
        x.encs = new address[](nChips);
        x.brains = new address[](g.setLabels.length);
        x.guards = new uint256[][](g.setLabels.length);

        vm.startBroadcast(pk);
        for (uint256 i; i < nChips; i++) {
            string memory v = vm.readFile(g.chipFiles[i]);
            uint256 before_ = bem.balanceOf(deployer);
            bem.approve(address(t), g.bemApprove[i]); // bounded: exactly what this chip's mint may pull
            t.mint(0, v.readUint(".gates"));
            bem.approve(address(t), 0);
            require(bem.allowance(deployer, address(t)) == 0, "BEM allowance not reset");
            console2.log("BEM spent", before_ - bem.balanceOf(deployer), "cap", g.bemApprove[i]);
            x.chipIds[i] = proc.tapeout{value: fee}(v.readBytes(".netlist"), uint32(g.nIn[i]), uint32(g.nOut[i]));
            x.encs[i] = _encoder(g.chipEncoders[i]);
            console2.log("chip", g.chipLabels[i], x.chipIds[i]);
        }

        for (uint256 s; s < g.setLabels.length; s++) {
            x.guards[s] = c.readUintArray(string.concat(".setGuards[", vm.toString(s), "]"));
            uint256[] memory gd = x.guards[s];
            require(gd.length == 3, "3 guards per set");
            GuardBrains b = new GuardBrains(
                PROC,
                BEACON,
                [x.chipIds[gd[0]], x.chipIds[gd[1]], x.chipIds[gd[2]]],
                [x.encs[gd[0]], x.encs[gd[1]], x.encs[gd[2]]],
                [g.evalGas, g.evalGas, g.evalGas],
                g.settleReserve
            );
            x.brains[s] = address(b);
            if (s == 0) {
                x.chips = IChipsS(address(new OutguardChips(address(b)))); // the constructor opens set 0 ...
                x.chips.setOpen(0, false); // ... so close it straight away; every set stays closed until wired + verified
            } else {
                x.chips.addSet(address(b)); // added CLOSED
            }
            console2.log("set", s, g.setLabels[s], address(b));
        }
        x.bribes = IBribesS(address(new OutguardBribes(address(x.chips), treasury_, g.bribeBase)));
        x.chips.setRescueModule(address(x.bribes));

        // read the wiring back BEFORE any set opens
        _checkWiring(x, g.bribeBase, deployer, false);

        for (uint256 s; s < g.setLabels.length; s++) {
            x.chips.setOpen(uint16(s), true);
        }
        // hand over (no-ops when OWNER is the deployer), then read everything back once more
        if (owner_ != deployer) {
            x.chips.transferOwnership(owner_);
            x.bribes.transferOwnership(owner_);
        }
        _checkWiring(x, g.bribeBase, owner_, true);
        vm.stopBroadcast();

        string memory k = "pending";
        vm.serializeAddress(k, "deployer", deployer);
        vm.serializeAddress(k, "owner", owner_);
        vm.serializeAddress(k, "treasury", treasury_);
        vm.serializeAddress(k, "outguardChips", address(x.chips));
        vm.serializeAddress(k, "outguardBribes", address(x.bribes));
        vm.serializeAddress(k, "brains", x.brains);
        vm.serializeAddress(k, "encoders", x.encs);
        vm.serializeUint(k, "chipIds", x.chipIds);
        vm.serializeString(k, "chipLabels", g.chipLabels);
        vm.serializeString(k, "setLabels", g.setLabels);
        vm.serializeUint(k, "bribeBase", g.bribeBase);
        string memory out = vm.serializeUint(k, "block", block.number);
        vm.writeJson(out, PENDING);
        console2.log("OutguardChips", address(x.chips));
        console2.log("OutguardBribes", address(x.bribes));
    }

    /// reads the wiring from the contracts; `opened` = whether every set must be open (else every set must be closed)
    function _checkWiring(Ctx memory x, uint256 base, address wantOwner, bool opened) internal view {
        require(x.chips.owner() == wantOwner, "chips owner");
        require(x.bribes.owner() == wantOwner, "bribes owner");
        require(x.bribes.treasury() == x.treasury, "treasury");
        require(x.bribes.game() == address(x.chips), "bribes.game");
        require(x.bribes.basePrice() == base, "basePrice");
        require(x.chips.rescueModule() == address(x.bribes), "rescue module not wired");
        require(x.chips.setCount() == x.brains.length, "set count");
        for (uint256 s; s < x.brains.length; s++) {
            (address b, bool open_,,) = x.chips.getSet(uint16(s));
            require(b == x.brains[s], "set brains");
            require(open_ == opened, opened ? "set not open" : "set open before wiring checked");
            for (uint8 gi; gi < 3; gi++) {
                require(IBrainsS(b).chipId(gi) == x.chipIds[x.guards[s][gi]], "guard chip");
                require(IBrainsS(b).encoder(gi) == x.encs[x.guards[s][gi]], "guard encoder");
            }
        }
    }

    /// Step 2, no broadcast: re-read the chain against deploy/stack-pending.json; write deploy/local-stack.json only if all holds.
    function verify() external {
        string memory p = vm.readFile(PENDING);
        string memory c = vm.readFile("deploy/stack-config.json");
        Cfg memory g = _cfg(c);
        Ctx memory x;
        x.deployer = p.readAddress(".deployer");
        x.owner = p.readAddress(".owner");
        x.treasury = p.readAddress(".treasury");
        x.chips = IChipsS(p.readAddress(".outguardChips"));
        x.bribes = IBribesS(p.readAddress(".outguardBribes"));
        x.brains = p.readAddressArray(".brains");
        x.encs = p.readAddressArray(".encoders");
        x.chipIds = p.readUintArray(".chipIds");
        x.guards = new uint256[][](x.brains.length);
        for (uint256 s; s < x.brains.length; s++) {
            x.guards[s] = c.readUintArray(string.concat(".setGuards[", vm.toString(s), "]"));
        }
        require(address(x.chips).code.length > 0 && address(x.bribes).code.length > 0, "no code at manifest addresses");
        _checkWiring(x, g.bribeBase, x.owner, true);
        ITransS t = ITransS(IProcS(PROC).transistors());
        require(IErcS(t.BEM()).allowance(x.deployer, address(t)) == 0, "BEM allowance left open");

        string memory k = "stack";
        vm.serializeAddress(k, "deployer", x.deployer);
        vm.serializeAddress(k, "owner", x.owner);
        vm.serializeAddress(k, "treasury", x.treasury);
        vm.serializeAddress(k, "outguardChips", address(x.chips));
        vm.serializeAddress(k, "outguardBribes", address(x.bribes));
        vm.serializeAddress(k, "brains", x.brains);
        vm.serializeAddress(k, "encoders", x.encs);
        vm.serializeUint(k, "chipIds", x.chipIds);
        vm.serializeString(k, "chipLabels", g.chipLabels);
        vm.serializeString(k, "setLabels", g.setLabels);
        vm.serializeString(k, "note", "STAND-IN: M3-L chip in all slots of all sets, not trained FULL/JOINT");
        vm.serializeUint(k, "bribeBase", g.bribeBase);
        string memory out = vm.serializeBool(k, "verified", true);
        vm.writeJson(out, FINAL);
        console2.log("VERIFIED: wiring read back from chain; wrote", FINAL);
    }

    function _encoder(string memory s) internal returns (address) {
        if (keccak256(bytes(s)) == keccak256("EncoderM3L")) return address(new EncoderM3L());
        return vm.parseAddress(s);
    }
}

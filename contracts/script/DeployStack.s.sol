// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

// Full-stack deploy (X Layer chainid 196, mainnet or an anvil fork of it). Reads deploy/stack-config.json.
// Architecture P8: four UUPS proxies (Kernel, Engine, Brains, Bribes) created by ONE OutguardDeployer transaction.
// Steps, all safe to reuse on mainnet; every local cheat (setBalance, BEM storage writes, relaxed gas) lives in stack.sh only.
//   run():    tape out the chips, deploy the four implementations + the encoders, then ONE OutguardDeployer tx (proxies with
//             initialize in their constructors, wiring, sets + editions added closed, bindings read back, then opened,
//             ownership of all four NOMINATED to OWNER), then the Lens. When OWNER is the deployer key itself the script
//             also accepts the four nominations. Reads the wiring back and writes deploy/stack-pending.json.
//   verify(): (plain `forge script --sig 'verify()'`, no broadcast) re-reads the CHAIN state against the pending file and
//             only then writes deploy/local-stack.json.
// Env: PK deployer key. OWNER, TREASURY addresses (default = deployer ONLY when FORK=1 or chainid 31337).
//      FORK=1 = this is a local fork. Otherwise (mainnet): CONFIRM_MAINNET=1 AND PK must not be an anvil default key.
//      OWNER != deployer: the four proxies stay owned by the OutguardDeployer contract until OWNER calls acceptOwnership()
//      on each (verify() then expects pendingOwner == OWNER).
// Chip list comes from the config: chipFiles[i] is a vector json (netlist, gates), chipEncoders[i] is "EncoderM3L"
// (deployed here) or the address of an already deployed encoder; setGuards[s] = chip index per guard slot.
// P3: the config carries the four REAL P4 chips (219 inputs, encoder "Encoder219", one shared instance): set 1 = FULL
// (C2_G1, C3_G2, C2_G3), set 2 = JOINT (C0_J in all three slots). chipEvalGas[i] = the think evaluation allowance of chip i
// (measured max of the real eval over all p4 records + 10%, see runs/s22/results.txt).
// Edition ids: 0 = house game (legacy rules v1, Easy only), k >= 1 = the rules v3 chips edition without the lockdown ambush on set k (Easy / Medium / Hard).

import {Script, console2} from "forge-std/Script.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {OutguardKernel} from "../src/OutguardKernel.sol";
import {OutguardEngine} from "../src/OutguardEngine.sol";
import {OutguardBrains} from "../src/OutguardBrains.sol";
import {OutguardBribes} from "../src/OutguardBribes.sol";
import {OutguardDeployer} from "../src/OutguardDeployer.sol";
import {OutguardLens} from "../src/OutguardLens.sol";
import {EncoderM3L} from "../src/EncoderM3L.sol";
import {Encoder219} from "../src/Encoder219.sol";
import {ManifestInfraCheck} from "./ManifestCheck.sol";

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

interface IOwn2 {
    function owner() external view returns (address);
    function pendingOwner() external view returns (address);
    function acceptOwnership() external;
}

contract DeployStack is Script {
    using stdJson for string;

    address constant PROC = 0x0f096F9669b082Df098Db16157Aeb848BD59d504;
    address constant BEACON = 0xf70d1ed4f62CF3780157B0b421b7E2F45bD0991C;
    address internal enc219;
    string constant PENDING = "deploy/stack-pending.json";
    string constant FINAL = "deploy/local-stack.json";

    struct Cfg {
        uint256[] evalGas;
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
        OutguardDeployer dep;
        OutguardKernel kernel;
        OutguardEngine engine;
        OutguardBrains brains;
        OutguardBribes bribes;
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
        g.evalGas = c.readUintArray(".chipEvalGas");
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
            n > 0 && g.evalGas.length == n && g.nIn.length == n && g.nOut.length == n && g.chipEncoders.length == n && g.bemApprove.length == n,
            "chip arrays"
        );
        require(g.setLabels.length > 0, "no sets");
    }

    /// The live X Layer processor / beacon / implementation must be exactly the ones deploy/manifest.json pins (README release
    /// constraints): any mismatch reverts here, before anything is broadcast. Separate contract: run() is at the stack limit.
    function _checkManifest() internal {
        new ManifestInfraCheck().run("deploy/manifest.json", PROC, BEACON);
    }

    function run() external {
        uint256 pk = vm.envUint("PK");
        (address deployer, address owner_, address treasury_) = _actors(pk);
        string memory c = vm.readFile("deploy/stack-config.json");
        Cfg memory g = _cfg(c);
        uint256 nChips = g.chipFiles.length;
        _checkManifest();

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
        x.guards = new uint256[][](g.setLabels.length);
        bytes32[] memory nlHash = new bytes32[](nChips);
        OutguardDeployer.GuardSet[] memory sets = new OutguardDeployer.GuardSet[](g.setLabels.length);

        vm.startBroadcast(pk);
        for (uint256 i; i < nChips; i++) {
            string memory v = vm.readFile(g.chipFiles[i]);
            uint256 before_ = bem.balanceOf(deployer);
            bem.approve(address(t), g.bemApprove[i]); // bounded: exactly what this chip's mint may pull
            t.mint(0, v.readUint(".gates"));
            bem.approve(address(t), 0);
            require(bem.allowance(deployer, address(t)) == 0, "BEM allowance not reset");
            console2.log("BEM spent", before_ - bem.balanceOf(deployer), "cap", g.bemApprove[i]);
            bytes memory nl = v.readBytes(".netlist");
            nlHash[i] = keccak256(nl);
            x.chipIds[i] = proc.tapeout{value: fee}(nl, uint32(g.nIn[i]), uint32(g.nOut[i]));
            x.encs[i] = _encoder(g.chipEncoders[i]);
            console2.log("chip", g.chipLabels[i], x.chipIds[i]);
        }
        for (uint256 s = 0; s < g.setLabels.length; s++) {
            x.guards[s] = c.readUintArray(string.concat(".setGuards[", vm.toString(s), "]"));
            uint256[] memory gd = x.guards[s];
            require(gd.length == 3, "3 guards per set");
            for (uint256 k; k < 3; k++) {
                sets[s].chipIds[k] = x.chipIds[gd[k]];
                sets[s].encoders[k] = x.encs[gd[k]];
                sets[s].evalGas[k] = g.evalGas[gd[k]];
                sets[s].netlistHashes[k] = nlHash[gd[k]];
            }
        }

        OutguardDeployer.Impls memory im = OutguardDeployer.Impls(
            address(new OutguardKernel()),
            address(new OutguardEngine()),
            address(new OutguardBrains(PROC, BEACON, g.settleReserve)),
            address(new OutguardBribes())
        );
        // ONE transaction: proxies, wiring, sets, editions, bindings read back, sets opened, ownership nominated to OWNER
        x.dep = new OutguardDeployer(im, owner_, treasury_, g.bribeBase, sets);
        x.kernel = OutguardKernel(x.dep.kernel());
        x.engine = OutguardEngine(x.dep.engine());
        x.brains = OutguardBrains(x.dep.brains());
        x.bribes = OutguardBribes(x.dep.bribes());
        OutguardLens lens = new OutguardLens(address(x.kernel), address(x.bribes));

        // The Kernel is left globally CLOSED by the OutguardDeployer (nothing is playable). OWNER is this key: accept the four
        // nominations, assert owner() == OWNER on all four, and ONLY THEN open the game. For another OWNER the game stays
        // closed: they accept on each proxy, check owners, then call kernel.setOpen(true).
        require(!x.kernel.isOpen(), "deployer must leave the Kernel closed");
        bool self = owner_ == deployer;
        if (self) {
            IOwn2(address(x.kernel)).acceptOwnership();
            IOwn2(address(x.engine)).acceptOwnership();
            IOwn2(address(x.brains)).acceptOwnership();
            IOwn2(address(x.bribes)).acceptOwnership();
            require(IOwn2(address(x.kernel)).owner() == owner_, "kernel owner");
            require(IOwn2(address(x.engine)).owner() == owner_, "engine owner");
            require(IOwn2(address(x.brains)).owner() == owner_, "brains owner");
            require(IOwn2(address(x.bribes)).owner() == owner_, "bribes owner");
            x.kernel.setOpen(true);
        }
        _checkWiring(x, g.bribeBase, self);
        vm.stopBroadcast();

        string memory k = "pending";
        vm.serializeAddress(k, "deployer", deployer);
        vm.serializeAddress(k, "owner", owner_);
        vm.serializeAddress(k, "treasury", treasury_);
        vm.serializeAddress(k, "outguardDeployer", address(x.dep));
        vm.serializeAddress(k, "kernel", address(x.kernel));
        vm.serializeAddress(k, "engine", address(x.engine));
        vm.serializeAddress(k, "brains", address(x.brains));
        vm.serializeAddress(k, "bribes", address(x.bribes));
        vm.serializeAddress(k, "lens", address(lens));
        vm.serializeAddress(k, "implKernel", im.kernel);
        vm.serializeAddress(k, "implEngine", im.engine);
        vm.serializeAddress(k, "implBrains", im.brains);
        vm.serializeAddress(k, "implBribes", im.bribes);
        vm.serializeAddress(k, "encoders", x.encs);
        vm.serializeUint(k, "chipIds", x.chipIds);
        vm.serializeString(k, "chipLabels", g.chipLabels);
        vm.serializeString(k, "setLabels", g.setLabels);
        vm.serializeUint(k, "bribeBase", g.bribeBase);
        vm.serializeBool(k, "ownerAccepted", self);
        string memory out = vm.serializeUint(k, "block", block.number);
        vm.writeJson(out, PENDING);
        console2.log("OutguardDeployer", address(x.dep));
        console2.log("Kernel", address(x.kernel));
        console2.log("Engine", address(x.engine));
        console2.log("Brains", address(x.brains));
        console2.log("Bribes", address(x.bribes));
        console2.log("Lens", address(lens));
    }

    /// reads the wiring from the contracts; `accepted` = the final owner has accepted (else the Deployer still owns, OWNER is pending)
    function _checkWiring(Ctx memory x, uint256 base, bool accepted) internal view {
        address k = address(x.kernel);
        address[4] memory all = [k, address(x.engine), address(x.brains), address(x.bribes)];
        for (uint256 i; i < 4; i++) {
            if (accepted) {
                require(IOwn2(all[i]).owner() == x.owner, "owner");
            } else {
                require(IOwn2(all[i]).owner() == address(x.dep), "deployer owns until acceptance");
                require(IOwn2(all[i]).pendingOwner() == x.owner, "owner not nominated");
            }
        }
        require(x.kernel.engine() == address(x.engine) && x.engine.kernel() == k, "kernel<->engine");
        require(x.brains.kernel() == k && x.brains.engine() == address(x.engine), "brains binding");
        require(x.kernel.brains() == address(x.brains), "kernel.brains");
        require(x.bribes.kernel() == k, "bribes.kernel");
        require(x.bribes.treasury() == x.treasury, "treasury");
        require(x.bribes.basePrice() == base, "basePrice");
        require(x.kernel.rescueModule() == address(x.bribes), "rescue module not wired");
        // open exactly when the final owner has accepted and opened it; closed while the nominations are still pending
        require(x.kernel.isOpen() == accepted, "game open state (open only after ownership was accepted)");
        require(x.brains.setCount() == x.guards.length + 1, "set count");
        require(x.kernel.editionCount() == x.guards.length + 1, "edition count");
        require(x.kernel.getEdition(0).open && x.kernel.getEdition(0).brainsSetId == 0, "house edition");
        require(x.kernel.getEdition(0).rulesVersion == x.kernel.RULES_VERSION(), "house edition stays legacy rules v1");
        for (uint256 s = 1; s <= x.guards.length; s++) {
            require(x.brains.isSetOpen(uint16(s)), "set not open");
            OutguardKernel.Edition memory ed = x.kernel.getEdition(uint16(s));
            require(ed.open && ed.brainsSetId == s && ed.rescuePolicy == 1, "edition");
            require(ed.rulesVersion == x.kernel.RULES_VERSION_NO_AMBUSH() && ed.modeConfigHash == x.kernel.MODE_NO_AMBUSH_HASH(), "edition is rules v3");
            (, OutguardBrains.GuardCfg[3] memory gc) = x.brains.getSet(uint16(s));
            for (uint8 gi; gi < 3; gi++) {
                require(gc[gi].chipId == x.chipIds[x.guards[s - 1][gi]], "guard chip");
                require(gc[gi].encoder == x.encs[x.guards[s - 1][gi]], "guard encoder");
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
        x.dep = OutguardDeployer(p.readAddress(".outguardDeployer"));
        x.kernel = OutguardKernel(p.readAddress(".kernel"));
        x.engine = OutguardEngine(p.readAddress(".engine"));
        x.brains = OutguardBrains(p.readAddress(".brains"));
        x.bribes = OutguardBribes(p.readAddress(".bribes"));
        x.encs = p.readAddressArray(".encoders");
        x.chipIds = p.readUintArray(".chipIds");
        x.guards = new uint256[][](g.setLabels.length);
        for (uint256 s; s < g.setLabels.length; s++) {
            x.guards[s] = c.readUintArray(string.concat(".setGuards[", vm.toString(s), "]"));
        }
        require(
            address(x.kernel).code.length > 0 && address(x.bribes).code.length > 0 && address(x.brains).code.length > 0
                && address(x.engine).code.length > 0,
            "no code at manifest addresses"
        );
        require(x.dep.kernel() == address(x.kernel) && x.dep.bribes() == address(x.bribes), "deployer record");
        require(p.readAddress(".lens").code.length > 0, "no lens");
        _checkWiring(x, g.bribeBase, p.readBool(".ownerAccepted"));
        ITransS t = ITransS(IProcS(PROC).transistors());
        require(IErcS(t.BEM()).allowance(x.deployer, address(t)) == 0, "BEM allowance left open");

        string memory k = "stack";
        vm.serializeAddress(k, "deployer", x.deployer);
        vm.serializeAddress(k, "owner", x.owner);
        vm.serializeAddress(k, "treasury", x.treasury);
        vm.serializeAddress(k, "outguardDeployer", address(x.dep));
        vm.serializeAddress(k, "kernel", address(x.kernel));
        vm.serializeAddress(k, "engine", address(x.engine));
        vm.serializeAddress(k, "brains", address(x.brains));
        vm.serializeAddress(k, "bribes", address(x.bribes));
        vm.serializeAddress(k, "lens", p.readAddress(".lens"));
        vm.serializeAddress(k, "implKernel", p.readAddress(".implKernel"));
        vm.serializeAddress(k, "implEngine", p.readAddress(".implEngine"));
        vm.serializeAddress(k, "implBrains", p.readAddress(".implBrains"));
        vm.serializeAddress(k, "implBribes", p.readAddress(".implBribes"));
        vm.serializeAddress(k, "encoders", x.encs);
        vm.serializeUint(k, "chipIds", x.chipIds);
        vm.serializeString(k, "chipLabels", g.chipLabels);
        vm.serializeString(k, "setLabels", g.setLabels);
        vm.serializeString(k, "note", "P3: real FULL (set 1) and JOINT (set 2) chips with Encoder219. Edition id k = rules-v3 chips edition on set k (Easy, Medium, Hard); edition 0 = legacy house, Easy only.");
        vm.serializeUint(k, "bribeBase", g.bribeBase);
        string memory out = vm.serializeBool(k, "verified", true);
        vm.writeJson(out, FINAL);
        console2.log("VERIFIED: wiring read back from chain; wrote", FINAL);
    }

    function _encoder(string memory s) internal returns (address) {
        if (keccak256(bytes(s)) == keccak256("EncoderM3L")) return address(new EncoderM3L());
        if (keccak256(bytes(s)) == keccak256("Encoder219")) {
            if (enc219 == address(0)) enc219 = address(new Encoder219()); // stateless: ONE instance serves every 219-input chip
            return enc219;
        }
        return vm.parseAddress(s);
    }
}

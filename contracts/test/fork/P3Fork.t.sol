// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {console2} from "forge-std/Test.sol";
import {P4Base} from "../P4Base.sol";
import {P3Consts} from "./P3Consts.sol";
import {OutguardRules as R} from "../../src/OutguardRules.sol";
import {OutguardKernel} from "../../src/OutguardKernel.sol";
import {OutguardEngine} from "../../src/OutguardEngine.sol";
import {OutguardBrains} from "../../src/OutguardBrains.sol";
import {OutguardBribes} from "../../src/OutguardBribes.sol";
import {OutguardDeployer} from "../../src/OutguardDeployer.sol";
import {Encoder219} from "../../src/Encoder219.sol";
import {ChipCall} from "../../src/ChipCall.sol";
import {IOutguardEngine} from "../../src/IOutguardEngine.sol";
import {IRescueRun, RESCUE_PENDING} from "../../src/IOutguardRescue.sol";

interface IProcP {
    function tapeout(bytes calldata nl, uint32 nIn, uint32 nOut) external payable returns (uint256 id);
    function TAPEOUT_FEE() external view returns (uint256);
    function transistors() external view returns (address);
    function eval(uint256, bytes calldata) external view returns (bytes memory);
    function circuitInfo(uint256) external view returns (uint32, uint32, uint32, uint32);
    function netlist(uint256) external view returns (bytes memory);
}

interface ITransP {
    function BEM() external view returns (address);
    function mint(uint256, uint256) external;
}

interface IErcP {
    function approve(address, uint256) external returns (bool);
    function balanceOf(address) external view returns (uint256);
}

/// Production Engine plus test-only setters (world, last6, notebooks). The production step/begin/Kernel/Brains are untouched.
contract P3Engine is OutguardEngine {
    function setWorld(address player, R.State memory s, uint16 last6, uint8 last6Len) external {
        World storage r = _L().world[player];
        r.room = s.room;
        r.hist = s.hist;
        r.turn = s.turn;
        r.catches = s.catches;
        r.alert = s.alert;
        r.lock = s.lock;
        r.stun = s.stun1 | (s.stun2 << 1) | (s.stun3 << 2);
        r.pos1 = s.pos1;
        r.pos2 = s.pos2;
        r.pos3 = s.pos3;
        r.w1 = s.w1;
        r.w3 = s.w3;
        r.status = s.status;
        r.opening = s.opening;
        r.last4Len = s.last4Len;
        r.last4 = s.l0 | (s.l1 << 2) | (s.l2 << 4) | (s.l3 << 6);
        r.last6 = last6;
        r.last6Len = last6Len;
    }

    function setNotebooks(address player, uint256[3] memory nb) external {
        _L().nbG2[player] = nb[1];
        _L().nbG1G3[player] = nb[0] | (nb[2] << 128);
    }
}

/// K1: the four REAL netlists taped out on the X Layer fork (RPC fork, block 76,447,400), nothing is broadcast.
abstract contract P3Base is P4Base {
    IProcP internal constant PROC = IProcP(0x0f096F9669b082Df098Db16157Aeb848BD59d504);
    address internal constant BEACON = 0xf70d1ed4f62CF3780157B0b421b7E2F45bD0991C;
    uint256 internal constant FORK_BLOCK = 76_447_400;

    string[4] internal CHIP = ["chip_C2_G1_s2", "chip_C3_G2_s2", "chip_C2_G3_s2", "chip_C0_J_s3"];
    uint256[4] internal chipId;
    bytes32[4] internal nlHash;
    uint256[4] internal gatesOf;
    uint256 internal tapeFee; // TAPEOUT_FEE() read from the chain (OKB wei, sent as msg.value)
    uint256 internal tapeOkbSpent;
    uint256 internal tapeBemSpent; // BEM (raw units) taken by mint + tapeout, all four chips
    string internal tapeLog;

    function onERC1155Received(address, address, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC1155Received.selector;
    }

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC721Received.selector;
    }

    function _tape() internal {
        vm.createSelectFork("xlayer", FORK_BLOCK);
        vm.deal(address(this), 10 ether);
        ITransP t = ITransP(PROC.transistors());
        IErcP bem = IErcP(t.BEM());
        deal(address(bem), address(this), 1e9);
        bem.approve(address(t), type(uint256).max);
        tapeFee = PROC.TAPEOUT_FEE();
        string memory pc = vm.readFile("test/vectors/p4_chips.json");
        uint256 okb0 = address(this).balance;
        uint256 bem0 = bem.balanceOf(address(this));
        for (uint256 i; i < 4; i++) {
            _tapeOne(i, t, bem, pc);
        }
        tapeOkbSpent = okb0 - address(this).balance;
        tapeBemSpent = bem0 - bem.balanceOf(address(this));
    }


    function _tapeOne(uint256 i, ITransP t, IErcP bem, string memory pc) internal {
        string memory cj = vm.readFile(string.concat("test/vectors/", CHIP[i], ".json"));
        bytes memory nl = vm.parseJsonBytes(cj, ".netlist");
        uint256 gates = vm.parseJsonUint(cj, ".gates");
        bytes32 want = vm.parseJsonBytes32(pc, string.concat(".chips.", CHIP[i], ".netlist_keccak256"));
        // the vector file's netlist is the one the exporter hashed
        assertEq(keccak256(nl), want, "vector netlist hash != p4_chips.json");
        assertEq(gates, vm.parseJsonUint(pc, string.concat(".chips.", CHIP[i], ".gates")), "gates != p4_chips.json");
        uint256 b0 = bem.balanceOf(address(this));
        t.mint(0, gates);
        uint256 b1 = bem.balanceOf(address(this));
        uint256 o0 = address(this).balance;
        uint256 id = PROC.tapeout{value: tapeFee}(nl, 219, 6);
        uint256 o1 = address(this).balance;
        uint256 b2 = bem.balanceOf(address(this));
        (uint32 nIn, uint32 nOut, uint32 third, uint32 g) = PROC.circuitInfo(id);
        // circuitInfo == (219, 6, 0, gates)
        assertEq(uint256(nIn), 219, "nIn");
        assertEq(uint256(nOut), 6, "nOut");
        assertEq(uint256(third), 0, "circuitInfo third field");
        assertEq(uint256(g), gates, "gates on chain");
        // the netlist the chain holds is the one hashed in p4_chips.json
        assertEq(keccak256(PROC.netlist(id)), want, "on-chain netlist hash != p4_chips.json");
        chipId[i] = id;
        nlHash[i] = want;
        gatesOf[i] = gates;
        _logTape(i, id, b0 - b1, b1 - b2, o0 - o1);
    }

    function _logTape(uint256 i, uint256 id, uint256 mintBem, uint256 tapeBem, uint256 okb) internal {
        string memory a = string.concat(CHIP[i], " id ", vm.toString(id), " gates ", vm.toString(gatesOf[i]));
        string memory b = string.concat(" mint BEM ", vm.toString(mintBem), " tapeout BEM ", vm.toString(tapeBem));
        tapeLog = string.concat(tapeLog, a, b, " tapeout OKB wei ", vm.toString(okb), "\n");
    }

    /// gas of calldata: 4 per zero byte, 16 per non-zero byte (Cancun, no EIP-7623 floor on X Layer's Cancun)
    function _zeroBytes(bytes32 x) internal pure returns (uint256 n) {
        for (uint256 i; i < 32; i++) {
            if (x[i] == 0) n++;
        }
    }

    function _cdGas(bytes memory d) internal pure returns (uint256 g) {
        for (uint256 i; i < d.length; i++) {
            g += d[i] == 0 ? 4 : 16;
        }
    }

    function _cdWorst(bytes memory d) internal pure returns (uint256) {
        // worst case address: replace the 12 zero pad bytes of the first argument? no: the pad is always zero; the address
        // itself is 20 bytes, all counted non-zero here
        bytes memory w = new bytes(d.length);
        for (uint256 i; i < d.length; i++) {
            w[i] = d[i];
        }
        for (uint256 i = 16; i < 36; i++) {
            w[i] = 0xff;
        }
        return _cdGas(w);
    }
}

/// K2/K3 part 1: the real chips alone. Every p4 record's 219-bit input (bits_packed) goes to the REAL processor; the answer
/// must equal the sim's chip output `out`; the eval gas is measured cold, per chip, over ALL records.
contract P3EvalForkTest is P3Base {
    function setUp() public {
        _tape();
    }

    function _coolProc() internal {
        vm.cool(address(PROC));
        vm.cool(BEACON);
        vm.cool(0x977f217887E085D298Cb3819cDAD5A0ee35F29B2);
    }

    function test_tapeoutAndFees() public {
        console2.log(tapeLog);
        console2.log("TAPEOUT_FEE (wei)", tapeFee);
        console2.log("OKB spent (4 chips)", tapeOkbSpent);
        console2.log("BEM spent (4 chips, raw)", tapeBemSpent);
        vm.writeFile(
            "test/fork/out/p3-tapeout.txt",
            string.concat(
                tapeLog, "TAPEOUT_FEE() ", vm.toString(tapeFee), " (wei, sent as msg.value)\nOKB spent, 4 chips ",
                vm.toString(tapeOkbSpent), " wei\nBEM spent, 4 chips ", vm.toString(tapeBemSpent), " raw units\n"
            )
        );
        // four distinct chips were made
        assertTrue(chipId[0] != chipId[1] && chipId[1] != chipId[2] && chipId[2] != chipId[3], "ids");
    }

    /// returns per-guard max eval gas, mismatches, skipped-override count
    function _evalAll(string memory file, bool joint, uint256[3] memory cap)
        internal
        returns (uint256[3] memory mx, uint256[3] memory worst, uint256 n, uint256 nOverrideMismatch, uint256 nOverride)
    {
        _loadP4(file);
        n = pN;
        for (uint256 i; i < pN; i++) {
            Rec memory r = _rec(i);
            uint256 id = joint ? chipId[3] : chipId[r.g];
            uint256 c = cap[r.g] == 0 ? 30_000_000 : cap[r.g];
            _coolProc();
            uint256 g0 = gasleft();
            // the chip is called exactly as the Brains calls it: one bounded staticcall with the guard's evalGas
            bytes memory o = PROC.eval{gas: c}(id, r.bits);
            uint256 used = g0 - gasleft();
            if (used > mx[r.g]) {
                mx[r.g] = used;
                worst[r.g] = i;
            }
            if (o.length != 1 || uint8(o[0]) != r.out) {
                // a real chip disagrees with the sim: report the record id and both values
                if (r.override_) {
                    nOverrideMismatch++;
                    continue;
                }
                revert(
                    string.concat(
                        "CHIP != SIM at ", file, " record ", vm.toString(i), " chip ", vm.toString(uint256(uint8(o[0]))),
                        " sim ", vm.toString(uint256(r.out))
                    )
                );
            }
            if (r.override_) nOverride++;
        }
    }

    function _report(string memory tag, uint256[3] memory mx, uint256[3] memory worst, uint256 n, uint256 nOvMis, uint256 nOv)
        internal
    {
        string memory s = string.concat(tag, ": records ", vm.toString(n), " override ", vm.toString(nOv), " override-mismatch ", vm.toString(nOvMis), "\n");
        for (uint256 g; g < 3; g++) {
            s = string.concat(s, " guard ", vm.toString(g), " max eval gas ", vm.toString(mx[g]), " at record ", vm.toString(worst[g]), "\n");
        }
        console2.log(s);
        vm.writeFile(string.concat("test/fork/out/p3-evalgas-", tag, ".txt"), s);
    }

    function test_evalFull() public {
        uint256[3] memory cap = [P3Consts.EV_FULL_G0, P3Consts.EV_FULL_G1, P3Consts.EV_FULL_G2];
        (uint256[3] memory mx, uint256[3] memory w, uint256 n, uint256 om, uint256 ov) = _evalAll("p4_full.json", false, cap);
        _report("full", mx, w, n, om, ov);
        for (uint256 g; g < 3; g++) {
            // the measured max fits the documented evalGas (when one is set the call above already ran under it)
            if (cap[g] != 0) assertLe(mx[g], cap[g], "eval gas over documented evalGas");
        }
    }

    function test_evalJoint() public {
        uint256[3] memory cap = [P3Consts.EV_JOINT, P3Consts.EV_JOINT, P3Consts.EV_JOINT];
        (uint256[3] memory mx, uint256[3] memory w, uint256 n, uint256 om, uint256 ov) = _evalAll("p4_joint.json", true, cap);
        _report("joint", mx, w, n, om, ov);
        for (uint256 g; g < 3; g++) {
            if (cap[g] != 0) assertLe(mx[g], cap[g], "eval gas over documented evalGas");
        }
    }
}

/// the whole stack on the fork with the REAL chips: FULL = set/edition 1, JOINT = set/edition 2
abstract contract P3Stack is P3Base {
    uint256 internal constant KERNEL_BASE = 0xc5285411a2d1a837c110a4d857f831cc12c5a960e6c9522d226ec155a9d38700;
    uint256 internal constant BRAINS_BASE = 0x8fc1a321c736a2479f9e22119f93443037c2febd355ce4393e86d5b4939d2400;
    bytes32 internal constant SALT = keccak256("salt");
    bytes32 internal constant T_THOUGHT = keccak256("Thought(address,uint32,uint8,uint8,uint8,uint8,uint8)");

    Encoder219 internal enc;
    OutguardDeployer internal dep;
    OutguardKernel internal game;
    P3Engine internal engine;
    OutguardBrains internal brains;
    OutguardBribes internal bribes;
    OutguardDeployer.Impls internal impls;
    bytes32 internal layout;
    uint256 internal nPlayers;

    function _evalGasOf(uint256 set, uint256 g) internal pure returns (uint256) {
        if (set == 2) return P3Consts.EV_JOINT == 0 ? 30_000_000 : P3Consts.EV_JOINT;
        uint256 v = g == 0 ? P3Consts.EV_FULL_G0 : g == 1 ? P3Consts.EV_FULL_G1 : P3Consts.EV_FULL_G2;
        return v == 0 ? 30_000_000 : v;
    }

    function _stack() internal {
        _tape();
        enc = new Encoder219();
        layout = enc.layoutId();
        impls = OutguardDeployer.Impls(
            address(new OutguardKernel()),
            address(new P3Engine()),
            address(new OutguardBrains(address(PROC), BEACON, P3Consts.SETTLE_RESERVE)),
            address(new OutguardBribes())
        );
        OutguardDeployer.GuardSet[] memory sets = new OutguardDeployer.GuardSet[](2);
        for (uint256 g; g < 3; g++) {
            sets[0].chipIds[g] = chipId[g];
            sets[0].encoders[g] = address(enc);
            sets[0].evalGas[g] = _evalGasOf(1, g);
            sets[0].netlistHashes[g] = nlHash[g];
            sets[1].chipIds[g] = chipId[3];
            sets[1].encoders[g] = address(enc);
            sets[1].evalGas[g] = _evalGasOf(2, g);
            sets[1].netlistHashes[g] = nlHash[3];
        }
        dep = new OutguardDeployer(impls, address(this), address(0x7EA5), 1e14, sets);
        game = OutguardKernel(dep.kernel());
        engine = P3Engine(dep.engine());
        brains = OutguardBrains(dep.brains());
        bribes = OutguardBribes(dep.bribes());
        game.acceptOwnership();
        engine.acceptOwnership();
        brains.acceptOwnership();
        bribes.acceptOwnership();
        game.setOpen(true);
    }

    /// The gas numbers of P3 are COMPLETE transaction numbers only under `forge test --isolate`: every call from the test to a
    /// contract is then its own transaction (intrinsic 21,000 + calldata charged, cold access lists, storage "original
    /// values" = the state committed by the previous call, not a slot the test itself wrote a moment ago). Without it a
    /// trivial call costs far less than 21,000.
    function _requireIsolation() internal {
        uint256 g0 = gasleft();
        game.setOpen(true); // a state-changing no-op (view calls are not isolated)
        require(g0 - gasleft() >= 21_000, "run the P3 fork tests with: forge test --isolate --threads 1");
    }

    function _cool() internal {
        vm.cool(address(game));
        vm.cool(address(engine));
        vm.cool(address(brains));
        vm.cool(address(bribes));
        vm.cool(impls.kernel);
        vm.cool(impls.engine);
        vm.cool(impls.brains);
        vm.cool(impls.bribes);
        vm.cool(address(enc));
        vm.cool(address(PROC));
        vm.cool(BEACON);
        vm.cool(0x977f217887E085D298Cb3819cDAD5A0ee35F29B2);
    }

    function _pslot(address p, uint256 idx) internal view returns (bytes32) {
        bytes32 s1 = keccak256(abi.encode(p, BRAINS_BASE + 3));
        bytes32 s2 = keccak256(abi.encode(layout, s1));
        return keccak256(abi.encode(idx, s2));
    }

    function _setKernelTurn(address p, uint8 turn) internal {
        bytes32 slot = keccak256(abi.encode(p, KERNEL_BASE + 2));
        uint256 w = uint256(vm.load(address(game), slot));
        vm.store(address(game), slot, bytes32((w & ~uint256(0xff)) | turn));
        assertEq(game.getRun(p).turn, turn, "kernel turn set");
    }

    /// a fresh player standing in record r's state on edition ed
    function _place(Rec memory r, uint16 ed) internal returns (address p) {
        // ALL 20 address bytes non-zero: the worst-case calldata (16 gas per non-zero byte, 4 per zero byte), so every gas
        // bound measured with this player is a bound for any player address
        p = address(uint160(0x1111111111111111111111111111111111111111) + uint160(nPlayers % 200) + uint160(nPlayers / 200) * 256);
        nPlayers++;
        _placeAt(r, ed, p);
    }

    function _placeAt(Rec memory r, uint16 ed, address p) internal {
        vm.prank(p);
        game.startRun(address(0), 0, ed);
        _setState(r, p);
    }

    /// the state of record r written into the run of p (Engine world + notebooks, Kernel turn, Brains personal words)
    function _setState(Rec memory r, address p) internal {
        engine.setWorld(p, r.st, r.last6, r.len);
        engine.setNotebooks(p, r.nb);
        _setKernelTurn(p, r.st.turn);
        for (uint256 k; k < 3; k++) {
            vm.store(address(brains), _pslot(p, r.slotWord[k]), bytes32(r.wb[k]));
        }
    }
}

/// K3: every non-override p4 record through the REAL stack (Kernel/Engine/Brains/Encoder219/real chip): Thought == sim output,
/// and the think tx-gas-limit boundary per guard per set.
contract P3ThinkForkTest is P3Stack {
    uint256 internal nPlayed;
    uint256 internal nSkipped;
    uint256 internal maxThink;
    // pinned think call-gas boundaries (see test_boundaryPinned_isolated): the exhaustive searches run under --isolate
    uint256 internal constant PIN_F0 = 11_517_836;
    uint256 internal constant REC_F0 = 111;
    uint256 internal constant PIN_F1 = 11_415_748;
    uint256 internal constant REC_F1 = 91;
    uint256 internal constant PIN_F2 = 11_416_209;
    uint256 internal constant REC_F2 = 245;
    uint256 internal constant PIN_J0 = 11_619_347;
    uint256 internal constant REC_J0 = 81;
    uint256 internal constant PIN_J1 = 11_618_726;
    uint256 internal constant REC_J1 = 160;
    uint256 internal constant PIN_J2 = 11_619_164;
    uint256 internal constant REC_J2 = 110;

    function setUp() public {
        _stack();
    }

    function _chunk(string memory file, uint16 ed, uint256 lo, uint256 hi) internal {
        _loadP4(file);
        if (hi > pN) hi = pN;
        for (uint256 i = lo; i < hi; i++) {
            Rec memory r = _rec(i);
            if (r.override_) {
                nSkipped++;
                continue;
            }
            address p = _place(r, ed);
            vm.getRecordedLogs();
            vm.recordLogs();
            _cool();
            uint256 g0 = gasleft();
            vm.prank(p);
            brains.think(p, r.g);
            uint256 used = g0 - gasleft();
            if (used > maxThink) maxThink = used;
            Vm.Log[] memory logs = vm.getRecordedLogs();
            assertEq(logs.length, 1, "one log");
            assertEq(logs[0].topics[0], T_THOUGHT, "Thought");
            (, , uint8 lg, uint8 top, uint8 second, uint8 conf) =
                abi.decode(logs[0].data, (uint32, uint8, uint8, uint8, uint8, uint8));
            uint8 got = top | (second << 2) | (conf << 4);
            if (got != r.out) {
                revert(
                    string.concat(
                        "CHIP != SIM: ", file, " record ", vm.toString(i), " chip ", vm.toString(uint256(got)), " sim ",
                        vm.toString(uint256(r.out))
                    )
                );
            }
            assertEq(lg, r.g, "guard");
            nPlayed++;
        }
        console2.log(file, "played", nPlayed);
        console2.log("mask_override skipped", nSkipped);
        console2.log("max think gas (cold)", maxThink);
    }

    function test_equal_full_a() public {
        _chunk("p4_full.json", 1, 0, 100);
    }

    function test_equal_full_b() public {
        _chunk("p4_full.json", 1, 100, 200);
    }

    function test_equal_full_c() public {
        _chunk("p4_full.json", 1, 200, 1000);
    }

    function test_equal_joint_a() public {
        _chunk("p4_joint.json", 2, 0, 100);
    }

    function test_equal_joint_b() public {
        _chunk("p4_joint.json", 2, 100, 200);
    }

    function test_equal_joint_c() public {
        _chunk("p4_joint.json", 2, 200, 1000);
    }

    // ---------------------------------------------------------------- boundary

    /// does think(p, g) succeed with exactly `x` gas given to the proxy call? (state is restored)
    function _probe(address p, uint8 g, uint256 x) internal returns (bool ok, bytes4 sel) {
        uint256 snap = vm.snapshotState();
        _cool();
        vm.prank(p);
        (bool s, bytes memory ret) = address(brains).call{gas: x}(abi.encodeCall(OutguardBrains.think, (p, g)));
        ok = s;
        if (!s && ret.length >= 4) sel = bytes4(ret);
        vm.revertToState(snap);
    }

    /// smallest call gas B (over every non-override record of guard g on this set) at which think succeeds; the worst
    /// record decides. B-1 must fail with the NAMED InsufficientGas.
    function _boundary(string memory file, uint16 set, uint8 g) internal returns (uint256 b, uint256 worstRec) {
        _loadP4(file);
        uint256 floor_ = brains.gasFloor(set, g);
        uint256 bm = vm.envOr("P3_START", floor_); // a known-good start (from an earlier pass) skips the searches; a record that fails at it searches upward
        uint256 n;
        worstRec = vm.envOr("P3_WORST", uint256(0));
        uint256 stride = vm.envOr("P3_STRIDE", uint256(1)); // 1 = every record (the reported runs); >1 only to bound memory
        uint256 seen;
        for (uint256 i; i < pN; i++) {
            Rec memory r = _rec(i);
            if (r.override_ || r.g != g) continue;
            // the pinned worst record (from the exhaustive non-isolated search) is always searched
            if (seen++ % stride != vm.envOr("P3_OFFSET", uint256(0)) && i != vm.envOr("P3_WORST", type(uint256).max)) continue;
            n++;
            address p = _place(r, set);
            (bool ok,) = _probe(p, g, bm);
            if (ok) continue; // this record needs no more than the current worst
            uint256 lo = bm; // known failing
            uint256 hi = bm + 1_000_000;
            (bool okHi,) = _probe(p, g, hi);
            assertTrue(okHi, "think still fails 1M above the floor: boundary search window too small");
            while (hi - lo > 1) {
                uint256 mid = (lo + hi) / 2;
                (bool okM,) = _probe(p, g, mid);
                if (okM) hi = mid;
                else lo = mid;
            }
            bm = hi;
            worstRec = i;
        }
        b = bm;
        // B succeeds and B-1 reverts InsufficientGas, on the worst record
        Rec memory w = _rec(worstRec);
        address pw = _place(w, set);
        (bool okB,) = _probe(pw, g, b);
        assertTrue(okB, "B must succeed");
        (bool okB1, bytes4 sel) = _probe(pw, g, b - 1);
        assertTrue(!okB1, "B-1 must fail");
        assertEq(sel, ChipCall.InsufficientGas.selector, "B-1 must revert with the named InsufficientGas");
        // the complete tx gas limit = B + 21,000: under --isolate the calldata gas is INSIDE the call gas (a 100-byte non-zero
        // payload needs 1,200 more call gas than a zero one, measured) while the 21,000 base is not. The player has 20 non-zero
        // bytes (worst case); guard 0 has a zero `g` byte (12 gas dearer for g > 0), added.
        uint256 intrinsic = 21_000 + (g == 0 ? 12 : 0);
        string memory s = string.concat(
            file, " set ", vm.toString(uint256(set)), " guard ", vm.toString(uint256(g)), ": records ", vm.toString(n),
            " floor ", vm.toString(floor_), " B(call gas) ", vm.toString(b), " intrinsic(worst) ", vm.toString(intrinsic),
            " B(tx gas limit) ", vm.toString(b + intrinsic), " worst record ", vm.toString(worstRec), "\n"
        );
        console2.log(s);
        vm.writeFile(string.concat("test/fork/out/p3-think-boundary-set", vm.toString(uint256(set)), "-g", vm.toString(uint256(g)), ".txt"), s);
    }

    function test_boundary_full_g0() public {
        _boundary("p4_full.json", 1, 0);
    }

    function test_boundary_full_g1() public {
        _boundary("p4_full.json", 1, 1);
    }

    function test_boundary_full_g2() public {
        _boundary("p4_full.json", 1, 2);
    }

    function test_boundary_joint_g0() public {
        _boundary("p4_joint.json", 2, 0);
    }

    function test_boundary_joint_g1() public {
        _boundary("p4_joint.json", 2, 1);
    }

    function test_boundary_joint_g2() public {
        _boundary("p4_joint.json", 2, 2);
    }

    /// PINNED boundaries (call gas, worst record) found by the searches above, re-proved under `forge test --isolate` (every call
    /// is a real transaction there): B succeeds, B-1 reverts with the named InsufficientGas, on the worst record.
    function _pin(string memory file, uint16 set, uint8 g, uint256 b, uint256 rec) internal {
        _loadP4(file);
        Rec memory r = _rec(rec);
        assertEq(uint256(r.g), uint256(g), "pinned record belongs to the guard");
        address p = _place(r, set);
        // the smallest call gas at which this record's think succeeds, searched in a +-5000 window around the pin
        uint256 lo = b - 5000;
        uint256 hi = b + 5000;
        (bool okLo,) = _probe(p, g, lo);
        (bool okHi,) = _probe(p, g, hi);
        assertTrue(!okLo && okHi, "pinned window does not bracket the boundary");
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            (bool okM,) = _probe(p, g, mid);
            if (okM) hi = mid;
            else lo = mid;
        }
        console2.log("pinned", b);
        console2.log("found ", hi);
        (bool ok1, bytes4 sel) = _probe(p, g, hi - 1);
        assertTrue(!ok1, "B-1 must fail");
        assertEq(sel, ChipCall.InsufficientGas.selector, "pinned B-1: named InsufficientGas");
        assertEq(hi, b, string.concat("pinned B drifted: set ", vm.toString(uint256(set)), " guard ", vm.toString(uint256(g))));
    }

    function test_boundaryPinned_isolated() public {
        _requireIsolation();
        _pin("p4_full.json", 1, 0, PIN_F0, REC_F0);
        _pin("p4_full.json", 1, 1, PIN_F1, REC_F1);
        _pin("p4_full.json", 1, 2, PIN_F2, REC_F2);
        _pin("p4_joint.json", 2, 0, PIN_J0, REC_J0);
        _pin("p4_joint.json", 2, 1, PIN_J1, REC_J1);
        _pin("p4_joint.json", 2, 2, PIN_J2, REC_J2);
    }
}

/// K3: cold reveal gas per outcome with the REAL chips and Encoder219 (zero -> non-zero sparse notebook writes: a fresh
/// player's three personal words and the Engine's shared notebooks start at zero), each as a COMPLETE tx gas limit:
/// the smallest call gas at which the reveal still gives the same outcome + intrinsic 21,000 + calldata. Also a full run.
abstract contract P3RevealBase is P3Stack {
    uint256 internal constant REVEAL_CD_PAD = 0;
    uint256 internal constant NOUTCOME = 7;
    uint256 internal constant NRAND = 16; // random setups per outcome on top of the 8 fixed layouts (P3b L2 sweep)
    uint256 internal constant NVARIANT = 3; // notebook state: 0 fresh player (all zero), 1 warm (notebooks + personal words non-zero), 2 half
    string[7] internal names = [
        "normal move", "escape", "terminal catch", "catch with rescue offer", "lockdown", "timeout", "catch, run goes on"
    ];

    struct Setup {
        uint8 room;
        uint8 opening;
        uint8 turn;
        uint8 catches;
        uint8 alert;
        uint8 lock;
        uint8[3] pos;
    }

    struct Res {
        uint256 used; // gas used, cold
        uint256 minCall; // smallest call gas with the same outcome
        uint256 txLimit; // minCall + intrinsic + calldata
        uint8 status;
        uint256 nHit; // candidate states (setup x variant x move x blockhash) that produced this outcome
        uint256 maxUsed; // the largest gas used over all of them
        uint256 si; // the candidate that decided txLimit: setup index
        uint8 variant;
        uint8 mv;
    }

    address internal player = address(0x1111111111111111111111111111111111111111); // 20 non-zero bytes = worst-case calldata
    uint16 internal ed;

    function setUp() public {
        _stack();
        _requireIsolation();
    }

    function _hash(address p, uint8 move) internal view returns (bytes32) {
        IRescueRun.Run memory r = game.getRun(p);
        return keccak256(abi.encode(p, r.runId, r.turn, move, SALT, block.chainid, address(game), game.runEdition(p)));
    }

    function _put(Setup memory u) internal {
        R.State memory s = engine.snapshot(player).s;
        s.room = u.room;
        s.opening = u.opening;
        s.turn = u.turn;
        s.catches = u.catches;
        s.alert = u.alert;
        s.lock = u.lock;
        s.pos1 = u.pos[0];
        s.pos2 = u.pos[1];
        s.pos3 = u.pos[2];
        s.stun1 = 0;
        s.stun2 = 0;
        s.stun3 = 0;
        s.last4Len = 0;
        engine.setWorld(player, s, 0, 0);
        _setKernelTurn(player, u.turn);
    }

    function _is(uint256 k, uint8 alertBefore, uint8 catchesBefore) internal view returns (bool) {
        IRescueRun.Run memory r = game.getRun(player);
        if (k == 0) return r.status == R.ACTIVE && r.catches == 0 && r.alert == alertBefore;
        if (k == 1) return r.status == R.ESCAPED;
        if (k == 2) return r.status == R.CAUGHT;
        if (k == 3) return r.status == RESCUE_PENDING;
        if (k == 4) return r.status == R.ACTIVE && r.alert == 3 && alertBefore < 3;
        if (k == 5) return r.status == R.TIMEOUT;
        return r.status == R.ACTIVE && r.catches == catchesBefore + 1; // 6: a catch that does not end the run (1st or 2nd)
    }

    function _revealOnce(uint8 mv, uint256 x, bytes32 bh, uint40 cb) internal returns (bool ok, uint256 used) {
        vm.setBlockhash(uint256(cb) + 1, bh);
        _cool();
        uint256 g0 = gasleft();
        vm.prank(player);
        (ok,) = address(game).call{gas: x}(abi.encodeCall(OutguardKernel.reveal, (player, mv, SALT)));
        used = g0 - gasleft();
    }

    /// binary search the smallest call gas at which the reveal gives outcome k (state restored every probe)
    function _minCall(uint256 k, uint8 mv, bytes32 bh, uint40 cb, uint8 alertBefore, uint8 catchesBefore, uint256 usedCold)
        internal
        returns (uint256)
    {
        uint256 lo = usedCold / 2; // fails (too little)
        uint256 hi = usedCold * 2; // succeeds
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            uint256 snap = vm.snapshotState();
            (bool ok,) = _revealOnce(mv, mid, bh, cb);
            bool hit = ok && _is(k, alertBefore, catchesBefore);
            vm.revertToState(snap);
            if (hit) hi = mid;
            else lo = mid;
        }
        return hi;
    }

    /// notebook state of the player before the turn: 0 fresh (zero -> non-zero writes), 1 warm (the Engine notebooks and the
    /// three personal words already hold data: non-zero -> non-zero writes), 2 only the Engine notebooks hold data
    function _variant(uint256 v, uint256 salt) internal {
        if (v == 0) return;
        uint256[3] memory nb = [
            uint256(keccak256(abi.encode("nb", salt, uint256(0)))),
            uint256(keccak256(abi.encode("nb", salt, uint256(1)))),
            uint256(keccak256(abi.encode("nb", salt, uint256(2))))
        ];
        engine.setNotebooks(player, nb);
        if (v == 1) {
            uint256[3] memory idx = enc.slots(engine.snapshot(player));
            for (uint256 k; k < 3; k++) {
                vm.store(address(brains), _pslot(player, idx[k]), keccak256(abi.encode("w", salt, k)));
            }
        }
    }

    /// P3b L2: SWEEP every candidate state, keep the maximum. (The first version stopped at the first state that produced
    /// the outcome: Codex round 7 asked for the maximum over candidates.) Candidates = setups (8 fixed layouts + NRAND
    /// random ones) x notebook variants x legal moves x 12 block hashes. The minimum-call-gas search (about 20 probes) runs
    /// for every candidate whose gas used is within 3,000 of the largest seen so far.
    function _measure(uint256 k, Setup[] memory setups) internal returns (Res memory res) {
        uint256 bestUsed;
        for (uint256 si; si < setups.length; si++) {
            for (uint256 v; v < NVARIANT; v++) {
                uint256 snap0 = vm.snapshotState();
                _put(setups[si]);
                _variant(v, si);
                uint8 mask = game.legalMoves(player);
                for (uint8 mv; mv < 4; mv++) {
                    if ((mask >> mv) & 1 == 0) continue;
                    uint256 snap1 = vm.snapshotState();
                    bytes32 h = _hash(player, mv);
                    vm.prank(player);
                    game.commit(player, h);
                    for (uint8 g; g < 3; g++) {
                        vm.prank(player);
                        brains.think(player, g);
                    }
                    (, uint40 cb) = game.getCommit(player);
                    vm.roll(uint256(cb) + 2);
                    for (uint256 b; b < 12; b++) {
                        bytes32 bh = keccak256(abi.encode("bh", k, si, mv, b));
                        uint256 snap2 = vm.snapshotState();
                        (bool ok, uint256 used) = _revealOnce(mv, 30_000_000, bh, cb);
                        bool hit = ok && _is(k, setups[si].alert, setups[si].catches);
                        uint8 st = game.getRun(player).status;
                        vm.revertToState(snap2);
                        if (!hit) continue;
                        res.nHit++;
                        if (used > res.maxUsed) res.maxUsed = used;
                        if (used + 3000 < bestUsed) continue;
                        if (used > bestUsed) bestUsed = used;
                        uint256 mc = _minCall(k, mv, bh, cb, setups[si].alert, setups[si].catches, used);
                        // complete tx gas limit = min call gas + 21,000 (calldata gas is inside the call gas under --isolate); worst case adds
                        // 12 for a zero move byte and 12 per zero byte of the salt (the real salt is random)
                        uint256 tx_ = mc + 21_000 + (mv == 0 ? 12 : 0) + 12 * _zeroBytes(SALT);
                        if (tx_ > res.txLimit) {
                            res.used = used;
                            res.minCall = mc;
                            res.txLimit = tx_;
                            res.status = st;
                            res.si = si;
                            res.variant = uint8(v);
                            res.mv = mv;
                        }
                    }
                    vm.revertToState(snap1);
                }
                vm.revertToState(snap0);
            }
        }
        if (res.nHit == 0) revert(string.concat("no setup produced the outcome: ", names[k]));
    }

    function _s(uint8 room, uint8 opening, uint8 turn, uint8 catches, uint8 alert, uint8 p0, uint8 p1, uint8 p2)
        internal
        pure
        returns (Setup memory u)
    {
        u.room = room;
        u.opening = opening;
        u.turn = turn;
        u.catches = catches;
        u.alert = alert;
        u.pos = [p0, p1, p2];
    }

    function _layouts(uint8 room, uint8 opening, uint8 turn, uint8 catches, uint8 alert)
        internal
        pure
        returns (Setup[] memory u)
    {
        u = new Setup[](8);
        uint8[3][8] memory pp = [
            [uint8(8), 5, 3],
            [uint8(1), 1, 1],
            [uint8(1), 0, 3],
            [uint8(0), 1, 2],
            [uint8(2), 2, 2],
            [uint8(1), 2, 0],
            [uint8(6), 7, 1],
            [uint8(3), 3, 0]
        ];
        for (uint256 i; i < 8; i++) {
            u[i] = _s(room, opening, turn, catches, alert, pp[i][0], pp[i][1], pp[i][2]);
        }
    }

    /// NRAND pseudo-random setups for outcome k (deterministic): random guard positions, and the free fields of the outcome
    /// (room, opening, turn, alert, catches) drawn within what the outcome allows
    function _randSetups(uint256 k) internal pure returns (Setup[] memory u) {
        u = new Setup[](NRAND);
        for (uint256 i; i < NRAND; i++) {
            uint256 h = uint256(keccak256(abi.encode("p3b-setup", k, i)));
            uint8 room = k == 1 ? 6 : uint8((h >> 24) % 8); // rooms 0..7: a guard decision is only taken in a non-exit room (BadRoom above 7)
            uint8 opening = k == 1 ? 1 : uint8((h >> 32) & 1);
            uint8 turn = (k == 2 || k == 5) ? 23 : uint8(1 + (h >> 40) % 22);
            uint8 catches = (k == 2 || k == 3) ? 2 : (k == 6 ? uint8((h >> 48) % 2) : (k == 0 ? 0 : uint8((h >> 48) % 2)));
            uint8 alert = k == 4 ? 2 : uint8((h >> 56) % 3);
            u[i] = _s(room, opening, turn, catches, alert, uint8(h % 10), uint8((h >> 8) % 10), uint8((h >> 16) % 10));
        }
    }

    function _all(Setup[] memory a, Setup[] memory b) internal pure returns (Setup[] memory u) {
        u = new Setup[](a.length + b.length);
        for (uint256 i; i < a.length; i++) {
            u[i] = a[i];
        }
        for (uint256 i; i < b.length; i++) {
            u[a.length + i] = b[i];
        }
    }

    /// the candidate setups of outcome k: the 8 fixed layouts of the outcome's template, then NRAND random ones
    function _setupsFor(uint256 k) internal pure returns (Setup[] memory) {
        if (k == 0) return _all(_layouts(0, 0, 0, 0, 0), _randSetups(0));
        if (k == 1) return _all(_layouts(6, 1, 8, 0, 0), _randSetups(1));
        if (k == 2) return _all(_layouts(0, 0, 23, 2, 0), _randSetups(2));
        if (k == 3) return _all(_layouts(0, 0, 6, 2, 0), _randSetups(3));
        if (k == 4) return _all(_layouts(0, 0, 6, 0, 2), _randSetups(4));
        if (k == 5) return _all(_layouts(0, 0, 23, 0, 0), _randSetups(5));
        return _all(_layouts(0, 0, 6, 0, 0), _randSetups(6));
    }

    function _outcomes(uint16 edition, string memory tag) internal {
        ed = edition;
        vm.prank(player);
        game.startRun(address(0), 0, edition);
        Res[7] memory r;
        for (uint256 k; k < NOUTCOME; k++) {
            r[k] = _measure(k, _setupsFor(k));
        }
        string memory out = string.concat("reveal (", tag, ") per outcome, SWEEP MAXIMUM over all candidate states: gas used cold incl. intrinsic | min execution gas | complete tx gas limit (min call gas + 21000 + worst-case calldata adjustment) | candidates that hit | decided by (setup, notebook variant, move)\n");
        uint256 mx;
        for (uint256 k; k < NOUTCOME; k++) {
            out = string.concat(
                out, names[k], ": ", vm.toString(r[k].used), " | ", vm.toString(r[k].minCall), " | ",
                vm.toString(r[k].txLimit), " | hits ", vm.toString(r[k].nHit), " | (", vm.toString(r[k].si), ", ",
                vm.toString(uint256(r[k].variant)), ", ", vm.toString(uint256(r[k].mv)), ") max used ", vm.toString(r[k].maxUsed), "\n"
            );
            if (r[k].txLimit > mx) mx = r[k].txLimit;
        }
        out = string.concat(out, "max complete tx gas limit ", vm.toString(mx), "\n");
        console2.log(out);
        vm.writeFile(string.concat("test/fork/out/p3-reveal-", tag, ".txt"), out);
        // the client reveal gas limit (P3Consts.REVEAL_GAS_LIMIT) must cover the sweep maximum with a wide margin
        assertLe(mx, P3Consts.REVEAL_GAS_LIMIT * 9 / 10, "reveal sweep maximum above 90 percent of the client reveal gas limit");
    }


    // ---------------------------------------------------------------- one whole run (cold, per tx)

    function _runFull(uint16 edition, string memory tag) internal {
        vm.prank(player);
        uint256 g0 = gasleft();
        game.startRun(address(0), 0, edition);
        g0 = g0 - gasleft();
        uint256 sum = g0; // under --isolate a measured call already includes its intrinsic gas + calldata
        uint256 mxCommit;
        uint256 mxThink;
        uint256 mxReveal;
        uint256 turns;
        for (uint256 t; t < 40; t++) {
            if (game.getRun(player).status != R.ACTIVE) break;
            uint8 mask = game.legalMoves(player);
            uint8 mv;
            while ((mask >> mv) & 1 == 0) mv++;
            bytes32 h = _hash(player, mv);
            _cool();
            uint256 a = gasleft();
            vm.prank(player);
            game.commit(player, h);
            a = a - gasleft();
            if (a > mxCommit) mxCommit = a;
            sum += a;
            for (uint8 g; g < 3; g++) {
                _cool();
                a = gasleft();
                vm.prank(player);
                brains.think(player, g);
                a = a - gasleft();
                if (a > mxThink) mxThink = a;
                sum += a;
            }
            (, uint40 cb) = game.getCommit(player);
            vm.roll(uint256(cb) + 2);
            vm.setBlockhash(uint256(cb) + 1, keccak256(abi.encode("run", t)));
            _cool();
            a = gasleft();
            vm.prank(player);
            game.reveal(player, mv, SALT);
            a = a - gasleft();
            if (a > mxReveal) mxReveal = a;
            sum += a;
            turns++;
        }
        string memory s = string.concat(
            "full run (", tag, "): turns played ", vm.toString(turns), " final status ",
            vm.toString(uint256(game.getRun(player).status)), "\n sum of gas used (incl. intrinsic + calldata) over all txs ", vm.toString(sum),
            "\n max commit ", vm.toString(mxCommit), " max think (cold) ", vm.toString(mxThink), " max reveal ", vm.toString(mxReveal), "\n"
        );
        console2.log(s);
        vm.writeFile(string.concat("test/fork/out/p3-run-", tag, ".txt"), s);
    }

}

contract P3RevealForkTest is P3RevealBase {
    function test_revealPerOutcome_full() public {
        _outcomes(1, "full");
    }

    function test_revealPerOutcome_joint() public {
        _outcomes(2, "joint");
    }

    function test_run_full() public {
        _runFull(1, "full");
    }

    function test_run_joint() public {
        _runFull(2, "joint");
    }
}

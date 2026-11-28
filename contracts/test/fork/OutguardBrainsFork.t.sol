// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, Vm, console2} from "forge-std/Test.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {OutguardRules as R} from "../../src/OutguardRules.sol";
import {BrainM3L as B} from "../../src/BrainM3L.sol";
import {OutguardKernel} from "../../src/OutguardKernel.sol";
import {OutguardEngine} from "../../src/OutguardEngine.sol";
import {OutguardBrains} from "../../src/OutguardBrains.sol";
import {OutguardBribes} from "../../src/OutguardBribes.sol";
import {OutguardDeployer} from "../../src/OutguardDeployer.sol";
import {EncoderM3L} from "../../src/EncoderM3L.sol";
import {ChipCall} from "../../src/ChipCall.sol";
import {IGuardEncoder} from "../../src/IGuardEncoder.sol";
import {IOutguardEngine} from "../../src/IOutguardEngine.sol";
import {IRescueRun} from "../../src/IOutguardRescue.sol";
import {ridOf, turnOf, prevRun} from "../RunIdOf.sol";

interface IProcF {
    function tapeout(bytes calldata nl, uint32 nIn, uint32 nOut) external payable returns (uint256 id);
    function TAPEOUT_FEE() external view returns (uint256);
    function transistors() external view returns (address);
    function circuitInfo(uint256) external view returns (uint32, uint32, uint32, uint32);
    function eval(uint256, bytes calldata) external view returns (bytes memory);
}

interface ITransF {
    function BEM() external view returns (address);
    function mint(uint256, uint256) external;
}

interface IErcF {
    function approve(address, uint256) external returns (bool);
}

interface IBeaconF {
    function implementation() external view returns (address);
}

/// Kernel + Engine + Brains + Bribes (UUPS proxies, built by OutguardDeployer in ONE tx) on an X Layer mainnet fork with
/// the REAL TapeOut processor. STAND-IN: the real M3-L chip is taped out ONCE and the SAME chip (and the same EncoderM3L)
/// sits in all three guard slots of the one set (set 1 = chips edition 1). So the three guards answer alike on the same
/// state; they are not three differently trained chips. Fork block 76447400 (the stack.sh block).
///
/// Gas model: every measured call is made after `_cool()` (a fresh-tx model: the touched accounts are cold). "min" numbers
/// are the smallest gas LIMIT passed to the call, they EXCLUDE the 21,000 intrinsic gas and the calldata cost.
/// Coverage that replaces the deleted OutguardXG2 fork suite: all 1935 vectors on the real chip, mainnet pins, whole
/// runs on the real chip with every turn checked against the rules library + BrainM3L, the exact think gas edge through
/// the proxy, pin mismatch, and the six think / reveal failure behaviours.
contract OutguardBrainsForkTest is Test {
    using stdJson for string;

    IProcF constant PROC = IProcF(0x0f096F9669b082Df098Db16157Aeb848BD59d504);
    address constant BEACON = 0xf70d1ed4f62CF3780157B0b421b7E2F45bD0991C;
    address constant IMPL = 0x977f217887E085D298Cb3819cDAD5A0ee35F29B2;
    uint256 constant FORK_BLOCK = 76_447_400;
    /// EVAL_GAS: the most gas one eval took over all 1935 vectors was 9,475,114 (measured around the call). x 1.10 =
    /// 10,422,625, rounded up to 10,500,000.
    uint256 constant EVAL_GAS = 10_500_000;
    uint256 constant SETTLE_RESERVE = 700_000;
    bytes32 constant SALT = keccak256("salt");
    uint16 constant ED = 1; // the chips edition on set 1

    uint256 chipId;
    EncoderM3L enc;
    OutguardDeployer dep;
    OutguardKernel game;
    OutguardEngine engine;
    OutguardBrains brains;
    OutguardBribes bribes;
    OutguardDeployer.Impls impls;
    address player = address(0xBEEF);
    uint256 bhNo;

    function onERC1155Received(address, address, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC1155Received.selector;
    }

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC721Received.selector;
    }

    // ------------------------------------------------------------------ setup

    function setUp() public {
        vm.createSelectFork("xlayer", FORK_BLOCK);
        string memory c = vm.readFile("test/vectors/chip_M3-L_guard.json");
        vm.deal(address(this), 1 ether);
        ITransF t = ITransF(PROC.transistors());
        deal(t.BEM(), address(this), 1e9);
        IErcF(t.BEM()).approve(address(t), type(uint256).max);
        t.mint(0, c.readUint(".gates"));
        bytes memory nl = c.readBytes(".netlist");
        chipId = PROC.tapeout{value: PROC.TAPEOUT_FEE()}(nl, 186, 6);
        enc = new EncoderM3L();
        impls = OutguardDeployer.Impls(
            address(new OutguardKernel()),
            address(new OutguardEngine()),
            address(new OutguardBrains(address(PROC), BEACON, SETTLE_RESERVE)),
            address(new OutguardBribes())
        );
        OutguardDeployer.GuardSet[] memory sets = new OutguardDeployer.GuardSet[](1);
        sets[0].chipIds = [chipId, chipId, chipId];
        sets[0].encoders = [address(enc), address(enc), address(enc)];
        sets[0].evalGas = [EVAL_GAS, EVAL_GAS, EVAL_GAS];
        bytes32 nlh = keccak256(nl);
        sets[0].netlistHashes = [nlh, nlh, nlh];
        dep = new OutguardDeployer(impls, address(this), address(0x7EA5), 1e14, sets);
        game = OutguardKernel(dep.kernel());
        engine = OutguardEngine(dep.engine());
        brains = OutguardBrains(dep.brains());
        bribes = OutguardBribes(dep.bribes());
        game.acceptOwnership();
        engine.acceptOwnership();
        brains.acceptOwnership();
        bribes.acceptOwnership();
        game.setOpen(true); // the Deployer leaves the Kernel closed: owner accepted, now open
    }

    // ------------------------------------------------------------------ helpers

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
        vm.cool(IMPL);
    }

    function _start(address p) internal {
        vm.prank(p);
        game.startRun(address(0), 0, ED, prevRun(address(game)));
    }

    function _hash(address p, uint8 move) internal view returns (bytes32) {
        IRescueRun.Run memory r = game.getRun(p);
        return keccak256(abi.encode(p, r.runId, r.turn, move, SALT, block.chainid, address(game), game.runEdition(p)));
    }

    function _commit(address p, uint8 move) internal {
        bytes32 h = _hash(p, move);
        vm.prank(p);
        game.commit(p, h, ridOf(address(game), p), turnOf(address(game), p));
    }

    function _think(address p, uint8 g) internal {
        vm.prank(p);
        brains.think(p, g, ridOf(address(game), p), turnOf(address(game), p));
    }

    function _thinkAll(address p) internal {
        for (uint8 g; g < 3; g++) {
            _think(p, g);
        }
    }

    /// mine two blocks and give block commitBlock+1 a hash (a fork does not know the hash of a block it never saw)
    function _prepReveal(address p) internal returns (bytes32 bh) {
        (, uint40 cb) = game.getCommit(p);
        vm.roll(vm.getBlockNumber() + 2);
        bh = keccak256(abi.encode("bh", ++bhNo));
        vm.setBlockhash(uint256(cb) + 1, bh);
    }

    function _reveal(address p, uint8 move) internal returns (bytes32 bh) {
        bh = _prepReveal(p);
        vm.prank(p);
        game.reveal(p, move, SALT);
    }

    function _firstLegal(address p, uint256 k) internal view returns (uint8) {
        uint8 mask = game.legalMoves(p);
        uint8 n;
        for (uint8 m; m < 4; m++) {
            if ((mask >> m) & 1 == 1) n++;
        }
        uint256 want = k % n;
        for (uint8 m; m < 4; m++) {
            if ((mask >> m) & 1 == 1) {
                if (want == 0) return m;
                want--;
            }
        }
        revert("no legal move");
    }

    function _snap(address p) internal view returns (IOutguardEngine.Snapshot memory) {
        return engine.snapshot(p);
    }

    function _layout() internal view returns (bytes32) {
        return enc.layoutId();
    }

    /// the personal notebook of guard g as the (sparse) 7-word BrainM3L.Personal, only the words `st` touches filled
    function _personalFor(address p, uint8 g, R.State memory st) internal view returns (B.Personal memory pers) {
        uint256[3] memory sl = B.slots(st);
        for (uint256 k; k < 3; k++) {
            pers.w[sl[k]] = brains.personalWord(p, _layout(), sl[k]);
        }
    }

    /// the chip byte for guard g's CURRENT input, asked from the real processor directly
    function _chipByte(address p, uint8 g) internal view returns (uint8) {
        IOutguardEngine.Snapshot memory sn = _snap(p);
        uint256[3] memory nb = [sn.nb[0], sn.nb[1], sn.nb[2]];
        bytes memory input = B.features(sn.s, nb, _personalFor(p, g, sn.s));
        return uint8(PROC.eval(chipId, input)[0]);
    }

    function _persHash(address p) internal view returns (bytes32 h) {
        IOutguardEngine.Snapshot memory sn = _snap(p);
        uint256[3] memory sl = B.slots(sn.s);
        for (uint8 g; g < 3; g++) {
            for (uint256 k; k < 3; k++) {
                h = keccak256(abi.encode(h, brains.personalWord(p, _layout(), sl[k])));
            }
        }
    }

    function _runHash(address p) internal view returns (bytes32) {
        return keccak256(abi.encode(game.getRun(p)));
    }

    function _nbHash(address p) internal view returns (bytes32) {
        (uint256 a, uint256 b, uint256 c) = game.getNotebooks(p);
        return keccak256(abi.encode(a, b, c));
    }

    function _fcHash(address p) internal view returns (bytes32) {
        (uint8 mask, IOutguardEngine.Forecasts memory f) = brains.forecasts(p);
        return keccak256(abi.encode(mask, f));
    }

    // ------------------------------------------------------------------ the real chip: vectors, pins

    function test_chipMatchesAll1935Vectors() public {
        string memory j = vm.readFile("test/vectors/m3l.json");
        bytes[] memory ins = abi.decode(vm.parseJson(j, ".vectors[*].bits_packed"), (bytes[]));
        uint256[] memory outs = abi.decode(vm.parseJson(j, ".vectors[*].out"), (uint256[]));
        assertEq(ins.length, 1935, "vector count");
        uint256 maxGas;
        uint256 minGas = type(uint256).max;
        for (uint256 v; v < ins.length; v++) {
            uint256 g = gasleft();
            bytes memory o = PROC.eval(chipId, ins[v]);
            g -= gasleft();
            if (g > maxGas) maxGas = g;
            if (g < minGas) minGas = g;
            assertEq(o.length, 1, "answer length");
            assertEq(uint256(uint8(o[0])), outs[v], "chip byte != model byte");
        }
        console2.log("max eval gas (incl. caller overhead)", maxGas);
        console2.log("min eval gas", minGas);
        // EVAL_GAS has at least 10% headroom over the worst eval seen
        assertGe(EVAL_GAS, maxGas * 110 / 100, "EVAL_GAS below max x 1.10");
        // and is not wildly larger (at most 100k above max x 1.10)
        assertLt(EVAL_GAS, maxGas * 110 / 100 + 100_000, "EVAL_GAS more than 100k above max x 1.10");
    }

    /// The pins we baked in match what is live on X Layer today, and the deployed Brains proxy reports them.
    function test_mainnetPinsMatch() public view {
        assertEq(IBeaconF(BEACON).implementation(), IMPL, "beacon implementation moved");
        bytes32 slot = vm.load(address(PROC), 0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50);
        assertEq(address(uint160(uint256(slot))), BEACON, "processor is not a proxy of BEACON");
        assertGt(IMPL.code.length, 0, "implementation has no code");
        assertGt(BEACON.code.length, 0, "beacon has no code");
        // the Brains reached through its PROXY pins exactly those
        assertEq(brains.PROC(), address(PROC));
        assertEq(brains.BEACON(), BEACON);
        assertEq(brains.IMPL(), IMPL);
        assertEq(brains.PROC_CODEHASH(), address(PROC).codehash);
        assertEq(brains.BEACON_CODEHASH(), BEACON.codehash);
        assertEq(brains.IMPL_CODEHASH(), IMPL.codehash);
        assertEq(brains.SETTLE_RESERVE(), SETTLE_RESERVE);
    }

    function test_deployedSetMatchesTheTapedOutChip() public view {
        (bool open, OutguardBrains.GuardCfg[3] memory g) = brains.getSet(1);
        assertTrue(open);
        for (uint8 i; i < 3; i++) {
            assertEq(g[i].chipId, chipId);
            assertEq(g[i].nIn, 186);
            assertEq(g[i].gates, 4149);
            assertEq(g[i].encoder, address(enc));
            assertEq(g[i].evalGas, EVAL_GAS);
            assertEq(g[i].netlistHash, 0x7c81c8e9a1e346b70ee339d61dae2599669d8c3d32b23fb59bb3d8c61d7572b0);
        }
        assertEq(brains.gasFloor(1, 0), 11_200_200);
    }

    // ------------------------------------------------------------------ whole runs on the real chip

    /// Play whole runs through Kernel -> Engine -> Brains -> real chip: each guard's cached forecast equals the real
    /// chip's byte for the input BrainM3L builds from the state, every turn equals resolveWithChips with those bytes, and
    /// the personal notebooks equal BrainM3L.learn. Logs commit / think / reveal gas.
    /// commit with the live run / turn as the expected identity (own frame: test_gameOnRealChip is at the stack limit)
    function _commitH(address p, bytes32 h) internal {
        game.commit(p, h, ridOf(address(game), p), turnOf(address(game), p));
    }

    function test_gameOnRealChip() public {
        address p = player;
        assertEq(game.getEdition(ED).rulesVersion, game.RULES_VERSION_NO_AMBUSH(), "ED is the rules v3 (no-ambush) edition");
        _cool();
        uint256 g0 = gasleft();
        vm.prank(p);
        game.startRun(address(0), 0, ED, prevRun(address(game)));
        console2.log("startRun gas (cold)", g0 - gasleft());
        uint256 turns;
        uint256 maxReveal;
        uint256 firstReveal;
        uint256 firstThink;
        uint256 maxThink;
        uint256 commitGas;
        while (game.getRun(p).status == R.ACTIVE && turns < 30) {
            IRescueRun.Run memory r = game.getRun(p);
            IOutguardEngine.Snapshot memory before = _snap(p);
            R.State memory st0 = before.s;
            uint256[3] memory nb0 = [before.nb[0], before.nb[1], before.nb[2]];
            uint8 move = _firstLegal(p, turns * 5 + 1);
            uint256 cb = vm.getBlockNumber();
            bytes32 h = _hash(p, move);
            _cool();
            g0 = gasleft();
            vm.prank(p);
            _commitH(p, h);
            if (turns == 0) commitGas = g0 - gasleft();
            // the personal notebooks before the turn, per guard (the encoder reads these words)
            B.Personal[3] memory pers;
            for (uint8 g; g < 3; g++) {
                pers[g] = _personalFor(p, g, st0);
            }
            uint8[3] memory chipB;
            for (uint8 g; g < 3; g++) {
                chipB[g] = uint8(PROC.eval(chipId, B.features(st0, nb0, pers[g]))[0]);
                _cool();
                g0 = gasleft();
                _think(p, g);
                uint256 used = g0 - gasleft();
                if (turns == 0 && g == 0) firstThink = used;
                if (used > maxThink) maxThink = used;
            }
            (uint8 mask, IOutguardEngine.Forecasts memory f) = brains.forecasts(p);
            assertEq(mask, 7, "all three thought");
            for (uint8 g; g < 3; g++) {
                assertEq(f.top[g] | (f.second[g] << 2) | (f.conf[g] << 4), chipB[g], "cached forecast != the real chip's byte");
            }
            vm.roll(cb + 2);
            bytes32 bh = keccak256(abi.encode("bh", cb));
            vm.setBlockhash(cb + 1, bh);
            uint256 seed = uint256(keccak256(abi.encode(bh, p, r.runId, r.turn)));
            _cool();
            g0 = gasleft();
            vm.prank(p);
            game.reveal(p, move, SALT);
            uint256 used2 = g0 - gasleft();
            if (turns == 0) firstReveal = used2;
            if (used2 > maxReveal) maxReveal = used2;
            turns++;
            // the rules library with the chip bytes gives the same state and notebooks. Edition ED is rules v3 (no lockdown ambush,
            // OutguardDeployer), so the oracle is resolveModes(chips, Easy, nothing shown, noAmbush = true), not resolveWithChips (v2).
            uint256[3] memory nbIn = [nb0[0], nb0[1], nb0[2]];
            (R.State memory a2, uint256[3] memory nbA,,) = R.resolveModes(
                st0,
                nbIn,
                move,
                seed,
                true,
                [f.top[0], f.top[1], f.top[2]],
                [f.second[0], f.second[1], f.second[2]],
                [f.conf[0], f.conf[1], f.conf[2]],
                0,
                R.SHOWN_NONE,
                true
            );
            IOutguardEngine.Snapshot memory after_ = _snap(p);
            assertEq(keccak256(abi.encode(after_.s)), keccak256(abi.encode(a2)), "run != resolveModes(noAmbush)");
            for (uint256 k; k < 3; k++) {
                assertEq(after_.nb[k], nbA[k], "notebook");
            }
            // personal notebooks: BrainM3L.learn on the pre-turn state, per guard, only the three touched words
            uint256[3] memory sl = B.slots(st0);
            for (uint8 g; g < 3; g++) {
                B.Personal memory exp = B.learn(pers[g], st0, move);
                for (uint256 k; k < 3; k++) {
                    assertEq(brains.personalWord(p, _layout(), sl[k]), exp.w[sl[k]], "personal");
                }
            }
        }
        assertGe(turns, 5, "at least 5 full turns");
        console2.log("turns played", turns);
        console2.log("commit gas (first turn, cold)", commitGas);
        console2.log("think gas used, first (cold)", firstThink);
        console2.log("think gas used, max", maxThink);
        console2.log("reveal gas used, first turn (cold)", firstReveal);
        console2.log("reveal gas used, max", maxReveal);
        // a whole reveal (learn included) fits in the 3M limit the stack smoke uses
        assertLt(maxReveal, 3_000_000, "reveal above the 3M limit");
    }

    /// Real processor: a beacon that points elsewhere makes think revert with the named PinMismatch and change nothing.
    function test_realPinMismatch() public {
        address p = player;
        _start(p);
        _commit(p, 0);
        bytes32 fc = _fcHash(p);
        vm.mockCall(BEACON, abi.encodeWithSignature("implementation()"), abi.encode(address(0xBAD)));
        vm.expectRevert(ChipCall.PinMismatch.selector);
        _think(p, 0);
        vm.clearMockedCalls();
        assertEq(_fcHash(p), fc, "nothing cached");
        _think(p, 0); // the pins are back: it works
        (uint8 mask,) = brains.forecasts(p);
        assertEq(mask, 1);
    }

    // ------------------------------------------------------------------ gas per entrypoint (min limit that succeeds)

    function _probe(address target, address caller, bytes memory cd, uint256 gas_) internal returns (bool ok) {
        uint256 id = vm.snapshotState();
        _cool();
        vm.prank(caller);
        (ok,) = target.call{gas: gas_}(cd);
        vm.revertToState(id);
    }

    function _logMin(string memory name, address target, address caller, bytes memory cd) internal returns (uint256) {
        uint256 hi = 30_000_000;
        uint256 lo;
        assertTrue(_probe(target, caller, cd, hi), string.concat(name, ": succeeds with a generous budget"));
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            // "binary search for the smallest gas that succeeds" -> reads ok -> branch
            // -> ok at mid => answer <= mid (hi = mid) ; failed at mid => answer > mid (lo = mid)
            if (_probe(target, caller, cd, mid)) hi = mid;
            else lo = mid;
        }
        assertTrue(!_probe(target, caller, cd, hi - 1), string.concat(name, ": one gas less fails"));
        console2.log(string.concat("min gas limit ", name), hi);
        return hi;
    }

    function test_gasMinPerEntrypoint() public {
        _logMin("startRun", address(game), address(0xC0DE), abi.encodeWithSignature("startRun(address,uint40,uint16,uint32)", address(0), uint40(0), ED, uint32(0)));
        address p = player;
        _start(p);
        _logMin("commit", address(game), p, abi.encodeCall(OutguardKernel.commit, (p, _hash(p, 0), ridOf(address(game), p), turnOf(address(game), p))));
        _commit(p, 0);
        _thinkAll(p);
        _prepReveal(p);
        uint256 minReveal = _logMin("reveal_turn0", address(game), p, abi.encodeCall(OutguardKernel.reveal, (p, 0, SALT)));
        // reveal's own floor is below the 3M limit the stack smoke sets
        assertLt(minReveal, 3_000_000);
    }

    // ------------------------------------------------------------------ behaviour tests (real chip)

    function _wordFromEvents(Vm.Log[] memory logs) internal pure returns (uint8[3] memory byteOf, uint256 n) {
        bytes32 sig = OutguardBrains.Thought.selector;
        for (uint256 i; i < logs.length; i++) {
            // "keep only the Thought events" -> reads logs[i].topics[0] vs the event selector -> branch
            // -> a Thought log => used ; any other log => skipped
            if (logs[i].topics[0] != sig) continue;
            (, , uint8 g, uint8 top, uint8 second, uint8 conf) =
                abi.decode(logs[i].data, (uint32, uint8, uint8, uint8, uint8, uint8));
            byteOf[g] = top | (second << 2) | (conf << 4);
            n++;
        }
    }

    function _orderRun(address p, uint8[3] memory o) internal returns (uint8 mask, bytes32 fcH, uint8[3] memory ev) {
        vm.recordLogs();
        for (uint256 i; i < 3; i++) {
            _think(p, o[i]);
        }
        uint256 n;
        (ev, n) = _wordFromEvents(vm.getRecordedLogs());
        assertEq(n, 3, "three Thought events");
        (mask,) = brains.forecasts(p);
        fcH = _fcHash(p);
    }

    function _checkOrders(address p) internal {
        uint256 snap = vm.snapshotState();
        (uint8 mA, bytes32 hA, uint8[3] memory eA) = _orderRun(p, [uint8(0), 1, 2]);
        vm.revertToState(snap);
        (uint8 mB, bytes32 hB, uint8[3] memory eB) = _orderRun(p, [uint8(2), 0, 1]);
        vm.revertToState(snap);
        assertEq(hA, hB, "same cache content for 0,1,2 and 2,0,1");
        assertEq(mA, 7, "all three ready");
        assertEq(mB, 7, "all three ready");
        for (uint8 g; g < 3; g++) {
            assertEq(eA[g], eB[g], "same Thought bytes in both orders");
            assertEq(eA[g], _chipByte(p, g), "event byte == the real chip's byte");
        }
    }

    function test_a_orderIndependence_beforeAndAfterCommit() public {
        address p = player;
        _start(p);
        _checkOrders(p); // before the commit
        _commit(p, 0);
        _checkOrders(p); // after the commit
    }

    function test_b_failedThinkKeepsEarlierSlots_retrySameBytes() public {
        address p = player;
        _start(p);
        _commit(p, 0);
        _think(p, 0);
        bytes32 afterG0 = _fcHash(p);
        // refWord: what a clean think of guard 1 writes
        uint256 snap = vm.snapshotState();
        _think(p, 1);
        bytes32 refH = _fcHash(p);
        vm.revertToState(snap);
        assertEq(_fcHash(p), afterG0, "snapshot restored");

        // failure 1: too little gas -> ChipCall.InsufficientGas (the chip is never called)
        vm.prank(p);
        (bool ok, bytes memory ret) = address(brains).call{gas: 5_000_000}(abi.encodeCall(OutguardBrains.think, (p, 1, ridOf(address(game), p), turnOf(address(game), p))));
        assertTrue(!ok, "5M gas cannot think");
        assertEq(bytes4(ret), ChipCall.InsufficientGas.selector, "named InsufficientGas");
        assertEq(_fcHash(p), afterG0, "cache unchanged after InsufficientGas");

        // failure 2: the CPU reverts -> ChipUnavailable
        vm.mockCallRevert(address(PROC), abi.encodeWithSelector(IProcF.eval.selector), hex"c0ffee");
        vm.expectRevert(ChipCall.ChipUnavailable.selector);
        _think(p, 1);
        assertEq(_fcHash(p), afterG0, "cache unchanged after ChipUnavailable");
        (uint8 mask,) = brains.forecasts(p);
        assertEq(mask, 1, "guard 0 slot kept");
        vm.clearMockedCalls();

        // retry the same slot: succeeds, byte-identical to the clean think
        _think(p, 1);
        assertEq(_fcHash(p), refH, "retry writes the same bytes as a clean think");
        (mask,) = brains.forecasts(p);
        assertEq(mask, 3, "slots 0 and 1");
    }

    function test_c_forfeitClearsTheCache() public {
        address p = player;
        _start(p);
        _commit(p, 0);
        _think(p, 0);
        _think(p, 2);
        (uint8 m0,) = brains.forecasts(p);
        assertEq(m0, 5, "cache filled");
        (, uint40 cb) = game.getCommit(p);
        vm.roll(uint256(cb) + 201);
        game.forfeit(p, ridOf(address(game), p));
        assertEq(game.getRun(p).status, R.CAUGHT, "run caught");
        (uint8 mask,) = brains.forecasts(p);
        assertEq(mask, 0, "nothing thought");
    }

    function test_d_pinChangeBetweenThinks_noMixedVersionCache() public {
        address p = player;
        _start(p);
        _commit(p, 0);
        uint256 snap = vm.snapshotState();
        _thinkAll(p);
        bytes32 refH = _fcHash(p);
        vm.revertToState(snap);

        _think(p, 0);
        bytes32 afterG0 = _fcHash(p);
        bytes memory good = address(enc).code;
        vm.etch(address(enc), bytes.concat(good, hex"00")); // a different code hash at the same encoder address
        vm.expectRevert(ChipCall.PinMismatch.selector);
        _think(p, 1);
        vm.expectRevert(ChipCall.PinMismatch.selector);
        _think(p, 2);
        assertEq(_fcHash(p), afterG0, "only the slot thought before the change is in the cache");
        (uint8 mask,) = brains.forecasts(p);
        assertEq(mask, 1, "mask still 0b001");
        // back on the pinned code the turn completes, with the same cache as the all-original run
        vm.etch(address(enc), good);
        _think(p, 1);
        _think(p, 2);
        assertEq(_fcHash(p), refH, "no mixed-version cache");
    }

    function test_e_cpuDownAfterAllThree_revealStillWorks_personalUpdates() public {
        address p = player;
        _start(p);
        _commit(p, 0);
        _thinkAll(p);
        R.State memory st = _snap(p).s;
        B.Personal[3] memory pers;
        for (uint8 g; g < 3; g++) {
            pers[g] = _personalFor(p, g, st);
        }
        _prepReveal(p);
        // the CPU is gone: every call to it reverts
        bytes memory dead = hex"deadc0de";
        vm.mockCallRevert(address(PROC), bytes(""), dead);
        try PROC.eval(chipId, new bytes(24)) {
            fail("the mocked CPU must revert");
        } catch (bytes memory e) {
            assertEq(e, dead, "the CPU really is down");
        }
        vm.prank(p);
        game.reveal(p, 0, SALT);
        vm.clearMockedCalls();
        assertEq(game.getRun(p).turn, 1, "turn resolved with the CPU down");
        uint256[3] memory sl = B.slots(st);
        for (uint8 g; g < 3; g++) {
            B.Personal memory exp = B.learn(pers[g], st, 0);
            for (uint256 k; k < 3; k++) {
                assertEq(brains.personalWord(p, _layout(), sl[k]), exp.w[sl[k]], "personal equals BrainM3L.learn(before, state, move)");
            }
        }
    }

    function test_f_learnFailureRollsBackWholeReveal() public {
        address p = player;
        _start(p);
        _commit(p, 0);
        _thinkAll(p);
        _prepReveal(p);
        bytes32 runH = _runHash(p);
        bytes32 nbH = _nbHash(p);
        bytes32 persH = _persHash(p);
        bytes32 fcH = _fcHash(p);
        (bytes32 ch0, uint40 cb0) = game.getCommit(p);
        assertTrue(ch0 != bytes32(0), "a commit is pending");

        bytes memory data = abi.encodeWithSelector(bytes4(0xdeadbeef));
        vm.mockCallRevert(address(enc), abi.encodeWithSelector(IGuardEncoder.learn.selector), data);
        vm.expectRevert(data);
        vm.prank(p);
        game.reveal(p, 0, SALT);
        assertEq(_runHash(p), runH, "run unchanged");
        assertEq(_nbHash(p), nbH, "notebooks unchanged");
        assertEq(_persHash(p), persH, "personal unchanged");
        assertEq(_fcHash(p), fcH, "cache unchanged");
        (bytes32 ch1, uint40 cb1) = game.getCommit(p);
        assertEq(ch1, ch0, "commit hash unchanged");
        assertEq(cb1, cb0, "commit block unchanged");

        vm.clearMockedCalls();
        vm.prank(p);
        game.reveal(p, 0, SALT);
        assertEq(game.getRun(p).turn, 1, "reveal succeeds once the mock is gone");
        (uint8 mask,) = brains.forecasts(p);
        assertEq(mask, 0, "cache spent");
        assertTrue(_persHash(p) != persH, "personal updated");
    }

    // ------------------------------------------------------------------ exact think gas boundary through the proxy

    /// one cold think(p, g) with exactly `callerGas`, undone afterwards. Returns the call result and the readyMask the
    /// contract reports after the call.
    function _probeThink(address p, uint8 g, uint256 callerGas, bool undo)
        internal
        returns (bool ok, bytes memory ret, bytes32 fcAfter, uint8 mask)
    {
        uint256 id = vm.snapshotState();
        _cool();
        vm.prank(p);
        (ok, ret) = address(brains).call{gas: callerGas}(abi.encodeCall(OutguardBrains.think, (p, g, ridOf(address(game), p), turnOf(address(game), p))));
        fcAfter = _fcHash(p);
        (mask,) = brains.forecasts(p);
        if (undo) vm.revertToState(id);
    }

    function _isInsufficientGas(bool ok, bytes memory ret) internal pure returns (bool) {
        return !ok && ret.length == 68 && bytes4(ret) == ChipCall.InsufficientGas.selector;
    }

    /// "the real taped-out chip's think, reached through the Brains PROXY, has ONE gas edge: one gas below it the call stops
    /// with InsufficientGas and writes nothing, at it the chip answers and the cache bit is set" -> binary search of the
    /// caller budget per guard -> B succeeds + bit g set ; B-1 reverts InsufficientGas(need, have) + cache untouched ;
    /// retry at B succeeds. B is the tx gas LIMIT (entry budget), NOT the gas used on a receipt.
    function test_thinkExactBoundaryThroughProxy() public {
        for (uint8 g; g < 3; g++) {
            address p = address(uint160(0xB0B0 + g));
            _start(p);
            _commit(p, 0);
            bytes32 fcBefore = _fcHash(p);
            uint256 lo = 1_000_000;
            uint256 hi = 14_000_000;
            (bool ok,,,) = _probeThink(p, g, lo, true);
            assertTrue(!ok, "lo must fail");
            (ok,,,) = _probeThink(p, g, hi, true);
            assertTrue(ok, "hi must succeed");
            while (hi - lo > 1) {
                uint256 mid = (lo + hi) / 2;
                (ok,,,) = _probeThink(p, g, mid, true);
                // "binary search for the smallest caller budget that succeeds" -> reads ok -> branch
                // -> ok at mid => B <= mid (hi = mid) ; failed at mid => B > mid (lo = mid)
                if (ok) hi = mid;
                else lo = mid;
            }
            uint256 b = hi;
            bytes memory ret;
            bytes32 fcAt;
            uint8 mask;
            (ok, ret, fcAt, mask) = _probeThink(p, g, b, true);
            assertTrue(ok, "B succeeds");
            assertEq(uint256(mask), uint256(1) << g, "B: readyMask has exactly bit g");
            (ok, ret, fcAt, mask) = _probeThink(p, g, b - 1, true);
            assertTrue(_isInsufficientGas(ok, ret), "B-1: reverts with the named InsufficientGas");
            bytes memory tail = new bytes(64);
            for (uint256 k; k < 64; k++) {
                tail[k] = ret[k + 4];
            }
            (uint256 need, uint256 have) = abi.decode(tail, (uint256, uint256));
            assertEq(have, need - 1, "reported have is one below the floor");
            assertEq(uint256(mask), 0, "B-1: readyMask unchanged (0)");
            assertEq(fcAt, fcBefore, "B-1: cache unchanged");
            console2.log("guard", uint256(g));
            console2.log("  B (min caller gas through the proxy, think succeeds)", b);
            console2.log("  B-1 InsufficientGas need", need);
            console2.log("  B-1 InsufficientGas have", have);
            // retry with effects kept: B-1 fails and writes nothing, then B succeeds
            (ok,, fcAt,) = _probeThink(p, g, b - 1, false);
            assertTrue(!ok, "real B-1 call fails");
            assertEq(fcAt, fcBefore, "cache still unchanged after the failed call");
            (ok,,, mask) = _probeThink(p, g, b, false);
            assertTrue(ok, "retry at B succeeds");
            assertEq(uint256(mask), uint256(1) << g, "retry: bit g set");
            // (last on purpose: a direct call into `brains` from the test makes a later _cool() less cold, which moves the edge)
            assertEq(need, brains.gasFloor(1, g), "reported need is the floor");
        }
    }
}

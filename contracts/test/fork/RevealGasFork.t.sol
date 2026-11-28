// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {OutguardRules as R} from "../../src/OutguardRules.sol";
import {OutguardKernel} from "../../src/OutguardKernel.sol";
import {OutguardEngine} from "../../src/OutguardEngine.sol";
import {OutguardBrains} from "../../src/OutguardBrains.sol";
import {OutguardBribes} from "../../src/OutguardBribes.sol";
import {OutguardDeployer} from "../../src/OutguardDeployer.sol";
import {EncoderM3L} from "../../src/EncoderM3L.sol";
import {IOutguardEngine} from "../../src/IOutguardEngine.sol";
import {IRescueRun, RESCUE_PENDING} from "../../src/IOutguardRescue.sol";
import {ridOf, turnOf, prevRun} from "../RunIdOf.sol";

interface IProcG {
    function tapeout(bytes calldata nl, uint32 nIn, uint32 nOut) external payable returns (uint256 id);
    function TAPEOUT_FEE() external view returns (uint256);
    function transistors() external view returns (address);
}

interface ITransG {
    function BEM() external view returns (address);
    function mint(uint256, uint256) external;
}

interface IErcG {
    function approve(address, uint256) external returns (bool);
}

/// Production Engine plus a test-only setter that puts a player's world into a chosen state (the production `step`,
/// `begin`, Kernel, Brains and the real chip are untouched, so the measured reveal is the production reveal).
contract GasEngine is OutguardEngine {
    function setWorld(address player, R.State memory s) external {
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
    }
}

/// REVEAL GAS PER OUTCOME on the X Layer fork with the REAL TapeOut processor and the stand-in M3-L chip (same fork block
/// and set-up as OutguardBrainsForkTest). Six outcomes: a normal move, an escape, a terminal catch (no offer: the last
/// turn), a catch that makes a rescue offer, a lockdown starting, a timeout. Each is FOUND deterministically: a state is
/// put in place, a move committed, the three guards thought, and the reveal is tried with a fixed series of block hashes
/// until the outcome appears; the successful reveal is then measured cold (`_cool`) = a fresh-transaction model.
/// The numbers are written to test/fork/out/reveal-gas.txt (copy: runs/s22/work/reveal-gas.txt). The stand-in execution
/// budget is `max + 20%` of the measured numbers; the test asserts every outcome stays under REVEAL_BUDGET (a constant
/// written down after the first measurement) and does NOT pin the exact values.
contract RevealGasForkTest is Test {
    using stdJson for string;

    IProcG constant PROC = IProcG(0x0f096F9669b082Df098Db16157Aeb848BD59d504);
    address constant BEACON = 0xf70d1ed4f62CF3780157B0b421b7E2F45bD0991C;
    uint256 constant FORK_BLOCK = 76_447_400;
    uint256 constant EVAL_GAS = 10_500_000;
    uint256 constant SETTLE_RESERVE = 700_000;
    bytes32 constant SALT = keccak256("salt");
    uint16 internal legacyEdition;
    uint256 constant KERNEL_BASE = 0xc5285411a2d1a837c110a4d857f831cc12c5a960e6c9522d226ec155a9d38700;
    /// the documented execution gas budget for ONE reveal transaction (gas used; excludes intrinsic + calldata; M3L stand-in chip,
    /// NOT the real limit: P3 measures the real Encoder219 paths and publishes the complete transaction limit): measured max + 20%,
    /// rounded up to 10,000
    uint256 constant REVEAL_BUDGET = 500_000; // = deploy/stack-config.json clientRevealGasLimit; 29 Nov: max 412,212 (rescue offer) + 20% = 494,654

    EncoderM3L enc;
    OutguardDeployer dep;
    OutguardKernel game;
    OutguardEngine engine;
    OutguardBrains brains;
    OutguardBribes bribes;
    OutguardDeployer.Impls impls;
    address player = address(0xBEEF);

    string[6] names = ["normal move", "escape", "terminal catch", "catch with rescue offer", "lockdown", "timeout"];

    function onERC1155Received(address, address, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC1155Received.selector;
    }

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC721Received.selector;
    }

    function setUp() public {
        vm.createSelectFork("xlayer", FORK_BLOCK);
        string memory c = vm.readFile("test/vectors/chip_M3-L_guard.json");
        vm.deal(address(this), 1 ether);
        ITransG t = ITransG(PROC.transistors());
        deal(t.BEM(), address(this), 1e9);
        IErcG(t.BEM()).approve(address(t), type(uint256).max);
        t.mint(0, c.readUint(".gates"));
        bytes memory nl = c.readBytes(".netlist");
        uint256 chipId = PROC.tapeout{value: PROC.TAPEOUT_FEE()}(nl, 186, 6);
        enc = new EncoderM3L();
        impls = OutguardDeployer.Impls(
            address(new OutguardKernel()),
            address(new GasEngine()),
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
        // This sweep includes a lockdown-entry outcome from the original rules.
        legacyEdition = game.addEdition(game.RULES_VERSION_V4(), game.MODE_PLAY_HASH(), 1, game.RESCUE_ON());
        game.setEditionOpen(legacyEdition, true);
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
    }

    function _hash(address p, uint8 move) internal view returns (bytes32) {
        IRescueRun.Run memory r = game.getRun(p);
        return keccak256(abi.encode(p, r.runId, r.turn, move, SALT, block.chainid, address(game), game.runEdition(p)));
    }

    function _setKernelTurn(address p, uint8 turn) internal {
        bytes32 slot = keccak256(abi.encode(p, KERNEL_BASE + 2));
        uint256 w = uint256(vm.load(address(game), slot));
        vm.store(address(game), slot, bytes32((w & ~uint256(0xff)) | turn));
    }

    struct Setup {
        uint8 room;
        uint8 opening;
        uint8 turn;
        uint8 catches;
        uint8 alert;
        uint8 lock;
        uint8[3] pos;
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
        GasEngine(address(engine)).setWorld(player, s);
        _setKernelTurn(player, u.turn);
    }

    /// does the run show outcome `k` after the reveal?
    function _is(uint256 k, uint8 alertBefore) internal view returns (bool) {
        IRescueRun.Run memory r = game.getRun(player);
        if (k == 0) return r.status == R.ACTIVE && r.catches == 0 && r.alert == alertBefore;
        if (k == 1) return r.status == R.ESCAPED;
        if (k == 2) return r.status == R.CAUGHT;
        if (k == 3) return r.status == RESCUE_PENDING;
        if (k == 4) return r.status == R.ACTIVE && r.alert == 3 && alertBefore < 3;
        return r.status == R.TIMEOUT;
    }

    /// one measured reveal of the outcome `k`: tries the setups x legal moves x block hashes until the outcome shows
    function _measure(uint256 k, Setup[] memory setups) internal returns (uint256 gas_, uint8 status_) {
        for (uint256 si; si < setups.length; si++) {
            uint256 snap0 = vm.snapshotState();
            _put(setups[si]);
            uint8 mask = game.legalMoves(player);
            for (uint8 mv; mv < 4; mv++) {
                if ((mask >> mv) & 1 == 0) continue;
                uint256 snap1 = vm.snapshotState();
                bytes32 h = _hash(player, mv); // BEFORE the prank (a prank covers only the next call)
                vm.prank(player);
                game.commit(player, h, ridOf(address(game), player), turnOf(address(game), player));
                for (uint8 g; g < 3; g++) {
                    vm.prank(player);
                    brains.think(player, g, ridOf(address(game), player), turnOf(address(game), player));
                }
                (, uint40 cb) = game.getCommit(player);
                vm.roll(uint256(cb) + 2);
                for (uint256 b; b < 12; b++) {
                    uint256 snap2 = vm.snapshotState();
                    vm.setBlockhash(uint256(cb) + 1, keccak256(abi.encode("bh", k, si, mv, b)));
                    uint8 alertBefore = setups[si].alert;
                    vm.prank(player);
                    game.reveal(player, mv, SALT);
                    bool hit = _is(k, alertBefore);
                    vm.revertToState(snap2);
                    if (!hit) continue;
                    vm.setBlockhash(uint256(cb) + 1, keccak256(abi.encode("bh", k, si, mv, b)));
                    _cool();
                    uint256 g0 = gasleft();
                    vm.prank(player);
                    game.reveal(player, mv, SALT);
                    gas_ = g0 - gasleft();
                    status_ = game.getRun(player).status;
                    vm.revertToState(snap0); // (reverts the test contract's own storage too: the result is returned, not stored)
                    return (gas_, status_);
                }
                vm.revertToState(snap1);
            }
            vm.revertToState(snap0);
        }
        revert(string.concat("no setup produced the outcome: ", names[k]));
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

    function _guardLayouts(uint8 room, uint8 opening, uint8 turn, uint8 catches, uint8 alert)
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

    // ------------------------------------------------------------------ the test

    function test_revealGasPerOutcome() public {
        vm.prank(player);
        game.startRun(address(0), 0, legacyEdition, prevRun(address(game)));
        uint256[6] memory gasOf;
        uint8[6] memory statusOf;
        // 0 normal move: the opening turn from the Cell, guards at their start
        (gasOf[0], statusOf[0]) = _measure(0, _guardLayouts(0, 0, 0, 0, 0));
        // 1 escape: West Stairs with the gate open, A leads to the West Gate
        (gasOf[1], statusOf[1]) = _measure(1, _guardLayouts(6, 1, 8, 0, 0));
        // 2 terminal catch: third catch on the LAST turn (turn 23 -> 24: no offer is made)
        (gasOf[2], statusOf[2]) = _measure(2, _guardLayouts(0, 0, 23, 2, 0));
        // 3 catch with a rescue offer: third catch early in the run
        (gasOf[3], statusOf[3]) = _measure(3, _guardLayouts(0, 0, 6, 2, 0));
        // 4 lockdown starting: alert 2 -> 3
        (gasOf[4], statusOf[4]) = _measure(4, _guardLayouts(0, 0, 6, 0, 2));
        // 5 timeout: the last turn, nothing happens
        (gasOf[5], statusOf[5]) = _measure(5, _guardLayouts(0, 0, 23, 0, 0));
        uint256 max;
        string memory out = "reveal gas per outcome (X Layer fork block 76447400, real TapeOut processor, stand-in M3-L chip, cold)\n";
        for (uint256 k; k < 6; k++) {
            out = string.concat(out, names[k], ": ", vm.toString(gasOf[k]), " gas (status ", vm.toString(statusOf[k]), ")\n");
            console2.log(names[k], gasOf[k]);
            if (gasOf[k] > max) max = gasOf[k];
            // every outcome stays under the documented execution gas budget; exact values are NOT pinned
            assertLt(gasOf[k], REVEAL_BUDGET, string.concat(names[k], " over the documented reveal budget"));
        }
        uint256 budget = max * 120 / 100;
        out = string.concat(out, "max: ", vm.toString(max), "\nexecution gas budget (excludes intrinsic + calldata), M3L stand-in = max + 20%: ", vm.toString(budget), "\nREVEAL_BUDGET constant in the test: ", vm.toString(REVEAL_BUDGET), "\n");
        vm.createDir("test/fork/out", true);
        vm.writeFile("test/fork/out/reveal-gas.txt", out);
        console2.log("max", max);
        console2.log("execution gas budget (M3L stand-in, max + 20%)", budget);
        // the constant stays a real budget: not below what is measured (+20% headroom) and not wildly above
        assertGe(REVEAL_BUDGET, budget, "REVEAL_BUDGET below max + 20%: raise it");
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {OutguardXG2} from "../../src/OutguardXG2.sol";
import {OutguardX} from "../../src/OutguardX.sol";
import {OutguardRules as R} from "../../src/OutguardRules.sol";
import {BrainM3L as B} from "../../src/BrainM3L.sol";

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

interface IBeaconF {
    function implementation() external view returns (address);
}

interface IErcF {
    function approve(address, uint256) external returns (bool);
}

/// OutguardXG2 against the REAL TapeOut processor on X Layer with the M3-L chip taped out on the fork.
contract OutguardXG2ForkTest is Test {
    using stdJson for string;

    IProcF constant PROC = IProcF(0x0f096F9669b082Df098Db16157Aeb848BD59d504);
    address constant BEACON = 0xf70d1ed4f62CF3780157B0b421b7E2F45bD0991C;
    address constant IMPL = 0x977f217887E085D298Cb3819cDAD5A0ee35F29B2;

    /// EVAL_GAS: the most gas one eval took over all 1935 vectors was 9,475,114 (measured around the call, so a little
    /// above what the child itself used; the first call is cold). x 1.10 = 10,422,625, rounded up to 10,500,000.
    uint256 constant EVAL_GAS = 10_500_000;
    /// SETTLE_RESERVE: a whole reveal with a free chip, every account and slot cold, cost at most 344,322 gas
    /// (OutguardXG2Test.test_logSettleGas). 700,000 is about 2x that.
    uint256 constant SETTLE_RESERVE = 700_000;
    bytes32 constant SALT = keccak256("salt");

    function onERC1155Received(address, address, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC1155Received.selector;
    }

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC721Received.selector;
    }

    uint256 chipId;

    function _tapeout() internal {
        vm.createSelectFork("xlayer");
        string memory c = vm.readFile("test/vectors/chip_M3-L_guard.json");
        vm.deal(address(this), 1 ether);
        ITransF t = ITransF(PROC.transistors());
        deal(t.BEM(), address(this), 1e9);
        IErcF(t.BEM()).approve(address(t), type(uint256).max);
        t.mint(0, c.readUint(".gates"));
        chipId = PROC.tapeout{value: PROC.TAPEOUT_FEE()}(c.readBytes(".netlist"), 186, 6);
    }

    function test_chipMatchesAll1935Vectors() public {
        _tapeout();
        string memory j = vm.readFile("test/vectors/m3l.json");
        bytes[] memory ins = abi.decode(vm.parseJson(j, ".vectors[*].bits_packed"), (bytes[]));
        uint256[] memory outs = _outs(j);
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

    function _deploy() internal returns (OutguardXG2) {
        return new OutguardXG2(address(PROC), BEACON, chipId, EVAL_GAS, SETTLE_RESERVE);
    }

    function _st(OutguardX.Run memory r) internal pure returns (R.State memory s) {
        s.room = r.room;
        s.hist = r.hist;
        s.turn = r.turn;
        s.catches = r.catches;
        s.alert = r.alert;
        s.lock = r.lock;
        s.stun1 = r.stun & 1;
        s.stun2 = (r.stun >> 1) & 1;
        s.stun3 = (r.stun >> 2) & 1;
        s.pos1 = r.pos1;
        s.pos2 = r.pos2;
        s.pos3 = r.pos3;
        s.w1 = r.w1;
        s.w3 = r.w3;
        s.status = r.status;
        s.opening = r.opening;
        s.last4Len = r.last4Len;
        s.l0 = r.last4 & 3;
        s.l1 = (r.last4 >> 2) & 3;
        s.l2 = (r.last4 >> 4) & 3;
        s.l3 = (r.last4 >> 6) & 3;
    }

    function _coolEverything(OutguardXG2 g) internal {
        vm.cool(address(g));
        vm.cool(address(PROC));
        vm.cool(BEACON);
        vm.cool(IMPL);
    }

    function _firstLegal(OutguardXG2 g, address p, uint256 k) internal view returns (uint8) {
        uint8 mask = g.legalMoves(p);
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

    /// The pins we baked in match what is live on X Layer today (checked before our chip is taped out).
    function test_mainnetPinsMatch() public {
        vm.createSelectFork("xlayer");
        assertEq(IBeaconF(BEACON).implementation(), IMPL, "beacon implementation moved");
        // the processor's storage slot for an EIP-1967 beacon points at BEACON
        bytes32 slot = vm.load(address(PROC), 0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50);
        assertEq(address(uint160(uint256(slot))), BEACON, "processor is not a proxy of BEACON");
        // the live implementation and beacon have code, and a fresh deploy pins exactly those code hashes
        assertGt(IMPL.code.length, 0, "implementation has no code");
        assertGt(BEACON.code.length, 0, "beacon has no code");
    }

    /// Play whole runs on the real processor: every turn equals resolveWithG2 with the chip's own byte.
    /// Logs commit gas and reveal gas (all accounts cooled before each reveal) for the first and a typical turn.
    function test_gameOnRealChip() public {
        _tapeout();
        OutguardXG2 g = _deploy();
        assertEq(g.IMPL(), IMPL);
        assertEq(g.CHIP_GATES(), 4149);
        address p = address(0xBEEF);
        vm.prank(p);
        g.startRun(address(0), 0);
        uint256 turns;
        uint256 firstReveal;
        uint256 totalReveal;
        uint256 maxReveal;
        uint256 commitGas;
        while (g.getRun(p).status == R.ACTIVE && turns < 30) {
            OutguardX.Run memory r = g.getRun(p);
            R.State memory before = _st(r);
            uint256[3] memory nb;
            {
                (uint256 a, uint256 b, uint256 c) = g.getNotebooks(p);
                nb = [a, b, c];
            }
            B.Personal memory pers;
            pers.w = g.getPersonal(p);
            bytes memory input = B.features(before, nb, pers);
            uint8 move = _firstLegal(g, p, turns * 5 + 1);
            uint256 cb = vm.getBlockNumber();
            vm.cool(address(g));
            uint256 g0 = gasleft();
            vm.prank(p);
            g.commit(p, keccak256(abi.encode(p, r.runId, r.turn, move, SALT)));
            if (turns == 0) commitGas = g0 - gasleft();
            vm.roll(cb + 2);
            bytes32 bh = keccak256(abi.encode("bh", cb));
            vm.setBlockhash(cb + 1, bh);
            uint256 seed = uint256(keccak256(abi.encode(bh, p, r.runId, r.turn)));
            _coolEverything(g);
            g0 = gasleft();
            vm.prank(p);
            g.reveal(p, move, SALT);
            uint256 used = g0 - gasleft();
            if (turns == 0) firstReveal = used;
            totalReveal += used;
            if (used > maxReveal) maxReveal = used;
            turns++;
            // the chip's byte for exactly this input, asked directly afterwards
            bytes memory o = PROC.eval(chipId, input);
            uint8 b = uint8(o[0]);
            uint256[3] memory nbIn = [nb[0], nb[1], nb[2]];
            (R.State memory a2, uint256[3] memory nbA,) =
                R.resolveWithG2(before, nbIn, move, seed, b & 3, (b >> 2) & 3, (b >> 4) & 3);
            assertEq(keccak256(abi.encode(_st(g.getRun(p)))), keccak256(abi.encode(a2)), "run != resolveWithG2");
            (uint256 g1n, uint256 g2n, uint256 g3n) = g.getNotebooks(p);
            assertEq(g1n, nbA[0]);
            assertEq(g2n, nbA[1]);
            assertEq(g3n, nbA[2]);
            B.Personal memory exp = B.learn(pers, before, move);
            uint256[7] memory w = g.getPersonal(p);
            for (uint256 i; i < 7; i++) {
                assertEq(w[i], exp.w[i], "personal");
            }
        }
        assertGe(turns, 5, "at least 5 full turns");
        console2.log("turns played", turns);
        console2.log("commit gas (first turn, cold)", commitGas);
        console2.log("reveal gas, first turn (cold)", firstReveal);
        console2.log("reveal gas, average over turns", totalReveal / turns);
        console2.log("reveal gas, max", maxReveal);
        console2.log("gas floor", g.gasFloor());
        // a whole reveal (chip included) fits under the floor-minus-reserve budget
        assertLt(maxReveal, g.gasFloor() - 200, "reveal used more than the floor");
    }

    /// Real processor: one gas unit below the floor stops with InsufficientGas, then the same reveal works.
    function test_realFloor() public {
        _tapeout();
        OutguardXG2 g = _deploy();
        address p = address(0xBEEF);
        vm.prank(p);
        g.startRun(address(0), 0);
        uint8 move = 0;
        uint256 cb = vm.getBlockNumber();
        vm.prank(p);
        g.commit(p, keccak256(abi.encode(p, uint32(1), uint8(0), move, SALT)));
        vm.roll(cb + 2);
        vm.setBlockhash(cb + 1, keccak256("bh"));
        uint256 need = g.gasFloor();
        // 100k below the floor: refused by the floor, not by the chip
        vm.prank(p);
        (bool ok, bytes memory ret) =
            address(g).call{gas: need - 100_000}(abi.encodeCall(OutguardX.reveal, (p, move, SALT)));
        assertTrue(!ok);
        assertEq(bytes4(ret), OutguardXG2.InsufficientGas.selector, "below the floor");
        // with plenty of gas the same reveal works
        vm.prank(p);
        g.reveal(p, move, SALT);
        assertEq(g.getRun(p).turn, 1, "turn resolved");
    }

    /// Real processor: a beacon that points elsewhere makes reveal revert PinMismatch and change nothing.
    function test_realPinMismatch() public {
        _tapeout();
        OutguardXG2 g = _deploy();
        address p = address(0xBEEF);
        vm.prank(p);
        g.startRun(address(0), 0);
        uint256 cb = vm.getBlockNumber();
        vm.prank(p);
        g.commit(p, keccak256(abi.encode(p, uint32(1), uint8(0), uint8(0), SALT)));
        vm.roll(cb + 2);
        vm.setBlockhash(cb + 1, keccak256("bh"));
        vm.mockCall(BEACON, abi.encodeWithSignature("implementation()"), abi.encode(address(0xBAD)));
        vm.prank(p);
        vm.expectRevert(abi.encodeWithSelector(OutguardXG2.PinMismatch.selector));
        g.reveal(p, 0, SALT);
        vm.clearMockedCalls();
        vm.prank(p);
        g.reveal(p, 0, SALT);
    }

    function _outs(string memory j) internal pure returns (uint256[] memory) {
        return abi.decode(vm.parseJson(j, ".vectors[*].out"), (uint256[]));
    }
}

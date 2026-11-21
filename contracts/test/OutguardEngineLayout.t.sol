// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {OutguardEngine} from "../src/OutguardEngine.sol";
import {IOutguardEngine} from "../src/IOutguardEngine.sol";

/// S6c C3 + C6: the Engine's ERC-7201 storage layout is APPEND-ONLY since 76fb879 (S6b).
/// GOLDEN_* words were captured by running the SAME Easy scenario on the 76fb879 build (scratch copy, 4-arg begin); on the new build the
/// raw slots must be bit-identical (World byte 31 = playMode is 0 for Easy, the legacy notebook mappings are untouched).
/// The appended fields are pinned by raw slot position: nbPlay = base+4, prevSeed = base+5, World.playMode = byte 31 of the world word.
contract OutguardEngineLayoutTest is Test {
    bytes32 internal constant BASE = 0xe9a90263238fa7a85f776beaec685b28a00b6f8d89e205836565944578943d00;

    // ---- captured on 76fb879 (see runs/s23/work/build-s6c-report.txt)
    bytes32 internal constant GOLDEN_WORLD_AFTER_BEGIN =
        0x0000000001000000070100030000000000000000010103050800000000000f00;
    bytes32 internal constant GOLDEN_WORLD_AFTER_3 =
        0x0000000004000000070100030003000000030000030405070700000101030001;
    bytes32 internal constant GOLDEN_NBG2 =
        0x0000000000000000000000000000000000000000000000000000000101000001;
    bytes32 internal constant GOLDEN_NBG1G3 =
        0x0000000000000000000000000100000201000001000000000000000000000001;

    OutguardEngine internal eng;
    address internal player = address(0xBEEF);
    IOutguardEngine.Forecasts internal none;

    function setUp() public {
        address impl = address(new OutguardEngine());
        eng = OutguardEngine(
            address(new ERC1967Proxy(impl, abi.encodeCall(OutguardEngine.initialize, (address(this), address(this)))))
        );
    }

    // ---- raw slot helpers
    function _world(address p) internal view returns (bytes32) {
        return vm.load(address(eng), keccak256(abi.encode(p, uint256(BASE) + 1)));
    }

    function _legacyG2(address p) internal view returns (bytes32) {
        return vm.load(address(eng), keccak256(abi.encode(p, uint256(BASE) + 2)));
    }

    function _legacyG1G3(address p) internal view returns (bytes32) {
        return vm.load(address(eng), keccak256(abi.encode(p, uint256(BASE) + 3)));
    }

    function _recSlot(address p, uint8 pm) internal pure returns (uint256) {
        uint256 inner = uint256(keccak256(abi.encode(p, uint256(BASE) + 4)));
        return uint256(keccak256(abi.encode(uint256(pm), inner)));
    }

    function _prevSeed(address p) internal view returns (uint256) {
        return uint256(vm.load(address(eng), keccak256(abi.encode(p, uint256(BASE) + 5))));
    }

    function _first(uint8 mask) internal pure returns (uint8 m) {
        while ((mask >> m) & 1 == 0) m++;
    }

    function _play(address p, uint256 n, uint256 tag) internal {
        for (uint256 t; t < n; t++) {
            uint8 mk = eng.legalMoves(p);
            if (mk == 0) break;
            eng.step(p, _first(mk), uint256(keccak256(abi.encode("g", tag, t))), none);
        }
    }

    // ------------------------------------------------------------------ C3: append-only vs 76fb879

    /// the Easy scenario's raw words equal the ones recorded on 76fb879
    function test_C3_easyRawWordsEqual76fb879() public {
        eng.begin(player, 7, 3, 0, 0);
        bytes32 w0 = _world(player);
        _play(player, 3, 0);
        bytes32 w3 = _world(player);
        assertEq(w0, GOLDEN_WORLD_AFTER_BEGIN, "world word after begin (C3: layout moved?)");
        assertEq(w3, GOLDEN_WORLD_AFTER_3, "world word after 3 steps (C3)");
        assertEq(_legacyG2(player), GOLDEN_NBG2, "legacy nbG2 word (C3)");
        assertEq(_legacyG1G3(player), GOLDEN_NBG1G3, "legacy nbG1G3 word (C3)");
        assertEq(uint256(w3) >> 248, 0, "Easy: World byte 31 (playMode) is 0");
    }

    /// the appended fields sit exactly at the pinned positions; Easy writes none of them; Medium and Hard do not touch the legacy mappings
    function test_C3_appendedFieldPositions() public {
        // Easy: no record, no prevSeed
        eng.begin(player, 1, 0, 0, 0);
        _play(player, 2, 1);
        assertEq(uint256(vm.load(address(eng), bytes32(_recSlot(player, 0) + 1))), 0, "Easy has no epoch record (nbPlay[0].g1g3rec)");
        assertEq(uint256(vm.load(address(eng), bytes32(_recSlot(player, 0)))), 0, "Easy has no epoch record (nbPlay[0].g2)");
        assertEq(_prevSeed(player), 0, "Easy stores no prevSeed");

        // Medium
        address pm = address(0xCAFE);
        eng.begin(pm, 3, 0, 0, 1);
        assertEq(uint256(_world(pm)) >> 248, 1, "World byte 31 = playMode 1");
        assertEq(uint256(vm.load(address(eng), bytes32(_recSlot(pm, 1) + 1))) >> 192, 1, "epoch @192 of nbPlay[1].g1g3rec, lastEpoch 0");
        uint256 sd = uint256(keccak256("seed-m"));
        eng.step(pm, _first(eng.legalMoves(pm)), sd, none);
        uint256 rec = uint256(vm.load(address(eng), bytes32(_recSlot(pm, 1) + 1)));
        assertEq(uint32(rec >> 160), 1, "lastEpoch stamped @160");
        assertEq(uint32(rec >> 192), 1, "epoch @192");
        assertEq(rec >> 224, 0, "bits 224.. never used");
        assertEq(_prevSeed(pm), sd, "Medium prevSeed = base+5");
        assertEq(uint256(_legacyG1G3(pm)), 0, "Medium leaves legacy nbG1G3");
        assertEq(uint256(_legacyG2(pm)), 0, "Medium leaves legacy nbG2");

        // Hard
        address ph = address(0xD00D);
        eng.begin(ph, 3, 0, 0, 2);
        assertEq(uint256(_world(ph)) >> 248, 2, "World byte 31 = playMode 2");
        eng.step(ph, _first(eng.legalMoves(ph)), sd, none);
        assertEq(uint32(uint256(vm.load(address(eng), bytes32(_recSlot(ph, 2) + 1))) >> 192), 1, "Hard epoch in nbPlay[2]");
        assertEq(_prevSeed(ph), 0, "Hard stores no prevSeed");
        assertEq(uint256(vm.load(address(eng), bytes32(_recSlot(ph, 1) + 1))), 0, "Hard leaves nbPlay[1]");
    }

    /// BASE is the documented ERC-7201 slot: kernel at base+0
    function test_C3_kernelSlotAndBase() public view {
        bytes32 slot = keccak256(abi.encode(uint256(keccak256("outguardx.engine.v1")) - 1)) & ~bytes32(uint256(0xff));
        assertEq(slot, BASE, "namespace slot");
        assertEq(address(uint160(uint256(vm.load(address(eng), BASE)))), address(this), "kernel at base+0");
    }

    // ------------------------------------------------------------------ C6: Easy gas (logged; compared with 76fb879 by the report)

    function _gas(uint8 pm) internal {
        address p = address(uint160(0xF000 + pm));
        uint256 g0 = gasleft();
        eng.begin(p, 7, 3, 0, pm);
        uint256 gBegin = g0 - gasleft();
        uint256 gSteps;
        for (uint256 t; t < 8; t++) {
            uint8 mk = eng.legalMoves(p);
            if (mk == 0) break;
            uint256 s0 = gasleft();
            eng.step(p, _first(mk), uint256(keccak256(abi.encode("gas", t))), none);
            gSteps += s0 - gasleft();
        }
        console2.log("GAS playMode", pm);
        console2.log("  begin", gBegin);
        console2.log("  step x8", gSteps);
    }

    function test_C6_gasEasy() public {
        _gas(0);
    }

    function test_C6_gasMedium() public {
        _gas(1);
    }

    function test_C6_gasHard() public {
        _gas(2);
    }
}

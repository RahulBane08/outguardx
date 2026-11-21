// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {BrainIO} from "../../src/BrainIO.sol";

interface IProc {
    function tapeout(bytes calldata nl, uint32 nIn, uint32 nOut) external payable returns (uint256 id);
    function TAPEOUT_FEE() external view returns (uint256);
    function transistors() external view returns (address);
    function eval(uint256, bytes calldata) external view returns (bytes memory);
}

interface ITransistors {
    function BEM() external view returns (address);
    function mint(uint256, uint256) external;
}

interface IERC20Min {
    function approve(address, uint256) external returns (bool);
}

contract BrainTapeoutTest is Test {
    using stdJson for string;
    IProc constant PROC = IProc(0x0f096F9669b082Df098Db16157Aeb848BD59d504);

    function onERC1155Received(address, address, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC1155Received.selector;
    }

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC721Received.selector;
    }

    string json;

    function _load() internal {
        json = vm.readFile("test/vectors/brain_vectors.json");
    }

    function _tapeout(bytes memory nl) internal returns (uint256 id) {
        vm.createSelectFork("xlayer", 76_447_400);
        vm.deal(address(this), 1 ether);
        ITransistors t = ITransistors(PROC.transistors());
        deal(t.BEM(), address(this), 1e9);
        IERC20Min(t.BEM()).approve(address(t), type(uint256).max);
        t.mint(0, json.readUint(".gates"));
        id = PROC.tapeout{value: PROC.TAPEOUT_FEE()}(nl, 136, 6);
    }

    function _mismatches(uint256 id) internal view returns (uint256 bad, uint256 n) {
        bytes[] memory ins = json.readBytesArray(".inputs");
        uint256[] memory outs = json.readUintArray(".outputs");
        n = ins.length;
        for (uint256 v; v < n; v++) {
            bytes memory o = PROC.eval(id, ins[v]);
            if (uint8(o[0]) != outs[v]) bad++;
        }
    }

    function test_allVectorsMatch() public {
        _load();
        uint256 id = _tapeout(json.readBytes(".netlist"));
        bytes[] memory ins = json.readBytesArray(".inputs");
        uint256[] memory outs = json.readUintArray(".outputs");
        // there is at least one vector to check
        assertGt(ins.length, 0, "no vectors");
        for (uint256 v; v < ins.length; v++) {
            bytes memory o = PROC.eval(id, ins[v]);
            // the chip's first output byte equals the model's expected byte for vector v
            assertEq(uint256(uint8(o[0])), outs[v], "chip answer byte != model answer byte");
        }
        console2.log("vectors matched", ins.length);
    }

    function test_gasOfOneEval() public {
        _load();
        uint256 id = _tapeout(json.readBytes(".netlist"));
        bytes[] memory ins = json.readBytesArray(".inputs");
        uint256 g = gasleft();
        PROC.eval(id, ins[0]);
        g -= gasleft();
        console2.log("gas of one eval", g);
        // one eval cost something (the call really ran)
        assertGt(g, 0);
    }

    /// Flip: first 2-input gate from the end (inputs differ) gets input A replaced by constant-0 signal 0.
    function _flipped() internal view returns (bytes memory nl, uint256 gateIdx) {
        nl = json.readBytes(".netlist");
        for (uint256 g = nl.length / 7; g > 0; g--) {
            uint256 k = (g - 1) * 7;
            uint256 a = (uint256(uint8(nl[k + 1])) << 16) | (uint256(uint8(nl[k + 2])) << 8) | uint8(nl[k + 3]);
            uint256 b = (uint256(uint8(nl[k + 4])) << 16) | (uint256(uint8(nl[k + 5])) << 8) | uint8(nl[k + 6]);
            // this gate's two input signals differ and A is not already signal 0
            if (a != b && a != 0) {
                nl[k + 1] = 0;
                nl[k + 2] = 0;
                nl[k + 3] = 0;
                return (nl, g - 1);
            }
        }
        revert("no 2-input gate");
    }

    function test_flippedGateMismatches() public {
        _load();
        (bytes memory nl, uint256 gi) = _flipped();
        uint256 id = _tapeout(nl);
        (uint256 bad, uint256 n) = _mismatches(id);
        console2.log("flipped gate", gi);
        console2.log("mismatching vectors", bad, "of", n);
        // at least one vector disagrees with the model after the flip
        assertGe(bad, 1, "flipped chip still matches model");
    }

    // ---------- packing (no fork) ----------
    function test_packLittleEndian() public pure {
        bytes memory p = BrainIO.pack(0x0102030405060708090a0b0c0d0e0f10, 5, 9);
        // pack emits counter bytes lowest-first then hist|mask<<4, not abi.encodePacked big-endian order
        assertEq(p, hex"100f0e0d0c0b0a09080706050403020195", "pack is not little-endian");
    }

    function test_packRoundTripsJsonVectors() public {
        _load();
        bytes[] memory ins = json.readBytesArray(".inputs");
        for (uint256 v; v < ins.length; v += 37) {
            bytes memory raw = ins[v];
            uint128 counters;
            for (uint256 i; i < 16; i++) {
                counters |= uint128(uint8(raw[i])) << (8 * i);
            }
            uint8 hist = uint8(raw[16]) & 0x0f;
            uint8 mask = uint8(raw[16]) >> 4;
            // repacking the unpacked fields reproduces the original 17 bytes exactly
            assertEq(BrainIO.pack(counters, hist, mask), raw, "pack(unpack(x)) != x");
        }
    }

    function _decode(bytes memory b) external pure returns (uint8, uint8, uint8) {
        return BrainIO.decode(b);
    }

    function _pack(uint128 c, uint8 h, uint8 m) external pure returns (bytes memory) {
        return BrainIO.pack(c, h, m);
    }

    function test_decodeFields() public view {
        // byte 0b00_10_01_11 -> top=3, second=1, conf=2
        (uint8 t, uint8 s, uint8 c) = this._decode(hex"27");
        assertEq(t, 3, "top");
        assertEq(s, 1, "second");
        assertEq(c, 2, "conf");
    }

    function test_decodeRevertsOnBadLength() public {
        // an output of length 0 or 2 is rejected with BadOutputLength
        vm.expectRevert(BrainIO.BadOutputLength.selector);
        this._decode(hex"");
        vm.expectRevert(BrainIO.BadOutputLength.selector);
        this._decode(hex"0102");
    }

    function test_decodeRevertsOnHighBits() public {
        // a byte with bit 6 or 7 set is rejected with HighBitsSet
        vm.expectRevert(BrainIO.HighBitsSet.selector);
        this._decode(hex"40");
        vm.expectRevert(BrainIO.HighBitsSet.selector);
        this._decode(hex"80");
    }

    function test_packRevertsOnWideNibbles() public {
        // hist above 15 is rejected, mask above 15 is rejected
        vm.expectRevert(BrainIO.HistTooLarge.selector);
        this._pack(1, 16, 0);
        vm.expectRevert(BrainIO.MaskTooLarge.selector);
        this._pack(1, 0, 16);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {console2} from "forge-std/Test.sol";
import {P4Base} from "./P4Base.sol";
import {ChipsBase} from "./ChipsBase.sol";
import {NetlistCPU} from "./mocks/NetlistCPU.sol";
import {MockBeacon} from "./mocks/MockBeacon.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";
import {OutguardEngine} from "../src/OutguardEngine.sol";
import {Encoder219} from "../src/Encoder219.sol";
import {IOutguardEngine} from "../src/IOutguardEngine.sol";
import {ridOf, turnOf, prevRun} from "./RunIdOf.sol";

/// Production Engine plus test-only setters that put a player's world, notebooks and last-6 history into a vector's state.
contract P4Engine is OutguardEngine {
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

/// FULL path: the real Kernel + Engine + Brains proxies with Encoder219 and a processor that REALLY evaluates the four
/// P4 netlists (the netlist keccaks are checked by addSet against p4_chips.json). For every vector record (mask_override
/// records excepted: the chain cannot be put in their state): the Engine is put in the record's state, the three guards
/// think through Brains.think, the player commits and reveals, and Engine.step -> Brains.learn writes the words the sim
/// learned. Checks: the Thought of the record's guard equals the sim's chip output, the three personal words after the
/// reveal equal words_after, the Engine's last6 got the move pushed.
contract Encoder219StackTest is P4Base, ChipsBase {
    uint256 constant KERNEL_BASE = 0xc5285411a2d1a837c110a4d857f831cc12c5a960e6c9522d226ec155a9d38700;
    uint256 constant BRAINS_BASE = 0x8fc1a321c736a2479f9e22119f93443037c2febd355ce4393e86d5b4939d2400;
    bytes32 constant T_THOUGHT = keccak256("Thought(address,uint32,uint8,uint8,uint8,uint8,uint8)");

    NetlistCPU internal cpu;
    MockBeacon internal beacon;
    Encoder219 internal enc;
    P4Engine internal pEngine;
    bytes32 internal layout;
    uint16 internal edFull;
    uint16 internal edJoint;
    uint256 internal nPlayed;
    uint256 internal nSkipped;
    uint256 internal nIllegalOther; // other guards' chip answers that the Brains refused (not covered by the vector)

    function _newEngineImpl() internal override returns (address) {
        return address(new P4Engine());
    }

    function _chip(uint256 id, string memory name) internal {
        string memory cj = vm.readFile(string.concat("test/vectors/", name, ".json"));
        cpu.set(id, 219, vm.parseJsonBytes(cj, ".netlist"));
    }

    function _nlHash(string memory name) internal view returns (bytes32) {
        return vm.parseJsonBytes32(vm.readFile("test/vectors/p4_chips.json"), string.concat(".chips.", name, ".netlist_keccak256"));
    }

    function setUp() public {
        vm.roll(1000);
        vm.etch(IMPL, hex"6000");
        beacon = new MockBeacon(IMPL);
        enc = new Encoder219();
        layout = enc.layoutId();
        cpu = new NetlistCPU();
        _chip(1, "chip_C2_G1_s2");
        _chip(2, "chip_C3_G2_s2");
        _chip(3, "chip_C2_G3_s2");
        _chip(4, "chip_C0_J_s3");
        _deployStack(address(this));
        pEngine = P4Engine(address(engine));
        _deployBrains(address(cpu), address(beacon));
        // the expected netlist hashes come from p4_chips.json (the exporter's keccak), checked by addSet against the chain
        address e = address(enc);
        uint256[3] memory full = [uint256(1), 2, 3];
        bytes32[3] memory hf = [_nlHash("chip_C2_G1_s2"), _nlHash("chip_C3_G2_s2"), _nlHash("chip_C2_G3_s2")];
        uint16 sFull = brains.addSet(full, [e, e, e], [EVAL_GAS, EVAL_GAS, EVAL_GAS], hf);
        brains.setSetOpen(sFull, true);
        bytes32 hj = _nlHash("chip_C0_J_s3");
        uint16 sJoint = brains.addSet([uint256(4), 4, 4], [e, e, e], [EVAL_GAS, EVAL_GAS, EVAL_GAS], [hj, hj, hj]);
        brains.setSetOpen(sJoint, true);
        edFull = _addChipsEdition(sFull);
        edJoint = _addChipsEdition(sJoint);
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

    /// what the Engine's last6 holds after `move` is pushed onto (last6, len)
    function _push(uint16 h, uint8 len, uint8 mv) internal pure returns (uint16 nh, uint8 nlen) {
        if (len < 6) return (h | uint16(uint256(mv) << (2 * uint256(len))), len + 1);
        return (uint16((uint256(h) >> 2) | (uint256(mv) << 10)), 6);
    }

    function _play(Rec memory r, uint16 ed, string memory tag) internal {
        address p = address(uint160(0xE000 + nPlayed + nSkipped));
        _startOn(p, ed);
        pEngine.setWorld(p, r.st, r.last6, r.len);
        pEngine.setNotebooks(p, r.nb);
        _setKernelTurn(p, r.st.turn);
        for (uint256 k; k < 3; k++) {
            vm.store(address(brains), _pslot(p, r.slotWord[k]), bytes32(r.wb[k]));
        }
        // the Engine holds exactly the record's state
        IOutguardEngine.Snapshot memory sn = engine.snapshot(p);
        assertEq(keccak256(abi.encode(sn.s)), keccak256(abi.encode(r.st)), string.concat(tag, " world == record"));
        assertEq(sn.last6, r.last6, string.concat(tag, " last6"));
        assertEq(sn.last6Len, r.len, string.concat(tag, " last6Len"));
        // think: the record's guard must equal the sim's chip answer; the others only have to be accepted
        for (uint8 g; g < 3; g++) {
            vm.getRecordedLogs();
            vm.prank(p);
            if (g != r.g) {
                try brains.think(p, g, ridOf(address(game), p), turnOf(address(game), p)) {}
                catch {
                    nIllegalOther++;
                    revert(string.concat(tag, " guard ", vm.toString(g), ": think reverted (chip answer not accepted)"));
                }
                continue;
            }
            brains.think(p, g, ridOf(address(game), p), turnOf(address(game), p));
            Vm.Log[] memory logs = vm.getRecordedLogs();
            assertEq(logs.length, 1, string.concat(tag, " one log"));
            assertEq(logs[0].topics[0], T_THOUGHT, string.concat(tag, " Thought"));
            (, , uint8 lg, uint8 top, uint8 second, uint8 conf) =
                abi.decode(logs[0].data, (uint32, uint8, uint8, uint8, uint8, uint8));
            assertEq(lg, g, string.concat(tag, " guard"));
            assertEq(top, r.out & 3, string.concat(tag, " top"));
            assertEq(second, (r.out >> 2) & 3, string.concat(tag, " second"));
            assertEq(conf, r.out >> 4, string.concat(tag, " conf"));
        }
        _commit(p, r.move);
        _reveal(p, r.move);
        for (uint256 k; k < 3; k++) {
            assertEq(
                brains.personalWord(p, layout, r.slotWord[k]),
                r.wa[k],
                string.concat(tag, " personal word ", vm.toString(r.slotWord[k]))
            );
        }
        sn = engine.snapshot(p);
        (uint16 eh, uint8 el) = _push(r.last6, r.len, r.move);
        assertEq(sn.last6, eh, string.concat(tag, " last6 after the move"));
        assertEq(sn.last6Len, el, string.concat(tag, " last6Len after the move"));
        nPlayed++;
    }

    function _chunk(string memory file, uint16 ed, uint256 lo, uint256 hi) internal {
        _loadP4(file);
        if (hi > pN) hi = pN;
        for (uint256 i = lo; i < hi; i++) {
            Rec memory r = _rec(i);
            string memory tag = string.concat(file, " #", vm.toString(i), " g", vm.toString(r.g));
            if (r.override_) {
                nSkipped++;
                continue;
            }
            _play(r, ed, tag);
        }
        console2.log("played through Kernel/Engine/Brains:", nPlayed);
        console2.log("mask_override records skipped:", nSkipped);
    }

    function test_stack_full_000_075() public {
        _chunk("p4_full.json", edFull, 0, 75);
    }

    function test_stack_full_075_150() public {
        _chunk("p4_full.json", edFull, 75, 150);
    }

    function test_stack_full_150_225() public {
        _chunk("p4_full.json", edFull, 150, 225);
    }

    function test_stack_full_225_end() public {
        _chunk("p4_full.json", edFull, 225, 1000);
    }

    function test_stack_joint_000_075() public {
        _chunk("p4_joint.json", edJoint, 0, 75);
    }

    function test_stack_joint_075_150() public {
        _chunk("p4_joint.json", edJoint, 75, 150);
    }

    function test_stack_joint_150_225() public {
        _chunk("p4_joint.json", edJoint, 150, 225);
    }

    function test_stack_joint_225_end() public {
        _chunk("p4_joint.json", edJoint, 225, 1000);
    }
}

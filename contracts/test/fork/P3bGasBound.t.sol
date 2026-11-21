// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {P3Base, IProcP} from "./P3Fork.t.sol";
import {P3Consts} from "./P3Consts.sol";

/// P3b L1: is "measured max + 10%" a safe evalGas for EVERY input, or only for the inputs we happened to sample?
///
/// WHERE THE ALGORITHM COMES FROM. The TapeOut processor implementation (0x977f21...F29B2, behind beacon 0xf70d1e... and
/// proxy 0x0f096F...504) is NOT verified on any explorer we can read (Sourcify: no match; routescan/blockscout: no entry), so the
/// source is unavailable. It was read from its BYTECODE (cast code + cast disassemble, 8,023 opcodes, 12,563 bytes) and checked
/// by an opcode-level trace of real eval calls (anvil debug_traceCall on the fork, 2.6M steps each; per-(pc, op) execution
/// counts compared between all-zero / all-one / alternating / random / record inputs). Only SIX groups of basic blocks
/// execute a different number of times for different inputs; everything else (the gate-type test, the netlist walk, the memory
/// expansion, the proxy hop, the cold reads) runs identically for every input of the same netlist:
///   (1) input unpacking: a loop over the 219 input bits does extra work for each input bit that is SET: +152 gas per set bit
///       (pc 5878-5891 = 40, 7000-7016 = 52, 9141-9167 = 60). Only the first nIn = 219 bits count (bits 219..223 of the
///       28-byte value are padding and cost nothing).
///   (2) the NAND gate loop (type 0 gates only; these four netlists have no REF/LATCH gates, checked below): the branch on the
///       gate's result writes a 1 for 30 gas and a 0 for 11 gas -> +19 gas per gate whose output is 1.
///   (3) output packing: +265 gas per set bit of the 6-bit output.
/// Nothing else was found to depend on the input (CFG notes). So, per chip with G gates:
///   gas(x) = F + 152*popcount219(x) + 19*ones(x) + 265*popcount(out(x)),  ones(x) = number of gates with output 1.
/// This test MEASURES the chip on ~500 inputs per chip and demands the formula EXACTLY (residual 0). The bound below is a
/// bytecode-derived bound with differential validation (CFG notes: runs/s22 p3c-cfg.txt): every JUMPI whose outcome or visit count
/// changed across 9 diverse inputs on two chips is one of the three terms; the stack is pinned by codehash in setUp, so the notes
/// and the bound belong to exactly this bytecode.
///   BOUND(chip) = gas(all-zero) + 152*219 + 19*(G - ones(0)) + 265*(6 - popcount(out(0)))
/// (every input has popcount219 <= 219, ones <= G, popcount(out) <= 6). evalGas must be >= BOUND(chip).
/// The proxy hop and the Brains' own overhead are not in these numbers on purpose: evalGas is the cap of the staticcall that
/// runs the whole eval (proxy + implementation), measured exactly like the Brains calls it.
contract P3bGasBoundTest is P3Base {
    uint256 internal constant NIN = 219;
    uint256 internal constant NOUT = 6;
    // the per-bit coefficients read from the opcode trace (see the contract comment); re-derived by the test: any other value
    // makes the exactness assertion fail
    uint256 internal constant C_IN = 152;
    uint256 internal constant C_ONE = 19;
    uint256 internal constant C_OUT = 265;
    address internal constant IMPL = 0x977f217887E085D298Cb3819cDAD5A0ee35F29B2;

    // codehashes of the processor stack the bound was derived from (read-only RPC reads of X Layer, 21 Nov 2026)
    bytes32 internal constant HASH_IMPL = 0x7a15c353205e5245f40f5f5524542a982a4bb3b9a28476e4f10845163f941b30;
    bytes32 internal constant HASH_BEACON = 0xc7cc9854e1465f48d6d8d6d220c04efa6509939832930be4b04ee7fe86575362;
    bytes32 internal constant HASH_PROXY = 0x8c799a18cd8e0d5f5f3c0cec4fbc145e2daf79f70c2b131c09d0f380921db545;
    // ERC-1967 beacon slot: bytes32(uint256(keccak256("eip1967.proxy.beacon")) - 1)
    bytes32 internal constant BEACON_SLOT = 0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50;

    function setUp() public {
        _tape();
        _pinStack(HASH_IMPL, HASH_BEACON, HASH_PROXY);
    }

    /// the whole bound (formula, coefficients, CFG notes) is for exactly this bytecode: proxy -> beacon -> implementation must be
    /// the pinned addresses AND the pinned code. Any upgrade or other target fails here before anything is measured.
    function _pinStack(bytes32 hImpl, bytes32 hBeacon, bytes32 hProxy) internal view {
        assertEq(address(uint160(uint256(vm.load(address(PROC), BEACON_SLOT)))), BEACON, "proxy beacon slot != pinned beacon");
        (bool ok, bytes memory r) = BEACON.staticcall(abi.encodeWithSignature("implementation()"));
        require(ok && r.length == 32, "beacon.implementation() failed");
        assertEq(abi.decode(r, (address)), IMPL, "beacon implementation != pinned implementation");
        assertEq(IMPL.codehash, hImpl, "implementation codehash != pinned");
        assertEq(BEACON.codehash, hBeacon, "beacon codehash != pinned");
        assertEq(address(PROC).codehash, hProxy, "proxy codehash != pinned");
    }

    struct Acc {
        uint256 n;
        uint256 min;
        uint256 max;
        uint256 sum;
        uint256 maxPout;
        uint256 maxPin;
    }

    struct Zero {
        uint256 gas;
        uint256 ones;
        uint256 pout;
    }

    function _cool() internal {
        vm.cool(address(PROC));
        vm.cool(BEACON);
        vm.cool(IMPL);
    }

    /// The measured call must not pay for the TEST contract's own memory growth (3 gas per new word, plus a quadratic term): the
    /// high-water mark is raised once by 600 kB (`_prealloc`), and every loop body gives its scratch memory back (`_fp`/`_back`).
    function _prealloc() internal pure {
        bytes memory pad = new bytes(600_000);
        pad;
        assembly ("memory-safe") {
            mstore(0x40, sub(mload(0x40), 600000))
        }
    }

    function _fp() internal pure returns (uint256 p) {
        assembly ("memory-safe") {
            p := mload(0x40)
        }
    }

    function _back(uint256 p) internal pure {
        assembly ("memory-safe") {
            mstore(0x40, p)
        }
    }

    function _pop(uint256 x) internal pure returns (uint256 c) {
        while (x != 0) {
            c += x & 1;
            x >>= 1;
        }
    }

    /// bit-exact replica of the netlist walk: signals 0 = 0, 1 = 1, then the 219 inputs (LSB first in the little-endian 28
    /// bytes), then one signal per gate; gate = (type 0, a, b) with 3-byte big-endian references; out = last 6 gate signals, LSB first.
    function _sim(bytes memory nl, uint256 gates, bytes memory bits)
        internal
        pure
        returns (uint256 pin, uint256 ones, uint8 out)
    {
        bytes memory s = new bytes(2 + NIN + gates);
        s[1] = 0x01;
        for (uint256 i; i < NIN; i++) {
            uint8 b = (uint8(bits[i / 8]) >> (i % 8)) & 1;
            s[2 + i] = bytes1(b);
            pin += b;
        }
        for (uint256 k; k < gates; k++) {
            uint256 o = 7 * k;
            require(uint8(nl[o]) == 0, "gate type is not NAND");
            uint256 a = (uint256(uint8(nl[o + 1])) << 16) | (uint256(uint8(nl[o + 2])) << 8) | uint256(uint8(nl[o + 3]));
            uint256 c = (uint256(uint8(nl[o + 4])) << 16) | (uint256(uint8(nl[o + 5])) << 8) | uint256(uint8(nl[o + 6]));
            uint8 v = 1 ^ (uint8(s[a]) & uint8(s[c]));
            s[2 + NIN + k] = bytes1(v);
            ones += v;
        }
        for (uint256 j; j < NOUT; j++) {
            out |= uint8(s[2 + NIN + gates - NOUT + j]) << uint8(j);
        }
    }

    function _eval(uint256 id, bytes memory bits) internal returns (uint256 used, uint8 out) {
        _cool();
        uint256 g0 = gasleft();
        bytes memory o = PROC.eval{gas: 30_000_000}(id, bits);
        used = g0 - gasleft();
        require(o.length == 1, "eval returns 1 byte");
        out = uint8(o[0]);
    }

    function _bitsOf(uint256 v) internal pure returns (bytes memory b) {
        b = new bytes(28);
        for (uint256 i; i < 28; i++) {
            b[i] = bytes1(uint8(v >> (8 * i)));
        }
    }

    function _leVal(bytes memory b) internal pure returns (uint256 v) {
        for (uint256 i; i < b.length; i++) {
            v |= uint256(uint8(b[i])) << (8 * i);
        }
    }

    function _oneHot(uint256 i) internal pure returns (bytes memory) {
        return _bitsOf(uint256(1) << i);
    }

    /// one measured input: checks the answer against the replica, the formula against the all-zero baseline, and the cap
    function _one(uint256 id, bytes memory nl, uint256 gates, bytes memory bits, Zero memory z, Acc memory a, uint256 cap)
        internal
    {
        (uint256 used, uint8 out) = _eval(id, bits);
        (uint256 pin, uint256 ones, uint8 sout) = _sim(nl, gates, bits);
        assertEq(uint256(out), uint256(sout), "replica != chip output");
        assertLe(used, cap, "eval gas over the documented evalGas");
        if (z.gas != 0) {
            // exactly the formula, relative to the all-zero baseline
            uint256 pout = _pop(out);
            int256 want = int256(z.gas) + int256(C_IN * pin) + int256(C_ONE) * (int256(ones) - int256(z.ones))
                + int256(C_OUT) * (int256(pout) - int256(z.pout));
            assertEq(int256(used), want, "formula residual != 0: the input-dependence model is incomplete");
        }
        if (a.n == 0 || used < a.min) a.min = used;
        if (used > a.max) a.max = used;
        a.sum += used;
        a.n++;
        if (_pop(out) > a.maxPout) a.maxPout = _pop(out);
        if (pin > a.maxPin) a.maxPin = pin;
    }

    function _line(string memory tag, Acc memory a) internal pure returns (string memory) {
        uint256 mean = a.n == 0 ? 0 : a.sum / a.n;
        return string.concat(
            tag, ": n ", vm.toString(a.n), " min ", vm.toString(a.min), " max ", vm.toString(a.max), " mean ", vm.toString(mean),
            " spread ", vm.toString(a.max - a.min), " gas (", vm.toString((a.max - a.min) * 10_000 / a.min), " bp of min)\n"
        );
    }

    /// chip `c` (0..3) -> the p4 file whose records it serves, and the evalGas cap of its (tightest) guard
    function _chip(uint256 c, string memory tag, uint256 cap, string memory file, bool joint) internal {
        uint256 id = chipId[c];
        uint256 gates = gatesOf[c];
        bytes memory nl = PROC.netlist(id);
        assertEq(nl.length, 7 * gates, "netlist length");
        string memory rep = string.concat("P3b eval-gas spread, chip ", tag, " (id ", vm.toString(id), ", gates ", vm.toString(gates), ", evalGas ", vm.toString(cap), ")\n");

        _prealloc();
        // baseline: all-zero input (one warm-up call first)
        _eval(id, _bitsOf(0));
        Zero memory z;
        Acc memory az;
        (z.gas,) = _eval(id, _bitsOf(0));
        {
            (, uint256 ones0, uint8 out0) = _sim(nl, gates, _bitsOf(0));
            z.ones = ones0;
            z.pout = _pop(out0);
        }
        _one(id, nl, gates, _bitsOf(0), z, az, cap);

        // (1) the p4 records of this chip: every record (override records too)
        Acc memory ar;
        uint256 or_;
        {
            _loadP4(file);
            for (uint256 i; i < pN; i++) {
                uint256 fp = _fp();
                Rec memory r = _rec(i);
                if (!joint && r.g != c) {
                    _back(fp);
                    continue;
                }
                _one(id, nl, gates, r.bits, z, ar, cap);
                or_ |= _leVal(r.bits);
                _back(fp);
            }
        }
        rep = string.concat(rep, _line("p4 records", ar));

        // (2) adversarial inputs
        Acc memory aa;
        uint256 all219 = (uint256(1) << NIN) - 1;
        _one(id, nl, gates, _bitsOf(0), z, aa, cap);
        _one(id, nl, gates, _bitsOf(type(uint256).max >> 32), z, aa, cap); // all 224 bits one (219 real + 5 pad)
        _one(id, nl, gates, _bitsOf(all219), z, aa, cap); // exactly the 219 input bits one
        _one(id, nl, gates, _bitsOf(0x5555555555555555555555555555555555555555555555555555555555555555 & all219), z, aa, cap);
        _one(id, nl, gates, _bitsOf(0xAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA & all219), z, aa, cap);
        _one(id, nl, gates, _bitsOf(or_), z, aa, cap); // every bit any record sets (the encoder's reachable bits seen in the vectors)
        for (uint256 i; i < 50; i++) {
            uint256 fp = _fp();
            _one(id, nl, gates, _bitsOf(uint256(keccak256(abi.encode("p3b", c, i)))), z, aa, cap);
            _back(fp);
        }
        for (uint256 i; i < NIN + 5; i++) {
            uint256 fp = _fp();
            _one(id, nl, gates, _oneHot(i), z, aa, cap); // 219 single bits + the 5 padding bits (pad must cost exactly the baseline)
            _one(id, nl, gates, _bitsOf((type(uint256).max >> 32) ^ (uint256(1) << i)), z, aa, cap); // all 224 bits one but bit i
            _back(fp);
        }
        rep = string.concat(rep, _line("adversarial (zero, ones, 0x55, 0xAA, OR of records, 50 random, 224 one-hot, 224 one-cold)", aa));

        // (3) the structural bound
        uint256 bound = z.gas + C_IN * NIN + C_ONE * (gates - z.ones) + C_OUT * (NOUT - z.pout);
        uint256 allMax = ar.max > aa.max ? ar.max : aa.max;
        assertGe(bound, allMax, "formula bound below a measured value");
        assertGe(cap, bound, "evalGas below the structural bound"); // before the report: the margin below is cap - bound
        rep = string.concat(
            rep, "all-zero input gas ", vm.toString(z.gas), " (gates with output 1: ", vm.toString(z.ones), " of ", vm.toString(gates),
            ", output bits set: ", vm.toString(z.pout), ")\nformula bound ", vm.toString(bound), " = zero + 152*219 + 19*(G - ones0) + 265*(6 - pout0)\n"
        );
        rep = string.concat(
            rep, "measured max over everything ", vm.toString(allMax), "; bound - measured max ", vm.toString(bound - allMax),
            "; evalGas - bound ", vm.toString(cap - bound), " (", vm.toString((cap - bound) * 100 / bound), " % of bound)\n"
        );
        console2.log(rep);
        vm.writeFile(string.concat("test/fork/out/p3b-evalspread-", tag, ".txt"), rep);
    }

    function test_bound_full_g0() public {
        _chip(0, "full-g0", P3Consts.EV_FULL_G0, "p4_full.json", false);
    }

    function test_bound_full_g1() public {
        _chip(1, "full-g1", P3Consts.EV_FULL_G1, "p4_full.json", false);
    }

    function test_bound_full_g2() public {
        _chip(2, "full-g2", P3Consts.EV_FULL_G2, "p4_full.json", false);
    }

    function test_bound_joint() public {
        _chip(3, "joint", P3Consts.EV_JOINT, "p4_joint.json", true);
    }

    /// no REF / LATCH gate (type != 0) in any of the four netlists: a nested or latched gate would add a second eval whose
    /// cost this formula does not model
    function test_onlyNandGates() public view {
        for (uint256 c; c < 4; c++) {
            bytes memory nl = PROC.netlist(chipId[c]);
            for (uint256 k; k < gatesOf[c]; k++) {
                require(uint8(nl[7 * k]) == 0, "non-NAND gate");
            }
        }
    }
}

/// The numbers the deploy reads (deploy/stack-config.json) are the numbers the tests prove (P3Consts): evalGas per chip, the
/// settle reserve and the client reveal gas limit cannot drift apart. No fork needed.
contract P3bConfigTest is Test {
    function test_stackConfigEqualsP3Consts() public view {
        string memory c = vm.readFile("deploy/stack-config.json");
        uint256[] memory ev = vm.parseJsonUintArray(c, ".chipEvalGas");
        assertEq(ev.length, 4, "four chips");
        assertEq(ev[0], P3Consts.EV_FULL_G0, "chipEvalGas[0] != EV_FULL_G0");
        assertEq(ev[1], P3Consts.EV_FULL_G1, "chipEvalGas[1] != EV_FULL_G1");
        assertEq(ev[2], P3Consts.EV_FULL_G2, "chipEvalGas[2] != EV_FULL_G2");
        assertEq(ev[3], P3Consts.EV_JOINT, "chipEvalGas[3] != EV_JOINT");
        assertEq(vm.parseJsonUint(c, ".settleReserve"), P3Consts.SETTLE_RESERVE, "settleReserve");
        assertEq(vm.parseJsonUint(c, ".clientRevealGasLimit"), P3Consts.REVEAL_GAS_LIMIT, "clientRevealGasLimit");
    }
}

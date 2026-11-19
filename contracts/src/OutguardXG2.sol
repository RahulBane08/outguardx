// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OutguardX} from "./OutguardX.sol";
import {OutguardRules as R} from "./OutguardRules.sol";
import {BrainM3L} from "./BrainM3L.sol";

interface IProcessor {
    function eval(uint256 id, bytes calldata input) external view returns (bytes memory);
    /// (nIn, nOut, unused 0, gates) as measured on X Layer after taping out the M3-L chip: (186, 6, 0, 4149)
    function circuitInfo(uint256 id) external view returns (uint32, uint32, uint32, uint32);
}

interface IBeacon {
    function implementation() external view returns (address);
}

/// @title OutguardXG2
/// @notice OutguardX whose guard 2 is the trained M3-L chip running on the TapeOut CPU (PRISON-GAME.md 6.3, step 5).
///         The chip's answer (top, second, conf) replaces G2's M0 view inside reveal. There is NO fallback:
///         if the CPU call fails, answers badly, or the pins moved, reveal REVERTS and changes nothing, so the
///         same commit can be revealed again (same salt, same seed) inside the 200-block window.
///         Personal notebooks (BrainM3L.Personal, 7 words per wallet) are keyed by wallet, never reset by startRun,
///         never decay, and are learned from the PRE-move state after a successful resolve.
contract OutguardXG2 is OutguardX {
    // ------------------------------------------------------------------ pins (all immutable)

    /// the TapeOut processor (a beacon proxy on X Layer) and the hash of its proxy code
    address public immutable PROC;
    bytes32 public immutable PROC_CODEHASH;
    /// the beacon the processor reads its implementation from, and the implementation it pointed to at deploy
    address public immutable BEACON;
    address public immutable IMPL;
    /// code hashes of the beacon and the implementation: an address alone does not freeze the code behind it
    bytes32 public immutable BEACON_CODEHASH;
    bytes32 public immutable IMPL_CODEHASH;
    /// the circuit id of the M3-L chip, and its (nIn, nOut, gates) as the processor reports them
    uint256 public immutable CHIP_ID;
    uint32 public immutable CHIP_NIN;
    uint32 public immutable CHIP_NOUT;
    uint32 public immutable CHIP_GATES;
    /// gas forwarded to the chip call, and the gas that must still be left afterwards to finish the turn
    uint256 public immutable EVAL_GAS;
    uint256 public immutable SETTLE_RESERVE;

    /// 100 for the CALL opcode itself (warm address, no value) + 100 of margin for the few opcodes between reading
    /// gas() and the CALL: the part of `need` that is neither EVAL_GAS nor reserve. Over-counting only makes the
    /// floor a few gas stricter. OutguardXG2Test._floorScenario checks that at the floor the child gets its EVAL_GAS.
    uint256 internal constant CALL_OVERHEAD = 200;

    mapping(address => BrainM3L.Personal) internal personal;

    error PinMismatch();
    error InsufficientGas(uint256 need, uint256 have);
    error ChipUnavailable();
    error BadChipOutput();
    error WrongCircuit();
    error BadInput();
    error NoCode(address at);

    constructor(address proc, address beacon, uint256 chipId, uint256 evalGas, uint256 settleReserve) {
        // "the processor and the beacon must be real contracts" -> reads proc.code.length, beacon.code.length
        // -> revert NoCode(addr) -> beacon = an EOA (code length 0) => NoCode(beacon) ; both have code => ok
        if (proc.code.length == 0) revert NoCode(proc);
        if (beacon.code.length == 0) revert NoCode(beacon);
        PROC = proc;
        PROC_CODEHASH = proc.codehash;
        BEACON = beacon;
        BEACON_CODEHASH = beacon.codehash;
        address impl = IBeacon(beacon).implementation();
        // "the implementation the beacon points at must be a real contract" -> reads impl.code.length
        // -> revert NoCode(impl) -> beacon points at 0xBAD (no code) => NoCode(0xBAD) ; 0x977f..29B2 (has code) => ok
        if (impl.code.length == 0) revert NoCode(impl);
        IMPL = impl;
        IMPL_CODEHASH = impl.codehash;
        CHIP_ID = chipId;
        (uint32 nIn, uint32 nOut,, uint32 gates) = IProcessor(proc).circuitInfo(chipId);
        // "the circuit must be the M3-L shape: 186 input bits, 6 output bits" -> reads nIn, nOut
        // -> revert WrongCircuit -> nIn 48, nOut 1 (circuit 2) => WrongCircuit ; 186, 6 => ok
        if (nIn != BrainM3L.NFEATURES || nOut != 6) revert WrongCircuit();
        CHIP_NIN = nIn;
        CHIP_NOUT = nOut;
        CHIP_GATES = gates;
        EVAL_GAS = evalGas;
        SETTLE_RESERVE = settleReserve;
    }

    // ------------------------------------------------------------------ views

    function getPersonal(address player) external view returns (uint256[7] memory w) {
        return personal[player].w;
    }

    /// Gas that gasleft() must show when the chip call is about to be made.
    /// A = gas left once the CALL opcode has been paid (gasleft - 100). EIP-150 gives the child min(EVAL_GAS, A - A/64).
    ///   (1) the child gets its full EVAL_GAS  <=>  A - floor(A/64) >= EVAL_GAS  <=>  A >= ceil(EVAL_GAS * 64 / 63)
    ///   (2) when the child burns all of it, A - EVAL_GAS is left for the caller  <=>  A >= EVAL_GAS + SETTLE_RESERVE
    /// Both must hold, so A >= max of the two, and need = that + CALL_OVERHEAD.
    function gasFloor() public view returns (uint256) {
        uint256 evalGas = EVAL_GAS;
        uint256 forward = (evalGas * 64 + 62) / 63; // (1)
        uint256 settle = evalGas + SETTLE_RESERVE; // (2)
        // "the stricter of the two conditions rules" -> reads forward, settle -> branch (pure maths, no revert)
        // -> EVAL_GAS 10,500,000, reserve 700,000: forward 10,666,667 < settle 11,200,000 => need 11,200,200 ;
        //    reserve 100,000: forward 10,666,667 > settle 10,600,000 => need 10,666,867
        return (forward > settle ? forward : settle) + CALL_OVERHEAD;
    }

    // ------------------------------------------------------------------ hooks

    function _g2View(address player, R.State memory s, uint256[3] memory nb)
        internal
        view
        override
        returns (bool hasOv, uint8 top, uint8 second, uint8 conf)
    {
        _checkPins();
        bytes memory input = BrainM3L.features(s, nb, personal[player]);
        // "the chip eats exactly 24 bytes (186 bits + 6 zero bits)" -> reads input.length -> revert BadInput
        // -> a builder bug, never a player input: length 23 => revert BadInput ; 24 => ok
        if (input.length != 24) revert BadInput();
        uint8 b = _callChip(input);
        // "the two high bits of the chip byte must be zero" -> reads b >> 6 -> revert BadChipOutput
        // -> b 0b01_10_01_00 (0x64) => revert ; b 0b00_01_10_00 (0x18) => ok
        if (b >> 6 != 0) revert BadChipOutput();
        top = b & 3;
        second = (b >> 2) & 3;
        conf = (b >> 4) & 3;
        uint8 mask = R.legalMask(s.room);
        // "top and second must both be moves that are legal in this room" -> reads mask bit top, bit second
        // -> revert BadChipOutput -> Hall (mask 0b1101): top 1 (R) => revert ; top 0, second 2 => ok
        if ((mask >> top) & 1 == 0 || (mask >> second) & 1 == 0) revert BadChipOutput();
        // "top and second must differ whenever the room offers at least two moves" -> reads top, second, popcount(mask)
        // -> revert BadChipOutput -> Hall (3 legal): top 2, second 2 => revert ; top 2, second 0 => ok
        if (top == second && _popcount(mask) >= 2) revert BadChipOutput();
        return (true, top, second, conf);
    }

    function _afterResolve(address player, R.State memory before, uint8 move) internal override {
        personal[player] = BrainM3L.learn(personal[player], before, move);
    }

    // ------------------------------------------------------------------ internals

    function _checkPins() internal view {
        // "the processor's code must still be the code we pinned" -> reads PROC.codehash vs PROC_CODEHASH
        // -> revert PinMismatch -> other code at the address (hash 0xabc.. vs 0xdef..) => revert ; same => ok
        if (PROC.codehash != PROC_CODEHASH) revert PinMismatch();
        // "the beacon's own code must still be the code we pinned" -> reads BEACON.codehash vs BEACON_CODEHASH
        // -> revert PinMismatch -> beacon code changed but still answers 0x977f..29B2 => revert ; same code => ok
        if (BEACON.codehash != BEACON_CODEHASH) revert PinMismatch();
        // "the implementation's code must still be the code we pinned" -> reads IMPL.codehash vs IMPL_CODEHASH
        // -> revert PinMismatch -> same address 0x977f..29B2, different code => revert ; same code => ok
        if (IMPL.codehash != IMPL_CODEHASH) revert PinMismatch();
        // "the beacon must still point at the implementation we pinned" -> reads beacon.implementation() vs IMPL
        // -> revert PinMismatch -> beacon now at 0xNEW.. vs IMPL 0x977f..29B2 => revert ; same => ok ;
        //    a beacon that reverts is also a mismatch
        try IBeacon(BEACON).implementation() returns (address impl) {
            if (impl != IMPL) revert PinMismatch();
        } catch {
            revert PinMismatch();
        }
        // "the chip id must still be the circuit we pinned" -> reads circuitInfo(id) vs pinned (nIn, nOut, gates)
        // -> revert PinMismatch -> gates 4150 vs 4149 => revert ; 186, 6, 4149 => ok
        try IProcessor(PROC).circuitInfo(CHIP_ID) returns (uint32 nIn, uint32 nOut, uint32, uint32 gates) {
            if (nIn != CHIP_NIN || nOut != CHIP_NOUT || gates != CHIP_GATES) revert PinMismatch();
        } catch {
            revert PinMismatch();
        }
    }

    /// One bounded staticcall. Returns the single chip byte. Reverts with InsufficientGas / ChipUnavailable /
    /// BadChipOutput; never returns a byte from a malformed answer.
    function _callChip(bytes memory input) internal view returns (uint8 b) {
        bytes memory cd = abi.encodeCall(IProcessor.eval, (CHIP_ID, input));
        bytes memory out = new bytes(96); // allocated BEFORE the call so the call block does no memory growth
        address proc = PROC;
        uint256 evalGas = EVAL_GAS;
        uint256 need = gasFloor();
        uint256 have;
        bool ok;
        uint256 rds;
        assembly ("memory-safe") {
            have := gas()
            // "the child must get its full EVAL_GAS and the caller must keep SETTLE_RESERVE": skip the call otherwise
            // (the revert is below, outside the block, so that gas() is read as close to the CALL as possible)
            if iszero(lt(have, need)) {
                ok := staticcall(evalGas, proc, add(cd, 0x20), mload(cd), 0, 0)
                rds := returndatasize()
                // "copy only an answer of exactly 96 bytes" -> reads rds -> branch -> 96 => copy 96 ; 128 => copy nothing
                if eq(rds, 96) { returndatacopy(add(out, 0x20), 0, 96) }
            }
        }
        // "you need at least `need` gas left when the call is about to be made" -> reads have, need
        // -> revert InsufficientGas(need, have) -> EVAL_GAS 10,500,000, reserve 700,000, have 11,200,199 =>
        //    revert InsufficientGas(11,200,200, 11,200,199) ; have 11,200,200 => the call is made
        if (have < need) revert InsufficientGas(need, have);
        // "the CPU call must succeed" -> reads ok -> revert ChipUnavailable -> eval ran out of gas or reverted => revert
        if (!ok) revert ChipUnavailable();
        // "the answer is ABI `bytes` of length 1 = exactly 3 words (offset, length, one padded word) = 96 bytes"
        // -> reads rds -> revert BadChipOutput -> 64 (empty bytes) or 128 (length 33) => revert ; 96 => go on
        if (rds != 96) revert BadChipOutput();
        uint256 off;
        uint256 len;
        uint256 word;
        assembly ("memory-safe") {
            off := mload(add(out, 0x20))
            len := mload(add(out, 0x40))
            word := mload(add(out, 0x60))
        }
        // "the ABI offset must be 0x20, the length 1, and every padding byte after the answer byte zero"
        // -> reads off, len, word -> revert BadChipOutput -> offset 0x40, or length 2, or word 0x24 00..01 => revert ;
        //    0x20, 1, 0x24 followed by 31 zero bytes => ok
        if (off != 0x20 || len != 1 || (word << 8) != 0) revert BadChipOutput();
        b = uint8(word >> 248);
    }

    function _popcount(uint8 x) private pure returns (uint256 n) {
        for (; x != 0; x &= x - 1) n++;
    }
}

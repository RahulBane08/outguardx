// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IProcessor, IBeacon} from "./IChipCPU.sol";

/// @title ChipCall
/// @notice The chip-calling half of the old GuardBrains, as an INTERNAL library (compiled into the Brains
///         implementation, so there is no extra external hop): pin checks, the gas floor, ONE bounded staticcall to
///         the TapeOut processor and strict validation of its answer. No fallback: every failure reverts.
library ChipCall {
    /// the TapeOut pins, read from the Brains implementation's immutables
    struct Pins {
        address proc;
        bytes32 procHash;
        address beacon;
        bytes32 beaconHash;
        address impl;
        bytes32 implHash;
        uint256 settleReserve;
    }

    /// 100 for the CALL opcode + 100 of margin
    uint256 internal constant CALL_OVERHEAD = 200;

    error PinMismatch();
    error InsufficientGas(uint256 need, uint256 have);
    error ChipUnavailable();
    error BadChipOutput();

    /// Gas that gasleft() must show when a chip call of `evalGas` is about to be made. A = gas left once the CALL
    /// opcode is paid. (1) child gets full evalGas <=> A >= ceil(evalGas*64/63); (2) caller keeps `reserve` when the
    /// child burns all <=> A >= evalGas + reserve. need = max + CALL_OVERHEAD.
    function floor(uint256 evalGas, uint256 reserve) internal pure returns (uint256) {
        uint256 forward = (evalGas * 64 + 62) / 63; // (1)
        uint256 settle = evalGas + reserve; // (2)
        // "the stricter of the two conditions rules" -> reads forward, settle -> branch (pure maths, no revert)
        // -> evalGas 10,500,000, reserve 700,000: forward 10,666,667 < settle 11,200,000 => need 11,200,200 ;
        //    reserve 100,000: forward 10,666,667 > settle 10,600,000 => need 10,666,867
        return (forward > settle ? forward : settle) + CALL_OVERHEAD;
    }

    /// processor, beacon, implementation, the guard's encoder code and the guard's circuit must be what was pinned
    function checkPins(Pins memory p, address enc, bytes32 encHash, uint256 chipId, uint32 nIn, uint32 gates)
        internal
        view
    {
        // "the processor's code must still be the code we pinned" -> reads proc.codehash vs procHash
        // -> revert PinMismatch -> other code at the address (hash 0xabc.. vs 0xdef..) => revert ; same => ok
        if (p.proc.codehash != p.procHash) revert PinMismatch();
        // "the beacon's own code must still be the code we pinned" -> reads beacon.codehash vs beaconHash
        // -> revert PinMismatch -> beacon code changed but still answers 0x977f..29B2 => revert ; same code => ok
        if (p.beacon.codehash != p.beaconHash) revert PinMismatch();
        // "the implementation's code must still be the code we pinned" -> reads impl.codehash vs implHash
        // -> revert PinMismatch -> same address 0x977f..29B2, different code => revert ; same code => ok
        if (p.impl.codehash != p.implHash) revert PinMismatch();
        // "this guard's encoder code must still be the code we pinned" -> reads enc.codehash vs encHash
        // -> revert PinMismatch -> encoder replaced or its code changed at the same address => revert ; same => ok
        if (enc.codehash != encHash) revert PinMismatch();
        // "the beacon must still point at the implementation we pinned" -> reads beacon.implementation() vs impl
        // -> revert PinMismatch -> beacon now at 0xNEW.. vs impl 0x977f..29B2 => revert ; same => ok ;
        //    a beacon that reverts is also a mismatch
        try IBeacon(p.beacon).implementation() returns (address impl) {
            if (impl != p.impl) revert PinMismatch();
        } catch {
            revert PinMismatch();
        }
        // "this guard's chip id must still be the circuit we pinned" -> reads circuitInfo(id) vs pinned (nIn, 6, gates)
        // -> revert PinMismatch -> gates 4150 vs 4149 => revert ; 186, 6, 4149 => ok
        try IProcessor(p.proc).circuitInfo(chipId) returns (uint32 n, uint32 nOut, uint32, uint32 g) {
            if (n != nIn || nOut != 6 || g != gates) revert PinMismatch();
        } catch {
            revert PinMismatch();
        }
    }

    /// One bounded staticcall. Returns the single chip byte. Reverts with InsufficientGas / ChipUnavailable /
    /// BadChipOutput; never returns a byte from a malformed answer.
    function callChip(Pins memory p, uint256 chipId, uint256 evalGas, bytes memory input)
        internal
        view
        returns (uint8 b)
    {
        bytes memory cd = abi.encodeCall(IProcessor.eval, (chipId, input));
        bytes memory out = new bytes(96); // allocated BEFORE the call so the call block does no memory growth
        address proc = p.proc;
        uint256 need = floor(evalGas, p.settleReserve);
        uint256 have;
        bool ok;
        uint256 rds;
        assembly ("memory-safe") {
            have := gas()
            // "the child must get its full evalGas and the caller must keep the reserve": skip the call otherwise
            // (the revert is below, outside the block, so that gas() is read as close to the CALL as possible)
            if iszero(lt(have, need)) {
                ok := staticcall(evalGas, proc, add(cd, 0x20), mload(cd), 0, 0)
                rds := returndatasize()
                // "copy only an answer of exactly 96 bytes" -> reads rds -> branch -> 96 => copy 96 ; 128 => copy nothing
                if eq(rds, 96) { returndatacopy(add(out, 0x20), 0, 96) }
            }
        }
        // "you need at least `need` gas left when the call is about to be made" -> reads have, need
        // -> revert InsufficientGas(need, have) -> evalGas 10,500,000, reserve 700,000, have 11,200,199 =>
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

    function popcount(uint8 x) internal pure returns (uint256 n) {
        for (; x != 0; x &= x - 1) {
            n++;
        }
    }
}

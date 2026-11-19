// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OutguardRules as R} from "./OutguardRules.sol";
import {IProcessor, IBeacon} from "./IChipCPU.sol";
import {IGuardEncoder, IGuardBrains} from "./IGuard.sol";

/// @title GuardBrains
/// @notice Stateless host of the three trained guard chips. Guard g in 0..2 = (chipId[g], encoder[g]). Each predict
///         pins the processor, beacon, implementation, the guard's encoder and the guard's circuit, builds the chip
///         input through the encoder, makes ONE bounded staticcall, and validates the answer. No fallback: any failure
///         reverts, so the caller's reveal reverts and can be retried. Same logic as OutguardXG2's chip path.
contract GuardBrains is IGuardBrains {
    // ------------------------------------------------------------------ pins (all immutable)

    address public immutable PROC;
    bytes32 public immutable PROC_CODEHASH;
    address public immutable BEACON;
    address public immutable IMPL;
    bytes32 public immutable BEACON_CODEHASH;
    bytes32 public immutable IMPL_CODEHASH;
    uint256 public immutable SETTLE_RESERVE;

    // per guard (immutables cannot be arrays): chip id, encoder, its code hash, gas, pinned circuit shape
    uint256 internal immutable CHIP_0;
    uint256 internal immutable CHIP_1;
    uint256 internal immutable CHIP_2;
    address internal immutable ENC_0;
    address internal immutable ENC_1;
    address internal immutable ENC_2;
    bytes32 internal immutable ENC_HASH_0;
    bytes32 internal immutable ENC_HASH_1;
    bytes32 internal immutable ENC_HASH_2;
    uint256 internal immutable GAS_0;
    uint256 internal immutable GAS_1;
    uint256 internal immutable GAS_2;
    uint32 internal immutable NIN_0;
    uint32 internal immutable NIN_1;
    uint32 internal immutable NIN_2;
    uint32 internal immutable GATES_0;
    uint32 internal immutable GATES_1;
    uint32 internal immutable GATES_2;
    // per guard: the encoder's personal-notebook layout id
    bytes32 internal immutable MEM_0;
    bytes32 internal immutable MEM_1;
    bytes32 internal immutable MEM_2;

    /// see OutguardXG2.CALL_OVERHEAD: 100 for the CALL opcode + 100 of margin
    uint256 internal constant CALL_OVERHEAD = 200;

    error PinMismatch();
    error InsufficientGas(uint256 need, uint256 have);
    error ChipUnavailable();
    error BadChipOutput();
    error WrongCircuit();
    error BadInput();
    error BadGuard();
    error NoCode(address at);
    error BadLayout();

    struct Cfg {
        uint256 chipId;
        address enc;
        bytes32 encHash;
        uint256 evalGas;
        uint32 nIn;
        uint32 gates;
    }

    constructor(
        address proc,
        address beacon,
        uint256[3] memory chipIds,
        address[3] memory encoders,
        uint256[3] memory evalGas,
        uint256 settleReserve
    ) {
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
        SETTLE_RESERVE = settleReserve;

        Cfg memory c0 = _build(proc, chipIds[0], encoders[0], evalGas[0]);
        Cfg memory c1 = _build(proc, chipIds[1], encoders[1], evalGas[1]);
        Cfg memory c2 = _build(proc, chipIds[2], encoders[2], evalGas[2]);
        CHIP_0 = c0.chipId;
        ENC_0 = c0.enc;
        ENC_HASH_0 = c0.encHash;
        GAS_0 = c0.evalGas;
        NIN_0 = c0.nIn;
        GATES_0 = c0.gates;
        CHIP_1 = c1.chipId;
        ENC_1 = c1.enc;
        ENC_HASH_1 = c1.encHash;
        GAS_1 = c1.evalGas;
        NIN_1 = c1.nIn;
        GATES_1 = c1.gates;
        CHIP_2 = c2.chipId;
        ENC_2 = c2.enc;
        ENC_HASH_2 = c2.encHash;
        GAS_2 = c2.evalGas;
        NIN_2 = c2.nIn;
        GATES_2 = c2.gates;
        MEM_0 = _layout(c0.enc);
        MEM_1 = _layout(c1.enc);
        MEM_2 = _layout(c2.enc);
    }

    /// the encoder's notebook layout id; zero is not a layout
    function _layout(address enc) private view returns (bytes32 m) {
        m = IGuardEncoder(enc).MEM_LAYOUT();
        // "an encoder must declare a notebook layout id" -> reads m -> REVERT BadLayout
        // -> m = bytes32(0) => BadLayout ; m = keccak256("BrainM3L.personal.v1") => ok
        if (m == bytes32(0)) revert BadLayout();
    }

    /// checks one guard's encoder and circuit and returns what to pin
    function _build(address proc, uint256 id, address enc, uint256 evalGas) private view returns (Cfg memory c) {
        // "the encoder must be a real contract" -> reads enc.code.length -> revert NoCode(enc)
        // -> encoder = an EOA (code length 0) => NoCode(enc) ; deployed encoder => ok
        if (enc.code.length == 0) revert NoCode(enc);
        uint32 nin = IGuardEncoder(enc).NIN();
        (uint32 nIn, uint32 nOut,, uint32 gates) = IProcessor(proc).circuitInfo(id);
        // "the circuit must match its encoder's input width and have 6 output bits" -> reads nIn, encoder NIN, nOut
        // -> revert WrongCircuit -> chip nIn 48 vs encoder NIN 186 => WrongCircuit ; 186 vs 186, nOut 6 => ok
        if (nIn != nin || nOut != 6) revert WrongCircuit();
        c = Cfg(id, enc, enc.codehash, evalGas, nIn, gates);
    }

    // ------------------------------------------------------------------ views

    /// Gas that gasleft() must show when guard g's chip call is about to be made. Same formula as OutguardXG2.gasFloor:
    /// A = gas left once the CALL opcode is paid. (1) child gets full evalGas <=> A >= ceil(evalGas*64/63);
    /// (2) caller keeps SETTLE_RESERVE when the child burns all <=> A >= evalGas + SETTLE_RESERVE. need = max + 200.
    function gasFloor(uint8 g) public view returns (uint256) {
        uint256 evalGas = _cfg(g).evalGas;
        uint256 forward = (evalGas * 64 + 62) / 63; // (1)
        uint256 settle = evalGas + SETTLE_RESERVE; // (2)
        // "the stricter of the two conditions rules" -> reads forward, settle -> branch (pure maths, no revert)
        // -> evalGas 10,500,000, reserve 700,000: forward 10,666,667 < settle 11,200,000 => need 11,200,200 ;
        //    reserve 100,000: forward 10,666,667 > settle 10,600,000 => need 10,666,867
        return (forward > settle ? forward : settle) + CALL_OVERHEAD;
    }

    function chipId(uint8 g) external view returns (uint256) {
        return _cfg(g).chipId;
    }

    function encoder(uint8 g) external view returns (address) {
        return _cfg(g).enc;
    }

    function memLayout(uint8 g) external view returns (bytes32) {
        // "there are only guards 0, 1, 2" -> reads g -> revert BadGuard -> g 3 => revert ; g 0..2 => the layout id
        if (g == 0) return MEM_0;
        if (g == 1) return MEM_1;
        if (g == 2) return MEM_2;
        revert BadGuard();
    }

    function predict(uint8 g, R.State calldata s, uint256[3] calldata nb, uint256[7] calldata personal)
        external
        view
        returns (uint8 top, uint8 second, uint8 conf)
    {
        Cfg memory c = _cfg(g);
        _checkPins(c);
        bytes memory input = IGuardEncoder(c.enc).encode(s, nb, personal);
        // "the chip eats exactly (nIn + 7) / 8 bytes" -> reads input.length, pinned nIn -> revert BadInput
        // -> an encoder bug, never a player input: nIn 186, length 23 => revert BadInput ; 24 => ok
        if (input.length != (uint256(c.nIn) + 7) / 8) revert BadInput();
        uint8 b = _callChip(c, input);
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
    }

    function learn(uint8 g, uint256[7] calldata personal, R.State calldata before, uint8 move)
        external
        view
        returns (uint256[7] memory)
    {
        Cfg memory c = _cfg(g);
        // "this guard's encoder code must still be the code we pinned (it also writes the personal notebook)"
        // -> reads enc.codehash vs c.encHash -> revert PinMismatch
        // -> encoder replaced or its code changed at the same address (hash 0xabc.. vs 0xdef..) => revert ; same => ok
        if (c.enc.codehash != c.encHash) revert PinMismatch();
        return IGuardEncoder(c.enc).learn(personal, before, move);
    }

    // ------------------------------------------------------------------ internals

    function _cfg(uint8 g) internal view returns (Cfg memory c) {
        // "guard 0 uses its own chip, encoder and gas" -> reads g -> branch -> g 0 => the *_0 values
        if (g == 0) return Cfg(CHIP_0, ENC_0, ENC_HASH_0, GAS_0, NIN_0, GATES_0);
        // "guard 1 ..." -> reads g -> branch -> g 1 => the *_1 values
        if (g == 1) return Cfg(CHIP_1, ENC_1, ENC_HASH_1, GAS_1, NIN_1, GATES_1);
        // "guard 2 ..." -> reads g -> branch -> g 2 => the *_2 values
        if (g == 2) return Cfg(CHIP_2, ENC_2, ENC_HASH_2, GAS_2, NIN_2, GATES_2);
        // "there are only guards 0, 1, 2" -> reads g -> revert BadGuard -> g 3 => revert ; g 0..2 returned above
        revert BadGuard();
    }

    function _checkPins(Cfg memory c) internal view {
        // "the processor's code must still be the code we pinned" -> reads PROC.codehash vs PROC_CODEHASH
        // -> revert PinMismatch -> other code at the address (hash 0xabc.. vs 0xdef..) => revert ; same => ok
        if (PROC.codehash != PROC_CODEHASH) revert PinMismatch();
        // "the beacon's own code must still be the code we pinned" -> reads BEACON.codehash vs BEACON_CODEHASH
        // -> revert PinMismatch -> beacon code changed but still answers 0x977f..29B2 => revert ; same code => ok
        if (BEACON.codehash != BEACON_CODEHASH) revert PinMismatch();
        // "the implementation's code must still be the code we pinned" -> reads IMPL.codehash vs IMPL_CODEHASH
        // -> revert PinMismatch -> same address 0x977f..29B2, different code => revert ; same code => ok
        if (IMPL.codehash != IMPL_CODEHASH) revert PinMismatch();
        // "this guard's encoder code must still be the code we pinned" -> reads enc.codehash vs c.encHash
        // -> revert PinMismatch -> encoder replaced or its code changed at the same address => revert ; same => ok
        if (c.enc.codehash != c.encHash) revert PinMismatch();
        // "the beacon must still point at the implementation we pinned" -> reads beacon.implementation() vs IMPL
        // -> revert PinMismatch -> beacon now at 0xNEW.. vs IMPL 0x977f..29B2 => revert ; same => ok ;
        //    a beacon that reverts is also a mismatch
        try IBeacon(BEACON).implementation() returns (address impl) {
            if (impl != IMPL) revert PinMismatch();
        } catch {
            revert PinMismatch();
        }
        // "this guard's chip id must still be the circuit we pinned" -> reads circuitInfo(id) vs pinned (nIn, 6, gates)
        // -> revert PinMismatch -> gates 4150 vs 4149 => revert ; 186, 6, 4149 => ok
        try IProcessor(PROC).circuitInfo(c.chipId) returns (uint32 nIn, uint32 nOut, uint32, uint32 gates) {
            if (nIn != c.nIn || nOut != 6 || gates != c.gates) revert PinMismatch();
        } catch {
            revert PinMismatch();
        }
    }

    /// One bounded staticcall. Returns the single chip byte. Reverts with InsufficientGas / ChipUnavailable /
    /// BadChipOutput; never returns a byte from a malformed answer.
    function _callChip(Cfg memory c, bytes memory input) internal view returns (uint8 b) {
        bytes memory cd = abi.encodeCall(IProcessor.eval, (c.chipId, input));
        bytes memory out = new bytes(96); // allocated BEFORE the call so the call block does no memory growth
        address proc = PROC;
        uint256 evalGas = c.evalGas;
        uint256 need = _floor(evalGas);
        uint256 have;
        bool ok;
        uint256 rds;
        assembly ("memory-safe") {
            have := gas()
            // "the child must get its full evalGas and the caller must keep SETTLE_RESERVE": skip the call otherwise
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

    function _floor(uint256 evalGas) private view returns (uint256) {
        uint256 forward = (evalGas * 64 + 62) / 63;
        uint256 settle = evalGas + SETTLE_RESERVE;
        // "the stricter of the two conditions rules" -> same as gasFloor(g): forward 10,666,667 < settle 11,200,000 => 11,200,200
        return (forward > settle ? forward : settle) + CALL_OVERHEAD;
    }

    function _popcount(uint8 x) private pure returns (uint256 n) {
        for (; x != 0; x &= x - 1) {
            n++;
        }
    }
}

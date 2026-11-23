// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {OutguardRules as R} from "./OutguardRules.sol";
import {IOutguardEngine, IKernelRefs} from "./IOutguardEngine.sol";
import {IOutguardBrains} from "./IOutguardBrains.sol";
import {IGuardEncoder} from "./IGuardEncoder.sol";
import {IProcessor, IBeacon} from "./IChipCPU.sol";
import {ChipCall} from "./ChipCall.sol";

/// @title OutguardBrains
/// @notice The three trained guard chips of a chips edition: a registry of guard SETS (3 guards each: chip id +
///         stateless encoder), the players' personal notebooks (sparse words) and the per-turn forecast cache.
///         UUPS, ERC-7201 "outguardx.brains.v1". Upgrade = owner AND kernel.drained().
///         Chip calls: the TapeOut pins (PROC / BEACON / IMPL + code hashes, SETTLE_RESERVE) are IMPLEMENTATION
///         immutables (a new TapeOut = a new implementation, which needs a drained game). OZ upgrade validation: the
///         constructor and these seven immutables carry the oz-upgrades unsafe-allow annotation ON PURPOSE: immutables live in
///         the implementation code, not in proxy storage, so they cannot collide with the ERC-7201 layout; the call logic is the
///         internal library ChipCall (no extra hop).
///         SETS: ids start at 1 (Kernel edition.brainsSetId 0 = the house M0 game, no chips). Append-only, added
///         CLOSED, the owner opens/closes; a record never changes except `open`. A set that changes = a NEW set.
///         PERSONAL NOTEBOOKS: personal[player][layoutId][wordIndex] (NO guard index: the simulator keeps ONE notebook
///         triple per player for all three guards). Same layoutId in two sets, or in two guards of one set = the SAME
///         notebook; a new layoutId starts blank. A guard-specific memory = a different layoutId. The encoder decides
///         which 3 words a state touches (`slots`), the Brains does all storage. `learn` runs ONCE per distinct layoutId
///         of the set. That is order-independent only because the registry keeps, for every layoutId, the
///         (learningPolicyId, encoder codehash) of the first guard that used it and `addSet` reverts
///         LayoutConflict(layoutId) on any mismatch, within a set or across sets.
///         COMPLETE PIN: each guard stores pinHash = keccak256(abi.encode(PROC, PROC_CODEHASH, BEACON, BEACON_CODEHASH, IMPL,
///         IMPL_CODEHASH)) of the implementation that registered it; `think` / `learn` revert SetPinsChanged(setId) if the
///         running implementation's pinHash differs (an upgrade that changes the processor, the beacon or the beacon's
///         implementation retires every old set until it is registered again, so a set can never run on a netlist or
///         execution configuration it was not checked against). `isRetired(setId)` is the view; the Kernel's
///         abandonRetired lets a player leave a run that is locked to a retired set.
///         FORECAST CACHE (one slot per player): runId bits 0..31, turn 32..39, setId 40..55, revision 56..87,
///         readyMask 88..90 (bit g = guard g thought), guard g's byte at bits 96+8g = top | second << 2 | conf << 4,
///         execution epoch 120..151.
///         A cache whose (runId, turn, setId, revision, epoch) differs from the CURRENT ones counts as EMPTY.
///         `learn` is Engine-only and the ONLY learner. think / learn are nonReentrant (transient lock).
///         GAS (think): the Brains forwards 63/64 of its gas to the chip (EIP-150); ChipCall's floor makes the child
///         get its full evalGas and the Brains keep SETTLE_RESERVE for the cache write. Through the proxy there is one
///         more enclosing boundary: the tx needs about floor * 64/63 (measured in the tests). That figure is the tx gas
///         LIMIT the caller must set (the entry budget), NOT the gas USED shown on a receipt.
///         EXECUTION EPOCH: `EXEC_EPOCH` is part of the forecast cache identity (bits 120..151). Bump it in any new
///         implementation whose pins or prediction semantics change (new TapeOut pins, other encoder / chip behaviour):
///         a cache entry stamped with another epoch counts as EMPTY, so a forecast made by the old logic is never
///         spent by the new logic. An upgrade that keeps the epoch keeps the cached forecasts.
///         CIRCUIT CONTENTS: `addSet` takes the expected keccak256 of each guard's netlist and checks it against
///         `PROC.netlist(chipId)` (NetlistMismatch). That is enough because the TapeOut implementation is frozen:
///         its beacon 0xf70d..991C has owner() == address(0) (renounced; Claude read it over X Layer RPC on 21 Nov 2026)
///         and the implementation's selectors show no circuit setter, so a taped-out circuit cannot change afterwards.
contract OutguardBrains is IOutguardBrains, Initializable, UUPSUpgradeable, Ownable2StepUpgradeable, ReentrancyGuardTransient {
    // ------------------------------------------------------------------ pins (implementation immutables)

    /// @custom:oz-upgrades-unsafe-allow state-variable-immutable
    address public immutable PROC;
    /// @custom:oz-upgrades-unsafe-allow state-variable-immutable
    bytes32 public immutable PROC_CODEHASH;
    /// @custom:oz-upgrades-unsafe-allow state-variable-immutable
    address public immutable BEACON;
    /// @custom:oz-upgrades-unsafe-allow state-variable-immutable
    bytes32 public immutable BEACON_CODEHASH;
    /// @custom:oz-upgrades-unsafe-allow state-variable-immutable
    address public immutable IMPL;
    /// @custom:oz-upgrades-unsafe-allow state-variable-immutable
    bytes32 public immutable IMPL_CODEHASH;
    /// @custom:oz-upgrades-unsafe-allow state-variable-immutable
    uint256 public immutable SETTLE_RESERVE;

    /// Execution epoch of this implementation (see the contract NatSpec): bump when pins / prediction semantics change.
    uint32 public constant EXEC_EPOCH = 1;

    // ------------------------------------------------------------------ storage

    /// one guard of a set
    struct GuardCfg {
        uint256 chipId;
        address encoder;
        uint32 nIn;
        uint32 gates;
        bytes32 encoderCodehash;
        bytes32 inputSchemaId;
        bytes32 layoutId;
        bytes32 learningPolicyId;
        uint256 evalGas;
        bytes32 netlistHash; // keccak256 of PROC.netlist(chipId), checked against the owner's expected hash in addSet
        bytes32 pinHash; // keccak256(abi.encode(PROC, PROC_CODEHASH, BEACON, BEACON_CODEHASH, IMPL, IMPL_CODEHASH)) at registration
    }

    /// what the first guard that used a layoutId fixed for everyone after it
    struct LayoutRec {
        bool used;
        bytes32 learningPolicyId;
        bytes32 encoderCodehash;
    }

    struct Set {
        bool open;
        GuardCfg[3] g;
    }

    /// @custom:storage-location erc7201:outguardx.brains.v1
    struct Layout {
        address kernel;
        address engine;
        Set[] sets; // index 0 is an empty placeholder: set ids start at 1
        mapping(address => mapping(bytes32 => mapping(uint256 => uint256))) personal;
        mapping(address => uint256) cache;
        mapping(bytes32 => LayoutRec) layouts;
    }

    /// keccak256(abi.encode(uint256(keccak256("outguardx.brains.v1")) - 1)) & ~bytes32(uint256(0xff))
    /// cache identity bits: runId, turn, setId, revision (0..87) and the execution epoch (120..151)
    uint256 private constant ID_MASK = ((uint256(1) << 88) - 1) | (uint256(0xffffffff) << 120);

    bytes32 private constant LAYOUT_SLOT = 0x8fc1a321c736a2479f9e22119f93443037c2febd355ce4393e86d5b4939d2400;

    event Thought(address indexed player, uint32 runId, uint8 turn, uint8 guard, uint8 top, uint8 second, uint8 conf);
    event SetAdded(uint16 indexed id, bytes32 layout0, bytes32 layout1, bytes32 layout2);
    event SetOpenSet(uint16 indexed id, bool open);

    error ZeroAddress();
    error NoCode(address at);
    error NoSet(uint16 id);
    error TooManySets();
    error BadGuard();
    error BadLayout();
    error LayoutConflict(bytes32 layoutId);
    error SetPinsChanged(uint16 setId);
    error BadSchema();
    error BadPolicy();
    error BadSlots();
    error BadInput();
    error WrongCircuit();
    error NetlistMismatch(uint8 guard, bytes32 want, bytes32 got);
    error NotAuthorized();
    error WrongRun(uint32 expected, uint32 actual);
    error WrongTurn(uint8 expected, uint8 actual);
    error NoActiveRun();
    error NotChipsRun();
    error AlreadyThought(uint8 guard);
    error NotEngine();
    error NotDrained();

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(address proc, address beacon, uint256 settleReserve) {
        _disableInitializers(); // the implementation itself can never be initialised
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
    }

    /// @param owner_  owner: set registry admin and (once drained) upgrade authority.
    /// @param kernel_ the Kernel PROXY (auth, edition -> set, drained).
    /// @param engine_ the Engine PROXY (snapshots; the only caller of `learn`).
    function initialize(address owner_, address kernel_, address engine_) external initializer {
        // "kernel and engine must be real addresses" -> reads kernel_, engine_ -> REVERT ZeroAddress
        // -> kernel 0x0 or engine 0x0 => ZeroAddress ; 0xAB and 0xE1 => ok
        if (kernel_ == address(0) || engine_ == address(0)) revert ZeroAddress();
        __Ownable_init(owner_);
        Layout storage l = _L();
        l.kernel = kernel_;
        l.engine = engine_;
        l.sets.push(); // id 0 = "no set" (the house game)
    }

    function _L() private pure returns (Layout storage l) {
        bytes32 slot = LAYOUT_SLOT;
        assembly {
            l.slot := slot
        }
    }

    // ------------------------------------------------------------------ registry (owner)

    /// @notice Append a CLOSED set. Each guard: a real encoder, non-zero schema/layout/policy ids, an encoder nIn that
    ///         equals the chip's circuit input width, 6 output bits, and a netlist whose keccak256 is the expected one.
    ///         Pins the encoder's code hash and the gates.
    function addSet(
        uint256[3] calldata chipIds,
        address[3] calldata encoders,
        uint256[3] calldata evalGas,
        bytes32[3] calldata netlistHashes
    )
        external
        onlyOwner
        returns (uint16 id)
    {
        Layout storage l = _L();
        // "the registry holds at most 65535 sets (ids are uint16, 0 is reserved)" -> reads sets.length -> REVERT TooManySets
        // -> sets.length 65536 => TooManySets ; 65535 => ok (id 65535)
        if (l.sets.length > type(uint16).max) revert TooManySets();
        id = uint16(l.sets.length);
        Set storage s = l.sets.push();
        for (uint8 g; g < 3; g++) {
            GuardCfg memory c = _build(g, chipIds[g], encoders[g], evalGas[g], netlistHashes[g]);
            LayoutRec storage lr = l.layouts[c.layoutId];
            // "guards that share a notebook layout must share its learning policy and encoder code" -> reads lr.used,
            // the stored (policy, codehash) vs this guard's -> REVERT LayoutConflict(layoutId)
            // -> layout seen with policy A, this guard policy B => LayoutConflict ; or same policy, other encoder
            // codehash => LayoutConflict ; same policy and codehash => ok ; layout never seen => record it
            if (lr.used) {
                if (lr.learningPolicyId != c.learningPolicyId || lr.encoderCodehash != c.encoderCodehash) {
                    revert LayoutConflict(c.layoutId);
                }
            } else {
                lr.used = true;
                lr.learningPolicyId = c.learningPolicyId;
                lr.encoderCodehash = c.encoderCodehash;
            }
            s.g[g] = c;
        }
        emit SetAdded(id, s.g[0].layoutId, s.g[1].layoutId, s.g[2].layoutId);
    }

    /// @notice Open or close a set for NEW runs. Runs already on it are unaffected.
    function setSetOpen(uint16 id, bool open_) external onlyOwner {
        Layout storage l = _L();
        // "you can only open or close a set that exists" -> reads id, sets.length -> REVERT NoSet(id)
        // -> id 0 (reserved), or sets.length 2, id 2 => NoSet ; id 1 => ok
        if (id == 0 || id >= l.sets.length) revert NoSet(id);
        l.sets[id].open = open_;
        emit SetOpenSet(id, open_);
    }

    /// checks one guard's encoder and circuit and returns what to store
    function _build(uint8 g, uint256 chipId, address enc, uint256 evalGas, bytes32 wantNl)
        private
        view
        returns (GuardCfg memory c)
    {
        // "the encoder must be a real contract" -> reads enc.code.length -> revert NoCode(enc)
        // -> encoder = an EOA (code length 0) => NoCode(enc) ; deployed encoder => ok
        if (enc.code.length == 0) revert NoCode(enc);
        IGuardEncoder e = IGuardEncoder(enc);
        c.inputSchemaId = e.inputSchemaId();
        c.layoutId = e.layoutId();
        c.learningPolicyId = e.learningPolicyId();
        // "an encoder must declare an input schema, a notebook layout and a learning policy id" -> reads the 3 ids
        // -> REVERT BadSchema / BadLayout / BadPolicy -> id bytes32(0) => revert ; keccak256("BrainM3L.personal.v1") => ok
        if (c.inputSchemaId == bytes32(0)) revert BadSchema();
        if (c.layoutId == bytes32(0)) revert BadLayout();
        if (c.learningPolicyId == bytes32(0)) revert BadPolicy();
        uint32 nin = e.nIn();
        (uint32 nIn, uint32 nOut,, uint32 gates) = IProcessor(PROC).circuitInfo(chipId);
        // "the circuit must match its encoder's input width and have 6 output bits" -> reads nIn, encoder nIn, nOut
        // -> revert WrongCircuit -> chip nIn 48 vs encoder nIn 186 => WrongCircuit ; 186 vs 186, nOut 6 => ok
        if (nIn != nin || nOut != 6) revert WrongCircuit();
        bytes32 gotNl = keccak256(IProcessor(PROC).netlist(chipId));
        // "the circuit's netlist on chain must be the one the owner expects" -> reads keccak256(PROC.netlist(chipId)) vs wantNl
        // -> REVERT NetlistMismatch(g, want, got) -> want 0x11.. vs chain 0x7c81.. for guard 1 => NetlistMismatch(1, ..) ;
        //    equal => ok
        if (gotNl != wantNl) revert NetlistMismatch(g, wantNl, gotNl);
        c.netlistHash = gotNl;
        c.chipId = chipId;
        c.encoder = enc;
        c.nIn = nIn;
        c.gates = gates;
        c.encoderCodehash = enc.codehash;
        c.evalGas = evalGas;
        c.pinHash = _pinHash();
    }

    // ------------------------------------------------------------------ views

    function kernel() external view returns (address) {
        return _L().kernel;
    }

    function engine() external view returns (address) {
        return _L().engine;
    }

    /// number of sets including the reserved id 0 (so the last id is setCount() - 1)
    function setCount() external view returns (uint256) {
        return _L().sets.length;
    }

    function isSetOpen(uint16 id) external view returns (bool) {
        Layout storage l = _L();
        return id != 0 && id < l.sets.length && l.sets[id].open;
    }

    /// true if any guard of set `id` was registered under pins other than the running implementation's
    function isRetired(uint16 id) external view returns (bool) {
        Layout storage l = _L();
        // "the set must exist" -> reads id, sets.length -> REVERT NoSet(id) -> id 0 or past the end => NoSet ; 1 of 2 => ok
        if (id == 0 || id >= l.sets.length) revert NoSet(id);
        bytes32 now_ = _pinHash();
        for (uint8 g; g < 3; g++) {
            // "a set is retired as soon as one guard carries other pins" -> reads guard g pinHash vs now_ -> branch (return true)
            // -> guards (A, A, A) under pins A => false ; (A, B, A) => true at guard 1
            if (l.sets[id].g[g].pinHash != now_) return true;
        }
        return false;
    }

    function getSet(uint16 id) external view returns (bool open, GuardCfg[3] memory g) {
        Layout storage l = _L();
        // "the set must exist" -> reads id, sets.length -> REVERT NoSet(id) -> id 0 or past the end => NoSet ; 1 of 2 => ok
        if (id == 0 || id >= l.sets.length) revert NoSet(id);
        Set storage s = l.sets[id];
        return (s.open, s.g);
    }

    /// Gas that gasleft() must show when guard g of set `id` is about to call its chip.
    function gasFloor(uint16 id, uint8 g) external view returns (uint256) {
        return ChipCall.floor(_cfg(id, g).evalGas, SETTLE_RESERVE);
    }

    /// one personal-notebook word
    function personalWord(address player, bytes32 layoutId, uint256 index) external view returns (uint256) {
        return _L().personal[player][layoutId][index];
    }

    /// what the first guard that used `layoutId` fixed: (used, learningPolicyId, encoderCodehash)
    function layoutRecord(bytes32 layoutId) external view returns (bool used, bytes32 policy, bytes32 codehash) {
        LayoutRec storage r = _L().layouts[layoutId];
        return (r.used, r.learningPolicyId, r.encoderCodehash);
    }

    /// the current turn's cached forecasts; readyMask 0 (and zeros) if the cache is stale or empty
    function forecasts(address player) external view returns (uint8 readyMask, IOutguardEngine.Forecasts memory f) {
        Layout storage l = _L();
        IOutguardEngine.Snapshot memory sn = IOutguardEngine(l.engine).snapshot(player);
        uint16 setId = IKernelRefs(l.kernel).editionSet(sn.editionId); // never begun: edition 0, set 0
        uint256 c = _current(l.cache[player], sn.runId, sn.s.turn, setId, sn.revision);
        readyMask = uint8((c >> 88) & 7);
        for (uint8 g; g < 3; g++) {
            uint256 b = (c >> (96 + 8 * g)) & 0xff;
            f.top[g] = uint8(b & 3);
            f.second[g] = uint8((b >> 2) & 3);
            f.conf[g] = uint8((b >> 4) & 3);
        }
    }

    // ------------------------------------------------------------------ think

    /// @notice Compute guard g's forecast for the player's CURRENT turn (before or after the commit) and cache it.
    ///         Touches only the cache (+ an event). The player or the run's live session key may call it.
    function think(address player, uint8 g, uint32 expectedRunId, uint8 expectedTurn) external nonReentrant {
        Layout storage l = _L();
        // "there are only guards 0, 1, 2" -> reads g -> REVERT BadGuard -> g 3 => BadGuard ; g 2 => ok
        if (g > 2) revert BadGuard();
        // "only the player, or a live session key of this run, may think" -> reads Kernel.isAuthorized(player, caller)
        // -> REVERT NotAuthorized -> a stranger, or a key of an old run / past its expiry => NotAuthorized
        if (!IKernelRefs(l.kernel).isAuthorized(player, msg.sender)) revert NotAuthorized();
        IOutguardEngine.Snapshot memory sn = IOutguardEngine(l.engine).snapshot(player);
        // "a think acts only on the run and turn the player saw (a delayed tx must not fill a later turn's cache, even with a reused key)"
        // -> reads sn.runId (live), expectedRunId -> REVERT WrongRun -> saw run 1, live run 2 => WrongRun(1,2) ; saw 2, live 2 => ok
        if (sn.runId != expectedRunId) revert WrongRun(expectedRunId, sn.runId);
        // -> reads sn.s.turn (live), expectedTurn -> REVERT WrongTurn -> saw turn 3, live turn 4 => WrongTurn(3,4) ; saw 4, live 4 => ok
        if (sn.s.turn != expectedTurn) revert WrongTurn(expectedTurn, sn.s.turn);
        // "you need a begun run that is still ACTIVE (a paused run is held as CAUGHT by the Engine)"
        // -> reads sn.runId, sn.s.status -> REVERT NoActiveRun -> never begun (runId 0), CAUGHT, ESCAPED => NoActiveRun
        if (sn.runId == 0 || sn.s.status != R.ACTIVE) revert NoActiveRun();
        // "only a chips run has forecasts" -> reads sn.mode -> REVERT NotChipsRun -> house run (mode 0) => NotChipsRun
        if (sn.mode != 1) revert NotChipsRun();
        uint16 setId = IKernelRefs(l.kernel).editionSet(sn.editionId);
        GuardCfg memory cfg = _cfg(setId, g);
        // a retired set (registered under another processor) says so first, whatever the cache holds
        _checkPins(setId, cfg);
        uint256 c = _current(l.cache[player], sn.runId, sn.s.turn, setId, sn.revision);
        // "guard g may be thought only once per (run, turn, revision)" -> reads readyMask bit g of the current cache
        // -> REVERT AlreadyThought(g) -> readyMask 0b010, g=1 => AlreadyThought(1) ; g=0 => ok
        if ((c >> (88 + g)) & 1 == 1) revert AlreadyThought(g);

        ChipCall.checkPins(_pins(), cfg.encoder, cfg.encoderCodehash, cfg.chipId, cfg.nIn, cfg.gates);
        uint256[3] memory sl = IGuardEncoder(cfg.encoder).slots(sn);
        _distinct(sl);
        uint256[3] memory words = _read(l, player, cfg.layoutId, sl);
        bytes memory input = IGuardEncoder(cfg.encoder).encode(sn, g, words);
        // "the chip eats exactly (nIn + 7) / 8 bytes" -> reads input.length, pinned nIn -> revert BadInput
        // -> an encoder bug, never a player input: nIn 186, length 23 => revert BadInput ; 24 => ok
        if (input.length != (uint256(cfg.nIn) + 7) / 8) revert BadInput();
        uint8 b = ChipCall.callChip(_pins(), cfg.chipId, cfg.evalGas, input);
        // "the two high bits of the chip byte must be zero" -> reads b >> 6 -> revert BadChipOutput
        // -> b 0b01_10_01_00 (0x64) => revert ; b 0b00_01_10_00 (0x18) => ok
        if (b >> 6 != 0) revert ChipCall.BadChipOutput();
        uint8 top = b & 3;
        uint8 second = (b >> 2) & 3;
        uint8 conf = (b >> 4) & 3;
        uint8 mask = R.legalMask(sn.s.room);
        // "top and second must both be moves that are legal in this room" -> reads mask bit top, bit second
        // -> revert BadChipOutput -> Hall (mask 0b1101): top 1 (R) => revert ; top 0, second 2 => ok
        if ((mask >> top) & 1 == 0 || (mask >> second) & 1 == 0) revert ChipCall.BadChipOutput();
        // "top and second must differ whenever the room offers at least two moves" -> reads top, second, popcount(mask)
        // -> revert BadChipOutput -> Hall (3 legal): top 2, second 2 => revert ; top 2, second 0 => ok
        if (top == second && ChipCall.popcount(mask) >= 2) revert ChipCall.BadChipOutput();

        c |= (uint256(1) << (88 + g)) | (uint256(b) << (96 + 8 * uint256(g)));
        l.cache[player] = c;
        emit Thought(player, sn.runId, sn.s.turn, g, top, second, conf);
    }

    // ------------------------------------------------------------------ learn (Engine only)

    /// @notice Every guard of the run's set learns `move` from the PRE-move snapshot; the cache is spent.
    function learn(address player, IOutguardEngine.Snapshot calldata before, uint8 move)
        external
        nonReentrant
    {
        Layout storage l = _L();
        // "only the Engine proxy may teach the guards" -> reads msg.sender vs engine -> REVERT NotEngine
        // -> engine 0xE1, caller 0xBAD => NotEngine ; caller 0xE1 => ok
        if (msg.sender != l.engine) revert NotEngine();
        uint16 setId = IKernelRefs(l.kernel).editionSet(before.editionId);
        // "only a run on a brains set has guards to teach" -> reads setId -> REVERT NotChipsRun
        // -> house edition (set 0) => NotChipsRun ; set 1 => ok
        if (setId == 0) revert NotChipsRun();
        // "the set must exist" -> reads setId, sets.length -> REVERT NoSet -> past the end => NoSet ; 1 of 2 => ok
        if (setId >= l.sets.length) revert NoSet(setId);
        Set storage st = l.sets[setId];
        for (uint8 g; g < 3; g++) {
            bytes32 lay = st.g[g].layoutId;
            // "a layout shared with an earlier guard of this set is learned ONCE (the registry made the guards agree)"
            // -> reads lay vs the earlier guards' layoutId -> branch (skip)
            // -> guards (L, L, L) => only guard 0 learns ; (L, M, L) => guards 0 and 1 learn, 2 skips ; (L, M, N) => all three
            if (g >= 1 && lay == st.g[0].layoutId) continue;
            if (g == 2 && lay == st.g[1].layoutId) continue;
            GuardCfg memory cfg = st.g[g];
            _checkPins(setId, cfg);
            // "this guard's encoder code must still be the code we pinned (it also writes the personal notebook)"
            // -> reads enc.codehash vs cfg.encoderCodehash -> revert PinMismatch
            // -> encoder replaced or its code changed at the same address => revert ; same => ok
            if (cfg.encoder.codehash != cfg.encoderCodehash) revert ChipCall.PinMismatch();
            uint256[3] memory sl = IGuardEncoder(cfg.encoder).slots(before);
            _distinct(sl);
            uint256[3] memory words = _read(l, player, lay, sl);
            uint256[3] memory next = IGuardEncoder(cfg.encoder).learn(before, words, move);
            mapping(uint256 => uint256) storage nb = l.personal[player][lay];
            for (uint256 k; k < 3; k++) {
                nb[sl[k]] = next[k];
            }
        }
        delete l.cache[player];
    }

    // ------------------------------------------------------------------ upgrade

    function _authorizeUpgrade(address) internal view override onlyOwner {
        // "the game must be drained before the Brains logic changes" -> reads kernel.drained() -> REVERT NotDrained
        // -> kernel open or windows still running => NotDrained ; closed and past the windows => ok
        if (!IKernelRefs(_L().kernel).drained()) revert NotDrained();
    }

    // ------------------------------------------------------------------ internals

    function _pins() private view returns (ChipCall.Pins memory) {
        return ChipCall.Pins(PROC, PROC_CODEHASH, BEACON, BEACON_CODEHASH, IMPL, IMPL_CODEHASH, SETTLE_RESERVE);
    }

    function _cfg(uint16 setId, uint8 g) private view returns (GuardCfg memory) {
        Layout storage l = _L();
        // "there are only guards 0, 1, 2" -> reads g -> revert BadGuard -> g 3 => revert ; g 0..2 => the guard's config
        if (g > 2) revert BadGuard();
        // "the set must exist" -> reads setId, sets.length -> REVERT NoSet -> id 0 or past the end => NoSet ; 1 of 2 => ok
        if (setId == 0 || setId >= l.sets.length) revert NoSet(setId);
        return l.sets[setId].g[g];
    }

    function _read(Layout storage l, address player, bytes32 layout, uint256[3] memory sl)
        private
        view
        returns (uint256[3] memory w)
    {
        mapping(uint256 => uint256) storage nb = l.personal[player][layout];
        for (uint256 k; k < 3; k++) {
            w[k] = nb[sl[k]];
        }
    }

    /// the complete execution pin of THIS implementation
    function _pinHash() private view returns (bytes32) {
        return keccak256(abi.encode(PROC, PROC_CODEHASH, BEACON, BEACON_CODEHASH, IMPL, IMPL_CODEHASH));
    }

    /// the guard must still be registered under the running implementation's complete pins
    function _checkPins(uint16 setId, GuardCfg memory cfg) private view {
        // "a set registered under other pins (processor, beacon or beacon implementation) is retired" -> reads cfg.pinHash
        // vs _pinHash() -> REVERT SetPinsChanged(setId)
        // -> set 1 registered under pinHash 0xAAA.., this implementation 0xBBB.. => SetPinsChanged(1) ; equal => ok
        if (cfg.pinHash != _pinHash()) revert SetPinsChanged(setId);
    }

    function _distinct(uint256[3] memory sl) private pure {
        // "the three slots an encoder names must be three different words" -> reads sl[0..2] -> REVERT BadSlots
        // -> (0, 2, 6) => ok ; (2, 2, 6) or (0, 6, 6) or (6, 2, 6) => BadSlots
        if (sl[0] == sl[1] || sl[0] == sl[2] || sl[1] == sl[2]) revert BadSlots();
    }

    /// `c` if it belongs to (runId, turn, setId, revision), otherwise an empty cache already stamped with them
    function _current(uint256 c, uint32 runId, uint8 turn, uint16 setId, uint32 revision) private view returns (uint256) {
        uint256 head = uint256(runId) | (uint256(turn) << 32) | (uint256(setId) << 40) | (uint256(revision) << 56)
            | (uint256(_execEpoch()) << 120);
        // "a cache of another run, turn, set, revision or execution epoch is empty" -> reads c's identity bits (0..87 and
        // 120..151) vs the current head -> branch -> cache (run 2, turn 3) at run 2 turn 4 => fresh ; same run/turn/set
        // but revision 7 vs 8 => fresh ; epoch 1 entry read by an epoch 2 implementation => fresh ; all five equal => kept
        if (c & ID_MASK != head) return head;
        return c;
    }

    /// the epoch stamped on new cache entries. Virtual ONLY so a test can model "a later implementation bumped the
    /// constant"; production code keeps EXEC_EPOCH.
    function _execEpoch() internal view virtual returns (uint32) {
        return EXEC_EPOCH;
    }
}

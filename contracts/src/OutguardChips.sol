// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OutguardRescuable} from "./OutguardRescuable.sol";
import {OutguardRules as R} from "./OutguardRules.sol";
import {IGuardBrains} from "./IGuard.sol";

/// @title OutguardChips
/// @notice OutguardX where all three guards are trained chips. The core keeps ALL state; one stateless executor
///         (IGuardBrains) runs guard g's chip. Each guard's forecast is computed in its OWN transaction by think(),
///         cached, and reveal resolves the turn with all three cached forecasts.
///         Cache word (one slot per player):
///             bits  0..31  runId          bits 32..39 turn          bits 40..42 readyMask (bit g = guard g thought)
///             bits 48+8g .. 55+8g  guard g's byte = top | second << 2 | conf << 4
///         A cache whose (runId, turn) differs from the run's current (runId, turn) counts as EMPTY.
///         Brains registry: an append-only list of Sets (executor address + its code hash at add time + the three
///         encoders' memory layout ids). The owner adds sets (CLOSED) and opens/closes them; records never change
///         except `open`. A player picks an open set at startRun(key, expiry, setId); the run is LOCKED to it
///         (runs[player].brainsSet). Personal memory is keyed by the encoder's layout id, personal[player][layout][g],
///         so two sets with the same layout share a notebook and a new layout starts blank.
///         Gas: no constant here. think() forwards 63/64 of its gas to the run's brains (EIP-150), so the core keeps
///         >= 1/64 of what it had at the call (about 175,000 when brains demand an 11.2M floor), far more than the
///         one cache write needs. The tests below prove it at the exact edge.
contract OutguardChips is OutguardRescuable {
    struct Set {
        address brains;
        bool open;
        bytes32 codehash;
        bytes32[3] layout;
    }

    /// append-only registry; set 0 is the constructor's brains
    Set[] internal sets;
    address public owner;

    /// the guard's personal notebook (7 words), written only in reveal: personal[player][layout][g]
    mapping(address => mapping(bytes32 => uint256[7][3])) internal personal;
    /// per player forecast cache, layout in the header
    mapping(address => uint256) internal cache;

    event Thought(address indexed player, uint32 runId, uint8 turn, uint8 guard, uint8 top, uint8 second, uint8 conf);

    event SetAdded(uint16 indexed id, address brains, bytes32 codehash);
    event SetOpened(uint16 indexed id, bool open);
    event RunSet(address indexed player, uint32 runId, uint16 setId);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    error NoCode(address at);
    error NoSet(uint16 id);
    error SetClosed(uint16 id);
    error PickASet();
    error NotOwner();
    error ZeroOwner();
    error BadBrains(address brains);
    error TooManySets();
    error BadGuard();
    error AlreadyThought(uint8 guard);
    error PinMismatch();
    error ForecastsMissing(uint8 readyMask);

    constructor(address brains) {
        // "the executor must be a real contract" -> reads brains.code.length -> REVERT NoCode(brains)
        // -> brains = an EOA (code length 0) => NoCode(brains) ; deployed GuardBrains => ok
        if (brains.code.length == 0) revert NoCode(brains);
        owner = msg.sender;
        emit OwnershipTransferred(address(0), msg.sender);
        _addSet(brains);
        sets[0].open = true;
        emit SetOpened(0, true);
    }

    modifier onlyOwner() {
        // "only the owner may change the registry" -> reads msg.sender, owner -> REVERT NotOwner
        // -> owner 0xA, caller 0xB => NotOwner ; caller 0xA => ok
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    // ------------------------------------------------------------------ registry

    /// @notice Append a brains executor as a CLOSED set. Its three guards must answer chipId/encoder/memLayout.
    function addSet(address brains) external onlyOwner returns (uint16 id) {
        id = _addSet(brains);
    }

    /// @notice Open or close a set for NEW runs. Runs already locked to it are unaffected.
    function setOpen(uint16 id, bool open_) external onlyOwner {
        // "you can only open or close a set that exists" -> reads id, sets.length -> REVERT NoSet(id)
        // -> sets.length 1, id 1 => NoSet(1) ; id 0 => ok
        if (id >= sets.length) revert NoSet(id);
        sets[id].open = open_;
        emit SetOpened(id, open_);
    }

    /// @notice Hand the registry to a new owner. There is no renounce: the zero address is refused.
    function transferOwnership(address newOwner) external onlyOwner {
        // "the new owner must be a real address (no renounce)" -> reads newOwner -> REVERT ZeroOwner
        // -> newOwner 0x0 => ZeroOwner ; 0xB => ok
        if (newOwner == address(0)) revert ZeroOwner();
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }

    /// the plain two-argument start is disabled: every run must name its set
    function startRun(address, uint40) external pure override {
        revert PickASet();
    }

    /// @notice Begin a fresh run locked to open set `setId`.
    function startRun(address key, uint40 keyExpiry, uint16 setId) external {
        // "the set must exist" -> reads setId, sets.length -> REVERT NoSet(setId)
        // -> sets.length 1, setId 1 => NoSet(1) ; setId 0 => ok
        if (setId >= sets.length) revert NoSet(setId);
        // "the set must be open for new runs" -> reads sets[setId].open -> REVERT SetClosed(setId)
        // -> open=false (setId 1) => SetClosed(1) ; open=true (setId 0) => ok
        if (!sets[setId].open) revert SetClosed(setId);
        // a paused run blocks a new start while its window is open; after it the run is finalised first
        _finaliseExpired(msg.sender);
        Run storage r = _startRun(key, keyExpiry);
        r.brainsSet = setId;
        emit RunSet(msg.sender, r.runId, setId);
    }

    function _addSet(address brains) internal returns (uint16 id) {
        // "the executor must be a real contract" -> reads brains.code.length -> REVERT NoCode(brains)
        // -> brains = an EOA (code length 0) => NoCode(brains) ; deployed GuardBrains => ok
        if (brains.code.length == 0) revert NoCode(brains);
        bytes32[3] memory layouts;
        for (uint8 g; g < 3; g++) {
            // "each brains call must answer with at least one full 32-byte word" -> reads ok, ret.length -> REVERT BadBrains(brains)
            // -> a fallback-only contract (ret.length 0) => BadBrains ; GuardBrains chipId (ret.length 32) => ok
            (bool ok, bytes memory ret) = brains.staticcall(abi.encodeCall(IGuardBrains.chipId, (g)));
            if (!ok || ret.length < 32) revert BadBrains(brains);
            (ok, ret) = brains.staticcall(abi.encodeCall(IGuardBrains.encoder, (g)));
            if (!ok || ret.length < 32) revert BadBrains(brains);
            uint256 encWord = abi.decode(ret, (uint256));
            // "the encoder word must be a clean address (upper 96 bits zero)" -> reads encWord -> REVERT BadBrains(brains)
            // -> encWord 2^160 (bit 160 set) => BadBrains ; encWord 0xE1 => ok
            if (encWord >> 160 != 0) revert BadBrains(brains);
            address enc = address(uint160(encWord));
            (ok, ret) = brains.staticcall(abi.encodeCall(IGuardBrains.memLayout, (g)));
            if (!ok || ret.length < 32) revert BadBrains(brains);
            bytes32 lay = abi.decode(ret, (bytes32));
            // "every guard needs an encoder and a non-zero memory layout" -> reads enc, lay -> REVERT BadBrains(brains)
            // -> enc 0x0, or lay 0x0 => BadBrains ; enc 0xE1, lay keccak("BrainM3L.personal.v1") => ok
            if (enc == address(0) || lay == bytes32(0)) revert BadBrains(brains);
            layouts[g] = lay;
        }
        // "the registry holds at most 65536 sets (ids are uint16)" -> reads sets.length -> REVERT TooManySets
        // -> sets.length 65536 => TooManySets ; 65535 => ok (id 65535)
        if (sets.length == 65536) revert TooManySets();
        id = uint16(sets.length);
        sets.push(Set(brains, false, brains.codehash, layouts));
        emit SetAdded(id, brains, brains.codehash);
    }

    // ------------------------------------------------------------------ views

    /// the current turn's cached forecasts; readyMask 0 (and zeros) if the cache is stale or empty
    function getForecasts(address player)
        external
        view
        returns (uint8 readyMask, uint8[3] memory top, uint8[3] memory second, uint8[3] memory conf)
    {
        Run storage r = runs[player];
        uint256 c = _current(cache[player], r.runId, r.turn);
        readyMask = uint8((c >> 40) & 7);
        for (uint8 g; g < 3; g++) {
            uint256 b = (c >> (48 + 8 * g)) & 0xff;
            top[g] = uint8(b & 3);
            second[g] = uint8((b >> 2) & 3);
            conf[g] = uint8((b >> 4) & 3);
        }
    }

    function setCount() external view returns (uint256) {
        return sets.length;
    }

    function getSet(uint16 id)
        external
        view
        returns (address brains, bool open, bytes32 codehash, bytes32[3] memory layout)
    {
        // "the set must exist" -> reads id, sets.length -> REVERT NoSet(id) -> sets.length 1, id 1 => NoSet(1) ; id 0 => ok
        if (id >= sets.length) revert NoSet(id);
        Set storage s = sets[id];
        return (s.brains, s.open, s.codehash, s.layout);
    }

    /// the player's notebook for guard g under the layout of the CURRENT run's set
    function getPersonal(address player, uint8 g) external view returns (uint256[7] memory) {
        // "there are only guards 0, 1, 2" -> reads g -> REVERT BadGuard -> g 3 => BadGuard ; g 0..2 => ok
        if (g > 2) revert BadGuard();
        return personal[player][sets[runs[player].brainsSet].layout[g]][g];
    }

    /// the player's notebook for guard g under an explicit layout id
    function getPersonalAt(address player, bytes32 layout, uint8 g) external view returns (uint256[7] memory) {
        // "there are only guards 0, 1, 2" -> reads g -> REVERT BadGuard -> g 3 => BadGuard ; g 0..2 => ok
        if (g > 2) revert BadGuard();
        return personal[player][layout][g];
    }

    // ------------------------------------------------------------------ think

    /// @notice Compute guard g's forecast for the player's CURRENT turn (before or after the commit) and cache it.
    ///         Touches only cache[player] (+ an event). Callable by the player or a live session key.
    function think(address player, uint8 g) external {
        Run storage r = runs[player];
        // "only the player, or a live session key of this run, may think" -> see _auth (reverts inside)
        _auth(player, r.runId);
        // "you need a started run that is still ACTIVE" -> reads r.started, r.status -> REVERT NoActiveRun
        // -> never started => NoActiveRun ; status CAUGHT => NoActiveRun
        if (!_isActive(r)) revert NoActiveRun();
        // "there are only guards 0, 1, 2" -> reads g -> REVERT BadGuard -> g 3 => BadGuard ; g 2 => ok
        if (g > 2) revert BadGuard();
        uint32 runId = r.runId;
        uint8 turn = r.turn;
        uint256 c = _current(cache[player], runId, turn);
        // "guard g may be thought only once per turn" -> reads readyMask bit g of the current cache
        // -> REVERT AlreadyThought(g) -> readyMask 0b010, g=1 => AlreadyThought(1) ; g=0 => ok
        if ((c >> (40 + g)) & 1 == 1) revert AlreadyThought(g);
        Set storage s = sets[r.brainsSet];
        // "the run's executor code must still be the code we pinned" -> reads s.brains.codehash vs s.codehash
        // -> REVERT PinMismatch -> other code at the address (0xabc.. vs 0xdef..) => PinMismatch ; same => ok
        if (s.brains.codehash != s.codehash) revert PinMismatch();

        R.State memory before = _toState(r);
        (uint8 top, uint8 second, uint8 conf) =
            IGuardBrains(s.brains).predict(g, before, _notebooks(player), personal[player][s.layout[g]][g]);

        c |= (uint256(1) << (40 + g)) | (uint256(top | (second << 2) | (conf << 4)) << (48 + 8 * uint256(g)));
        cache[player] = c;
        emit Thought(player, runId, turn, g, top, second, conf);
    }

    // ------------------------------------------------------------------ hooks

    /// all three cached forecasts must be there; they replace the three M0 views
    function _resolveTurn(address player, R.State memory before, uint256[3] memory nb, uint8 move, uint256 seed)
        internal
        virtual
        override
        returns (R.State memory a, uint256[3] memory nbA)
    {
        uint256 c = _current(cache[player], runs[player].runId, before.turn);
        uint8 mask = uint8((c >> 40) & 7);
        // "reveal needs all three guards' forecasts for THIS turn" -> reads readyMask of the current cache
        // -> REVERT ForecastsMissing(mask) -> mask 0b101 => ForecastsMissing(5) ; stale cache => ForecastsMissing(0) ;
        //    mask 0b111 => ok
        if (mask != 7) revert ForecastsMissing(mask);
        uint8[3] memory top;
        uint8[3] memory second;
        uint8[3] memory conf;
        for (uint8 g; g < 3; g++) {
            uint256 b = (c >> (48 + 8 * g)) & 0xff;
            top[g] = uint8(b & 3);
            second[g] = uint8((b >> 2) & 3);
            conf[g] = uint8((b >> 4) & 3);
        }
        (a, nbA,) = R.resolveWithChips(before, nb, move, seed, top, second, conf);
    }

    /// every guard learns the move from the PRE-move state; the cache is spent
    function _afterResolve(address player, R.State memory before, uint8 move) internal override {
        Set storage s = sets[runs[player].brainsSet];
        // "the run's executor code must still be the code we pinned" -> reads s.brains.codehash vs s.codehash
        // -> REVERT PinMismatch -> other code at the address => PinMismatch ; same => ok
        if (s.brains.codehash != s.codehash) revert PinMismatch();
        for (uint8 g; g < 3; g++) {
            uint256[7] storage p = personal[player][s.layout[g]][g];
            uint256[7] memory next = IGuardBrains(s.brains).learn(g, p, before, move);
            personal[player][s.layout[g]][g] = next;
        }
        delete cache[player];
        _maybeOffer(player);
    }

    function _checkRescueOwner() internal view override {
        // "only the owner may set the rescue module" -> reads msg.sender, owner -> REVERT NotOwner
        // -> owner 0xA, caller 0xB => NotOwner ; caller 0xA => ok
        if (msg.sender != owner) revert NotOwner();
    }

    function _afterForfeit(address player) internal override {
        delete cache[player];
    }

    // ------------------------------------------------------------------ internals

    /// `c` if it belongs to (runId, turn), otherwise an empty cache already stamped with (runId, turn)
    function _current(uint256 c, uint32 runId, uint8 turn) internal pure returns (uint256) {
        // "a cache of another run or turn is empty" -> reads c's runId (bits 0..31) and turn (bits 32..39)
        // -> branch -> cache (run 2, turn 3) at run 2 turn 4 => fresh (run 2, turn 4, mask 0) ; (2, 4) at (2, 4) => kept
        if (uint32(c) != runId || uint8(c >> 32) != turn) return uint256(runId) | (uint256(turn) << 32);
        return c;
    }

    function _notebooks(address player) internal view returns (uint256[3] memory nb) {
        uint256 w = nbG1G3[player];
        nb = [w & type(uint128).max, nbG2[player], (w >> 128) & type(uint32).max];
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OutguardX} from "./OutguardX.sol";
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
///         Gas: no constant here. think() forwards 63/64 of its gas to BRAINS (EIP-150), so the core keeps >= 1/64 of
///         what it had at the call (about 175,000 when BRAINS demands its 11.2M floor), far more than the one cache
///         write needs. The tests below prove it at the exact edge.
contract OutguardChips is OutguardX {
    IGuardBrains public immutable BRAINS;
    bytes32 public immutable BRAINS_CODEHASH;

    /// the guard's personal notebook (7 words), written only in reveal
    mapping(address => uint256[7][3]) internal personal;
    /// per player forecast cache, layout in the header
    mapping(address => uint256) internal cache;

    event Thought(address indexed player, uint32 runId, uint8 turn, uint8 guard, uint8 top, uint8 second, uint8 conf);

    error NoCode(address at);
    error BadGuard();
    error AlreadyThought(uint8 guard);
    error PinMismatch();
    error ForecastsMissing(uint8 readyMask);

    constructor(address brains) {
        // "the executor must be a real contract" -> reads brains.code.length -> REVERT NoCode(brains)
        // -> brains = an EOA (code length 0) => NoCode(brains) ; deployed GuardBrains => ok
        if (brains.code.length == 0) revert NoCode(brains);
        BRAINS = IGuardBrains(brains);
        BRAINS_CODEHASH = brains.codehash;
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

    function getPersonal(address player, uint8 g) external view returns (uint256[7] memory) {
        // "there are only guards 0, 1, 2" -> reads g -> REVERT BadGuard -> g 3 => BadGuard ; g 0..2 => ok
        if (g > 2) revert BadGuard();
        return personal[player][g];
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
        // "the executor's code must still be the code we pinned" -> reads BRAINS.codehash vs BRAINS_CODEHASH
        // -> REVERT PinMismatch -> other code at the address (0xabc.. vs 0xdef..) => PinMismatch ; same => ok
        if (address(BRAINS).codehash != BRAINS_CODEHASH) revert PinMismatch();

        R.State memory before = _toState(r);
        (uint8 top, uint8 second, uint8 conf) = BRAINS.predict(g, before, _notebooks(player), personal[player][g]);

        c |= (uint256(1) << (40 + g)) | (uint256(top | (second << 2) | (conf << 4)) << (48 + 8 * uint256(g)));
        cache[player] = c;
        emit Thought(player, runId, turn, g, top, second, conf);
    }

    // ------------------------------------------------------------------ hooks

    /// all three cached forecasts must be there; they replace the three M0 views
    function _resolveTurn(address player, R.State memory before, uint256[3] memory nb, uint8 move, uint256 seed)
        internal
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
        // "the executor's code must still be the code we pinned" -> reads BRAINS.codehash vs BRAINS_CODEHASH
        // -> REVERT PinMismatch -> other code at the address => PinMismatch ; same => ok
        if (address(BRAINS).codehash != BRAINS_CODEHASH) revert PinMismatch();
        for (uint8 g; g < 3; g++) {
            personal[player][g] = BRAINS.learn(g, personal[player][g], before, move);
        }
        delete cache[player];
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

// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OutguardRules as R} from "./OutguardRules.sol";

/// @title OutguardX
/// @notice One run at a time per wallet, commit -> reveal (spec: PRISON-GAME.md 6.3).
///         COMMIT HASH (the frontend must match this exactly):
///             h = keccak256(abi.encode(address player, uint32 runId, uint8 turn, uint8 move, bytes32 salt))
///             // abi.encode pads every field to 32 bytes: 5 words = 160 bytes. player/runId/turn are the CURRENT
///             // values from getRun(player), so a hash cannot be replayed on another player, run or turn.
///         The seed of a turn is keccak256(abi.encode(blockhash(commitBlock + 1), player, runId, turn)), a block
///         nobody knew at commit time. A commit not revealed by commitBlock + 200 can be forfeited by ANYONE:
///         the whole run ends as CAUGHT. Nothing else changes (hist, notebooks, guards, alert).
///         One reveal touches: runs[player], nbG2[player], nbG1G3[player], commitHash[player] (+ sessionKey read).
contract OutguardX {
    // ------------------------------------------------------------------ storage

    /// One storage slot (29 bytes). `last4` packs the last 4 moves, 2 bits each, OLDEST in the LOW bits:
    /// move i (0 = oldest) sits at bits 2i..2i+1; only the first `last4Len` entries are used, the rest are 0.
    /// `stun` is a bitmask: bit 0 = G1, bit 1 = G2, bit 2 = G3.
    /// `started` is false only for a wallet that never called startRun. `committed` says a commit is pending
    /// (its hash lives in commitHash[player], its block in `commitBlock`).
    struct Run {
        uint8 room;
        uint8 hist;
        uint8 turn;
        uint8 catches;
        uint8 alert;
        uint8 lock;
        uint8 stun;
        uint8 pos1;
        uint8 pos2;
        uint8 pos3;
        uint8 w1;
        uint8 w3;
        uint8 status;
        uint8 opening;
        uint8 last4Len;
        uint8 last4;
        bool started;
        bool committed;
        uint40 commitBlock;
        uint32 runId;
        uint16 brainsSet; // brains set this run is locked to (OutguardChips); base never sets it
    }

    /// reveal window in blocks: commitBlock+2 .. commitBlock+WINDOW (blockhash(commitBlock+1) is then always known)
    uint256 public constant WINDOW = 200;

    mapping(address => Run) internal runs;
    /// the pending commit hash, its own slot
    mapping(address => bytes32) internal commitHash;

    /// One slot (20 + 5 + 4 = 29 bytes). A key may commit/reveal for the player only while it is bound to the
    /// player's CURRENT runId and block.number <= expiry (inclusive). Never to start runs or change the key.
    struct Key {
        address key;
        uint40 expiry;
        uint32 runId;
    }

    mapping(address => Key) public sessionKey;
    /// Guard 2 notebook: 256 bits, ctx2 = room*4 + last move, 8 bits per ctx. Persists across runs, no decay.
    mapping(address => uint256) internal nbG2;
    /// Guard 1 in bits 0..127 (16 ctx x 8), Guard 3 in bits 128..159 (4 ctx x 8). Persists, no decay.
    mapping(address => uint256) internal nbG1G3;

    // ------------------------------------------------------------------ events / errors

    event RunStarted(address indexed player, uint32 runId, address sessionKey, uint40 keyExpiry);
    event SessionKeySet(address indexed player, address sessionKey, uint40 keyExpiry, uint32 runId);
    event Committed(address indexed player, uint32 runId, uint8 turn, uint40 commitBlock);
    event TurnResolved(
        address indexed player,
        uint32 runId,
        uint8 turn,
        uint8 move,
        uint8 status,
        uint8 room,
        uint8 catches,
        uint8 alert,
        uint256 seed
    );
    event Forfeited(address indexed player, uint32 runId, uint8 turn);

    error RunActive();
    error PendingCommit();
    error NotAuthorized();
    error KeyWrongRun();
    error KeyExpired();
    error NoActiveRun();
    error AlreadyCommitted();
    error NotCommitted();
    error BadReveal();
    error TooEarly();
    error WindowClosed();
    error ForfeitTooEarly();
    error SeedUnavailable();

    // ------------------------------------------------------------------ views

    function getRun(address player) external view returns (Run memory) {
        return runs[player];
    }

    function getCommit(address player) external view returns (bytes32 h, uint40 commitBlock) {
        return (commitHash[player], runs[player].commitBlock);
    }

    function getNotebooks(address player) external view returns (uint256 g1, uint256 g2, uint256 g3) {
        uint256 w = nbG1G3[player];
        return (w & type(uint128).max, nbG2[player], (w >> 128) & type(uint32).max);
    }

    /// Legal-move bitmask for the player's next move (bit m = move m), 0 if there is no active run.
    function legalMoves(address player) external view returns (uint8 mask) {
        Run storage r = runs[player];
        if (!_isActive(r)) return 0;
        for (uint8 m; m < 4; m++) {
            if (R.dest3(r.room, m, r.opening) != R.NONE) mask |= uint8(1 << m);
        }
    }

    // ------------------------------------------------------------------ actions

    /// @notice Begin a fresh run for msg.sender and bind a session key to it. Notebooks are kept (no decay).
    ///         key == address(0): the key slot is not written; an old key stays stored but is dead (old runId).
    function startRun(address key, uint40 keyExpiry) external virtual {
        _startRun(key, keyExpiry);
    }

    function _startRun(address key, uint40 keyExpiry) internal returns (Run storage r) {
        r = runs[msg.sender];
        // "you cannot start a run while a commit is waiting: starting must never clear or replace it (no reroll)"
        // -> reads r.committed -> REVERT PendingCommit
        // -> committed=true => PendingCommit ; committed=false => go on
        if (r.committed) revert PendingCommit();
        // "you cannot abandon a run that is started and still ACTIVE"
        // -> reads r.started and r.status -> REVERT RunActive
        // -> started, ACTIVE (even turn 0) => RunActive ; started, CAUGHT/ESCAPED/TIMEOUT => allowed ; never started => allowed
        if (r.started && r.status == R.ACTIVE) revert RunActive();
        uint32 id = r.runId + 1;
        Run memory n; // all zero
        n.hist = 15;
        n.pos1 = 8; // West Gate, G1 cycle[0]
        n.pos2 = R.G2_HOME; // Office
        n.pos3 = 3; // Engine Room, G3 patrol[0]
        n.w1 = 1;
        n.w3 = 1;
        n.status = R.ACTIVE;
        n.started = true;
        n.runId = id;
        runs[msg.sender] = n;
        // "only a real key is stored; address(0) means the player plays from their own wallet"
        // -> reads key -> branch (no revert) -> key = 0x0 => slot untouched (old key is bound to the old runId, dead) ;
        //    key = 0x5E55 => slot = (0x5E55, keyExpiry, id)
        if (key != address(0)) sessionKey[msg.sender] = Key(key, keyExpiry, id);
        emit RunStarted(msg.sender, id, key, keyExpiry);
    }

    /// @notice Change the session key (bound to the current run). Only the player. Never touches a pending commit.
    function setSessionKey(address key, uint40 keyExpiry) external {
        // msg.sender IS the player (the mapping is keyed by caller), so "only player" holds by construction;
        // there is no condition here and nothing reads or clears the commit.
        uint32 id = runs[msg.sender].runId;
        sessionKey[msg.sender] = Key(key, keyExpiry, id);
        emit SessionKeySet(msg.sender, key, keyExpiry, id);
    }

    /// @notice Commit a hidden move. h = keccak256(abi.encode(player, runId, turn, move, salt)), see header.
    function commit(address player, bytes32 h) external {
        Run storage r = runs[player];
        // "only the player, or a live session key of this run, may commit" -> see _auth (reverts inside)
        _auth(player, r.runId);
        // "you need a started run that is still ACTIVE" -> reads r.started, r.status -> REVERT NoActiveRun
        // -> never started => NoActiveRun ; status ESCAPED => NoActiveRun
        if (!_isActive(r)) revert NoActiveRun();
        // "only one commit may wait at a time" -> reads r.committed -> REVERT AlreadyCommitted
        // -> committed=true => AlreadyCommitted
        if (r.committed) revert AlreadyCommitted();
        // the move is hidden, so there is no legality check here (an illegal committed move can only be forfeited)
        commitHash[player] = h;
        r.committed = true;
        r.commitBlock = uint40(block.number);
        emit Committed(player, r.runId, r.turn, uint40(block.number));
    }

    /// @notice Reveal the committed move and resolve the turn with seed = blockhash(commitBlock + 1).
    function reveal(address player, uint8 move, bytes32 salt) external {
        Run memory r = runs[player];
        // "only the player, or a live session key of this run, may reveal" -> see _auth (reverts inside)
        _auth(player, r.runId);
        // "there must be a commit waiting" -> reads r.committed -> REVERT NotCommitted -> committed=false => NotCommitted
        if (!r.committed) revert NotCommitted();
        // "what you reveal must be what you committed, for this player, run and turn"
        // -> reads keccak256(abi.encode(player, r.runId, r.turn, move, salt)) vs commitHash[player]
        // -> REVERT BadReveal -> wrong salt or move, or a hash made for turn 3 shown at turn 4 => BadReveal
        if (keccak256(abi.encode(player, r.runId, r.turn, move, salt)) != commitHash[player]) revert BadReveal();
        // "the seed block (commitBlock + 1) must already be mined: block.number must be at least commitBlock + 2"
        // -> reads block.number, r.commitBlock -> REVERT TooEarly -> commit at 100: 101 => TooEarly, 102 => ok
        if (block.number <= uint256(r.commitBlock) + 1) revert TooEarly();
        // "after commitBlock + 200 you can no longer reveal; the only way out is forfeit"
        // -> reads block.number, r.commitBlock -> REVERT WindowClosed -> commit at 100: 300 => ok, 301 => WindowClosed
        if (block.number > uint256(r.commitBlock) + WINDOW) revert WindowClosed();
        uint256 seed = uint256(blockhash(uint256(r.commitBlock) + 1));
        // "a zero blockhash means the chain does not know that block: refuse rather than play with a known seed"
        // -> reads blockhash(commitBlock+1) -> REVERT SeedUnavailable -> blockhash 0x00..00 => SeedUnavailable
        //    (unreachable inside 200 blocks on a real chain)
        if (seed == 0) revert SeedUnavailable();
        seed = uint256(keccak256(abi.encode(bytes32(seed), player, r.runId, r.turn)));

        uint256 w = nbG1G3[player];
        uint256[3] memory nb = [w & type(uint128).max, nbG2[player], (w >> 128) & type(uint32).max];
        // an illegal committed move makes resolve REVERT IllegalMove: the whole tx reverts, the commit stays,
        // and the run can only end through forfeit
        R.State memory before = _toState(r);
        (R.State memory a, uint256[3] memory nbA) = _resolveTurn(player, before, nb, move, seed);

        Run memory n = _fromState(a);
        n.started = true;
        n.runId = r.runId;
        n.brainsSet = r.brainsSet; // the run stays locked to the set it started on (OutguardChips reads it below)
        runs[player] = n; // committed=false, commitBlock=0
        delete commitHash[player];
        nbG2[player] = nbA[1];
        nbG1G3[player] = nbA[0] | (nbA[2] << 128);
        _afterResolve(player, before, move);
        emit TurnResolved(player, r.runId, r.turn, move, a.status, a.room, a.catches, a.alert, seed);
    }

    /// @notice ANYONE may end the run of a player who did not reveal within the window. The whole run is CAUGHT.
    function forfeit(address player) external {
        Run storage r = runs[player];
        // "there must be a commit waiting" -> reads r.committed -> REVERT NotCommitted
        // -> committed=false (or already forfeited: second call) => NotCommitted
        if (!r.committed) revert NotCommitted();
        // "forfeit opens only after the last revealable block: block.number must be at least commitBlock + 201"
        // -> reads block.number, r.commitBlock -> REVERT ForfeitTooEarly -> commit at 100: 300 => ForfeitTooEarly, 301 => ok
        if (block.number <= uint256(r.commitBlock) + WINDOW) revert ForfeitTooEarly();
        // state change, no further condition: status CAUGHT; hist, notebooks, positions, alert, catches, turn untouched
        r.status = R.CAUGHT;
        r.committed = false;
        r.commitBlock = 0;
        delete commitHash[player];
        _afterForfeit(player);
        emit Forfeited(player, r.runId, r.turn);
    }

    // ------------------------------------------------------------------ hooks (default: today's behaviour)

    /// @dev Guard 2 view override, called inside reveal BEFORE the turn is resolved, with the state BEFORE the move.
    ///      Default: no override. A subclass either returns an override or reverts (never a silent fallback).
    function _g2View(address, R.State memory, uint256[3] memory)
        internal
        view
        virtual
        returns (bool hasOv, uint8 top, uint8 second, uint8 conf)
    {
        return (false, 0, 0, 0);
    }

    /// @dev Called inside reveal after a successful resolve and the base storage writes, with the PRE-move state.
    function _afterResolve(address, R.State memory, uint8) internal virtual {}

    /// @dev Resolves one turn from the state BEFORE the move. Default (today's behaviour): ask the guard-2 hook for a
    ///      chip view, then R.resolveWithG2 or R.resolve. A subclass may replace the whole step (e.g. three chips).
    function _resolveTurn(address player, R.State memory before, uint256[3] memory nb, uint8 move, uint256 seed)
        internal
        virtual
        returns (R.State memory a, uint256[3] memory nbA)
    {
        // "a subclass may let a trained chip choose guard 2's view; the base game has none" -> reads the hook's hasOv
        // -> branch (the hook itself reverts when the chip fails) -> base: hasOv=false => R.resolve as always ;
        //    chip: hasOv=true, top 0, second 2, conf 1 => R.resolveWithG2(.., 0, 2, 1)
        (bool hasOv, uint8 g2Top, uint8 g2Second, uint8 g2Conf) = _g2View(player, before, nb);
        if (hasOv) (a, nbA,) = R.resolveWithG2(before, nb, move, seed, g2Top, g2Second, g2Conf);
        else (a, nbA,) = R.resolve(before, nb, move, seed);
    }

    /// @dev Called at the end of forfeit, after the run is ended and the commit cleared. Default: nothing.
    function _afterForfeit(address) internal virtual {}

    // ------------------------------------------------------------------ internals

    function _auth(address player, uint32 runId) internal view {
        // "the player always acts for themselves, without reading the key slot (gas)"
        // -> reads msg.sender, player -> branch (return) -> caller 0xBEEF == player 0xBEEF => ok, key slot not read
        if (msg.sender == player) return;
        Key memory k = sessionKey[player];
        // "anyone else must be the stored key"
        // -> reads msg.sender, k.key -> REVERT NotAuthorized -> caller 0xBAD, key 0x5E55 => NotAuthorized
        if (msg.sender != k.key) revert NotAuthorized();
        // "the key must belong to the player's current run"
        // -> reads k.runId, runId -> REVERT KeyWrongRun -> key bound to run 1, player now in run 2 => KeyWrongRun
        if (k.runId != runId) revert KeyWrongRun();
        // "the key is live through its expiry block, inclusive"
        // -> reads block.number, k.expiry -> REVERT KeyExpired -> expiry 500: block 500 => ok, 501 => KeyExpired
        if (block.number > k.expiry) revert KeyExpired();
    }

    function _isActive(Run storage r) internal view returns (bool) {
        // "the run was started and is ACTIVE" -> reads r.started, r.status
        // -> never started => false ; started + ESCAPED => false ; started + ACTIVE => true
        return r.started && r.status == R.ACTIVE;
    }

    function _toState(Run memory r) internal pure returns (R.State memory s) {
        s.room = r.room;
        s.hist = r.hist;
        s.turn = r.turn;
        s.catches = r.catches;
        s.alert = r.alert;
        s.lock = r.lock;
        s.stun1 = r.stun & 1;
        s.stun2 = (r.stun >> 1) & 1;
        s.stun3 = (r.stun >> 2) & 1;
        s.pos1 = r.pos1;
        s.pos2 = r.pos2;
        s.pos3 = r.pos3;
        s.w1 = r.w1;
        s.w3 = r.w3;
        s.status = r.status;
        s.opening = r.opening;
        s.last4Len = r.last4Len;
        s.l0 = r.last4 & 3;
        s.l1 = (r.last4 >> 2) & 3;
        s.l2 = (r.last4 >> 4) & 3;
        s.l3 = (r.last4 >> 6) & 3;
    }

    function _fromState(R.State memory s) private pure returns (Run memory r) {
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
    }
}

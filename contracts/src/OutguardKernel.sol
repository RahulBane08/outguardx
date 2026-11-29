// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {OutguardRules as R} from "./OutguardRules.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {IOutguardEngine, IKernelRefs} from "./IOutguardEngine.sol";
import {IOutguardBrains} from "./IOutguardBrains.sol";
import {IOutguardRescue, IRescueRun, RESCUE_PENDING} from "./IOutguardRescue.sol";

interface INoAmbushEngine {
    function beginNoAmbush(address player, uint32 runId, uint16 editionId, uint8 mode, uint8 playMode) external;
}

/// @title OutguardKernel
/// @notice One run at a time per wallet, commit -> reveal (spec: PRISON-GAME.md 6.3). The Kernel owns the run
///         lifecycle (ids, commit/reveal/forfeit, session keys, rescue pause, edition registry, drain). It holds NO
///         world state: every turn is resolved by the Engine proxy.
///         COMMIT HASH (the frontend must match this exactly):
///             h = keccak256(abi.encode(address player, uint32 runId, uint8 turn, uint8 move, bytes32 salt,
///                                      uint256 block.chainid, address kernel, uint16 editionId))
///             // abi.encode pads every field to 32 bytes: 8 words = 256 bytes. player/runId/turn/editionId are the
///             // CURRENT values (getRun(player)), `kernel` is this PROXY's address (address(this) under delegatecall),
///             // so a hash cannot be replayed on another player, run, turn, edition, chain or deployment.
///         The seed of a turn is keccak256(abi.encode(blockhash(commitBlock + 1), player, runId, turn)), a block
///         nobody knew at commit time (unchanged from OutguardX). A commit not revealed by commitBlock + 200 can be
///         forfeited by ANYONE: the whole run ends as CAUGHT.
///         RESCUE: from the 3rd catch on (not on the final turn, only while a rescue module is set and the edition's
///         rescuePolicy is 1) a catch pauses the run as PENDING for RESCUE_WINDOW blocks; the module may accept
///         (Engine.resume) inside the window, otherwise the run ends CAUGHT. All pause logic lives HERE.
///         DRAIN (Rahul decision A): owner `setOpen(false)` records `closedAt`. While closed startRun and commit
///         revert GameClosed; reveal, forfeit and rescue keep working so pending runs finish or expire. A run
///         rescued while closed stays ACTIVE and resumes after reopening. drained() = !open && block.number >
///         closedAt + WINDOW + RESCUE_WINDOW (the latest a commit open at closing can reveal, plus its rescue window).
///         An upgrade of Kernel (and Engine) needs the owner AND drained().
///         UUPS: all state is one ERC-7201 struct ("outguardx.kernel.v1"); no constructor state.
///         BRAINS: a chips edition (brainsSetId != 0) needs the Brains proxy (`setBrains`, ONE-TIME: the first wiring only,
///         afterwards BrainsAlreadySet; later changes go through the Brains' own UUPS upgrade). reveal then reads the three cached forecasts from it (all three or
///         ForecastsMissing(readyMask)) and passes them to Engine.step; the Engine calls Brains.learn.
///         REENTRANCY: startRun, commit, reveal, forfeit and the rescue actions share ONE transient-storage lock
///         (OZ ReentrancyGuardTransient, Cancun): a callback from a module reached inside reveal reverts
///         ReentrancyGuardReentrantCall.
/// @dev    The edition registry lives here (not in the Engine): the owner, the open/closed lifecycle and the drain
///         timer are Kernel concerns; the Engine only receives the `mode` it must run.
contract OutguardKernel is
    IOutguardRescue,
    IKernelRefs,
    Initializable,
    UUPSUpgradeable,
    Ownable2StepUpgradeable,
    ReentrancyGuardTransient
{
    // ------------------------------------------------------------------ types / storage

    /// Run lifecycle, one slot (1+1+1+1+5+4+2 = 15 bytes). `status`/`turn` MIRROR the Engine's (set from its Outcome);
    /// the Kernel adds PENDING (4) which the Engine never sees (it holds the run as CAUGHT meanwhile).
    struct RunData {
        uint8 turn;
        uint8 status;
        bool started;
        bool committed;
        uint40 commitBlock;
        uint32 runId;
        uint16 edition;
    }

    /// One slot (20 + 5 + 4 = 29 bytes). A key may commit/reveal for the player only while it is bound to the
    /// player's CURRENT runId and block.number <= expiry (inclusive). Never to start runs or change the key.
    struct Key {
        address key;
        uint40 expiry;
        uint32 runId;
    }

    /// Append-only. rulesVersion/modeConfigHash identify the rules + difficulty mode this edition plays (both are
    /// ENFORCED by addEdition; `mode` is the id derived from the hash and is what the Engine is told to run);
    /// brainsSetId 0 = house M0 (no chips), independent of the mode; rescuePolicy 0 = catches always end the run,
    /// 1 = the rescue pause is offered.
    struct Edition {
        uint16 rulesVersion;
        bytes32 modeConfigHash;
        uint16 brainsSetId;
        uint8 rescuePolicy;
        bool open;
        uint8 mode;
    }

    /// @custom:storage-location erc7201:outguardx.kernel.v1
    struct Layout {
        IOutguardEngine engine;
        bool open;
        uint40 closedAt;
        address rescueModule;
        mapping(address => RunData) runs;
        mapping(address => bytes32) commitHash;
        mapping(address => Key) keys;
        mapping(address => uint40) until;
        Edition[] editions;
        bool rescueModuleSet; // true once a rescue module was ever set (even if later set back to 0)
        address brains; // appended in P1b-1 (after the P1a fields; nothing was deployed before)
        bool brainsSet; // true once Brains was wired (never unset: a chips run must always find its Brains)
        mapping(address => Career) careers; // appended in S26 (task 2): last field, nothing reordered
        /// S34: per play mode (0 Easy, 1 Medium, 2 Hard) the top 10 by best winning streak, one entry per player.
        /// boardAddr[m][s] = the player in slot s (entries never move between slots; 1 = seeded empty). boardRank[m] packs the ORDER:
        /// record r (rank r+1) at bits [12r, 12r+12) = score << 4 | slot, count at bits [120, 124), bit 255 = seeded. Equal scores
        /// keep their arrival order. All 33 words are seeded non-zero by initialize, so a reveal never pays a zero -> non-zero write.
        uint256[10][3] boardAddr;
        uint256[3] boardRank;
    }

    /// Career counters of one player, ONE slot (4+1+4+4+4+4 = 21 bytes; S34 appends 10 x uint8 -> 31 bytes, still one slot). Written only by startRun (best 0 -> 255) and a
    /// SUCCESSFUL reveal (move count of that move id; on an escape: escapes + 1 and best = the run's turn count if lower).
    /// Moves are counted per move id 0..3 = a, r, s, h. best = fewest turns of any escape; 255 = started, no escape yet;
    /// 0 = never started under this implementation. SCOPE: counters start when this implementation is installed on the proxy and
    /// survive later upgrades; history from before is absent (while runId counts the older runs too, so runs > escapes is normal).
    struct Career {
        uint32 escapes;
        uint8 best;
        uint32 a;
        uint32 r;
        uint32 s;
        uint32 h;
        /// S34 WINNING STREAKS per play mode (E Easy, M Medium, H Hard), SCALAR fields (a uint8[3] would start a new slot).
        /// cur = escapes in a row in that mode, best = the highest cur ever; both saturate at 255 (= 255 or more).
        /// cur is reset LAZILY: a loss (CAUGHT, TIMEOUT, a declined or expired rescue) zeroes cur[lastMode] at the player's next
        /// start, so the stored cur of a player whose last run was lost is stale until then (Lens.streakView masks it).
        /// lastMode = 1 + the play mode of the player's latest run; 0 = no run started under S34 (an older run is not counted: its
        /// mode is unknown here). hint = 1 + the board slot this player was last given in that mode, 0 = none (a hint is only a
        /// pointer: it counts only while boardAddr at that slot is still this player).
        uint8 curE;
        uint8 curM;
        uint8 curH;
        uint8 bestE;
        uint8 bestM;
        uint8 bestH;
        uint8 lastMode;
        uint8 hintE;
        uint8 hintM;
        uint8 hintH;
    }

    /// keccak256(abi.encode(uint256(keccak256("outguardx.kernel.v1")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant LAYOUT_SLOT = 0xc5285411a2d1a837c110a4d857f831cc12c5a960e6c9522d226ec155a9d38700;

    /// reveal window in blocks: commitBlock+2 .. commitBlock+WINDOW (blockhash(commitBlock+1) is then always known)
    uint256 public constant WINDOW = 200;
    uint256 public constant RESCUE_WINDOW = 200;
    uint8 internal constant PENDING = RESCUE_PENDING;
    uint8 public constant RESCUE_ON = 1;
    /// Rules identities an edition may declare (enforced by addEdition). v1 = Easy only (the frozen original, edition 0 and every
    /// edition added before the play-modes upgrade keep it forever); v2 = Rules v4 with the play modes Easy / Medium / Hard.
    /// A run's rules are its edition's rules: an edition of v1 plays play mode 0 only (PlayModeNotInEdition), so old records never
    /// silently gain the v4 planning / visibility / fade semantics. mode id 0 = EASY (v1), 1 = PLAY (v2).
    uint16 public constant RULES_VERSION = 1;
    bytes32 public constant MODE_EASY_HASH = keccak256("outguardx.mode.easy.v1");
    uint8 public constant MODE_EASY = 0;
    uint16 public constant RULES_VERSION_V4 = 2;
    bytes32 public constant MODE_PLAY_HASH = keccak256("outguardx.mode.play.v4");
    uint8 public constant MODE_PLAY = 1;
    uint16 public constant RULES_VERSION_NO_AMBUSH = 3;
    bytes32 public constant MODE_NO_AMBUSH_HASH = keccak256("outguardx.mode.play.no-ambush");

    // ------------------------------------------------------------------ events / errors

    event RunStarted(address indexed player, uint32 runId, address sessionKey, uint40 keyExpiry);
    event RunEdition(address indexed player, uint32 runId, uint16 editionId);
    /// the play mode (0 Easy, 1 Medium, 2 Hard) of the run just started; emitted right after RunEdition, for EVERY run (3-arg startRun = 0)
    event RunMode(address indexed player, uint32 runId, uint8 playMode);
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
    event RescueModuleSet(address indexed module);
    event OpenSet(bool open, uint40 closedAt);
    event BrainsSet(address indexed brains);
    event EditionAdded(uint16 indexed id, uint16 rulesVersion, bytes32 modeConfigHash, uint16 brainsSetId, uint8 rescuePolicy);
    event EditionOpenSet(uint16 indexed id, bool open);

    error RunActive();
    error PendingCommit();
    error NotAuthorized();
    error WrongRun(uint32 expected, uint32 actual);
    error WrongTurn(uint8 expected, uint8 actual);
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
    error NotRescueModule();
    error NotPending();
    error RescueExpired();
    error RunPending();
    error GameClosed();
    error NotDrained();
    error NotRetired();
    error ZeroAddress();
    error NoEdition(uint16 id);
    error EditionClosed(uint16 id);
    error BadEdition();
    error BrainsNotWired();
    error BrainsAlreadySet();
    error BadBrains(address brains);
    error SetNotOpen(uint16 id);
    error ForecastsMissing(uint8 readyMask);
    error UnsupportedEdition(uint16 rulesVersion, bytes32 modeConfigHash);
    /// a rules-v1 edition (Easy only) was asked to play Medium or Hard
    error PlayModeNotInEdition(uint16 editionId, uint8 playMode);
    /// declineRescue was sent for an offer that is no longer the live one (expectedUntil = the offer's pendingUntil block)
    error WrongOffer(uint40 expected, uint40 actual);

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers(); // the implementation itself can never be initialised
    }

    /// @param owner_  owner: admin and (once drained) upgrade authority.
    /// @param engine_ the Engine PROXY address (this Kernel must be that Engine's `kernel`).
    function initialize(address owner_, address engine_) external initializer {
        // "the engine must be a real address" -> reads engine_ -> REVERT ZeroAddress -> 0x0 => ZeroAddress ; 0xE1 => ok
        if (engine_ == address(0)) revert ZeroAddress();
        __Ownable_init(owner_);
        Layout storage l = _L();
        l.engine = IOutguardEngine(engine_);
        l.open = true;
        // edition 0 = today's house game (M0 brain, no chips, rescue pause on while a module is set), open
        l.editions.push(Edition(RULES_VERSION, MODE_EASY_HASH, 0, RESCUE_ON, true, MODE_EASY));
        emit EditionAdded(0, RULES_VERSION, MODE_EASY_HASH, 0, RESCUE_ON);
        // S34: seed the 33 board words non-zero once, here, so no reveal pays a 20,000-gas zero -> non-zero write
        for (uint256 m; m < 3; m++) {
            l.boardRank[m] = 1 << 255;
            for (uint256 i; i < 10; i++) l.boardAddr[m][i] = 1;
        }
    }

    function _L() private pure returns (Layout storage l) {
        bytes32 slot = LAYOUT_SLOT;
        assembly {
            l.slot := slot
        }
    }

    // ------------------------------------------------------------------ views

    function engine() external view returns (address) {
        return address(_L().engine);
    }

    function isOpen() external view returns (bool) {
        return _L().open;
    }

    function closedAt() external view returns (uint40) {
        return _L().closedAt;
    }

    /// true once the game is closed and every commit / rescue window open at closing has run out
    function drained() public view returns (bool) {
        Layout storage l = _L();
        return !l.open && block.number > uint256(l.closedAt) + WINDOW + RESCUE_WINDOW;
    }

    function sessionKey(address player) external view returns (address key, uint40 expiry, uint32 runId) {
        Key memory k = _L().keys[player];
        return (k.key, k.expiry, k.runId);
    }

    function brains() external view returns (address) {
        return _L().brains;
    }

    /// true if `caller` is the player, or holds the player's live key of the CURRENT run (same rule as _auth, no revert)
    function isAuthorized(address player, address caller) external view returns (bool) {
        // "the player always acts for themselves" -> reads caller, player -> branch (return true) -> caller == player => true
        if (caller == player) return true;
        Layout storage l = _L();
        Key memory k = l.keys[player];
        // "anyone else must be the stored key, bound to the current run, inside its expiry (inclusive)"
        // -> reads caller, k.key, k.runId, runs.runId, block.number, k.expiry -> branch (return false)
        // -> key 0x5E55 for run 1, now run 2 => false ; expiry 500: block 500 => true, 501 => false
        return caller == k.key && k.runId == l.runs[player].runId && block.number <= k.expiry;
    }

    /// the brains set the edition plays (0 = house M0)
    function editionSet(uint16 id) external view returns (uint16) {
        Layout storage l = _L();
        // "the edition must exist" -> reads id, editions.length -> REVERT NoEdition -> 1 of 1 => NoEdition(1) ; 0 => ok
        if (id >= l.editions.length) revert NoEdition(id);
        return l.editions[id].brainsSetId;
    }

    function rescueModule() external view returns (address) {
        return _L().rescueModule;
    }

    function pendingUntil(address player) external view returns (uint40) {
        return _L().until[player];
    }

    function editionCount() external view returns (uint256) {
        return _L().editions.length;
    }

    function getEdition(uint16 id) external view returns (Edition memory) {
        Layout storage l = _L();
        if (id >= l.editions.length) revert NoEdition(id);
        return l.editions[id];
    }

    /// The run as one record (same shape as the old OutguardX.Run, `brainsSet` = the run's edition's brains set):
    /// world fields from the Engine, lifecycle fields (status incl. PENDING, turn, runId, commit) from the Kernel.
    function getRun(address player) external view returns (IRescueRun.Run memory r) {
        Layout storage l = _L();
        RunData memory d = l.runs[player];
        R.State memory s = l.engine.snapshot(player).s;
        r.room = s.room;
        r.hist = s.hist;
        r.catches = s.catches;
        r.alert = s.alert;
        r.lock = s.lock;
        r.stun = s.stun1 | (s.stun2 << 1) | (s.stun3 << 2);
        r.pos1 = s.pos1;
        r.pos2 = s.pos2;
        r.pos3 = s.pos3;
        r.w1 = s.w1;
        r.w3 = s.w3;
        r.opening = s.opening;
        r.last4Len = s.last4Len;
        r.last4 = s.l0 | (s.l1 << 2) | (s.l2 << 4) | (s.l3 << 6);
        r.turn = d.turn;
        r.status = d.status;
        r.started = d.started;
        r.committed = d.committed;
        r.commitBlock = d.commitBlock;
        r.runId = d.runId;
        r.brainsSet = d.started ? l.editions[d.edition].brainsSetId : 0;
    }

    /// the edition the player's current run plays
    function runEdition(address player) external view returns (uint16) {
        return _L().runs[player].edition;
    }

    function getCommit(address player) external view returns (bytes32 h, uint40 commitBlock) {
        Layout storage l = _L();
        return (l.commitHash[player], l.runs[player].commitBlock);
    }

    function getNotebooks(address player) external view returns (uint256 g1, uint256 g2, uint256 g3) {
        uint256[3] memory nb = _L().engine.snapshot(player).nb;
        return (nb[0], nb[1], nb[2]);
    }

    /// The player's shared notebooks of play mode `playMode` as the rules would see them NOW (the lazily FADED view, the same words the
    /// Engine snapshot shows for a run of that mode). Reverts BadPlayMode (> 2). Easy = the legacy words.
    function getNotebooks(address player, uint8 playMode) external view returns (uint256 g1, uint256 g2, uint256 g3) {
        uint256[3] memory nb = _L().engine.notebooksOf(player, playMode);
        return (nb[0], nb[1], nb[2]);
    }

    /// Legal-move bitmask for the player's next move (bit m = move m), 0 if there is no active run (PENDING too).
    function legalMoves(address player) external view returns (uint8 mask) {
        Layout storage l = _L();
        if (!_isActive(l.runs[player])) return 0;
        return l.engine.legalMoves(player);
    }

    // ------------------------------------------------------------------ admin (owner)

    /// @notice Close (false) or reopen (true) the game for new runs and commits. Closing records the block; closing
    ///         again while closed keeps the FIRST block (the drain clock never restarts); reopening clears it.
    function setOpen(bool open_) external onlyOwner {
        Layout storage l = _L();
        // "reopening clears the clock; closing starts it only if the game was open"
        // -> reads open_, l.open -> branch -> open_ true => open, closedAt 0 ;
        //    open_ false and l.open true => closed, closedAt = now ; open_ false and already closed => unchanged
        if (open_) {
            l.open = true;
            l.closedAt = 0;
        } else if (l.open) {
            l.open = false;
            l.closedAt = uint40(block.number);
        }
        emit OpenSet(l.open, l.closedAt);
    }

    /// @notice Append a CLOSED edition (never editable afterwards except open/closed). Returns its id.
    function addEdition(uint16 rulesVersion, bytes32 modeConfigHash, uint16 brainsSetId, uint8 rescuePolicy)
        external
        onlyOwner
        returns (uint16 id)
    {
        Layout storage l = _L();
        // "an edition must declare a (rules version, mode hash) pair this Kernel knows: (1, easy.v1) or (2, play.v4)"
        // -> reads rulesVersion, modeConfigHash -> REVERT UnsupportedEdition -> (2, EASY) or (1, PLAY) or (1, 0x00) => UnsupportedEdition ;
        //    (1, keccak256("outguardx.mode.easy.v1")) => ok, mode id 0 ; (2, keccak256("outguardx.mode.play.v4")) => ok, mode id 1
        uint8 modeId;
        if (rulesVersion == RULES_VERSION && modeConfigHash == MODE_EASY_HASH) {
            modeId = MODE_EASY;
        } else if (
            (rulesVersion == RULES_VERSION_V4 && modeConfigHash == MODE_PLAY_HASH)
                || (rulesVersion == RULES_VERSION_NO_AMBUSH && modeConfigHash == MODE_NO_AMBUSH_HASH)
        ) {
            modeId = MODE_PLAY;
        } else {
            revert UnsupportedEdition(rulesVersion, modeConfigHash);
        }
        // "a rescue policy is 0 (off) or 1 (on)" -> reads rescuePolicy -> REVERT BadEdition -> 2 => BadEdition ; 1 => ok
        if (rescuePolicy > RESCUE_ON) revert BadEdition();
        // "the edition id must fit 16 bits" -> reads editions.length -> REVERT BadEdition -> 65536 entries => BadEdition
        if (l.editions.length > type(uint16).max) revert BadEdition();
        id = uint16(l.editions.length);
        l.editions.push(Edition(rulesVersion, modeConfigHash, brainsSetId, rescuePolicy, false, modeId));
        emit EditionAdded(id, rulesVersion, modeConfigHash, brainsSetId, rescuePolicy);
    }

    function setEditionOpen(uint16 id, bool open_) external onlyOwner {
        Layout storage l = _L();
        // "the edition must exist" -> reads id, editions.length -> REVERT NoEdition -> 1 of 1 => NoEdition(1) ; 0 => ok
        if (id >= l.editions.length) revert NoEdition(id);
        l.editions[id].open = open_;
        emit EditionOpenSet(id, open_);
    }

    /// @notice Set the rescue module (address(0) switches the pause off: catches end the run as before). The FIRST
    ///         wiring (deploy) is free; every later change needs drained(), because the module decides who may accept
    ///         an outstanding offer.
    function setRescueModule(address module) external onlyOwner {
        Layout storage l = _L();
        // "after the first wiring, the module may only change once the game is drained (no offer can be outstanding)"
        // -> reads l.rescueModuleSet, drained() -> REVERT NotDrained
        // -> module set before, game open or inside the window => NotDrained ; never set => ok ; drained => ok
        if (l.rescueModuleSet && !drained()) revert NotDrained();
        l.rescueModuleSet = true;
        l.rescueModule = module;
        emit RescueModuleSet(module);
    }

    /// @notice Wire the Brains proxy. It must name THIS kernel and THIS engine. ONE-TIME: only the first wiring
    ///         (deploy) is allowed; afterwards it reverts BrainsAlreadySet (a run's forecasts and notebooks live in the
    ///         Brains it started on; changes go through the Brains UUPS upgrade, which needs drained()).
    function setBrains(address brains_) external onlyOwner {
        Layout storage l = _L();
        // "a Brains proxy must be a real contract bound to this kernel and this engine"
        // -> reads brains_.code.length, brains_.kernel(), brains_.engine() -> REVERT BadBrains
        // -> an EOA, or a Brains made for another kernel/engine => BadBrains ; the right one => ok
        if (
            brains_.code.length == 0 || IOutguardBrains(brains_).kernel() != address(this)
                || IOutguardBrains(brains_).engine() != address(l.engine)
        ) revert BadBrains(brains_);
        // "Brains can be wired only once" -> reads l.brainsSet -> REVERT BrainsAlreadySet
        // -> wired before (even if drained) => BrainsAlreadySet ; never wired => ok
        if (l.brainsSet) revert BrainsAlreadySet();
        l.brainsSet = true;
        l.brains = brains_;
        emit BrainsSet(brains_);
    }

    // ------------------------------------------------------------------ actions

    /// @notice Begin a fresh run for msg.sender on open edition `editionId` and bind a session key to it.
    ///         Notebooks are kept (Easy never fades; Medium / Hard fade lazily per play mode). key == address(0): the key slot is not written; an old key stays stored
    ///         but is dead (old runId). A rescue window still open blocks the start; an expired one is finalised first.
    ///         EASY: identical to startRun(key, keyExpiry, editionId, 0).
    function startRun(address key, uint40 keyExpiry, uint16 editionId, uint32 expectedPrevRunId) external {
        _startRun(key, keyExpiry, editionId, 0, expectedPrevRunId);
    }

    /// @notice Same, in play mode `playMode` (0 Easy, 1 Medium, 2 Hard). Medium / Hard need an edition of rules v2 (addEdition(2, MODE_PLAY_HASH, ..)).
    ///         House (set 0) and chips editions both support the play modes. The play mode is public, fixed for the run, and emitted in RunMode.
    function startRun(address key, uint40 keyExpiry, uint16 editionId, uint8 playMode, uint32 expectedPrevRunId) external {
        _startRun(key, keyExpiry, editionId, playMode, expectedPrevRunId);
    }

    function _startRun(address key, uint40 keyExpiry, uint16 editionId, uint8 playMode, uint32 expectedPrevRunId)
        private
        nonReentrant
    {
        Layout storage l = _L();
        // "a start tx acts only on the run the player saw last (a delayed double-submit must not start a second run)"
        // -> reads l.runs[msg.sender].runId (live), expectedPrevRunId -> REVERT WrongRun
        // -> saw prev run 1, live 2 => WrongRun(1,2) ; saw 2, live 2 => ok ; never started: saw 0, live 0 => ok
        if (l.runs[msg.sender].runId != expectedPrevRunId) revert WrongRun(expectedPrevRunId, l.runs[msg.sender].runId);
        // "a closed game starts no new runs" -> reads l.open -> REVERT GameClosed -> open=false => GameClosed
        if (!l.open) revert GameClosed();
        // "a play mode is 0 Easy, 1 Medium or 2 Hard" -> reads playMode -> REVERT BadPlayMode -> 3 => BadPlayMode(3) ; 2 => ok
        if (playMode > 2) revert R.BadPlayMode(playMode);
        // "the edition must exist" -> reads editionId, editions.length -> REVERT NoEdition
        // -> 1 edition, editionId 1 => NoEdition(1) ; editionId 0 => ok
        if (editionId >= l.editions.length) revert NoEdition(editionId);
        Edition memory e = l.editions[editionId];
        // "the edition must be open for new runs" -> reads e.open -> REVERT EditionClosed -> open=false => EditionClosed(1)
        if (!e.open) revert EditionClosed(editionId);
        if (playMode != 0 && e.rulesVersion != RULES_VERSION_V4 && e.rulesVersion != RULES_VERSION_NO_AMBUSH) {
            revert PlayModeNotInEdition(editionId, playMode);
        }
        // "a chips edition needs the Brains proxy wired and its set open"
        // -> reads e.brainsSetId, l.brains, brains.isSetOpen -> REVERT BrainsNotWired / SetNotOpen
        // -> set 1, no Brains => BrainsNotWired ; set 1 closed or unknown => SetNotOpen(1) ; set 0 (house) => skipped
        if (e.brainsSetId != 0) {
            if (l.brains == address(0)) revert BrainsNotWired();
            if (!IOutguardBrains(l.brains).isSetOpen(e.brainsSetId)) revert SetNotOpen(e.brainsSetId);
        }
        RunData storage r = l.runs[msg.sender];
        _finaliseExpired(msg.sender, r, l);
        // "you cannot start a run while a commit is waiting: starting must never clear or replace it (no reroll)"
        // -> reads r.committed -> REVERT PendingCommit -> committed=true => PendingCommit ; false => go on
        if (r.committed) revert PendingCommit();
        // "you cannot abandon a run that is started and still ACTIVE"
        // -> reads r.started and r.status -> REVERT RunActive
        // -> started, ACTIVE (even turn 0) => RunActive ; started, CAUGHT/ESCAPED/TIMEOUT => allowed ; never started => allowed
        if (r.started && r.status == R.ACTIVE) revert RunActive();
        Career storage c = l.careers[msg.sender];
        // "a lost run (CAUGHT incl. forfeit / abandon / declined or expired rescue, or TIMEOUT) ends the winning streak of ITS mode"
        // -> reads r.started, r.status (final: _finaliseExpired above already turned an expired PENDING into CAUGHT), c.lastMode
        // -> branch (no revert) -> prev Hard run CAUGHT => curH = 0 (curE, curM, bests untouched) ; TIMEOUT => same ;
        //    prev ESCAPED => untouched (the escape already counted) ; never started => untouched
        //    lastMode 0 (the previous run predates S34: its mode is unknown) => untouched
        if (r.started && (r.status == R.CAUGHT || r.status == R.TIMEOUT)) {
            uint8 lm = c.lastMode;
            if (lm == 1) c.curE = 0;
            else if (lm == 2) c.curM = 0;
            else if (lm == 3) c.curH = 0;
        }
        c.lastMode = playMode + 1;
        // "if the player has never started a run under this implementation, mark best as 'no escape yet' (255)"
        // -> reads c.best -> branch (no revert) -> best 0 => 255 (slot non-zero at start, so a reveal of a run STARTED under this
        //    implementation never pays the zero->non-zero write; a run started before the upgrade pays it once, T10) ; best 12 or 255 => untouched
        if (c.best == 0) c.best = 255;
        uint32 id = r.runId + 1;
        l.runs[msg.sender] = RunData({
            turn: 0, status: R.ACTIVE, started: true, committed: false, commitBlock: 0, runId: id, edition: editionId
        });
        // the Engine's mode is the EXECUTION mode (0 house M0, 1 chips), not the difficulty mode: set 0 => 0, set > 0 => 1
        uint8 executionMode = e.brainsSetId == 0 ? 0 : 1;
        if (e.rulesVersion == RULES_VERSION_NO_AMBUSH) {
            INoAmbushEngine(address(l.engine)).beginNoAmbush(msg.sender, id, editionId, executionMode, playMode);
        } else {
            l.engine.begin(msg.sender, id, editionId, executionMode, playMode);
        }
        // "only a real key is stored; address(0) means the player plays from their own wallet"
        // -> reads key -> branch (no revert) -> key = 0x0 => slot untouched (old key is bound to the old runId, dead) ;
        //    key = 0x5E55 => slot = (0x5E55, keyExpiry, id)
        if (key != address(0)) l.keys[msg.sender] = Key(key, keyExpiry, id);
        emit RunStarted(msg.sender, id, key, keyExpiry);
        emit RunEdition(msg.sender, id, editionId);
        emit RunMode(msg.sender, id, playMode);
    }

    /// @notice Change the session key (bound to the current run). Only the player. Never touches a pending commit.
    function setSessionKey(address key, uint40 keyExpiry, uint32 expectedRunId) external {
        Layout storage l = _L();
        // "a key change binds only to the run the player saw" -> reads l.runs[msg.sender].runId (live), expectedRunId
        // -> REVERT WrongRun -> saw run 1, live 2 => WrongRun(1,2) ; saw 2, live 2 => ok
        if (l.runs[msg.sender].runId != expectedRunId) revert WrongRun(expectedRunId, l.runs[msg.sender].runId);
        // msg.sender IS the player (the mapping is keyed by caller), so "only player" holds by construction;
        // there is no condition here and nothing reads or clears the commit.
        uint32 id = l.runs[msg.sender].runId;
        l.keys[msg.sender] = Key(key, keyExpiry, id);
        emit SessionKeySet(msg.sender, key, keyExpiry, id);
    }

    /// @notice Commit a hidden move. h = keccak256(abi.encode(player, runId, turn, move, salt, chainid, kernel,
    ///         editionId)), see header. expectedRunId / expectedTurn = the run and turn the hash was made for: a delayed
    ///         duplicate of an earlier turn's commit (wallet retry, key + wallet race) reverts instead of parking a hash
    ///         that can never be revealed (which would leave forfeit, i.e. CAUGHT, as the only way out).
    function commit(address player, bytes32 h, uint32 expectedRunId, uint8 expectedTurn) external nonReentrant {
        Layout storage l = _L();
        // "a closed game takes no new commits" -> reads l.open -> REVERT GameClosed -> open=false => GameClosed
        if (!l.open) revert GameClosed();
        RunData storage r = l.runs[player];
        // "only the player, or a live session key of this run, may commit" -> see _auth (reverts inside)
        _auth(player, r.runId);
        // "a commit lands only on the run the committer saw" -> reads r.runId (live), expectedRunId -> REVERT WrongRun
        // -> hash made in run 1, live run 2 => WrongRun(1,2) ; made in 2, live 2 => ok
        if (r.runId != expectedRunId) revert WrongRun(expectedRunId, r.runId);
        // "a commit lands only on the turn the committer saw" -> reads r.turn (live), expectedTurn -> REVERT WrongTurn
        // -> hash made for turn 3, turn 3 already resolved (live 4) => WrongTurn(3,4) ; made for 4, live 4 => ok
        if (r.turn != expectedTurn) revert WrongTurn(expectedTurn, r.turn);
        // "you need a started run that is still ACTIVE" -> reads r.started, r.status -> REVERT NoActiveRun
        // -> never started => NoActiveRun ; status ESCAPED / PENDING => NoActiveRun
        if (!_isActive(r)) revert NoActiveRun();
        // "only one commit may wait at a time" -> reads r.committed -> REVERT AlreadyCommitted
        // -> committed=true => AlreadyCommitted
        if (r.committed) revert AlreadyCommitted();
        // the move is hidden, so there is no legality check here (an illegal committed move can only be forfeited)
        l.commitHash[player] = h;
        r.committed = true;
        r.commitBlock = uint40(block.number);
        emit Committed(player, r.runId, r.turn, uint40(block.number));
    }

    /// @notice Reveal the committed move and resolve the turn with seed = blockhash(commitBlock + 1).
    ///         Works while the game is closed (pending commits must be able to finish).
    function reveal(address player, uint8 move, bytes32 salt) external nonReentrant {
        Layout storage l = _L();
        RunData memory r = l.runs[player];
        // "only the player, or a live session key of this run, may reveal" -> see _auth (reverts inside)
        _auth(player, r.runId);
        // "there must be a commit waiting" -> reads r.committed -> REVERT NotCommitted -> committed=false => NotCommitted
        if (!r.committed) revert NotCommitted();
        // "what you reveal must be what you committed, for this player, run, turn, edition, chain and kernel"
        // -> reads keccak256(abi.encode(player, runId, turn, move, salt, chainid, this, edition)) vs commitHash[player]
        // -> REVERT BadReveal -> wrong salt or move, or a hash made for turn 3 shown at turn 4 => BadReveal
        if (keccak256(abi.encode(player, r.runId, r.turn, move, salt, block.chainid, address(this), r.edition))
                != l.commitHash[player]) revert BadReveal();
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

        // an illegal committed move makes the Engine REVERT R.IllegalMove: the whole tx reverts, the commit stays,
        // and the run can only end through forfeit
        IOutguardEngine.Forecasts memory f; // house edition: no chips, forecasts unused (zeros)
        // "a chips edition resolves with the three guards' cached forecasts; reveal needs ALL THREE for this turn"
        // -> reads the edition's brainsSetId, Brains.forecasts(player).readyMask -> REVERT ForecastsMissing(mask)
        // -> house edition => skipped ; chips, mask 0b101 => ForecastsMissing(5) ; stale cache => ForecastsMissing(0) ;
        //    mask 0b111 => ok
        if (l.editions[r.edition].brainsSetId != 0) {
            uint8 mask;
            (mask, f) = IOutguardBrains(l.brains).forecasts(player);
            if (mask != 7) revert ForecastsMissing(mask);
        }
        IOutguardEngine.Outcome memory o = l.engine.step(player, move, seed, f);

        RunData storage w = l.runs[player];
        w.turn = o.turn;
        w.status = o.status;
        w.committed = false;
        w.commitBlock = 0;
        delete l.commitHash[player];
        // the offer is logged BEFORE TurnResolved, with the PRE-move turn (o.turn - 1)
        _maybeOffer(player, w, l, o);
        _count(l, player, move, o.status, r.turn);
        emit TurnResolved(player, r.runId, r.turn, move, o.status, o.room, o.catches, o.alert, seed);
    }

    /// "every revealed move is counted under its id; an escape counts and may set a new best (fewest turns)"
    /// -> reads move, status, preTurn (the turn BEFORE this move: r.turn, not o.turn), c.best -> branch (no revert)
    /// -> move 1 => c.r + 1 ; escape at preTurn 11 with best 12 => t 12, 12 < 12 false => best stays 12 ; preTurn 8 => t 9 < 12 => 9 ;
    ///    best 0 (run started before the upgrade) => the escape records
    function _count(Layout storage l, address player, uint8 move, uint8 status, uint8 preTurn) private {
        Career storage c = l.careers[player];
        if (move == 0) c.a += 1;
        else if (move == 1) c.r += 1;
        else if (move == 2) c.s += 1;
        else c.h += 1;
        if (status == R.ESCAPED) {
            c.escapes += 1;
            uint8 t = uint8(preTurn + 1);
            if (c.best == 0 || t < c.best) c.best = t;
            _streakUp(l, c, player);
        }
    }

    /// "an escape adds 1 to the winning streak of the run's mode (lastMode = the mode this run was started in); a strictly higher
    /// streak than ever before in that mode is a new best and is offered to that mode's board"
    /// -> reads c.lastMode, cur/best of that mode -> branch (no revert)
    /// -> Hard cur 4 best 6 => cur 5, best 6, board untouched ; cur 6 best 6 => cur 7, best 7, board(2, player, 7) ;
    ///    cur 255 => stays 255 (saturated, no new best) ; Easy escape never touches curM / curH ; lastMode 0 (run older than S34) => nothing
    function _streakUp(Layout storage l, Career storage c, address player) private {
        if (c.lastMode == 0) return;
        uint8 m = c.lastMode - 1;
        uint8 cur;
        uint8 bst;
        if (m == 0) (cur, bst) = (c.curE, c.bestE);
        else if (m == 1) (cur, bst) = (c.curM, c.bestM);
        else (cur, bst) = (c.curH, c.bestH);
        if (cur < 255) cur += 1;
        bool isBest = cur > bst;
        if (isBest) bst = cur;
        if (m == 0) (c.curE, c.bestE) = (cur, bst);
        else if (m == 1) (c.curM, c.bestM) = (cur, bst);
        else (c.curH, c.bestH) = (cur, bst);
        if (isBest) _board(l, c, m, player, cur);
    }

    /// "a new personal best enters the mode's top 10 behind every entry with an equal or higher score; the player's own older
    /// (lower) entry leaves, so a player is listed once; on a full board a score that does not beat the last entry is rejected"
    /// -> reads boardRank[m], the hinted slot's address -> branch (no revert)
    /// -> empty board, 3 => rank 1 in slot 0 ; full, last 5, score 5 => rejected (the incumbent keeps it) ; full, score 9 > all => rank 1,
    ///    the old rank 10 is dropped and its slot reused ; listed at rank 10 with 4, new 8 => moves up in its own slot, nobody dropped ;
    ///    scores [9,7,7], new 7 => rank 4 (behind both 7s) ; hint points at a slot now held by someone else => treated as not listed
    /// Gas: rank word read + write, the hinted slot's read, one address write only for a newcomer (never zero -> non-zero: seeded).
    function _board(Layout storage l, Career storage c, uint8 m, address player, uint8 score) private {
        uint256 w = l.boardRank[m];
        uint256 n = (w >> 120) & 0xF;
        uint256 h = m == 0 ? c.hintE : m == 1 ? c.hintM : c.hintH;
        uint256 own = 16; // the record index this update replaces (16 = none yet)
        uint256 slot;
        if (h != 0 && l.boardAddr[m][h - 1] == uint256(uint160(player))) {
            slot = h - 1;
            for (uint256 r; r < n; r++) {
                if ((w >> (12 * r)) & 0xF == slot) {
                    own = r;
                    break;
                }
            }
        }
        if (own == 16) {
            if (n == 10) {
                uint256 last = (w >> 108) & 0xFFF;
                // "full board and the score is not above the last entry" -> score <= cutoff => return (rejected)
                if (score <= last >> 4) return;
                slot = last & 0xF; // rank 10 is dropped; its slot is reused
                own = 9;
            } else {
                slot = n; // slots 0..n-1 are in use (the board never shrinks), so slot n is free
                own = n;
            }
            l.boardAddr[m][slot] = uint256(uint160(player));
            if (m == 0) c.hintE = uint8(slot + 1);
            else if (m == 1) c.hintM = uint8(slot + 1);
            else c.hintH = uint8(slot + 1);
        }
        // rebuild the order: every record except `own`, the new record behind all records scoring >= score
        uint256 rec = (uint256(score) << 4) | slot;
        uint256 out;
        uint256 k;
        bool placed;
        for (uint256 r; r < n; r++) {
            if (r == own) continue;
            uint256 x = (w >> (12 * r)) & 0xFFF;
            if (!placed && (x >> 4) < score) {
                out |= rec << (12 * k++);
                placed = true;
            }
            out |= x << (12 * k++);
        }
        if (!placed) out |= rec << (12 * k++);
        l.boardRank[m] = out | (k << 120); // k >= 1: the word stays non-zero (the seed bit is only for the empty board)
    }

    /// @notice The top-10 board of play mode `m` (0 Easy, 1 Medium, 2 Hard), rank 1 first: (uint160(player) << 8) | score,
    ///         0 = empty. Lens.leaderboard decodes it.
    function board(uint8 m) external view returns (uint256[10] memory b) {
        if (m > 2) revert R.BadPlayMode(m);
        Layout storage l = _L();
        uint256 w = l.boardRank[m];
        uint256 n = (w >> 120) & 0xF;
        for (uint256 r; r < n; r++) {
            uint256 x = (w >> (12 * r)) & 0xFFF;
            b[r] = (l.boardAddr[m][x & 0xF] << 8) | (x >> 4);
        }
    }

    /// @notice A player's career counters (see Career for the scope: counters start when this implementation is installed).
    function career(address p) external view returns (Career memory) {
        return _L().careers[p];
    }

    /// @notice ANYONE may end the run of a player who did not reveal within the window. The whole run is CAUGHT.
    function forfeit(address player, uint32 expectedRunId) external nonReentrant {
        Layout storage l = _L();
        RunData storage r = l.runs[player];
        // "a forfeit / abandon acts only on the run the caller saw" -> reads r.runId (live), expectedRunId -> REVERT WrongRun
        // -> saw run 1, live 2 => WrongRun(1,2) ; saw 2, live 2 => ok
        if (r.runId != expectedRunId) revert WrongRun(expectedRunId, r.runId);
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
        delete l.commitHash[player];
        l.engine.end(player);
        emit Forfeited(player, r.runId, r.turn);
    }

    /// @notice Leave a run that is locked to a RETIRED brains set (a pins-changing Brains upgrade): the player or the run's
    ///         live key ends it as CAUGHT, exactly like forfeit's end path (no learning, notebooks untouched), so the player
    ///         can start a new run on a registered set. Needs no commit and no waiting.
    function abandonRetired(address player, uint32 expectedRunId) external nonReentrant {
        Layout storage l = _L();
        RunData storage r = l.runs[player];
        // "a forfeit / abandon acts only on the run the caller saw" -> reads r.runId (live), expectedRunId -> REVERT WrongRun
        // -> saw run 1, live 2 => WrongRun(1,2) ; saw 2, live 2 => ok
        if (r.runId != expectedRunId) revert WrongRun(expectedRunId, r.runId);
        // "only the player or the run's live key may abandon" -> reads msg.sender, player, key, runId, expiry -> REVERT
        // NotAuthorized / KeyWrongRun / KeyExpired -> stranger => NotAuthorized ; the player => ok
        _auth(player, r.runId);
        // "the run must be started and ACTIVE (a PENDING rescue or an ended run has nothing to abandon)" -> reads r.started,
        // r.status -> REVERT NoActiveRun -> never started, CAUGHT or PENDING => NoActiveRun ; ACTIVE => ok
        if (!_isActive(r)) revert NoActiveRun();
        // "a run with a commit waiting leaves through reveal or forfeit, not here" -> reads r.committed -> REVERT AlreadyCommitted
        // -> committed=true => AlreadyCommitted ; false => ok
        if (r.committed) revert AlreadyCommitted();
        uint16 setId = l.editions[r.edition].brainsSetId;
        // "only a run on a brains set that is retired may be abandoned this way" -> reads setId, brains.isRetired(setId)
        // -> REVERT NotRetired -> house run (set 0) => NotRetired ; set 1 under current pins => NotRetired ; retired => ok
        if (setId == 0 || !IOutguardBrains(l.brains).isRetired(setId)) revert NotRetired();
        // state change like forfeit: status CAUGHT; hist, notebooks, positions, alert, catches, turn untouched
        r.status = R.CAUGHT;
        l.engine.end(player);
        emit Forfeited(player, r.runId, r.turn);
    }

    // ------------------------------------------------------------------ rescue

    /// @notice The rescue module saves the run: back to the Cell, ACTIVE, catches kept (so the next catch offers again).
    function acceptRescue(address player) external nonReentrant {
        Layout storage l = _L();
        // "only the configured rescue module may accept" -> reads msg.sender, module -> REVERT NotRescueModule
        // -> module 0xB0B, caller 0xBAD => NotRescueModule ; caller 0xB0B => ok ; module 0 (off): no caller is 0 => NotRescueModule
        if (msg.sender != l.rescueModule) revert NotRescueModule();
        RunData storage r = l.runs[player];
        // "only a PENDING run can be accepted" -> reads r.status -> REVERT NotPending
        // -> status CAUGHT (declined) => NotPending ; ACTIVE => NotPending ; PENDING => ok
        if (r.status != PENDING) revert NotPending();
        // "acceptance is open through pendingUntil, inclusive" -> reads block.number, pendingUntil
        // -> REVERT RescueExpired -> pendingUntil 500: block 500 => ok, 501 => RescueExpired
        if (block.number > l.until[player]) revert RescueExpired();
        l.engine.resume(player);
        r.status = R.ACTIVE;
        delete l.until[player];
        emit RescueAccepted(player, r.runId);
    }

    /// @notice End the paused run as CAUGHT. The player or the run's live key any time; ANYONE after the window.
    /// @param expectedRunId the run whose offer the caller saw; expectedUntil that offer's pendingUntil (one offer per block, so
    ///        (runId, until) names one offer): a delayed decline cannot end a LATER offer (after a paid rescue and a new catch,
    ///        or in a later run) and so cannot cost the player a streak they paid to keep.
    function declineRescue(address player, uint32 expectedRunId, uint40 expectedUntil) external nonReentrant {
        Layout storage l = _L();
        RunData storage r = l.runs[player];
        // "only a PENDING run can be declined" -> reads r.status -> REVERT NotPending
        // -> status ACTIVE (already accepted) => NotPending ; CAUGHT (already declined) => NotPending ; PENDING => ok
        if (r.status != PENDING) revert NotPending();
        // "a decline acts only on the offer the caller saw" -> reads r.runId, until[player] -> REVERT WrongRun / WrongOffer
        // -> saw run 1, live 2 => WrongRun(1,2) ; saw the offer until 500, live offer until 900 (same run) => WrongOffer(500,900)
        if (r.runId != expectedRunId) revert WrongRun(expectedRunId, r.runId);
        if (l.until[player] != expectedUntil) revert WrongOffer(expectedUntil, l.until[player]);
        // "inside the window only the player or the run's live key may decline; after it anyone may finalise"
        // -> reads block.number, pendingUntil -> branch (expiry checked BEFORE _auth)
        // -> pendingUntil 500: block 500 => _auth runs (stranger reverts NotAuthorized) ; block 501 => stranger ok
        bool expired = block.number > l.until[player];
        if (!expired) _auth(player, r.runId);
        r.status = R.CAUGHT;
        delete l.until[player];
        emit RescueDeclined(player, r.runId, expired);
    }

    /// @dev After a resolved turn (the run record is already written). Pauses a run caught for the 3rd (or later) time.
    function _maybeOffer(address player, RunData storage r, Layout storage l, IOutguardEngine.Outcome memory o)
        private
    {
        // "a module must be set; otherwise the catch ends the run as always" -> reads module -> branch (return)
        // -> module 0 => nothing changes ; module 0xB0B => go on
        if (l.rescueModule == address(0)) return;
        // "only a catch that ENDED the run (status CAUGHT) can be offered; escape/timeout/active never are"
        // -> reads o.status -> branch (return) -> ACTIVE (1st or 2nd catch) => return ; CAUGHT => go on
        if (o.status != R.CAUGHT) return;
        // "the offer starts at the third catch" -> reads o.catches vs MAX_CATCHES -> branch (return)
        // -> catches 2 would not be CAUGHT anyway ; catches 3 => go on
        if (o.catches < R.MAX_CATCHES) return;
        // "no offer on the final turn: a revived run would have no turn left" -> reads o.turn (already +1) vs TURNS
        // -> branch (return) -> turn 24 => return (caught on the last move) ; turn 23 => go on
        if (o.turn >= R.TURNS) return;
        // "an edition may switch the rescue pause off" -> reads the run's edition rescuePolicy -> branch (return)
        // -> policy 0 => return (the catch ends the run) ; policy 1 => go on
        if (l.editions[r.edition].rescuePolicy != RESCUE_ON) return;
        r.status = PENDING;
        uint40 until = uint40(block.number + RESCUE_WINDOW);
        l.until[player] = until;
        // the turn in the event is the PRE-move turn (the turn the catch happened on)
        emit RescueOffered(player, r.runId, o.turn - 1, o.catches);
    }

    /// @dev For startRun: refuse while a rescue window is open; after it, finalise to CAUGHT first.
    function _finaliseExpired(address player, RunData storage r, Layout storage l) private {
        // "a run that is not paused needs no handling here" -> reads r.status -> branch (return)
        // -> status ACTIVE/CAUGHT/ESCAPED/TIMEOUT => return (the start rules decide) ; PENDING => go on
        if (r.status != PENDING) return;
        // "you cannot start a new run while the rescue window is open" -> reads block.number, pendingUntil
        // -> REVERT RunPending -> pendingUntil 500: block 500 => RunPending ; 501 => finalised, start goes on
        if (block.number <= l.until[player]) revert RunPending();
        r.status = R.CAUGHT;
        delete l.until[player];
        emit RescueDeclined(player, r.runId, true);
    }

    // ------------------------------------------------------------------ upgrade

    function _authorizeUpgrade(address) internal view override onlyOwner {
        // "the game must be drained (closed, every window run out) before the Kernel logic changes"
        // -> reads drained() -> REVERT NotDrained -> open, or closed at 100 and block 500 (needs > 500) => NotDrained ;
        //    closed at 100 and block 501 => ok
        if (!drained()) revert NotDrained();
    }

    // ------------------------------------------------------------------ internals

    function _auth(address player, uint32 runId) internal view {
        // "the player always acts for themselves, without reading the key slot (gas)"
        // -> reads msg.sender, player -> branch (return) -> caller 0xBEEF == player 0xBEEF => ok, key slot not read
        if (msg.sender == player) return;
        Key memory k = _L().keys[player];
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

    function _isActive(RunData storage r) private view returns (bool) {
        // "the run was started and is ACTIVE" -> reads r.started, r.status
        // -> never started => false ; started + ESCAPED/PENDING => false ; started + ACTIVE => true
        return r.started && r.status == R.ACTIVE;
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {OutguardRules as R} from "./OutguardRules.sol";
import {IOutguardEngine, IKernelRefs, SNAPSHOT_SCHEMA} from "./IOutguardEngine.sol";
import {IOutguardBrains} from "./IOutguardBrains.sol";

/// @title OutguardEngine
/// @notice The world of the game: per-player prison state, the two shared notebooks, the canonical last-6 move history
///         and the rescue transition. It knows NOTHING about commits, keys or money: only the Kernel proxy (set in
///         `initialize`) may write. Rules live in the OutguardRules library, linked inside this implementation.
///         UUPS: storage is one ERC-7201 struct at slot ("outguardx.engine.v1"), so a logic upgrade keeps every
///         player's world and notebooks. An upgrade needs the owner AND `kernel.drained()` (Rahul decision A, 21 Nov).
///         Notebooks are shared per player and per PLAY mode (Easy 0 / Medium 1 / Hard 2, Rules v4): Easy keeps the legacy mappings
///         (persist, never fade, no epoch); Medium and Hard live in `nbPlay` and fade LAZILY (see `_nbEff`).
/// @dev    Edition registry lives in the KERNEL, not here: the owner who opens / closes editions and the drain
///         timer are Kernel concerns, so the Engine stays a pure kernel-slave and gets only the `mode` it must run.
contract OutguardEngine is IOutguardEngine, Initializable, UUPSUpgradeable, Ownable2StepUpgradeable {
    /// The original fields occupy one storage slot. `runId` = the Kernel's run id; `revision` = bumped on EVERY world write. `last4`: last 4 moves, 2 bits each, OLDEST in the LOW bits (as today).
    /// `last6`: same packing for the last 6 moves (12 bits), reset at run start, kept through catches.
    /// `stun` bitmask: bit 0 = G1, bit 1 = G2, bit 2 = G3. `exists` is false only before the first `begin`.
    struct World {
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
        uint16 last6;
        uint8 last6Len;
        uint8 mode;
        uint16 editionId;
        bool exists;
        uint32 runId;
        uint32 revision;
        /// byte 31 (was spare): play mode of the run, 0 Easy 1 Medium 2 Hard. Zero in old data = Easy.
        uint8 playMode;
        bool noAmbush; // appended storage, zero for runs created by older implementations
    }

    /// Medium / Hard shared notebooks of one player. g2 = G2 (256 bit). g1g3rec = G1 bits 0..127 | G3 bits 128..159 (the PAYLOAD) |
    /// lastEpoch uint32 @160..191 (epoch value at the last write of this set) | epoch uint32 @192..223 (runs of this play mode STARTED).
    struct NbRec {
        uint256 g2;
        uint256 g1g3rec;
    }

    /// @custom:storage-location erc7201:outguardx.engine.v1
    struct Layout {
        address kernel;
        mapping(address => World) world;
        /// Guard 2 notebook: 256 bits, ctx2 = room*4 + last move, 8 bits per ctx. Persists across runs, no decay.
        mapping(address => uint256) nbG2;
        /// Guard 1 in bits 0..127 (16 ctx x 8), Guard 3 in bits 128..159 (4 ctx x 8). Persists, no decay.
        mapping(address => uint256) nbG1G3;
        // ---- appended in step 6 (S6c), append-only: nothing above moved or changed type
        /// Medium (1) and Hard (2) notebooks per player; Easy (0) stays in nbG2 / nbG1G3.
        mapping(address => mapping(uint8 => NbRec)) nbPlay;
        /// the seed of the player's previous resolved turn (Medium's shown guard uses it); written only by Medium steps.
        mapping(address => uint256) prevSeed;
    }

    /// keccak256(abi.encode(uint256(keccak256("outguardx.engine.v1")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant LAYOUT_SLOT = 0xe9a90263238fa7a85f776beaec685b28a00b6f8d89e205836565944578943d00;

    uint8 public constant MODE_HOUSE = 0;
    uint8 public constant MODE_CHIPS = 1;

    error NotKernel();
    error NotDrained();
    error ZeroAddress();
    error BadMode(uint8 mode);
    error NotActive();
    error NotResumable();
    error BrainsNotSet();

    /// Everything the UI needs to show how one turn was decided, one packed word (Kernel TurnResolved is unchanged). Emitted by MEDIUM and
    /// HARD steps only (Easy: nothing hidden, and the event cost ~5k gas = +6% on an Easy step, over the C6 budget).
    /// bits: 0..7 turn (before the move) | 8..9 playMode | 10..11 shown guard (3 none) | 12..14 stunNew mask (G1..G3) | 15..18 catchers mask
    /// (G1,G2,G3,G1b) | 19 near | 20..23 random-placement mask (G1,G2,G3,G1b) | 24..55 placed room x4 (G1,G2,G3,G1b; 255 absent) |
    /// 56..79 pass-1 planned room x3 (255 stunned) | 80..85 final top move x3 (2 bits each) | 86..136 hide roll x3 (17 bits each, 65536 = none).
    event TurnDetail(address indexed player, uint32 indexed runId, uint256 packed);

    /// fade policy per play mode, 2 bits each (0 none, 1 soft, 2 full): Easy NONE, Medium SOFT, Hard FULL (step5-prereg.txt RESULT).
    /// Prereg fallbacks (Hard SOFT, Medium NONE) change this ONE constant. Easy is not read: the Engine never fades Easy.
    uint256 internal constant FADE_POLICY = (0) | (1 << 2) | (2 << 4);

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers(); // the implementation itself can never be initialised
    }

    /// @param owner_  upgrade authority (still needs kernel.drained()).
    /// @param kernel_ the Kernel PROXY address: the only caller of every writer.
    function initialize(address owner_, address kernel_) external initializer {
        // "the kernel must be a real address" -> reads kernel_ -> REVERT ZeroAddress -> 0x0 => ZeroAddress ; 0xAB => ok
        if (kernel_ == address(0)) revert ZeroAddress();
        __Ownable_init(owner_);
        _L().kernel = kernel_;
    }

    function _L() internal pure returns (Layout storage l) {
        bytes32 slot = LAYOUT_SLOT;
        assembly {
            l.slot := slot
        }
    }

    modifier onlyKernel() {
        // "only the Kernel proxy may write" -> reads msg.sender vs stored kernel -> REVERT NotKernel
        // -> kernel 0xAB, caller 0xCD => NotKernel ; caller 0xAB => ok
        if (msg.sender != _L().kernel) revert NotKernel();
        _;
    }

    function kernel() external view returns (address) {
        return _L().kernel;
    }

    // ------------------------------------------------------------------ views

    /// fade policy of a play mode (0 none, 1 soft, 2 full). Easy is always NONE (asserted by tests).
    function fadePolicy(uint8 playMode_) public view virtual returns (uint8) {
        return uint8((FADE_POLICY >> (2 * uint256(playMode_))) & 3);
    }

    /// the play mode of the player's current / last run (0 Easy)
    function playMode(address player) external view returns (uint8) {
        return _L().world[player].playMode;
    }

    /// True when the player's current (or last) run was begun by a rules v3 edition: no lockdown ambush (beginNoAmbush).
    function noAmbushOf(address player) external view returns (bool) {
        return _L().world[player].noAmbush;
    }

    /// Medium's shown guard for the player's NEXT turn, from STORED state only (stun now, previous seed): 0..2, or 3 = none
    /// (Easy, Hard, every guard stunned, or no ACTIVE run).
    function shownGuard(address player) external view returns (uint8) {
        Layout storage l = _L();
        World memory w = l.world[player];
        if (!w.exists || w.status != R.ACTIVE) return R.SHOWN_NONE;
        return _shown(l, player, w);
    }

    function _shown(Layout storage l, address player, World memory w) private view returns (uint8) {
        return w.playMode == 0 ? R.SHOWN_NONE : R.shownGuard(player, w.runId, w.turn, l.prevSeed[player], w.stun, w.playMode);
    }

    function snapshot(address player) external view returns (Snapshot memory sn) {
        Layout storage l = _L();
        World memory w = l.world[player];
        (uint256[3] memory nb,) = _nbEff(l, player, w.playMode);
        return _snap(w, nb);
    }

    /// The player's notebooks of play mode `pm` as the rules must see them NOW: Easy = the legacy words; Medium / Hard =
    /// the stored payload with the lazy fade applied for the run starts missed since the last write (epoch - lastEpoch).
    /// Returns a fresh array and the set's current epoch (0 for Easy). Only the 160 payload bits are ever read as notebooks.
    function _nbEff(Layout storage l, address player, uint8 pm) private view returns (uint256[3] memory nb, uint256 epoch) {
        // "Easy reads the legacy words and never fades" -> reads pm -> branch -> 0 => nbG1G3 / nbG2 as they are
        if (pm == 0) {
            uint256 g = l.nbG1G3[player];
            return ([g & type(uint128).max, l.nbG2[player], (g >> 128) & type(uint32).max], 0);
        }
        NbRec storage r = l.nbPlay[player][pm];
        uint256 rec = r.g1g3rec;
        epoch = uint32(rec >> 192);
        nb = [rec & type(uint128).max, r.g2, (rec >> 128) & type(uint32).max];
        // "fade by the run starts missed since the last write" -> reads epoch, lastEpoch (uint32 @160) -> missed = epoch - lastEpoch
        nb = R.fadeNb(nb, uint8(fadePolicy(pm)), epoch - uint32(rec >> 160));
    }

    /// the notebooks of play mode `pm` for `player` as the rules would see them now (same function as snapshot().nb for a run of that mode)
    function notebooksOf(address player, uint8 pm) external view returns (uint256[3] memory nb) {
        // "play mode is 0, 1 or 2" -> reads pm -> REVERT BadPlayMode -> 3 => BadPlayMode(3) ; 2 => ok
        if (pm > 2) revert R.BadPlayMode(pm);
        (nb,) = _nbEff(_L(), player, pm);
    }

    function _snap(World memory w, uint256[3] memory nb) private pure returns (Snapshot memory sn) {
        sn.schemaId = SNAPSHOT_SCHEMA;
        sn.runId = w.runId;
        sn.editionId = w.editionId;
        sn.revision = w.revision;
        sn.s = _toState(w);
        sn.nb = [nb[0], nb[1], nb[2]]; // own copy: the rules learn the notebooks in place
        sn.last6 = w.last6;
        sn.last6Len = w.last6Len;
        sn.mode = w.mode;
    }

    /// Legal-move bitmask for the player's next move (bit m = move m), 0 if there is no ACTIVE run.
    function legalMoves(address player) external view returns (uint8 mask) {
        World storage w = _L().world[player];
        // "no ACTIVE run, no legal move" -> reads w.exists, w.status -> branch (return 0)
        // -> never begun => 0 ; status CAUGHT => 0 ; ACTIVE => go on
        if (!w.exists || w.status != R.ACTIVE) return 0;
        uint8 room = w.room;
        uint8 opening = w.opening;
        for (uint8 m; m < 4; m++) {
            if (R.dest3(room, m, opening) != R.NONE) mask |= uint8(1 << m);
        }
    }

    // ------------------------------------------------------------------ writers (Kernel only)

    /// @notice Fresh run of play mode `playMode` (0 Easy, 1 Medium, 2 Hard). Medium / Hard bump the epoch of that mode's notebooks
    ///         (= the sim's "played": the run counts from its START, even if abandoned with zero turns). Easy has no epoch.
    function begin(address player, uint32 runId, uint16 editionId, uint8 mode, uint8 playMode_) external onlyKernel {
        _begin(player, runId, editionId, mode, playMode_, false);
    }

    function beginNoAmbush(address player, uint32 runId, uint16 editionId, uint8 mode, uint8 playMode_) external onlyKernel {
        _begin(player, runId, editionId, mode, playMode_, true);
    }

    function _begin(address player, uint32 runId, uint16 editionId, uint8 mode, uint8 playMode_, bool noAmbush) private {
        Layout storage l = _L();
        // "play mode is 0, 1 or 2" -> reads playMode_ -> REVERT BadPlayMode -> 3 => BadPlayMode(3) ; 2 => ok
        if (playMode_ > 2) revert R.BadPlayMode(playMode_);
        // "mode is 0 (house) or 1 (chips)" -> reads mode -> REVERT BadMode -> 2 => BadMode(2) ; 0, 1 => ok
        if (mode > MODE_CHIPS) revert BadMode(mode);
        World memory n; // all zero
        n.hist = 15;
        n.pos1 = 8; // West Gate, G1 cycle[0]
        n.pos2 = R.G2_HOME; // Office
        n.pos3 = 3; // Engine Room, G3 patrol[0]
        n.w1 = 1;
        n.w3 = 1;
        n.status = R.ACTIVE;
        n.mode = mode;
        n.editionId = editionId;
        n.playMode = playMode_;
        n.noAmbush = noAmbush;
        n.exists = true;
        n.runId = runId;
        n.revision = l.world[player].revision + 1; // monotonic across runs: a forecast of an old run can never match
        l.world[player] = n;
        // "Medium / Hard: one more run of this mode has STARTED" -> reads playMode_ -> branch -> bump epoch (bits 192..223 only)
        if (playMode_ != 0) {
            NbRec storage r = l.nbPlay[player][playMode_];
            uint256 rec = r.g1g3rec;
            uint256 e = uint32(rec >> 192) + 1; // checked: 2^32 runs of one mode would revert, never carry into bit 224
            r.g1g3rec = (rec & ~(uint256(type(uint32).max) << 192)) | (e << 192);
        }
    }

    /// @notice Resolve one turn with `seed` (chosen by the Kernel). Reverts R.IllegalMove on an illegal move.
    ///         Execution mode 0: house M0; 1: the chips' forecasts `f`. Play mode (stored by begin): the shown guard is computed from STORED
    ///         state (stun, previous seed), the notebooks are the lazily faded set of that play mode and are written back with lastEpoch = epoch.
    function step(address player, uint8 move, uint256 seed, Forecasts calldata f)
        public
        virtual
        onlyKernel
        returns (Outcome memory o)
    {
        Layout storage l = _L();
        World memory w = l.world[player];
        // "only an ACTIVE, begun run can take a turn" -> reads w.exists, w.status -> REVERT NotActive
        // -> never begun => NotActive ; CAUGHT => NotActive ; ACTIVE => ok
        if (!w.exists || w.status != R.ACTIVE) revert NotActive();
        uint8 pm = w.playMode;
        (uint256[3] memory nb, uint256 epoch) = _nbEff(l, player, pm);
        // the PRE-move snapshot for the Brains' learning: taken before anything resolves; the rules library learns
        // the notebooks IN PLACE, so `pre` owns its own copies (its own State, its own nb array)
        Snapshot memory pre = _snap(w, nb);
        R.State memory before = _toState(w);
        R.State memory a;
        uint256[3] memory nbA;
        {
            // "Medium shows one non-stunned guard, chosen from the previous seed; Easy and Hard show none" -> reads pm -> branch
            uint8 shown = _shown(l, player, w);
            uint256[55] memory ev;
            uint256[14] memory xv;
            // "chips editions resolve with the chips' forecasts, the house edition with the M0 brain"
            // -> reads w.mode -> branch -> mode 0 => house M0 ; mode 1 => the forecasts f
            // (ONE call into the rules: see R.resolveModes)
            (a, nbA, ev, xv) = R.resolveModes(before, nb, move, seed, w.mode == MODE_CHIPS, f.top, f.second, f.conf, pm, shown, w.noAmbush);
            // "only Medium / Hard have hidden choices worth a detail event; Easy stays within +2% gas of S6b (C6)" -> reads pm -> branch
            if (pm != 0) emit TurnDetail(player, w.runId, _pack(w.turn, pm, ev, xv));
        }

        _fromState(a, w);
        _push6(w, move);
        w.revision++;
        l.world[player] = w;
        // "Easy writes the legacy words; Medium / Hard write their record with lastEpoch = epoch (this set is fresh as of now)"
        // -> reads pm -> branch -> 0 => nbG2 / nbG1G3 ; 1, 2 => nbPlay[pm] (payload bits 0..159, stamp 160..191, epoch 192..223)
        if (pm == 0) {
            l.nbG2[player] = nbA[1];
            l.nbG1G3[player] = nbA[0] | (nbA[2] << 128);
        } else {
            NbRec storage r = l.nbPlay[player][pm];
            r.g2 = nbA[1];
            r.g1g3rec = nbA[0] | (nbA[2] << 128) | (epoch << 160) | (epoch << 192);
            // "only Medium reads the previous seed" -> reads pm -> branch
            if (pm == 1) l.prevSeed[player] = seed;
        }
        // "a chips run teaches the guards' personal notebooks from the PRE-move state; the house run has none"
        // -> reads w.mode -> branch -> mode 1 => Brains.learn(pre) (the ONLY learner) ; mode 0 => nothing
        // -> mode 1 with no Brains wired => REVERT BrainsNotSet (the Kernel never starts such a run)
        if (w.mode == MODE_CHIPS) {
            address b = IKernelRefs(l.kernel).brains();
            if (b == address(0)) revert BrainsNotSet();
            IOutguardBrains(b).learn(player, pre, move);
        }
        return Outcome(a.status, a.turn, a.room, a.catches, a.alert);
    }

    /// TurnDetail word (layout: see the event)
    function _pack(uint8 turn, uint8 pm, uint256[55] memory ev, uint256[14] memory xv) private pure returns (uint256 p) {
        p = uint256(turn) | (uint256(pm) << 8) | ((xv[0] & 3) << 10) | (ev[5] << 12) | (ev[6] << 13) | (ev[7] << 14);
        p |= ((ev[8] | ev[9]) << 15) | (ev[1] << 19);
        for (uint256 g; g < 4; g++) {
            p |= ev[45 + 3 * g] << (20 + g);
            p |= (ev[43 + 3 * g] == 1 ? ev[44 + 3 * g] : 255) << (24 + 8 * g);
        }
        for (uint256 g; g < 3; g++) {
            p |= xv[10 + g] << (56 + 8 * g);
            p |= xv[4 + g] << (80 + 2 * g);
            p |= xv[1 + g] << (86 + 17 * g);
        }
    }

    /// @notice The rescue transition: back to the Cell, ACTIVE, guard 2 home, catches kept.
    ///         Applies exactly what the rules' non-terminal catch branch does ("o.room = 0; np[1] = G2_HOME").
    function resume(address player) external onlyKernel {
        World storage w = _L().world[player];
        // "only a run the engine holds as CAUGHT can be resumed" -> reads w.status -> REVERT NotResumable
        // -> never begun (status 0) => NotResumable ; ACTIVE => NotResumable ; ESCAPED => NotResumable ; CAUGHT => ok
        if (w.status != R.CAUGHT) revert NotResumable();
        w.room = 0; // Cell
        w.pos2 = R.G2_HOME; // guard 2 goes home (not a physical move)
        w.status = R.ACTIVE;
        w.revision++;
    }

    /// @notice The Kernel ended the run outside a turn (forfeit): status CAUGHT, nothing else changes.
    function end(address player) external onlyKernel {
        World storage w = _L().world[player];
        w.status = R.CAUGHT;
        w.revision++;
    }

    // ------------------------------------------------------------------ upgrade

    function _authorizeUpgrade(address) internal view override onlyOwner {
        // "the game must be drained before the engine logic changes" -> reads kernel.drained() -> REVERT NotDrained
        // -> kernel open or windows still running => NotDrained ; closed and past the windows => ok
        if (!IKernelRefs(_L().kernel).drained()) revert NotDrained();
    }

    // ------------------------------------------------------------------ internals

    /// push `move` onto last6 (oldest low; shifts the oldest out once 6 are stored)
    function _push6(World memory w, uint8 move) private pure {
        // "keep only the 6 most recent moves" -> reads w.last6Len -> branch
        // -> len 2 => append at bits 4..5, len 3 ; len 6 => drop the oldest (>> 2), new move at bits 10..11
        if (w.last6Len < 6) {
            w.last6 |= uint16(uint256(move) << (2 * uint256(w.last6Len)));
            w.last6Len++;
        } else {
            w.last6 = uint16((uint256(w.last6) >> 2) | (uint256(move) << 10));
        }
    }

    function _toState(World memory r) private pure returns (R.State memory s) {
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

    function _fromState(R.State memory s, World memory r) private pure {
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

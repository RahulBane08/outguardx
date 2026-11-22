// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {OutguardRules as R} from "../../src/OutguardRules.sol";
import {IOutguardEngine, IKernelRefs, SNAPSHOT_SCHEMA} from "../../src/IOutguardEngine.sol";
import {ILegacyEngine} from "./ILegacyEngine.sol";
import {IOutguardBrains} from "../../src/IOutguardBrains.sol";

/// @title OutguardEngine
/// @notice The world of the game: per-player prison state, the two shared notebooks, the canonical last-6 move history
///         and the rescue transition. It knows NOTHING about commits, keys or money: only the Kernel proxy (set in
///         `initialize`) may write. Rules live in the OutguardRules library, linked inside this implementation.
///         UUPS: storage is one ERC-7201 struct at slot ("outguardx.engine.v1"), so a logic upgrade keeps every
///         player's world and notebooks. An upgrade needs the owner AND `kernel.drained()` (Rahul decision A, 21 Nov).
///         Notebooks are shared per player (same rule as today: they persist across runs, no decay).
/// @dev    Edition registry lives in the KERNEL, not here: the owner who opens / closes editions and the drain
///         timer are Kernel concerns, so the Engine stays a pure kernel-slave and gets only the `mode` it must run.
contract LegacyEngine is ILegacyEngine, Initializable, UUPSUpgradeable, Ownable2StepUpgradeable {
    /// One storage slot (31 bytes). `runId` = the Kernel's run id; `revision` = bumped on EVERY world write. `last4`: last 4 moves, 2 bits each, OLDEST in the LOW bits (as today).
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
    }

    /// @custom:storage-location erc7201:outguardx.engine.v1
    struct Layout {
        address kernel;
        mapping(address => World) world;
        /// Guard 2 notebook: 256 bits, ctx2 = room*4 + last move, 8 bits per ctx. Persists across runs, no decay.
        mapping(address => uint256) nbG2;
        /// Guard 1 in bits 0..127 (16 ctx x 8), Guard 3 in bits 128..159 (4 ctx x 8). Persists, no decay.
        mapping(address => uint256) nbG1G3;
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

    function snapshot(address player) external view returns (IOutguardEngine.Snapshot memory sn) {
        Layout storage l = _L();
        return _snap(l.world[player], l.nbG1G3[player], l.nbG2[player]);
    }

    function _snap(World memory w, uint256 g1g3, uint256 g2) private pure returns (IOutguardEngine.Snapshot memory sn) {
        sn.schemaId = SNAPSHOT_SCHEMA;
        sn.runId = w.runId;
        sn.editionId = w.editionId;
        sn.revision = w.revision;
        sn.s = _toState(w);
        sn.nb = [g1g3 & type(uint128).max, g2, (g1g3 >> 128) & type(uint32).max];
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

    /// @notice Fresh run for `player`: world reset, last6 reset, notebooks KEPT (no decay).
    function begin(address player, uint32 runId, uint16 editionId, uint8 mode) external onlyKernel {
        Layout storage l = _L();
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
        n.exists = true;
        n.runId = runId;
        n.revision = l.world[player].revision + 1; // monotonic across runs: a forecast of an old run can never match
        l.world[player] = n;
    }

    /// @notice Resolve one turn with `seed` (chosen by the Kernel). Reverts R.IllegalMove on an illegal move.
    ///         mode 0: R.resolve (house M0). mode 1: R.resolveWithChips with the forecasts `f`.
    function step(address player, uint8 move, uint256 seed, IOutguardEngine.Forecasts calldata f)
        public
        virtual
        onlyKernel
        returns (IOutguardEngine.Outcome memory o)
    {
        Layout storage l = _L();
        World memory w = l.world[player];
        // "only an ACTIVE, begun run can take a turn" -> reads w.exists, w.status -> REVERT NotActive
        // -> never begun => NotActive ; CAUGHT => NotActive ; ACTIVE => ok
        if (!w.exists || w.status != R.ACTIVE) revert NotActive();
        uint256 g = l.nbG1G3[player];
        uint256[3] memory nb = [g & type(uint128).max, l.nbG2[player], (g >> 128) & type(uint32).max];
        // the PRE-move snapshot for the Brains' learning: taken before anything resolves; the rules library learns
        // the notebooks IN PLACE, so `pre` owns its own copies (its own State, its own nb array)
        IOutguardEngine.Snapshot memory pre = _snap(w, g, l.nbG2[player]);
        R.State memory before = _toState(w);
        R.State memory a;
        uint256[3] memory nbA;
        // "chips editions resolve with the chips' forecasts, the house edition with the M0 brain"
        // -> reads w.mode -> branch -> mode 0 => R.resolve ; mode 1 => R.resolveWithChips(f)
        // (ONE call into the rules: see R.resolveMode)
        (a, nbA,) = R.resolveMode(before, nb, move, seed, w.mode == MODE_CHIPS, f.top, f.second, f.conf);

        _fromState(a, w);
        _push6(w, move);
        w.revision++;
        l.world[player] = w;
        l.nbG2[player] = nbA[1];
        l.nbG1G3[player] = nbA[0] | (nbA[2] << 128);
        // "a chips run teaches the guards' personal notebooks from the PRE-move state; the house run has none"
        // -> reads w.mode -> branch -> mode 1 => Brains.learn(pre) (the ONLY learner) ; mode 0 => nothing
        // -> mode 1 with no Brains wired => REVERT BrainsNotSet (the Kernel never starts such a run)
        if (w.mode == MODE_CHIPS) {
            address b = IKernelRefs(l.kernel).brains();
            if (b == address(0)) revert BrainsNotSet();
            IOutguardBrains(b).learn(player, pre, move);
        }
        return IOutguardEngine.Outcome(a.status, a.turn, a.room, a.catches, a.alert);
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

// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OutguardX} from "./OutguardX.sol";
import {OutguardRules as R} from "./OutguardRules.sol";
import {IOutguardRescue, RESCUE_PENDING} from "./IOutguardRescue.sol";

/// @title OutguardRescuable
/// @notice OutguardX plus the pause after a catch. From the 3rd catch on (and not on the final turn, and only while a
///         rescue module is set) the catch does not end the run: it becomes PENDING for RESCUE_WINDOW blocks. The
///         rescue module may accept (back to the Cell, ACTIVE, streak intact) inside the window; otherwise the run
///         ends CAUGHT. All pause logic lives HERE; the module (money, prices) lives elsewhere.
///         Storage is namespaced (ERC-7201 style, slot below) so inheriting it shifts NO slot of the child.
abstract contract OutguardRescuable is OutguardX, IOutguardRescue {
    struct RescueStore {
        address module;
        mapping(address => uint40) until;
    }

    /// keccak256(abi.encode(uint256(keccak256("outguardx.rescue.v1")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant RESCUE_SLOT = 0x27940eb2f59e778acf116d79e9f5195464e915dab494910bbdd862af4a0e6400;

    uint8 internal constant PENDING = RESCUE_PENDING;
    uint256 public constant RESCUE_WINDOW = 200;

    event RescueModuleSet(address indexed module);

    error NotRescueModule();
    error NotPending();
    error RescueExpired();
    error RunPending();

    function _rs() private pure returns (RescueStore storage s) {
        bytes32 slot = RESCUE_SLOT;
        assembly {
            s.slot := slot
        }
    }

    /// @dev The child reverts here unless msg.sender may configure the rescue module (e.g. its owner).
    function _checkRescueOwner() internal view virtual;

    function rescueModule() external view returns (address) {
        return _rs().module;
    }

    function pendingUntil(address player) external view returns (uint40) {
        return _rs().until[player];
    }

    /// @notice Set the rescue module (address(0) switches the pause off: catches end the run as before).
    function setRescueModule(address module) external {
        _checkRescueOwner();
        _rs().module = module;
        emit RescueModuleSet(module);
    }

    /// @notice The rescue module saves the run: back to the Cell, ACTIVE, catches kept (so the next catch offers again).
    ///         Applies exactly what the rules' non-terminal catch branch does (OutguardRules.sol "o.room = 0; np[1] = G2_HOME").
    function acceptRescue(address player) external {
        // "only the configured rescue module may accept" -> reads msg.sender, module -> REVERT NotRescueModule
        // -> module 0xB0B, caller 0xBAD => NotRescueModule ; caller 0xB0B => ok ; module 0 (off): no caller is 0 => NotRescueModule
        if (msg.sender != _rs().module) revert NotRescueModule();
        Run storage r = runs[player];
        // "only a PENDING run can be accepted" -> reads r.status -> REVERT NotPending
        // -> status CAUGHT (declined) => NotPending ; ACTIVE => NotPending ; PENDING => ok
        if (r.status != PENDING) revert NotPending();
        // "acceptance is open through pendingUntil, inclusive" -> reads block.number, pendingUntil
        // -> REVERT RescueExpired -> pendingUntil 500: block 500 => ok, 501 => RescueExpired
        if (block.number > _rs().until[player]) revert RescueExpired();
        r.room = 0; // Cell
        r.pos2 = R.G2_HOME; // guard 2 goes home (not a physical move)
        r.status = R.ACTIVE;
        delete _rs().until[player];
        emit RescueAccepted(player, r.runId);
    }

    /// @notice End the paused run as CAUGHT. The player or the run's live key any time; ANYONE after the window.
    function declineRescue(address player) external {
        Run storage r = runs[player];
        // "only a PENDING run can be declined" -> reads r.status -> REVERT NotPending
        // -> status ACTIVE (already accepted) => NotPending ; CAUGHT (already declined) => NotPending ; PENDING => ok
        if (r.status != PENDING) revert NotPending();
        // "inside the window only the player or the run's live key may decline; after it anyone may finalise"
        // -> reads block.number, pendingUntil -> branch (expiry checked BEFORE _auth)
        // -> pendingUntil 500: block 500 => _auth runs (stranger reverts NotAuthorized) ; block 501 => stranger ok
        bool expired = block.number > _rs().until[player];
        if (!expired) _auth(player, r.runId);
        r.status = R.CAUGHT;
        delete _rs().until[player];
        emit RescueDeclined(player, r.runId, expired);
    }

    /// @dev Call at the END of the child's _afterResolve (the run was already written). Pauses a run that was just
    ///      caught for the 3rd (or later) time.
    function _maybeOffer(address player) internal {
        // "a module must be set; otherwise the catch ends the run as always" -> reads module -> branch (return)
        // -> module 0 => nothing changes ; module 0xB0B => go on
        if (_rs().module == address(0)) return;
        Run storage r = runs[player];
        // "only a catch that ENDED the run (status CAUGHT) can be offered; escape/timeout/active never are"
        // -> reads r.status -> branch (return) -> ACTIVE (1st or 2nd catch) => return ; CAUGHT => go on
        if (r.status != R.CAUGHT) return;
        // "the offer starts at the third catch" -> reads r.catches vs MAX_CATCHES -> branch (return)
        // -> catches 2 would not be CAUGHT anyway ; catches 3 => go on
        if (r.catches < R.MAX_CATCHES) return;
        // "no offer on the final turn: a revived run would have no turn left" -> reads r.turn (already +1) vs TURNS
        // -> branch (return) -> turn 24 => return (caught on the last move) ; turn 23 => go on
        if (r.turn >= R.TURNS) return;
        r.status = PENDING;
        uint40 until = uint40(block.number + RESCUE_WINDOW);
        _rs().until[player] = until;
        // the turn in the event is the PRE-move turn (the turn the catch happened on)
        emit RescueOffered(player, r.runId, r.turn - 1, r.catches);
    }

    /// @dev For startRun: refuse while a rescue window is open; after it, finalise to CAUGHT first.
    function _finaliseExpired(address player) internal {
        Run storage r = runs[player];
        // "a run that is not paused needs no handling here" -> reads r.status -> branch (return)
        // -> status ACTIVE/CAUGHT/ESCAPED/TIMEOUT => return (the base start rules decide) ; PENDING => go on
        if (r.status != PENDING) return;
        // "you cannot start a new run while the rescue window is open" -> reads block.number, pendingUntil
        // -> REVERT RunPending -> pendingUntil 500: block 500 => RunPending ; 501 => finalised, start goes on
        if (block.number <= _rs().until[player]) revert RunPending();
        r.status = R.CAUGHT;
        delete _rs().until[player];
        emit RescueDeclined(player, r.runId, true);
    }
}

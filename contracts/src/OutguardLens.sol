// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IOutguardEngine} from "./IOutguardEngine.sol";
import {IRescueRun} from "./IOutguardRescue.sol";
import {OutguardKernel} from "./OutguardKernel.sol";
import {OutguardBrains} from "./OutguardBrains.sol";
import {OutguardBribes} from "./OutguardBribes.sol";

/// @title OutguardLens
/// @notice Plain, stateless, read-only helper for the UI: ONE eth_call returns everything the screen needs for a
///         player. It holds no state, owns nothing and cannot write. Bound at construction to the Kernel PROXY and the
///         Bribes PROXY (the Brains / Engine proxies are read from the Kernel). If any of them is upgraded the Lens still
///         works as long as the ABI used here is unchanged; otherwise deploy a new Lens (it is free and has no state).
///
///         ABI (single entry point):
///           playerView(address player) returns (PlayerView v)
///
///         struct PlayerView
///           IRescueRun.Run run            the Kernel's run record: room, hist, turn, catches, alert, lock, stun, pos1..3,
///                                         w1, w3, status (0 ACTIVE, 1 ESCAPED, 2 CAUGHT, 3 TIMEOUT, 4 PENDING = rescue
///                                         offer open), opening, last4Len, last4, started, committed, commitBlock, runId,
///                                         brainsSet (the run's edition's set, 0 = house)
///           IOutguardEngine.Snapshot snap the Engine's versioned snapshot (schemaId, runId, editionId, revision, s =
///                                         full R.State, nb = [G1,G2,G3] shared notebooks, last6, last6Len, mode)
///           uint8   legalMoves            bit m set = move m legal now (0 when no live run)
///           address sessionKey, uint40 keyExpiry, uint32 keyRunId   the stored session key and what it is bound to
///           bytes32 commitHash            the open commit's hash (0 when none; commitBlock is in `run`)
///           uint8   readyMask, Forecasts forecasts   guards that already thought this turn (bit g) and their cached
///                                         top / second / conf per guard (zeros if stale or empty)
///           uint40  pendingUntil          last block a rescue can be accepted (0 = no offer)
///           uint256 rescuePrice           price of the NEXT bribe in the player's current run (0 if no Bribes module)
///           uint32  rescueRunId           the run that quote belongs to: pass it as `expectedRunId` to Bribes.pay(player, runId)
///           uint16  editionId             the edition of the player's current run
///           Edition edition               that edition (rulesVersion, modeConfigHash, brainsSetId, rescuePolicy, open, mode)
///           bool    setOpen               the edition's brains set is open for new runs (false for the house game)
///           uint256[3] chipIds, uint256[3] thinkGasFloor   per guard of the run's set: TapeOut chip id and the gas that
///                                         gasleft() must show when think(player, g) reaches the chip (the caller's gas
///                                         LIMIT must exceed it by about 64/63 through the proxy; see OutguardBrains)
///           bool    gameOpen, bool drained   Kernel open flag and drained() (upgrade window)
///         Also: editions(uint16 first, uint16 count) returns the editions list for the "start a run" screen.
contract OutguardLens {
    OutguardKernel public immutable kernel;
    OutguardBribes public immutable bribes;

    struct PlayerView {
        IRescueRun.Run run;
        IOutguardEngine.Snapshot snap;
        uint8 legalMoves;
        address sessionKey;
        uint40 keyExpiry;
        uint32 keyRunId;
        bytes32 commitHash;
        uint8 readyMask;
        IOutguardEngine.Forecasts forecasts;
        uint40 pendingUntil;
        uint256 rescuePrice;
        uint32 rescueRunId;
        uint16 editionId;
        OutguardKernel.Edition edition;
        bool setOpen;
        uint256[3] chipIds;
        uint256[3] thinkGasFloor;
        bool gameOpen;
        bool drained;
    }

    error ZeroAddress();

    /// @param kernel_  the Kernel PROXY.
    /// @param bribes_  the Bribes PROXY (address(0) = no money module: rescuePrice reads 0).
    constructor(address kernel_, address bribes_) {
        // "the Lens needs a Kernel" -> reads kernel_ -> REVERT ZeroAddress -> 0x0 => ZeroAddress ; 0xAB => ok
        if (kernel_ == address(0)) revert ZeroAddress();
        kernel = OutguardKernel(kernel_);
        bribes = OutguardBribes(bribes_);
    }

    function playerView(address player) public view returns (PlayerView memory v) {
        OutguardKernel k = kernel;
        v.run = k.getRun(player);
        address eng = k.engine();
        v.snap = IOutguardEngine(eng).snapshot(player);
        v.legalMoves = k.legalMoves(player);
        (v.sessionKey, v.keyExpiry, v.keyRunId) = k.sessionKey(player);
        (v.commitHash,) = k.getCommit(player);
        v.pendingUntil = k.pendingUntil(player);
        v.editionId = k.runEdition(player);
        v.edition = k.getEdition(v.editionId);
        v.gameOpen = k.isOpen();
        v.drained = k.drained();
        v.rescueRunId = v.run.runId;
        if (address(bribes) != address(0)) v.rescuePrice = bribes.price(player);
        address b = k.brains();
        // "forecasts and set info exist only once Brains is wired and the run's edition plays a set"
        // -> reads kernel.brains(), edition.brainsSetId -> branch (skip) -> brains 0x0 or set 0 => zeros ; set 2 => filled
        if (b != address(0)) {
            (v.readyMask, v.forecasts) = OutguardBrains(b).forecasts(player);
            uint16 sid = v.edition.brainsSetId;
            if (sid != 0) {
                (bool open_, OutguardBrains.GuardCfg[3] memory g) = OutguardBrains(b).getSet(sid);
                v.setOpen = open_;
                for (uint8 i; i < 3; i++) {
                    v.chipIds[i] = g[i].chipId;
                    v.thinkGasFloor[i] = OutguardBrains(b).gasFloor(sid, i);
                }
            }
        }
    }

    /// @notice `count` editions starting at id `first` (cut at the end of the list): the data for a "start a run" screen.
    function editions(uint16 first, uint16 count) external view returns (OutguardKernel.Edition[] memory out) {
        uint256 n = kernel.editionCount();
        // "start past the end gives an empty list; otherwise cut to what exists" -> reads first, count, editionCount
        // -> branch -> first 5 of 3 => [] ; first 1, count 9 of 3 => 2 entries ; first 0, count 2 of 3 => 2 entries
        uint256 len = first >= n ? 0 : (uint256(count) > n - first ? n - first : count);
        out = new OutguardKernel.Edition[](len);
        for (uint256 i; i < len; i++) {
            out[i] = kernel.getEdition(uint16(first + i));
        }
    }
}

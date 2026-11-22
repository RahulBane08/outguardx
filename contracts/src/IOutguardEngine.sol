// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OutguardRules as R} from "./OutguardRules.sol";

// id of the Snapshot layout; any change to the struct MUST use a new id
bytes32 constant SNAPSHOT_SCHEMA = keccak256("outguardx.snapshot.v1");

/// What the Kernel needs from the Engine (and what a test double must offer). All writers are onlyKernel.
interface IOutguardEngine {
    /// What one resolved turn reports back to the Kernel (the Kernel mirrors status/turn, it holds no world state).
    struct Outcome {
        uint8 status;
        uint8 turn;
        uint8 room;
        uint8 catches;
        uint8 alert;
    }

    /// Per-guard chip forecasts (top, second, conf per guard G1..G3). Only read when the run's mode is 1 (chips).
    struct Forecasts {
        uint8[3] top;
        uint8[3] second;
        uint8[3] conf;
    }

    /// Versioned read model. `schemaId` = SNAPSHOT_SCHEMA (an encoder checks it before reading the rest). `runId` =
    /// the Kernel's run id, `editionId` = the run's edition, `revision` = a per-player counter bumped on EVERY world
    /// write (begin, step, resume, end), so anything computed from an older snapshot (a forecast) is detectably stale
    /// even inside the same turn (a rescue rewrites room/pos2 without changing the turn). runId 0 = never begun.
    /// `nb` = [G1, G2, G3] shared notebooks. `last6`: the last 6 moves, 2 bits each, OLDEST in the LOW bits, only the
    /// first `last6Len` entries used. `mode` 0 = house M0 (no chips), 1 = chips.
    struct Snapshot {
        bytes32 schemaId;
        uint32 runId;
        uint16 editionId;
        uint32 revision;
        R.State s;
        uint256[3] nb;
        uint16 last6;
        uint8 last6Len;
        uint8 mode;
    }

    /// `playMode`: 0 Easy, 1 Medium, 2 Hard (Rules v4). The Kernel passes the run's play mode.
    function begin(address player, uint32 runId, uint16 editionId, uint8 mode, uint8 playMode) external;
    function step(address player, uint8 move, uint256 seed, Forecasts calldata f) external returns (Outcome memory);
    function resume(address player) external;
    function end(address player) external;
    function snapshot(address player) external view returns (Snapshot memory);
    /// the player's shared notebooks [G1, G2, G3] of play mode `playMode` as the rules see them now (lazily faded); reverts BadPlayMode > 2
    function notebooksOf(address player, uint8 playMode) external view returns (uint256[3] memory);
    function legalMoves(address player) external view returns (uint8 mask);
}

interface IKernelDrain {
    /// true once the game is closed and every commit / rescue window that was open at closing has run out
    function drained() external view returns (bool);
}

/// What the Engine and the Brains read from the Kernel proxy.
interface IKernelRefs is IKernelDrain {
    /// the Brains proxy (address(0) until wired)
    function brains() external view returns (address);
    /// true if `caller` is the player or holds the player's live session key of the CURRENT run (never reverts)
    function isAuthorized(address player, address caller) external view returns (bool);
    /// the brains set the edition plays (0 = house M0); reverts NoEdition for an unknown id
    function editionSet(uint16 id) external view returns (uint16);
}

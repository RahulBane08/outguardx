// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

// Run status of a run that is paused after a catch and waits for a rescue module. The rules library never produces
// it (R.ACTIVE 0 / ESCAPED 1 / CAUGHT 2 / TIMEOUT 3); only OutguardRescuable writes it. While PENDING the base game
// refuses commit / think (it reads status == ACTIVE).
uint8 constant RESCUE_PENDING = 4;

/// @title IOutguardRescue
/// @notice What a game exposes to ANY rescue module. The game knows nothing about money or prices: a module decides
///         WHY a run is rescued (a payment, a token, a vote), the game only enforces WHEN and WHAT changes.
interface IOutguardRescue {
    /// the run was paused (status RESCUE_PENDING); `turn` is the PRE-move turn (the turn the catch happened on)
    event RescueOffered(address indexed player, uint32 runId, uint8 turn, uint8 catches);
    /// the module rescued the run: back to the Cell, ACTIVE again
    event RescueAccepted(address indexed player, uint32 runId);
    /// the run ended CAUGHT; `expired` = finalised after the window by anyone
    event RescueDeclined(address indexed player, uint32 runId, bool expired);

    /// last block (inclusive) in which acceptRescue works; 0 if there is no offer
    function pendingUntil(address player) external view returns (uint40);

    /// only the rescue module; PENDING and block.number <= pendingUntil
    function acceptRescue(address player) external;

    // declineRescue is the GAME's own call (the player, the run's live key, or anyone after the window), not a module's, so it is not
    // part of this interface. S34: OutguardKernel.declineRescue(player, expectedRunId, expectedUntil) is bound to one offer.
}

/// The two reads a module needs besides IOutguardRescue: the run (same layout as OutguardX.Run) and the session key.
interface IRescueRun {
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
        uint16 brainsSet;
    }

    function getRun(address player) external view returns (Run memory);

    function sessionKey(address player) external view returns (address key, uint40 expiry, uint32 runId);
}

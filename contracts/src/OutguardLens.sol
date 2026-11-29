// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OutguardRules as R} from "./OutguardRules.sol";
import {IOutguardEngine} from "./IOutguardEngine.sol";
import {IRescueRun, RESCUE_PENDING} from "./IOutguardRescue.sol";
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
///         briefing(address player) returns (Briefing b): what the PLAYER may see before the next move in play mode Easy / Medium / Hard
///           (S6e, PRISON-GAME 16.10). Positions, room, legal-move mask, alert, lockdown, gate opening, playMode, `shown` (the Medium guard
///           whose arrow is shown, 3 = none) and per guard the arrow: planned room, exact odds num / den (den = 2^32), random share q, number
///           of options n. Easy shows every guard (G1, G2, G3 and, in lockdown, G1b); Medium only the shown guard (G1b with G1 in lockdown);
///           Hard nothing. Every field of a hidden guard (top, second, conf, T, confident, arrow) is exactly 0. A chips run needs all three
///           forecasts cached (readyMask 7) or the call reverts NotReady(readyMask); a run that is not ACTIVE reverts NoLiveRun.
///           The briefing never reads a seed: it is a function of the stored state (and, in Medium, of the previous turn's seed), so it is the
///           same whatever the next blockhash will be.
///         Also: editions(uint16 first, uint16 count) returns the editions list for the "start a run" screen.
/// the two Engine views the briefing needs (the play mode of the run and the Medium shown guard, both from stored state)
interface IEngineModes {
    function playMode(address player) external view returns (uint8);
    function shownGuard(address player) external view returns (uint8);
}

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

    /// one arrow of the briefing: the guard's PLANNED room and the exact chance it ends there. odds = num / den, den = 2^32 (num =
    /// (65536 - q) * 65536 + q * k, k = number of pick values v in [0, 65536) with options[v % n] == room). All zero when absent or hidden.
    struct Arrow {
        bool present;
        uint8 room;
        uint8 n;
        uint16 q;
        uint64 num;
        uint64 den;
    }

    /// what the player sees: guard arrays are indexed G1, G2, G3; arrows has a 4th slot for the lockdown ambusher G1b
    struct Briefing {
        uint8[3] pos;
        uint8 room;
        uint8 mask;
        uint8 alert;
        bool lockdown;
        uint8 opening;
        uint8 playMode;
        uint8 shown;
        uint8[3] top;
        uint8[3] second;
        uint8[3] conf;
        uint8[3] T;
        bool[3] confident;
        Arrow[4] arrows;
    }

    error ZeroAddress();
    /// no ACTIVE run (never begun, ended, or paused on a rescue offer)
    error NoLiveRun();
    /// a chips run whose three guards have not all thought this turn (readyMask is the bitmask that has)
    error NotReady(uint8 readyMask);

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

    /// @notice The player's career in ONE call: runs = FINISHED runs (runId, minus the current one while it is ACTIVE or PENDING; an
    ///         expired-but-unfinalised PENDING run counts as unfinished until someone finalises it), escapes, best (RAW: 255 = started
    ///         but never escaped, 0 = never started under the counters' implementation; the client maps both to "none"), and moves =
    ///         [a, r, s, h] = how often move ids 0..3 were revealed. SCOPE: the counters (escapes, best, moves) start when they were
    ///         installed on the Kernel proxy; `runs` counts every run the player ever started, so runs > escapes is normal.
    function careerView(address p)
        external
        view
        returns (uint32 runs, uint32 escapes, uint8 best, uint32[4] memory moves)
    {
        OutguardKernel k = kernel;
        IRescueRun.Run memory run = k.getRun(p);
        OutguardKernel.Career memory c = k.career(p);
        // "the run being played (or paused on a rescue offer) is not finished" -> reads run.started, run.status
        // -> branch (no revert) -> runId 3, started, ACTIVE or PENDING => 2 ; runId 3, CAUGHT => 3 ; never started (runId 0) => 0
        runs = run.runId;
        if (run.started && (run.status == R.ACTIVE || run.status == RESCUE_PENDING)) runs -= 1;
        escapes = c.escapes;
        best = c.best;
        moves = [c.a, c.r, c.s, c.h];
    }

    /// @notice The player's WINNING STREAKS per play mode, index 0 Easy, 1 Medium, 2 Hard (255 = 255 or more). `cur` is what the
    ///         rules would count NOW: the Kernel resets a lost run's streak lazily at the next start, so this view applies the same
    ///         reset: if the latest run (mode `lastMode`) ended CAUGHT or TIMEOUT, or sits PENDING past its rescue window, cur[lastMode]
    ///         reads 0. A PENDING run inside its window keeps its streak (a paid rescue continues the run). best is never reset.
    ///         lastMode = the mode of the latest run (0 also when no run was started under the streak code).
    function streakView(address p) external view returns (uint8[3] memory cur, uint8[3] memory best, uint8 lastMode) {
        OutguardKernel k = kernel;
        OutguardKernel.Career memory c = k.career(p);
        IRescueRun.Run memory run = k.getRun(p);
        cur = [c.curE, c.curM, c.curH];
        best = [c.bestE, c.bestM, c.bestH];
        // the Kernel stores 1 + mode (0 = no run under S34: nothing to mask)
        if (c.lastMode == 0) return (cur, best, 0);
        lastMode = c.lastMode - 1;
        // "the latest run is lost (or its rescue window ran out) => its mode's streak is already over"
        // -> reads run.started, run.status, block.number, pendingUntil -> branch (no revert)
        // -> CAUGHT / TIMEOUT => cur[lastMode] 0 ; PENDING, until 500, block 501 => 0 ; block 500 => kept ; ESCAPED / ACTIVE => kept
        if (
            run.started
                && (run.status == R.CAUGHT || run.status == R.TIMEOUT
                    || (run.status == RESCUE_PENDING && block.number > k.pendingUntil(p)))
        ) cur[lastMode] = 0;
    }

    /// @notice The top 10 of play mode `mode` (0 Easy, 1 Medium, 2 Hard) by best winning streak, rank 1 first; empty ranks are
    ///         (address(0), 0). Equal scores keep the order in which they were reached.
    function leaderboard(uint8 mode) external view returns (address[10] memory players, uint8[10] memory scores) {
        uint256[10] memory b = kernel.board(mode);
        for (uint256 i; i < 10; i++) {
            players[i] = address(uint160(b[i] >> 8));
            scores[i] = uint8(b[i]);
        }
    }

    /// @notice The player's briefing for the NEXT turn (see the contract header). Pure function of stored state.
    function briefing(address player) external view returns (Briefing memory b) {
        OutguardKernel k = kernel;
        address eng = k.engine();
        IOutguardEngine.Snapshot memory sn = IOutguardEngine(eng).snapshot(player);
        // "a briefing exists only for an ACTIVE run" -> reads sn.runId, sn.s.status -> REVERT NoLiveRun
        // -> never begun (runId 0), CAUGHT / ESCAPED / TIMEOUT or paused on a rescue offer => NoLiveRun ; ACTIVE => go on
        if (sn.runId == 0 || sn.s.status != R.ACTIVE) revert NoLiveRun();
        uint8 ovMask;
        IOutguardEngine.Forecasts memory f;
        // "a chips run needs the forecasts of ALL THREE guards (pass-1 planning reads every guard)" -> reads sn.mode, readyMask
        // -> REVERT NotReady(readyMask) -> chips run, 0 or 2 guards thought => NotReady ; 7 => chips forecasts ; house run => M0 views
        if (sn.mode == 1) {
            uint8 ready;
            (ready, f) = OutguardBrains(k.brains()).forecasts(player);
            if (ready != 7) revert NotReady(ready);
            ovMask = 7;
        }
        b.playMode = IEngineModes(eng).playMode(player);
        b.shown = IEngineModes(eng).shownGuard(player);
        R.W memory w = R.pass1(sn.s, sn.nb, ovMask, f.top, f.second, f.conf);
        b.pos = [sn.s.pos1, sn.s.pos2, sn.s.pos3];
        b.room = sn.s.room;
        b.mask = w.mask;
        b.alert = sn.s.alert;
        b.lockdown = sn.s.alert == 3;
        b.opening = sn.s.opening;
        for (uint8 g; g < 4; g++) {
            // "Easy shows every guard, Medium only the shown one (and G1b with G1), Hard none" -> reads playMode, shown, g
            // -> branch -> Easy => all ; Medium shown G2 => g 1 only ; Medium none / Hard => nothing (all fields stay 0)
            bool vis = b.playMode == 0 || (b.playMode == 1 && b.shown == (g == 3 ? 0 : g));
            if (!vis) continue;
            if (g < 3) {
                b.top[g] = w.top[g];
                b.second[g] = w.second[g];
                b.conf[g] = w.conf[g];
                b.T[g] = w.T[g];
                b.confident[g] = w.speaks[g];
            }
            if (w.present[g]) {
                Arrow memory a = b.arrows[g];
                a.present = true;
                a.room = w.planned[g];
                a.q = w.q[g];
                (a.num, a.den, a.n) = arrowOdds(w.q[g], w.optMask[g], w.planned[g]);
            }
        }
    }

    /// @notice Exact odds that a guard with random share q/65536 and option set `optMask` (bit r = room r, ascending order) ends in `planned`:
    ///         num / den, den = 2^32, num = (65536 - q) * 65536 + q * k, k = #{v in [0, 65536) : options[v % n] == planned}
    ///         = ceil((65536 - i) / n) when planned is option number i (0-based, ascending), else 0. Also returns n = number of options.
    ///         Example: q 29491, 4 options, planned the first => 66.25%.
    function arrowOdds(uint16 q, uint16 optMask, uint8 planned) public pure returns (uint64 num, uint64 den, uint8 n) {
        uint256 nn = _popcount16(optMask);
        n = uint8(nn);
        uint256 k;
        // "the planned room counts only when it is one of the guard's options" -> reads planned, optMask bit planned
        // -> branch -> planned 3 in options {1,3,5,6} => i = 1, k = ceil(65535/4) = 16384 ; planned 4 (not an option) => k 0
        if (planned < 16 && (optMask >> planned) & 1 == 1) {
            uint256 i = _popcount16(uint16(optMask & ((uint256(1) << planned) - 1)));
            k = (65536 - i + nn - 1) / nn;
        }
        den = uint64(1) << 32;
        num = uint64((65536 - uint256(q)) * 65536 + uint256(q) * k);
    }

    function _popcount16(uint16 x) private pure returns (uint256 c) {
        uint256 m = x;
        while (m != 0) {
            m &= m - 1;
            c++;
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

// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {OutguardRules as R} from "../src/OutguardRules.sol";
import {OutguardKernel} from "../src/OutguardKernel.sol";
import {IRescueRun} from "../src/IOutguardRescue.sol";
import {IOutguardEngine} from "../src/IOutguardEngine.sol";
import {KernelBase} from "./KernelBase.sol";
import {ridOf, turnOf, prevRun} from "./RunIdOf.sol";

/// Fuzz handler. Actors: the player, and four other addresses that become a live key, an expired key, an
/// old-run key or a plain stranger depending on what the fuzzer did. The handler keeps its OWN model of the
/// session key (ghostKey*), built only from calls that succeeded, so it does not trust the contract's storage.
contract OutguardXHandler is Test {
    OutguardKernel public game;
    address public constant PLAYER = address(0xBEEF);
    address[5] public actors; // 0 player, 1..3 keys, 4 stranger

    // ghost model of the stored session key
    address public gKey;
    uint40 public gExpiry;
    uint32 public gRunId;

    // violations (must stay 0)
    uint256 public unauthorizedSuccess; // commit/reveal succeeded for a sender that was neither player nor a live key
    uint256 public badForfeitPost; // after a successful forfeit: status != CAUGHT or committed still true

    // reach counters
    uint256 public nStart;
    uint256 public nStartZeroKey;
    uint256 public nSetKey;
    uint256 public nCommitOk;
    uint256 public nRevealOk;
    uint256 public nKeyCommitOk;
    uint256 public nKeyRevealOk;
    uint256 public nForfeitOk;
    uint256 public nKeyExpired;
    uint256 public nKeyWrongRun;
    uint256 public nNotAuthorized;
    uint256 public nBadReveal;

    // forfeit bookkeeping per (runId, turn)
    mapping(uint256 => uint256) public commitsAt;
    mapping(uint256 => uint256) public forfeitsAt;
    mapping(uint256 => bool) internal seen;
    uint256[] public touched;
    uint256 public totalCommits;
    uint256 public totalForfeits;

    // the last salt/move the handler committed, so a reveal can be honest
    uint8 internal pMove;
    bytes32 internal pSalt;

    constructor(OutguardKernel g) {
        game = g;
        actors = [PLAYER, address(0x11), address(0x12), address(0x13), address(0x14)];
    }

    // ------------------------------------------------------------------ helpers

    function _id(uint32 runId, uint8 turn) internal pure returns (uint256) {
        return (uint256(runId) << 8) | turn;
    }

    function _authorizedByModel(address sender, uint32 runId) internal view returns (bool) {
        if (sender == PLAYER) return true;
        return sender == gKey && gKey != address(0) && gRunId == runId && block.number <= gExpiry;
    }

    function _tally(bytes4 sel) internal {
        if (sel == OutguardKernel.KeyExpired.selector) nKeyExpired++;
        else if (sel == OutguardKernel.KeyWrongRun.selector) nKeyWrongRun++;
        else if (sel == OutguardKernel.NotAuthorized.selector) nNotAuthorized++;
        else if (sel == OutguardKernel.BadReveal.selector) nBadReveal++;
    }

    function _sel(bytes memory err) internal pure returns (bytes4 s) {
        if (err.length >= 4) {
            assembly {
                s := mload(add(err, 32))
            }
        }
    }

    function _legalMove(uint256 x) internal view returns (uint8) {
        uint8 mask = game.legalMoves(PLAYER);
        if (mask == 0 || x % 5 == 0) return uint8(x % 4); // sometimes illegal on purpose (only forfeit can end it)
        uint8 n;
        for (uint8 m; m < 4; m++) {
            if ((mask >> m) & 1 == 1) n++;
        }
        uint8 pick = uint8((x / 5) % n);
        for (uint8 m; m < 4; m++) {
            if ((mask >> m) & 1 == 1) {
                if (pick == 0) return m;
                pick--;
            }
        }
        return 0;
    }

    // ------------------------------------------------------------------ actions

    /// player starts a run; key choice 0 = no key, 1..3 = actors[1..3]; expiry = now + offset (offset 0 .. 300)
    function startRun(uint8 keyIdx, uint16 offset) external {
        address key = keyIdx % 4 == 0 ? address(0) : actors[keyIdx % 4];
        uint40 exp = uint40(block.number + (offset % 301));
        vm.prank(PLAYER);
        try game.startRun(key, exp, 0, prevRun(address(game))) {
            nStart++;
            if (key == address(0)) {
                nStartZeroKey++; // ghost key untouched
            } else {
                gKey = key;
                gExpiry = exp;
                gRunId = game.getRun(PLAYER).runId;
            }
        } catch {}
    }

    function setSessionKey(uint8 keyIdx, uint16 offset) external {
        address key = keyIdx % 4 == 0 ? address(0) : actors[keyIdx % 4];
        uint40 exp = uint40(block.number + (offset % 301));
        vm.prank(PLAYER);
        try game.setSessionKey(key, exp, prevRun(address(game))) {
            nSetKey++;
            gKey = key;
            gExpiry = exp;
            gRunId = game.getRun(PLAYER).runId;
        } catch {}
    }

    function commit(uint8 actorIdx, uint256 moveSeed, uint256 saltSeed, bool honest) external {
        address sender = actors[actorIdx % 5];
        IRescueRun.Run memory r = game.getRun(PLAYER);
        uint8 mv = _legalMove(moveSeed);
        bytes32 salt = keccak256(abi.encode("salt", saltSeed));
        bytes32 h = honest
            ? keccak256(abi.encode(PLAYER, r.runId, r.turn, mv, salt, block.chainid, address(game), uint16(0)))
            : keccak256(abi.encode("garbage", saltSeed));
        bool authorized = _authorizedByModel(sender, r.runId);
        vm.prank(sender);
        try game.commit(PLAYER, h, ridOf(address(game), PLAYER), turnOf(address(game), PLAYER)) {
            if (!authorized) unauthorizedSuccess++;
            nCommitOk++;
            if (sender != PLAYER) nKeyCommitOk++;
            totalCommits++;
            uint256 id = _id(r.runId, r.turn);
            commitsAt[id]++;
            if (!seen[id]) {
                seen[id] = true;
                touched.push(id);
            }
            pMove = mv;
            pSalt = salt;
        } catch (bytes memory err) {
            _tally(_sel(err));
        }
    }

    function reveal(uint8 actorIdx, uint8 extra, bool honest) external {
        address sender = actors[actorIdx % 5];
        IRescueRun.Run memory r = game.getRun(PLAYER);
        if (r.committed) {
            uint256 target = uint256(r.commitBlock) + 2 + (extra % 4);
            if (block.number < target) vm.roll(target);
            vm.setBlockhash(uint256(r.commitBlock) + 1, keccak256(abi.encode("bh", r.commitBlock, extra)));
        }
        bool authorized = _authorizedByModel(sender, r.runId);
        uint8 mv = honest ? pMove : pMove ^ 1;
        vm.prank(sender);
        try game.reveal(PLAYER, mv, pSalt) {
            if (!authorized) unauthorizedSuccess++;
            nRevealOk++;
            if (sender != PLAYER) nKeyRevealOk++;
        } catch (bytes memory err) {
            _tally(_sel(err));
        }
    }

    function forfeit(uint8 actorIdx) external {
        address sender = actors[actorIdx % 5];
        IRescueRun.Run memory r = game.getRun(PLAYER);
        vm.prank(sender);
        try game.forfeit(PLAYER, ridOf(address(game), PLAYER)) {
            nForfeitOk++;
            totalForfeits++;
            forfeitsAt[_id(r.runId, r.turn)]++;
            IRescueRun.Run memory a = game.getRun(PLAYER);
            if (a.status != R.CAUGHT || a.committed) badForfeitPost++;
        } catch {}
    }

    function roll(uint16 n) external {
        vm.roll(block.number + (n % 260));
    }

    function touchedLength() external view returns (uint256) {
        return touched.length;
    }
}

contract OutguardXInvariantTest is KernelBase {
    OutguardXHandler internal h;

    function setUp() public {
        vm.roll(1000);
        _deployStack(address(this));
        h = new OutguardXHandler(game);
        targetContract(address(h));
        bytes4[] memory sels = new bytes4[](6);
        sels[0] = OutguardXHandler.startRun.selector;
        sels[1] = OutguardXHandler.setSessionKey.selector;
        sels[2] = OutguardXHandler.commit.selector;
        sels[3] = OutguardXHandler.reveal.selector;
        sels[4] = OutguardXHandler.forfeit.selector;
        sels[5] = OutguardXHandler.roll.selector;
        targetSelector(FuzzSelector({addr: address(h), selectors: sels}));
    }

    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 80
    /// forge-config: default.invariant.fail-on-revert = false
    function invariant_onlyPlayerOrLiveKeyMoves() public view {
        assertEq(h.unauthorizedSuccess(), 0, "commit/reveal succeeded for a sender that was not player or live key");
    }

    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 80
    /// forge-config: default.invariant.fail-on-revert = false
    function invariant_forfeitAtMostOncePerCommit() public view {
        assertLe(h.totalForfeits(), h.totalCommits(), "more forfeits than commits");
        assertEq(h.badForfeitPost(), 0, "after forfeit: status must be CAUGHT and committed false");
        uint256 n = h.touchedLength();
        for (uint256 i; i < n; i++) {
            uint256 id = h.touched(i);
            assertLe(h.forfeitsAt(id), 1, "a (runId,turn) commit was forfeited twice");
            assertLe(h.forfeitsAt(id), h.commitsAt(id), "forfeit without a commit at (runId,turn)");
        }
    }

    /// the Kernel's mirrored status/turn never drift from the Engine's world: equal, except PENDING (4) which the
    /// Engine holds as CAUGHT (2). (The handler never sets a rescue module, so PENDING is not reached here; the
    /// mirror rule is still the contract's promise and is exercised in OutguardKernelRescue.t.sol.)
    /// forge-config: default.invariant.runs = 256
    /// forge-config: default.invariant.depth = 80
    /// forge-config: default.invariant.fail-on-revert = false
    function invariant_kernelMirrorsEngine() public view {
        IRescueRun.Run memory r = game.getRun(h.PLAYER());
        IOutguardEngine.Snapshot memory sn = engine.snapshot(h.PLAYER());
        assertEq(r.turn, sn.s.turn, "turn mirror");
        assertEq(r.status, sn.s.status, "status mirror");
    }

    /// Scripted short run: every handler path is reached at least once (so the fuzz handler is not vacuous).
    function test_handler_reachesEveryPath() public {
        // run 1, key 0x11 live for 300 blocks
        h.startRun(1, 300);
        h.commit(1, 0, 1, true); // key commit ok
        h.reveal(1, 0, true); // key reveal ok (rolls to commitBlock+2)
        h.commit(4, 0, 2, true); // stranger -> NotAuthorized
        h.commit(0, 0, 3, true); // player commit ok
        h.reveal(0, 0, false); // wrong move -> BadReveal
        h.roll(250);
        h.forfeit(4); // stranger forfeits after the window
        h.forfeit(4); // second forfeit reverts
        // run 2 without key: old key is KeyWrongRun
        h.startRun(0, 0);
        h.commit(1, 0, 4, true); // KeyWrongRun
        // new run with a key that expires: KeyExpired
        h.commit(0, 0, 5, true); // player commits so the run is not active-free
        h.forfeit(0); // too early, reverts
        h.roll(250);
        h.forfeit(0);
        h.startRun(2, 2); // run 3, key 0x12 expires in 2 blocks
        h.roll(5);
        h.commit(2, 0, 6, true); // KeyExpired
        h.setSessionKey(3, 300); // key 0x13 bound to run 3
        h.commit(3, 0, 7, true);

        assertGt(h.nStart(), 0, "startRun");
        assertGt(h.nStartZeroKey(), 0, "startRun(0)");
        assertGt(h.nSetKey(), 0, "setSessionKey");
        assertGt(h.nCommitOk(), 0, "commit ok");
        assertGt(h.nRevealOk(), 0, "reveal ok");
        assertGt(h.nKeyCommitOk(), 0, "key commit ok");
        assertGt(h.nKeyRevealOk(), 0, "key reveal ok");
        assertGt(h.nForfeitOk(), 0, "forfeit ok");
        assertGt(h.nKeyExpired(), 0, "KeyExpired");
        assertGt(h.nKeyWrongRun(), 0, "KeyWrongRun");
        assertGt(h.nNotAuthorized(), 0, "NotAuthorized");
        assertGt(h.nBadReveal(), 0, "BadReveal");
        assertEq(h.unauthorizedSuccess(), 0);
        assertEq(h.badForfeitPost(), 0);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, Vm, console2} from "forge-std/Test.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {OutguardX} from "../../src/OutguardX.sol";
import {OutguardRules as R} from "../../src/OutguardRules.sol";
import {BrainM3L as B} from "../../src/BrainM3L.sol";
import {OutguardChips} from "../../src/OutguardChips.sol";
import {GuardBrains} from "../../src/GuardBrains.sol";
import {EncoderM3L} from "../../src/EncoderM3L.sol";
import {IGuardEncoder} from "../../src/IGuard.sol";

interface IProcF {
    function tapeout(bytes calldata nl, uint32 nIn, uint32 nOut) external payable returns (uint256 id);
    function TAPEOUT_FEE() external view returns (uint256);
    function transistors() external view returns (address);
    function circuitInfo(uint256) external view returns (uint32, uint32, uint32, uint32);
    function eval(uint256, bytes calldata) external view returns (bytes memory);
}

interface ITransF {
    function BEM() external view returns (address);
    function mint(uint256, uint256) external;
}

interface IErcF {
    function approve(address, uint256) external returns (bool);
}

/// OutguardChips on an X Layer mainnet fork. STAND-IN: the real M3-L chip is taped out ONCE and the SAME chip (and the
/// same EncoderM3L) sits in all three guard slots. So the three guards answer alike on the same state; they are not
/// three differently trained chips. Gas numbers are for this stand-in, a real three-chip set would differ a little
/// (three chips cold instead of one warm after the first guard).
///
/// Gas notes. Every measured call is made after `_cool()` (a fresh-tx model: the touched accounts are cold). The
/// "min_*" numbers are the smallest gas passed to the call, they EXCLUDE the 21,000 intrinsic gas and the calldata cost.
contract OutguardChipsForkTest is Test {
    using stdJson for string;

    IProcF constant PROC = IProcF(0x0f096F9669b082Df098Db16157Aeb848BD59d504);
    address constant BEACON = 0xf70d1ed4f62CF3780157B0b421b7E2F45bD0991C;
    address constant IMPL = 0x977f217887E085D298Cb3819cDAD5A0ee35F29B2;
    uint256 constant EVAL_GAS = 10_500_000;
    uint256 constant SETTLE_RESERVE = 700_000;
    uint256 constant CACHE_SLOT = 8; // forge inspect OutguardChips storage-layout
    bytes32 constant SALT = keccak256("salt");
    string constant OUT_DIR = "test/fork/out";
    string constant OUT_FILE = "test/fork/out/chips_fork_turns.jsonl";

    uint256 chipId;
    EncoderM3L enc;
    GuardBrains brains;
    OutguardChips chips;
    address player = address(0xBEEF);
    uint256 bhNo;
    uint256 turnNo;
    bool exportDenied;
    /// only test_playRunsMeasureGasAndExport owns the jsonl; other tests that play turns must not append to it
    bool exportOn;
    /// share of turns (out of 10) that walk Attack in _pick
    uint256 bias = 6;
    /// log the reveal gas of every turn with its outcome (test_playRunsMeasureGasAndExport only)
    bool logAll;
    /// bit per OC_* outcome: the first reveal with that outcome is logged (used) and min-searched, then the bit clears
    uint256 minWant;
    /// play `forcedMove` instead of the scripted pick (the greedy hunt chooses its own move)
    bool forced;
    uint8 forcedMove;
    /// bit per OC_* outcome whose reveal was really reached, measured and min-searched (the tests assert on it)
    uint256 reached;
    /// full-run sums (test_playRunsMeasureGasAndExport): gas used, intrinsic gas and tx count of every tx of run 0
    bool fullOn;
    uint256 fullUsed;
    uint256 fullIntr;
    uint256 fullTxs;
    /// per tx kind (0 startRun, 1 commit, 2 think, 3 reveal): the largest intrinsic gas seen in the full run, and the
    /// (fixed) calldata length
    uint256[4] intrMax;
    uint256[4] intrLen;
    /// turn rows really written to the export file
    uint256 rowsWritten;
    /// measure the chip eval alone on the next think of guard 0 (set by test_playRunsMeasureGasAndExport)
    bool evalOn;
    uint256 evalUsed;
    /// largest used / min-gas seen over every measured reveal context, largest min over every measured think
    uint256 maxRevealUsed;
    uint256 maxRevealMin;
    uint256 maxThinkMin;

    uint8 constant OC_NORMAL = 0;
    uint8 constant OC_ESCAPED = 1;
    uint8 constant OC_CAUGHT = 2;
    uint8 constant OC_LOCKDOWN = 3;
    uint8 constant OC_TIMEOUT = 4;

    struct Rec {
        OutguardX.Run run;
        uint256[3] nb;
        uint256[7][3] persB;
        uint8[3] top;
        uint8[3] second;
        uint8[3] conf;
        uint8 move;
        uint256[7][3] persA;
    }

    function onERC1155Received(address, address, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC1155Received.selector;
    }

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC721Received.selector;
    }

    // ------------------------------------------------------------------ setup

    function setUp() public {
        vm.createSelectFork("xlayer");
        string memory c = vm.readFile("test/vectors/chip_M3-L_guard.json");
        vm.deal(address(this), 1 ether);
        ITransF t = ITransF(PROC.transistors());
        deal(t.BEM(), address(this), 1e9);
        IErcF(t.BEM()).approve(address(t), type(uint256).max);
        t.mint(0, c.readUint(".gates"));
        chipId = PROC.tapeout{value: PROC.TAPEOUT_FEE()}(c.readBytes(".netlist"), 186, 6);
        enc = new EncoderM3L();
        brains = new GuardBrains(
            address(PROC),
            BEACON,
            [chipId, chipId, chipId],
            [address(enc), address(enc), address(enc)],
            [EVAL_GAS, EVAL_GAS, EVAL_GAS],
            SETTLE_RESERVE
        );
        chips = new OutguardChips(address(brains)); // set 0 is open from the constructor
    }

    // ------------------------------------------------------------------ helpers

    function _cool() internal {
        vm.cool(address(chips));
        vm.cool(address(brains));
        vm.cool(address(enc));
        vm.cool(address(PROC));
        vm.cool(BEACON);
        vm.cool(IMPL);
    }

    function _slot(address p) internal pure returns (bytes32) {
        return keccak256(abi.encode(p, CACHE_SLOT));
    }

    function _raw(address p) internal view returns (uint256) {
        return uint256(vm.load(address(chips), _slot(p)));
    }

    function _start(address p) internal {
        vm.prank(p);
        chips.startRun(address(0), 0, 0);
    }

    function _hash(address p, uint8 move) internal view returns (bytes32) {
        OutguardX.Run memory r = chips.getRun(p);
        return keccak256(abi.encode(p, r.runId, r.turn, move, SALT));
    }

    function _commit(address p, uint8 move) internal {
        bytes32 h = _hash(p, move);
        vm.prank(p);
        chips.commit(p, h);
    }

    function _think(address p, uint8 g) internal {
        vm.prank(p);
        chips.think(p, g);
    }

    function _thinkAll(address p) internal {
        for (uint8 g; g < 3; g++) {
            _think(p, g);
        }
    }

    /// mine two blocks and give block commitBlock+1 a hash (a fork does not know the hash of a block it never saw)
    function _prepReveal(address p) internal {
        (, uint40 cb) = chips.getCommit(p);
        vm.roll(vm.getBlockNumber() + 2);
        vm.setBlockhash(uint256(cb) + 1, keccak256(abi.encode("bh", ++bhNo)));
    }

    function _reveal(address p, uint8 move) internal {
        _prepReveal(p);
        vm.prank(p);
        chips.reveal(p, move, SALT);
    }

    /// `bias` out of 10 turns walk Attack (towards the exit), otherwise a random legal move
    function _pick(address p, uint256 k, uint256 bias) internal view returns (uint8) {
        uint8 mask = chips.legalMoves(p);
        uint256 h = uint256(keccak256(abi.encode("mv", k)));
        // "most of the time walk towards the exit (Attack), otherwise any legal move" -> reads h % 10, mask bit 0
        // -> branch -> h%10=3, bias 6, A legal => A ; h%10=8 => the (h/10 % n)-th legal move
        if (h % 10 < bias && mask & 1 == 1) return 0;
        uint8 n;
        for (uint8 m; m < 4; m++) {
            if ((mask >> m) & 1 == 1) n++;
        }
        uint256 pick = (h / 10) % n;
        for (uint8 m; m < 4; m++) {
            // "walk the legal moves and stop at the pick-th one" -> reads mask bit m, pick -> branch
            // -> mask 0b1101, pick 1: m=0 pick->0, m=2 returns 2 ; pick 0: m=0 returns 0
            if ((mask >> m) & 1 == 1) {
                if (pick == 0) return m;
                pick--;
            }
        }
        revert("no legal move");
    }

    function _active(address p) internal view returns (bool) {
        return chips.getRun(p).status == R.ACTIVE;
    }

    function _nbHash(address p) internal view returns (bytes32) {
        (uint256 a, uint256 b, uint256 c) = chips.getNotebooks(p);
        return keccak256(abi.encode(a, b, c));
    }

    function _runHash(address p) internal view returns (bytes32) {
        return keccak256(abi.encode(chips.getRun(p)));
    }

    function _persHash(address p) internal view returns (bytes32) {
        return keccak256(abi.encode(_personal(p)));
    }

    function _personal(address p) internal view returns (uint256[7][3] memory out) {
        for (uint8 g; g < 3; g++) {
            out[g] = chips.getPersonal(p, g);
        }
    }

    function _toState(OutguardX.Run memory r) internal pure returns (R.State memory s) {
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

    function _gas(string memory name, uint256 v) internal pure {
        console2.log(string.concat("GAS ", name, " ", vm.toString(v)));
    }

    /// Cancun intrinsic gas of a tx: 21000 + 16 per nonzero calldata byte + 4 per zero byte (no EIP-7623 floor)
    function _intrinsic(bytes memory cd) internal pure returns (uint256 g) {
        g = 21_000;
        for (uint256 i; i < cd.length; i++) {
            // "a zero byte costs 4, any other byte 16" -> reads cd[i] -> branch -> 0x00 => 4 ; 0xa9 => 16
            g += cd[i] == 0 ? 4 : 16;
        }
    }

    function _kindName(uint8 kind) internal pure returns (string memory) {
        // "name the tx kind" -> reads kind -> branch (return) -> 0 startRun ; 1 commit ; 2 think ; 3 reveal
        if (kind == 0) return "startRun";
        if (kind == 1) return "commit";
        if (kind == 2) return "think";
        return "reveal";
    }

    /// adds one tx to the full-run sums (only while `fullOn`); the first tx of each kind logs its intrinsic gas
    function _acc(uint8 kind, bytes memory cd, uint256 used) internal {
        // "count only the txs of the full run being summed" -> reads fullOn -> branch (return) -> false => skip
        if (!fullOn) return;
        uint256 intr = _intrinsic(cd);
        fullUsed += used;
        fullIntr += intr;
        fullTxs++;
        intrLen[kind] = cd.length;
        // "keep the largest intrinsic gas seen for this tx kind" -> reads intr vs intrMax[kind] -> branch
        // -> intr 21,900 > max 21,700 => max = 21,900 ; intr 21,500 => keep
        if (intr > intrMax[kind]) intrMax[kind] = intr;
    }

    /// upper bound of a tx's intrinsic gas: every calldata byte nonzero (16 gas each) on top of the 21000 base
    function _intrBound(uint256 len) internal pure returns (uint256) {
        return 21_000 + 16 * len;
    }

    function _logIntrinsics() internal {
        for (uint8 k; k < 4; k++) {
            _gas(string.concat("intrinsic_max_", _kindName(k)), intrMax[k]);
            _gas(string.concat("intrinsic_bound_", _kindName(k)), _intrBound(intrLen[k]));
        }
    }

    /// records one reveal context: its used gas and its min gas, and the running maxima
    function _recReveal(string memory ctx, uint256 used, uint256 min) internal {
        _gas(string.concat("reveal_", ctx, "_used"), used);
        _gas(string.concat("reveal_", ctx, "_min"), min);
        // "keep the largest used and the largest min" -> reads used, min vs the maxima -> branch
        // -> used 4.1M > max 3.9M => max = 4.1M ; used 3.0M => keep
        if (used > maxRevealUsed) maxRevealUsed = used;
        if (min > maxRevealMin) maxRevealMin = min;
    }

    function _recThinkMin(uint256 min) internal {
        if (min > maxThinkMin) maxThinkMin = min;
    }

    /// the chip eval alone for guard 0's think now: the exact input bytes GuardBrains.predict builds
    /// (encoder.encode(state, notebooks, personal)), then one eval call in the access context predict has there.
    function _evalOnly(address p) internal returns (uint256 used) {
        (uint256 a, uint256 b, uint256 c) = chips.getNotebooks(p);
        bytes memory input = enc.encode(_toState(chips.getRun(p)), [a, b, c], chips.getPersonal(p, 0));
        assertEq(input.length, 24, "chip input is (186 + 7) / 8 = 24 bytes");
        _cool();
        // GuardBrains.predict reaches eval after _checkPins (src/GuardBrains.sol:225-251), which touches, in order:
        // PROC.codehash, BEACON.codehash, IMPL.codehash, enc.codehash, BEACON.implementation(), PROC.circuitInfo(chipId).
        // Warmed here (untimed) with the same targets and args, so eval sees the same warm accounts: PROC, BEACON, IMPL
        // (the processor's own beacon-proxy reads then hit warm code) and enc (codehash + encode, already warm).
        // chips and brains stay cold: eval never touches them.
        bytes32 w1 = address(PROC).codehash;
        bytes32 w2 = BEACON.codehash;
        bytes32 w3 = IMPL.codehash;
        bytes32 w4 = address(enc).codehash;
        (bool okB,) = BEACON.staticcall(abi.encodeWithSignature("implementation()"));
        (uint32 n0, uint32 n1, uint32 n2, uint32 n3) = PROC.circuitInfo(chipId);
        assertTrue(okB && w1 != 0 && w2 != 0 && w3 != 0 && w4 != 0 && n0 + n1 + n2 + n3 != 0, "warm-up reads worked");
        uint256 g0 = gasleft();
        PROC.eval(chipId, input);
        used = g0 - gasleft();
    }

    /// the outcome of a resolved turn, from the run before and after it
    function _outcome(OutguardX.Run memory b, OutguardX.Run memory a) internal pure returns (uint8) {
        // "the prisoner got out" -> reads a.status -> branch (return) -> status 1 (ESCAPED) => escaped
        if (a.status == R.ESCAPED) return OC_ESCAPED;
        // "a life was lost or the run was lost" -> reads a.catches vs b.catches, a.status -> branch (return)
        // -> catches 1 -> 2 => caught ; catches 2 -> 3 (status CAUGHT) => caught ; catches 1 -> 1 => go on
        if (a.catches > b.catches || a.status == R.CAUGHT) return OC_CAUGHT;
        // "the run ran out of turns" -> reads a.status -> branch (return) -> status 3 (TIMEOUT) => timeout
        if (a.status == R.TIMEOUT) return OC_TIMEOUT;
        // "the lockdown timer is running after this turn" -> reads a.lock -> branch (return)
        // -> lock 4 => lockdown ; lock 0 => normal
        if (a.lock > 0) return OC_LOCKDOWN;
        return OC_NORMAL;
    }

    function _ocName(uint8 oc) internal pure returns (string memory) {
        // "name the outcome" -> reads oc -> branch (return) -> 1 => escaped ; 2 => caught ; 3 => lockdown ;
        // 4 => timeout ; 0 => normal
        if (oc == OC_ESCAPED) return "escaped";
        if (oc == OC_CAUGHT) return "caught";
        if (oc == OC_LOCKDOWN) return "lockdown";
        if (oc == OC_TIMEOUT) return "timeout";
        return "normal";
    }

    // ------------------------------------------------------------------ play + measure + export

    /// plays one real turn: commit, think 0, think 1, think 2, reveal. With `measure` it logs the gas of each call
    /// (every call after `_cool()`) and the turn sum under `sumName`; `pre` prefixes the entry names.
    function _playTurn(address p, uint256 k, bool measure, string memory pre, string memory sumName) internal {
        Rec memory rec;
        rec.run = chips.getRun(p);
        (rec.nb[0], rec.nb[1], rec.nb[2]) = chips.getNotebooks(p);
        rec.persB = _personal(p);
        // "the greedy hunt may choose the move itself" -> reads forced -> branch -> forced=true, forcedMove=2 => S ;
        // forced=false => scripted pick
        rec.move = forced ? forcedMove : _pick(p, k, bias);
        bytes32 h = _hash(p, rec.move);
        uint256 sum;
        uint256 used;
        // "measure the chip eval alone once, for the first think measured" -> reads evalOn -> branch
        // -> evalOn=true => measure now (the commit changes no think input) ; false => skip
        uint256 evalAlone;
        if (evalOn) {
            evalOn = false;
            evalAlone = _evalOnly(p);
            evalUsed = evalAlone;
        }

        _cool();
        vm.prank(p);
        uint256 g0 = gasleft();
        chips.commit(p, h);
        used = g0 - gasleft();
        sum += used;
        _acc(1, abi.encodeCall(OutguardX.commit, (p, h)), used);
        // "log only the turns we were asked to measure" -> reads measure -> branch -> measure=true => log ; false => skip
        if (measure) _gas(string.concat(pre, "commit"), used);

        for (uint8 g; g < 3; g++) {
            _cool();
            vm.prank(p);
            g0 = gasleft();
            chips.think(p, g);
            used = g0 - gasleft();
            sum += used;
            _acc(2, abi.encodeCall(OutguardChips.think, (p, g)), used);
            // "log only the turns we were asked to measure" -> reads measure -> branch -> measure=true => log
            if (measure) _gas(string.concat(pre, "think_g", vm.toString(uint256(g))), used);
            // "split guard 0's think into chip eval and wrapper" -> reads g, evalAlone -> branch
            // -> g=0, eval measured => log both ; g=1 => skip
            if (g == 0 && evalAlone != 0) {
                assertTrue(used > evalAlone, "think g0 uses more gas than the chip eval alone");
                _gas("think_chip_eval", evalAlone);
                _gas("think_wrapper", used - evalAlone);
            }
        }
        (, rec.top, rec.second, rec.conf) = chips.getForecasts(p);

        _prepReveal(p);
        uint256 snap = vm.snapshotState(); // just before the reveal, for the outcome-keyed min search
        _cool();
        vm.prank(p);
        g0 = gasleft();
        chips.reveal(p, rec.move, SALT);
        used = g0 - gasleft();
        sum += used;
        uint8 oc = _outcome(rec.run, chips.getRun(p));
        // "log every turn's reveal gas with its outcome" -> reads logAll -> branch -> logAll=true => log
        // ; false => skip
        if (logAll) _gas(string.concat("reveal_t", vm.toString(uint256(rec.run.turn)), "_", _ocName(oc)), used);
        // "the first time an outcome in minWant shows up, log its gas and find its min gas" -> reads minWant bit oc
        // -> branch -> minWant=0b100 (caught), oc=2 => search ; oc=0 => skip
        if ((minWant >> oc) & 1 == 1) {
            // go back to just before the reveal, search, then play the same reveal again (deterministic)
            vm.revertToState(snap);
            minWant &= ~(uint256(1) << oc);
            reached |= uint256(1) << oc;
            // "log the used gas once, unless logAll already did" -> reads logAll -> branch -> logAll=false => log
            if (!logAll) {
                _gas(string.concat("reveal_t", vm.toString(uint256(rec.run.turn)), "_", _ocName(oc)), used);
            }
            _recReveal(
                _ocName(oc),
                used,
                _logMin(string.concat("reveal_", _ocName(oc)), p, abi.encodeCall(OutguardX.reveal, (p, rec.move, SALT)))
            );
            vm.prank(p);
            chips.reveal(p, rec.move, SALT);
        }
        // "log only the turns we were asked to measure" -> reads measure -> branch -> measure=true => log
        if (measure) {
            _gas(string.concat(pre, "reveal"), used);
            _gas(sumName, sum);
        }
        // after the min-search block: its revertToState rolls this contract's own storage back to the snapshot
        _acc(3, abi.encodeCall(OutguardX.reveal, (p, rec.move, SALT)), used);
        rec.persA = _personal(p);
        _export(rec);
    }

    function _jArr3(uint256[3] memory a) internal pure returns (string memory) {
        return string.concat("[", vm.toString(a[0]), ",", vm.toString(a[1]), ",", vm.toString(a[2]), "]");
    }

    function _jArr3u8(uint8[3] memory a) internal pure returns (string memory) {
        return string.concat("[", vm.toString(a[0]), ",", vm.toString(a[1]), ",", vm.toString(a[2]), "]");
    }

    function _jPers(uint256[7][3] memory a) internal pure returns (string memory s) {
        s = "[";
        for (uint256 g; g < 3; g++) {
            s = string.concat(s, g == 0 ? "[" : ",[");
            for (uint256 w; w < 7; w++) {
                s = string.concat(s, w == 0 ? "" : ",", vm.toString(a[g][w]));
            }
            s = string.concat(s, "]");
        }
        s = string.concat(s, "]");
    }

    function _jRun(OutguardX.Run memory r) internal pure returns (string memory) {
        string memory a = string.concat(
            '{"room":', vm.toString(r.room), ',"hist":', vm.toString(r.hist), ',"turn":', vm.toString(r.turn)
        );
        a = string.concat(
            a, ',"catches":', vm.toString(r.catches), ',"alert":', vm.toString(r.alert), ',"lock":', vm.toString(r.lock)
        );
        a = string.concat(a, ',"stun":', vm.toString(r.stun), ',"pos1":', vm.toString(r.pos1));
        a = string.concat(a, ',"pos2":', vm.toString(r.pos2), ',"pos3":', vm.toString(r.pos3));
        a = string.concat(a, ',"w1":', vm.toString(r.w1), ',"w3":', vm.toString(r.w3));
        a = string.concat(a, ',"status":', vm.toString(r.status), ',"opening":', vm.toString(r.opening));
        return string.concat(a, ',"last4Len":', vm.toString(r.last4Len), ',"last4":', vm.toString(r.last4), "}");
    }

    function _export(Rec memory rec) internal {
        string memory line = string.concat(
            '{"turnNo":', vm.toString(turnNo), ',"runId":', vm.toString(rec.run.runId), ',"state":', _jRun(rec.run)
        );
        line = string.concat(line, ',"nb":', _jArr3(rec.nb), ',"personalBefore":', _jPers(rec.persB));
        line = string.concat(
            line, ',"top":', _jArr3u8(rec.top), ',"second":', _jArr3u8(rec.second), ',"conf":', _jArr3u8(rec.conf)
        );
        line = string.concat(line, ',"move":', vm.toString(rec.move), ',"personalAfter":', _jPers(rec.persA), "}");
        turnNo++;
        // "once the export was refused (no fs permission) stop trying" -> reads exportDenied -> branch (return)
        // -> exportDenied=true => skip the write ; false => write the line
        // "only the export test writes the file" -> reads exportOn -> branch (return)
        // -> exportOn=false (gas test also plays turns) => skip ; true => write the line
        if (!exportOn) return;
        if (exportDenied) return;
        try vm.writeLine(OUT_FILE, line) {
            rowsWritten++;
        } catch {
            exportDenied = true;
            console2.log("EXPORT DENIED: foundry.toml fs_permissions lacks readwrite on ./test/fork/out");
        }
    }

    function test_playRunsMeasureGasAndExport() public {
        exportOn = true;
        logAll = true;
        minWant = uint256(1) << OC_CAUGHT; // min gas of the first catch turn
        // best effort: a missing dir / file / permission only disables the export, never the gas numbers
        try vm.createDir(OUT_DIR, true) {}
        catch {
            exportDenied = true;
            console2.log("EXPORT DENIED (createDir): needs readwrite fs_permissions on ./test/fork/out");
        }
        // "start from an empty export file, if one is there" -> reads exportDenied -> branch
        // -> exportDenied=false => remove the old file (ignore if absent) ; true => skip
        if (!exportDenied) {
            try vm.removeFile(OUT_FILE) {} catch {}
        }
        address p = player;
        // run 0 is summed whole: startRun, then every commit / think x3 / reveal until it resolves
        fullOn = true;
        evalOn = true;
        _cool();
        vm.prank(p);
        uint256 g0 = gasleft();
        chips.startRun(address(0), 0, 0);
        uint256 sUsed = g0 - gasleft();
        _gas("startRun", sUsed);
        _acc(0, abi.encodeWithSignature("startRun(address,uint40,uint16)", address(0), uint40(0), uint16(0)), sUsed);

        bool done0;
        bool done3;
        uint256 k;
        uint256 catchesSeen;
        uint256 turns;
        uint256 runs_;
        for (uint256 run; run < 6; run++) {
            // "after the first run begin a new one" -> reads run -> branch -> run 0 => already started ; run 1 => startRun
            if (run > 0) _start(p);
            runs_++;
            while (_active(p)) {
                uint8 t = chips.getRun(p).turn;
                // "measure turn 0 (cold) once and turn 3 (a later turn) once" -> reads t, done0, done3 -> branch
                // -> t=0, done0=false => measure ; t=3, done3=false => measure ; t=1 => no
                bool m0 = t == 0 && !done0;
                bool m3 = t == 3 && !done3;
                _playTurn(p, k++, m0 || m3, m0 ? "t0_" : "t3_", m0 ? "turn0_sum" : "turn_sum");
                // "remember which measurements were taken" -> reads m0, m3 -> branch -> m0 => done0 ; m3 => done3
                if (m0) done0 = true;
                if (m3) done3 = true;
                turns++;
            }
            // "stop summing after the first run resolved" -> reads run -> branch -> run 0 => its sums are complete
            if (run == 0) {
                fullOn = false;
                _gas("fullrun_txs", fullTxs);
                _gas("fullrun_used", fullUsed);
                _gas("fullrun_intrinsic", fullIntr);
                _gas("fullrun_total", fullUsed + fullIntr);
                _logIntrinsics();
            }
            catchesSeen += chips.getRun(p).catches;
            // "stop once a catch was seen and both measurements are taken" -> reads catchesSeen, done0, done3 -> branch
            // -> catches 2, both done => stop ; catches 0 => play another run (max 6)
            if (catchesSeen > 0 && done0 && done3) break;
        }
        // end marker so a reader can tell a complete export from a truncated one
        if (!exportDenied) {
            try vm.writeLine(OUT_FILE, string.concat('{"end":true,"rows":', vm.toString(rowsWritten), "}")) {}
            catch {
                exportDenied = true;
            }
        }
        console2.log("PLAYED runs", runs_, "turns", turns);
        console2.log("CATCHES seen (sum of final catches over the runs)", catchesSeen);
        console2.log("export file", OUT_FILE);
        assertTrue(done0, "turn 0 measured");
        assertTrue(done3, "a later turn (3) measured");
        assertTrue((reached >> OC_CAUGHT) & 1 == 1, "catch path not reached: no caught reveal was measured");
        assertGt(catchesSeen, 0, "catch path not reached: no run ended with a catch");
        assertGt(fullTxs, 0, "full run summed");
        assertTrue(evalUsed != 0, "chip eval alone was measured");
    }

    // ------------------------------------------------------------------ min gas per entrypoint

    function _probe(address caller, bytes memory cd, uint256 gas_) internal returns (bool ok) {
        uint256 id = vm.snapshotState();
        _cool();
        vm.prank(caller);
        (ok,) = address(chips).call{gas: gas_}(cd);
        vm.revertToState(id);
    }

    /// smallest gas that makes `cd` succeed (excludes the 21k intrinsic + calldata): binary search over probes
    function _logMin(string memory name, address caller, bytes memory cd) internal returns (uint256) {
        uint256 hi = 30_000_000;
        uint256 lo;
        assertTrue(_probe(caller, cd, hi), string.concat(name, ": succeeds with a generous budget"));
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            bool ok = _probe(caller, cd, mid);
            // "binary search for the smallest gas that succeeds" -> reads ok -> branch
            // -> ok at mid => answer <= mid (hi = mid) ; failed at mid => answer > mid (lo = mid)
            if (ok) hi = mid;
            else lo = mid;
        }
        assertTrue(!_probe(caller, cd, hi - 1), string.concat(name, ": one gas less fails"));
        _gas(string.concat("min_", name), hi);
        return hi;
    }

    function test_gasMinPerEntrypoint() public {
        _entrypointMeasures();
    }

    /// reveal used + min in a prepared (commit and three thinks done) state, then back to that state
    function _revealCtx(string memory ctx, address p, uint8 move) internal {
        uint256 snap = vm.snapshotState();
        _cool();
        vm.prank(p);
        uint256 g0 = gasleft();
        chips.reveal(p, move, SALT);
        uint256 used = g0 - gasleft();
        vm.revertToState(snap);
        _recReveal(
            ctx, used, _logMin(string.concat("reveal_", ctx), p, abi.encodeCall(OutguardX.reveal, (p, move, SALT)))
        );
    }

    function _entrypointMeasures() internal {
        address q = address(0xC0DE);
        _logMin(
            "startRun", q, abi.encodeWithSignature("startRun(address,uint40,uint16)", address(0), uint40(0), uint16(0))
        );
        // the cold first reveal: a fresh run, turn 0, empty personal storage
        address z = address(0xF00D);
        _start(z);
        _commit(z, 0);
        _recThinkMin(_logMin("think_t0_g0", z, abi.encodeCall(OutguardChips.think, (z, 0))));
        _think(z, 0);
        _recThinkMin(_logMin("think_t0_g1", z, abi.encodeCall(OutguardChips.think, (z, 1))));
        _think(z, 1);
        _recThinkMin(_logMin("think_t0_g2", z, abi.encodeCall(OutguardChips.think, (z, 2))));
        _think(z, 2);
        _prepReveal(z);
        _revealCtx("t0", z, 0);
        address p = player;
        _start(p);
        uint256 k = 1000;
        // reach a later turn with real play (turn 3 if the run lives that long)
        for (uint256 t; t < 3; t++) {
            // "only keep playing while the run is alive" -> reads status -> branch -> ACTIVE => play ; CAUGHT => stop
            if (_active(p)) _playTurn(p, k++, false, "", "");
        }
        // "the run must still be alive for the probes" -> reads status -> REVERT (test fails) -> CAUGHT => stop
        // -> ACTIVE => go on
        require(_active(p), "run ended early; change k");
        uint8 move = _pick(p, k, 6);
        _logMin("commit", p, abi.encodeCall(OutguardX.commit, (p, _hash(p, move))));
        _commit(p, move);
        _recThinkMin(_logMin("think_g0_first", p, abi.encodeCall(OutguardChips.think, (p, 0))));
        _think(p, 0);
        _think(p, 1);
        _recThinkMin(_logMin("think_g2_last", p, abi.encodeCall(OutguardChips.think, (p, 2))));
        _think(p, 2);
        _prepReveal(p);
        _revealCtx("t3", p, move);
    }

    // ------------------------------------------------------------------ resolution paths

    /// scripted runs (different Attack bias) until the escape and the lockdown reveal were measured, or give up
    function test_gasResolutionPaths() public {
        _huntPaths((uint256(1) << OC_ESCAPED) | (uint256(1) << OC_LOCKDOWN));
        assertTrue((reached >> OC_ESCAPED) & 1 == 1, "escape path not reached");
        assertTrue((reached >> OC_LOCKDOWN) & 1 == 1, "lockdown path not reached");
    }

    function _huntPaths(uint256 want) internal {
        minWant = want;
        address p = player;
        uint256 k = 5000;
        uint256 turns;
        uint256[8] memory biases = [uint256(10), 8, 6, 4, 9, 7, 3, 5];
        for (uint256 run; run < biases.length; run++) {
            // "stop hunting once both paths were measured" -> reads minWant -> branch (break)
            // -> minWant=0 => stop ; minWant=0b10 (escape missing) => another run
            if (minWant == 0) break;
            bias = biases[run];
            _start(p);
            while (_active(p) && minWant != 0) {
                _playTurn(p, k++, false, "", "");
                turns++;
            }
            // "a run that is still ACTIVE must be finished before startRun" -> reads status -> branch
            // -> ACTIVE (we left early because minWant=0) => loop ends anyway ; CAUGHT => next run
            if (_active(p)) break;
        }
        // "scripted play did not escape: look ahead one turn (move, seed) and avoid catches" -> reads minWant bit 1
        // -> branch -> escape still wanted => greedy run ; already measured => skip
        if ((minWant >> OC_ESCAPED) & 1 == 1) turns += _greedyRun(p);
        console2.log("PATH hunt turns", turns);
        // (the callers assert on `reached`: a path that was not reached fails the test)
    }

    /// one run played towards the turn limit: each turn try the legal moves (Hide, Run, Stun, Attack order) under 3
    /// seeds and keep the first that neither loses a life nor escapes (a lockdown or the timeout itself is fine).
    /// `_playTurn` measures the turn-24 reveal (used + min) through minWant when its outcome is TIMEOUT.
    function _huntTimeout() internal returns (uint256 turns) {
        minWant = uint256(1) << OC_TIMEOUT;
        address p = player;
        _start(p);
        forced = true;
        uint8[4] memory order = [uint8(3), 1, 2, 0];
        while (_active(p) && minWant != 0 && turns < 40) {
            uint8 mask = chips.legalMoves(p);
            uint8 bestMove = 255;
            uint256 bestSeed;
            for (uint256 i; i < 4 && bestMove == 255; i++) {
                uint8 m = order[i];
                // "only try a legal move" -> reads mask bit m -> branch (skip) -> mask 0b1011, m=2 => skip
                if ((mask >> m) & 1 == 0) continue;
                for (uint256 sd = 1; sd <= 3; sd++) {
                    uint8 oc = _lookahead(p, m, sd);
                    // "keep a move that neither loses a life nor escapes" -> reads oc -> branch
                    // -> oc=normal, lockdown or timeout => keep ; caught or escaped => try the next seed
                    if (oc != OC_CAUGHT && oc != OC_ESCAPED) {
                        bestMove = m;
                        bestSeed = sd;
                        break;
                    }
                }
            }
            // "nothing safe this turn: play Hide under seed 1" -> reads bestMove -> branch -> 255 => H, seed 1
            if (bestMove == 255) {
                bestMove = 3;
                bestSeed = 1;
            }
            forcedMove = bestMove;
            bhNo = bestSeed - 1;
            _playTurn(p, 0, false, "", "");
            turns++;
        }
        forced = false;
    }

    /// a real turn-limit reveal: the run reaches R.TURNS and the reveal's outcome (via _outcome) is TIMEOUT
    function test_gasRevealTimeout() public {
        uint256 turns = _huntTimeout();
        console2.log("TIMEOUT hunt turns", turns);
        assertTrue((reached >> OC_TIMEOUT) & 1 == 1, "timeout path not reached: no run hit the turn limit");
        assertEq(chips.getRun(player).status, R.TIMEOUT, "the run ended TIMEOUT (turn limit), not forfeit or caught");
        assertEq(chips.getRun(player).turn, R.TURNS, "the timeout reveal resolved turn 24");
    }

    /// outcome of playing `move` with seed number `seedNo` this turn, without keeping anything
    function _lookahead(address p, uint8 move, uint256 seedNo) internal returns (uint8 oc) {
        uint256 id = vm.snapshotState();
        OutguardX.Run memory b = chips.getRun(p);
        _commit(p, move);
        _thinkAll(p);
        bhNo = seedNo - 1;
        _prepReveal(p);
        vm.prank(p);
        chips.reveal(p, move, SALT);
        oc = _outcome(b, chips.getRun(p));
        vm.revertToState(id);
    }

    /// one run, each turn: try the legal moves (Attack first) under 3 seeds, keep the first that is neither a catch
    /// nor a lockdown (an escape wins at once). The seed is a vm.setBlockhash value, the guards stay deterministic.
    function _greedyRun(address p) internal returns (uint256 turns) {
        bias = 6;
        _start(p);
        forced = true;
        uint8[4] memory order = [uint8(0), 2, 1, 3];
        while (_active(p) && turns < 24 && (minWant >> OC_ESCAPED) & 1 == 1) {
            uint8 mask = chips.legalMoves(p);
            uint8 bestMove = 255;
            uint256 bestSeed;
            for (uint256 i; i < 4 && bestMove == 255; i++) {
                uint8 m = order[i];
                // "only try a legal move" -> reads mask bit m -> branch (skip) -> mask 0b1011, m=2 => skip ; m=0 => try
                if ((mask >> m) & 1 == 0) continue;
                for (uint256 sd = 1; sd <= 3; sd++) {
                    uint8 oc = _lookahead(p, m, sd);
                    // "keep a move that does not lose a life and does not start a lockdown" -> reads oc -> branch
                    // -> oc=normal or escaped => keep ; caught or lockdown => try the next seed
                    if (oc == OC_NORMAL || oc == OC_ESCAPED) {
                        bestMove = m;
                        bestSeed = sd;
                        break;
                    }
                }
            }
            // "nothing safe this turn: play Attack under seed 1" -> reads bestMove -> branch -> 255 => A, seed 1
            if (bestMove == 255) {
                bestMove = 0;
                bestSeed = 1;
            }
            forcedMove = bestMove;
            bhNo = bestSeed - 1;
            _playTurn(p, 0, false, "", "");
            turns++;
        }
        forced = false;
    }

    /// forfeit after the reveal window: the commit and three thinks are waiting, the cache is cleared by forfeit
    function test_gasForfeit() public {
        address p = player;
        address anyone = address(0xA11CE);
        _start(p);
        _commit(p, 0);
        _thinkAll(p);
        (, uint40 cb) = chips.getCommit(p);
        vm.roll(uint256(cb) + OutguardX(address(chips)).WINDOW() + 1);
        _logMin("forfeit", anyone, abi.encodeCall(OutguardX.forfeit, (p)));
        _cool();
        vm.prank(anyone);
        uint256 g0 = gasleft();
        chips.forfeit(p);
        _gas("forfeit", g0 - gasleft());
        assertEq(chips.getRun(p).status, R.CAUGHT, "forfeit ends the run CAUGHT");
    }

    /// a live session key thinks and reveals for the player
    function test_gasSessionKey() public {
        _sessionKeyReveal();
    }

    function _sessionKeyReveal() internal {
        address p = address(0xBEE2);
        address key = address(0x5E55);
        vm.prank(p);
        chips.startRun(key, uint40(block.number + 10_000), 0);
        _commit(p, 0);
        // a stranger is not the key: "only the stored key may act for the player" -> reads msg.sender vs k.key
        // -> REVERT NotAuthorized -> caller 0xBAD, key 0x5E55 => NotAuthorized
        vm.expectRevert(OutguardX.NotAuthorized.selector);
        vm.prank(address(0xBAD));
        chips.think(p, 0);

        _cool();
        vm.prank(key);
        uint256 g0 = gasleft();
        chips.think(p, 0);
        _gas("think_key", g0 - gasleft());
        vm.prank(key);
        chips.think(p, 1);
        vm.prank(key);
        chips.think(p, 2);

        _prepReveal(p);
        uint256 snap = vm.snapshotState();
        _cool();
        vm.prank(key);
        g0 = gasleft();
        chips.reveal(p, 0, SALT);
        uint256 used = g0 - gasleft();
        _gas("reveal_key", used);
        assertEq(chips.getRun(p).turn, 1, "the key's reveal resolved the turn");
        vm.revertToState(snap);
        _recReveal("session_key", used, _logMin("reveal_key", key, abi.encodeCall(OutguardX.reveal, (p, 0, SALT))));
    }

    // ------------------------------------------------------------------ wallet limits

    /// every reveal context that exists (t0 cold, t3, caught, lockdown, escaped, timeout, session key) in one test, so
    /// the maxima are over all of them; the wallet limit is the largest measured min + 20% margin
    function test_gasWalletLimits() public {
        _entrypointMeasures();
        // the entrypoint run is left mid-turn (commit pending): the hunts use fresh players
        player = address(0xBEE3);
        _huntPaths((uint256(1) << OC_CAUGHT) | (uint256(1) << OC_ESCAPED) | (uint256(1) << OC_LOCKDOWN));
        player = address(0xBEE4);
        _huntTimeout();
        _sessionKeyReveal();
        assertTrue((reached >> OC_CAUGHT) & 1 == 1, "catch path not reached");
        assertTrue((reached >> OC_ESCAPED) & 1 == 1, "escape path not reached");
        assertTrue((reached >> OC_LOCKDOWN) & 1 == 1, "lockdown path not reached");
        assertTrue((reached >> OC_TIMEOUT) & 1 == 1, "timeout path not reached");
        assertGt(maxThinkMin, 0, "think mins measured");
        _gas("reveal_max_used_of_measured", maxRevealUsed);
        _gas("reveal_max_min_of_measured", maxRevealMin);
        _gas("think_max_min_of_measured", maxThinkMin);
        _gas("walletlimit_reveal", (maxRevealMin * 120 + 99) / 100);
        _gas("walletlimit_think", (maxThinkMin * 120 + 99) / 100);
        // tx gas limit = the wallet limit (execution) + the intrinsic upper bound of that tx's abi-encoded calldata
        _gas(
            "txlimit_reveal",
            (maxRevealMin * 120 + 99) / 100 + _intrBound(abi.encodeCall(OutguardX.reveal, (player, 0, SALT)).length)
        );
        _gas(
            "txlimit_think",
            (maxThinkMin * 120 + 99) / 100 + _intrBound(abi.encodeCall(OutguardChips.think, (player, 0)).length)
        );
    }

    // ------------------------------------------------------------------ behaviour tests

    /// the cache word the layout in the contract header says it must be, built from the Thought events alone
    function _wordFromEvents(Vm.Log[] memory logs) internal pure returns (uint256 w) {
        bytes32 sig = OutguardChips.Thought.selector;
        for (uint256 i; i < logs.length; i++) {
            // "keep only the Thought events" -> reads logs[i].topics[0] vs the event selector -> branch
            // -> a Thought log => used ; any other log => skipped
            if (logs[i].topics[0] != sig) continue;
            (uint32 runId, uint8 turn, uint8 g, uint8 top, uint8 second, uint8 conf) =
                abi.decode(logs[i].data, (uint32, uint8, uint8, uint8, uint8, uint8));
            // header (runId, turn, mask 7: all three events are in `logs`) then the guard's byte at bit 48 + 8g
            w |= uint256(runId) | (uint256(turn) << 32) | (uint256(7) << 40);
            w |= uint256(top | (second << 2) | (conf << 4)) << (48 + 8 * uint256(g));
        }
    }

    function _thinkOrderWord(address p, uint8[3] memory o) internal returns (uint256 word, uint256 expected) {
        vm.recordLogs();
        for (uint256 i; i < 3; i++) {
            _think(p, o[i]);
        }
        word = _raw(p);
        expected = _wordFromEvents(vm.getRecordedLogs());
    }

    function _checkOrders(address p) internal {
        uint256 snap = vm.snapshotState();
        (uint256 wA, uint256 eA) = _thinkOrderWord(p, [uint8(0), 1, 2]);
        vm.revertToState(snap);
        (uint256 wB, uint256 eB) = _thinkOrderWord(p, [uint8(2), 0, 1]);
        vm.revertToState(snap);
        assertEq(wA, wB, "same cache word for 0,1,2 and 2,0,1");
        assertEq(wA, eA, "word 0,1,2 equals the layout built from the Thought events");
        assertEq(wB, eB, "word 2,0,1 equals the layout built from the Thought events");
        assertEq((wA >> 40) & 7, 7, "all three ready");
        assertTrue((wA >> 48) != 0, "forecast bytes are present");
    }

    function test_a_orderIndependence_beforeAndAfterCommit() public {
        address p = player;
        _start(p);
        _checkOrders(p); // before the commit
        _commit(p, 0);
        _checkOrders(p); // after the commit
    }

    function test_b_failedThinkKeepsEarlierSlots_retrySameBytes() public {
        address p = player;
        _start(p);
        _commit(p, 0);
        _think(p, 0);
        uint256 afterG0 = _raw(p);
        // refWord: what a clean think of guard 1 writes
        uint256 snap = vm.snapshotState();
        _think(p, 1);
        uint256 refWord = _raw(p);
        vm.revertToState(snap);
        assertEq(_raw(p), afterG0, "snapshot restored");

        // failure 1: too little gas -> GuardBrains.InsufficientGas (the chip is never called)
        vm.prank(p);
        (bool ok, bytes memory ret) = address(chips).call{gas: 5_000_000}(abi.encodeCall(OutguardChips.think, (p, 1)));
        assertTrue(!ok, "5M gas cannot think");
        assertEq(bytes4(ret), GuardBrains.InsufficientGas.selector, "named InsufficientGas");
        assertEq(_raw(p), afterG0, "cache unchanged after InsufficientGas");

        // failure 2: the CPU reverts -> ChipUnavailable
        vm.mockCallRevert(address(PROC), abi.encodeWithSelector(IProcF.eval.selector), hex"c0ffee");
        vm.expectRevert(GuardBrains.ChipUnavailable.selector);
        _think(p, 1);
        assertEq(_raw(p), afterG0, "cache unchanged after ChipUnavailable");
        (uint8 mask,,,) = chips.getForecasts(p);
        assertEq(mask, 1, "guard 0 slot kept");
        vm.clearMockedCalls();

        // retry the same slot: succeeds, byte-identical to the clean think
        _think(p, 1);
        assertEq(_raw(p), refWord, "retry writes the same bytes as a clean think");
        (mask,,,) = chips.getForecasts(p);
        assertEq(mask, 3, "slots 0 and 1");
    }

    function test_c_forfeitClearsTheCache() public {
        address p = player;
        _start(p);
        _commit(p, 0);
        _think(p, 0);
        _think(p, 2);
        assertTrue(_raw(p) != 0, "cache filled");
        (, uint40 cb) = chips.getCommit(p);
        vm.roll(uint256(cb) + 201);
        chips.forfeit(p);
        assertEq(_raw(p), 0, "cache cleared by forfeit");
        assertEq(chips.getRun(p).status, R.CAUGHT, "run caught");
        (uint8 mask,,,) = chips.getForecasts(p);
        assertEq(mask, 0, "nothing thought");
    }

    function test_d_pinChangeBetweenThinks_noMixedVersionCache() public {
        address p = player;
        _start(p);
        _commit(p, 0);
        // refWord cache: all three thought on the original code
        uint256 snap = vm.snapshotState();
        _thinkAll(p);
        uint256 refWord = _raw(p);
        vm.revertToState(snap);

        _think(p, 0);
        uint256 afterG0 = _raw(p);
        bytes memory good = address(enc).code;
        vm.etch(address(enc), bytes.concat(good, hex"00")); // a different code hash at the same encoder address
        vm.expectRevert(GuardBrains.PinMismatch.selector);
        _think(p, 1);
        vm.expectRevert(GuardBrains.PinMismatch.selector);
        _think(p, 2);
        assertEq(_raw(p), afterG0, "only the slot thought before the change is in the cache");
        (uint8 mask,,,) = chips.getForecasts(p);
        assertEq(mask, 1, "mask still 0b001");
        // back on the pinned code the turn completes, with the same word as the all-original run
        vm.etch(address(enc), good);
        _think(p, 1);
        _think(p, 2);
        assertEq(_raw(p), refWord, "no mixed-version cache");
    }

    function test_e_cpuDownAfterAllThree_revealStillWorks_personalUpdates() public {
        address p = player;
        _start(p);
        _commit(p, 0);
        _thinkAll(p);
        uint256[7][3] memory before_ = _personal(p);
        R.State memory st = _toState(chips.getRun(p));
        _prepReveal(p);
        // the CPU is gone: every call to it reverts
        bytes memory dead = hex"deadc0de";
        vm.mockCallRevert(address(PROC), bytes(""), dead);
        try PROC.eval(chipId, new bytes(24)) {
            fail("the mocked CPU must revert");
        } catch (bytes memory e) {
            assertEq(e, dead, "the CPU really is down");
        }
        vm.prank(p);
        chips.reveal(p, 0, SALT);
        vm.clearMockedCalls();
        assertEq(chips.getRun(p).turn, 1, "turn resolved with the CPU down");
        B.Personal memory bp;
        for (uint8 g; g < 3; g++) {
            bp.w = before_[g];
            uint256[7] memory expected = B.learn(bp, st, 0).w;
            uint256[7] memory got = chips.getPersonal(p, g);
            for (uint256 w; w < 7; w++) {
                assertEq(got[w], expected[w], "personal equals BrainM3L.learn(before, state, move)");
            }
        }
    }

    function test_f_learnFailureRollsBackWholeReveal() public {
        address p = player;
        _start(p);
        _commit(p, 0);
        _thinkAll(p);
        _prepReveal(p);
        bytes32 runH = _runHash(p);
        bytes32 nbH = _nbHash(p);
        bytes32 persH = _persHash(p);
        uint256 cacheBefore = _raw(p);
        (bytes32 ch0, uint40 cb0) = chips.getCommit(p);
        assertTrue(ch0 != bytes32(0), "a commit is pending");

        bytes memory data = abi.encodeWithSelector(bytes4(0xdeadbeef));
        vm.mockCallRevert(address(enc), abi.encodeWithSelector(IGuardEncoder.learn.selector), data);
        vm.expectRevert(data);
        vm.prank(p);
        chips.reveal(p, 0, SALT);
        assertEq(_runHash(p), runH, "run unchanged");
        assertEq(_nbHash(p), nbH, "notebooks unchanged");
        assertEq(_persHash(p), persH, "personal unchanged");
        assertEq(_raw(p), cacheBefore, "cache unchanged");
        (bytes32 ch1, uint40 cb1) = chips.getCommit(p);
        assertEq(ch1, ch0, "commit hash unchanged");
        assertEq(cb1, cb0, "commit block unchanged");

        vm.clearMockedCalls();
        vm.prank(p);
        chips.reveal(p, 0, SALT);
        assertEq(chips.getRun(p).turn, 1, "reveal succeeds once the mock is gone");
        assertEq(_raw(p), 0, "cache spent");
        assertTrue(_persHash(p) != persH, "personal updated");
    }

    // ------------------------------------------------------------------ exact think gas boundary (tx gas LIMIT needed = entry budget, not receipt gas used)

    /// one cold think(p, g) with exactly `callerGas`, undone afterwards. Returns the call result, the cache word after
    /// the call and the readyMask the contract reports after the call.
    function _probeThink(address p, uint8 g, uint256 callerGas)
        internal
        returns (bool ok, bytes memory ret, uint256 rawAfter, uint8 mask)
    {
        return _probeThink(p, g, callerGas, true);
    }

    /// `undo` false keeps the effects (a real call, same cold model)
    function _probeThink(address p, uint8 g, uint256 callerGas, bool undo)
        internal
        returns (bool ok, bytes memory ret, uint256 rawAfter, uint8 mask)
    {
        uint256 id = vm.snapshotState();
        _cool();
        vm.prank(p);
        (ok, ret) = address(chips).call{gas: callerGas}(abi.encodeCall(OutguardChips.think, (p, g)));
        rawAfter = _raw(p);
        (mask,,,) = chips.getForecasts(p);
        if (undo) vm.revertToState(id);
    }

    function _isInsufficientGas(bool ok, bytes memory ret) internal pure returns (bool) {
        return !ok && ret.length == 68 && bytes4(ret) == GuardBrains.InsufficientGas.selector;
    }

    /// "the real taped-out chip's think has ONE gas edge: one gas below it the call stops with InsufficientGas and
    /// writes nothing, at it the chip answers and the cache bit is set" -> binary search of the caller budget per guard
    /// -> B succeeds + bit g set ; B-1 reverts InsufficientGas(need, have) + cache untouched ; retry at B succeeds
    function test_thinkExactBoundary() public {
        for (uint8 g; g < 3; g++) {
            address p = address(uint160(0xB0B0 + g));
            _start(p);
            _commit(p, 0);
            uint256 rawBefore = _raw(p);
            // lo: far too little (must stop at the gas check or earlier, not succeed); hi: the wallet limit, must succeed
            uint256 lo = 1_000_000;
            uint256 hi = 14_000_000;
            (bool ok,,,) = _probeThink(p, g, lo);
            assertTrue(!ok, "lo must fail");
            (ok,,,) = _probeThink(p, g, hi);
            assertTrue(ok, "hi must succeed");
            while (hi - lo > 1) {
                uint256 mid = (lo + hi) / 2;
                (ok,,,) = _probeThink(p, g, mid);
                if (ok) hi = mid;
                else lo = mid;
            }
            uint256 b = hi;
            // at B: success and guard g's bit is set (and only that bit)
            bytes memory ret;
            uint256 rawAt;
            uint8 mask;
            (ok, ret, rawAt, mask) = _probeThink(p, g, b);
            assertTrue(ok, "B succeeds");
            assertEq(uint256(mask), uint256(1) << g, "B: readyMask has exactly bit g");
            // at B-1: the NAMED InsufficientGas, nothing written
            (ok, ret, rawAt, mask) = _probeThink(p, g, b - 1);
            assertTrue(_isInsufficientGas(ok, ret), "B-1: reverts with InsufficientGas");
            bytes memory tail = new bytes(64);
            for (uint256 k; k < 64; k++) {
                tail[k] = ret[k + 4];
            }
            (uint256 need, uint256 have) = abi.decode(tail, (uint256, uint256));
            assertEq(have, need - 1, "reported have is one below the floor");
            assertEq(uint256(mask), 0, "B-1: readyMask unchanged (0)");
            assertEq(rawAt, rawBefore, "B-1: cache word unchanged");
            console2.log("guard", uint256(g));
            console2.log("  B (min caller gas, think succeeds)", b);
            console2.log("  B-1 InsufficientGas need", need);
            console2.log("  B-1 InsufficientGas have", have);
            // retry on the real state (effects kept): B-1 fails and writes nothing, then B succeeds
            (ok,, rawAt,) = _probeThink(p, g, b - 1, false);
            assertTrue(!ok, "real B-1 call fails");
            assertEq(rawAt, rawBefore, "cache still unchanged after the failed call");
            (ok,, rawAt, mask) = _probeThink(p, g, b, false);
            assertTrue(ok, "retry at B succeeds");
            assertEq(uint256(mask), uint256(1) << g, "retry: bit g set");
            // (last on purpose: a direct call into `brains` from the test makes a later _cool() less cold, which moves the edge)
            assertEq(need, brains.gasFloor(g), "reported need is the floor");
        }
    }
}

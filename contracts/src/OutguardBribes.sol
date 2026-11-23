// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {IOutguardRescue, IRescueRun, RESCUE_PENDING} from "./IOutguardRescue.sol";
import {IKernelDrain} from "./IOutguardEngine.sol";

/// @title OutguardBribes
/// @notice The money module for a rescuable game. A player whose run is PENDING pays the bribe: the Kernel puts the run
///         back in the Cell. Price doubles per bribe in the same run (base, 2x, 4x ...). The Kernel knows nothing of
///         money; this contract only calls acceptRescue. Takings leave through withdraw() to `treasury`, so a later
///         splitter contract can take that address without changing this one.
///         UUPS + Ownable2Step, all state in one ERC-7201 struct ("outguardx.bribes.v1"); no constructor state.
///         PRICE GUARANTEE: the quote a player sees at offer is exactly what pay() accepts. basePrice can therefore only
///         change while the Kernel is drained (closed and every rescue window run out = no offer outstanding):
///         setBasePrice reverts NotDrained otherwise. Upgrading this contract needs the owner AND kernel.drained().
///         Switching the Kernel's rescue module to a new Bribes proxy stays a Kernel admin action (also drained-gated).
///         OWNERSHIP: Ownable2Step. transferOwnership(x) only nominates x; x must call acceptOwnership().
contract OutguardBribes is Initializable, UUPSUpgradeable, Ownable2StepUpgradeable {
    /// @custom:storage-location erc7201:outguardx.bribes.v1
    struct Layout {
        /// the Kernel PROXY (run reads, session key, acceptRescue, drained)
        address kernel;
        address treasury;
        uint256 basePrice;
        uint32 season;
        /// bribes paid per (player, runId)
        mapping(address => mapping(uint32 => uint8)) used;
        mapping(uint32 => uint256) seasonTotal;
        mapping(uint32 => mapping(uint16 => uint256)) setTotal;
    }

    /// keccak256(abi.encode(uint256(keccak256("outguardx.bribes.v1")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant LAYOUT_SLOT = 0x5f99ad5bd6989c4fc4cbad75ef92eaa30a03c22fccb4ba7ba6a6aeea88985e00;

    /// a run can be offered at most 21 times (catches on turns 3..23), so 21 payments at most
    uint8 public constant MAX_USED = 21;
    /// basePrice << 20 must not overflow (largest payment is basePrice << 20)
    uint256 public constant MAX_BASE = type(uint256).max >> 20;

    event Bribed(
        address indexed player,
        address indexed payer,
        uint32 runId,
        uint16 brainsSet,
        uint32 season,
        uint8 n,
        uint256 value
    );
    event TreasurySet(address indexed treasury);
    event BasePriceSet(uint256 basePrice);
    event SeasonStarted(uint32 season);
    event Withdrawn(address indexed to, uint256 amount);

    error ZeroAddress();
    error BadPrice();
    error NotPending();
    error NotAuthorized();
    error TooManyBribes();
    error WrongPrice(uint256 expected, uint256 sent);
    /// the run moved on since the quote was shown (expected = what the caller paid for, actual = the player's run now)
    error WrongRun(uint32 expected, uint32 actual);
    error WrongUsed(uint8 expected, uint8 actual);
    error WithdrawFailed();
    error NotDrained();

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers(); // the implementation itself can never be initialised
    }

    /// @param owner_     owner: settings admin and (once drained) upgrade authority.
    /// @param kernel_    the Kernel PROXY.
    /// @param treasury_  where withdraw() sends the takings.
    /// @param basePrice_ price of the first bribe of a run, in wei.
    function initialize(address owner_, address kernel_, address treasury_, uint256 basePrice_) external initializer {
        // "the kernel and the treasury must be real addresses" -> reads kernel_, treasury_ -> REVERT ZeroAddress
        // -> kernel_ 0x0 => ZeroAddress ; treasury_ 0x0 => ZeroAddress ; both set => ok
        if (kernel_ == address(0) || treasury_ == address(0)) revert ZeroAddress();
        // "the base price must be above 0 and small enough that 20 doublings cannot overflow"
        // -> reads basePrice_ -> REVERT BadPrice -> 0 => BadPrice ; MAX_BASE + 1 => BadPrice ; 1e14 => ok
        if (basePrice_ == 0 || basePrice_ > MAX_BASE) revert BadPrice();
        __Ownable_init(owner_);
        Layout storage l = _L();
        l.kernel = kernel_;
        l.treasury = treasury_;
        l.basePrice = basePrice_;
    }

    function _L() private pure returns (Layout storage l) {
        bytes32 slot = LAYOUT_SLOT;
        assembly {
            l.slot := slot
        }
    }

    // ------------------------------------------------------------------ views

    function kernel() external view returns (address) {
        return _L().kernel;
    }

    function treasury() external view returns (address) {
        return _L().treasury;
    }

    function basePrice() external view returns (uint256) {
        return _L().basePrice;
    }

    function season() external view returns (uint32) {
        return _L().season;
    }

    function used(address player, uint32 runId) external view returns (uint8) {
        return _L().used[player][runId];
    }

    function seasonTotal(uint32 s) external view returns (uint256) {
        return _L().seasonTotal[s];
    }

    function setTotal(uint32 s, uint16 brainsSet) external view returns (uint256) {
        return _L().setTotal[s][brainsSet];
    }

    // ------------------------------------------------------------------ owner

    function setTreasury(address t) external onlyOwner {
        // "the treasury must be a real address" -> reads t -> REVERT ZeroAddress -> t 0x0 => ZeroAddress ; 0xB => ok
        if (t == address(0)) revert ZeroAddress();
        _L().treasury = t;
        emit TreasurySet(t);
    }

    /// @notice Change the base price. Only while the Kernel is drained, so no quote shown at an offer can go stale.
    function setBasePrice(uint256 p) external onlyOwner {
        // "the price may only change while no offer can be outstanding (the Kernel is drained)"
        // -> reads kernel.drained() -> REVERT NotDrained -> game open, or closed inside the windows => NotDrained ;
        //    closed and past the windows => ok
        if (!IKernelDrain(_L().kernel).drained()) revert NotDrained();
        // "the base price must be above 0 and small enough that 20 doublings cannot overflow"
        // -> reads p -> REVERT BadPrice -> 0 => BadPrice ; MAX_BASE + 1 => BadPrice ; 2e14 => ok
        if (p == 0 || p > MAX_BASE) revert BadPrice();
        _L().basePrice = p;
        emit BasePriceSet(p);
    }

    /// @notice Start the next season: seasonTotal and setTotal count from zero under the new number.
    function nextSeason() external onlyOwner {
        Layout storage l = _L();
        l.season += 1;
        emit SeasonStarted(l.season);
    }

    /// @notice Send the whole balance to `treasury`.
    function withdraw() external onlyOwner {
        uint256 amount = address(this).balance;
        address to = _L().treasury;
        emit Withdrawn(to, amount);
        (bool ok,) = to.call{value: amount}("");
        // "the treasury must accept the money" -> reads ok -> REVERT WithdrawFailed
        // -> treasury is a contract without receive => WithdrawFailed ; an EOA => ok
        if (!ok) revert WithdrawFailed();
    }

    // ------------------------------------------------------------------ pay

    /// @notice The price of the player's NEXT bribe in this run (base << bribes already paid).
    function price(address player) public view returns (uint256) {
        Layout storage l = _L();
        uint32 runId = IRescueRun(l.kernel).getRun(player).runId;
        return l.basePrice << l.used[player][runId];
    }

    /// @notice Pay exactly price(player) to bring a PENDING run back to the Cell. Only the player or the run's live key.
    /// @param expectedRunId the run the quote was shown for (Lens `rescueRunId`): a transaction that arrives after the run
    ///        moved on (declined, forfeited, a new run with a new offer at the same price) cannot rescue a LATER run.
    /// @param expectedUsed how many bribes this run had paid when the quote was shown (the quote you saw is basePrice << expectedUsed): a second delayed
    ///        pay for the same offer sees the count moved and reverts instead of buying (and overpaying for) another bribe.
    function pay(address player, uint32 expectedRunId, uint8 expectedUsed) external payable {
        Layout storage l = _L();
        IRescueRun g = IRescueRun(l.kernel);
        IRescueRun.Run memory r = g.getRun(player);
        // "the offer you paid for must still be the run you saw" -> reads r.runId vs expectedRunId -> REVERT WrongRun(expected, actual)
        // -> quote shown in run 1, run is now 2 => WrongRun(1, 2) ; expected 1, run 1 => ok
        if (r.runId != expectedRunId) revert WrongRun(expectedRunId, r.runId);
        // "the price you saw must still be the price of this offer" -> reads l.used[player][r.runId] (live) vs expectedUsed -> REVERT WrongUsed
        // -> saw 1 bribe paid, live 2 => WrongUsed(1, 2) ; saw 2, live 2 => ok
        if (l.used[player][r.runId] != expectedUsed) revert WrongUsed(expectedUsed, l.used[player][r.runId]);
        // "only a paused run can be bribed" -> reads r.status -> REVERT NotPending
        // -> status ACTIVE (no offer) => NotPending ; CAUGHT (declined) => NotPending ; PENDING => ok
        if (r.status != RESCUE_PENDING) revert NotPending();
        // "no gifts: only the player, or the live session key of THIS run, may pay (a stranger must not force a run on)"
        // -> reads msg.sender, player, key.key, key.runId, key.expiry -> REVERT NotAuthorized
        // -> caller == player => ok ; stranger => NotAuthorized ; key of run 1 at run 2 => NotAuthorized ; key expiry 500, block 501 => NotAuthorized
        if (msg.sender != player) {
            (address key, uint40 expiry, uint32 keyRun) = g.sessionKey(player);
            if (msg.sender != key || keyRun != r.runId || block.number > expiry) revert NotAuthorized();
        }
        uint8 n = l.used[player][r.runId];
        // "a run cannot be bribed more than 21 times" -> reads n -> REVERT TooManyBribes
        // -> n 21 => TooManyBribes ; n 20 => ok (price base << 20)
        if (n >= MAX_USED) revert TooManyBribes();
        uint256 due = l.basePrice << n;
        // "pay exactly the price: no change is given" -> reads msg.value, due -> REVERT WrongPrice(due, sent)
        // -> due 2e14 (2nd bribe), sent 1e14 => WrongPrice ; sent 3e14 => WrongPrice ; sent 2e14 => ok
        if (msg.value != due) revert WrongPrice(due, msg.value);

        // effects first, then the one external call (to the trusted Kernel proxy)
        l.used[player][r.runId] = n + 1;
        uint32 s = l.season;
        l.seasonTotal[s] += msg.value;
        l.setTotal[s][r.brainsSet] += msg.value;
        emit Bribed(player, msg.sender, r.runId, r.brainsSet, s, n + 1, msg.value);
        IOutguardRescue(address(g)).acceptRescue(player);
    }

    // ------------------------------------------------------------------ upgrade

    function _authorizeUpgrade(address) internal view override onlyOwner {
        // "the game must be drained before the Bribes logic changes" -> reads kernel.drained() -> REVERT NotDrained
        // -> kernel open or windows still running => NotDrained ; closed and past the windows => ok
        if (!IKernelDrain(_L().kernel).drained()) revert NotDrained();
    }
}

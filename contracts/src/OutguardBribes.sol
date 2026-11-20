// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IOutguardRescue, IRescueRun, RESCUE_PENDING} from "./IOutguardRescue.sol";

/// @title OutguardBribes
/// @notice The money module for a rescuable game. A player whose run is PENDING pays the bribe: the game puts the run
///         back in the Cell. Price doubles per bribe in the same run (base, 2x, 4x ...). The game knows nothing of
///         money; this contract only calls acceptRescue. Takings leave through withdraw() to `treasury`, so a later
///         splitter contract can take that address without changing this one.
///         Price snapshot: the first SUCCESSFUL pay of a run stores the base price in force then; every later bribe of
///         that run uses the stored base, so an owner change never alters a quote after the first payment.
contract OutguardBribes {
    IOutguardRescue public immutable game;

    address public owner;
    address public treasury;
    uint256 public basePrice;
    uint32 public season;

    /// bribes paid per (player, runId)
    mapping(address => mapping(uint32 => uint8)) public used;
    /// base price stored at the first successful pay of (player, runId); 0 = not yet stored
    mapping(address => mapping(uint32 => uint256)) public runBase;
    mapping(uint32 => uint256) public seasonTotal;
    mapping(uint32 => mapping(uint16 => uint256)) public setTotal;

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
    event BasePriceSet(uint256 basePrice);
    event TreasurySet(address indexed treasury);
    event SeasonStarted(uint32 season);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event Withdrawn(address indexed to, uint256 amount);

    error NotOwner();
    error ZeroAddress();
    error BadPrice();
    error NotPending();
    error NotAuthorized();
    error TooManyBribes();
    error WrongPrice(uint256 expected, uint256 sent);
    error WithdrawFailed();

    constructor(address game_, address treasury_, uint256 basePrice_) {
        // "the game and the treasury must be real addresses" -> reads game_, treasury_ -> REVERT ZeroAddress
        // -> game_ 0x0 => ZeroAddress ; treasury_ 0x0 => ZeroAddress ; both set => ok
        if (game_ == address(0) || treasury_ == address(0)) revert ZeroAddress();
        _checkPrice(basePrice_);
        game = IOutguardRescue(game_);
        owner = msg.sender;
        treasury = treasury_;
        basePrice = basePrice_;
        emit OwnershipTransferred(address(0), msg.sender);
    }

    modifier onlyOwner() {
        // "only the owner may change settings" -> reads msg.sender, owner -> REVERT NotOwner
        // -> owner 0xA, caller 0xB => NotOwner ; caller 0xA => ok
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    // ------------------------------------------------------------------ owner

    function setBasePrice(uint256 p) external onlyOwner {
        _checkPrice(p);
        basePrice = p;
        emit BasePriceSet(p);
    }

    function setTreasury(address t) external onlyOwner {
        // "the treasury must be a real address" -> reads t -> REVERT ZeroAddress -> t 0x0 => ZeroAddress ; 0xB => ok
        if (t == address(0)) revert ZeroAddress();
        treasury = t;
        emit TreasurySet(t);
    }

    /// @notice Start the next season: seasonTotal and setTotal count from zero under the new number.
    function nextSeason() external onlyOwner {
        season += 1;
        emit SeasonStarted(season);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        // "the new owner must be a real address (no renounce)" -> reads newOwner -> REVERT ZeroAddress
        // -> newOwner 0x0 => ZeroAddress ; 0xB => ok
        if (newOwner == address(0)) revert ZeroAddress();
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }

    /// @notice Send the whole balance to `treasury`.
    function withdraw() external onlyOwner {
        uint256 amount = address(this).balance;
        address to = treasury;
        emit Withdrawn(to, amount);
        (bool ok,) = to.call{value: amount}("");
        // "the treasury must accept the money" -> reads ok -> REVERT WithdrawFailed
        // -> treasury is a contract without receive => WithdrawFailed ; an EOA => ok
        if (!ok) revert WithdrawFailed();
    }

    function _checkPrice(uint256 p) private pure {
        // "the base price must be above 0 and small enough that 20 doublings cannot overflow"
        // -> reads p -> REVERT BadPrice -> p 0 => BadPrice ; p = MAX_BASE + 1 => BadPrice ; p = 1e14 => ok
        if (p == 0 || p > MAX_BASE) revert BadPrice();
    }

    // ------------------------------------------------------------------ pay

    /// @notice The price of the player's NEXT bribe in this run (base << bribes already paid).
    function price(address player) public view returns (uint256) {
        uint32 runId = IRescueRun(address(game)).getRun(player).runId;
        return _price(player, runId);
    }

    function _price(address player, uint32 runId) private view returns (uint256) {
        uint256 base = runBase[player][runId];
        // "a run that has not paid yet quotes the current base price; after the first payment the stored one"
        // -> reads runBase -> branch -> stored 0 => basePrice ; stored 1e14 => 1e14
        if (base == 0) base = basePrice;
        return base << used[player][runId];
    }

    /// @notice Pay exactly price(player) to bring a PENDING run back to the Cell. Only the player or the run's live key.
    function pay(address player) external payable {
        IRescueRun g = IRescueRun(address(game));
        IRescueRun.Run memory r = g.getRun(player);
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
        uint8 n = used[player][r.runId];
        // "a run cannot be bribed more than 21 times" -> reads n -> REVERT TooManyBribes
        // -> n 21 => TooManyBribes ; n 20 => ok (price base << 20)
        if (n >= MAX_USED) revert TooManyBribes();
        uint256 base = runBase[player][r.runId];
        // "the first payment of a run stores the base price in force" -> reads base -> branch
        // -> stored 0, basePrice 1e14 => store 1e14 ; stored 1e14 (owner since set 5e14) => keep 1e14
        if (base == 0) base = basePrice;
        uint256 due = base << n;
        // "pay exactly the price: no change is given" -> reads msg.value, due -> REVERT WrongPrice(due, sent)
        // -> due 2e14 (2nd bribe), sent 1e14 => WrongPrice ; sent 3e14 => WrongPrice ; sent 2e14 => ok
        if (msg.value != due) revert WrongPrice(due, msg.value);

        // effects first, then the one external call (to the trusted immutable game)
        runBase[player][r.runId] = base;
        used[player][r.runId] = n + 1;
        uint32 s = season;
        seasonTotal[s] += msg.value;
        setTotal[s][r.brainsSet] += msg.value;
        emit Bribed(player, msg.sender, r.runId, r.brainsSet, s, n + 1, msg.value);
        game.acceptRescue(player);
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title  OutguardSponsor
/// @notice Pays the guards' gas for a new player's first run. The guards think on chain, and every think is a transaction the
///         player's session key pays for (a full 24-turn run is ~0.0147 OKB at 0.02 gwei, 1 Dec 2026). The owner pre-funds this
///         contract; each wallet may claim ONCE, and the contract sends `amount` to the session key that wallet names.
///
///         BUDGET: at most `cap` claims ever, each of `amount` wei. Anyone can claim with a fresh wallet, so the cap (and the
///         balance the owner chooses to deposit) is the real limit: the worst case is losing the deposited budget, nothing more.
///         The contract never touches the game: it only moves its own OKB to the key the claimer names.
///
///         ORDER (checks-effects-interactions + nonReentrant): the claim is recorded BEFORE the transfer; a key that rejects
///         the payment reverts the whole claim, so nothing is recorded and nothing is paid.
contract OutguardSponsor is Ownable2Step, ReentrancyGuard {
    /// @notice the largest amount one claim may pay (a guard against a mistyped setConfig): 0.05 OKB
    uint256 public constant MAX_AMOUNT = 0.05 ether;

    uint256 public amount;
    uint32 public cap;
    uint32 public claims;
    bool public paused;
    mapping(address player => bool) public claimed;

    event Claimed(address indexed player, address indexed key, uint256 amount);
    event Configured(uint256 amount, uint32 cap);
    event PausedSet(bool paused);
    event Deposited(address indexed from, uint256 amount);
    event Withdrawn(address indexed to, uint256 amount);

    error IsPaused();
    error BadKey();
    error AlreadyClaimed();
    error CapReached();
    error Underfunded(uint256 balance, uint256 amount);
    error SendFailed();
    error BadAmount();
    error BadRecipient();

    /// @param owner_   the treasury that funds, configures and can withdraw
    /// @param amount_  wei sent per claim (0 < amount_ <= MAX_AMOUNT)
    /// @param cap_     the most claims this contract will ever pay (raising it later is an owner decision)
    constructor(address owner_, uint256 amount_, uint32 cap_) Ownable(owner_) {
        _configure(amount_, cap_);
    }

    receive() external payable {
        emit Deposited(msg.sender, msg.value);
    }

    /// @notice can `player` claim right now? (the page asks before offering the free run)
    function claimable(address player) external view returns (bool) {
        return !paused && !claimed[player] && claims < cap && address(this).balance >= amount;
    }

    /// @notice once per wallet: send `amount` to `key`, the session key of the caller's game in this browser
    function claim(address key) external nonReentrant {
        // "the owner paused sponsoring" -> reads paused -> REVERT IsPaused
        if (paused) revert IsPaused();
        // "no key, or the caller names itself" (the key is a separate address that pays the guards' gas) -> REVERT BadKey
        if (key == address(0) || key == msg.sender) revert BadKey();
        // "this wallet already claimed" -> reads claimed[msg.sender] -> REVERT AlreadyClaimed
        if (claimed[msg.sender]) revert AlreadyClaimed();
        // "every sponsored claim is used up" -> reads claims vs cap -> REVERT CapReached
        if (claims >= cap) revert CapReached();
        uint256 a = amount;
        // "the contract holds less than one claim" -> reads balance vs amount -> REVERT Underfunded
        if (address(this).balance < a) revert Underfunded(address(this).balance, a);
        claimed[msg.sender] = true;
        claims += 1;
        (bool ok,) = key.call{value: a}("");
        // "the key refused the payment" -> the whole claim reverts: nothing recorded, nothing paid
        if (!ok) revert SendFailed();
        emit Claimed(msg.sender, key, a);
    }

    function setConfig(uint256 amount_, uint32 cap_) external onlyOwner {
        _configure(amount_, cap_);
    }

    function setPaused(bool p) external onlyOwner {
        paused = p;
        emit PausedSet(p);
    }

    /// @notice the owner takes back unclaimed budget
    function withdraw(address payable to, uint256 a) external onlyOwner nonReentrant {
        if (to == address(0)) revert BadRecipient();
        (bool ok,) = to.call{value: a}("");
        if (!ok) revert SendFailed();
        emit Withdrawn(to, a);
    }

    function _configure(uint256 amount_, uint32 cap_) private {
        // "zero, or more than MAX_AMOUNT per claim" -> REVERT BadAmount (0 => BadAmount; 0.05 ether => ok; 0.05 ether + 1 => BadAmount)
        if (amount_ == 0 || amount_ > MAX_AMOUNT) revert BadAmount();
        amount = amount_;
        cap = cap_;
        emit Configured(amount_, cap_);
    }
}

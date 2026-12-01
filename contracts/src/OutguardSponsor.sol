// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title  OutguardSponsor
/// @notice Pays the guards' gas for a new player's first run. The guards think on chain, and every think is a transaction the
///         player's session key pays for (a full 24-turn run is ~0.0147 OKB at 0.02 gwei, 1 Dec 2026). The owner pre-funds this
///         contract; each wallet may claim ONCE, and the contract sends `amount` to the session key that wallet names.
///
///         INVITE ONLY: only wallets the owner allowlisted may claim. Without it one transaction drained every slot (a contract
///         deploys N children; each child is a fresh msg.sender) - the page's "never played" check never sees a script.
///         BUDGET: at most `cap` claims ever, each of `amount` wei. An invitee can still keep the `amount` instead of playing, so
///         the worst case is cap x amount from wallets the owner chose, nothing more.
///         The contract never touches the game: it only moves its own OKB to the key the claimer names.
///
///         ORDER (checks-effects-interactions + nonReentrant): the claim is recorded BEFORE the transfer; a key that rejects
///         the payment reverts the whole claim, so nothing is recorded and nothing is paid.
contract OutguardSponsor is Ownable2Step, ReentrancyGuard {
    /// @notice the largest amount one claim may pay (a guard against a mistyped setConfig): 0.05 OKB
    uint256 public constant MAX_AMOUNT = 0.05 ether;
    /// @notice gas money invite() sends to each new wallet so it can send claim + startRun (0.001 OKB covers both up to ~0.6 gwei)
    uint256 public constant STARTER = 0.001 ether;
    /// @notice the most wallets one invite() may take
    uint256 public constant MAX_BATCH = 20;

    uint256 public amount;
    uint32 public cap;
    uint32 public claims;
    bool public paused;
    mapping(address player => bool) public claimed;
    mapping(address player => bool) public allowed;
    mapping(address player => bool) public started;

    event Claimed(address indexed player, address indexed key, uint256 amount);
    event Configured(uint256 amount, uint32 cap);
    event PausedSet(bool paused);
    event AllowedSet(address indexed player, bool allowed);
    event Started(address indexed player, uint256 amount);
    event Deposited(address indexed from, uint256 amount);
    event Withdrawn(address indexed to, uint256 amount);

    error IsPaused();
    error NotAllowed();
    error BadBatch();
    error BadValue();
    error AlreadyStarted(address player);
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
        return !paused && allowed[player] && !claimed[player] && claims < cap && address(this).balance >= amount;
    }

    /// @notice once per wallet: send `amount` to `key`, the session key of the caller's game in this browser
    function claim(address key) external nonReentrant {
        // "the owner paused sponsoring" -> reads paused -> REVERT IsPaused
        if (paused) revert IsPaused();
        // "only an invited wallet may claim" -> reads allowed[msg.sender] -> REVERT NotAllowed
        // -> invited 0xF1 => ok ; a stranger, or a child contract a script deployed => NotAllowed
        if (!allowed[msg.sender]) revert NotAllowed();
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

    /// @notice invite wallets AND send each STARTER gas money, paid from msg.value (never from the claim budget). All or nothing:
    ///         any bad entry or refused payment reverts the whole batch.
    function invite(address[] calldata players) external payable onlyOwner nonReentrant {
        uint256 n = players.length;
        // "a batch is 1 to MAX_BATCH wallets" -> reads n -> REVERT BadBatch -> 0 => BadBatch ; 21 => BadBatch ; 20 => ok
        if (n == 0 || n > MAX_BATCH) revert BadBatch();
        // "the owner sends exactly n starters" -> reads msg.value -> REVERT BadValue -> n 3: 0.003 OKB => ok ; 0.003 OKB +- 1 wei => BadValue
        if (msg.value != n * STARTER) revert BadValue();
        for (uint256 i = 0; i < n; i++) {
            address p = players[i];
            // "a real wallet, not this contract" -> reads p -> REVERT BadRecipient -> 0x0 => BadRecipient ; address(this) => BadRecipient
            if (p == address(0) || p == address(this)) revert BadRecipient();
            // "each wallet gets starter money once ever" (a duplicate in the batch, or a later batch) -> REVERT AlreadyStarted
            if (started[p]) revert AlreadyStarted(p);
            started[p] = true;
            allowed[p] = true;
            emit AllowedSet(p, true);
            (bool ok,) = p.call{value: STARTER}("");
            if (!ok) revert SendFailed();
            emit Started(p, STARTER);
        }
    }

    /// @notice invite (ok = true) or un-invite wallets; a wallet that already claimed stays claimed either way
    function setAllowed(address[] calldata players, bool ok) external onlyOwner {
        for (uint256 i = 0; i < players.length; i++) {
            allowed[players[i]] = ok;
            emit AllowedSet(players[i], ok);
        }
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

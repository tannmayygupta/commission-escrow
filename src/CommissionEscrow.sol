// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title CommissionEscrow
/// @notice Locks a collector's payment for a specific artisan the moment a commission is
///         agreed, releases it only once the artisan confirms delivery, lets a disputed
///         commission be settled only by a neutral arbiter, and refunds the collector
///         automatically once the deadline passes with no delivery confirmed.
contract CommissionEscrow is AccessControl, ReentrancyGuard {
    bytes32 public constant ARBITER_ROLE = keccak256("ARBITER_ROLE");

    enum Status {
        Active,
        Disputed,
        Released,
        Refunded
    }

    struct Commission {
        address collector;
        address artisan;
        uint256 amount;
        uint256 deadline;
        Status status;
        uint256 disputedAt;
    }

    /// @dev If an arbiter never resolves a raised dispute within this window, the collector can
    ///      reclaim the funds — closing the griefing/DoS surface of an unresponsive arbiter
    ///      permanently freezing money with no recourse.
    uint256 public constant DISPUTE_RESOLUTION_TIMEOUT = 30 days;

    uint256 public nextCommissionId;
    mapping(uint256 => Commission) public commissions;

    event CommissionCreated(
        uint256 indexed id, address indexed collector, address indexed artisan, uint256 amount, uint256 deadline
    );
    event DeliveryConfirmedAndReleased(uint256 indexed id, uint256 amount);
    event DisputeRaised(uint256 indexed id, address indexed raisedBy);
    event DisputeResolved(uint256 indexed id, bool releasedToArtisan, address recipient, uint256 amount);
    event TimeoutRefunded(uint256 indexed id, uint256 amount);
    event DisputeStalemateRefunded(uint256 indexed id, uint256 amount);

    error NotAParty();
    error NotArtisan();
    error NotActive();
    error NotDisputed();
    error NotIndependentArbiter();
    error DeadlineNotPassed();
    error DisputeTimeoutNotPassed();
    error DeadlineInPast();
    error ZeroValue();
    error InvalidArtisan();
    error TransferFailed();

    constructor(address admin, address arbiter) {
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(ARBITER_ROLE, arbiter);
    }

    /// @notice Opens a commission for `artisan` and locks `msg.value` into the contract.
    function createCommission(address artisan, uint256 deadline) external payable returns (uint256 id) {
        if (msg.value == 0) revert ZeroValue();
        if (artisan == address(0) || artisan == msg.sender) revert InvalidArtisan();
        if (deadline <= block.timestamp) revert DeadlineInPast();

        id = nextCommissionId++;
        commissions[id] = Commission({
            collector: msg.sender,
            artisan: artisan,
            amount: msg.value,
            deadline: deadline,
            status: Status.Active,
            disputedAt: 0
        });

        emit CommissionCreated(id, msg.sender, artisan, msg.value, deadline);
    }

    /// @notice Only the artisan can confirm delivery; doing so is the only way funds move to
    ///         them. State is finalized before the external transfer (checks-effects-interactions),
    ///         on top of the `nonReentrant` guard, so a malicious artisan contract can't re-enter.
    function confirmDelivery(uint256 id) external nonReentrant {
        Commission storage c = commissions[id];
        if (msg.sender != c.artisan) revert NotArtisan();
        if (c.status != Status.Active) revert NotActive();

        c.status = Status.Released;
        uint256 amount = c.amount;

        (bool ok,) = payable(c.artisan).call{value: amount}("");
        if (!ok) revert TransferFailed();

        emit DeliveryConfirmedAndReleased(id, amount);
    }

    /// @notice Either party can flag a disagreement, freezing the commission until a neutral
    ///         arbiter resolves it — collector and artisan can never resolve it themselves.
    function raiseDispute(uint256 id) external {
        Commission storage c = commissions[id];
        if (msg.sender != c.collector && msg.sender != c.artisan) revert NotAParty();
        if (c.status != Status.Active) revert NotActive();

        c.status = Status.Disputed;
        c.disputedAt = block.timestamp;
        emit DisputeRaised(id, msg.sender);
    }

    /// @notice Only an address holding ARBITER_ROLE — and, independently of the role check,
    ///         never the commission's own collector or artisan even if that address somehow
    ///         also holds ARBITER_ROLE — can settle a disputed commission, one way or the other.
    function resolveDispute(uint256 id, bool releaseToArtisan) external nonReentrant onlyRole(ARBITER_ROLE) {
        Commission storage c = commissions[id];
        if (c.status != Status.Disputed) revert NotDisputed();
        if (msg.sender == c.collector || msg.sender == c.artisan) revert NotIndependentArbiter();

        c.status = releaseToArtisan ? Status.Released : Status.Refunded;
        address recipient = releaseToArtisan ? c.artisan : c.collector;
        uint256 amount = c.amount;

        emit DisputeResolved(id, releaseToArtisan, recipient, amount);

        (bool ok,) = payable(recipient).call{value: amount}("");
        if (!ok) revert TransferFailed();
    }

    /// @notice Once the deadline has passed with delivery never confirmed (and no dispute
    ///         raised), anyone can trigger the refund back to the collector.
    function claimTimeoutRefund(uint256 id) external nonReentrant {
        Commission storage c = commissions[id];
        if (c.status != Status.Active) revert NotActive();
        if (block.timestamp <= c.deadline) revert DeadlineNotPassed();

        c.status = Status.Refunded;
        uint256 amount = c.amount;

        emit TimeoutRefunded(id, amount);

        (bool ok,) = payable(c.collector).call{value: amount}("");
        if (!ok) revert TransferFailed();
    }

    /// @notice If a dispute is raised but the arbiter never resolves it within
    ///         DISPUTE_RESOLUTION_TIMEOUT, anyone can trigger a refund back to the collector —
    ///         so an unresponsive or absent arbiter can never permanently freeze funds with no
    ///         recourse. Only reachable from Disputed, never from Active (that path is
    ///         claimTimeoutRefund) or a terminal state.
    function claimDisputeStalemateRefund(uint256 id) external nonReentrant {
        Commission storage c = commissions[id];
        if (c.status != Status.Disputed) revert NotDisputed();
        if (block.timestamp <= c.disputedAt + DISPUTE_RESOLUTION_TIMEOUT) revert DisputeTimeoutNotPassed();

        c.status = Status.Refunded;
        uint256 amount = c.amount;

        emit DisputeStalemateRefunded(id, amount);

        (bool ok,) = payable(c.collector).call{value: amount}("");
        if (!ok) revert TransferFailed();
    }

    function getCommission(uint256 id) external view returns (Commission memory) {
        return commissions[id];
    }
}

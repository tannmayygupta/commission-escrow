// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CommissionEscrow} from "../CommissionEscrow.sol";

/// @notice Attempts to re-enter `confirmDelivery` from its `receive()` fallback to drain the
///         escrow. Used only in tests to prove the reentrancy guard / CEI ordering holds.
contract MaliciousArtisan {
    CommissionEscrow public immutable escrow;
    uint256 public commissionId;
    bool public attacked;
    uint256 public reentrantCallsSucceeded;

    constructor(CommissionEscrow _escrow) {
        escrow = _escrow;
    }

    function setCommissionId(uint256 id) external {
        commissionId = id;
    }

    function confirmDelivery() external {
        escrow.confirmDelivery(commissionId);
    }

    receive() external payable {
        if (!attacked) {
            attacked = true;
            try escrow.confirmDelivery(commissionId) {
                reentrantCallsSucceeded += 1;
            } catch {
                // expected: reentrant call reverts
            }
        }
    }
}

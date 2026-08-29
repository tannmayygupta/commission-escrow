// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {CommissionEscrow} from "../src/CommissionEscrow.sol";
import {MaliciousArtisan} from "../src/mocks/MaliciousArtisan.sol";

contract CommissionEscrowTest is Test {
    CommissionEscrow escrow;

    address admin = makeAddr("admin");
    address arbiter = makeAddr("arbiter");
    address collector = makeAddr("collector");
    address artisan = makeAddr("artisan");
    address stranger = makeAddr("stranger");

    uint256 constant AMOUNT = 1 ether;
    uint256 deadline;

    function setUp() public {
        escrow = new CommissionEscrow(admin, arbiter);
        deadline = block.timestamp + 7 days;
        vm.deal(collector, 10 ether);
        vm.deal(artisan, 10 ether);
    }

    function _createCommission() internal returns (uint256 id) {
        vm.prank(collector);
        id = escrow.createCommission{value: AMOUNT}(artisan, deadline);
    }

    // ── Check 1: Escrow holds funds before work begins ─────────────────────────────────────

    function test_check1_fundsLockedInContractAtCreation() public {
        uint256 balBefore = address(escrow).balance;
        uint256 id = _createCommission();
        assertEq(address(escrow).balance, balBefore + AMOUNT, "contract must hold the locked amount");

        CommissionEscrow.Commission memory c = escrow.getCommission(id);
        assertEq(uint8(c.status), uint8(CommissionEscrow.Status.Active));
        assertEq(c.amount, AMOUNT);
    }

    function test_check1_cannotCreateWithZeroValue() public {
        vm.prank(collector);
        vm.expectRevert(CommissionEscrow.ZeroValue.selector);
        escrow.createCommission{value: 0}(artisan, deadline);
    }

    // ── Check 2: Release requires confirmed delivery ───────────────────────────────────────

    function test_check2_collectorAloneCannotForceRelease() public {
        uint256 id = _createCommission();

        // Collector has no release/payout function at all — only the artisan's confirmDelivery
        // path moves funds. Prove the collector calling confirmDelivery (impersonating the
        // release path) is rejected.
        vm.prank(collector);
        vm.expectRevert(CommissionEscrow.NotArtisan.selector);
        escrow.confirmDelivery(id);

        CommissionEscrow.Commission memory c = escrow.getCommission(id);
        assertEq(uint8(c.status), uint8(CommissionEscrow.Status.Active), "must still be Active");
        assertEq(address(escrow).balance, AMOUNT, "funds must remain locked");
    }

    function test_check2_artisanConfirmationReleasesFunds() public {
        uint256 id = _createCommission();
        uint256 artisanBalBefore = artisan.balance;

        vm.prank(artisan);
        escrow.confirmDelivery(id);

        assertEq(artisan.balance, artisanBalBefore + AMOUNT);
        CommissionEscrow.Commission memory c = escrow.getCommission(id);
        assertEq(uint8(c.status), uint8(CommissionEscrow.Status.Released));
    }

    // ── Check 3: State updated before external transfer (reentrancy safety) ────────────────

    function test_check3_reentrancyCannotDrainContract() public {
        MaliciousArtisan attacker = new MaliciousArtisan(escrow);
        vm.deal(collector, 10 ether);

        vm.prank(collector);
        uint256 id = escrow.createCommission{value: AMOUNT}(address(attacker), deadline);
        attacker.setCommissionId(id);

        attacker.confirmDelivery();

        // The reentrant call from receive() must have failed (status already flipped).
        assertEq(attacker.reentrantCallsSucceeded(), 0, "reentrant confirmDelivery must not succeed");
        assertEq(address(escrow).balance, 0, "contract must not be left holding leftover funds");
        assertEq(address(attacker).balance, AMOUNT, "attacker should receive exactly one payout");
    }

    // ── Check 4: Timeout produces an explicit refund path ──────────────────────────────────

    function test_check4_timeoutRefundsCollector() public {
        uint256 id = _createCommission();
        uint256 collectorBalBefore = collector.balance;

        vm.warp(deadline + 1);
        escrow.claimTimeoutRefund(id);

        assertEq(collector.balance, collectorBalBefore + AMOUNT);
        CommissionEscrow.Commission memory c = escrow.getCommission(id);
        assertEq(uint8(c.status), uint8(CommissionEscrow.Status.Refunded));
    }

    function test_check4_cannotRefundBeforeDeadline() public {
        uint256 id = _createCommission();
        vm.expectRevert(CommissionEscrow.DeadlineNotPassed.selector);
        escrow.claimTimeoutRefund(id);
    }

    // ── Check 5: Disputes aren't resolved by either party alone ────────────────────────────

    function test_check5_neitherPartyCanResolveOwnDispute() public {
        uint256 id = _createCommission();

        vm.prank(artisan);
        escrow.raiseDispute(id);

        vm.prank(collector);
        vm.expectRevert();
        escrow.resolveDispute(id, false);

        vm.prank(artisan);
        vm.expectRevert();
        escrow.resolveDispute(id, true);
    }

    function test_check5_arbiterResolvesDisputeInFavorOfArtisan() public {
        uint256 id = _createCommission();
        vm.prank(collector);
        escrow.raiseDispute(id);

        uint256 artisanBalBefore = artisan.balance;
        vm.prank(arbiter);
        escrow.resolveDispute(id, true);

        assertEq(artisan.balance, artisanBalBefore + AMOUNT);
        CommissionEscrow.Commission memory c = escrow.getCommission(id);
        assertEq(uint8(c.status), uint8(CommissionEscrow.Status.Released));
    }

    function test_check5_arbiterResolvesDisputeInFavorOfCollector() public {
        uint256 id = _createCommission();
        vm.prank(artisan);
        escrow.raiseDispute(id);

        uint256 collectorBalBefore = collector.balance;
        vm.prank(arbiter);
        escrow.resolveDispute(id, false);

        assertEq(collector.balance, collectorBalBefore + AMOUNT);
        CommissionEscrow.Commission memory c = escrow.getCommission(id);
        assertEq(uint8(c.status), uint8(CommissionEscrow.Status.Refunded));
    }

    /// @dev Regression test for an adversarial-audit finding: an ARBITER_ROLE holder who is
    ///      ALSO the collector (or artisan) on a specific commission must still be rejected by
    ///      resolveDispute for that commission — the distinctness check must be enforced by the
    ///      contract itself, not merely assumed from how roles happen to be assigned at deploy
    ///      time. Without the explicit check, a self-dealing arbiter could create, dispute, and
    ///      resolve their own commission in their own favor.
    function test_check5_arbiterCannotResolveOwnCommissionAsCollector() public {
        vm.deal(arbiter, 10 ether);
        vm.prank(arbiter);
        uint256 id = escrow.createCommission{value: AMOUNT}(artisan, deadline);

        vm.prank(arbiter);
        escrow.raiseDispute(id);

        vm.prank(arbiter);
        vm.expectRevert(CommissionEscrow.NotIndependentArbiter.selector);
        escrow.resolveDispute(id, false);
    }

    /// @dev Regression test for an adversarial-audit finding: raiseDispute has no deadline gate,
    ///      so a dispute can freeze a commission indefinitely if the arbiter never acts.
    ///      claimDisputeStalemateRefund closes that liveness gap.
    function test_check5_disputeStalemateRefundsCollectorIfArbiterNeverActs() public {
        uint256 id = _createCommission();
        vm.prank(artisan);
        escrow.raiseDispute(id);

        vm.warp(block.timestamp + escrow.DISPUTE_RESOLUTION_TIMEOUT() + 1);

        uint256 collectorBalBefore = collector.balance;
        escrow.claimDisputeStalemateRefund(id);

        assertEq(collector.balance, collectorBalBefore + AMOUNT);
        CommissionEscrow.Commission memory c = escrow.getCommission(id);
        assertEq(uint8(c.status), uint8(CommissionEscrow.Status.Refunded));
    }

    function test_check5_disputeStalemateRefundCannotFireBeforeTimeout() public {
        uint256 id = _createCommission();
        vm.prank(collector);
        escrow.raiseDispute(id);

        vm.expectRevert(CommissionEscrow.DisputeTimeoutNotPassed.selector);
        escrow.claimDisputeStalemateRefund(id);

        vm.warp(block.timestamp + escrow.DISPUTE_RESOLUTION_TIMEOUT());
        vm.expectRevert(CommissionEscrow.DisputeTimeoutNotPassed.selector);
        escrow.claimDisputeStalemateRefund(id);
    }

    function test_check5_disputeStalemateRefundNotReachableFromActive() public {
        uint256 id = _createCommission();
        vm.expectRevert(CommissionEscrow.NotDisputed.selector);
        escrow.claimDisputeStalemateRefund(id);
    }

    function test_check7_cannotClaimDisputeStalemateRefundTwice() public {
        uint256 id = _createCommission();
        vm.prank(artisan);
        escrow.raiseDispute(id);
        vm.warp(block.timestamp + escrow.DISPUTE_RESOLUTION_TIMEOUT() + 1);

        escrow.claimDisputeStalemateRefund(id);

        vm.expectRevert(CommissionEscrow.NotDisputed.selector);
        escrow.claimDisputeStalemateRefund(id);
    }

    function test_check5_arbiterCannotResolveOwnCommissionAsArtisan() public {
        uint256 id = _createCommission();

        // Admin grants ARBITER_ROLE to the artisan of this specific commission.
        bytes32 arbiterRole = escrow.ARBITER_ROLE();
        vm.prank(admin);
        escrow.grantRole(arbiterRole, artisan);

        vm.prank(collector);
        escrow.raiseDispute(id);

        vm.prank(artisan);
        vm.expectRevert(CommissionEscrow.NotIndependentArbiter.selector);
        escrow.resolveDispute(id, true);
    }

    function test_check5_strangerCannotRaiseOrResolveDispute() public {
        uint256 id = _createCommission();

        vm.prank(stranger);
        vm.expectRevert(CommissionEscrow.NotAParty.selector);
        escrow.raiseDispute(id);

        vm.prank(collector);
        escrow.raiseDispute(id);

        vm.prank(stranger);
        vm.expectRevert();
        escrow.resolveDispute(id, true);
    }

    // ── Check 6: Commission amount comes from value actually sent ──────────────────────────

    function test_check6_amountIsMsgValueNotCallerSuppliedArgument() public {
        // createCommission's signature takes no `amount` parameter at all — the only way to
        // set c.amount is via msg.value. Confirm the stored amount always matches exactly.
        vm.prank(collector);
        uint256 id = escrow.createCommission{value: 0.37 ether}(artisan, deadline);

        CommissionEscrow.Commission memory c = escrow.getCommission(id);
        assertEq(c.amount, 0.37 ether);
    }

    // ── Check 7: No double release/refund of the same commission ───────────────────────────

    function test_check7_cannotConfirmDeliveryTwice() public {
        uint256 id = _createCommission();
        vm.prank(artisan);
        escrow.confirmDelivery(id);

        vm.prank(artisan);
        vm.expectRevert(CommissionEscrow.NotActive.selector);
        escrow.confirmDelivery(id);
    }

    function test_check7_cannotClaimTimeoutRefundTwice() public {
        uint256 id = _createCommission();
        vm.warp(deadline + 1);
        escrow.claimTimeoutRefund(id);

        vm.expectRevert(CommissionEscrow.NotActive.selector);
        escrow.claimTimeoutRefund(id);
    }

    function test_check7_cannotClaimRefundAfterDelivery() public {
        uint256 id = _createCommission();
        vm.prank(artisan);
        escrow.confirmDelivery(id);

        vm.warp(deadline + 1);
        vm.expectRevert(CommissionEscrow.NotActive.selector);
        escrow.claimTimeoutRefund(id);
    }

    function test_check7_cannotResolveDisputeTwice() public {
        uint256 id = _createCommission();
        vm.prank(collector);
        escrow.raiseDispute(id);

        vm.prank(arbiter);
        escrow.resolveDispute(id, true);

        vm.prank(arbiter);
        vm.expectRevert(CommissionEscrow.NotDisputed.selector);
        escrow.resolveDispute(id, true);
    }

    // ── Full lifecycle sanity checks ────────────────────────────────────────────────────────

    function test_multipleCommissionsAreIndependent() public {
        uint256 id1 = _createCommission();
        vm.prank(collector);
        uint256 id2 = escrow.createCommission{value: 2 ether}(artisan, deadline);

        vm.prank(artisan);
        escrow.confirmDelivery(id1);

        CommissionEscrow.Commission memory c2 = escrow.getCommission(id2);
        assertEq(uint8(c2.status), uint8(CommissionEscrow.Status.Active), "unrelated commission must be untouched");
        assertEq(address(escrow).balance, 2 ether);
    }
}

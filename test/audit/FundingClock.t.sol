// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {TrustLayer} from "../../src/TrustLayer.sol";
import {Base} from "../Base.t.sol";

/// @notice Audit scenario for informational note I-03 (reviewer-written).
///         The client alone chooses when to fund. A proposal never expires, so the freelancer's 14-day
///         submission window can start long after acceptance. If it lapses, any account cancels the agreement.
///         Values are declared here, not inherited: 3 milestones of 1 ether each (arbitrary sizes, used only to
///         show where the funds go; no fairness claim rests on them).
contract FundingClockTest is Base {
    uint128 internal constant MILESTONE = 1 ether;
    uint256 internal constant N = 3;
    uint256 internal constant DELAY_BEFORE_FUNDING = 180 days;

    function test_I03_lateFundingStartsClockAndTimeoutCancelsAll() public {
        uint256 id = _create(N, MILESTONE);
        _acceptAll(id); // the freelancer accepts on day 0

        // The proposal stays fundable indefinitely; nothing expires it.
        vm.warp(block.timestamp + DELAY_BEFORE_FUNDING);
        assertEq(uint8(_a(id).status), uint8(TrustLayer.Status.Proposed));
        _fund(id);
        uint256 fundedAt = block.timestamp;
        assertEq(_a(id).phaseDeadline, fundedAt + 14 days, "clock starts at funding, not at acceptance");

        // The freelancer is not watching. At the deadline, any account can end the whole agreement.
        vm.warp(fundedAt + 14 days);
        vm.prank(stranger);
        tl.expireFreelancerWindow(id);

        TrustLayer.Agreement memory a = _a(id);
        assertEq(uint8(a.status), uint8(TrustLayer.Status.Cancelled));
        assertEq(a.clientCredit, uint256(MILESTONE) * N, "client recovers every milestone");
        assertEq(a.freelancerCredit, 0, "freelancer keeps nothing");
        assertEq(a.locked, 0);
    }

    /// The freelancer's only defence during Proposed is to cancel; there is no way to accept with a time limit.
    function test_I03_freelancerCanOnlyCancelWhileProposed() public {
        uint256 id = _create(N, MILESTONE);
        _acceptAll(id);
        vm.warp(block.timestamp + DELAY_BEFORE_FUNDING);
        vm.prank(freelancer);
        tl.cancelBeforeFunding(id);
        assertEq(uint8(_a(id).status), uint8(TrustLayer.Status.Cancelled));
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {TrustLayer} from "../../src/TrustLayer.sol";
import {ModelHandler} from "./ModelHandler.sol";

/// @notice Deterministic runs of the model handler at the creation boundaries that random fuzzing reaches only
///         occasionally: the maximum valid milestone count (20), a total one above `uint128` max (must revert),
///         and a total exactly at `uint128` max, driven through funding and full settlement.
///         Every step is checked against the reference model (`divergences() == 0`).
contract ModelBoundariesTest is Test {
    TrustLayer internal tl;
    ModelHandler internal h;

    // create() mode = seed % 16 (see ModelHandler.create)
    uint256 internal constant MODE_MAX_COUNT = 5;
    uint256 internal constant MODE_TOTAL_OVER = 6;
    uint256 internal constant MODE_TOTAL_EXACT_MAX = 7;

    function setUp() public {
        tl = new TrustLayer();
        h = new ModelHandler(tl);
    }

    /// progress() with choice 0 takes the first branch in each phase: accept, fund, submit, approve, withdraw.
    function _driveToCompletion(uint256 idSeed, uint256 steps) internal {
        for (uint256 i; i < steps; ++i) {
            h.progress(idSeed, 0);
        }
    }

    function test_maxValidCount_20Milestones_fullLifecycle() public {
        h.create(MODE_MAX_COUNT, 0, 1);
        assertEq(h.modelCount(), 1);
        TrustLayer.Agreement memory a = tl.getAgreement(1);
        assertEq(a.count, 20);
        assertEq(a.endIndex, 19);

        // 3 accepts + fund + 20 x (submit, approve)
        _driveToCompletion(0, 4 + 40);
        assertEq(uint8(tl.getAgreement(1).status), uint8(TrustLayer.Status.Completed));
        assertEq(h.divergences(), 0, h.firstDivergence());
    }

    function test_totalOneAboveUint128Max_reverts() public {
        h.create(MODE_TOTAL_OVER, 0, 1);
        assertEq(h.modelCount(), 0, "no agreement may be created");
        assertEq(tl.agreementCount(), 0);
        assertEq(h.divergences(), 0, h.firstDivergence());
    }

    function test_totalExactlyUint128Max_fundSettleWithdraw() public {
        h.create(MODE_TOTAL_EXACT_MAX, 2, 1); // nSeed 2 -> 3 milestones
        TrustLayer.Agreement memory a = tl.getAgreement(1);
        assertEq(a.total, type(uint128).max);
        assertEq(a.count, 3);

        // 3 accepts + fund + 3 x (submit, approve)
        _driveToCompletion(0, 4 + 6);
        a = tl.getAgreement(1);
        assertEq(uint8(a.status), uint8(TrustLayer.Status.Completed));
        assertEq(a.freelancerCredit, type(uint128).max);

        // progress on a terminal agreement withdraws (choice 0 -> client; 5 -> freelancer)
        h.progress(0, 5);
        assertEq(tl.getAgreement(1).freelancerCredit, 0);
        assertEq(address(tl).balance, 0);
        assertEq(h.divergences(), 0, h.firstDivergence());
    }
}

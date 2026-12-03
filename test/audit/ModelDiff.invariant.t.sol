// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test, console} from "forge-std/Test.sol";
import {TrustLayer} from "../../src/TrustLayer.sol";
import {ModelHandler} from "./ModelHandler.sol";

/// @notice Audit suite (reviewer-written). Differential check of the deployed logic against an independent
///         reference model of docs/transition-table.md, with random callers, shared participants across
///         agreements, invalid inputs, and boundary-aligned time jumps.
contract ModelDiffInvariant is Test {
    TrustLayer internal tl;
    ModelHandler internal h;

    function setUp() public {
        tl = new TrustLayer();
        h = new ModelHandler(tl);
        targetContract(address(h));
        bytes4[] memory sel = new bytes4[](20);
        sel[0] = ModelHandler.create.selector;
        sel[1] = ModelHandler.acceptFreelancer.selector;
        sel[2] = ModelHandler.acceptArbiter.selector;
        sel[3] = ModelHandler.cancelBeforeFunding.selector;
        sel[4] = ModelHandler.fund.selector;
        sel[5] = ModelHandler.submit.selector;
        sel[6] = ModelHandler.approve.selector;
        sel[7] = ModelHandler.requestRevision.selector;
        sel[8] = ModelHandler.openDispute.selector;
        sel[9] = ModelHandler.resolve.selector;
        sel[10] = ModelHandler.defaultSplit.selector;
        sel[11] = ModelHandler.expire.selector;
        sel[12] = ModelHandler.endAfterCurrent.selector;
        sel[13] = ModelHandler.withdraw.selector;
        sel[14] = ModelHandler.warp.selector;
        sel[15] = ModelHandler.warp.selector;
        sel[16] = ModelHandler.progress.selector;
        sel[17] = ModelHandler.progress.selector;
        sel[18] = ModelHandler.progress.selector;
        sel[19] = ModelHandler.progress.selector;
        targetSelector(FuzzSelector({addr: address(h), selectors: sel}));
    }

    /// Every call succeeded exactly when the spec model said it must, and left exactly the modelled state.
    function invariant_contractMatchesSpecModel() public view {
        assertEq(h.divergences(), 0, h.firstDivergence());
    }

    /// ACC-4 without forced ETH: the contract balance equals the model's liabilities exactly.
    function invariant_balanceEqualsModelLiabilities() public view {
        assertEq(address(tl).balance, h.modelLiabilities(), "balance != model liabilities");
    }

    function afterInvariant() external view {
        bytes32[] memory t = h.tags();
        for (uint256 i; i < t.length; ++i) {
            console.log(string(abi.encodePacked(t[i])), h.okHits(t[i]), h.revertHits(t[i]));
        }
        console.log("agreements", h.modelCount(), "withdrawn", h.totalWithdrawnToPayees());
    }
}

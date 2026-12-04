// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {AdminTest} from "./_Admin_Shared.t.sol";
import {NotCompatibleWithPriorityMode, Unauthorized} from "contracts/common/L1ContractErrors.sol";
import {
    TRANSACTION_FILTERING_FEATURE,
    ZKSYNC_OS_L1_TX_FILTERING_FEATURE
} from "contracts/core/chain-registration/ChainFeatures.sol";
import {ChainFeatureNotEnabled} from "contracts/state-transition/L1StateTransitionErrors.sol";

contract SetTransactionFiltererTest is AdminTest {
    event NewTransactionFilterer(address oldTransactionFilterer, address newTransactionFilterer);

    function test_initialFilterer() public {
        address admin = utilsFacet.util_getAdmin();
        address transactionFilterer = makeAddr("transactionFilterer");
        _mockChainFeature(TRANSACTION_FILTERING_FEATURE, true);

        vm.expectEmit(true, true, true, true, address(adminFacet));
        emit NewTransactionFilterer(address(0), transactionFilterer);

        vm.startPrank(admin);
        adminFacet.setTransactionFilterer(transactionFilterer);
    }

    function test_replaceFilterer() public {
        address admin = utilsFacet.util_getAdmin();
        address f1 = makeAddr("f1");
        address f2 = makeAddr("f2");
        utilsFacet.util_setTransactionFilterer(f1);
        _mockChainFeature(TRANSACTION_FILTERING_FEATURE, true);

        vm.expectEmit(true, true, true, true, address(adminFacet));
        emit NewTransactionFilterer(f1, f2);

        vm.startPrank(admin);
        adminFacet.setTransactionFilterer(f2);
        assertEq(utilsFacet.util_getTransactionFilterer(), f2);
    }

    /// @dev ZKsync OS L1 transaction filtering, a feature of its own, does not stand in for it.
    function test_revertWhen_filteringNotEnabled() public {
        address admin = utilsFacet.util_getAdmin();
        _mockChainFeature(TRANSACTION_FILTERING_FEATURE, false);
        _mockChainFeature(ZKSYNC_OS_L1_TX_FILTERING_FEATURE, true);

        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(ChainFeatureNotEnabled.selector, TRANSACTION_FILTERING_FEATURE));
        adminFacet.setTransactionFilterer(makeAddr("transactionFilterer"));
    }

    /// @dev Removing the filterer never needs the feature: the ecosystem may have disabled it since.
    function test_removeFilterer_whenFilteringNotEnabled() public {
        address admin = utilsFacet.util_getAdmin();
        address f1 = makeAddr("f1");
        utilsFacet.util_setTransactionFilterer(f1);
        _mockChainFeature(TRANSACTION_FILTERING_FEATURE, false);

        vm.expectEmit(true, true, true, true, address(adminFacet));
        emit NewTransactionFilterer(f1, address(0));

        vm.prank(admin);
        adminFacet.setTransactionFilterer(address(0));
        assertEq(utilsFacet.util_getTransactionFilterer(), address(0));
    }

    function test_revertWhen_notAdmin() public {
        address nonAdmin = makeAddr("nonAdmin");
        address transactionFilterer = makeAddr("transactionFilterer");

        vm.startPrank(nonAdmin);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, nonAdmin));
        adminFacet.setTransactionFilterer(transactionFilterer);
    }

    function test_revertWhen_priorityModeAllowed() public {
        address admin = utilsFacet.util_getAdmin();

        // Fake a priority tx and set the base token multiplier so permanentlyAllowPriorityMode can succeed
        utilsFacet.util_setPriorityTreeNextLeafIndex(1);
        utilsFacet.util_setPriorityOpsRequestTimestamp(0, block.timestamp);
        utilsFacet.util_setBaseTokenGasPriceMultiplierNominator(1);
        utilsFacet.util_setBaseTokenGasPriceMultiplierDenominator(1);

        vm.prank(admin);
        adminFacet.permanentlyAllowPriorityMode();

        vm.prank(admin);
        vm.expectRevert(NotCompatibleWithPriorityMode.selector);
        adminFacet.setTransactionFilterer(makeAddr("transactionFilterer"));
    }
}

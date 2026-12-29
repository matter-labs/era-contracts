// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {AdminTest} from "./_Admin_Shared.t.sol";
import {UPGRADE_TX_MAX_PUBDATA} from "contracts/common/Config.sol";
import {NotCompatibleWithPriorityMode, Unauthorized} from "contracts/common/L1ContractErrors.sol";
import {FeeParams} from "contracts/state-transition/chain-deps/ZKChainStorage.sol";

contract SetTransactionFiltererTest is AdminTest {
    event NewTransactionFilterer(address oldTransactionFilterer, address newTransactionFilterer);

    function test_initialFilterer() public {
        address admin = utilsFacet.util_getAdmin();
        address transactionFilterer = makeAddr("transactionFilterer");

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

        vm.expectEmit(true, true, true, true, address(adminFacet));
        emit NewTransactionFilterer(f1, f2);

        vm.startPrank(admin);
        adminFacet.setTransactionFilterer(f2);
        assertEq(utilsFacet.util_getTransactionFilterer(), f2);
    }

    function test_removeFilterer() public {
        address admin = utilsFacet.util_getAdmin();
        address f1 = makeAddr("f1");
        utilsFacet.util_setTransactionFilterer(f1);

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

        // Fake a priority tx and set the base token multiplier and the pubdata limit so permanentlyAllowPriorityMode
        // can succeed
        utilsFacet.util_setPriorityTreeNextLeafIndex(1);
        utilsFacet.util_setPriorityOpsRequestTimestamp(0, block.timestamp);
        utilsFacet.util_setBaseTokenGasPriceMultiplierNominator(1);
        utilsFacet.util_setBaseTokenGasPriceMultiplierDenominator(1);
        FeeParams memory feeParams = utilsFacet.util_getFeeParams();
        feeParams.priorityTxMaxPubdata = uint32(UPGRADE_TX_MAX_PUBDATA);
        utilsFacet.util_setFeeParams(feeParams);

        vm.prank(admin);
        adminFacet.permanentlyAllowPriorityMode();

        vm.prank(admin);
        vm.expectRevert(NotCompatibleWithPriorityMode.selector);
        adminFacet.setTransactionFilterer(makeAddr("transactionFilterer"));
    }
}

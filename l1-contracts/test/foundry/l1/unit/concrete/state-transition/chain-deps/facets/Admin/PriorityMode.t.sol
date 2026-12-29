// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {AdminTest} from "./_Admin_Shared.t.sol";
import {
    NotCompatibleWithPriorityMode,
    OnlyPriorityMode,
    PriorityOpsRequestTimestampMissing,
    PubdataGreaterThanLimit,
    Unauthorized
} from "contracts/common/L1ContractErrors.sol";
import {
    REQUIRED_L2_GAS_PRICE_PER_PUBDATA,
    UPGRADE_TX_MAX_GAS_LIMIT,
    UPGRADE_TX_MAX_PUBDATA
} from "contracts/common/Config.sol";
import {L2CanonicalTransaction} from "contracts/common/Messaging.sol";
import {FeeParams} from "contracts/state-transition/chain-deps/ZKChainStorage.sol";
import {PriorityModeAlreadyAllowed} from "contracts/state-transition/L1StateTransitionErrors.sol";
import {TransactionValidator} from "contracts/state-transition/libraries/TransactionValidator.sol";

contract PriorityModeAdminTest is AdminTest {
    function setUp() public override {
        super.setUp();
        // A registered chain has its base token multiplier set (`RegisterZKChain` sets it).
        utilsFacet.util_setBaseTokenGasPriceMultiplierNominator(1);
        utilsFacet.util_setBaseTokenGasPriceMultiplierDenominator(1);
        _setPriorityTxMaxPubdata(UPGRADE_TX_MAX_PUBDATA);
    }

    function _setPriorityTxMaxPubdata(uint256 _priorityTxMaxPubdata) internal {
        FeeParams memory feeParams = utilsFacet.util_getFeeParams();
        feeParams.priorityTxMaxPubdata = uint32(_priorityTxMaxPubdata);
        utilsFacet.util_setFeeParams(feeParams);
    }

    /// @dev Fakes a priority tx with a non-zero timestamp so permanentlyAllowPriorityMode can succeed.
    function _fakePriorityTx() internal {
        utilsFacet.util_setPriorityTreeNextLeafIndex(1);
        utilsFacet.util_setPriorityOpsRequestTimestamp(0, block.timestamp);
    }

    function test_revertWhen_permanentlyAllowPriorityMode_noPriorityTxs() public {
        address admin = utilsFacet.util_getAdmin();

        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(PriorityOpsRequestTimestampMissing.selector, 0));
        adminFacet.permanentlyAllowPriorityMode();
    }

    function test_revertWhen_permanentlyAllowPriorityMode_notAdmin() public {
        _fakePriorityTx();
        address nonAdmin = makeAddr("nonAdmin");

        vm.prank(nonAdmin);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, nonAdmin));
        adminFacet.permanentlyAllowPriorityMode();

        assertFalse(utilsFacet.util_getPriorityModeCanBeActivated());
    }

    /// @notice Regression test: a free service transaction can be the pending priority operation, so a
    /// chain whose multiplier was never set could opt in. Its L1 -> L2 requests revert, and after the
    /// opt-in the price-change bound would keep the multiplier from ever being set.
    function test_revertWhen_permanentlyAllowPriorityMode_multiplierNotSet() public {
        _fakePriorityTx();
        utilsFacet.util_setBaseTokenGasPriceMultiplierNominator(0);
        utilsFacet.util_setBaseTokenGasPriceMultiplierDenominator(0);
        address admin = utilsFacet.util_getAdmin();

        vm.prank(admin);
        vm.expectRevert(NotCompatibleWithPriorityMode.selector);
        adminFacet.permanentlyAllowPriorityMode();

        assertFalse(utilsFacet.util_getPriorityModeCanBeActivated());
    }

    /// @notice Regression test for L-02 of the OpenZeppelin v36 audit: after the opt-in `changeFeeParams` can't raise
    /// `priorityTxMaxPubdata`, so a value that rejects upgrade transactions must be refused at the opt-in.
    function testFuzz_revertWhen_permanentlyAllowPriorityMode_priorityTxMaxPubdataTooLow(
        uint256 _priorityTxMaxPubdata
    ) public {
        _setPriorityTxMaxPubdata(bound(_priorityTxMaxPubdata, 0, UPGRADE_TX_MAX_PUBDATA - 1));
        _fakePriorityTx();
        address admin = utilsFacet.util_getAdmin();

        vm.prank(admin);
        vm.expectRevert(NotCompatibleWithPriorityMode.selector);
        adminFacet.permanentlyAllowPriorityMode();

        assertFalse(utilsFacet.util_getPriorityModeCanBeActivated());
    }

    /// @notice The lowest value the opt-in accepts is the lowest one an upgrade transaction passes with.
    function test_permanentlyAllowPriorityMode_lowestPriorityTxMaxPubdataFitsUpgradeTx() public {
        L2CanonicalTransaction memory upgradeTx;
        upgradeTx.gasLimit = UPGRADE_TX_MAX_GAS_LIMIT;
        upgradeTx.gasPerPubdataByteLimit = REQUIRED_L2_GAS_PRICE_PER_PUBDATA;
        this.validateL1ToL2Transaction(upgradeTx, UPGRADE_TX_MAX_PUBDATA);
        vm.expectRevert(
            abi.encodeWithSelector(PubdataGreaterThanLimit.selector, UPGRADE_TX_MAX_PUBDATA - 1, UPGRADE_TX_MAX_PUBDATA)
        );
        this.validateL1ToL2Transaction(upgradeTx, UPGRADE_TX_MAX_PUBDATA - 1);

        _fakePriorityTx();
        address admin = utilsFacet.util_getAdmin();
        vm.prank(admin);
        adminFacet.permanentlyAllowPriorityMode();

        assertTrue(utilsFacet.util_getPriorityModeCanBeActivated());
    }

    /// @dev External, so that `vm.expectRevert` applies to the library call.
    function validateL1ToL2Transaction(
        L2CanonicalTransaction memory _transaction,
        uint256 _priorityTxMaxPubdata
    ) external pure {
        TransactionValidator.validateL1ToL2Transaction(_transaction, UPGRADE_TX_MAX_GAS_LIMIT, _priorityTxMaxPubdata);
    }

    /// @notice A multiplier with a zero nominator is set: the chain prices requests by `minimalL2GasPrice`.
    function test_permanentlyAllowPriorityMode_zeroNominator() public {
        _fakePriorityTx();
        utilsFacet.util_setBaseTokenGasPriceMultiplierNominator(0);
        address admin = utilsFacet.util_getAdmin();

        vm.prank(admin);
        adminFacet.permanentlyAllowPriorityMode();

        assertTrue(utilsFacet.util_getPriorityModeCanBeActivated());
    }

    function test_revertWhen_permanentlyAllowPriorityMode_calledTwice() public {
        _fakePriorityTx();
        address admin = utilsFacet.util_getAdmin();

        vm.prank(admin);
        adminFacet.permanentlyAllowPriorityMode();

        vm.prank(admin);
        vm.expectRevert(PriorityModeAlreadyAllowed.selector);
        adminFacet.permanentlyAllowPriorityMode();
    }

    function test_setPriorityModeTransactionFilterer_updatesPriorityModeFilterer() public {
        address chainTypeManager = makeAddr("chainTypeManager");
        utilsFacet.util_setChainTypeManager(chainTypeManager);

        address filterer = makeAddr("priorityModeFilterer");

        vm.prank(chainTypeManager);
        adminFacet.setPriorityModeTransactionFilterer(filterer);

        assertEq(utilsFacet.util_getPriorityModeTransactionFilterer(), filterer);
        assertEq(utilsFacet.util_getTransactionFilterer(), address(0));
    }

    function test_setPriorityModeTransactionFilterer_updatesTransactionFiltererWhenAllowed() public {
        _fakePriorityTx();
        address admin = utilsFacet.util_getAdmin();
        address chainTypeManager = makeAddr("chainTypeManager");
        utilsFacet.util_setChainTypeManager(chainTypeManager);

        vm.prank(admin);
        adminFacet.permanentlyAllowPriorityMode();

        address filterer = makeAddr("priorityModeFilterer");

        vm.prank(chainTypeManager);
        adminFacet.setPriorityModeTransactionFilterer(filterer);

        assertEq(utilsFacet.util_getPriorityModeTransactionFilterer(), filterer);
        assertEq(utilsFacet.util_getTransactionFilterer(), filterer);
    }

    function test_permanentlyAllowPriorityMode_usesPriorityModeFilterer() public {
        _fakePriorityTx();
        address admin = utilsFacet.util_getAdmin();
        address chainTypeManager = makeAddr("chainTypeManager");
        utilsFacet.util_setChainTypeManager(chainTypeManager);

        address filterer = makeAddr("priorityModeFilterer");
        vm.prank(chainTypeManager);
        adminFacet.setPriorityModeTransactionFilterer(filterer);

        vm.prank(admin);
        adminFacet.permanentlyAllowPriorityMode();

        assertEq(utilsFacet.util_getPriorityModeTransactionFilterer(), filterer);
        assertEq(utilsFacet.util_getTransactionFilterer(), filterer);
    }

    function test_revertWhen_setPriorityModeTransactionFilterer_notChainTypeManager() public {
        address nonChainTypeManager = makeAddr("nonChainTypeManager");

        vm.prank(nonChainTypeManager);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, nonChainTypeManager));
        adminFacet.setPriorityModeTransactionFilterer(makeAddr("filterer"));
    }

    function test_revertWhen_deactivatePriorityMode_notActive() public {
        address chainTypeManager = makeAddr("chainTypeManager");
        utilsFacet.util_setChainTypeManager(chainTypeManager);

        vm.prank(chainTypeManager);
        vm.expectRevert(OnlyPriorityMode.selector);
        adminFacet.deactivatePriorityMode();
    }

    function test_deactivatePriorityMode_success() public {
        address chainTypeManager = makeAddr("chainTypeManager");
        utilsFacet.util_setChainTypeManager(chainTypeManager);
        utilsFacet.util_setPriorityModeActivated(true);

        vm.prank(chainTypeManager);
        adminFacet.deactivatePriorityMode();

        assertFalse(utilsFacet.util_getPriorityModeActivated());
    }
}

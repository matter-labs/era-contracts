// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ChainTypeManagerTest} from "./_ChainTypeManager_Shared.t.sol";
import {GettersFacet} from "contracts/state-transition/chain-deps/facets/Getters.sol";
import {UtilsFacet} from "foundry-test/l1/unit/concrete/Utils/UtilsFacet.sol";
import {FeeParams, PubdataPricingMode} from "contracts/state-transition/chain-deps/ZKChainStorage.sol";

contract ChainTypeManagerSetters is ChainTypeManagerTest {
    function setUp() public {
        deploy();
    }

    // setPriorityTxMaxGasLimit
    function test_SuccessfulSetPriorityTxMaxGasLimit() public {
        address chainAddress = createNewChain(getDiamondCutData(diamondInit));
        GettersFacet gettersFacet = GettersFacet(chainAddress);

        uint256 newMaxGasLimit = 1000;

        _mockGetZKChainFromBridgehub(chainAddress);

        vm.prank(governor); // In the ChainTypeManagerTest contract, governor is set as the owner of chainContractAddress
        chainContractAddress.setPriorityTxMaxGasLimit(chainId, newMaxGasLimit);

        uint256 maxGasLimit = gettersFacet.getPriorityTxMaxGasLimit();

        assertEq(maxGasLimit, newMaxGasLimit);
    }

    // setTokenMultiplier
    function test_SuccessfulSetTokenMultiplier() public {
        address chainAddress = createNewChain(getDiamondCutData(diamondInit));
        GettersFacet gettersFacet = GettersFacet(chainAddress);

        uint128 newNominator = 1;
        uint128 newDenominator = 1000;

        _mockGetZKChainFromBridgehub(chainAddress);

        vm.prank(governor);
        chainContractAddress.setTokenMultiplier(chainId, newNominator, newDenominator);

        uint128 nominator = gettersFacet.baseTokenGasPriceMultiplierNominator();
        uint128 denominator = gettersFacet.baseTokenGasPriceMultiplierDenominator();

        assertEq(newNominator, nominator);
        assertEq(newDenominator, denominator);
    }

    // changeFeeParams
    function test_SuccessfulChangeFeeParams() public {
        address chainAddress = createNewChain(getDiamondCutData(diamondInit));

        UtilsFacet utilsFacet = UtilsFacet(chainAddress);

        FeeParams memory newFeeParams = FeeParams({
            pubdataPricingMode: PubdataPricingMode.Rollup,
            batchOverheadL1Gas: 1_000_000,
            maxPubdataPerBatch: 120_000,
            maxL2GasPerBatch: 80_000_000,
            priorityTxMaxPubdata: 99_000,
            minimalL2GasPrice: 250_000_000
        });

        _mockGetZKChainFromBridgehub(chainAddress);

        vm.prank(governor);
        chainContractAddress.changeFeeParams(chainId, newFeeParams);

        FeeParams memory feeParams = utilsFacet.util_getFeeParams();

        assertEq(feeParams.batchOverheadL1Gas, newFeeParams.batchOverheadL1Gas);
        assertEq(feeParams.maxPubdataPerBatch, newFeeParams.maxPubdataPerBatch);
        assertEq(feeParams.maxL2GasPerBatch, newFeeParams.maxL2GasPerBatch);
        assertEq(feeParams.priorityTxMaxPubdata, newFeeParams.priorityTxMaxPubdata);
        assertEq(feeParams.minimalL2GasPrice, newFeeParams.minimalL2GasPrice);
    }

    // setValidator
    function test_SuccessfulSetValidator() public {
        address chainAddress = createNewChain(getDiamondCutData(diamondInit));
        GettersFacet gettersFacet = GettersFacet(chainAddress);
        address new_validator = makeAddr("new_validator");

        _mockGetZKChainFromBridgehub(chainAddress);

        vm.prank(governor);
        chainContractAddress.setValidator(chainId, new_validator, true);

        bool isActive = gettersFacet.isValidator(new_validator);
        assertTrue(isActive);
    }

    // deactivatePriorityMode
    function test_SuccessfulDeactivatePriorityMode() public {
        address chainAddress = createNewChain(getDiamondCutData(diamondInit));
        UtilsFacet utilsFacet = UtilsFacet(chainAddress);

        utilsFacet.util_setPriorityModeActivated(true);
        _mockGetZKChainFromBridgehub(chainAddress);

        vm.prank(governor);
        chainContractAddress.deactivatePriorityMode(chainId);

        assertFalse(utilsFacet.util_getPriorityModeActivated());
    }

    // setPriorityModeTransactionFilterer
    function test_SuccessfulSetPriorityModeTransactionFilterer() public {
        address chainAddress = createNewChain(getDiamondCutData(diamondInit));
        UtilsFacet utilsFacet = UtilsFacet(chainAddress);
        address filterer = makeAddr("priorityModeFilterer");

        _mockGetZKChainFromBridgehub(chainAddress);

        vm.prank(governor);
        chainContractAddress.setPriorityModeTransactionFilterer(chainId, filterer);

        assertEq(utilsFacet.util_getPriorityModeTransactionFilterer(), filterer);
    }

    function test_RevertWhen_SetPriorityModeTransactionFiltererCalledByNonOwner() public {
        address chainAddress = createNewChain(getDiamondCutData(diamondInit));
        _mockGetZKChainFromBridgehub(chainAddress);

        vm.prank(makeAddr("stranger"));
        vm.expectRevert("Ownable: caller is not the owner");
        chainContractAddress.setPriorityModeTransactionFilterer(chainId, makeAddr("priorityModeFilterer"));
    }
}

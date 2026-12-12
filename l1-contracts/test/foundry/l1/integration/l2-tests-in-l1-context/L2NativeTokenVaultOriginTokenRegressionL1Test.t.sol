// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts-v4/token/ERC20/IERC20.sol";
import {IAssetHandler} from "contracts/bridge/interfaces/IAssetHandler.sol";
import {TestnetERC20Token} from "contracts/dev-contracts/TestnetERC20Token.sol";
import {DataEncoding} from "contracts/common/libraries/DataEncoding.sol";
import {L2_NATIVE_TOKEN_VAULT_ADDR} from "contracts/common/l2-helpers/L2ContractAddresses.sol";
import {SharedL2ContractL1Deployer} from "./_SharedL2ContractL1Deployer.sol";

contract L2NativeTokenVaultOriginTokenRegressionL1Test is Test, SharedL2ContractL1Deployer {
    function test_regression_originTokenReturnsZeroForNonExistentAsset() external view {
        bytes32 assetId = keccak256("nonExistentAsset");
        assertEq(l2NativeTokenVault.tokenAddress(assetId), address(0));
        assertEq(l2NativeTokenVault.originToken(assetId), address(0));
    }

    function test_regression_originTokenReturnsTokenAddressForNativeToken() external {
        address nativeToken = address(
            new TestnetERC20Token(TOKEN_DEFAULT_NAME, TOKEN_DEFAULT_SYMBOL, TOKEN_DEFAULT_DECIMALS)
        );
        bytes32 assetId = DataEncoding.encodeNTVAssetId(block.chainid, nativeToken);
        l2NativeTokenVault.registerToken(nativeToken);

        assertEq(l2NativeTokenVault.originChainId(assetId), block.chainid);
        assertEq(l2NativeTokenVault.tokenAddress(assetId), nativeToken);
        assertEq(l2NativeTokenVault.originToken(assetId), nativeToken);
    }

    function test_regression_originTokenWorksAfterBridgeMint() external {
        bytes32 assetId = DataEncoding.encodeNTVAssetId(L1_CHAIN_ID, L1_TOKEN_ADDRESS);
        address depositor = makeAddr("depositor");
        address receiver = makeAddr("receiver");
        uint256 countBefore = l2NativeTokenVault.bridgedTokensCount();
        performDeposit(depositor, receiver, 1 ether);
        address token = l2NativeTokenVault.tokenAddress(assetId);
        assertEq(l2NativeTokenVault.originToken(assetId), L1_TOKEN_ADDRESS);

        vm.expectEmit(L2_NATIVE_TOKEN_VAULT_ADDR);
        emit IAssetHandler.BridgeMint(L1_CHAIN_ID, assetId, receiver, 1 ether);
        performDeposit(depositor, receiver, 1 ether);
        assertEq(l2NativeTokenVault.tokenAddress(assetId), token);
        assertEq(l2NativeTokenVault.bridgedTokensCount(), countBefore + 1);
        assertEq(l2NativeTokenVault.originToken(assetId), L1_TOKEN_ADDRESS);
        assertEq(IERC20(token).balanceOf(receiver), 2 ether);
    }
}

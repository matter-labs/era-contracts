// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts-v4/token/ERC20/IERC20.sol";
import {L2AssetTracker} from "contracts/bridge/asset-tracker/L2AssetTracker.sol";
import {L2NativeTokenVault} from "contracts/bridge/ntv/L2NativeTokenVault.sol";
import {DataEncoding} from "contracts/common/libraries/DataEncoding.sol";
import {IBridgedStandardToken} from "contracts/bridge/interfaces/IBridgedStandardToken.sol";
import {IAssetHandler} from "contracts/bridge/interfaces/IAssetHandler.sol";
import {BaseTokenHolder} from "contracts/l2-system/BaseTokenHolder.sol";
import {IBaseTokenHolder} from "contracts/l2-system/interfaces/IBaseTokenHolder.sol";
import {
    L2_ASSET_ROUTER_ADDR,
    L2_BASE_TOKEN_HOLDER_ADDR,
    L2_NATIVE_TOKEN_VAULT_ADDR
} from "contracts/common/l2-helpers/L2ContractAddresses.sol";
import {
    L2_ASSET_TRACKER,
    L2_SYSTEM_CONTEXT_SYSTEM_CONTRACT
} from "contracts/common/l2-helpers/L2ContractInterfaces.sol";
import {SharedL2ContractL1Deployer} from "./_SharedL2ContractL1Deployer.sol";

contract L2NativeTokenVaultBridgeBurnRegressionL1Test is Test, SharedL2ContractL1Deployer {
    L2NativeTokenVault internal vault = L2NativeTokenVault(L2_NATIVE_TOKEN_VAULT_ADDR);

    function test_regression_bridgeBurnBaseTokenAsBridgedTokenCallsBurnMsgValue() external {
        // Diamond initialization mocks the origin getter on the vault. Read the actual genesis state here.
        vm.clearMockedCalls();
        assertEq(vault.BASE_TOKEN_ASSET_ID(), baseTokenAssetId);
        assertEq(vault.originChainId(baseTokenAssetId), L1_CHAIN_ID);
        assertNotEq(L1_CHAIN_ID, block.chainid);
        assertTrue(L2_ASSET_TRACKER.isAssetRegistered(baseTokenAssetId));

        // Isolate the L1 settlement context. Use the real holder so the tracker records the withdrawal.
        vm.mockCall(
            address(L2_SYSTEM_CONTEXT_SYSTEM_CONTRACT),
            abi.encodeCall(L2_SYSTEM_CONTEXT_SYSTEM_CONTRACT.currentSettlementLayerChainId, ()),
            abi.encode(L1_CHAIN_ID)
        );
        vm.etch(L2_BASE_TOKEN_HOLDER_ADDR, address(new BaseTokenHolder()).code);
        uint256 balanceBefore = L2_ASSET_TRACKER.chainBalance(block.chainid, baseTokenAssetId);
        uint256 withdrawnBefore = _readTotalWithdrawalsToL1(baseTokenAssetId);

        vm.expectEmit(L2_BASE_TOKEN_HOLDER_ADDR);
        emit IBaseTokenHolder.BaseTokenBurntInterop(address(vault), L1_CHAIN_ID, 1 ether);
        _burnBaseToken(L1_CHAIN_ID, 1 ether);

        assertEq(L2_ASSET_TRACKER.chainBalance(block.chainid, baseTokenAssetId), balanceBefore);
        assertEq(_readTotalWithdrawalsToL1(baseTokenAssetId), withdrawnBefore + 1 ether);
    }

    function test_regression_bridgeBurnRegularBridgedTokenStillCallsBridgeBurn() external {
        address sender = makeAddr("sender");
        address receiver = makeAddr("receiver");
        uint256 amount = 1 ether;
        performDeposit(makeAddr("depositor"), sender, amount);

        bytes32 assetId = DataEncoding.encodeNTVAssetId(L1_CHAIN_ID, L1_TOKEN_ADDRESS);
        address token = vault.tokenAddress(assetId);
        assertEq(IERC20(token).balanceOf(sender), amount);
        bytes memory data = DataEncoding.encodeBridgeBurnData(amount, receiver, address(0));

        vm.expectEmit(token);
        emit IBridgedStandardToken.BridgeBurn(sender, amount);
        vm.expectEmit(address(vault));
        emit IAssetHandler.BridgeBurn(INTEROP_DESTINATION_CHAIN_ID, assetId, sender, receiver, amount);
        vm.prank(L2_ASSET_ROUTER_ADDR);
        bytes memory mintData = vault.bridgeBurn(INTEROP_DESTINATION_CHAIN_ID, 0, assetId, sender, data);

        assertEq(IERC20(token).balanceOf(sender), 0);
        assertEq(IERC20(token).totalSupply(), 0);
        assertEq(
            mintData,
            DataEncoding.encodeBridgeMintData({
                _originalCaller: sender,
                _remoteReceiver: receiver,
                _originToken: L1_TOKEN_ADDRESS,
                _amount: amount,
                _erc20Metadata: encodeTokenData(TOKEN_DEFAULT_NAME, TOKEN_DEFAULT_SYMBOL, TOKEN_DEFAULT_DECIMALS)
            })
        );
    }

    function test_firstLegacyBurnSnapshotsSupplyBeforeBurn() external {
        address sender = makeAddr("sender");
        address receiver = makeAddr("receiver");
        bytes32 assetId = DataEncoding.encodeNTVAssetId(L1_CHAIN_ID, L1_TOKEN_ADDRESS);
        address token = vault.calculateCreate2TokenAddress(L1_CHAIN_ID, L1_TOKEN_ADDRESS);
        L2AssetTracker tracker = L2AssetTracker(address(L2_ASSET_TRACKER));

        // A pre-v31 deposit predates the tracker. Isolate only its two callbacks during that mint.
        vm.mockCall(address(tracker), abi.encodeCall(tracker.registerNewTokenIfNeeded, (assetId, L1_CHAIN_ID)), "");
        vm.mockCall(
            address(tracker),
            abi.encodeCall(tracker.handleFinalizeBridgingOnL2, (L1_CHAIN_ID, assetId, 2 ether, L1_CHAIN_ID, token)),
            ""
        );
        performDeposit(makeAddr("depositor"), sender, 2 ether);
        vm.clearMockedCalls();
        assertEq(vault.tokenAddress(assetId), token);
        assertEq(IERC20(token).totalSupply(), 2 ether);
        assertFalse(tracker.isAssetRegistered(assetId));

        bytes memory data = DataEncoding.encodeBridgeBurnData(1 ether, receiver, address(0));
        vm.expectEmit(token);
        emit IBridgedStandardToken.BridgeBurn(sender, 1 ether);
        vm.expectEmit(address(vault));
        emit IAssetHandler.BridgeBurn(INTEROP_DESTINATION_CHAIN_ID, assetId, sender, receiver, 1 ether);
        vm.prank(L2_ASSET_ROUTER_ADDR);
        vault.bridgeBurn(INTEROP_DESTINATION_CHAIN_ID, 0, assetId, sender, data);

        assertTrue(tracker.isAssetRegistered(assetId));
        (bool saved, uint256 supply) = tracker.totalPreV31TotalSupply(assetId);
        assertTrue(saved);
        assertEq(supply, 2 ether);
        assertEq(IERC20(token).totalSupply(), 1 ether);
        assertEq(IERC20(token).balanceOf(sender), 1 ether);
    }

    function testFuzz_regression_bridgeBurnBaseTokenVariousAmounts(uint128 _amount) external {
        vm.assume(_amount != 0);
        _burnBaseToken(INTEROP_DESTINATION_CHAIN_ID, _amount);
    }

    function _burnBaseToken(uint256 _destination, uint256 _amount) internal {
        address sender = makeAddr("sender");
        address receiver = makeAddr("receiver");
        bytes memory data = DataEncoding.encodeBridgeBurnData(_amount, receiver, address(0));
        vm.deal(L2_ASSET_ROUTER_ADDR, _amount);
        uint256 holderBalanceBefore = L2_BASE_TOKEN_HOLDER_ADDR.balance;

        vm.expectEmit(address(vault));
        emit IAssetHandler.BridgeBurn(_destination, baseTokenAssetId, sender, receiver, _amount);
        vm.prank(L2_ASSET_ROUTER_ADDR);
        vault.bridgeBurn{value: _amount}(_destination, 0, baseTokenAssetId, sender, data);
        assertEq(L2_BASE_TOKEN_HOLDER_ADDR.balance, holderBalanceBefore + _amount);
    }
}

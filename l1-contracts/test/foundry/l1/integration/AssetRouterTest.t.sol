// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {
    IBridgehubBase,
    L2TransactionRequestDirect,
    L2TransactionRequestTwoBridgesOuter
} from "contracts/core/bridgehub/IBridgehubBase.sol";
import {Vm} from "forge-std/Vm.sol";

import {IL1Bridgehub} from "contracts/core/bridgehub/IL1Bridgehub.sol";
import {SimpleExecutor} from "contracts/dev-contracts/SimpleExecutor.sol";

import {IMessageRootBase, IMessageVerification} from "contracts/core/message-root/IMessageRoot.sol";

import {L1ContractDeployer} from "./_SharedL1ContractDeployer.t.sol";
import {TokenDeployer} from "./_SharedTokenDeployer.t.sol";
import {ZKChainDeployer} from "./_SharedZKChainDeployer.t.sol";
import {L2TxMocker} from "./_SharedL2TxMocker.t.sol";
import {ETH_TOKEN_ADDRESS, REQUIRED_L2_GAS_PRICE_PER_PUBDATA} from "contracts/common/Config.sol";
import {FactoryDepsNotSupported, NonSequentialVersion, Unauthorized} from "contracts/common/L1ContractErrors.sol";
import {L2CanonicalTransaction, L2Message} from "contracts/common/Messaging.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts-v4/proxy/beacon/UpgradeableBeacon.sol";

import {L2_INTEROP_CENTER_ADDR} from "contracts/common/l2-helpers/L2ContractAddresses.sol";

import {IChainAssetHandlerBase} from "contracts/core/chain-asset-handler/IChainAssetHandler.sol";

import {MessageInclusionProof} from "contracts/common/Messaging.sol";
import {NEW_ENCODING_VERSION} from "contracts/bridge/asset-router/IAssetRouterBase.sol";
import {AssetRouterBase} from "contracts/bridge/asset-router/AssetRouterBase.sol";
import {DataEncoding} from "contracts/common/libraries/DataEncoding.sol";
import {InteropWithdrawalBundleEncoder} from "test-utils/InteropWithdrawalBundleEncoder.sol";
import {ProofData} from "contracts/common/libraries/MessageHashing.sol";
import {BridgeHelper} from "contracts/bridge/BridgeHelper.sol";
import {IBridgedStandardToken} from "contracts/bridge/interfaces/IBridgedStandardToken.sol";
import {BridgedStandardERC20} from "contracts/bridge/BridgedStandardERC20.sol";
import {IERC20} from "@openzeppelin/contracts-v4/token/ERC20/IERC20.sol";
import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable-v4/access/Ownable2StepUpgradeable.sol";

import {IL1MessageRoot} from "contracts/core/message-root/IL1MessageRoot.sol";

import {LogFinder} from "test-utils/LogFinder.sol";

import {NEW_PRIORITY_REQUEST_SIGNATURE} from "test/foundry/TestConstants.sol";

contract AssetRouterIntegrationTest is L1ContractDeployer, ZKChainDeployer, TokenDeployer, L2TxMocker {
    using LogFinder for Vm.Log[];

    struct NewPriorityRequest {
        uint256 txId;
        bytes32 txHash;
        uint64 expirationTimestamp;
        L2CanonicalTransaction transaction;
        bytes[] factoryDeps;
    }

    uint256 internal constant TEST_USERS_COUNT = 10;
    address[] public users;
    address[] public l2ContractAddresses;
    bytes32 public l2TokenAssetId;
    address public tokenL1Address;
    SimpleExecutor internal simpleExecutor;

    // generate MAX_USERS addresses and append it to users array
    function _generateUserAddresses() internal {
        require(users.length == 0, "Addresses already generated");

        for (uint256 i = 0; i < TEST_USERS_COUNT; i++) {
            address newAddress = makeAddr(string(abi.encode("account", i)));
            users.push(newAddress);
        }
    }

    function prepare() public {
        _generateUserAddresses();

        _deployL1Contracts();
        _deployTokens();
        _registerNewTokens(tokens);

        _deployEra();
        _deployZKChain(ETH_TOKEN_ADDRESS);

        simpleExecutor = new SimpleExecutor();

        for (uint256 i = 0; i < zkChainIds.length; i++) {
            address contractAddress = makeAddr(string(abi.encode("contract", i)));
            l2ContractAddresses.push(contractAddress);
            _addL2ChainContract(zkChainIds[i], contractAddress);
        }
    }

    function setUp() public {
        prepare();

        vm.mockCall(
            address(ecosystemAddresses.bridgehub.proxies.chainAssetHandler),
            abi.encodeWithSelector(IChainAssetHandlerBase.migrationNumber.selector),
            abi.encode(0)
        );
        vm.mockCall(
            address(ecosystemAddresses.bridgehub.proxies.messageRoot),
            abi.encodeWithSelector(IL1MessageRoot.v31UpgradeChainBatchNumber.selector),
            abi.encode(10)
        );

        vm.prank(Ownable2StepUpgradeable(addresses.l1NativeTokenVault).pendingOwner());
        Ownable2StepUpgradeable(addresses.l1NativeTokenVault).acceptOwnership();
    }

    function depositToL1(address _tokenAddress) public {
        vm.mockCall(
            address(ecosystemAddresses.bridgehub.proxies.messageRoot),
            abi.encodeWithSelector(IMessageVerification.proveL2MessageInclusionShared.selector),
            abi.encode(true)
        );
        vm.mockCall(
            address(addresses.bridgehub),
            abi.encodeWithSelector(IBridgehubBase.settlementLayer.selector),
            abi.encode(506)
        );
        vm.mockCall(
            address(ecosystemAddresses.bridgehub.proxies.messageRoot),
            abi.encodeWithSelector(IMessageRootBase.getProofData.selector),
            abi.encode(
                ProofData({
                    settlementLayerChainId: 506,
                    settlementLayerBatchNumber: 0,
                    settlementLayerBatchRootMask: 0,
                    batchLeafProofLen: 0,
                    batchSettlementRoot: 0,
                    chainIdLeaf: 0,
                    l1BatchTimestamp: 0,
                    ptr: 0,
                    finalProofNode: false
                })
            )
        );
        vm.mockCall(
            address(ecosystemAddresses.bridgehub.proxies.messageRoot),
            abi.encodeWithSelector(IL1MessageRoot.v31UpgradeChainBatchNumber.selector),
            abi.encode(10)
        );
        uint256 chainId = eraZKChainId;
        l2TokenAssetId = DataEncoding.encodeNTVAssetId(chainId, _tokenAddress);
        bytes memory transferData = DataEncoding.encodeBridgeMintData({
            _originalCaller: ETH_TOKEN_ADDRESS,
            _remoteReceiver: address(this),
            _originToken: ETH_TOKEN_ADDRESS,
            _amount: 100,
            _erc20Metadata: BridgeHelper.getERC20Getters(_tokenAddress, chainId)
        });
        addresses.l1InteropHandler.executeBundle(
            InteropWithdrawalBundleEncoder.encodeInteropWithdrawalBundle(
                chainId,
                address(addresses.sharedBridge),
                l2TokenAssetId,
                transferData,
                _nextWithdrawalBundleSalt()
            ),
            MessageInclusionProof({
                chainId: chainId,
                l1BatchNumber: 1,
                l2MessageIndex: 1,
                message: L2Message({txNumberInBatch: 1, sender: L2_INTEROP_CENTER_ADDR, data: hex""}),
                proof: new bytes32[](0)
            })
        );
        tokenL1Address = addresses.l1NativeTokenVault.tokenAddress(l2TokenAssetId);
    }

    function test_DepositToL1_Success() public {
        depositToL1(ETH_TOKEN_ADDRESS);

        // Verify the token was deposited and registered
        assertTrue(tokenL1Address != address(0), "Token L1 address should be set after deposit");
        assertTrue(l2TokenAssetId != bytes32(0), "L2 token asset ID should be set after deposit");

        // Verify the token address is correctly mapped in NTV
        assertEq(
            addresses.l1NativeTokenVault.tokenAddress(l2TokenAssetId),
            tokenL1Address,
            "Token address should match the registered address"
        );
    }

    function test_BridgeTokenFunctions() public {
        depositToL1(ETH_TOKEN_ADDRESS);
        BridgedStandardERC20 bridgedToken = BridgedStandardERC20(
            addresses.l1NativeTokenVault.tokenAddress(l2TokenAssetId)
        );
        assertEq(bridgedToken.name(), "Ether");
        assertEq(bridgedToken.symbol(), "ETH");
        assertEq(bridgedToken.decimals(), 18);
    }

    function test_reinitBridgedToken_OnlyBeaconOwner() public {
        depositToL1(ETH_TOKEN_ADDRESS);
        BridgedStandardERC20 token = BridgedStandardERC20(tokenL1Address);
        address beaconOwner = UpgradeableBeacon(address(addresses.l1NativeTokenVault.bridgedTokenBeacon())).owner();
        BridgedStandardERC20.ERC20Getters memory getters;

        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, address(this)));
        token.reinitializeToken(getters, "New Name", "NEW", 2);
        assertEq(token.name(), "Ether");

        vm.expectEmit(tokenL1Address);
        emit IBridgedStandardToken.BridgeInitialize(ETH_TOKEN_ADDRESS, "New Name", "NEW", 18);
        vm.prank(beaconOwner);
        token.reinitializeToken(getters, "New Name", "NEW", 2);
        assertEq(token.name(), "New Name");
        assertEq(token.symbol(), "NEW");
        assertEq(token.decimals(), 18);
        assertEq(token.assetId(), l2TokenAssetId);
    }

    function test_reinitBridgedToken_WrongVersion() public {
        depositToL1(ETH_TOKEN_ADDRESS);
        BridgedStandardERC20 token = BridgedStandardERC20(tokenL1Address);
        address beaconOwner = UpgradeableBeacon(address(addresses.l1NativeTokenVault.bridgedTokenBeacon())).owner();
        BridgedStandardERC20.ERC20Getters memory getters;

        // The version check precedes authorization, even for a non-owner.
        vm.expectRevert(NonSequentialVersion.selector);
        token.reinitializeToken(getters, "New Name", "NEW", 3);
        vm.expectRevert(NonSequentialVersion.selector);
        vm.prank(beaconOwner);
        token.reinitializeToken(getters, "New Name", "NEW", 3);
        assertEq(token.name(), "Ether");
        assertEq(token.symbol(), "ETH");
    }

    function test_DepositToL1AndWithdraw() public {
        depositToL1(ETH_TOKEN_ADDRESS);
        IERC20 token = IERC20(tokenL1Address);
        uint256 amount = token.balanceOf(address(this));
        assertEq(amount, 100);
        uint256 supplyBefore = token.totalSupply();

        bytes memory secondBridgeCalldata = bytes.concat(
            NEW_ENCODING_VERSION,
            abi.encode(l2TokenAssetId, abi.encode(amount, address(this), tokenL1Address))
        );
        token.approve(address(addresses.l1NativeTokenVault), amount);

        vm.recordLogs();
        vm.expectEmit(tokenL1Address);
        emit IERC20.Transfer(address(this), address(0), amount);
        vm.expectEmit(tokenL1Address);
        emit IBridgedStandardToken.BridgeBurn(address(this), amount);
        addresses.bridgehub.requestL2TransactionTwoBridges{value: 250000000000100}(
            L2TransactionRequestTwoBridgesOuter({
                chainId: eraZKChainId,
                mintValue: 250000000000100,
                l2Value: 0,
                l2GasLimit: 1000000,
                l2GasPerPubdataByteLimit: REQUIRED_L2_GAS_PRICE_PER_PUBDATA,
                refundRecipient: address(0),
                secondBridgeAddress: address(addresses.sharedBridge),
                secondBridgeValue: 0,
                secondBridgeCalldata: secondBridgeCalldata
            })
        );

        NewPriorityRequest memory request = _getNewPriorityQueueFromLogs(vm.getRecordedLogs());
        assertEq(request.transaction.factoryDeps.length, 0);
        assertEq(request.factoryDeps.length, 0);
        assertEq(token.balanceOf(address(this)), 0);
        assertEq(token.totalSupply(), supplyBefore - amount);
    }

    function test_DepositDirect() public {
        depositToL1(ETH_TOKEN_ADDRESS);

        // Capture pre-state
        uint256 ethBalanceBefore = address(this).balance;
        uint256 tokenBalanceBefore = IERC20(tokenL1Address).balanceOf(address(this));

        bytes memory secondBridgeCalldata = bytes.concat(
            NEW_ENCODING_VERSION,
            abi.encode(l2TokenAssetId, abi.encode(uint256(100), address(this)))
        );
        // Note: this approve is not consumed by the Direct path (only base token ETH is transferred).
        // Kept to match the original test setup; the token balance assertion below proves it's unused.
        IERC20(tokenL1Address).approve(address(addresses.l1NativeTokenVault), 100);

        vm.recordLogs();
        addresses.bridgehub.requestL2TransactionDirect{value: 250000000000100}(
            L2TransactionRequestDirect({
                chainId: eraZKChainId,
                mintValue: 250000000000100,
                l2Contract: address(addresses.sharedBridge),
                l2Value: 0,
                l2Calldata: secondBridgeCalldata,
                l2GasLimit: 1000000,
                l2GasPerPubdataByteLimit: REQUIRED_L2_GAS_PRICE_PER_PUBDATA,
                factoryDeps: new bytes[](0),
                refundRecipient: address(0)
            })
        );

        Vm.Log[] memory logs = vm.getRecordedLogs();

        // Verify balances
        assertEq(ethBalanceBefore - address(this).balance, 250000000000100, "ETH balance should decrease by mintValue");
        // Direct path only deposits base token (ETH); ERC20 tokens are NOT transferred on L1
        assertEq(
            IERC20(tokenL1Address).balanceOf(address(this)),
            tokenBalanceBefore,
            "ERC20 token balance should remain unchanged in direct deposit"
        );

        // Verify BridgehubDepositBaseTokenInitiated event emission
        Vm.Log memory depositLog = logs.requireOne(
            "BridgehubDepositBaseTokenInitiated(uint256,address,bytes32,uint256)"
        );
        assertEq(uint256(depositLog.topics[1]), eraZKChainId, "Deposit base token event chainId mismatch");

        // Verify NewPriorityRequest event and validate L2 transaction
        NewPriorityRequest memory request = _getNewPriorityQueueFromLogs(logs);

        assertTrue(request.txHash != bytes32(0), "Canonical tx hash should be non-zero");
        assertEq(
            address(uint160(request.transaction.to)),
            address(addresses.sharedBridge),
            "L2 contract should be the shared bridge"
        );
        assertEq(
            keccak256(request.transaction.data),
            keccak256(secondBridgeCalldata),
            "L2 calldata should match the encoded bridge calldata"
        );
        assertEq(request.transaction.value, 0, "L2 value should be 0");
        assertEq(request.transaction.reserved[0], 250000000000100, "Mint value should match requested amount");
    }

    function test_DepositDirect_revert_FactoryDepsNotSupported() public {
        uint256 mintValue = 1 ether;
        bytes32 baseTokenAssetId = addresses.bridgehub.baseTokenAssetId(eraZKChainId);
        uint256 senderBalanceBefore = address(this).balance;
        uint256 vaultBalanceBefore = address(addresses.l1NativeTokenVault).balance;
        uint256 bridgedOutBefore = addresses.l1NativeTokenVault.bridgedOut(baseTokenAssetId);
        L2TransactionRequestDirect memory request = _createL2TransactionRequestDirect({
            _chainId: eraZKChainId,
            _mintValue: mintValue,
            _l2Value: 0,
            _l2GasLimit: mockL2GasLimit,
            _l2GasPerPubdataByteLimit: REQUIRED_L2_GAS_PRICE_PER_PUBDATA,
            _l2CallData: ""
        });
        request.factoryDeps = new bytes[](1);
        request.factoryDeps[0] = "";

        vm.expectRevert(FactoryDepsNotSupported.selector);
        addresses.bridgehub.requestL2TransactionDirect{value: mintValue}(request);

        assertEq(address(this).balance, senderBalanceBefore);
        assertEq(address(addresses.l1NativeTokenVault).balance, vaultBalanceBefore);
        assertEq(addresses.l1NativeTokenVault.bridgedOut(baseTokenAssetId), bridgedOutBefore);
    }

    function test_DepositToL1AndWithdraw7702() public {
        uint256 randomCallerPk = uint256(keccak256("RANDOM_CALLER"));
        address payable randomCaller = payable(vm.addr(randomCallerPk));
        vm.deal(randomCaller, 1 ether);
        depositToL1(ETH_TOKEN_ADDRESS);
        vm.prank(address(this));
        IERC20(tokenL1Address).transfer(randomCaller, 100);
        bytes memory secondBridgeCalldata = bytes.concat(
            NEW_ENCODING_VERSION,
            abi.encode(l2TokenAssetId, abi.encode(uint256(100), randomCaller, tokenL1Address))
        );

        vm.prank(randomCaller);
        IERC20(tokenL1Address).approve(address(addresses.l1NativeTokenVault), 100);
        assertEq(IERC20(tokenL1Address).allowance(randomCaller, address(addresses.l1NativeTokenVault)), 100);

        {
            L2TransactionRequestTwoBridgesOuter memory l2TxnReqTwoBridges = L2TransactionRequestTwoBridgesOuter({
                chainId: eraZKChainId,
                mintValue: 250000000000100,
                l2Value: 0,
                l2GasLimit: 1000000,
                l2GasPerPubdataByteLimit: REQUIRED_L2_GAS_PRICE_PER_PUBDATA,
                refundRecipient: address(0),
                secondBridgeAddress: address(addresses.sharedBridge),
                secondBridgeValue: 0,
                secondBridgeCalldata: secondBridgeCalldata
            });

            bytes memory calldataForExecutor = abi.encodeWithSelector(
                IL1Bridgehub.requestL2TransactionTwoBridges.selector,
                l2TxnReqTwoBridges
            );

            vm.signAndAttachDelegation(address(simpleExecutor), randomCallerPk);

            vm.recordLogs();
            vm.prank(randomCaller);
            SimpleExecutor(randomCaller).execute(address(addresses.bridgehub), 250000000000100, calldataForExecutor);
        }

        Vm.Log[] memory logs = vm.getRecordedLogs();
        NewPriorityRequest memory request = _getNewPriorityQueueFromLogs(logs);

        // Step 1: Strip selector and decode into (uint256, bytes32, bytes)
        bytes memory callData = request.transaction.data;
        bytes32 selector;
        assembly {
            selector := mload(add(callData, 32)) // load first 32 bytes, selector is first 4
        }

        // Verify selector matches finalizeDeposit
        assertEq(selector, AssetRouterBase.finalizeDeposit.selector, "Selector mismatch");
        assertEq(address(uint160(request.transaction.reserved[1])), randomCaller, "Refund recipient mismatch");

        // Allocate new bytes without the 4-byte selector
        bytes memory args = new bytes(callData.length - 4);
        for (uint256 i = 0; i < args.length; i++) {
            args[i] = callData[i + 4];
        }

        // Now decode the first layer
        bytes memory assetData;
        {
            uint256 chainId;
            bytes32 assetId;
            (chainId, assetId, assetData) = abi.decode(args, (uint256, bytes32, bytes));
        }

        // Step 2: Decode assetData into the bridge mint fields
        {
            (, address remoteReceiver, , , ) = abi.decode(assetData, (address, address, address, uint256, bytes));

            // Checking that caller hasn't been aliased
            assertEq(remoteReceiver, randomCaller, "Remote receiver mismatch");
        }
    }

    // add this to be excluded from coverage report
    function test() internal override {}

    // gets event from logs
    function _getNewPriorityQueueFromLogs(
        Vm.Log[] memory logs
    ) internal pure returns (NewPriorityRequest memory request) {
        Vm.Log memory log = logs.requireOne(NEW_PRIORITY_REQUEST_SIGNATURE);

        (request.txId, request.txHash, request.expirationTimestamp, request.transaction, request.factoryDeps) = abi
            .decode(log.data, (uint256, bytes32, uint64, L2CanonicalTransaction, bytes[]));
    }
}

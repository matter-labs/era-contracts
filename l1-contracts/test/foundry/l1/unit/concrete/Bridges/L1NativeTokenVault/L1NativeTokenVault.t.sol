// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {StdStorage, stdStorage} from "forge-std/StdStorage.sol";

import {
    ITransparentUpgradeableProxy,
    TransparentUpgradeableProxy
} from "@openzeppelin/contracts-v4/proxy/transparent/TransparentUpgradeableProxy.sol";

import {L1NativeTokenVault} from "contracts/bridge/ntv/L1NativeTokenVault.sol";
import {IL1NativeTokenVault} from "contracts/bridge/ntv/IL1NativeTokenVault.sol";
import {INativeTokenVaultBase} from "contracts/bridge/ntv/INativeTokenVaultBase.sol";
import {L1AssetRouter} from "contracts/bridge/asset-router/L1AssetRouter.sol";

import {IL1Nullifier, L1Nullifier} from "contracts/bridge/L1Nullifier.sol";
import {L1NullifierDev} from "contracts/dev-contracts/L1NullifierDev.sol";

import {IBridgedStandardToken} from "contracts/bridge/interfaces/IBridgedStandardToken.sol";
import {BridgeHelper} from "contracts/bridge/BridgeHelper.sol";
import {TestnetERC20Token} from "contracts/dev-contracts/TestnetERC20Token.sol";
import {IBridgehubBase} from "contracts/core/bridgehub/IBridgehubBase.sol";
import {IL1Bridgehub} from "contracts/core/bridgehub/IL1Bridgehub.sol";
import {IChainAssetHandlerBase} from "contracts/core/chain-asset-handler/IChainAssetHandler.sol";
import {IChainRegistrationSender} from "contracts/core/chain-registration/IChainRegistrationSender.sol";
import {INTEROP_FEATURE} from "contracts/core/chain-registration/ChainFeatures.sol";
import {IMessageRootBase} from "contracts/core/message-root/IMessageRoot.sol";
import {ETH_TOKEN_ADDRESS} from "contracts/common/Config.sol";

import {DataEncoding} from "contracts/common/libraries/DataEncoding.sol";
import {TxStatus} from "contracts/common/Messaging.sol";
import {OriginChainIdNotFound, Unauthorized, ZeroAddress} from "contracts/common/L1ContractErrors.sol";
import {AssetNotNativeToL1, OnlyFailureStatusAllowed} from "contracts/bridge/L1BridgeContractErrors.sol";
import {InsufficientChainBalance} from "contracts/common/L1ContractErrors.sol";
import {MockLegacyL1AssetTracker} from "../../_shared/MockLegacyL1AssetTracker.sol";
import {MAX_TOKEN_BALANCE} from "contracts/common/Config.sol";

/// @dev Test helper contract that exposes internal functions
contract L1NativeTokenVaultTestHelper is L1NativeTokenVault {
    constructor(
        address _wethToken,
        address _assetRouter,
        IL1Nullifier _l1Nullifier
    ) L1NativeTokenVault(_wethToken, _assetRouter, _l1Nullifier) {}

    function getOriginChainIdPublic(bytes32 _assetId) external view returns (uint256) {
        return _getOriginChainId(_assetId);
    }

    // Expose internal state setters for testing
    function setOriginChainId(bytes32 _assetId, uint256 _chainId) external {
        originChainId[_assetId] = _chainId;
    }

    function setTokenAddress(bytes32 _assetId, address _token) external {
        tokenAddress[_assetId] = _token;
    }

    /// @dev Records a bridged token the way the vault does after deploying it, without the beacon deployment.
    function setNewTokenStorage(bytes32 _assetId, address _token, uint256 _originChainId) external {
        _setNewTokenStorage(_assetId, _token, _originChainId);
    }

    /// @dev Stands in for the pre-v31 per-chain accounting that an already-deployed vault carries into the
    /// upgrade. There is no production writer for it anymore, so the population tests have to seed it here.
    function setDeprecatedChainBalance(uint256 _chainId, bytes32 _assetId, uint256 _balance) external {
        DEPRECATED_chainBalance[_chainId][_assetId] = _balance;
    }

    /// @dev Stands in for v0.35.0 having counted a withdrawal without capping it, while the chain was pending its
    /// backfill. No v0.36.0 call leaves a chain with more withdrawn than its cap.
    function recordV35UncappedWithdrawal(uint256 _chainId, bytes32 _assetId, uint256 _amount) external {
        chainTotalWithdrawn[_chainId][_assetId] += _amount;
    }

    /// @dev Stands in for the v31 upgrade having pointed the vault at an `L1AssetTracker`.
    function setLegacyAssetTracker(address _tracker) external {
        __DEPRECATED_l1AssetTracker = _tracker;
    }

    // add this to be excluded from coverage report
    function test() internal virtual {}
}

abstract contract L1NativeTokenVaultTestBase is Test {
    using stdStorage for StdStorage;

    L1NativeTokenVaultTestHelper public nativeTokenVault;
    L1NativeTokenVaultTestHelper public nativeTokenVaultImpl;
    L1AssetRouter public assetRouter;
    L1Nullifier public l1Nullifier;
    TestnetERC20Token public testToken;

    address public owner;
    address public proxyAdmin;
    address public bridgehubAddress;
    address public messageRootAddress;
    address public chainRegistrationSenderAddress;
    address public interopCenterAddress;
    address public chainAssetHandler;
    address public l1WethAddress;
    address public tokenBeacon;

    uint256 public chainId;
    /// @dev A second chain, used to check that per-chain legacy amounts accumulate.
    uint256 public constant SECOND_CHAIN_ID = 271;

    bytes32 public tokenAssetId;
    bytes32 public ETH_TOKEN_ASSET_ID;

    function setUp() public virtual {
        owner = makeAddr("owner");
        proxyAdmin = makeAddr("proxyAdmin");
        bridgehubAddress = makeAddr("bridgehub");
        messageRootAddress = makeAddr("messageRoot");
        chainRegistrationSenderAddress = makeAddr("chainRegistrationSender");
        interopCenterAddress = makeAddr("interopCenter");
        chainAssetHandler = makeAddr("chainAssetHandler");
        l1WethAddress = makeAddr("weth");
        tokenBeacon = makeAddr("tokenBeacon");

        chainId = 1;

        // Deploy L1Nullifier
        L1NullifierDev l1NullifierImpl = new L1NullifierDev({
            _bridgehub: IL1Bridgehub(bridgehubAddress),
            _messageRoot: IMessageRootBase(messageRootAddress)
        });
        TransparentUpgradeableProxy l1NullifierProxy = new TransparentUpgradeableProxy(
            address(l1NullifierImpl),
            proxyAdmin,
            abi.encodeWithSelector(L1Nullifier.initialize.selector, owner)
        );
        l1Nullifier = L1Nullifier(payable(l1NullifierProxy));

        // Deploy L1AssetRouter
        L1AssetRouter assetRouterImpl = new L1AssetRouter({
            _l1WethToken: l1WethAddress,
            _bridgehub: bridgehubAddress,
            _l1Nullifier: address(l1Nullifier)
        });
        TransparentUpgradeableProxy assetRouterProxy = new TransparentUpgradeableProxy(
            address(assetRouterImpl),
            proxyAdmin,
            abi.encodeWithSelector(L1AssetRouter.initialize.selector, owner)
        );
        assetRouter = L1AssetRouter(payable(assetRouterProxy));

        // Deploy L1NativeTokenVault test helper
        nativeTokenVaultImpl = new L1NativeTokenVaultTestHelper({
            _wethToken: l1WethAddress,
            _assetRouter: address(assetRouter),
            _l1Nullifier: l1Nullifier
        });
        nativeTokenVault = L1NativeTokenVaultTestHelper(
            payable(_deployNativeTokenVaultProxy(address(nativeTokenVaultImpl)))
        );

        // Setup mocks
        vm.mockCall(
            bridgehubAddress,
            abi.encodeWithSelector(IBridgehubBase.chainAssetHandler.selector),
            abi.encode(address(chainAssetHandler))
        );
        vm.mockCall(
            chainAssetHandler,
            abi.encodeWithSelector(IChainAssetHandlerBase.migrationNumber.selector),
            abi.encode(0)
        );
        // The vault is isolated from the sender, from which it only reads whether a chain's interop is
        // enabled: it is disabled for every chain unless a test enables it. The mock matches any chain ID, and
        // `_mockInteropEnabled` overrides it for one.
        vm.mockCall(
            bridgehubAddress,
            abi.encodeWithSelector(IBridgehubBase.chainRegistrationSender.selector),
            abi.encode(chainRegistrationSenderAddress)
        );
        vm.mockCall(
            chainRegistrationSenderAddress,
            abi.encodeWithSelector(IChainRegistrationSender.isChainFeatureEnabled.selector),
            abi.encode(false)
        );
        vm.prank(owner);
        nativeTokenVault.syncChainRegistrationSender();

        // Setup L1Nullifier
        vm.prank(owner);
        l1Nullifier.setL1AssetRouter(address(assetRouter));
        vm.prank(owner);
        l1Nullifier.setL1NativeTokenVault(IL1NativeTokenVault(address(nativeTokenVault)));

        // Deploy and setup test token
        testToken = new TestnetERC20Token("Test Token", "TST", 18);
        tokenAssetId = DataEncoding.encodeNTVAssetId(block.chainid, address(testToken));
        ETH_TOKEN_ASSET_ID = DataEncoding.encodeNTVAssetId(block.chainid, ETH_TOKEN_ADDRESS);

        // Set NTV in asset router
        vm.prank(owner);
        assetRouter.setNativeTokenVault(INativeTokenVaultBase(address(nativeTokenVault)));

        // Register tokens
        vm.prank(address(nativeTokenVault));
        nativeTokenVault.registerToken(address(testToken));
        nativeTokenVault.registerEthToken();
    }

    /// @dev Deploys the vault's proxy in front of `_impl`, freshly initialized.
    function _deployNativeTokenVaultProxy(address _impl) internal virtual returns (address) {
        return
            address(
                new TransparentUpgradeableProxy(
                    _impl,
                    proxyAdmin,
                    abi.encodeCall(L1NativeTokenVault.initialize, (owner, tokenBeacon))
                )
            );
    }

    function _mockInteropEnabled(uint256 _chainId, bool _enabled) internal {
        vm.mockCall(
            chainRegistrationSenderAddress,
            abi.encodeCall(IChainRegistrationSender.isChainFeatureEnabled, (_chainId, INTEROP_FEATURE)),
            abi.encode(_enabled)
        );
    }

    /// @dev Deposits `_amount` of the native test token to `chainId` through the real
    /// assetRouter->bridgeBurn path and returns the burn data used.
    function _depositNativeTestToken(uint256 _amount) internal returns (bytes memory data) {
        data = _depositNativeTestToken(chainId, _amount);
    }

    /// @dev Deposits `_amount` of the native test token to `_chainId` through the real
    /// assetRouter->bridgeBurn path and returns the burn data used.
    function _depositNativeTestToken(uint256 _chainId, uint256 _amount) internal returns (bytes memory data) {
        testToken.mint(owner, _amount);
        vm.prank(owner);
        testToken.approve(address(nativeTokenVault), _amount);

        data = DataEncoding.encodeBridgeBurnData(_amount, owner, address(testToken));
        vm.prank(address(assetRouter));
        nativeTokenVault.bridgeBurn(_chainId, 0, tokenAssetId, owner, data);
    }

    function _assetIdArray(bytes32 _assetId) internal pure returns (bytes32[] memory assetIds) {
        assetIds = new bytes32[](1);
        assetIds[0] = _assetId;
    }

    function _amountArray(uint256 _amount) internal pure returns (uint256[] memory amounts) {
        amounts = new uint256[](1);
        amounts[0] = _amount;
    }

    function _setChainBalanceBackfill(uint256 _chainId, bytes32 _assetId, uint256 _amount) internal {
        vm.prank(owner);
        nativeTokenVault.setChainBalanceBackfill(_chainId, _assetIdArray(_assetId), _amountArray(_amount));
    }
}

contract L1NativeTokenVaultTest is L1NativeTokenVaultTestBase {
    /*//////////////////////////////////////////////////////////////
                        Stored chain registration sender
    //////////////////////////////////////////////////////////////*/

    /// @notice Every upgrade that swaps the vault through `upgradeToAndCall` stores the Bridgehub's sender anew.
    function test_initializeUpgrade_rebindsOnEveryUpgrade() public {
        address proxy = _deployNativeTokenVaultProxy(address(nativeTokenVaultImpl));
        L1NativeTokenVault vault = L1NativeTokenVault(payable(proxy));
        assertEq(address(vault.chainRegistrationSender()), address(0));

        vm.expectEmit(true, true, false, false, proxy);
        emit IL1NativeTokenVault.ChainRegistrationSenderUpdated(address(0), chainRegistrationSenderAddress);
        vm.prank(proxyAdmin);
        ITransparentUpgradeableProxy(proxy).upgradeToAndCall(
            address(nativeTokenVaultImpl),
            abi.encodeCall(L1NativeTokenVault.initializeUpgrade, ())
        );
        assertEq(address(vault.chainRegistrationSender()), chainRegistrationSenderAddress);

        address nextSender = makeAddr("nextSender");
        _mockBridgehubSender(nextSender);
        assertEq(address(vault.chainRegistrationSender()), chainRegistrationSenderAddress, "stored until rebound");

        vm.prank(proxyAdmin);
        ITransparentUpgradeableProxy(proxy).upgradeToAndCall(
            address(nativeTokenVaultImpl),
            abi.encodeCall(L1NativeTokenVault.initializeUpgrade, ())
        );
        assertEq(address(vault.chainRegistrationSender()), nextSender, "a later upgrade rebinds");
    }

    function test_initializeUpgrade_revertWhen_notProxyAdmin() public {
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, owner));
        nativeTokenVault.initializeUpgrade();
    }

    function test_syncChainRegistrationSender_storesBridgehubSender() public {
        address newSender = makeAddr("newSender");
        _mockBridgehubSender(newSender);
        vm.expectEmit(true, true, false, false, address(nativeTokenVault));
        emit IL1NativeTokenVault.ChainRegistrationSenderUpdated(chainRegistrationSenderAddress, newSender);
        vm.prank(owner);
        nativeTokenVault.syncChainRegistrationSender();
        assertEq(address(nativeTokenVault.chainRegistrationSender()), newSender);
    }

    function test_syncChainRegistrationSender_revertWhen_notOwner() public {
        vm.expectRevert("Ownable: caller is not the owner");
        nativeTokenVault.syncChainRegistrationSender();
    }

    function test_syncChainRegistrationSender_revertWhen_bridgehubHasNoSender() public {
        _mockBridgehubSender(address(0));
        vm.prank(owner);
        vm.expectRevert(ZeroAddress.selector);
        nativeTokenVault.syncChainRegistrationSender();
        assertEq(address(nativeTokenVault.chainRegistrationSender()), chainRegistrationSenderAddress);
    }

    /// @notice Deposits read interop from the stored sender, not from the Bridgehub's current one.
    function test_bridgeBurn_readsStoredSender() public {
        // The Bridgehub now names a sender with no code: any read from it would revert.
        _mockBridgehubSender(makeAddr("senderWithoutCode"));
        _depositNativeTestToken(100);
        assertEq(nativeTokenVault.chainTotalDeposited(chainId, tokenAssetId), 100);
    }

    /// @notice Moving a chain's balance to the interop pool reads interop from the stored sender too.
    function test_moveChainBalanceToInteropPool_readsStoredSender() public {
        _depositNativeTestToken(100);
        _mockInteropEnabled(chainId, true);
        // The Bridgehub now names a sender with no code: any read from it would revert.
        _mockBridgehubSender(makeAddr("senderWithoutCode"));

        vm.expectEmit(true, true, false, true, address(nativeTokenVault));
        emit IL1NativeTokenVault.ChainBalanceMovedToInteropPool(chainId, tokenAssetId, 100);
        nativeTokenVault.moveChainBalanceToInteropPool(chainId, tokenAssetId);
        assertTrue(nativeTokenVault.chainBalanceInInteropPool(chainId, tokenAssetId));
    }

    function _mockBridgehubSender(address _sender) internal {
        vm.mockCall(bridgehubAddress, abi.encodeCall(IBridgehubBase.chainRegistrationSender, ()), abi.encode(_sender));
    }

    /*//////////////////////////////////////////////////////////////
                        _getOriginChainId Tests
    //////////////////////////////////////////////////////////////*/

    function test_getOriginChainId_ReturnsStoredChainId() public {
        // When originChainId is already stored, it should return that value
        uint256 storedChainId = 42;
        nativeTokenVault.setOriginChainId(tokenAssetId, storedChainId);

        uint256 result = nativeTokenVault.getOriginChainIdPublic(tokenAssetId);
        assertEq(result, storedChainId);
    }

    function test_getOriginChainId_ReturnsBlockChainIdForETH() public {
        // When token is ETH_TOKEN_ADDRESS, should return block.chainid
        bytes32 ethAssetId = DataEncoding.encodeNTVAssetId(block.chainid, ETH_TOKEN_ADDRESS);
        nativeTokenVault.setTokenAddress(ethAssetId, ETH_TOKEN_ADDRESS);

        uint256 result = nativeTokenVault.getOriginChainIdPublic(ethAssetId);
        assertEq(result, block.chainid);
    }

    function test_getOriginChainId_ReturnsBlockChainIdWhenNTVHasBalance() public {
        // When NTV has balance of the token, should return block.chainid
        testToken.mint(address(nativeTokenVault), 1000);
        nativeTokenVault.setTokenAddress(tokenAssetId, address(testToken));

        uint256 result = nativeTokenVault.getOriginChainIdPublic(tokenAssetId);
        assertEq(result, block.chainid);
    }

    function test_getOriginChainId_ReturnsBlockChainIdWhenNullifierHasBalance() public {
        // When L1Nullifier has balance of the token, should return block.chainid
        TestnetERC20Token token2 = new TestnetERC20Token("Test2", "TST2", 18);
        token2.mint(address(l1Nullifier), 1000);

        bytes32 token2AssetId = DataEncoding.encodeNTVAssetId(block.chainid, address(token2));
        nativeTokenVault.setTokenAddress(token2AssetId, address(token2));

        uint256 result = nativeTokenVault.getOriginChainIdPublic(token2AssetId);
        assertEq(result, block.chainid);
    }

    function test_getOriginChainId_ReturnsZeroWhenNoBalance() public {
        // When neither NTV nor Nullifier has balance and origin not stored, should return 0
        TestnetERC20Token token3 = new TestnetERC20Token("Test3", "TST3", 18);
        // Don't mint any tokens

        bytes32 token3AssetId = DataEncoding.encodeNTVAssetId(block.chainid, address(token3));
        nativeTokenVault.setTokenAddress(token3AssetId, address(token3));

        uint256 result = nativeTokenVault.getOriginChainIdPublic(token3AssetId);
        assertEq(result, 0);
    }

    /*//////////////////////////////////////////////////////////////
                    bridgeConfirmTransferResult Tests
    //////////////////////////////////////////////////////////////*/

    function test_bridgeConfirmTransferResult_RevertWhen_NotFailure() public {
        bytes memory data = abi.encode(100, address(0), bytes(""));

        vm.prank(address(assetRouter));
        vm.expectRevert(OnlyFailureStatusAllowed.selector);
        nativeTokenVault.bridgeConfirmTransferResult(
            chainId,
            TxStatus.Success, // Should revert for non-Failure status
            tokenAssetId,
            owner,
            data
        );
    }

    function test_bridgeConfirmTransferResult_RevertWhen_OriginChainNotFound() public {
        // To test OriginChainIdNotFound, we need a token where:
        // 1. tokenAddress[_assetId] is not ETH_TOKEN_ADDRESS
        // 2. originChainId[_assetId] is 0 (not set)
        // 3. _getOriginChainId returns 0 (no balance in NTV or Nullifier)

        // Create a custom assetId and token that is set up manually (not through registerToken)
        TestnetERC20Token unknownToken = new TestnetERC20Token("Unknown", "UNK", 18);
        bytes32 unknownAssetId = keccak256("unknownAssetWithNoOrigin");

        // Set token address mapping but DO NOT set originChainId (so it remains 0)
        nativeTokenVault.setTokenAddress(unknownAssetId, address(unknownToken));
        // Don't mint any tokens to NTV or Nullifier (so _getOriginChainId returns 0)

        // Create bridge burn data
        bytes memory data = DataEncoding.encodeBridgeBurnData(100, owner, address(0));

        vm.prank(address(assetRouter));
        vm.expectRevert(OriginChainIdNotFound.selector);
        nativeTokenVault.bridgeConfirmTransferResult(chainId, TxStatus.Failure, unknownAssetId, owner, data);
    }

    function test_bridgeConfirmTransferResult_BridgeMintPath() public {
        // Test the path where originChainId != block.chainid but != 0
        // This triggers IBridgedStandardToken.bridgeMint

        // Create a mock bridged token
        address mockBridgedToken = makeAddr("mockBridgedToken");
        bytes32 bridgedAssetId = keccak256(abi.encode("bridgedAsset"));
        uint256 otherChainId = 999;

        // Set up the token mapping
        nativeTokenVault.setTokenAddress(bridgedAssetId, mockBridgedToken);
        nativeTokenVault.setOriginChainId(bridgedAssetId, otherChainId);

        uint256 amount = 100;
        bytes memory data = DataEncoding.encodeBridgeBurnData(amount, owner, address(0));

        // Mock the bridgeMint call
        vm.mockCall(
            mockBridgedToken,
            abi.encodeWithSelector(IBridgedStandardToken.bridgeMint.selector, owner, amount),
            abi.encode()
        );
        // Stands in for the deposit this claim refunds, which the chain's balance cap requires.
        _setChainBalanceBackfill(chainId, bridgedAssetId, amount);

        vm.prank(address(assetRouter));
        nativeTokenVault.bridgeConfirmTransferResult(chainId, TxStatus.Failure, bridgedAssetId, owner, data);
    }

    /*//////////////////////////////////////////////////////////////
                    bridgedOut net flow accounting
    //////////////////////////////////////////////////////////////*/

    function test_bridgedOut_IncreasesOnNativeDeposit() public {
        uint256 amount = 100;
        assertEq(nativeTokenVault.bridgedOut(tokenAssetId), 0);

        _depositNativeTestToken(amount);

        assertEq(nativeTokenVault.bridgedOut(tokenAssetId), amount, "outbound flow recorded");

        // Direct transfers into the vault (donations) must not affect the accounting,
        // unlike the vault's raw balanceOf.
        testToken.mint(address(this), 999);
        testToken.transfer(address(nativeTokenVault), 999);
        assertEq(nativeTokenVault.bridgedOut(tokenAssetId), amount, "donation ignored");
    }

    function test_bridgedOut_DecreasesOnNativeWithdrawal() public {
        uint256 amount = 100;
        _depositNativeTestToken(amount);

        bytes memory mintData = DataEncoding.encodeBridgeMintData({
            _originalCaller: owner,
            _remoteReceiver: owner,
            _originToken: address(testToken),
            _amount: amount,
            _erc20Metadata: BridgeHelper.getERC20Getters(address(testToken), block.chainid)
        });
        vm.prank(address(assetRouter));
        nativeTokenVault.bridgeMint(chainId, tokenAssetId, mintData);

        assertEq(nativeTokenVault.bridgedOut(tokenAssetId), 0, "net bridged-out back to zero after round trip");
    }

    function test_bridgedOut_DecreasesOnFailedDepositRefund() public {
        uint256 amount = 100;
        bytes memory data = _depositNativeTestToken(amount);

        vm.prank(address(assetRouter));
        nativeTokenVault.bridgeConfirmTransferResult(chainId, TxStatus.Failure, tokenAssetId, owner, data);

        assertEq(nativeTokenVault.bridgedOut(tokenAssetId), 0, "refund cancels the outbound flow");
    }

    function test_bridgedOut_RevertsWhenInboundExceedsOutstanding() public {
        // More of an L1-native asset coming back than is currently bridged out means bridged
        // representations were forged upstream; the transfer must be blocked, not recorded.
        uint256 amount = 100;
        _depositNativeTestToken(amount);

        bytes memory mintData = DataEncoding.encodeBridgeMintData({
            _originalCaller: owner,
            _remoteReceiver: owner,
            _originToken: address(testToken),
            _amount: amount + 1,
            _erc20Metadata: BridgeHelper.getERC20Getters(address(testToken), block.chainid)
        });
        vm.prank(address(assetRouter));
        vm.expectRevert(abi.encodeWithSelector(InsufficientChainBalance.selector, chainId, tokenAssetId, amount + 1));
        nativeTokenVault.bridgeMint(chainId, tokenAssetId, mintData);
    }

    function test_bridgedOut_UntouchedForNonNativeToken() public {
        // A bridged (non-L1-native) token: originChainId != block.chainid.
        address mockBridgedToken = makeAddr("mockBridgedToken");
        bytes32 bridgedAssetId = keccak256(abi.encode("bridgedAsset"));
        nativeTokenVault.setTokenAddress(bridgedAssetId, mockBridgedToken);
        nativeTokenVault.setOriginChainId(bridgedAssetId, 999);

        uint256 amount = 100;
        bytes memory data = DataEncoding.encodeBridgeBurnData(amount, owner, address(0));
        vm.mockCall(
            mockBridgedToken,
            abi.encodeWithSelector(IBridgedStandardToken.bridgeMint.selector, owner, amount),
            abi.encode()
        );
        // Stands in for the deposit this claim refunds, which the chain's balance cap requires.
        _setChainBalanceBackfill(chainId, bridgedAssetId, amount);

        vm.prank(address(assetRouter));
        nativeTokenVault.bridgeConfirmTransferResult(chainId, TxStatus.Failure, bridgedAssetId, owner, data);

        assertEq(nativeTokenVault.bridgedOut(bridgedAssetId), 0, "no accounting for a non-L1-native token");
    }

    /*//////////////////////////////////////////////////////////////
                        bridgedOut population
    //////////////////////////////////////////////////////////////*/

    /// @dev The vault reads the chain list from the bridgehub when it falls back to its own legacy entries.
    ///      The bridgehub lists ZK chains only — never L1 itself — which is why the sum needs no exclusion.
    function _mockRegisteredChains() internal {
        uint256[] memory chainIds = new uint256[](2);
        chainIds[0] = chainId;
        chainIds[1] = SECOND_CHAIN_ID;
        vm.mockCall(
            bridgehubAddress,
            abi.encodeWithSelector(IBridgehubBase.getAllZKChainChainIDs.selector),
            abi.encode(chainIds)
        );
    }

    function test_populateBridgedOut_SumsDeprecatedChainBalanceOverTheRegisteredChains() public {
        // Pre-v31 accounting: the amounts sit in the vault, one entry per chain, and the vault reads the
        // chain list from the bridgehub itself so no caller can under-report it.
        nativeTokenVault.setDeprecatedChainBalance(chainId, tokenAssetId, 100);
        nativeTokenVault.setDeprecatedChainBalance(SECOND_CHAIN_ID, tokenAssetId, 40);
        _mockRegisteredChains();

        vm.expectEmit(true, false, false, true, address(nativeTokenVault));
        emit IL1NativeTokenVault.BridgedOutPopulated(tokenAssetId, 140);
        uint256[] memory populated = nativeTokenVault.populateBridgedOut(_assetIdArray(tokenAssetId));

        assertEq(populated.length, 1, "one amount per requested asset");
        assertEq(populated[0], 140, "amounts summed across the registered chains");
        assertEq(nativeTokenVault.bridgedOut(tokenAssetId), 140, "legacy amount folded in");
        assertTrue(nativeTokenVault.bridgedOutPopulated(tokenAssetId), "asset marked as populated");
    }

    function test_populateBridgedOut_ReadsL1sBulkheadFromTheLegacyTracker() public {
        // A registered asset's amount comes from L1's own bulkhead in the tracker: `MAX_TOKEN_BALANCE`
        // minus everything ever bridged out of L1. Per-chain entries are ignored, so amounts moved between
        // chains after the upgrade cannot change the result.
        MockLegacyL1AssetTracker tracker = new MockLegacyL1AssetTracker();
        tracker.setChainBalance(block.chainid, tokenAssetId, MAX_TOKEN_BALANCE - 120);
        tracker.setChainBalance(chainId, tokenAssetId, 60);
        nativeTokenVault.setLegacyAssetTracker(address(tracker));

        assertEq(nativeTokenVault.legacyL1AssetTracker(), address(tracker), "tracker exposed for the scripts");
        assertEq(nativeTokenVault.legacyBridgedOut(tokenAssetId), 120, "L1's outflow, not the chain entries");

        nativeTokenVault.populateBridgedOut(_assetIdArray(tokenAssetId));
        assertEq(nativeTokenVault.bridgedOut(tokenAssetId), 120);
    }

    function test_populateBridgedOut_FallsBackToTheVaultForAssetsTheTrackerNeverRegistered() public {
        // The tracker exists but never registered this asset, so its bulkhead is meaningless (a zero
        // balance would read as `MAX_TOKEN_BALANCE` bridged out) and the vault's own entries are used.
        MockLegacyL1AssetTracker tracker = new MockLegacyL1AssetTracker();
        tracker.setChainBalance(block.chainid, ETH_TOKEN_ASSET_ID, MAX_TOKEN_BALANCE);
        nativeTokenVault.setLegacyAssetTracker(address(tracker));
        nativeTokenVault.setDeprecatedChainBalance(chainId, tokenAssetId, 7);
        _mockRegisteredChains();

        assertEq(nativeTokenVault.legacyBridgedOut(tokenAssetId), 7, "vault entries used for the asset");

        nativeTokenVault.populateBridgedOut(_assetIdArray(tokenAssetId));
        assertEq(nativeTokenVault.bridgedOut(tokenAssetId), 7);
    }

    function test_populateBridgedOut_SkipsAlreadyPopulatedAssets() public {
        nativeTokenVault.setDeprecatedChainBalance(chainId, tokenAssetId, 100);
        _mockRegisteredChains();
        nativeTokenVault.populateBridgedOut(_assetIdArray(tokenAssetId));

        // Re-running a batch (e.g. after a partially mined stage3) must not double count.
        uint256[] memory populated = nativeTokenVault.populateBridgedOut(_assetIdArray(tokenAssetId));
        assertEq(populated[0], 0, "nothing populated the second time");
        assertEq(nativeTokenVault.bridgedOut(tokenAssetId), 100, "amount not double counted");
    }

    function test_populateBridgedOut_KeepsFlowsThatHappenedBeforeIt() public {
        // The population is additive, so deposits made in the window between the upgrade and stage3 survive.
        _depositNativeTestToken(30);
        nativeTokenVault.setDeprecatedChainBalance(chainId, tokenAssetId, 100);
        _mockRegisteredChains();

        nativeTokenVault.populateBridgedOut(_assetIdArray(tokenAssetId));
        assertEq(nativeTokenVault.bridgedOut(tokenAssetId), 130);
    }

    function test_populateBridgedOut_RevertWhen_AssetNotNativeToL1() public {
        bytes32 bridgedAssetId = keccak256(abi.encode("bridgedAsset"));
        nativeTokenVault.setOriginChainId(bridgedAssetId, 999);

        vm.expectRevert(abi.encodeWithSelector(AssetNotNativeToL1.selector, bridgedAssetId, 999));
        nativeTokenVault.populateBridgedOut(_assetIdArray(bridgedAssetId));
    }

    function test_legacyBridgedOut_RevertWhen_AssetNotNativeToL1() public {
        // Without the guard the registered branch would return `MAX_TOKEN_BALANCE - chainBalance(L1)` for an
        // L2-native asset, where L1's entry is a bridged-in balance — a ~2^256 number rather than an outflow.
        bytes32 bridgedAssetId = keccak256(abi.encode("l2NativeAsset"));
        nativeTokenVault.setOriginChainId(bridgedAssetId, chainId);

        MockLegacyL1AssetTracker tracker = new MockLegacyL1AssetTracker();
        // `setChainBalance` also marks the asset registered, i.e. the branch the guard protects.
        tracker.setChainBalance(block.chainid, bridgedAssetId, 5);
        nativeTokenVault.setLegacyAssetTracker(address(tracker));

        vm.expectRevert(abi.encodeWithSelector(AssetNotNativeToL1.selector, bridgedAssetId, chainId));
        nativeTokenVault.legacyBridgedOut(bridgedAssetId);
    }

    function test_populateBridgedOut_UnblocksWithdrawalOfEscrowedFunds() public {
        // The point of the population: an upgraded vault holds pre-upgrade escrow but starts with
        // `bridgedOut == 0`, so every withdrawal of it would be rejected as forged.
        uint256 amount = 100;
        testToken.mint(address(nativeTokenVault), amount);
        nativeTokenVault.setDeprecatedChainBalance(chainId, tokenAssetId, amount);
        _mockRegisteredChains();

        bytes memory mintData = DataEncoding.encodeBridgeMintData({
            _originalCaller: owner,
            _remoteReceiver: owner,
            _originToken: address(testToken),
            _amount: amount,
            _erc20Metadata: BridgeHelper.getERC20Getters(address(testToken), block.chainid)
        });

        vm.prank(address(assetRouter));
        vm.expectRevert(abi.encodeWithSelector(InsufficientChainBalance.selector, chainId, tokenAssetId, amount));
        nativeTokenVault.bridgeMint(chainId, tokenAssetId, mintData);

        nativeTokenVault.populateBridgedOut(_assetIdArray(tokenAssetId));
        // The chain's own balance cap needs its pre-upgrade balance as well.
        _setChainBalanceBackfill(chainId, tokenAssetId, amount);

        uint256 balanceBefore = testToken.balanceOf(owner);
        vm.prank(address(assetRouter));
        nativeTokenVault.bridgeMint(chainId, tokenAssetId, mintData);

        assertEq(testToken.balanceOf(owner) - balanceBefore, amount, "withdrawal paid out");
        assertEq(nativeTokenVault.bridgedOut(tokenAssetId), 0, "withdrawal consumed the populated amount");
    }

    // add this to be excluded from coverage report
    function test() internal virtual {}
}

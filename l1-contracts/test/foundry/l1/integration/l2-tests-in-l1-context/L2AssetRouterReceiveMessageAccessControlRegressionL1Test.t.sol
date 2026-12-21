// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {InvalidCaller, InvalidSelector, Unauthorized} from "contracts/common/L1ContractErrors.sol";
import {InteroperableAddress} from "contracts/vendor/draft-InteroperableAddress.sol";
import {
    L2_ASSET_ROUTER_ADDR,
    L2_INTEROP_HANDLER_ADDR,
    L2_NATIVE_TOKEN_VAULT_ADDR
} from "contracts/common/l2-helpers/L2ContractAddresses.sol";
import {IERC7786Recipient} from "contracts/interop/IERC7786Recipient.sol";
import {IAssetHandler} from "contracts/bridge/interfaces/IAssetHandler.sol";
import {IL2NativeTokenVault} from "contracts/bridge/ntv/IL2NativeTokenVault.sol";
import {L2AssetRouter} from "contracts/bridge/asset-router/L2AssetRouter.sol";
import {AssetRouterBase} from "contracts/bridge/asset-router/AssetRouterBase.sol";
import {SharedL2ContractL1Deployer} from "./_SharedL2ContractL1Deployer.sol";

contract L2AssetRouterReceiveMessageAccessControlRegressionL1Test is Test, SharedL2ContractL1Deployer {
    bytes32 internal constant ASSET_ID = keccak256("authorization-test-asset");
    address internal attacker;
    uint256 internal sourceChainId;

    function setUp() public override {
        super.setUp();
        attacker = makeAddr("attacker");
        sourceChainId = block.chainid + 1;
    }

    function _deliver(address _caller, address _sender, bytes32 _assetId, bytes memory _data) internal {
        bytes memory source = InteroperableAddress.formatEvmV1(sourceChainId, _sender);
        bytes memory payload = abi.encodeCall(AssetRouterBase.finalizeDeposit, (sourceChainId, _assetId, _data));
        vm.prank(_caller);
        IERC7786Recipient(L2_ASSET_ROUTER_ADDR).receiveMessage(bytes32(0), source, payload);
    }

    function testFuzz_vaultRejectsUnauthorizedDelivery(address _caller) public {
        vm.assume(_caller != L2_INTEROP_HANDLER_ADDR && _caller != address(0));
        vm.expectRevert(abi.encodeWithSelector(InvalidCaller.selector, _caller));
        _deliver(_caller, L2_ASSET_ROUTER_ADDR, ASSET_ID, "");
        assertEq(l2AssetRouter.assetHandlerAddress(ASSET_ID), address(0));
        assertEq(IL2NativeTokenVault(L2_NATIVE_TOKEN_VAULT_ADDR).tokenAddress(ASSET_ID), address(0));
    }

    function test_cannotImpersonateRouterAuthenticatedDeposit() public {
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, address(0)));
        _deliver(address(0), address(0), ASSET_ID, "");
    }

    function test_vaultRejectsWrongRemoteRouter() public {
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, attacker));
        _deliver(L2_INTEROP_HANDLER_ADDR, attacker, ASSET_ID, "");
        assertEq(l2AssetRouter.assetHandlerAddress(ASSET_ID), address(0));
    }

    function test_cannotForgeDeliveryContextThroughSelfCallEntryPoint() public {
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, attacker));
        L2AssetRouter(L2_ASSET_ROUTER_ADDR).finalizeInteropDeposit(
            L2_INTEROP_HANDLER_ADDR,
            L2_ASSET_ROUTER_ADDR,
            sourceChainId,
            ASSET_ID,
            ""
        );
    }

    function test_cannotCallVaultDirectlyWithForgedDeliveryContext() public {
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, attacker));
        IAssetHandler(L2_NATIVE_TOKEN_VAULT_ADDR).bridgeMint(
            L2_INTEROP_HANDLER_ADDR,
            L2_ASSET_ROUTER_ADDR,
            sourceChainId,
            ASSET_ID,
            ""
        );
    }

    function test_routerForwardsArbitraryCallerToCustomHandler() public {
        RecordingInteropAssetHandler handler = new RecordingInteropAssetHandler();
        vm.prank(aliasedL1AssetRouter);
        l2AssetRouter.setAssetHandlerAddress(L1_CHAIN_ID, ASSET_ID, address(handler));
        _deliver(attacker, address(this), ASSET_ID, hex"1234");
        assertEq(handler.caller(), attacker);
        assertEq(handler.sender(), address(this));
        assertEq(handler.source(), sourceChainId);
        assertEq(handler.asset(), ASSET_ID);
        assertEq(handler.data(), hex"1234");
        assertEq(l2AssetRouter.assetHandlerAddress(ASSET_ID), address(handler));
    }

    function test_routerStillRejectsNonFinalizationPayload() public {
        bytes4 selector = bytes4(keccak256("invalid()"));
        bytes memory sender = InteroperableAddress.formatEvmV1(sourceChainId, attacker);
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(InvalidSelector.selector, selector));
        IERC7786Recipient(L2_ASSET_ROUTER_ADDR).receiveMessage(
            bytes32(0),
            sender,
            abi.encodeWithSelector(selector, sourceChainId)
        );
    }
}

/// @dev Isolates routing from handler policy; records the entire context without authorizing the transport.
contract RecordingInteropAssetHandler {
    address public caller;
    address public sender;
    uint256 public source;
    bytes32 public asset;
    bytes public data;

    function bridgeMint(
        address _interopHandler,
        address _senderAddress,
        uint256 _chainId,
        bytes32 _assetId,
        bytes calldata _data
    ) external payable {
        require(msg.sender == L2_ASSET_ROUTER_ADDR, Unauthorized(msg.sender));
        caller = _interopHandler;
        sender = _senderAddress;
        source = _chainId;
        asset = _assetId;
        data = _data;
    }
}

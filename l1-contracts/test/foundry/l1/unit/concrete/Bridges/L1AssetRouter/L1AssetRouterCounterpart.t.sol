// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts-v4/proxy/transparent/TransparentUpgradeableProxy.sol";
import {L1AssetRouter} from "contracts/bridge/asset-router/L1AssetRouter.sol";
import {IL2AssetRouter} from "contracts/bridge/asset-router/IL2AssetRouter.sol";
import {SET_ASSET_HANDLER_COUNTERPART_ENCODING_VERSION} from "contracts/bridge/asset-router/IAssetRouterBase.sol";
import {IL1AssetDeploymentTracker} from "contracts/bridge/interfaces/IL1AssetDeploymentTracker.sol";
import {AssetDeploymentTrackerNotSet, NonEmptyMsgValue} from "contracts/common/L1ContractErrors.sol";
import {TWO_BRIDGES_MAGIC_VALUE} from "contracts/common/Config.sol";
import {L2_ASSET_ROUTER_ADDR} from "contracts/common/l2-helpers/L2ContractAddresses.sol";
import {DataEncoding} from "contracts/common/libraries/DataEncoding.sol";
import {L2TransactionRequestTwoBridgesInner} from "contracts/core/bridgehub/IBridgehubBase.sol";

contract L1AssetRouterCounterpartTest is Test {
    L1AssetRouter internal router;
    uint256 internal constant DEST_CHAIN_ID = 271;
    address internal bridgehub = makeAddr("bridgehub");
    address internal caller = makeAddr("caller");
    address internal handlerOnCounterpart = makeAddr("handlerOnCounterpart");

    function setUp() public {
        L1AssetRouter impl = new L1AssetRouter(makeAddr("weth"), bridgehub, makeAddr("nullifier"));
        router = L1AssetRouter(
            address(
                new TransparentUpgradeableProxy(
                    address(impl),
                    makeAddr("proxyAdmin"),
                    abi.encodeCall(L1AssetRouter.initialize, (address(this)))
                )
            )
        );
    }

    function test_revertsWhenAssetDeploymentTrackerUnset() external {
        bytes32 assetId = keccak256("unregistered asset");
        vm.expectRevert(abi.encodeWithSelector(AssetDeploymentTrackerNotSet.selector, assetId));
        vm.prank(bridgehub);
        router.bridgehubDeposit(DEST_CHAIN_ID, caller, 0, _counterpartData(assetId));
    }

    function test_rejectsValueOnEitherLayer() external {
        bytes memory data = _counterpartData(keccak256("unregistered asset"));
        vm.deal(bridgehub, 1 ether);
        vm.expectRevert(NonEmptyMsgValue.selector);
        vm.prank(bridgehub);
        router.bridgehubDeposit{value: 1 ether}(DEST_CHAIN_ID, caller, 0, data);

        vm.expectRevert(NonEmptyMsgValue.selector);
        vm.prank(bridgehub);
        router.bridgehubDeposit(DEST_CHAIN_ID, caller, 1 ether, data);
    }

    function test_succeedsWhenAssetDeploymentTrackerRegistered() external {
        bytes32 assetData = keccak256("registered asset");
        address tracker = makeAddr("tracker");
        bytes32 assetId = DataEncoding.encodeAssetId(block.chainid, assetData, tracker);
        router.setAssetDeploymentTracker(assetData, tracker);

        // Isolate the router's dispatch from the tracker's own counterpart policy.
        bytes memory check = abi.encodeCall(
            IL1AssetDeploymentTracker.bridgeCheckCounterpartAddress,
            (DEST_CHAIN_ID, assetId, caller, handlerOnCounterpart)
        );
        vm.mockCall(tracker, check, "");
        vm.expectCall(tracker, check, 1);
        vm.prank(bridgehub);
        L2TransactionRequestTwoBridgesInner memory request = router.bridgehubDeposit(
            DEST_CHAIN_ID,
            caller,
            0,
            _counterpartData(assetId)
        );

        assertEq(request.magicValue, TWO_BRIDGES_MAGIC_VALUE);
        assertEq(request.l2Contract, L2_ASSET_ROUTER_ADDR);
        assertEq(
            request.l2Calldata,
            abi.encodeCall(IL2AssetRouter.setAssetHandlerAddress, (block.chainid, assetId, handlerOnCounterpart))
        );
        assertEq(request.factoryDeps.length, 0);
        assertEq(request.txDataHash, bytes32(0));
    }

    function _counterpartData(bytes32 _assetId) internal view returns (bytes memory) {
        return bytes.concat(SET_ASSET_HANDLER_COUNTERPART_ENCODING_VERSION, abi.encode(_assetId, handlerOnCounterpart));
    }
}

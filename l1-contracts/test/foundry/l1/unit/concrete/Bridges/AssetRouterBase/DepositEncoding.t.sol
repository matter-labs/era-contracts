// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, stdError} from "forge-std/Test.sol";
import {L1AssetRouter} from "contracts/bridge/asset-router/L1AssetRouter.sol";
import {L2AssetRouter} from "contracts/bridge/asset-router/L2AssetRouter.sol";
import {
    NEW_ENCODING_VERSION,
    SET_ASSET_HANDLER_COUNTERPART_ENCODING_VERSION
} from "contracts/bridge/asset-router/IAssetRouterBase.sol";
import {BadTransferDataLength, UnsupportedEncodingVersion} from "contracts/common/L1ContractErrors.sol";
import {L2_INTEROP_CENTER_ADDR} from "contracts/common/l2-helpers/L2ContractAddresses.sol";

/// @notice Malformed requests must fail before either router looks up the asset handler.
contract AssetRouterDepositEncodingTest is Test {
    address internal bridgehub = makeAddr("bridgehub");
    address internal depositor = makeAddr("depositor");
    L1AssetRouter internal l1Router;
    L2AssetRouter internal l2Router;

    function setUp() public {
        l1Router = new L1AssetRouter(makeAddr("weth"), bridgehub, makeAddr("nullifier"));
        l2Router = new L2AssetRouter();
    }

    function test_revertsOnEmptyDeposit() public {
        _expectBothRoutersToRevert("", stdError.indexOOBError);
    }

    function test_revertsOnTruncatedDeposit() public {
        _expectBothRoutersToRevert(
            bytes.concat(NEW_ENCODING_VERSION),
            abi.encodeWithSelector(BadTransferDataLength.selector)
        );
    }

    function test_rejectsUnknownVersionBeforeDecoding() public {
        _expectBothRoutersToRevert(hex"00", abi.encodeWithSelector(UnsupportedEncodingVersion.selector));
    }

    function test_l2RejectsL1CounterpartRequest() public {
        vm.expectRevert(UnsupportedEncodingVersion.selector);
        vm.prank(L2_INTEROP_CENTER_ADDR);
        l2Router.initiateIndirectCall(
            block.chainid,
            depositor,
            0,
            bytes.concat(SET_ASSET_HANDLER_COUNTERPART_ENCODING_VERSION)
        );
    }

    function _expectBothRoutersToRevert(bytes memory _data, bytes memory _error) internal {
        vm.expectRevert(_error);
        vm.prank(bridgehub);
        l1Router.bridgehubDeposit(block.chainid, depositor, 0, _data);

        vm.expectRevert(_error);
        vm.prank(L2_INTEROP_CENTER_ADDR);
        l2Router.initiateIndirectCall(block.chainid, depositor, 0, _data);
    }
}

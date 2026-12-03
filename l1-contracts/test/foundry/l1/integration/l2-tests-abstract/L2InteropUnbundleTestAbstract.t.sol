// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {Vm} from "forge-std/Vm.sol";

import {L2_INTEROP_HANDLER, L2_INTEROP_HANDLER_ADDR} from "contracts/common/l2-helpers/L2ContractInterfaces.sol";
import {BundleStatus, CallStatus, InteropBundle} from "contracts/common/Messaging.sol";
import {AtomicFinalityProof} from "contracts/atomic-interop/IAtomicInterop.sol";

import {BundleExecutionResult, L2InteropTestUtils} from "./L2InteropTestUtils.sol";
import {InteropLibrary} from "deploy-scripts/InteropLibrary.sol";
import {InteropDataEncoding} from "contracts/interop/InteropDataEncoding.sol";
import {L2InteropHandler} from "contracts/interop/interop-handler/L2InteropHandler.sol";
import {ChainFeatureNotEnabled} from "contracts/state-transition/L1StateTransitionErrors.sol";
import {UNBUNDLING_FEATURE} from "contracts/core/chain-registration/ChainFeatures.sol";

abstract contract L2InteropUnbundleTestAbstract is L2InteropTestUtils {
    function test_unbundleBundleViaReceiveMessage() public {
        _setUnbundlingEnabled(true);
        (bytes32 bundleHash, Vm.Log[] memory rescueLogs) = _verifyBundleAndSendRescueUnbundle();

        BundleExecutionResult memory result = extractAndExecuteSingleBundle(
            rescueLogs,
            destinationChainId,
            UNBUNDLER_ADDRESS
        );
        _assertRescueUnbundled(result, bundleHash);
    }

    /// @notice With Unbundling off, the rescue bundle that unbundles through `receiveMessage` reverts as a whole, so
    /// both bundles keep their status, and it can be executed once Unbundling is on.
    /// See {protocol-docs/interop.md#unbundling-unbundlebundle}.
    function test_unbundleBundleViaReceiveMessage_revertWhen_unbundlingDisabled() public {
        (bytes32 bundleHash, Vm.Log[] memory rescueLogs) = _verifyBundleAndSendRescueUnbundle();
        bytes memory rescueData = extractFirstBundleFromLogs(rescueLogs);
        (, , InteropBundle memory rescueBundle) = abi.decode(rescueData, (bytes32, bytes32, InteropBundle));
        AtomicFinalityProof memory finality;

        vm.chainId(destinationChainId);
        vm.prank(UNBUNDLER_ADDRESS);
        vm.expectRevert(abi.encodeWithSelector(ChainFeatureNotEnabled.selector, UNBUNDLING_FEATURE));
        L2_INTEROP_HANDLER.executeAtomicBundle(abi.encode(rescueBundle), finality);
        assertEq(
            uint256(L2InteropHandler(L2_INTEROP_HANDLER_ADDR).bundleStatus(bundleHash)),
            uint256(BundleStatus.Verified),
            "Original bundle should stay Verified"
        );
        assertEq(
            uint256(
                L2InteropHandler(L2_INTEROP_HANDLER_ADDR).bundleStatus(
                    InteropDataEncoding.encodeInteropBundleHash(abi.encode(rescueBundle))
                )
            ),
            uint256(BundleStatus.Unreceived),
            "Rescue bundle should stay Unreceived"
        );

        _setUnbundlingEnabled(true);
        BundleExecutionResult memory result = executeBundle(rescueData, UNBUNDLER_ADDRESS, destinationChainId);
        _assertRescueUnbundled(result, bundleHash);
    }

    /// @dev Sends a bundle that `UNBUNDLER_ADDRESS` may unbundle and verifies it on the destination, then has
    /// `UNBUNDLER_ADDRESS` send the rescue bundle that unbundles it through the handler's `receiveMessage`.
    /// @return bundleHash The hash of the verified bundle.
    /// @return rescueLogs The logs of sending the rescue bundle.
    function _verifyBundleAndSendRescueUnbundle() internal returns (bytes32 bundleHash, Vm.Log[] memory rescueLogs) {
        vm.deal(address(this), 1000 ether);
        vm.recordLogs();

        InteropLibrary.sendNative({
            destinationChainId: destinationChainId,
            recipient: interopTargetContract,
            unbundlerAddress: UNBUNDLER_ADDRESS,
            amount: 100,
            useFixedFee: false,
            salt: bytes32(0)
        });
        Vm.Log[] memory logs1 = vm.getRecordedLogs();

        // Verify the first bundle emission
        assertTrue(logs1.length > 0, "Expected logs to be emitted for sendNative");

        bytes memory logsData = extractFirstBundleFromLogs(logs1);
        assertTrue(logsData.length > 0, "Expected bundle data to be extracted");

        (bytes32 l2l1MsgHash, bytes32 interopBundleHash, InteropBundle memory interopBundle) = abi.decode(
            logsData,
            (bytes32, bytes32, InteropBundle)
        );

        // Verify the original bundle has valid data. Atomic bundles are never published to L1, so the
        // InteropBundleSent event carries a zero L2->L1 message hash; only the interop bundle hash is set.
        assertEq(l2l1MsgHash, bytes32(0), "Atomic bundle should have no L2->L1 message hash");
        assertTrue(interopBundleHash != bytes32(0), "Interop bundle hash should be non-zero");

        bytes memory bundle = abi.encode(interopBundle);
        // Atomic interop: finality is proven via the AtomicFlowManager IMT gate (mocked in setUp), so a
        // default AtomicFinalityProof suffices and the cross-chain binding is the bundle's sourceChainId.
        AtomicFinalityProof memory proof;

        bundleHash = InteropDataEncoding.encodeInteropBundleHash(bundle);

        vm.chainId(destinationChainId);
        L2_INTEROP_HANDLER.verifyAtomicBundle(bundle, proof);

        // Verify bundle status is Verified after verifyBundle call
        assertEq(
            uint256(L2InteropHandler(L2_INTEROP_HANDLER_ADDR).bundleStatus(bundleHash)),
            1,
            "Bundle status should be Verified after verifyBundle"
        );

        vm.chainId(originalChainId);

        vm.recordLogs();

        CallStatus[] memory callStatuses = new CallStatus[](1);
        callStatuses[0] = CallStatus.Executed;
        vm.prank(UNBUNDLER_ADDRESS);
        InteropLibrary.sendDirectCall({
            destination: destinationChainId,
            target: L2_INTEROP_HANDLER_ADDR,
            data: abi.encodeCall(L2_INTEROP_HANDLER.unbundleBundle, (bundle, callStatuses)),
            executionAddress: UNBUNDLER_ADDRESS,
            unbundlerAddress: UNBUNDLER_ADDRESS,
            salt: bytes32(0)
        });
        rescueLogs = vm.getRecordedLogs();
        assertTrue(rescueLogs.length > 0, "Expected logs to be emitted for unbundleBundle call");
    }

    /// @dev The rescue bundle executed in full and unbundled the bundle `_bundleHash`, executing its only call.
    function _assertRescueUnbundled(BundleExecutionResult memory _result, bytes32 _bundleHash) internal view {
        assertBundleExecuted(_result);
        assertTrue(_result.bundleHash != bytes32(0), "Wrapper bundle hash should be non-zero");
        assertEq(
            uint256(L2InteropHandler(L2_INTEROP_HANDLER_ADDR).bundleStatus(_bundleHash)),
            uint256(BundleStatus.Unbundled),
            "Original bundle status should be Unbundled"
        );
        assertEq(
            uint256(L2InteropHandler(L2_INTEROP_HANDLER_ADDR).callStatus(_bundleHash, 0)),
            uint256(CallStatus.Executed),
            "Original bundle call 0 status should be Executed"
        );
    }
}

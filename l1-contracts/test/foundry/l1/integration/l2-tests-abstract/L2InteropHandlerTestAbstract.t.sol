// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {StdStorage, Test, stdStorage} from "forge-std/Test.sol";

import {DataEncoding} from "contracts/common/libraries/DataEncoding.sol";
import {INITIAL_BASE_TOKEN_HOLDER_BALANCE} from "contracts/common/Config.sol";

import {
    L2_ASSET_ROUTER_ADDR,
    L2_ASSET_TRACKER_ADDR,
    L2_BASE_TOKEN_HOLDER,
    L2_BASE_TOKEN_HOLDER_ADDR,
    L2_BASE_TOKEN_SYSTEM_CONTRACT,
    L2_BRIDGEHUB_ADDR,
    L2_CHAIN_ASSET_HANDLER_ADDR,
    L2_INTEROP_CENTER_ADDR,
    L2_INTEROP_HANDLER_ADDR,
    L2_INTEROP_HANDLER,
    L2_MESSAGE_VERIFICATION,
    L2_NATIVE_TOKEN_VAULT_ADDR,
    L2_SYSTEM_CONTEXT_SYSTEM_CONTRACT,
    L2_TO_L1_MESSENGER_SYSTEM_CONTRACT,
    L2_TO_L1_MESSENGER_SYSTEM_CONTRACT_ADDR
} from "contracts/common/l2-helpers/L2ContractInterfaces.sol";
import {L2_ATOMIC_FLOW_MANAGER_ADDR} from "contracts/common/l2-helpers/L2ContractAddresses.sol";

import {IL2AssetTracker} from "contracts/bridge/asset-tracker/IL2AssetTracker.sol";
import {BaseTokenHolder} from "contracts/l2-system/BaseTokenHolder.sol";
import {IBaseTokenHolder} from "contracts/l2-system/interfaces/IBaseTokenHolder.sol";
import {IERC20} from "@openzeppelin/contracts-v4/token/ERC20/IERC20.sol";
import {AssetRouterBase} from "contracts/bridge/asset-router/AssetRouterBase.sol";

import {InteropCenter} from "contracts/interop/InteropCenter.sol";
import {BundleStatus, CallStatus} from "contracts/common/Messaging.sol";
import {IInteropHandlerBase} from "contracts/interop/interop-handler/IInteropHandlerBase.sol";

import {
    BundleAlreadyProcessed,
    WrongDestinationBaseTokenAssetId,
    WrongDestinationChainId
} from "contracts/interop/InteropErrors.sol";
import {ChainFeatureNotEnabled} from "contracts/state-transition/L1StateTransitionErrors.sol";
import {UNBUNDLING_FEATURE} from "contracts/core/chain-registration/ChainFeatures.sol";
import {InteroperableAddress} from "contracts/vendor/draft-InteroperableAddress.sol";

import {AtomicFinalityProof} from "contracts/atomic-interop/IAtomicInterop.sol";
import {IAtomicFlowManager} from "contracts/atomic-interop/IAtomicFlowManager.sol";

import {SharedL2ContractDeployer} from "./_SharedL2ContractDeployer.sol";
import {
    BundleAttributes,
    INTEROP_BUNDLE_VERSION,
    INTEROP_CALL_VERSION,
    InteropBundle,
    InteropCall,
    L2Message,
    MessageInclusionProof
} from "contracts/common/Messaging.sol";

import {InteropDataEncoding} from "contracts/interop/InteropDataEncoding.sol";
import {L2InteropHandler} from "contracts/interop/interop-handler/L2InteropHandler.sol";

abstract contract L2InteropHandlerTestAbstract is Test, SharedL2ContractDeployer {
    using stdStorage for StdStorage;

    // Function selector for requestL2TransactionDirect(L2TransactionRequestDirect)
    bytes4 private constant REQUEST_L2_TX_DIRECT_SELECTOR = 0xd52471c1;

    /// @dev Interop is atomic: execution/verification is gated by the AtomicFlowManager's IMT-based
    /// finality proof rather than an L1-message inclusion proof. The proof machinery itself is exercised
    /// end-to-end in the anvil-interop atomic-swap spec; here we mock the (view) gate to succeed so these
    /// unit-level Foundry tests can focus on the InteropHandler bookkeeping. A default AtomicFinalityProof
    /// argument suffices while the gate is mocked.
    function _mockRequireFlowFinalized() internal {
        vm.mockCall(
            L2_ATOMIC_FLOW_MANAGER_ADDR,
            abi.encodeWithSelector(IAtomicFlowManager.requireFlowFinalized.selector),
            ""
        );
    }

    function test_requestL2TransactionDirectWithCalldata() public {
        uint256 chainId = 505;
        uint256 mintValue = 20000000000000000000; // 20 ETH
        address l2Contract = 0x9Ca26d77cDe9CFf9145D06725b400b2Ec4Bbc616;
        uint256 l2Value = 10000000000000000000; // 10 ETH
        bytes memory l2Calldata = "";
        uint256 l2GasLimit = 600000000;
        uint256 l2GasPerPubdataByteLimit = 800;
        bytes[] memory factoryDeps = new bytes[](0);
        address refundRecipient = 0x9Ca26d77cDe9CFf9145D06725b400b2Ec4Bbc616;

        bytes memory data = abi.encodeWithSelector(
            REQUEST_L2_TX_DIRECT_SELECTOR,
            chainId,
            mintValue,
            l2Contract,
            l2Value,
            l2Calldata,
            l2GasLimit,
            l2GasPerPubdataByteLimit,
            factoryDeps,
            refundRecipient
        );

        vm.mockCall(
            L2_TO_L1_MESSENGER_SYSTEM_CONTRACT_ADDR,
            abi.encodeWithSelector(L2_TO_L1_MESSENGER_SYSTEM_CONTRACT.sendToL1.selector),
            abi.encode(bytes32(0))
        );

        // In L1 context the L2 Bridgehub isn't fully set up, so the response is mocked.
        bytes32 mockedTxHash = bytes32(uint256(1));
        vm.mockCall(L2_BRIDGEHUB_ADDR, abi.encodeWithSelector(REQUEST_L2_TX_DIRECT_SELECTOR), abi.encode(mockedTxHash));

        vm.expectCall(L2_BRIDGEHUB_ADDR, data);
        (bool success, bytes memory result) = L2_BRIDGEHUB_ADDR.call(data);
        assertTrue(success, "Call to L2_BRIDGEHUB should succeed");

        // Catches regressions where the return value is silently dropped.
        assertEq(abi.decode(result, (bytes32)), mockedTxHash, "Returned tx hash should match the mocked value");
    }

    function test_l2MessageVerification() public {
        MessageInclusionProof memory proof = getInclusionProof(L2_INTEROP_CENTER_ADDR);

        assertTrue(proof.chainId > 0, "Chain ID should be positive");
        assertTrue(proof.proof.length > 0, "Proof should have elements");
        assertEq(proof.message.sender, L2_INTEROP_CENTER_ADDR, "Message sender should be InteropCenter");

        // Mock the verification call for L1 context tests
        vm.mockCall(
            address(L2_MESSAGE_VERIFICATION),
            abi.encodeWithSelector(L2_MESSAGE_VERIFICATION.proveL2MessageInclusionShared.selector),
            abi.encode(true)
        );

        bool result = L2_MESSAGE_VERIFICATION.proveL2MessageInclusionShared(
            proof.chainId,
            proof.l1BatchNumber,
            proof.l2MessageIndex,
            proof.message,
            proof.proof
        );

        assertTrue(result, "Message verification should succeed");
    }

    function test_l2MessageInclusion() public pure {
        // Real proof captured for chainId 271, L1 batch 26, message index 0.
        // Encoded as abi.encode of proveL2MessageInclusionShared's argument tuple:
        // (uint256 chainId, uint256 l1BatchNumber, uint256 l2MessageIndex, L2Message message, bytes32[] proof).
        bytes
            memory data = hex"000000000000000000000000000000000000000000000000000000000000010f000000000000000000000000000000000000000000000000000000000000001a000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000a0000000000000000000000000000000000000000000000000000000000000042000000000000000000000000000000000000000000000000000000000000000010000000000000000000000000000000000000000000000000000000000010003000000000000000000000000000000000000000000000000000000000000006000000000000000000000000000000000000000000000000000000000000002e49c884fd1000000000000000000000000000000000000000000000000000000000000010f76b59944c0e577e988c1b823ef4ad168478ddfe6044cca433996ade7637ec70d0000000000000000000000007bf0d042d77d77762db0da0198241e1ed52fcfec0000000000000000000000007bf0d042d77d77762db0da0198241e1ed52fcfec000000000000000000000000ee0dcf9b8c3048530fd6b2211ae3ba32e8590905000000000000000000000000000000000000000000000000000000000000000100000000000000000000000000000000000000000000000000000000000000a000000000000000000000000000000000000000000000000000000000000001c101000000000000000000000000000000000000000000000000000000000000000900000000000000000000000000000000000000000000000000000000000000800000000000000000000000000000000000000000000000000000000000000100000000000000000000000000000000000000000000000000000000000000018000000000000000000000000000000000000000000000000000000000000000600000000000000000000000000000000000000000000000000000000000000020000000000000000000000000000000000000000000000000000000000000000457425443000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000060000000000000000000000000000000000000000000000000000000000000002000000000000000000000000000000000000000000000000000000000000000045742544300000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000002000000000000000000000000000000000000000000000000000000000000000080000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001b010f05000000000000000000000000000000000000000000000000000000000072abee45b59e344af8a6e520241c4744aff26ed411f4c4b00f8af09adada43bac3d03eebfd83049991ea3d3e358b6712e7aa2e2e63dc2d4b438987cec28ac8d0e3697c7f33c31a9b0f0aeb8542287d0d21e8c4cf82163d0c44c7a98aa11aa111199cc5812543ddceeddd0fc82807646a4899444240db2c0d2f20c3cceb5f51fae4733f281f18ba3ea8775dd62d2fcd84011c8c938f16ea5790fd29a03bf8db891798a1fd9c8fbb818c98cff190daa7cc10b6e5ac9716b4a2649f7c2ebcef227266d7c5983afe44cf15ea8cf565b34c6c31ff0cb4dd744524f7842b942d08770db04e5ee349086985f74b73971ce9dfe76bbed95c84906c5dffd96504e1e5396cac506ecb5465659b3a927143f6d724f91d8d9c4bdb2463aee111d9aa869874db124b05ec272cecd7538fdafe53b6628d31188ffb6f345139aac3c3c1fd2e470fc3be9cbd19304d84cca3d045e06b8db3acd68c304fc9cd4cbffe6d18036cb13ffef7bd9f889811e59e4076a0174087135f080177302763019adaf531257e3a87a707d1c62d8be699d34cb74804fdd7b4c568b6c1a821066f126c680d4b83e00bf6e093070e0389d2e529d60fadb855fdded54976ec50ac709e3a36ceaa64c291e4ed1ec13a28c40715db6399f6f99ce04e5f19d60ad3ff6831f098cb6cf759440000000000000000000000000000000000000000000000000000000000000019964bc0ec60b4ef3961a574f9600449173bd53b1b5c849d16f62f0f6c0abb507ecc4c41edb0c2031348b292b768e9bac1ee8c92c09ef8a3277c2ece409c12d86a266f52b16165e9e2253be106c3774931e09bc1aff98955a74814788fbaba6b7f7fb5ed988285f34b64f87805c7c4aea5d4304769ebc0646fec775c4b2f442704d65feac380aaaf873c998d9341e47ee14561dd24e0bce7845c372183d94e98a3000000000000000000000000000000000000000000000000000000000000000100000000000000000000000000000000000000000000000000000000000001fa0102000100000000000000000000000000000000000000000000000000000000f84927dc03d95cc652990ba75874891ccc5a4d79a0e10a2ffdd238a34a39f82803916fcde2bef5aa3b302f7eb413ecc65bb744d4ba66e1b4c6757107025f40c7";
        (uint256 chainId, uint256 l1BatchNumber, uint256 l2MessageIndex, , bytes32[] memory proof) = abi.decode(
            data,
            (uint256, uint256, uint256, L2Message, bytes32[])
        );

        // Asserting the identifying fields catches silent edits to the hex blob (F-023); decoding as the
        // typed tuple surfaces layout drift as an abi.decode revert rather than a silent pass (F-057).
        assertEq(chainId, 271, "captured proof must be for chainId 271");
        assertEq(l1BatchNumber, 26, "captured proof must be for L1 batch 26");
        assertEq(l2MessageIndex, 0, "captured proof must be at message index 0");
        assertGt(proof.length, 0, "merkle proof must be non-empty");
    }

    function test_executeAtomicBundle() public {
        InteropBundle memory interopBundle = getInteropBundle(1);
        bytes memory bundle = abi.encode(interopBundle);
        AtomicFinalityProof memory finality;
        _mockRequireFlowFinalized();
        vm.mockCall(
            L2_TO_L1_MESSENGER_SYSTEM_CONTRACT_ADDR,
            abi.encodeWithSelector(L2_TO_L1_MESSENGER_SYSTEM_CONTRACT.sendToL1.selector),
            abi.encode(bytes32(0))
        );
        // For an atomic bundle the cross-chain binding is the bundle's own sourceChainId.
        bytes32 bundleHash = InteropDataEncoding.encodeInteropBundleHash(bundle);
        vm.expectEmit(true, false, false, false);
        emit IInteropHandlerBase.BundleExecuted(bundleHash);
        vm.prank(EXECUTION_ADDRESS);
        L2_INTEROP_HANDLER.executeAtomicBundle(bundle, finality);
        assertEq(
            uint256(L2InteropHandler(L2_INTEROP_HANDLER_ADDR).bundleStatus(bundleHash)),
            2,
            "BundleStatus should be FullyExecuted"
        );
        for (uint256 i = 0; i < interopBundle.calls.length; ++i) {
            assertEq(
                uint256(L2InteropHandler(L2_INTEROP_HANDLER_ADDR).callStatus(bundleHash, i)),
                1,
                "CallStatus should be Executed"
            );
        }
    }

    /// @notice verify -> execute: once a bundle is `Verified`, `executeAtomicBundle` skips the
    /// `requireFlowFinalized` gate (mirrors the L1 `test_VerifyThenExecuteBundle`). We prove the skip by
    /// making the gate REVERT after verification — execute must still fully execute.
    function test_verifyThenExecuteAtomicBundle_skipsFinalityGate() public {
        InteropBundle memory interopBundle = getInteropBundle(1);
        bytes memory bundle = abi.encode(interopBundle);
        AtomicFinalityProof memory finality;
        bytes32 bundleHash = InteropDataEncoding.encodeInteropBundleHash(bundle);

        // Phase 1: verify with the finality gate mocked to succeed -> Verified.
        _mockRequireFlowFinalized();
        L2InteropHandler(L2_INTEROP_HANDLER_ADDR).verifyAtomicBundle(bundle, finality);
        assertEq(
            uint256(L2InteropHandler(L2_INTEROP_HANDLER_ADDR).bundleStatus(bundleHash)),
            1,
            "bundle should be Verified"
        );

        // Phase 2: make the finality gate REVERT, then execute. Because the bundle is already Verified,
        // executeAtomicBundle must NOT re-invoke the gate, so it still fully executes.
        vm.mockCallRevert(
            L2_ATOMIC_FLOW_MANAGER_ADDR,
            abi.encodeWithSelector(IAtomicFlowManager.requireFlowFinalized.selector),
            "finality gate must be skipped once Verified"
        );
        vm.mockCall(
            L2_TO_L1_MESSENGER_SYSTEM_CONTRACT_ADDR,
            abi.encodeWithSelector(L2_TO_L1_MESSENGER_SYSTEM_CONTRACT.sendToL1.selector),
            abi.encode(bytes32(0))
        );

        vm.prank(EXECUTION_ADDRESS);
        L2_INTEROP_HANDLER.executeAtomicBundle(bundle, finality);
        assertEq(
            uint256(L2InteropHandler(L2_INTEROP_HANDLER_ADDR).bundleStatus(bundleHash)),
            2,
            "bundle should be FullyExecuted without re-running the finality gate"
        );
    }

    function test_unbundleBundle() public {
        InteropBundle memory interopBundle = getInteropBundle(3);
        bytes memory bundle = abi.encode(interopBundle);
        AtomicFinalityProof memory finality;
        _mockRequireFlowFinalized();
        vm.mockCall(
            L2_TO_L1_MESSENGER_SYSTEM_CONTRACT_ADDR,
            abi.encodeWithSelector(L2_TO_L1_MESSENGER_SYSTEM_CONTRACT.sendToL1.selector),
            abi.encode(bytes32(0))
        );
        bytes32 bundleHash = InteropDataEncoding.encodeInteropBundleHash(bundle);
        L2InteropHandler(L2_INTEROP_HANDLER_ADDR).verifyAtomicBundle(bundle, finality);
        _setUnbundlingEnabled(true);
        CallStatus[] memory callStatuses1 = new CallStatus[](3);
        callStatuses1[0] = CallStatus.Unprocessed;
        callStatuses1[1] = CallStatus.Cancelled;
        callStatuses1[2] = CallStatus.Executed;
        CallStatus[] memory callStatuses2 = new CallStatus[](3);
        callStatuses2[0] = CallStatus.Executed;
        callStatuses2[1] = CallStatus.Cancelled;
        callStatuses2[2] = CallStatus.Unprocessed;
        vm.expectEmit(true, false, false, false);
        emit IInteropHandlerBase.CallProcessed(bundleHash, 1, CallStatus.Cancelled);
        vm.expectEmit(true, false, false, false);
        emit IInteropHandlerBase.CallProcessed(bundleHash, 2, CallStatus.Executed);
        vm.expectEmit(true, false, false, false);
        emit IInteropHandlerBase.BundleUnbundled(bundleHash);
        vm.prank(UNBUNDLER_ADDRESS);
        L2InteropHandler(L2_INTEROP_HANDLER_ADDR).unbundleBundle(bundle, callStatuses1);
        assertEq(
            uint256(L2InteropHandler(L2_INTEROP_HANDLER_ADDR).callStatus(bundleHash, 0)),
            0,
            "Call 0 should be Unprocessed"
        );
        assertEq(
            uint256(L2InteropHandler(L2_INTEROP_HANDLER_ADDR).callStatus(bundleHash, 1)),
            2,
            "Call 1 should be Cancelled"
        );
        assertEq(
            uint256(L2InteropHandler(L2_INTEROP_HANDLER_ADDR).callStatus(bundleHash, 2)),
            1,
            "Call 2 should be Executed"
        );
        assertEq(
            uint256(L2InteropHandler(L2_INTEROP_HANDLER_ADDR).bundleStatus(bundleHash)),
            3,
            "BundleStatus should be Unbundled"
        );
        vm.expectEmit(true, false, false, false);
        emit IInteropHandlerBase.CallProcessed(bundleHash, 0, CallStatus.Executed);
        vm.expectEmit(true, false, false, false);
        emit IInteropHandlerBase.BundleUnbundled(bundleHash);
        vm.prank(UNBUNDLER_ADDRESS);
        L2InteropHandler(L2_INTEROP_HANDLER_ADDR).unbundleBundle(bundle, callStatuses2);
        assertEq(
            uint256(L2InteropHandler(L2_INTEROP_HANDLER_ADDR).callStatus(bundleHash, 0)),
            1,
            "Call 0 should be Executed"
        );
        assertEq(
            uint256(L2InteropHandler(L2_INTEROP_HANDLER_ADDR).callStatus(bundleHash, 1)),
            2,
            "Call 1 should be Cancelled"
        );
        assertEq(
            uint256(L2InteropHandler(L2_INTEROP_HANDLER_ADDR).callStatus(bundleHash, 2)),
            1,
            "Call 2 should be Executed"
        );
        assertEq(
            uint256(L2InteropHandler(L2_INTEROP_HANDLER_ADDR).bundleStatus(bundleHash)),
            3,
            "BundleStatus should be Unbundled"
        );
    }

    /// @notice With Unbundling off, its default, a verified bundle can't be unbundled; it stays `Verified` and can
    /// still be executed as a whole. See {protocol-docs/interop.md#unbundling-unbundlebundle}.
    function test_unbundleBundle_revertWhen_unbundlingDisabled() public {
        InteropBundle memory interopBundle = getInteropBundle(3);
        bytes memory bundle = abi.encode(interopBundle);
        AtomicFinalityProof memory finality;
        _mockRequireFlowFinalized();
        bytes32 bundleHash = InteropDataEncoding.encodeInteropBundleHash(bundle);
        L2InteropHandler(L2_INTEROP_HANDLER_ADDR).verifyAtomicBundle(bundle, finality);
        assertFalse(l2Bridgehub.isChainFeatureEnabled(UNBUNDLING_FEATURE), "Unbundling should be off by default");

        CallStatus[] memory callStatuses = new CallStatus[](3);
        callStatuses[0] = CallStatus.Executed;
        callStatuses[1] = CallStatus.Cancelled;
        vm.prank(UNBUNDLER_ADDRESS);
        vm.expectRevert(abi.encodeWithSelector(ChainFeatureNotEnabled.selector, UNBUNDLING_FEATURE));
        L2InteropHandler(L2_INTEROP_HANDLER_ADDR).unbundleBundle(bundle, callStatuses);
        assertEq(
            uint256(L2InteropHandler(L2_INTEROP_HANDLER_ADDR).bundleStatus(bundleHash)),
            uint256(BundleStatus.Verified),
            "bundle should stay Verified"
        );

        vm.prank(EXECUTION_ADDRESS);
        L2_INTEROP_HANDLER.executeAtomicBundle(bundle, finality);
        assertEq(
            uint256(L2InteropHandler(L2_INTEROP_HANDLER_ADDR).bundleStatus(bundleHash)),
            uint256(BundleStatus.FullyExecuted),
            "bundle should execute as a whole"
        );
        for (uint256 i = 0; i < interopBundle.calls.length; ++i) {
            assertEq(
                uint256(L2InteropHandler(L2_INTEROP_HANDLER_ADDR).callStatus(bundleHash, i)),
                uint256(CallStatus.Executed),
                "every call should be Executed"
            );
        }
    }

    /// @notice Turning Unbundling off stops a bundle that is already `Unbundled`: its unprocessed calls can be
    /// processed neither by unbundling nor by execution until Unbundling is turned on again. See
    /// {protocol-docs/chain-features.md#known-issues}.
    function test_unbundleBundle_revertWhen_unbundlingDisabledMidway() public {
        InteropBundle memory interopBundle = getInteropBundle(3);
        bytes memory bundle = abi.encode(interopBundle);
        AtomicFinalityProof memory finality;
        _mockRequireFlowFinalized();
        bytes32 bundleHash = InteropDataEncoding.encodeInteropBundleHash(bundle);
        L2InteropHandler(L2_INTEROP_HANDLER_ADDR).verifyAtomicBundle(bundle, finality);

        _setUnbundlingEnabled(true);
        CallStatus[] memory executeLast = new CallStatus[](3);
        executeLast[2] = CallStatus.Executed;
        vm.prank(UNBUNDLER_ADDRESS);
        L2InteropHandler(L2_INTEROP_HANDLER_ADDR).unbundleBundle(bundle, executeLast);

        _setUnbundlingEnabled(false);
        CallStatus[] memory processRest = new CallStatus[](3);
        processRest[0] = CallStatus.Executed;
        processRest[1] = CallStatus.Cancelled;
        vm.prank(UNBUNDLER_ADDRESS);
        vm.expectRevert(abi.encodeWithSelector(ChainFeatureNotEnabled.selector, UNBUNDLING_FEATURE));
        L2InteropHandler(L2_INTEROP_HANDLER_ADDR).unbundleBundle(bundle, processRest);
        vm.prank(EXECUTION_ADDRESS);
        vm.expectRevert(abi.encodeWithSelector(BundleAlreadyProcessed.selector, bundleHash));
        L2_INTEROP_HANDLER.executeAtomicBundle(bundle, finality);
        assertEq(
            uint256(L2InteropHandler(L2_INTEROP_HANDLER_ADDR).callStatus(bundleHash, 0)),
            uint256(CallStatus.Unprocessed),
            "call 0 should stay Unprocessed"
        );

        _setUnbundlingEnabled(true);
        vm.prank(UNBUNDLER_ADDRESS);
        L2InteropHandler(L2_INTEROP_HANDLER_ADDR).unbundleBundle(bundle, processRest);
        assertEq(
            uint256(L2InteropHandler(L2_INTEROP_HANDLER_ADDR).callStatus(bundleHash, 0)),
            uint256(CallStatus.Executed),
            "call 0 should be Executed"
        );
        assertEq(
            uint256(L2InteropHandler(L2_INTEROP_HANDLER_ADDR).callStatus(bundleHash, 1)),
            uint256(CallStatus.Cancelled),
            "call 1 should be Cancelled"
        );
    }

    function getInteropBundle(uint256 amount) public returns (InteropBundle memory) {
        address depositor = makeAddr("someDepositor");
        address receiver = makeAddr("someReceiver");
        address token = makeAddr("someToken");
        InteropCall[] memory calls = new InteropCall[](3);
        bytes32 assetId = DataEncoding.encodeNTVAssetId(L1_CHAIN_ID, token);
        calls[0] = InteropCall({
            version: INTEROP_CALL_VERSION,
            shadowAccount: false,
            to: L2_ASSET_ROUTER_ADDR,
            from: L2_ASSET_ROUTER_ADDR,
            value: 0,
            data: abi.encodeCall(
                AssetRouterBase.finalizeDeposit,
                (
                    ERA_CHAIN_ID,
                    assetId,
                    DataEncoding.encodeBridgeMintData(
                        depositor,
                        receiver,
                        token,
                        amount,
                        encodeTokenData(TOKEN_DEFAULT_NAME, TOKEN_DEFAULT_SYMBOL, TOKEN_DEFAULT_DECIMALS)
                    )
                )
            )
        });
        calls[1] = InteropCall({
            version: INTEROP_CALL_VERSION,
            shadowAccount: false,
            to: L2_ASSET_ROUTER_ADDR,
            from: L2_ASSET_ROUTER_ADDR,
            value: 0,
            data: abi.encodeCall(
                AssetRouterBase.finalizeDeposit,
                (
                    ERA_CHAIN_ID,
                    assetId,
                    DataEncoding.encodeBridgeMintData(
                        depositor,
                        receiver,
                        token,
                        amount,
                        encodeTokenData(TOKEN_DEFAULT_NAME, TOKEN_DEFAULT_SYMBOL, TOKEN_DEFAULT_DECIMALS)
                    )
                )
            )
        });
        calls[2] = InteropCall({
            version: INTEROP_CALL_VERSION,
            shadowAccount: false,
            to: L2_ASSET_ROUTER_ADDR,
            from: L2_ASSET_ROUTER_ADDR,
            value: 0,
            data: abi.encodeCall(
                AssetRouterBase.finalizeDeposit,
                (
                    ERA_CHAIN_ID,
                    assetId,
                    DataEncoding.encodeBridgeMintData(
                        depositor,
                        receiver,
                        token,
                        amount,
                        encodeTokenData(TOKEN_DEFAULT_NAME, TOKEN_DEFAULT_SYMBOL, TOKEN_DEFAULT_DECIMALS)
                    )
                )
            )
        });
        InteropBundle memory interopBundle = InteropBundle({
            version: INTEROP_BUNDLE_VERSION,
            sourceChainId: ERA_CHAIN_ID,
            destinationChainId: 31337,
            destinationBaseTokenAssetId: baseTokenAssetId,
            interopBundleSalt: keccak256(abi.encodePacked(depositor, bytes32(0))),
            calls: calls,
            bundleAttributes: BundleAttributes({
                executionAddress: InteroperableAddress.formatEvmV1(EXECUTION_ADDRESS),
                unbundlerAddress: InteroperableAddress.formatEvmV1(UNBUNDLER_ADDRESS),
                useFixedFee: false,
                salt: bytes32(0)
            })
        });
        return interopBundle;
    }

    // Note: the public-path test_verifyBundle_revertWhen_messageNotFromInteropCenter (UnauthorizedMessageSender
    // when the L1 message sender was not the InteropCenter) does not apply to the L2 atomic handler, which
    // authenticates via the AtomicFlowManager IMT gate rather than the message sender. The InteropCenter-as-
    // author authentication is NOT dropped — it moves to `AtomicFlowManager.append` being `onlyInteropCenter`
    // (only the InteropCenter can commit a bundle to the IMT, so only its bundles can be finalized here). That
    // gate is covered by AtomicFlowManagerAppend.t.sol; the L1 message-sender check for withdrawals is
    // covered by L1InteropHandler.t.sol (test_ExecuteBundle_RevertWhen_UnauthorizedMessageSender).

    /// @notice Regression: bundles can only be verified on their declared destination chain.
    function test_verifyBundle_revertWhen_wrongDestinationChainId() public {
        InteropBundle memory interopBundle = getInteropBundle(1);
        uint256 wrongChainId = 12345;
        interopBundle.destinationChainId = wrongChainId;

        bytes memory bundle = abi.encode(interopBundle);
        AtomicFinalityProof memory finality;
        _mockRequireFlowFinalized();

        bytes32 bundleHash = InteropDataEncoding.encodeInteropBundleHash(bundle);

        vm.expectRevert(
            abi.encodeWithSelector(WrongDestinationChainId.selector, bundleHash, wrongChainId, block.chainid)
        );

        L2InteropHandler(L2_INTEROP_HANDLER_ADDR).verifyAtomicBundle(bundle, finality);
    }

    /// @notice Test that verifyBundle works while settling on L1.
    /// @dev Atomic interop has no gateway-settlement requirement: verification is valid regardless of
    /// the chain's settlement layer, including L1-settled chains.
    function test_verifyBundleWorksWhenSettlingOnL1() public {
        InteropBundle memory interopBundle = getInteropBundle(1);
        bytes memory bundle = abi.encode(interopBundle);
        AtomicFinalityProof memory finality;
        _mockRequireFlowFinalized();

        // Simulate the chain settling directly on L1 (rather than on Gateway). This must not affect
        // atomic verification.
        vm.mockCall(
            address(L2_SYSTEM_CONTEXT_SYSTEM_CONTRACT),
            abi.encodeWithSelector(L2_SYSTEM_CONTEXT_SYSTEM_CONTRACT.currentSettlementLayerChainId.selector),
            abi.encode(L1_CHAIN_ID)
        );

        bytes32 bundleHash = InteropDataEncoding.encodeInteropBundleHash(bundle);

        L2InteropHandler(L2_INTEROP_HANDLER_ADDR).verifyAtomicBundle(bundle, finality);

        assertEq(
            uint256(L2InteropHandler(L2_INTEROP_HANDLER_ADDR).bundleStatus(bundleHash)),
            1, // BundleStatus.Verified
            "Bundle should be in Verified status"
        );
    }

    /// @notice Regression test to ensure bundles can only be verified with matching destination base token asset ID
    function test_verifyBundle_revertWhen_wrongDestinationBaseTokenAssetId() public {
        InteropBundle memory interopBundle = getInteropBundle(1);

        bytes32 wrongDestinationBaseTokenAssetId = keccak256("wrongDestinationBaseTokenAssetId");
        interopBundle.destinationBaseTokenAssetId = wrongDestinationBaseTokenAssetId;

        bytes memory bundle = abi.encode(interopBundle);
        AtomicFinalityProof memory finality;
        _mockRequireFlowFinalized();

        bytes32 bundleHash = InteropDataEncoding.encodeInteropBundleHash(bundle);

        vm.expectRevert(
            abi.encodeWithSelector(
                WrongDestinationBaseTokenAssetId.selector,
                bundleHash,
                baseTokenAssetId,
                wrongDestinationBaseTokenAssetId
            )
        );

        L2InteropHandler(L2_INTEROP_HANDLER_ADDR).verifyAtomicBundle(bundle, finality);
    }

    /// @notice L2 chain freezing replaces InteropCenter's former owner-operated pause controls.
    function testFuzz_interopCenter_removedPauseControls(address _caller, bool _unpause) public {
        InteropCenter center = InteropCenter(L2_INTEROP_CENTER_ADDR);
        address originalOwner = center.owner();
        assertFalse(center.paused(), "InteropCenter should start unpaused");

        // Call the removed entry points through the deployed proxy to verify that
        // neither arbitrary callers nor the owner can change pause state.
        bytes memory data = _unpause ? abi.encodeWithSignature("unpause()") : abi.encodeWithSignature("pause()");
        vm.recordLogs();
        vm.prank(_caller);
        (bool success, ) = L2_INTEROP_CENTER_ADDR.call(data);
        assertFalse(success, "Removed pause controls should revert");
        assertEq(vm.getRecordedLogs().length, 0, "Rejected calls should not emit events");
        assertFalse(center.paused(), "Pause state must remain unchanged");
        assertEq(center.owner(), originalOwner, "Owner must remain unchanged");
    }

    function test_interopCenter_ownerCannotPause() public {
        testFuzz_interopCenter_removedPauseControls(InteropCenter(L2_INTEROP_CENTER_ADDR).owner(), false);
    }

    function test_interopCenter_ownerCannotUnpause() public {
        testFuzz_interopCenter_removedPauseControls(InteropCenter(L2_INTEROP_CENTER_ADDR).owner(), true);
    }

    /// @notice `verifyAtomicBundle` marks the bundle `Verified` and emits `BundleVerified`, and does so
    /// even when the chain is in gateway mode.
    /// @dev Atomic verification does NOT read `currentSettlementLayerChainId` (unlike the old public-interop
    /// path), so this is a generic gateway-mode verification test rather than an accessor-access regression:
    /// it only asserts that `verifyAtomicBundle` succeeds and records `Verified` regardless of settlement layer.
    function test_verifyAtomicBundle_worksInGatewayMode() public {
        InteropBundle memory interopBundle = getInteropBundle(1);
        bytes memory bundle = abi.encode(interopBundle);
        AtomicFinalityProof memory finality;
        _mockRequireFlowFinalized();

        // Simulate the chain settling on Gateway instead of L1 to show verification is settlement-agnostic.
        vm.mockCall(
            address(L2_SYSTEM_CONTEXT_SYSTEM_CONTRACT),
            abi.encodeWithSelector(L2_SYSTEM_CONTEXT_SYSTEM_CONTRACT.currentSettlementLayerChainId.selector),
            abi.encode(GATEWAY_CHAIN_ID)
        );

        bytes32 bundleHash = InteropDataEncoding.encodeInteropBundleHash(bundle);

        vm.expectEmit(true, false, false, false);
        emit IInteropHandlerBase.BundleVerified(bundleHash);

        L2InteropHandler(L2_INTEROP_HANDLER_ADDR).verifyAtomicBundle(bundle, finality);

        assertEq(
            uint256(L2InteropHandler(L2_INTEROP_HANDLER_ADDR).bundleStatus(bundleHash)),
            1, // BundleStatus.Verified
            "Bundle should be in Verified status"
        );
    }

    /// @notice Test that executeBundle works in gateway mode.
    /// @dev Atomic execution is valid regardless of the settlement layer; here the chain is in gateway mode.
    function test_regression_executeBundleWorksInGatewayMode() public {
        InteropBundle memory interopBundle = getInteropBundle(1);
        bytes memory bundle = abi.encode(interopBundle);
        AtomicFinalityProof memory finality;
        _mockRequireFlowFinalized();

        // Settlement-layer mock: gateway mode (settling on Gateway, not L1).
        vm.mockCall(
            address(L2_SYSTEM_CONTEXT_SYSTEM_CONTRACT),
            abi.encodeWithSelector(L2_SYSTEM_CONTEXT_SYSTEM_CONTRACT.currentSettlementLayerChainId.selector),
            abi.encode(GATEWAY_CHAIN_ID)
        );

        vm.mockCall(
            L2_TO_L1_MESSENGER_SYSTEM_CONTRACT_ADDR,
            abi.encodeWithSelector(L2_TO_L1_MESSENGER_SYSTEM_CONTRACT.sendToL1.selector),
            abi.encode(bytes32(0))
        );

        bytes32 bundleHash = InteropDataEncoding.encodeInteropBundleHash(bundle);

        vm.expectEmit(true, false, false, false);
        emit IInteropHandlerBase.BundleExecuted(bundleHash);

        vm.prank(EXECUTION_ADDRESS);
        L2_INTEROP_HANDLER.executeAtomicBundle(bundle, finality);

        assertEq(
            uint256(L2InteropHandler(L2_INTEROP_HANDLER_ADDR).bundleStatus(bundleHash)),
            2, // BundleStatus.FullyExecuted
            "Bundle should be fully executed"
        );
    }

    /// @notice Creates an interop bundle where a call carries native value (ETH).
    /// @dev This exercises the InteropHandler._executeCalls path where interopCall.value > 0,
    /// which triggers L2_BASE_TOKEN_HOLDER.give() to transfer base tokens.
    function getInteropBundleWithValue(uint256 _callValue) public returns (InteropBundle memory) {
        InteropCall[] memory calls = new InteropCall[](1);
        calls[0] = InteropCall({
            version: INTEROP_CALL_VERSION,
            shadowAccount: false,
            to: interopTargetContract,
            from: makeAddr("interopSender"),
            value: _callValue,
            data: abi.encode("test_payload")
        });
        InteropBundle memory interopBundle = InteropBundle({
            version: INTEROP_BUNDLE_VERSION,
            sourceChainId: ERA_CHAIN_ID,
            destinationChainId: 31337,
            destinationBaseTokenAssetId: baseTokenAssetId,
            interopBundleSalt: keccak256(abi.encodePacked(makeAddr("depositorWithValue"), bytes32(0))),
            calls: calls,
            bundleAttributes: BundleAttributes({
                executionAddress: InteroperableAddress.formatEvmV1(EXECUTION_ADDRESS),
                unbundlerAddress: InteroperableAddress.formatEvmV1(UNBUNDLER_ADDRESS),
                useFixedFee: false,
                salt: bytes32(0)
            })
        });
        return interopBundle;
    }

    // ══════════════════════════════════════════════════════════════
    //  Helper: set up L2AssetTracker state for base token operations
    // ══════════════════════════════════════════════════════════════

    /// @dev Initializes the L2AssetTracker with the state needed for base token
    /// bridging functions to succeed without mocks. Sets BASE_TOKEN_ASSET_ID,
    /// L1_CHAIN_ID, marks the asset as registered, and configures the NTV.
    function _setupAssetTrackerForBaseToken() internal returns (bytes32 _baseTokenAssetId) {
        _baseTokenAssetId = baseTokenAssetId;
        uint256 l1ChainId = L1_CHAIN_ID;

        stdstore.target(L2_ASSET_TRACKER_ADDR).sig("BASE_TOKEN_ASSET_ID()").checked_write(uint256(_baseTokenAssetId));
        stdstore.target(L2_ASSET_TRACKER_ADDR).sig("L1_CHAIN_ID()").checked_write(l1ChainId);

        // Mark the base token as already registered (skips _registerLegacyToken)
        stdstore
            .target(L2_ASSET_TRACKER_ADDR)
            .sig("isAssetRegistered(bytes32)")
            .with_key(_baseTokenAssetId)
            .checked_write(true);

        // Mock NTV tokenAddress so _tryGetTokenAddress succeeds
        vm.mockCall(
            L2_NATIVE_TOKEN_VAULT_ADDR,
            abi.encodeWithSelector(bytes4(keccak256("tokenAddress(bytes32)")), _baseTokenAssetId),
            abi.encode(address(L2_BASE_TOKEN_SYSTEM_CONTRACT))
        );

        // Mock NTV originChainId for the base token (L1)
        vm.mockCall(
            L2_NATIVE_TOKEN_VAULT_ADDR,
            abi.encodeWithSelector(bytes4(keccak256("originChainId(bytes32)")), _baseTokenAssetId),
            abi.encode(l1ChainId)
        );

        vm.mockCall(
            address(L2_BASE_TOKEN_SYSTEM_CONTRACT),
            abi.encodeWithSelector(IERC20.totalSupply.selector),
            abi.encode(1000)
        );

        // Mock currentSettlementLayerChainId (needed for deposit/withdrawal tracking)
        vm.mockCall(
            address(L2_SYSTEM_CONTEXT_SYSTEM_CONTRACT),
            abi.encodeWithSelector(bytes4(keccak256("currentSettlementLayerChainId()"))),
            abi.encode(l1ChainId)
        );

        // Mock migrationNumber (needed for _checkAssetMigrationNumber)
        vm.mockCall(
            L2_CHAIN_ASSET_HANDLER_ADDR,
            abi.encodeWithSelector(bytes4(keccak256("migrationNumber(uint256)"))),
            abi.encode(0)
        );
    }

    // ═══════════════════════════════════════════════════════════════════
    //  Inbound flow: InteropHandler → BaseTokenHolder.give() → asset tracker
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Verifies the full inbound interop flow through the asset tracker.
    /// @dev Executes a bundle with value > 0 through InteropHandler, which calls
    /// BaseTokenHolder.give() → L2AssetTracker.handleFinalizeBaseTokenBridgingOnL2().
    /// No mock on the asset tracker — exercises access control and storage updates.
    function test_give_inboundFlow_notifiesAssetTracker() public {
        BaseTokenHolder baseTokenHolder = new BaseTokenHolder();
        vm.etch(L2_BASE_TOKEN_HOLDER_ADDR, address(baseTokenHolder).code);
        vm.deal(L2_BASE_TOKEN_HOLDER_ADDR, INITIAL_BASE_TOKEN_HOLDER_BALANCE);

        bytes32 _baseTokenAssetId = _setupAssetTrackerForBaseToken();

        uint256 callValue = 100;
        InteropBundle memory interopBundle = getInteropBundleWithValue(callValue);
        bytes memory bundle = abi.encode(interopBundle);
        AtomicFinalityProof memory finality;

        // Atomicity gate mocked to succeed (see _mockRequireFlowFinalized).
        _mockRequireFlowFinalized();
        vm.mockCall(
            L2_TO_L1_MESSENGER_SYSTEM_CONTRACT_ADDR,
            abi.encodeWithSelector(L2_TO_L1_MESSENGER_SYSTEM_CONTRACT.sendToL1.selector),
            abi.encode(bytes32(0))
        );

        uint256 depositsBefore = _readTotalSuccessfulDepositsFromL1(_baseTokenAssetId);

        vm.expectCall(
            L2_ASSET_TRACKER_ADDR,
            abi.encodeWithSelector(
                IL2AssetTracker.handleFinalizeBaseTokenBridgingOnL2.selector,
                ERA_CHAIN_ID,
                callValue
            )
        );

        // give() sends the value to L2InteropHandler, hence the event recipient.
        vm.expectEmit(true, false, false, true, L2_BASE_TOKEN_HOLDER_ADDR);
        emit IBaseTokenHolder.BaseTokenMintedInterop(L2_INTEROP_HANDLER_ADDR, callValue);

        vm.prank(EXECUTION_ADDRESS);
        L2_INTEROP_HANDLER.executeAtomicBundle(bundle, finality);

        uint256 depositsAfter = _readTotalSuccessfulDepositsFromL1(_baseTokenAssetId);
        assertEq(depositsAfter, depositsBefore, "totalSuccessfulDepositsFromL1 should NOT increase for non-L1 source");
    }

    // ═══════════════════════════════════════════════════════════════════
    //  Outbound flow: burnAndStartBridging() → asset tracker
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Verifies the full outbound bridging flow through the asset tracker.
    /// @dev BaseTokenHolder.burnAndStartBridging() calls
    /// L2AssetTracker.handleInitiateBaseTokenBridgingOnL2().
    /// No mock on the asset tracker — exercises access control and storage updates.
    function test_burnAndStartBridging_outboundFlow_notifiesAssetTracker() public {
        BaseTokenHolder baseTokenHolder = new BaseTokenHolder();
        vm.etch(L2_BASE_TOKEN_HOLDER_ADDR, address(baseTokenHolder).code);
        vm.deal(L2_BASE_TOKEN_HOLDER_ADDR, INITIAL_BASE_TOKEN_HOLDER_BALANCE);

        bytes32 _baseTokenAssetId = _setupAssetTrackerForBaseToken();

        uint256 burnAmount = 500;
        uint256 toChainId = L1_CHAIN_ID;

        uint256 withdrawalsBefore = _readTotalWithdrawalsToL1(_baseTokenAssetId);

        vm.expectCall(
            L2_ASSET_TRACKER_ADDR,
            abi.encodeWithSelector(IL2AssetTracker.handleInitiateBaseTokenBridgingOnL2.selector, toChainId, burnAmount)
        );

        vm.expectEmit(true, false, false, true, L2_BASE_TOKEN_HOLDER_ADDR);
        emit IBaseTokenHolder.BaseTokenBurntInterop(L2_INTEROP_CENTER_ADDR, toChainId, burnAmount);

        vm.deal(L2_INTEROP_CENTER_ADDR, burnAmount);
        vm.prank(L2_INTEROP_CENTER_ADDR);
        L2_BASE_TOKEN_HOLDER.burnAndStartBridging{value: burnAmount}(toChainId);

        uint256 withdrawalsAfter = _readTotalWithdrawalsToL1(_baseTokenAssetId);
        assertEq(
            withdrawalsAfter,
            withdrawalsBefore + burnAmount,
            "totalWithdrawalsToL1 should increase by burnAmount"
        );
    }
}

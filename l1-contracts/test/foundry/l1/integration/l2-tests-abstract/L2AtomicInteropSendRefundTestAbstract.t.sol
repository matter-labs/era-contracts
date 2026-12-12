// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {Vm} from "forge-std/Vm.sol";
import {AtomicFlowFixtures} from "../../unit/concrete/atomic-interop/AtomicFlowFixtures.sol";

import {L2InteropTestUtils} from "./L2InteropTestUtils.sol";
import {AtomicInteropProofBuilder} from "../../unit/concrete/atomic-interop/AtomicInteropProofBuilder.sol";
import {InteropLibrary} from "deploy-scripts/InteropLibrary.sol";

import {AtomicFlowManager} from "contracts/atomic-interop/AtomicFlowManager.sol";
import {IAtomicFlowManager} from "contracts/atomic-interop/IAtomicFlowManager.sol";
import {L2InteropCommitmentTree} from "contracts/atomic-interop/L2InteropCommitmentTree.sol";
import {AtomicFlow, AtomicFlowPreimage, ImtProof, LegState} from "contracts/atomic-interop/IAtomicInterop.sol";
import {
    ManagerBundleNotInFlow,
    ManagerLegNotRevertable,
    ManagerLegChainNotAllowed
} from "contracts/atomic-interop/AtomicInteropErrors.sol";
import {IERC7786GatewaySource} from "contracts/interop/IERC7786GatewaySource.sol";
import {IERC7786Attributes} from "contracts/interop/IERC7786Attributes.sol";
import {InteropBundle, InteropCallStarter} from "contracts/common/Messaging.sol";
import {InteropPreviewHash, PreviewHashFromIndirectCall} from "contracts/interop/InteropErrors.sol";
import {IL2CrossChainSender} from "contracts/bridge/interfaces/IL2CrossChainSender.sol";
import {InteroperableAddress} from "contracts/vendor/draft-InteroperableAddress.sol";
import {
    L2_ASSET_ROUTER_ADDR,
    L2_ATOMIC_FLOW_MANAGER_ADDR,
    L2_BASE_TOKEN_HOLDER_ADDR,
    L2_INTEROP_COMMITMENT_TREE_ADDR
} from "contracts/common/l2-helpers/L2ContractAddresses.sol";
import {L2_NATIVE_TOKEN_VAULT} from "contracts/common/l2-helpers/L2ContractInterfaces.sol";
import {SERVICE_TRANSACTION_SENDER} from "contracts/common/Config.sol";
import {INativeTokenVaultBase} from "contracts/bridge/ntv/INativeTokenVaultBase.sol";
import {BaseTokenHolder} from "contracts/l2-system/BaseTokenHolder.sol";
import {IBaseTokenHolder} from "contracts/l2-system/interfaces/IBaseTokenHolder.sol";
import {IERC20} from "@openzeppelin/contracts-v4/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts-v4/token/ERC20/ERC20.sol";

/// @notice Minimal depositor for direct native-value legs. The timeout refund is pushed back as a raw ETH
/// transfer (`BaseTokenHolder.recoverBaseToken` -> `Address.sendValue`), so the depositor must be able to
/// receive ETH — the foundry test contract itself has no `receive`.
contract AtomicValueDepositor {
    receive() external payable {}
}

/// @notice L2-native token that runs its own code in `transferFrom`, as an ERC-777 `tokensToSend` hook does,
/// and reverts there with whatever data it was given.
contract RevertingTransferToken is ERC20 {
    bytes internal revertData;

    constructor() ERC20("Reverting", "REV") {}

    function setRevertData(bytes calldata _revertData) external {
        revertData = _revertData;
    }

    function transferFrom(address, address, uint256) public view override returns (bool) {
        bytes memory data = revertData;
        assembly {
            revert(add(data, 0x20), mload(data))
        }
    }
}

/// @notice Malicious recovery collaborator for the reentrancy regression test: when the base-token refund
/// lands in `receive()` — mid `claimRefund`, during `BaseTokenHolder.recoverBaseToken`'s ETH push — it
/// re-enters `claimRefund` for the SAME leg once and records what the nested claim observed. The nested
/// call is a low-level `.call` so its (expected) revert does not disturb the outer refund.
contract ReentrantRefundClaimer {
    bytes32 internal flowId;
    bytes32 internal bundleHash;
    bytes internal bundleBytes;
    bool internal armed;

    bool public reentryAttempted;
    bool public reentrySucceeded;
    bytes public reentryRevertData;
    LegState public legStateSeenDuringRecovery;

    function arm(bytes32 _flowId, bytes32 _bundleHash, bytes calldata _bundleBytes) external {
        flowId = _flowId;
        bundleHash = _bundleHash;
        bundleBytes = _bundleBytes;
        armed = true;
    }

    receive() external payable {
        if (!armed || reentryAttempted) {
            return;
        }
        reentryAttempted = true;
        legStateSeenDuringRecovery = IAtomicFlowManager(L2_ATOMIC_FLOW_MANAGER_ADDR).legState(flowId, bundleHash);
        // solhint-disable-next-line avoid-low-level-calls
        (bool ok, bytes memory ret) = L2_ATOMIC_FLOW_MANAGER_ADDR.call(
            abi.encodeCall(IAtomicFlowManager.claimRefund, (flowId, bundleBytes))
        );
        reentrySucceeded = ok;
        reentryRevertData = ret;
    }
}

/// @notice Atomic interop exercised through the REAL send entry point: `InteropCenter.sendBundle` with
/// the `atomicBundle` attribute drives a real `L2AssetRouter.initiateIndirectCall` burn and a real
/// `AtomicFlowManager.append` (-> `L2InteropCommitmentTree.insert` once this chain's steps are complete), and the
/// timeout path recovers the
/// burn through the real `authorizeRefund` -> `claimRefund` -> `L2AssetRouter.recoverAtomicCall` ->
/// NTV re-mint chain. Everything runs on the shared L2-in-L1-context deployment (real InteropCenter,
/// AssetRouter, NTV, Bridgehub registry and bridged token). Nothing on the proof path is mocked: the
/// timeout absence proofs are aggregated into a real {L1MessageRoot}, imported into the real
/// {L2InteropRootStorage}, and authenticated through the real {L2MessageVerification} (the invalid
/// remote leg's source is a genuinely-remote chain, so — unlike the chain-id-switching execute
/// abstract — it can be aggregated end-to-end; see {AtomicInteropProofBuilder._realTimeoutBeginProof}).
///
/// Covered flows (complementing the send-time edge cases unit-tested in `AtomicFlowManagerAppend.t.sol`):
///   1. A user sends an atomic leg whose preimage pairs it with an INVALID remote leg
///      (`keccak256("invalid")` — a bundle hash the remote chain will never commit). The send itself
///      succeeds (the preimage is well-formed and contains the local bundle), the funds burn, and the
///      user then recovers them via the timeout path: the remote chain's participation is proven absent
///      from its IMT after the deadline, and `claimRefund` re-mints the burned tokens.
///   2. A preimage that does NOT contain the sent bundle reverts the whole `sendBundle` — including
///      the already-performed burn — leaving the sender's balance untouched.
///   3. A DIRECT native-value leg to a SAME-base destination: the value is escrowed in the real
///      {BaseTokenHolder} at send, and the timeout refund releases the escrow back to the depositor
///      (`claimRefund` -> asset router -> NTV -> `BaseTokenHolder.recoverBaseToken`).
///   4. A DIRECT value leg to a DIFFERENT-base destination: the destination's base token (a bridged ERC20
///      here) is burned from the depositor at send, and the timeout refund re-mints it through the generic
///      failed-transfer branch of `L2NativeTokenVault._disburseFailedTransfer`.
///   5. Reentrancy: a malicious depositor re-entering `claimRefund` from the recovery ETH push is rejected
///      by the CEI leg-state machine (no `nonReentrant` guard exists by design).
///
/// L1-context wrapper only (the canonical-address `deployCodeTo`/`vm.etch` setup does not compile
/// under zkFoundry); the send + timeout-refund flow also runs on a local node in the anvil-interop
/// `13-imt-atomic-swap` spec.
abstract contract L2AtomicInteropSendRefundTestAbstract is L2InteropTestUtils, AtomicInteropProofBuilder {
    /// @dev A remote-leg bundle hash no chain will ever commit.
    bytes32 internal constant INVALID_REMOTE_LEG = keccak256("invalid");
    /// @dev Native base-token value carried by the same-base direct value legs.
    uint256 internal constant NATIVE_VALUE_LEG_AMOUNT = 3 ether;
    /// @dev Value of the different-base direct value leg, denominated in the destination chain's base token
    /// (held here as a bridged ERC20). Small because the harness mints 100000 units of that token.
    uint256 internal constant BRIDGED_VALUE_LEG_AMOUNT = 100;
    /// @dev Destination chain whose base token differs from this chain's. Chain ids 10 (L1), 270 (era),
    /// 271 (default destination), 300 (mint) and 506 (gateway) are taken by the shared harness.
    uint256 internal constant DIFFERENT_BASE_DEST_CHAIN_ID = 373;
    /// @dev The invalid remote leg's real begin-branch absence proof, built once by
    /// {_authorizeRefundForInvalidRemoteLeg} and reused by the idempotency tests so the remote source
    /// chain is aggregated into the MessageRoot exactly once (the shared builder explicitly rejects a
    /// second post-genesis batch because its live-tree proof path covers only the first one).
    ImtProof internal _invalidRemoteAbsence;

    /// @dev Deploys the atomic predeploys (not part of the shared L2-in-L1 deployer) and the proof fixtures.
    /// Called at the start of each test rather than in `setUp` to stay independent of the deployer's setUp chain.
    /// @dev These refund tests exercise the REAL append/finalize/refund logic, so the shared deployer's
    /// void mock of `AtomicFlowManager.append`/`requireFlowFinalized` (installed in its `setUp`) is disabled
    /// here via the {_mockAtomicFlowManager} override; the real contracts are deployed below.
    function _mockAtomicFlowManager() internal virtual override {}

    function _setUpAtomicStack() internal {
        _deployAtomicPredeploys(L1_CHAIN_ID, true);
        // Proof fixtures from the builder: `tree` below acts as the REMOTE chain's IMT oracle (only
        // its genesis head leaf — the invalid leg is never committed there), plus the real
        // L2InteropRootStorage etched at its canonical address for the timeout clock, and a real
        // {L1MessageRoot} aggregation oracle. Align the oracle's settlement layer with this harness's
        // `L1_CHAIN_ID` so real proofs bake / import under the same SL the flows declare.
        _setUpAtomicFixtures();
        builderSlChainId = L1_CHAIN_ID;
    }

    /// @dev Single indirect asset-router call that burns `_amount` of `_l2Token` from the sender.

    /// @dev Predicts the bundle hash the atomic send will produce, via the `previewBundleHash` quoter with
    /// the same calls and salt (the atomic metadata is not part of the bundle, so the hash is identical).
    /// This is the foundry equivalent of the off-chain static `previewBundleHash` preview users do — and,
    /// unlike a real send, it does not require the atomic path (a non-atomic L2->L2 send is unsupported).
    function _predictBundleHash(
        InteropCallStarter[] memory _calls,
        bytes32 _salt
    ) internal returns (bytes32 predicted) {
        return _predictBundleHashFor(address(this), destinationChainId, _calls, _salt);
    }

    /// @dev Sender- and destination-parameterized preview: the salt derivation and each direct call's
    /// `from` depend on the previewing sender, so flows sent by a depositor contract must preview AS it.
    function _predictBundleHashFor(
        address _sender,
        uint256 _destinationChainId,
        InteropCallStarter[] memory _calls,
        bytes32 _salt
    ) internal returns (bytes32 predicted) {
        bytes[] memory attrs = new bytes[](1);
        attrs[0] = abi.encodeCall(IERC7786Attributes.interopBundleSalt, (_salt));
        // `previewBundleHash` runs the real assembly (including the burning indirect call) but ALWAYS
        // reverts with `InteropPreviewHash(bytes32)`, unwinding the burn — read the hash out of the revert.
        predicted = _decodePreviewHash(
            _sender,
            abi.encodeCall(
                l2InteropCenter.previewBundleHash,
                (InteroperableAddress.formatEvmV1(_destinationChainId), _calls, attrs)
            )
        );
    }

    /// @dev Two-leg preimage: the local leg from this chain to `_localLegDestination`, and `INVALID_REMOTE_LEG`
    /// from the destination chain back to this one, so neither chain ever participates. `missingLegIndex` is
    /// the invalid leg's index; its absence is proven on its source, the destination chain.
    function _preimageWithInvalidRemoteLeg(
        bytes32 _localLeg,
        uint256 _localLegDestination
    ) internal view returns (AtomicFlowPreimage memory preimage, uint256 missingLegIndex) {
        (uint256 localIndex, uint256 remoteIndex) = _localLeg < INVALID_REMOTE_LEG ? (0, 1) : (1, 0);
        bytes32[] memory legs = new bytes32[](2);
        uint256[] memory sources = new uint256[](2);
        uint256[] memory destinations = new uint256[](2);
        (legs[localIndex], legs[remoteIndex]) = (_localLeg, INVALID_REMOTE_LEG);
        (sources[localIndex], destinations[localIndex]) = (block.chainid, _localLegDestination);
        (sources[remoteIndex], destinations[remoteIndex]) = (destinationChainId, block.chainid);
        preimage = AtomicFlowFixtures.nLegPreimage(legs, sources, destinations, DEADLINE, L1_CHAIN_ID);
        missingLegIndex = remoteIndex;
    }

    /// @dev Single-leg preimage: `_leg` from this chain to the destination chain.
    function _singleLegPreimage(bytes32 _leg) internal view returns (AtomicFlowPreimage memory) {
        bytes32[] memory legs = new bytes32[](1);
        uint256[] memory sources = new uint256[](1);
        uint256[] memory destinations = new uint256[](1);
        (legs[0], sources[0], destinations[0]) = (_leg, block.chainid, destinationChainId);
        return AtomicFlowFixtures.nLegPreimage(legs, sources, destinations, DEADLINE, L1_CHAIN_ID);
    }

    function _atomicAttributes(
        AtomicFlowPreimage memory _preimage,
        bytes32 _salt
    ) internal pure returns (bytes[] memory attrs) {
        attrs = new bytes[](2);
        attrs[0] = abi.encodeCall(IERC7786Attributes.interopBundleSalt, (_salt));
        // Low-nullifier index 0: the canonical commitment tree is fresh (genesis head leaf only).
        attrs[1] = abi.encodeCall(IERC7786Attributes.atomicBundle, (_preimage, 0));
    }

    /// @dev Cross-phase context for the send + refund flow (storage rather than locals to stay under
    /// the stack limit; each test overwrites it fully).
    struct FlowCtx {
        address l2Token;
        uint256 balanceBefore;
        bytes32 flowId;
        bytes32 bundleHash;
        uint256 missingLegIndex;
    }
    FlowCtx internal ctx;
    AtomicFlowPreimage internal ctxPreimage;
    /// @dev `abi.encode(InteropBundle)` of the sent bundle, as `claimRefund` consumes it.
    bytes internal ctxBundleBytes;

    /// @notice Atomic send whose preimage pairs the real (burned) local leg with a never-committable remote
    /// leg; after the deadline the missing leg is proven absent and the burn is refunded.
    function test_atomicSend_WithInvalidRemoteLeg_IsRefundableAfterTimeout() public {
        _setUpAtomicStack();
        _sendAtomicLegWithInvalidRemotePeer();
        _authorizeRefundForInvalidRemoteLeg();
        _claimRefundAndAssertRecovery();
    }

    /// @notice Sequential-replay coverage: after a completed `claimRefund`, a second independent claim for
    /// the same leg reverts `ManagerLegNotRevertable` — the burned funds can be recovered at most once.
    /// @dev This test only exercises the sequential (non-nested) case; the nested (reentrant) case — a
    /// malicious recovery collaborator re-entering `claimRefund` mid-recovery — is driven in
    /// {test_claimRefund_reentrantClaimDuringRecovery_blocked}.
    function test_atomicSend_RevertWhen_ClaimedTwice() public {
        _setUpAtomicStack();
        _sendAtomicLegWithInvalidRemotePeer();
        _authorizeRefundForInvalidRemoteLeg();
        _claimRefundAndAssertRecovery();

        AtomicFlowManager manager = AtomicFlowManager(L2_ATOMIC_FLOW_MANAGER_ADDR);
        vm.expectRevert(
            abi.encodeWithSelector(ManagerLegNotRevertable.selector, ctx.flowId, ctx.bundleHash, LegState.Reverted)
        );
        manager.claimRefund(ctx.flowId, ctxBundleBytes);
    }

    /// @notice Regression guard for the preview-drain finding: `previewBundleHash` runs the SAME stateful
    /// assembly as a real send — including the value-burning `initiateIndirectCall` (a real asset-router
    /// `bridgeBurn`) — but ALWAYS reverts with `InteropPreviewHash`, so that burn must be rolled back.
    /// Unlike the Solidity salt-suite preview test (value-less call) and the anvil eth_call preview (where
    /// rollback is free regardless of logic), this drives a REAL burning indirect leg on the real stack and
    /// asserts the caller's token balance is unchanged afterwards.
    function test_previewBundleHash_rollsBackBurningIndirectLeg() public {
        _setUpAtomicStack();
        address l2Token = initializeTokenByDeposit();
        InteropCallStarter[] memory calls = _tokenCallStarter(l2Token, TRANSFER_AMOUNT, makeAddr("atomic recipient"));
        uint256 balanceBefore = IERC20(l2Token).balanceOf(address(this));

        bytes[] memory attrs = new bytes[](1);
        attrs[0] = abi.encodeCall(IERC7786Attributes.interopBundleSalt, (keccak256("preview burn rollback")));

        // Prove the burn path was actually ENTERED: the preview assembly routes the token leg through
        // the asset router's `initiateIndirectCall` (the burn). Without this, an early revert before
        // the burn would pass the rollback assertion vacuously.
        vm.expectCall(L2_ASSET_ROUTER_ADDR, abi.encodeWithSelector(IL2CrossChainSender.initiateIndirectCall.selector));

        // solhint-disable-next-line avoid-low-level-calls
        (bool ok, bytes memory ret) = address(l2InteropCenter).call(
            abi.encodeCall(
                l2InteropCenter.previewBundleHash,
                (InteroperableAddress.formatEvmV1(destinationChainId), calls, attrs)
            )
        );
        assertFalse(ok, "previewBundleHash must revert (quoter pattern)");
        // ...and specifically with `InteropPreviewHash`, not some earlier unrelated revert.
        assertEq(ret.length, 36, "unexpected preview revert reason");
        assertEq(bytes4(ret), InteropPreviewHash.selector, "preview must revert with InteropPreviewHash");
        assertEq(
            IERC20(l2Token).balanceOf(address(this)),
            balanceBefore,
            "the burning indirect leg run during preview must be rolled back by the revert"
        );
    }

    /// @notice The bridged token runs inside the preview's indirect call, so it can revert with a forged
    /// `InteropPreviewHash`. That revert must not reach the caller as the preview's result, while any other
    /// revert from the token still reaches it byte for byte.
    function test_previewBundleHash_RevertWhen_IndirectLegForgesPreviewHash() public {
        RevertingTransferToken token = new RevertingTransferToken();
        L2_NATIVE_TOKEN_VAULT.registerToken(address(token));
        InteropCallStarter[] memory calls = _tokenCallStarter(
            address(token),
            TRANSFER_AMOUNT,
            makeAddr("atomic recipient")
        );
        bytes[] memory attrs = new bytes[](1);
        attrs[0] = abi.encodeCall(IERC7786Attributes.interopBundleSalt, (keccak256("forged preview")));
        bytes memory destination = InteroperableAddress.formatEvmV1(destinationChainId);

        token.setRevertData(abi.encodeWithSelector(InteropPreviewHash.selector, keccak256("forged bundle")));
        vm.expectRevert(PreviewHashFromIndirectCall.selector);
        l2InteropCenter.previewBundleHash(destination, calls, attrs);

        bytes memory otherRevert = abi.encodeWithSignature("Error(string)", "hook refused");
        token.setRevertData(otherRevert);
        vm.expectRevert(otherRevert);
        l2InteropCenter.previewBundleHash(destination, calls, attrs);
    }

    /// @dev Send phase: real burn + leg commit; records everything the refund phases need.
    function _sendAtomicLegWithInvalidRemotePeer() internal {
        AtomicFlowManager manager = AtomicFlowManager(L2_ATOMIC_FLOW_MANAGER_ADDR);
        ctx.l2Token = initializeTokenByDeposit();
        bytes32 salt = keccak256("atomic invalid-remote-leg salt");
        InteropCallStarter[] memory calls = _tokenCallStarter(
            ctx.l2Token,
            TRANSFER_AMOUNT,
            makeAddr("atomic recipient")
        );

        bytes32 predicted = _predictBundleHash(calls, salt);
        (AtomicFlowPreimage memory preimage, uint256 missingLegIndex) = _preimageWithInvalidRemoteLeg(
            predicted,
            destinationChainId
        );
        ctxPreimage = preimage;
        ctx.missingLegIndex = missingLegIndex;
        ctx.flowId = AtomicFlowFixtures.flowId(preimage);
        ctx.balanceBefore = IERC20(ctx.l2Token).balanceOf(address(this));

        vm.recordLogs();
        vm.expectEmit(true, true, true, true, address(manager));
        emit IAtomicFlowManager.FlowLegCommitted(ctx.flowId, predicted);
        ctx.bundleHash = l2InteropCenter.sendBundle(
            InteroperableAddress.formatEvmV1(destinationChainId),
            calls,
            _atomicAttributes(preimage, salt)
        );

        // The full bundle rides in the InteropBundleSent event; `claimRefund` consumes its bytes.
        (, , InteropBundle memory sentBundle) = abi.decode(
            extractFirstBundleFromLogs(vm.getRecordedLogs()),
            (bytes32, bytes32, InteropBundle)
        );
        ctxBundleBytes = abi.encode(sentBundle);

        assertEq(ctx.bundleHash, predicted, "the atomic bundle hash must match the non-atomic prediction");
        assertEq(
            IERC20(ctx.l2Token).balanceOf(address(this)),
            ctx.balanceBefore - TRANSFER_AMOUNT,
            "the deposit must be burned at send"
        );
        assertEq(
            uint256(manager.legState(ctx.flowId, ctx.bundleHash)),
            uint256(LegState.Committed),
            "leg must be Committed after the send"
        );
        assertEq(
            L2InteropCommitmentTree(L2_INTEROP_COMMITMENT_TREE_ADDR).leafCount(),
            1,
            "nothing is inserted while this chain still owes its acceptance of the invalid leg"
        );
    }

    /// @dev Refund-authorization phase: proves the invalid leg's source chain never participated. Uses the
    /// late-batch branch — batch settled after the deadline, anchored on a post-deadline settlement root.
    function _authorizeRefundForInvalidRemoteLeg() internal {
        AtomicFlowManager manager = AtomicFlowManager(L2_ATOMIC_FLOW_MANAGER_ADDR);
        // Real begin-branch absence: the invalid remote leg's source chain is aggregated as a LATE
        // batch into the real {L1MessageRoot}, imported post-deadline into the real interop-root
        // storage, and authenticated through the real {L2MessageVerification} — nothing mocked. Built
        // before `expectEmit` because aggregation + import emit their own events. Stored for reuse by
        // the idempotency tests (the first-post-genesis proof builder rejects a second aggregation).
        ImtProof memory absence = _realTimeoutBeginProof(
            destinationChainId,
            AtomicFlowFixtures.participationValue(ctx.flowId, destinationChainId),
            uint256(DEADLINE) + 1
        );
        _invalidRemoteAbsence = absence;

        vm.expectEmit(true, true, true, true, address(manager));
        emit IAtomicFlowManager.FlowRefundAuthorized(ctx.flowId, ctx.bundleHash);
        manager.authorizeRefund(AtomicFlow({flowId: ctx.flowId, preimage: ctxPreimage}), ctx.missingLegIndex, absence);
        assertEq(
            uint256(manager.legState(ctx.flowId, ctx.bundleHash)),
            uint256(LegState.Revertable),
            "committed local leg must become Revertable"
        );
    }

    /// @dev Claim phase: `claimRefund` reverses the burn through the real asset-router -> NTV re-mint path.
    function _claimRefundAndAssertRecovery() internal {
        AtomicFlowManager manager = AtomicFlowManager(L2_ATOMIC_FLOW_MANAGER_ADDR);
        vm.expectEmit(true, true, true, true, address(manager));
        emit IAtomicFlowManager.FlowRefunded(ctx.flowId, ctx.bundleHash);
        manager.claimRefund(ctx.flowId, ctxBundleBytes);
        assertEq(
            uint256(manager.legState(ctx.flowId, ctx.bundleHash)),
            uint256(LegState.Reverted),
            "refunded leg must end Reverted"
        );
        assertEq(
            IERC20(ctx.l2Token).balanceOf(address(this)),
            ctx.balanceBefore,
            "the burned deposit must be re-minted to the depositor"
        );
    }

    /// @notice A preimage that does not contain the sent bundle reverts the whole `sendBundle`, unwinding the
    /// already-performed burn.
    function test_atomicSend_RevertWhen_BundleNotInPreimage_NothingBurned() public {
        _setUpAtomicStack();
        AtomicFlowManager manager = AtomicFlowManager(L2_ATOMIC_FLOW_MANAGER_ADDR);

        address l2Token = initializeTokenByDeposit();
        uint256 amount = 100;
        bytes32 salt = keccak256("atomic not-in-preimage salt");
        InteropCallStarter[] memory calls = _tokenCallStarter(l2Token, amount, makeAddr("atomic recipient"));

        bytes32 predicted = _predictBundleHash(calls, salt);
        // Well-formed preimage that does not contain the bundle being sent (e.g. a stale prediction).
        AtomicFlowPreimage memory preimage = _singleLegPreimage(INVALID_REMOTE_LEG);

        uint256 balanceBefore = IERC20(l2Token).balanceOf(address(this));

        vm.expectRevert(
            abi.encodeWithSelector(ManagerBundleNotInFlow.selector, AtomicFlowFixtures.flowId(preimage), predicted)
        );
        l2InteropCenter.sendBundle(
            InteroperableAddress.formatEvmV1(destinationChainId),
            calls,
            _atomicAttributes(preimage, salt)
        );

        assertEq(
            IERC20(l2Token).balanceOf(address(this)),
            balanceBefore,
            "the burn must be unwound with the reverted send"
        );
        assertEq(
            uint256(manager.legState(AtomicFlowFixtures.flowId(preimage), predicted)),
            uint256(LegState.Unset),
            "no leg state may exist after the reverted send"
        );
    }

    /*//////////////////////////////////////////////////////////////
                    Direct value legs (reviewer-requested)
    //////////////////////////////////////////////////////////////*/

    /// @dev The shared harness etches a `DummyL2BaseTokenHolder` (accepts burns, but has no
    /// `recoverBaseToken` and never notifies the asset tracker). The value-leg refund flows below end
    /// inside the REAL holder — escrow release plus the tracker reversal hook — so etch the real
    /// {BaseTokenHolder} over it (same pattern as the asset-tracker flow tests in
    /// {L2InteropHandlerTestAbstract}); the harness-seeded escrow balance survives `vm.etch`.
    function _etchRealBaseTokenHolder() internal {
        vm.etch(L2_BASE_TOKEN_HOLDER_ADDR, address(new BaseTokenHolder()).code);
        // The shared deployer's DiamondInit call-mocker (`getExampleChainCommitment`) overrides
        // `NTV.originChainId(baseTokenAssetId)` to `block.chainid`, which would make the asset tracker
        // treat the base token as NATIVE to this chain and hit the chain-balance accounting. The real NTV
        // storage holds L1_CHAIN_ID (a base token is never native to its own L2, an invariant
        // `assertBaseTokenRecoveryIsAccountingNeutral` asserts) — re-mock it back to the real value so the
        // tracker takes the production non-native branches.
        vm.mockCall(
            address(L2_NATIVE_TOKEN_VAULT),
            abi.encodeCall(INativeTokenVaultBase.originChainId, (baseTokenAssetId)),
            abi.encode(L1_CHAIN_ID)
        );
    }

    /// @dev Same-base variant of {_sendAtomicLegWithInvalidRemotePeer}: sends a DIRECT native-value leg
    /// (no token, no indirect call) from `_depositor`, escrowing `NATIVE_VALUE_LEG_AMOUNT` in the real
    /// BaseTokenHolder, and records everything the refund phases need.
    function _sendDirectValueLegWithInvalidRemotePeer(address _depositor) internal {
        AtomicFlowManager manager = AtomicFlowManager(L2_ATOMIC_FLOW_MANAGER_ADDR);
        bytes32 salt = keccak256("atomic direct value leg salt");
        // The destination (`destinationChainId`) is registered in the shared deployer's setUp with this
        // chain's base-token asset id, i.e. it shares this chain's base token, so the library builds the
        // DIRECT value-carrying starter.
        InteropCallStarter[] memory calls = new InteropCallStarter[](1);
        calls[0] = InteropLibrary.buildSendDestinationChainBaseTokenCall(
            destinationChainId,
            makeAddr("value recipient"),
            NATIVE_VALUE_LEG_AMOUNT
        );

        bytes32 predicted = _predictBundleHashFor(_depositor, destinationChainId, calls, salt);
        (AtomicFlowPreimage memory preimage, uint256 missingLegIndex) = _preimageWithInvalidRemoteLeg(
            predicted,
            destinationChainId
        );
        ctxPreimage = preimage;
        ctx.missingLegIndex = missingLegIndex;
        ctx.flowId = AtomicFlowFixtures.flowId(preimage);

        vm.deal(_depositor, NATIVE_VALUE_LEG_AMOUNT);
        uint256 holderBefore = L2_BASE_TOKEN_HOLDER_ADDR.balance;

        // The escrow leg: the collected value must reach the BaseTokenHolder through the outbound
        // bookkeeping entry point, with the original (destination, amount).
        vm.expectCall(
            L2_BASE_TOKEN_HOLDER_ADDR,
            NATIVE_VALUE_LEG_AMOUNT,
            abi.encodeCall(IBaseTokenHolder.burnAndStartBridging, (destinationChainId))
        );
        vm.recordLogs();
        vm.expectEmit(true, true, true, true, address(manager));
        emit IAtomicFlowManager.FlowLegCommitted(ctx.flowId, predicted);
        vm.prank(_depositor);
        ctx.bundleHash = l2InteropCenter.sendBundle{value: NATIVE_VALUE_LEG_AMOUNT}(
            InteroperableAddress.formatEvmV1(destinationChainId),
            calls,
            _atomicAttributes(preimage, salt)
        );

        (, , InteropBundle memory sentBundle) = abi.decode(
            extractFirstBundleFromLogs(vm.getRecordedLogs()),
            (bytes32, bytes32, InteropBundle)
        );
        ctxBundleBytes = abi.encode(sentBundle);

        assertEq(ctx.bundleHash, predicted, "the atomic bundle hash must match the prediction");
        assertEq(_depositor.balance, 0, "the value must be collected from the depositor at send");
        assertEq(
            L2_BASE_TOKEN_HOLDER_ADDR.balance,
            holderBefore + NATIVE_VALUE_LEG_AMOUNT,
            "the collected value must be escrowed in the BaseTokenHolder"
        );
        assertEq(
            uint256(manager.legState(ctx.flowId, ctx.bundleHash)),
            uint256(LegState.Committed),
            "leg must be Committed after the send"
        );
    }

    /// @notice Real-stack SAME-BASE direct value leg refund: the destination chain shares this chain's
    /// base token, so `sendBundle{value: ...}` escrows the value in the REAL {BaseTokenHolder}, and the
    /// timeout refund releases that escrow back to the depositor through the full `claimRefund` ->
    /// asset router -> NTV -> `BaseTokenHolder.recoverBaseToken` chain — the branch the dispatch-only
    /// unit tests ({AtomicFlowManagerRecover.t.sol}) stop short of.
    function test_atomicSend_directValueLeg_sameBase_timeoutRefundsEscrowedValue() public {
        _setUpAtomicStack();
        _etchRealBaseTokenHolder();
        AtomicValueDepositor depositor = new AtomicValueDepositor();
        _sendDirectValueLegWithInvalidRemotePeer(address(depositor));
        _authorizeRefundForInvalidRemoteLeg();

        AtomicFlowManager manager = AtomicFlowManager(L2_ATOMIC_FLOW_MANAGER_ADDR);
        uint256 holderBefore = L2_BASE_TOKEN_HOLDER_ADDR.balance;

        // The recovery must go through the holder with the original (destination, amount), so its
        // accounting-neutrality invariants gate the release of the escrow.
        vm.expectCall(
            L2_BASE_TOKEN_HOLDER_ADDR,
            abi.encodeCall(
                IBaseTokenHolder.recoverBaseToken,
                (address(depositor), NATIVE_VALUE_LEG_AMOUNT, destinationChainId)
            )
        );
        vm.expectEmit(true, false, false, true, L2_BASE_TOKEN_HOLDER_ADDR);
        emit IBaseTokenHolder.BaseTokenRecovered(address(depositor), NATIVE_VALUE_LEG_AMOUNT);
        vm.expectEmit(true, true, true, true, address(manager));
        emit IAtomicFlowManager.FlowRefunded(ctx.flowId, ctx.bundleHash);
        manager.claimRefund(ctx.flowId, ctxBundleBytes);

        assertEq(
            uint256(manager.legState(ctx.flowId, ctx.bundleHash)),
            uint256(LegState.Reverted),
            "refunded leg must end Reverted"
        );
        assertEq(
            address(depositor).balance,
            NATIVE_VALUE_LEG_AMOUNT,
            "the escrowed base-token value must return to the depositor"
        );
        assertEq(
            L2_BASE_TOKEN_HOLDER_ADDR.balance,
            holderBefore - NATIVE_VALUE_LEG_AMOUNT,
            "the escrow must leave the BaseTokenHolder"
        );
    }

    /// @notice Real-stack DIFFERENT-BASE direct value leg refund: the destination chain's base token is a
    /// bridged ERC20 on this chain, so the send collects the value by burning that token from the
    /// depositor (`bridgehubDepositBaseToken`), and the timeout refund re-mints it through the generic
    /// failed-transfer branch of `L2NativeTokenVault._disburseFailedTransfer` — the other side of the
    /// divergence the dispatch-only unit tests stop short of.
    function test_atomicSend_directValueLeg_differentBase_timeoutRemintsBridgedBaseToken() public {
        _setUpAtomicStack();
        address depositor = makeAddr("differentBaseDepositor");
        _sendDifferentBaseValueLegWithInvalidRemotePeer(depositor);
        _authorizeRefundForInvalidRemoteLeg();

        AtomicFlowManager manager = AtomicFlowManager(L2_ATOMIC_FLOW_MANAGER_ADDR);
        vm.expectEmit(true, true, true, true, address(manager));
        emit IAtomicFlowManager.FlowRefunded(ctx.flowId, ctx.bundleHash);
        manager.claimRefund(ctx.flowId, ctxBundleBytes);

        assertEq(
            uint256(manager.legState(ctx.flowId, ctx.bundleHash)),
            uint256(LegState.Reverted),
            "refunded leg must end Reverted"
        );
        assertEq(
            IERC20(ctx.l2Token).balanceOf(depositor),
            BRIDGED_VALUE_LEG_AMOUNT,
            "the burned destination base token must be re-minted to the depositor"
        );
    }

    /// @dev Different-base variant of {_sendAtomicLegWithInvalidRemotePeer}: sends a DIRECT value leg to
    /// `DIFFERENT_BASE_DEST_CHAIN_ID`, whose base token is the harness's bridged L1-origin test token —
    /// burned from `_depositor` at send (`bridgehubDepositBaseToken`) — and records everything the refund
    /// phases need (the token in `ctx.l2Token`).
    function _sendDifferentBaseValueLegWithInvalidRemotePeer(address _depositor) internal {
        AtomicFlowManager manager = AtomicFlowManager(L2_ATOMIC_FLOW_MANAGER_ADDR);
        // The destination's base token, held on this chain as the harness's bridged L1-origin test token.
        ctx.l2Token = initializeTokenByDeposit();
        IERC20(ctx.l2Token).transfer(_depositor, BRIDGED_VALUE_LEG_AMOUNT);

        // Allow the different-base destination through the real registry: the one entry whose base
        // token differs from this chain's.
        bytes32 differentBaseAssetId = L2_NATIVE_TOKEN_VAULT.assetId(ctx.l2Token);
        vm.prank(SERVICE_TRANSACTION_SENDER);
        l2Bridgehub.allowInteropPeer(DIFFERENT_BASE_DEST_CHAIN_ID, differentBaseAssetId);

        // A direct value leg built by hand: `InteropLibrary.buildSendDestinationChainBaseTokenCall` routes
        // different-base transfers indirectly (bridging THIS chain's base token as an asset); here we
        // specifically need a DIRECT call carrying destination-side `value`.
        InteropCallStarter[] memory calls = new InteropCallStarter[](1);
        bytes[] memory callAttributes = new bytes[](1);
        callAttributes[0] = abi.encodeCall(IERC7786Attributes.interopCallValue, (BRIDGED_VALUE_LEG_AMOUNT));
        calls[0] = InteropCallStarter({
            to: InteroperableAddress.formatEvmV1(makeAddr("value recipient")),
            data: hex"",
            callAttributes: callAttributes
        });

        bytes32 salt = keccak256("atomic different-base value leg salt");
        bytes32 predicted = _predictBundleHashFor(_depositor, DIFFERENT_BASE_DEST_CHAIN_ID, calls, salt);
        (AtomicFlowPreimage memory preimage, uint256 missingLegIndex) = _preimageWithInvalidRemoteLeg(
            predicted,
            DIFFERENT_BASE_DEST_CHAIN_ID
        );
        ctxPreimage = preimage;
        ctx.missingLegIndex = missingLegIndex;
        ctx.flowId = AtomicFlowFixtures.flowId(preimage);

        vm.recordLogs();
        vm.expectEmit(true, true, true, true, address(manager));
        emit IAtomicFlowManager.FlowLegCommitted(ctx.flowId, predicted);
        vm.prank(_depositor);
        // No `msg.value`: for a different-base destination the value is collected in the bridged base token.
        ctx.bundleHash = l2InteropCenter.sendBundle(
            InteroperableAddress.formatEvmV1(DIFFERENT_BASE_DEST_CHAIN_ID),
            calls,
            _atomicAttributes(preimage, salt)
        );
        (, , InteropBundle memory sentBundle) = abi.decode(
            extractFirstBundleFromLogs(vm.getRecordedLogs()),
            (bytes32, bytes32, InteropBundle)
        );
        ctxBundleBytes = abi.encode(sentBundle);

        assertEq(ctx.bundleHash, predicted, "the atomic bundle hash must match the prediction");
        assertEq(
            IERC20(ctx.l2Token).balanceOf(_depositor),
            0,
            "the destination base token must be burned from the depositor at send"
        );
        assertEq(
            uint256(manager.legState(ctx.flowId, ctx.bundleHash)),
            uint256(LegState.Committed),
            "leg must be Committed after the send"
        );
    }

    /// @notice Reentrancy regression: `claimRefund` deliberately has no `nonReentrant` guard — safety
    /// rests on CEI (the leg flips to `Reverted` BEFORE the external recovery calls). A malicious
    /// depositor re-entering `claimRefund` from inside the recovery's ETH push must observe the leg
    /// already `Reverted`, have its nested claim rejected, and receive exactly one payout, while the
    /// outer refund completes normally.
    function test_claimRefund_reentrantClaimDuringRecovery_blocked() public {
        _setUpAtomicStack();
        _etchRealBaseTokenHolder();
        ReentrantRefundClaimer depositor = new ReentrantRefundClaimer();
        _sendDirectValueLegWithInvalidRemotePeer(address(depositor));
        _authorizeRefundForInvalidRemoteLeg();
        depositor.arm(ctx.flowId, ctx.bundleHash, ctxBundleBytes);

        AtomicFlowManager manager = AtomicFlowManager(L2_ATOMIC_FLOW_MANAGER_ADDR);
        vm.expectEmit(true, true, true, true, address(manager));
        emit IAtomicFlowManager.FlowRefunded(ctx.flowId, ctx.bundleHash);
        manager.claimRefund(ctx.flowId, ctxBundleBytes);

        assertTrue(
            depositor.reentryAttempted(),
            "the malicious depositor must have re-entered during the recovery ETH push"
        );
        assertEq(
            uint256(depositor.legStateSeenDuringRecovery()),
            uint256(LegState.Reverted),
            "CEI: the leg must already be Reverted when the external recovery call runs"
        );
        assertFalse(depositor.reentrySucceeded(), "the nested claim must revert");
        assertEq(
            depositor.reentryRevertData(),
            abi.encodeWithSelector(ManagerLegNotRevertable.selector, ctx.flowId, ctx.bundleHash, LegState.Reverted),
            "the nested claim must be rejected by the Revertable state check"
        );
        assertEq(address(depositor).balance, NATIVE_VALUE_LEG_AMOUNT, "exactly one recovery payout may occur");
        assertEq(
            uint256(manager.legState(ctx.flowId, ctx.bundleHash)),
            uint256(LegState.Reverted),
            "leg must stay Reverted"
        );
    }

    /// @notice A completed refund cannot be REOPENED: resubmitting the same (still-valid) timeout
    /// proof after authorize -> claim is inert — no authorization event, the leg stays terminal
    /// `Reverted` (not flipped back to `Revertable`), a further claim still reverts, and the balance
    /// is unchanged. Without the Committed-only transition this would re-arm the leg for a second
    /// payout of the same burn.
    function test_authorizeRefund_ResubmittedProofAfterClaimIsInert() public {
        _setUpAtomicStack();
        _sendAtomicLegWithInvalidRemotePeer();
        _authorizeRefundForInvalidRemoteLeg();
        _claimRefundAndAssertRecovery();

        AtomicFlowManager manager = AtomicFlowManager(L2_ATOMIC_FLOW_MANAGER_ADDR);
        uint256 balanceAfterRefund = IERC20(ctx.l2Token).balanceOf(address(this));
        // The same absence proof `_authorizeRefundForInvalidRemoteLeg` used: the invalid remote leg
        // is still absent from its source chain's tree, so the proof itself still verifies.
        ImtProof memory absence = _invalidRemoteAbsence;

        vm.recordLogs();
        manager.authorizeRefund(AtomicFlow({flowId: ctx.flowId, preimage: ctxPreimage}), ctx.missingLegIndex, absence);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; ++i) {
            assertTrue(
                logs[i].topics[0] != IAtomicFlowManager.FlowRefundAuthorized.selector,
                "re-authorization after a completed refund must not emit FlowRefundAuthorized"
            );
        }
        assertEq(
            uint256(manager.legState(ctx.flowId, ctx.bundleHash)),
            uint256(LegState.Reverted),
            "the refunded leg must stay terminal Reverted"
        );

        vm.expectRevert(
            abi.encodeWithSelector(ManagerLegNotRevertable.selector, ctx.flowId, ctx.bundleHash, LegState.Reverted)
        );
        manager.claimRefund(ctx.flowId, ctxBundleBytes);
        assertEq(
            IERC20(ctx.l2Token).balanceOf(address(this)),
            balanceAfterRefund,
            "a reopened claim attempt must not move funds"
        );
    }

    /// @notice The receive filter through the real L2 Bridgehub: an atomic send whose preimage declares a
    /// co-leg on a chain that is not an allowed peer (a phantom chain) reverts the whole send — such a leg
    /// could neither be proven committed nor proven absent, stranding every other leg of the flow.
    function test_atomicSend_RevertWhen_CoLegChainNotAllowed() public {
        _setUpAtomicStack();
        uint256 phantomChainId = 999_999;

        address l2Token = initializeTokenByDeposit();
        bytes32 salt = keccak256("atomic phantom co-leg salt");
        InteropCallStarter[] memory calls = _tokenCallStarter(l2Token, TRANSFER_AMOUNT, makeAddr("atomic recipient"));

        bytes32 predicted = _predictBundleHash(calls, salt);
        (AtomicFlowPreimage memory preimage, uint256 remoteIndex) = _preimageWithInvalidRemoteLeg(
            predicted,
            destinationChainId
        );
        // Redeclare the co-leg's source as a chain id the (real) L2 Bridgehub never allowed as a peer.
        preimage.legSourceChainIds[remoteIndex] = phantomChainId;

        uint256 balanceBefore = IERC20(l2Token).balanceOf(address(this));
        vm.expectRevert(abi.encodeWithSelector(ManagerLegChainNotAllowed.selector, phantomChainId));
        l2InteropCenter.sendBundle(
            InteroperableAddress.formatEvmV1(destinationChainId),
            calls,
            _atomicAttributes(preimage, salt)
        );
        assertEq(
            IERC20(l2Token).balanceOf(address(this)),
            balanceBefore,
            "the burn must be unwound with the rejected send"
        );
    }

    /// @dev previewMessageHash quoter: predicts the bundle hash `sendMessage` will produce for a single
    /// message (atomic metadata is out-of-band, so the preview carries only the salt). Extracted to keep
    /// the caller's stack shallow.
    function _predictMessageHash(
        bytes memory _recipient7930,
        bytes memory _payload,
        bytes32 _salt
    ) internal returns (bytes32 predicted) {
        bytes[] memory previewAttrs = new bytes[](1);
        previewAttrs[0] = abi.encodeCall(IERC7786Attributes.interopBundleSalt, (_salt));
        // The matching `sendMessage` below is unpranked, so preview as this contract.
        predicted = _decodePreviewHash(
            address(this),
            abi.encodeCall(l2InteropCenter.previewMessageHash, (_recipient7930, _payload, previewAttrs))
        );
    }

    /// @notice A single message and its one-call bundle must commit to the same payload, value and unbundler.
    function testFuzz_previewMessageHash_matchesSingleCallBundle(
        bytes calldata _payload,
        bytes32 _salt,
        uint256 _value
    ) public {
        bytes[] memory callAttrs = new bytes[](1);
        callAttrs[0] = abi.encodeCall(IERC7786Attributes.interopCallValue, (_value));
        InteropCallStarter[] memory calls = new InteropCallStarter[](1);
        calls[0] = InteropCallStarter({
            to: InteroperableAddress.formatEvmV1(interopTargetContract),
            data: _payload,
            callAttributes: callAttrs
        });
        bytes32 predicted = _predictBundleHash(calls, _salt);

        // Single-message attributes mix call and bundle fields. Spell out the bundle's default unbundler.
        bytes memory recipient = InteroperableAddress.formatEvmV1(destinationChainId, interopTargetContract);
        bytes[] memory attrs = new bytes[](3);
        attrs[0] = callAttrs[0];
        attrs[1] = abi.encodeCall(IERC7786Attributes.interopBundleSalt, (_salt));
        attrs[2] = abi.encodeCall(
            IERC7786Attributes.unbundlerAddress,
            (InteroperableAddress.formatEvmV1(block.chainid, address(this)))
        );
        bytes32 explicitSender = _decodePreviewHash(
            address(this),
            abi.encodeCall(l2InteropCenter.previewMessageHash, (recipient, _payload, attrs))
        );
        assertEq(predicted, explicitSender, "sender pinned to the source chain");

        attrs[2] = abi.encodeCall(
            IERC7786Attributes.unbundlerAddress,
            (InteroperableAddress.formatEvmV1(block.chainid, UNBUNDLER_ADDRESS))
        );
        bytes32 otherUnbundler = _decodePreviewHash(
            address(this),
            abi.encodeCall(l2InteropCenter.previewMessageHash, (recipient, _payload, attrs))
        );
        assertNotEq(predicted, otherUnbundler, "an explicit unbundler must be preserved");
        assertFalse(l2InteropCenter.isInteropBundleSaltUsed(address(this), _salt));
    }

    /// @notice The hash previewed for a single message identifies the leg committed by the real send.
    function test_atomicSendMessage_singleLeg_commitsLeg() public {
        _setUpAtomicStack();
        AtomicFlowManager manager = AtomicFlowManager(L2_ATOMIC_FLOW_MANAGER_ADDR);

        address recipient = makeAddr("single-message recipient");
        bytes memory payload = hex"c0ffee";
        bytes32 salt = keccak256("atomic sendMessage salt");
        bytes memory recipient7930 = InteroperableAddress.formatEvmV1(destinationChainId, recipient);

        bytes32 predicted = _predictMessageHash(recipient7930, payload, salt);
        AtomicFlowPreimage memory preimage = _singleLegPreimage(predicted);
        bytes32 flowId = AtomicFlowFixtures.flowId(preimage);
        bytes[] memory attrs = _atomicAttributes(preimage, salt);

        bytes32 expectedSendId = keccak256(abi.encodePacked(predicted, uint256(0)));
        vm.recordLogs();
        vm.expectEmit(true, true, true, true, address(manager));
        emit IAtomicFlowManager.FlowLegCommitted(flowId, predicted);
        vm.expectEmit(true, true, true, true, address(manager));
        emit IAtomicFlowManager.FlowParticipated(flowId, DEADLINE, 1);
        vm.expectEmit(true, false, false, true, address(l2InteropCenter));
        emit IERC7786GatewaySource.MessageSent({
            sendId: expectedSendId,
            sender: InteroperableAddress.formatEvmV1(block.chainid, address(this)),
            recipient: recipient7930,
            payload: payload,
            value: 0,
            attributes: attrs
        });
        bytes32 sendId = l2InteropCenter.sendMessage(recipient7930, payload, attrs);

        assertEq(sendId, expectedSendId, "sendId must be keccak(bundleHash, 0)");
        assertEq(
            uint256(manager.legState(flowId, predicted)),
            uint256(LegState.Committed),
            "the single message leg must be Committed"
        );
        assertEq(
            L2InteropCommitmentTree(L2_INTEROP_COMMITMENT_TREE_ADDR).leafAt(1).value,
            AtomicFlowFixtures.participationValue(flowId, block.chainid),
            "this chain's participation value must land in the canonical IMT"
        );

        // The emitted bundle carries the single call verbatim (recipient + payload).
        (, , InteropBundle memory sentBundle) = abi.decode(
            extractFirstBundleFromLogs(vm.getRecordedLogs()),
            (bytes32, bytes32, InteropBundle)
        );
        assertEq(
            sentBundle.bundleAttributes.unbundlerAddress,
            InteroperableAddress.formatEvmV1(block.chainid, address(this))
        );
        assertEq(sentBundle.bundleAttributes.salt, salt);
        assertTrue(l2InteropCenter.isInteropBundleSaltUsed(address(this), salt));
        assertEq(sentBundle.calls.length, 1, "single-message bundle has exactly one call");
        assertEq(sentBundle.calls[0].to, recipient, "the call targets the message recipient");
        assertEq(sentBundle.calls[0].data, payload, "the call carries the message payload");
    }

    /// @notice The `atomicBundle` attribute is recognized in ANY position of the attributes array —
    /// here as the FIRST attribute (every other test passes it after the salt). A position-dependent
    /// parse would silently mishandle the atomic metadata of a legitimately ordered send.
    function test_atomicSend_AtomicAttributeFirstInArray() public {
        _setUpAtomicStack();
        AtomicFlowManager manager = AtomicFlowManager(L2_ATOMIC_FLOW_MANAGER_ADDR);

        address l2Token = initializeTokenByDeposit();
        bytes32 salt = keccak256("atomic attribute-order salt");
        InteropCallStarter[] memory calls = _tokenCallStarter(l2Token, TRANSFER_AMOUNT, makeAddr("atomic recipient"));

        bytes32 predicted = _predictBundleHash(calls, salt);
        (AtomicFlowPreimage memory preimage, ) = _preimageWithInvalidRemoteLeg(predicted, destinationChainId);

        // Same attributes as `_atomicAttributes`, in reverse order: `atomicBundle` first.
        bytes[] memory attrs = new bytes[](2);
        attrs[0] = abi.encodeCall(IERC7786Attributes.atomicBundle, (preimage, 0));
        attrs[1] = abi.encodeCall(IERC7786Attributes.interopBundleSalt, (salt));

        bytes32 bundleHash = l2InteropCenter.sendBundle(
            InteroperableAddress.formatEvmV1(destinationChainId),
            calls,
            attrs
        );

        assertEq(bundleHash, predicted, "attribute order must not change the bundle hash");
        assertEq(
            uint256(manager.legState(AtomicFlowFixtures.flowId(preimage), bundleHash)),
            uint256(LegState.Committed),
            "the leg must be Committed regardless of the atomic attribute's position"
        );
    }
}

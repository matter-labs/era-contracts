// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AtomicInteropProofBuilder} from "./AtomicInteropProofBuilder.sol";
import {AtomicFlowFixtures} from "./AtomicFlowFixtures.sol";

import {AtomicFlowManager} from "contracts/atomic-interop/AtomicFlowManager.sol";
import {
    AtomicFlow,
    AtomicFlowPreimage,
    AtomicFinalityProof,
    ImtProof,
    ATOMIC_FLOW_PREIMAGE_VERSION_SOURCE_ONLY
} from "contracts/atomic-interop/IAtomicInterop.sol";
import {ChainBatchRootTree} from "contracts/common/libraries/ChainBatchRootTree.sol";
import {
    ManagerFlowIdMismatch,
    ManagerProofCountMismatch,
    ManagerExecutingBundleNotInFlow,
    ManagerLegChainNotAllowed,
    ManagerLegDestinationChainIdsLengthMismatch,
    ManagerNotInteropHandler,
    ProofSourceChainMismatch,
    ProofDeadlineExceeded
} from "contracts/atomic-interop/AtomicInteropErrors.sol";
import {IMTLeafValueMismatch} from "contracts/common/L1ContractErrors.sol";
import {L2_INTEROP_HANDLER_ADDR} from "contracts/common/l2-helpers/L2ContractAddresses.sol";

/// @notice Covers `AtomicFlowManager.requireFlowFinalized` — the atomicity gate the InteropHandler
/// consults before executing an atomic bundle. The property under test: the gate passes iff EVERY
/// leg of the flow carries a valid in-time inclusion proof bound to the leg's declared source chain,
/// and the executing bundle is itself one of the flow's legs. Skipping any single leg — first, last,
/// or the executing one — must fail the whole gate: that is the atomicity guarantee.
///
/// Proof fixtures are real end-to-end per {AtomicInteropProofBuilder}; the manager sits at its
/// canonical predeploy and is called from the pranked canonical InteropHandler.
contract AtomicFlowManagerFinalizeTest is AtomicInteropProofBuilder {
    uint256 internal constant CHAIN_A = 271;
    uint256 internal constant CHAIN_B = 272;

    AtomicFlowManager internal manager;

    AtomicFlowPreimage internal preimage;
    bytes32 internal flowId;
    /// @dev Aligned with `preimage.legBundleHashes` (ascending); source chains positionally aligned.
    bytes32 internal legFirst;
    bytes32 internal legSecond;
    uint256 internal legFirstIndex;
    uint256 internal legSecondIndex;

    function setUp() public {
        // No canonical commitment tree: `requireFlowFinalized` only verifies proofs, never inserts.
        (manager, ) = _deployAtomicPredeploys(SETTLEMENT_LAYER_CHAIN_ID, false);

        _setUpAtomicFixtures();

        // A canonical two-leg flow: both legs committed in their source chains' IMTs (one shared
        // oracle tree plays both chains — each proof's chain binding is its `sourceChainId` field,
        // which is exactly what the manager must check against the preimage).
        bytes32 legA = keccak256("finalize leg A");
        bytes32 legB = keccak256("finalize leg B");
        (legFirst, legSecond) = legA < legB ? (legA, legB) : (legB, legA);

        preimage.version = ATOMIC_FLOW_PREIMAGE_VERSION_SOURCE_ONLY;
        preimage.deadline = DEADLINE;
        preimage.settlementLayerChainId = SETTLEMENT_LAYER_CHAIN_ID;
        preimage.legBundleHashes = new bytes32[](2);
        preimage.legBundleHashes[0] = legFirst;
        preimage.legBundleHashes[1] = legSecond;
        preimage.legSourceChainIds = new uint256[](2);
        preimage.legSourceChainIds[0] = CHAIN_A;
        preimage.legSourceChainIds[1] = CHAIN_B;
        flowId = AtomicFlowFixtures.flowId(preimage);

        legFirstIndex = _insertCommit(AtomicFlowFixtures.commitValue(flowId, legFirst));
        legSecondIndex = _insertCommit(AtomicFlowFixtures.commitValue(flowId, legSecond));

        _setLegChainAllowed(CHAIN_A, true);
        _setLegChainAllowed(CHAIN_B, true);
    }

    /// @dev A finality proof with a genuine in-time inclusion proof per leg; `_tsFirst`/`_tsSecond` are
    /// the settlement-layer inclusion timestamps stamped into each leg's batch.
    /// @dev NOT `view`: real aggregation + import mutate MessageRoot / interop-root storage. Each source
    /// chain must be aggregated exactly once per fixture: the shared builder explicitly rejects a
    /// second post-genesis batch because its live-tree proof path covers only the first one.
    function _finalityProofs(
        uint256 _tsFirst,
        uint256 _tsSecond
    ) internal returns (AtomicFinalityProof memory finality) {
        finality.flow = AtomicFlow({flowId: flowId, preimage: preimage});
        finality.proofs = new ImtProof[](2);
        finality.proofs[0] = _realInclusionProof(CHAIN_A, legFirstIndex, _tsFirst);
        finality.proofs[1] = _realInclusionProof(CHAIN_B, legSecondIndex, _tsSecond);
    }

    /// @dev A finality proof whose per-leg inclusion proofs are all genuine and in time.
    function _validFinality() internal returns (AtomicFinalityProof memory) {
        return _finalityProofs(DEADLINE - 1, DEADLINE - 1);
    }

    function _requireFinalizedAsHandler(bytes32 _executingBundleHash, AtomicFinalityProof memory _finality) internal {
        vm.prank(L2_INTEROP_HANDLER_ADDR);
        manager.requireFlowFinalized(_executingBundleHash, _finality);
    }

    // ============ happy path ============

    /// @notice With every leg proven committed in time on its declared source chain, the gate passes
    /// for either executing leg, and each leg's IMT root is authenticated as the batch-END
    /// chain-batch-root leaf of its OWN declared source chain.
    function test_requireFlowFinalized_AllLegsProven() public {
        AtomicFinalityProof memory finality = _validFinality();
        _expectRootAuthentication(finality.proofs[0], ChainBatchRootTree.IMT_END_ROOT_LEAF_INDEX);
        _expectRootAuthentication(finality.proofs[1], ChainBatchRootTree.IMT_END_ROOT_LEAF_INDEX);
        _requireFinalizedAsHandler(legFirst, finality);

        // The second leg is an equally valid executing bundle for the same flow (same genuine proofs).
        _requireFinalizedAsHandler(legSecond, finality);
    }

    // ============ reverts ============

    /// @notice A source-only flow keeps the `flowId` it was sent with: the hash of the pre-upgrade preimage
    /// layout, which had no `legDestinationChainIds`.
    /// @dev The literal is `cast keccak $(cast abi-encode "f((bytes1,uint64,uint256,bytes32[],uint256[]))"
    /// "(0x01,1000,1,[0x00..01,0x00..02],[271,272])")`. The manager accepts it: the call gets past the
    /// `flowId` check and fails on the missing proofs.
    function test_requireFlowFinalized_SourceOnlyFlowIdIsPreUpgradeHash() public {
        bytes32 preUpgradeFlowId = 0x0af21d99786dc37b9f7c15218140c67275cf1b05a7ceee404ec6a840995ea8ae;
        bytes32[] memory legs = new bytes32[](2);
        (legs[0], legs[1]) = (bytes32(uint256(1)), bytes32(uint256(2)));
        uint256[] memory chains = new uint256[](2);
        (chains[0], chains[1]) = (CHAIN_A, CHAIN_B);
        AtomicFinalityProof memory finality;
        finality.flow.preimage = AtomicFlowFixtures.sourceOnlyPreimage(legs, chains, 1000, 1);
        finality.flow.flowId = preUpgradeFlowId;
        assertEq(AtomicFlowFixtures.flowId(finality.flow.preimage), preUpgradeFlowId, "fixture hash");

        vm.expectRevert(abi.encodeWithSelector(ManagerProofCountMismatch.selector, 2, 0));
        _requireFinalizedAsHandler(legs[0], finality);
    }

    /// @notice A source-only flow declares no destinations: with them, its `flowId` would ignore part of the
    /// preimage.
    function test_RevertWhen_SourceOnlyFlowDeclaresDestinations() public {
        AtomicFinalityProof memory finality = _validFinality();
        finality.flow.preimage.legDestinationChainIds = new uint256[](2);

        vm.expectRevert(abi.encodeWithSelector(ManagerLegDestinationChainIdsLengthMismatch.selector, 0, 2));
        _requireFinalizedAsHandler(legFirst, finality);
    }

    /// @notice Only the InteropHandler may consult the gate, even with a valid finality proof.
    function test_RevertWhen_NotInteropHandler() public {
        AtomicFinalityProof memory finality = _validFinality();

        vm.expectRevert(abi.encodeWithSelector(ManagerNotInteropHandler.selector, address(this)));
        manager.requireFlowFinalized(legFirst, finality);
    }

    /// @notice A `flowId` that does not match the canonicalized preimage hash is rejected: proofs are
    /// for commit values derived from the CLAIMED id, so accepting a mismatch would unbind the legs.
    function test_RevertWhen_FlowIdMismatch() public {
        AtomicFinalityProof memory finality = _validFinality();
        bytes32 wrongFlowId = keccak256("wrong flow id");
        finality.flow.flowId = wrongFlowId;

        vm.expectRevert(abi.encodeWithSelector(ManagerFlowIdMismatch.selector, wrongFlowId, flowId));
        _requireFinalizedAsHandler(legFirst, finality);
    }

    /// @notice Exactly one proof per leg: FEWER proofs cannot cover every leg.
    function test_RevertWhen_ProofCountTooFew() public {
        AtomicFinalityProof memory finality = _validFinality();
        ImtProof[] memory oneProof = new ImtProof[](1);
        oneProof[0] = finality.proofs[0];
        finality.proofs = oneProof;

        vm.expectRevert(abi.encodeWithSelector(ManagerProofCountMismatch.selector, 2, 1));
        _requireFinalizedAsHandler(legFirst, finality);
    }

    /// @notice ...and SURPLUS proofs too. The loop only reads `proofs[0..n)`, so without this the
    /// count check can be weakened from `!=` to `<` and every other finalize test still passes.
    function test_RevertWhen_ProofCountTooMany() public {
        AtomicFinalityProof memory finality = _validFinality();
        ImtProof[] memory threeProofs = new ImtProof[](3);
        threeProofs[0] = finality.proofs[0];
        threeProofs[1] = finality.proofs[1];
        // A third proof for a leg that does not exist: valid in isolation, surplus for this flow.
        threeProofs[2] = finality.proofs[1];
        finality.proofs = threeProofs;

        vm.expectRevert(abi.encodeWithSelector(ManagerProofCountMismatch.selector, 2, 3));
        _requireFinalizedAsHandler(legFirst, finality);
    }

    /// @notice Each proof must be bound to its leg's DECLARED source chain (positional match).
    /// Defense-in-depth on the finalize side, but load-bearing for the symmetric refund path — see
    /// the contract's docs. Swapped proofs (valid on the wrong legs) must not pass.
    function test_RevertWhen_ProofSourceChainMismatch() public {
        AtomicFinalityProof memory finality = _validFinality();
        (finality.proofs[0], finality.proofs[1]) = (finality.proofs[1], finality.proofs[0]);

        vm.expectRevert(abi.encodeWithSelector(ProofSourceChainMismatch.selector, CHAIN_A, CHAIN_B));
        _requireFinalizedAsHandler(legFirst, finality);
    }

    /// @notice The receive filter: a flow finalizes only if this chain accepts every leg's source
    /// ({protocol-docs/interop-gating.md#receive-filter}). A leg from a source the chain doesn't allow
    /// fails the gate even with a genuine in-time inclusion proof.
    function test_RevertWhen_LegSourceNotAllowed() public {
        AtomicFinalityProof memory finality = _validFinality();
        _setLegChainAllowed(CHAIN_B, false);

        vm.expectRevert(abi.encodeWithSelector(ManagerLegChainNotAllowed.selector, CHAIN_B));
        _requireFinalizedAsHandler(legFirst, finality);
    }

    /// @notice The executing bundle must itself be one of the flow's legs — a fully-proven flow must
    /// not authorize execution of an unrelated bundle.
    function test_RevertWhen_ExecutingBundleNotInFlow() public {
        AtomicFinalityProof memory finality = _validFinality();
        bytes32 strayBundleHash = keccak256("bundle outside the flow");

        vm.expectRevert(abi.encodeWithSelector(ManagerExecutingBundleNotInFlow.selector, flowId, strayBundleHash));
        _requireFinalizedAsHandler(strayBundleHash, finality);
    }

    /// @notice Atomicity: the FIRST leg's proof must actually prove the first leg's commit value.
    /// Presenting another leg's (genuine) membership data in its place fails the whole gate.
    function test_RevertWhen_FirstLegProofDoesNotProveItsCommitValue() public {
        AtomicFinalityProof memory finality = _validFinality();
        // Genuine membership data — but of the SECOND leg's commit value.
        finality.proofs[0].leaf = tree.leafAt(legSecondIndex);
        finality.proofs[0].imtLeafIndex = legSecondIndex;
        finality.proofs[0].imtProof = tree.merklePath(legSecondIndex);

        vm.expectRevert(
            abi.encodeWithSelector(
                IMTLeafValueMismatch.selector,
                AtomicFlowFixtures.commitValue(flowId, legFirst),
                AtomicFlowFixtures.commitValue(flowId, legSecond)
            )
        );
        _requireFinalizedAsHandler(legFirst, finality);
    }

    /// @notice Atomicity: the LAST leg is verified too — a gate that stopped short of the final leg
    /// would finalize a flow with an uncommitted member. (Guards the loop's upper bound.)
    function test_RevertWhen_LastLegProofDoesNotProveItsCommitValue() public {
        AtomicFinalityProof memory finality = _validFinality();
        finality.proofs[1].leaf = tree.leafAt(legFirstIndex);
        finality.proofs[1].imtLeafIndex = legFirstIndex;
        finality.proofs[1].imtProof = tree.merklePath(legFirstIndex);

        vm.expectRevert(
            abi.encodeWithSelector(
                IMTLeafValueMismatch.selector,
                AtomicFlowFixtures.commitValue(flowId, legSecond),
                AtomicFlowFixtures.commitValue(flowId, legFirst)
            )
        );
        _requireFinalizedAsHandler(legFirst, finality);
    }

    /// @notice A leg whose batch settled after the deadline does not finalize the flow, even when
    /// every other leg is in time: the per-leg deadline check flows through the manager path.
    function test_RevertWhen_LegSettledAfterDeadline() public {
        uint256 lateTimestamp = uint256(DEADLINE) + 1;
        // The second leg's batch is genuinely aggregated with a post-deadline inclusion timestamp.
        AtomicFinalityProof memory finality = _finalityProofs(DEADLINE - 1, lateTimestamp);

        vm.expectRevert(abi.encodeWithSelector(ProofDeadlineExceeded.selector, lateTimestamp, DEADLINE));
        _requireFinalizedAsHandler(legFirst, finality);
    }
}

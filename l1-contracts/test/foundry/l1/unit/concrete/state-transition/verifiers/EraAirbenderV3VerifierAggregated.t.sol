// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";

import {EraAirbenderV3Verifier} from "contracts/state-transition/verifiers/EraAirbenderV3Verifier.sol";
import {EraMultiProofVerifier} from "contracts/state-transition/verifiers/EraMultiProofVerifier.sol";
import {IVerifier} from "contracts/state-transition/chain-interfaces/IVerifier.sol";
import {
    AIRBENDER_V3_MIN_AGGREGATED_BATCHES,
    AIRBENDER_V3_PROOF_LENGTH,
    BOOJUM_FFLONK_PROOF_LENGTH,
    ERA_MULTI_PROOF_TYPE,
    PUBLIC_INPUT_SHIFT
} from "contracts/common/Config.sol";
import {
    AggregateNotVerified,
    AirbenderVerificationFailed,
    TooFewAggregatedBatches,
    UnacceptedChainHash,
    Unauthorized
} from "contracts/common/L1ContractErrors.sol";
import {EraAirbenderV3AggregatingHarness, StatementReporter} from "./EraAirbenderV3Verifier.t.sol";
import {ChainStub, StubVerifier} from "./VerifierStubs.sol";

/// @notice The aggregated flow: an aggregated proof sent to `GkrWhirVerifier` directly reports its statement to
/// `markVerified`, which records it as a verified aggregate (transaction 1); then anyone's `recordAggregatedBatches`
/// records the batch public inputs it hashes (transaction 2). No aggregator program exists yet, so `GkrWhirVerifier` is
/// a `StatementReporter`, which reports its calldata as the verified statement; `EraAirbenderV3VerifierTest` covers the
/// real verifier's report.
contract EraAirbenderV3VerifierAggregatedTest is Test {
    bytes32 internal constant CHAIN_HASH = keccak256("eravm program");
    bytes32 internal constant AGGREGATED_CHAIN_HASH_0 = keccak256("aggregator, no unrolled layer");
    bytes32 internal constant AGGREGATED_CHAIN_HASH_1 = keccak256("aggregator, one unrolled layer");
    bytes32 internal constant AGGREGATED_CHAIN_HASH_2 = keccak256("aggregator, two or more unrolled layers");
    uint256 internal constant BOOJUM_PUBLIC_INPUT = uint256(keccak256("boojum")) >> PUBLIC_INPUT_SHIFT;

    EraAirbenderV3Verifier internal adapter;
    address internal gkrWhirVerifier;

    function setUp() public {
        adapter = _harness(type(StatementReporter).creationCode, _aggregatedChainHashes());
        gkrWhirVerifier = adapter.GKR_WHIR_VERIFIER();
    }

    // --- Transaction 1: the verifier's report records the aggregated statement ---

    function test_ReportRecordsTheAggregateUnderEachAggregatedChainHash() public {
        bytes32[3] memory aggregatedChainHashes = _aggregatedChainHashes();
        for (uint256 i = 0; i < aggregatedChainHashes.length; ++i) {
            bytes32[] memory batchPublicInputs = _batchPublicInputs(10 * i, 2);
            bytes32 aggregate = _aggregate(batchPublicInputs);
            assertFalse(adapter.isAggregateVerified(aggregate));

            vm.expectEmit(address(adapter));
            emit EraAirbenderV3Verifier.MarkedVerifiedAggregate(aggregate, aggregatedChainHashes[i]);
            _sendToVerifier(adapter, aggregate, aggregatedChainHashes[i]);

            assertTrue(adapter.isAggregateVerified(aggregate));
            // An aggregate is not a batch's public input, and its batches wait for `recordAggregatedBatches`.
            assertFalse(adapter.isVerified(aggregate));
            assertFalse(adapter.isVerified(batchPublicInputs[0]));
        }
    }

    /// A single-batch proof records its public input only.
    function test_ReportOfASingleBatchProofRecordsNoAggregate() public {
        bytes32 publicInput = keccak256("a batch");
        _sendToVerifier(adapter, publicInput, CHAIN_HASH);
        assertTrue(adapter.isVerified(publicInput));
        assertFalse(adapter.isAggregateVerified(publicInput));
    }

    function testFuzz_ReportUnderAnUnacceptedChainHashReverts(bytes32 _chainHash, bytes32 _publicInput) public {
        vm.assume(
            _chainHash != CHAIN_HASH &&
                _chainHash != AGGREGATED_CHAIN_HASH_0 &&
                _chainHash != AGGREGATED_CHAIN_HASH_1 &&
                _chainHash != AGGREGATED_CHAIN_HASH_2
        );
        _expectRejected(adapter, _publicInput, _chainHash);
        assertFalse(adapter.isAggregateVerified(_publicInput));
        assertFalse(adapter.isVerified(_publicInput));
    }

    /// The unused aggregated slots are zero, which must still accept nothing.
    function test_ReportUnderTheZeroChainHashReverts() public {
        bytes32[3] memory oneAggregatedChainHash;
        oneAggregatedChainHash[0] = AGGREGATED_CHAIN_HASH_0;
        EraAirbenderV3Verifier sparse = _harness(type(StatementReporter).creationCode, oneAggregatedChainHash);
        bytes32 aggregate = _aggregate(_batchPublicInputs(0, 2));

        _expectRejected(sparse, aggregate, bytes32(0));
        assertFalse(sparse.isAggregateVerified(aggregate));
    }

    function testFuzz_MarkVerifiedRejectsAnyOtherCaller(address _caller) public {
        vm.assume(_caller != gkrWhirVerifier);
        bytes32 aggregate = _aggregate(_batchPublicInputs(0, 2));
        vm.prank(_caller);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, _caller));
        adapter.markVerified(aggregate, AGGREGATED_CHAIN_HASH_0);
        assertFalse(adapter.isAggregateVerified(aggregate));
    }

    // --- Transaction 2: `recordAggregatedBatches` records the batch public inputs ---

    function test_RecordsEveryBatchPublicInput() public {
        bytes32[] memory batchPublicInputs = _batchPublicInputs(0, 3);
        bytes32 aggregate = _aggregate(batchPublicInputs);
        _sendToVerifier(adapter, aggregate, AGGREGATED_CHAIN_HASH_1);

        vm.expectEmit(address(adapter));
        emit EraAirbenderV3Verifier.MarkedVerifiedAggregatedBatches(aggregate, 3);
        adapter.recordAggregatedBatches(batchPublicInputs);

        for (uint256 i = 0; i < batchPublicInputs.length; ++i) {
            assertTrue(adapter.isVerified(batchPublicInputs[i]));
        }
        assertFalse(adapter.isVerified(aggregate), "the aggregate is not a batch public input");
    }

    /// A single batch may also go through the aggregator: its aggregate is `keccak256` of its one public input.
    function test_RecordsASingleBatchAggregate() public {
        bytes32[] memory batchPublicInputs = _batchPublicInputs(0, 1);
        bytes32 aggregate = _aggregate(batchPublicInputs);
        assertEq(aggregate, keccak256(abi.encodePacked(batchPublicInputs[0])));
        _sendToVerifier(adapter, aggregate, AGGREGATED_CHAIN_HASH_0);
        assertFalse(adapter.isVerified(batchPublicInputs[0]), "not recorded before the expansion");

        vm.expectEmit(address(adapter));
        emit EraAirbenderV3Verifier.MarkedVerifiedAggregatedBatches(aggregate, 1);
        adapter.recordAggregatedBatches(batchPublicInputs);

        assertTrue(adapter.isVerified(batchPublicInputs[0]));
        assertFalse(adapter.isVerified(aggregate), "the aggregate is not a batch public input");
    }

    /// It only expands what the verifier accepted, so anyone may call it.
    function testFuzz_AnyoneCanRecordAVerifiedAggregate(address _caller, uint256 _count) public {
        _count = bound(_count, AIRBENDER_V3_MIN_AGGREGATED_BATCHES, 64);
        bytes32[] memory batchPublicInputs = _batchPublicInputs(_count, _count);
        _sendToVerifier(adapter, _aggregate(batchPublicInputs), AGGREGATED_CHAIN_HASH_2);
        vm.prank(_caller);
        adapter.recordAggregatedBatches(batchPublicInputs);
        for (uint256 i = 0; i < _count; ++i) {
            assertTrue(adapter.isVerified(batchPublicInputs[i]));
        }
    }

    function test_RevertsForAnUnverifiedAggregate() public {
        bytes32[] memory batchPublicInputs = _batchPublicInputs(0, 3);
        vm.expectRevert(abi.encodeWithSelector(AggregateNotVerified.selector, _aggregate(batchPublicInputs)));
        adapter.recordAggregatedBatches(batchPublicInputs);
        assertFalse(adapter.isVerified(batchPublicInputs[0]));
    }

    /// A statement recorded by a single-batch proof is not an aggregate, also when it equals the aggregate of one batch:
    /// aggregates have their own record, written only under an aggregated chain hash.
    function test_RevertsForASingleBatchStatement() public {
        for (uint256 count = 1; count <= 2; ++count) {
            bytes32[] memory batchPublicInputs = _batchPublicInputs(0, count);
            _sendToVerifier(adapter, _aggregate(batchPublicInputs), CHAIN_HASH);
            assertFalse(adapter.isAggregateVerified(_aggregate(batchPublicInputs)));
            vm.expectRevert(abi.encodeWithSelector(AggregateNotVerified.selector, _aggregate(batchPublicInputs)));
            adapter.recordAggregatedBatches(batchPublicInputs);
            assertFalse(adapter.isVerified(batchPublicInputs[0]));
        }
    }

    /// Only the exact sequence the aggregator hashed expands its aggregate.
    function test_RevertsUnlessTheBatchPublicInputsHashToTheAggregate() public {
        bytes32[] memory batchPublicInputs = _batchPublicInputs(0, 3);
        // `abi.encode`, with the array's offset and length, is not the aggregate's preimage.
        _sendToVerifier(adapter, keccak256(abi.encode(batchPublicInputs)), AGGREGATED_CHAIN_HASH_0);
        vm.expectRevert(abi.encodeWithSelector(AggregateNotVerified.selector, _aggregate(batchPublicInputs)));
        adapter.recordAggregatedBatches(batchPublicInputs);

        _sendToVerifier(adapter, _aggregate(batchPublicInputs), AGGREGATED_CHAIN_HASH_0);
        bytes32[][] memory others = new bytes32[][](4);
        // Reordered, one dropped, one added, one replaced.
        others[0] = _batchPublicInputs(0, 3);
        (others[0][0], others[0][1]) = (others[0][1], others[0][0]);
        others[1] = _batchPublicInputs(0, 2);
        others[2] = _batchPublicInputs(0, 4);
        others[3] = _batchPublicInputs(0, 3);
        others[3][2] = keccak256("another batch");
        for (uint256 i = 0; i < others.length; ++i) {
            vm.expectRevert(abi.encodeWithSelector(AggregateNotVerified.selector, _aggregate(others[i])));
            adapter.recordAggregatedBatches(others[i]);
        }
        for (uint256 i = 0; i < batchPublicInputs.length; ++i) {
            assertFalse(adapter.isVerified(batchPublicInputs[i]));
        }
    }

    /// The aggregator aggregates at least one proof; a verified hash of the empty list does not expand.
    function test_RevertsOnAnEmptyBatchList() public {
        assertEq(AIRBENDER_V3_MIN_AGGREGATED_BATCHES, 1);
        bytes32[] memory batchPublicInputs = _batchPublicInputs(0, 0);
        _sendToVerifier(adapter, _aggregate(batchPublicInputs), AGGREGATED_CHAIN_HASH_0);
        vm.expectRevert(abi.encodeWithSelector(TooFewAggregatedBatches.selector, 0));
        adapter.recordAggregatedBatches(batchPublicInputs);
    }

    /// Aggregates need not line up with each other or with single-batch proofs: records only accumulate.
    function test_OverlappingRecordsCompose() public {
        bytes32[] memory all = _batchPublicInputs(0, 4);
        _sendToVerifier(adapter, all[0], CHAIN_HASH);

        bytes32[] memory first = _batchPublicInputs(0, 3);
        bytes32[] memory second = new bytes32[](2);
        (second[0], second[1]) = (all[2], all[3]);
        _sendToVerifier(adapter, _aggregate(first), AGGREGATED_CHAIN_HASH_0);
        _sendToVerifier(adapter, _aggregate(second), AGGREGATED_CHAIN_HASH_2);
        adapter.recordAggregatedBatches(first);
        adapter.recordAggregatedBatches(second);
        adapter.recordAggregatedBatches(first);

        for (uint256 i = 0; i < all.length; ++i) {
            assertTrue(adapter.isVerified(all[i]));
        }
    }

    /// `proveBatches` is unchanged: each expanded batch is proven on its own, with its public input as the Airbender
    /// word.
    function test_MultiProofVerifierAcceptsEachExpandedBatch() public {
        EraMultiProofVerifier verifier = new EraMultiProofVerifier(
            IVerifier(address(new StubVerifier(true, bytes32(0)))),
            adapter
        );
        ChainStub chainDiamond = new ChainStub();
        bytes32[] memory batchPublicInputs = _batchPublicInputs(0, 5);
        bytes32 aggregate = _aggregate(batchPublicInputs);
        _sendToVerifier(adapter, aggregate, AGGREGATED_CHAIN_HASH_1);

        vm.expectRevert(AirbenderVerificationFailed.selector);
        chainDiamond.callVerify(verifier, _publicInputs(batchPublicInputs[0]), _proof(batchPublicInputs[0]));

        adapter.recordAggregatedBatches(batchPublicInputs);
        for (uint256 i = 0; i < batchPublicInputs.length; ++i) {
            assertTrue(
                chainDiamond.callVerify(verifier, _publicInputs(batchPublicInputs[i]), _proof(batchPublicInputs[i]))
            );
        }
        // Neither a batch outside the aggregate nor the aggregate itself is a recorded batch.
        bytes32 outside = keccak256("a batch outside the aggregate");
        vm.expectRevert(AirbenderVerificationFailed.selector);
        chainDiamond.callVerify(verifier, _publicInputs(outside), _proof(outside));
        vm.expectRevert(AirbenderVerificationFailed.selector);
        chainDiamond.callVerify(verifier, _publicInputs(aggregate), _proof(aggregate));
    }

    // --- Production chain hashes and the verification key hash ---

    /// Holds both while the aggregated chain hashes are zero placeholders and once they are set.
    function test_ProductionAdapterRecordsAggregatesUnderItsNonZeroAggregatedChainHashesOnly() public {
        EraAirbenderV3Verifier production = _productionOverAReporter();
        bytes32[3] memory aggregatedChainHashes = [
            production.AGGREGATED_CHAIN_HASH_0(),
            production.AGGREGATED_CHAIN_HASH_1(),
            production.AGGREGATED_CHAIN_HASH_2()
        ];
        bytes32[3] memory chainHashes = [
            production.CHAIN_HASH_0(),
            production.CHAIN_HASH_1(),
            production.CHAIN_HASH_2()
        ];
        for (uint256 i = 0; i < aggregatedChainHashes.length; ++i) {
            bytes32 aggregate = _aggregate(_batchPublicInputs(10 * i, 2));
            if (aggregatedChainHashes[i] == bytes32(0)) {
                _expectRejected(production, aggregate, bytes32(0));
                assertFalse(production.isAggregateVerified(aggregate));
            } else {
                _sendToVerifier(production, aggregate, aggregatedChainHashes[i]);
                assertTrue(production.isAggregateVerified(aggregate));
            }

            bytes32 single = keccak256(abi.encode("single", i));
            _sendToVerifier(production, single, chainHashes[i]);
            assertFalse(production.isAggregateVerified(single), "a single-batch chain hash is not an aggregated one");
        }
    }

    /// A chain hash in both sets would let either program's proof be recorded as the other's statement.
    function test_ProductionChainHashSetsAreDisjoint() public {
        EraAirbenderV3Verifier production = _productionOverAReporter();
        bytes32[3] memory chainHashes = [
            production.CHAIN_HASH_0(),
            production.CHAIN_HASH_1(),
            production.CHAIN_HASH_2()
        ];
        bytes32[3] memory aggregatedChainHashes = [
            production.AGGREGATED_CHAIN_HASH_0(),
            production.AGGREGATED_CHAIN_HASH_1(),
            production.AGGREGATED_CHAIN_HASH_2()
        ];
        for (uint256 i = 0; i < aggregatedChainHashes.length; ++i) {
            if (aggregatedChainHashes[i] == bytes32(0)) {
                continue;
            }
            for (uint256 j = 0; j < chainHashes.length; ++j) {
                assertTrue(aggregatedChainHashes[i] != chainHashes[j]);
            }
        }
    }

    function test_VerificationKeyHashCoversTheAggregatedChainHashes() public {
        bytes memory code = type(StatementReporter).creationCode;
        bytes32 setupRuntimeHash = keccak256("setup runtime");
        uint32 finalPc = 1234;
        bytes32[3] memory chainHashes = [CHAIN_HASH, keccak256("1"), keccak256("2+")];
        bytes32[3] memory aggregatedChainHashes = _aggregatedChainHashes();
        bytes memory preimage = abi.encodePacked(
            keccak256(code),
            setupRuntimeHash,
            finalPc,
            chainHashes,
            aggregatedChainHashes
        );
        assertEq(preimage.length, 260);
        bytes32 base = _harnessOver(code, setupRuntimeHash, finalPc, chainHashes, aggregatedChainHashes)
            .verificationKeyHash();
        assertEq(base, keccak256(preimage));

        for (uint256 i = 0; i < aggregatedChainHashes.length; ++i) {
            bytes32[3] memory other = aggregatedChainHashes;
            other[i] = keccak256(abi.encode("another aggregator chain", i));
            assertTrue(_harnessOver(code, setupRuntimeHash, finalPc, chainHashes, other).verificationKeyHash() != base);
        }
        // Swapping the sets changes the key too: which set a hash is in decides what its proofs record.
        assertTrue(
            _harnessOver(code, setupRuntimeHash, finalPc, aggregatedChainHashes, chainHashes).verificationKeyHash() !=
                base
        );
    }

    // --- Gas ---

    /// Transaction 1's report of an aggregate against a single-batch one, and transaction 2 for 1, 2, 10 and 100 batches,
    /// which does not call `GkrWhirVerifier`. Forge counts a call from the test like a transaction: 21,000, its calldata
    /// and its execution.
    function test_gas_AggregatedFlow() public {
        vm.cool(address(adapter));
        vm.prank(gkrWhirVerifier);
        adapter.markVerified(keccak256("a batch's public input"), CHAIN_HASH);
        uint256 single = vm.lastCallGas().gasTotalUsed;

        vm.cool(address(adapter));
        vm.prank(gkrWhirVerifier);
        adapter.markVerified(keccak256("an aggregated statement"), AGGREGATED_CHAIN_HASH_2);
        uint256 aggregated = vm.lastCallGas().gasTotalUsed;
        emit log_named_uint("tx1: markVerified, a batch's public input", single);
        emit log_named_uint("tx1: markVerified, an aggregate", aggregated);
        // The record and the event are the same; the harness reads the second set of chain hashes from storage, three
        // cold SLOADs (6,300) that the production constants do not cost.
        assertLt(aggregated - single, 8_000);

        address anyone = makeAddr("anyone");
        uint256[4] memory counts = [uint256(1), 2, 10, 100];
        uint256[4] memory used;
        for (uint256 i = 0; i < counts.length; ++i) {
            bytes32[] memory batchPublicInputs = _batchPublicInputs(1000 * (i + 1), counts[i]);
            _sendToVerifier(adapter, _aggregate(batchPublicInputs), AGGREGATED_CHAIN_HASH_0);
            vm.cool(address(adapter));
            vm.prank(anyone);
            adapter.recordAggregatedBatches(batchPublicInputs);
            used[i] = vm.lastCallGas().gasTotalUsed;
        }
        emit log_named_uint("tx2: recordAggregatedBatches, 1 batch", used[0]);
        emit log_named_uint("tx2: recordAggregatedBatches, 2 batches", used[1]);
        emit log_named_uint("tx2: recordAggregatedBatches, 10 batches", used[2]);
        emit log_named_uint("tx2: recordAggregatedBatches, 100 batches", used[3]);
        emit log_named_uint("tx2: per additional batch", (used[3] - used[2]) / 90);
        // One cold zero-to-nonzero SSTORE (22,100) and 32 bytes of calldata (512) per batch, and the loop.
        assertLt((used[3] - used[2]) / 90, 23_000);
    }

    // --- Helpers ---

    function _aggregatedChainHashes() internal pure returns (bytes32[3] memory) {
        return [AGGREGATED_CHAIN_HASH_0, AGGREGATED_CHAIN_HASH_1, AGGREGATED_CHAIN_HASH_2];
    }

    function _harnessOver(
        bytes memory _creationCode,
        bytes32 _setupRuntimeHash,
        uint32 _finalPc,
        bytes32[3] memory _accepted,
        bytes32[3] memory _acceptedAggregated
    ) internal returns (EraAirbenderV3Verifier) {
        return
            new EraAirbenderV3AggregatingHarness(
                _creationCode,
                address(0),
                _setupRuntimeHash,
                _finalPc,
                _accepted,
                _acceptedAggregated
            );
    }

    /// @dev Accepts `CHAIN_HASH` for single-batch proofs.
    function _harness(
        bytes memory _creationCode,
        bytes32[3] memory _acceptedAggregated
    ) internal returns (EraAirbenderV3Verifier) {
        bytes32[3] memory accepted;
        accepted[0] = CHAIN_HASH;
        return _harnessOver(_creationCode, bytes32(0), 0, accepted, _acceptedAggregated);
    }

    /// @dev The production chain hashes, without the harness override, over a `StatementReporter`.
    function _productionOverAReporter() internal returns (EraAirbenderV3Verifier) {
        return new EraAirbenderV3Verifier(type(StatementReporter).creationCode, address(0), bytes32(0), 0);
    }

    /// @dev Transaction 1: the prover sends the proof of `_publicInput` to the adapter's `GkrWhirVerifier` directly.
    function _sendToVerifier(EraAirbenderV3Verifier _adapter, bytes32 _publicInput, bytes32 _chainHash) internal {
        (bool success, ) = _adapter.GKR_WHIR_VERIFIER().call(abi.encode(_publicInput, _chainHash));
        assertTrue(success, "the adapter rejected the report");
    }

    function _expectRejected(EraAirbenderV3Verifier _adapter, bytes32 _publicInput, bytes32 _chainHash) internal {
        (bool success, bytes memory returnData) = _adapter.GKR_WHIR_VERIFIER().call(
            abi.encode(_publicInput, _chainHash)
        );
        assertFalse(success);
        assertEq(returnData, abi.encodeWithSelector(UnacceptedChainHash.selector, _chainHash));
    }

    /// @dev `_count` distinct batch public inputs, from `_first` on.
    function _batchPublicInputs(uint256 _first, uint256 _count) internal pure returns (bytes32[] memory inputs) {
        inputs = new bytes32[](_count);
        for (uint256 i = 0; i < _count; ++i) {
            inputs[i] = keccak256(abi.encode("batch", _first + i));
        }
    }

    /// @dev What the aggregator program proves.
    function _aggregate(bytes32[] memory _batchPublicInputs) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(_batchPublicInputs));
    }

    function _publicInputs(bytes32 _batchPublicInput) internal pure returns (uint256[] memory publicInputs) {
        publicInputs = new uint256[](2);
        publicInputs[0] = BOOJUM_PUBLIC_INPUT;
        publicInputs[1] = uint256(_batchPublicInput) >> PUBLIC_INPUT_SHIFT;
    }

    function _proof(bytes32 _batchPublicInput) internal pure returns (uint256[] memory proof) {
        proof = new uint256[](1 + BOOJUM_FFLONK_PROOF_LENGTH + AIRBENDER_V3_PROOF_LENGTH);
        proof[0] = ERA_MULTI_PROOF_TYPE;
        proof[1 + BOOJUM_FFLONK_PROOF_LENGTH] = uint256(_batchPublicInput);
    }
}

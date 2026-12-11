// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {IEraAirbenderV3Verifier} from "../chain-interfaces/IEraAirbenderV3Verifier.sol";
import {IVerificationRegistry} from "../../vendor/airbender-v3/IVerificationRegistry.sol";
import {
    AggregateNotVerified,
    DeployFailed,
    TooFewAggregatedBatches,
    UnacceptedChainHash,
    Unauthorized
} from "../../common/L1ContractErrors.sol";
import {AIRBENDER_V3_MIN_AGGREGATED_BATCHES} from "../../common/Config.sol";
import {
    ERA_AIRBENDER_V3_AGGREGATED_CHAIN_HASH_0,
    ERA_AIRBENDER_V3_AGGREGATED_CHAIN_HASH_1,
    ERA_AIRBENDER_V3_AGGREGATED_CHAIN_HASH_2,
    ERA_AIRBENDER_V3_CHAIN_HASH_0,
    ERA_AIRBENDER_V3_CHAIN_HASH_1,
    ERA_AIRBENDER_V3_CHAIN_HASH_2
} from "./EraAirbenderV3ChainHashes.sol";

/// @title Era Airbender v3 verifier
/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
/// @notice Deploys the imported `GkrWhirVerifier` with itself as its registry and records the public inputs it verifies
/// under an accepted recursion chain hash, directly or through an aggregated proof, see
/// {docs/era-airbender-v3-verifier.md}.
contract EraAirbenderV3Verifier is IVerificationRegistry, IEraAirbenderV3Verifier {
    /// @notice Accepted chain hash of the EraVM program proof with no unrolled recursion layer.
    bytes32 public constant CHAIN_HASH_0 = ERA_AIRBENDER_V3_CHAIN_HASH_0;
    /// @notice Accepted chain hash of the EraVM program proof with one unrolled recursion layer.
    bytes32 public constant CHAIN_HASH_1 = ERA_AIRBENDER_V3_CHAIN_HASH_1;
    /// @notice Accepted chain hash of the EraVM program proof with two or more unrolled recursion layers.
    bytes32 public constant CHAIN_HASH_2 = ERA_AIRBENDER_V3_CHAIN_HASH_2;
    /// @notice Accepted chain hash of the aggregator program proof with no unrolled recursion layer.
    bytes32 public constant AGGREGATED_CHAIN_HASH_0 = ERA_AIRBENDER_V3_AGGREGATED_CHAIN_HASH_0;
    /// @notice Accepted chain hash of the aggregator program proof with one unrolled recursion layer.
    bytes32 public constant AGGREGATED_CHAIN_HASH_1 = ERA_AIRBENDER_V3_AGGREGATED_CHAIN_HASH_1;
    /// @notice Accepted chain hash of the aggregator program proof with two or more unrolled recursion layers.
    bytes32 public constant AGGREGATED_CHAIN_HASH_2 = ERA_AIRBENDER_V3_AGGREGATED_CHAIN_HASH_2;

    /// @notice Emitted when `GKR_WHIR_VERIFIER` records `publicInput`, verified under the chain hash `chainHash`.
    event MarkedVerified(bytes32 indexed publicInput, bytes32 chainHash);

    /// @notice Emitted when `GKR_WHIR_VERIFIER` records the aggregated statement `publicInput`, verified under the
    /// aggregated chain hash `chainHash`.
    event MarkedVerifiedAggregate(bytes32 indexed publicInput, bytes32 chainHash);

    /// @notice Emitted when the `batchCount` batch public inputs whose `keccak256` is the verified aggregated statement
    /// `aggregatePublicInput` are recorded.
    event MarkedVerifiedAggregatedBatches(bytes32 indexed aggregatePublicInput, uint256 batchCount);

    /// @inheritdoc IEraAirbenderV3Verifier
    address public immutable override GKR_WHIR_VERIFIER;

    bytes32 internal immutable VERIFICATION_KEY_HASH;

    mapping(bytes32 publicInput => bool verified) internal verifiedPublicInputs;

    /// @dev The aggregated statements `GKR_WHIR_VERIFIER` verified under an accepted aggregated chain hash. Kept apart
    /// from `verifiedPublicInputs` on purpose: a batch public input `keccak256(prevCommitment || commitment)` and a
    /// two-batch aggregate `keccak256(pi_1 || pi_2)` have the same 64-byte preimage shape, so in one mapping either
    /// could be taken for the other. Here the chain hash of the proving program picks the mapping, so `isVerified` only
    /// sees EraVM guest outputs (proven directly or opened from an aggregate) and `recordAggregatedBatches` only opens
    /// aggregator outputs, for any batch count. The aggregator only accepts EraVM guest proofs, so aggregates do not
    /// nest.
    mapping(bytes32 aggregatePublicInput => bool verified) internal verifiedAggregates;

    /// @notice Deploys `GKR_WHIR_VERIFIER` with CREATE2 and a zero salt, with this contract as its registry.
    /// @param _gkrWhirVerifierCreationCode `GkrWhirVerifier`'s creation code, without constructor arguments.
    /// @param _setupData The setup data contract `GkrWhirVerifier` reads its setup from.
    /// @param _setupRuntimeHash The setup data contract's runtime hash.
    /// @param _finalPc The wrap program's final PC.
    constructor(
        bytes memory _gkrWhirVerifierCreationCode,
        address _setupData,
        bytes32 _setupRuntimeHash,
        uint32 _finalPc
    ) {
        bytes memory initCode = bytes.concat(
            _gkrWhirVerifierCreationCode,
            abi.encode(address(this), _setupData, _setupRuntimeHash, _finalPc)
        );
        address verifier;
        assembly {
            verifier := create2(0, add(initCode, 0x20), mload(initCode), 0)
        }
        if (verifier == address(0) || verifier.code.length == 0) {
            revert DeployFailed();
        }
        GKR_WHIR_VERIFIER = verifier;
        VERIFICATION_KEY_HASH = keccak256(
            abi.encodePacked(
                keccak256(_gkrWhirVerifierCreationCode),
                _setupRuntimeHash,
                _finalPc,
                _acceptedChainHashes(),
                _acceptedAggregatedChainHashes()
            )
        );
    }

    /// @notice Records that `GKR_WHIR_VERIFIER` verified `_publicInput` under the chain hash `_auxInput`: as a batch's
    /// public input under `CHAIN_HASH_0..2`, as an aggregated statement, for `recordAggregatedBatches`, under
    /// `AGGREGATED_CHAIN_HASH_0..2`.
    /// @dev Reverts unless `_auxInput` is an accepted chain hash: `GkrWhirVerifier` does not check it.
    /// @param _publicInput The verified public input: `keccak256(prevAirbenderCommitment || airbenderCommitment)` for a
    /// batch, `keccak256` of the batch public inputs for an aggregated proof.
    /// @param _auxInput The recursion chain hash.
    function markVerified(bytes32 _publicInput, bytes32 _auxInput) external override {
        if (msg.sender != GKR_WHIR_VERIFIER) {
            revert Unauthorized(msg.sender);
        }
        if (_isAcceptedChainHash(_auxInput, _acceptedChainHashes())) {
            verifiedPublicInputs[_publicInput] = true;
            emit MarkedVerified(_publicInput, _auxInput);
        } else if (_isAcceptedChainHash(_auxInput, _acceptedAggregatedChainHashes())) {
            verifiedAggregates[_publicInput] = true;
            emit MarkedVerifiedAggregate(_publicInput, _auxInput);
        } else {
            revert UnacceptedChainHash(_auxInput);
        }
    }

    /// @inheritdoc IEraAirbenderV3Verifier
    /// @dev The aggregator program checks that every proof it aggregates is under one of `CHAIN_HASH_0..2` and proves
    /// `keccak256` of their public inputs, so this records what single-batch proofs of those batches would have.
    function recordAggregatedBatches(bytes32[] calldata _batchPublicInputs) external override {
        uint256 batchCount = _batchPublicInputs.length;
        if (batchCount < AIRBENDER_V3_MIN_AGGREGATED_BATCHES) {
            revert TooFewAggregatedBatches(batchCount);
        }
        bytes32 aggregatePublicInput = keccak256(abi.encodePacked(_batchPublicInputs));
        if (!verifiedAggregates[aggregatePublicInput]) {
            revert AggregateNotVerified(aggregatePublicInput);
        }
        for (uint256 i = 0; i < batchCount; ++i) {
            verifiedPublicInputs[_batchPublicInputs[i]] = true;
        }
        emit MarkedVerifiedAggregatedBatches(aggregatePublicInput, batchCount);
    }

    /// @inheritdoc IEraAirbenderV3Verifier
    function isVerified(bytes32 _publicInput) external view override returns (bool) {
        return verifiedPublicInputs[_publicInput];
    }

    /// @inheritdoc IEraAirbenderV3Verifier
    function isAggregateVerified(bytes32 _aggregatePublicInput) external view override returns (bool) {
        return verifiedAggregates[_aggregatePublicInput];
    }

    /// @inheritdoc IEraAirbenderV3Verifier
    /// @dev `keccak256(abi.encodePacked(keccak256(creationCode), setupRuntimeHash, finalPc, CHAIN_HASH_0..2,
    /// AGGREGATED_CHAIN_HASH_0..2))`, with `finalPc` as 4 bytes: 260 bytes, all independent of the deployment.
    function verificationKeyHash() external view override returns (bytes32) {
        return VERIFICATION_KEY_HASH;
    }

    /// @dev Read by the constructor, so an override must not depend on state the constructor sets.
    function _acceptedChainHashes() internal view virtual returns (bytes32[3] memory) {
        return [CHAIN_HASH_0, CHAIN_HASH_1, CHAIN_HASH_2];
    }

    /// @dev Read by the constructor, so an override must not depend on state the constructor sets.
    function _acceptedAggregatedChainHashes() internal view virtual returns (bytes32[3] memory) {
        return [AGGREGATED_CHAIN_HASH_0, AGGREGATED_CHAIN_HASH_1, AGGREGATED_CHAIN_HASH_2];
    }

    function _isAcceptedChainHash(bytes32 _chainHash, bytes32[3] memory _accepted) internal pure returns (bool) {
        if (_chainHash == bytes32(0)) {
            return false;
        }
        uint256 count = _accepted.length;
        for (uint256 i = 0; i < count; ++i) {
            if (_chainHash == _accepted[i]) {
                return true;
            }
        }
        return false;
    }
}

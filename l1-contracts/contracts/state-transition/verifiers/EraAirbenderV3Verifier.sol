// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {Address} from "@openzeppelin/contracts-v4/utils/Address.sol";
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
/// @notice Deploys the imported `GkrWhirVerifier` and records, per chain, the public inputs it verifies under an
/// accepted recursion chain hash, directly or through an aggregated proof, see {docs/era-airbender-v3-verifier.md}.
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

    /// @notice Emitted when `publicInput`, verified under the chain hash `chainHash`, is recorded for `chainAddress`.
    event MarkedVerified(address indexed chainAddress, bytes32 indexed publicInput, bytes32 chainHash);

    /// @notice Emitted when `GKR_WHIR_VERIFIER` reports the aggregated statement `publicInput`, verified under the
    /// aggregated chain hash `chainHash`.
    event MarkedVerifiedAggregate(bytes32 indexed publicInput, bytes32 chainHash);

    /// @notice Emitted when the `batchCount` batch public inputs whose `keccak256` is the verified aggregated statement
    /// `aggregatePublicInput` are recorded for `chainAddress`.
    event MarkedVerifiedAggregatedBatches(
        address indexed chainAddress,
        bytes32 indexed aggregatePublicInput,
        uint256 batchCount
    );

    /// @inheritdoc IEraAirbenderV3Verifier
    address public immutable override GKR_WHIR_VERIFIER;

    /// @inheritdoc IEraAirbenderV3Verifier
    address public immutable override VALIDATOR_TIMELOCK;

    bytes32 internal immutable VERIFICATION_KEY_HASH;

    mapping(address chainAddress => mapping(bytes32 publicInput => bool verified)) internal verifiedPublicInputs;

    /// @dev The aggregated statements `GKR_WHIR_VERIFIER` reported under an accepted aggregated chain hash. Not per
    /// chain: the report does not name one.
    mapping(bytes32 aggregatePublicInput => bool verified) internal verifiedAggregates;

    /// @notice Deploys `GKR_WHIR_VERIFIER` with CREATE2 and a zero salt, with this contract as its registry.
    /// @param _gkrWhirVerifierCreationCode `GkrWhirVerifier`'s creation code, without constructor arguments.
    /// @param _setupData The setup data contract `GkrWhirVerifier` reads its setup from.
    /// @param _setupRuntimeHash The setup data contract's runtime hash.
    /// @param _finalPc The wrap program's final PC.
    /// @param _validatorTimelock The `ValidatorTimelock` allowed to submit proofs.
    constructor(
        bytes memory _gkrWhirVerifierCreationCode,
        address _setupData,
        bytes32 _setupRuntimeHash,
        uint32 _finalPc,
        address _validatorTimelock
    ) {
        VALIDATOR_TIMELOCK = _validatorTimelock;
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

    /// @inheritdoc IEraAirbenderV3Verifier
    /// @dev `GkrWhirVerifier` does not check the chain hash it returns, so this does.
    function submitProof(address _chainAddress, bytes calldata _proof) external override {
        if (msg.sender != VALIDATOR_TIMELOCK) {
            revert Unauthorized(msg.sender);
        }
        (bytes32 publicInput, bytes32 chainHash) = abi.decode(
            Address.functionCall(GKR_WHIR_VERIFIER, _proof),
            (bytes32, bytes32)
        );
        if (!_isAcceptedChainHash(chainHash, _acceptedChainHashes())) {
            revert UnacceptedChainHash(chainHash);
        }
        verifiedPublicInputs[_chainAddress][publicInput] = true;
        emit MarkedVerified(_chainAddress, publicInput, chainHash);
    }

    /// @inheritdoc IEraAirbenderV3Verifier
    /// @dev The aggregator program checks that every proof it aggregates is under one of `CHAIN_HASH_0..2`, and proves
    /// `keccak256` of their public inputs, which `markVerified` recorded as a verified aggregate.
    function recordAggregatedBatches(address _chainAddress, bytes32[] calldata _batchPublicInputs) external override {
        if (msg.sender != VALIDATOR_TIMELOCK) {
            revert Unauthorized(msg.sender);
        }
        uint256 batchCount = _batchPublicInputs.length;
        if (batchCount < AIRBENDER_V3_MIN_AGGREGATED_BATCHES) {
            revert TooFewAggregatedBatches(batchCount);
        }
        bytes32 aggregatePublicInput = keccak256(abi.encodePacked(_batchPublicInputs));
        if (!verifiedAggregates[aggregatePublicInput]) {
            revert AggregateNotVerified(aggregatePublicInput);
        }
        mapping(bytes32 publicInput => bool verified) storage chainRecords = verifiedPublicInputs[_chainAddress];
        for (uint256 i = 0; i < batchCount; ++i) {
            chainRecords[_batchPublicInputs[i]] = true;
        }
        emit MarkedVerifiedAggregatedBatches(_chainAddress, aggregatePublicInput, batchCount);
    }

    /// @notice `GkrWhirVerifier`'s report of a statement it verified, made before it returns. An aggregated proof is
    /// sent to `GKR_WHIR_VERIFIER` directly, and its statement, under an accepted aggregated chain hash, is recorded
    /// here as a verified aggregate for `recordAggregatedBatches`. Any other statement is ignored: `submitProof` records
    /// single-batch statements from the verifier's return value.
    /// @param _publicInput The verified public input.
    /// @param _chainHash The recursion chain hash of the verified proof.
    function markVerified(bytes32 _publicInput, bytes32 _chainHash) external override {
        if (msg.sender != GKR_WHIR_VERIFIER) {
            revert Unauthorized(msg.sender);
        }
        if (_isAcceptedChainHash(_chainHash, _acceptedAggregatedChainHashes())) {
            verifiedAggregates[_publicInput] = true;
            emit MarkedVerifiedAggregate(_publicInput, _chainHash);
        }
    }

    /// @inheritdoc IEraAirbenderV3Verifier
    function isVerified(address _chainAddress, bytes32 _publicInput) external view override returns (bool) {
        return verifiedPublicInputs[_chainAddress][_publicInput];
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

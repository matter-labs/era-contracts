// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {IVerifier} from "../chain-interfaces/IVerifier.sol";
import {Address} from "@openzeppelin/contracts-v4/utils/Address.sol";
import {
    ERA_AIRBENDER_V3_SUBMISSION_SLOT,
    IEraAirbenderV3Verifier
} from "../chain-interfaces/IEraAirbenderV3Verifier.sol";
import {IVerificationRegistry} from "../../vendor/airbender-v3/IVerificationRegistry.sol";
import {TransientPrimitivesLib} from "../../common/libraries/TransientPrimitives/TransientPrimitives.sol";
import {
    AirbenderV3SubmissionNotOpen,
    DeployFailed,
    InvalidProofFormat,
    UnacceptedChainHash,
    Unauthorized
} from "../../common/L1ContractErrors.sol";
import {PUBLIC_INPUT_SHIFT} from "../../common/Config.sol";
import {
    ERA_AIRBENDER_V3_CHAIN_HASH_0,
    ERA_AIRBENDER_V3_CHAIN_HASH_1,
    ERA_AIRBENDER_V3_CHAIN_HASH_2
} from "./EraAirbenderV3ChainHashes.sol";

/// @title Era Airbender v3 verifier
/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
/// @notice Deploys the imported `GkrWhirVerifier` with itself as its registry, records the public inputs it verifies
/// under an accepted recursion chain hash, and accepts a recorded public input of an Era batch, see
/// {docs/era-airbender-v3-verifier.md}.
contract EraAirbenderV3Verifier is IVerifier, IVerificationRegistry, IEraAirbenderV3Verifier {
    /// @notice Accepted chain hash of the EraVM program proof with no unrolled recursion layer.
    bytes32 public constant CHAIN_HASH_0 = ERA_AIRBENDER_V3_CHAIN_HASH_0;
    /// @notice Accepted chain hash of the EraVM program proof with one unrolled recursion layer.
    bytes32 public constant CHAIN_HASH_1 = ERA_AIRBENDER_V3_CHAIN_HASH_1;
    /// @notice Accepted chain hash of the EraVM program proof with two or more unrolled recursion layers.
    bytes32 public constant CHAIN_HASH_2 = ERA_AIRBENDER_V3_CHAIN_HASH_2;

    /// @notice Emitted when `GKR_WHIR_VERIFIER` records `publicInput`, verified under the chain hash `auxInput`.
    event MarkedVerified(bytes32 publicInput, bytes32 auxInput);

    /// @inheritdoc IEraAirbenderV3Verifier
    address public immutable override GKR_WHIR_VERIFIER;

    /// @inheritdoc IEraAirbenderV3Verifier
    address public immutable override VALIDATOR_TIMELOCK;

    /// @inheritdoc IEraAirbenderV3Verifier
    address public immutable override PERMISSIONLESS_VALIDATOR;

    bytes32 internal immutable VERIFICATION_KEY_HASH;

    mapping(bytes32 publicInput => bool verified) internal verifiedPublicInputs;

    /// @notice Deploys `GKR_WHIR_VERIFIER` with CREATE2 and a zero salt, with this contract as its registry.
    /// @param _gkrWhirVerifierCreationCode `GkrWhirVerifier`'s creation code, without constructor arguments.
    /// @param _setupData The setup data contract `GkrWhirVerifier` reads its setup from.
    /// @param _setupRuntimeHash The setup data contract's runtime hash.
    /// @param _finalPc The wrap program's final PC.
    /// @param _validatorTimelock The `ValidatorTimelock` allowed to submit proofs.
    /// @param _permissionlessValidator The `PermissionlessValidator` allowed to submit proofs.
    constructor(
        bytes memory _gkrWhirVerifierCreationCode,
        address _setupData,
        bytes32 _setupRuntimeHash,
        uint32 _finalPc,
        address _validatorTimelock,
        address _permissionlessValidator
    ) {
        VALIDATOR_TIMELOCK = _validatorTimelock;
        PERMISSIONLESS_VALIDATOR = _permissionlessValidator;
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
                _acceptedChainHashes()
            )
        );
    }

    /// @inheritdoc IEraAirbenderV3Verifier
    function submitProof(bytes calldata _proof) external override {
        if (msg.sender != VALIDATOR_TIMELOCK && msg.sender != PERMISSIONLESS_VALIDATOR) {
            revert Unauthorized(msg.sender);
        }
        TransientPrimitivesLib.set(ERA_AIRBENDER_V3_SUBMISSION_SLOT, 1);
        Address.functionCall(GKR_WHIR_VERIFIER, _proof);
        TransientPrimitivesLib.set(ERA_AIRBENDER_V3_SUBMISSION_SLOT, 0);
    }

    /// @notice Records that `GKR_WHIR_VERIFIER` verified `_publicInput` under the chain hash `_auxInput`.
    /// @dev Reverts unless `_auxInput` is an accepted chain hash, since `GkrWhirVerifier` does not check it, and unless
    /// called during `submitProof`, since anyone can call `GkrWhirVerifier`.
    /// @param _publicInput The verified public input: `keccak256(prevAirbenderCommitment || airbenderCommitment)`.
    /// @param _auxInput The recursion chain hash.
    function markVerified(bytes32 _publicInput, bytes32 _auxInput) external override {
        if (msg.sender != GKR_WHIR_VERIFIER) {
            revert Unauthorized(msg.sender);
        }
        if (TransientPrimitivesLib.getUint256(ERA_AIRBENDER_V3_SUBMISSION_SLOT) == 0) {
            revert AirbenderV3SubmissionNotOpen();
        }
        if (!_isAcceptedChainHash(_auxInput)) {
            revert UnacceptedChainHash(_auxInput);
        }
        verifiedPublicInputs[_publicInput] = true;
        emit MarkedVerified(_publicInput, _auxInput);
    }

    /// @inheritdoc IEraAirbenderV3Verifier
    function isVerified(bytes32 _publicInput) public view override returns (bool) {
        return verifiedPublicInputs[_publicInput];
    }

    /// @inheritdoc IVerifier
    /// @param _publicInputs `[keccak256(prevAirbenderCommitment || airbenderCommitment) >> PUBLIC_INPUT_SHIFT]`.
    /// @param _proof `[publicInput]`, the unshifted public input `GKR_WHIR_VERIFIER` verified.
    function verify(uint256[] calldata _publicInputs, uint256[] calldata _proof) external view returns (bool) {
        if (_proof.length != 1) {
            revert InvalidProofFormat();
        }
        if (_publicInputs.length != 1) {
            return false;
        }
        bytes32 publicInput = bytes32(_proof[0]);
        return (uint256(publicInput) >> PUBLIC_INPUT_SHIFT) == _publicInputs[0] && isVerified(publicInput);
    }

    /// @inheritdoc IVerifier
    /// @dev `keccak256(abi.encodePacked(keccak256(creationCode), setupRuntimeHash, finalPc, CHAIN_HASH_0..2))`, with
    /// `finalPc` as 4 bytes: 164 bytes, all independent of the deployment.
    function verificationKeyHash() external view returns (bytes32) {
        return VERIFICATION_KEY_HASH;
    }

    /// @dev Read by the constructor, so an override must not depend on state the constructor sets.
    function _acceptedChainHashes() internal view virtual returns (bytes32[3] memory) {
        return [CHAIN_HASH_0, CHAIN_HASH_1, CHAIN_HASH_2];
    }

    function _isAcceptedChainHash(bytes32 _chainHash) internal view returns (bool) {
        if (_chainHash == bytes32(0)) {
            return false;
        }
        bytes32[3] memory accepted = _acceptedChainHashes();
        uint256 count = accepted.length;
        for (uint256 i = 0; i < count; ++i) {
            if (_chainHash == accepted[i]) {
                return true;
            }
        }
        return false;
    }
}

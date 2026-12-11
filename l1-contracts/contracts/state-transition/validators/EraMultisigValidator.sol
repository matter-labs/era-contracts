// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ECDSAUpgradeable} from "@openzeppelin/contracts-upgradeable-v4/utils/cryptography/ECDSAUpgradeable.sol";
import {EIP712Upgradeable} from "@openzeppelin/contracts-upgradeable-v4/utils/cryptography/EIP712Upgradeable.sol";
import {MerkleProofUpgradeable} from "@openzeppelin/contracts-upgradeable-v4/utils/cryptography/MerkleProofUpgradeable.sol";
import {AddressHasNoCode} from "../../common/L1ContractErrors.sol";
import {
    AlreadySigned,
    ExecutionDelayNotConfigurable,
    InitializeNotAvailable,
    InvalidKeySignature,
    KeyAlreadyUsed,
    KeyNotInPool,
    MemberAlreadyExists,
    MemberDoesNotExist,
    NotEnoughSignatures,
    NotSigner
} from "../L1StateTransitionErrors.sol";
import {ValidatorTimelock} from "./ValidatorTimelock.sol";
import {IValidatorTimelock} from "./interfaces/IValidatorTimelock.sol";
import {IEraMultisigValidator} from "./interfaces/IEraMultisigValidator.sol";

/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
/// @notice A multisig wrapper around `ValidatorTimelock` that requires a threshold of approvals
/// before batch execution can proceed. Designed for Era chains (not ZKsync OS chains) that want
/// additional security through 2FA: independent nodes verify the execution and sign off on the
/// state transition before it can be finalized on L1. Members sign with one-time keys.
/// @dev This contract sits between the executor EOA and the `ValidatorTimelock`. Commit and prove
/// calls are forwarded directly, while execute calls require that enough multisig members have
/// pre-approved the exact execution parameters via `approveHash`.
/// @dev Expected to be deployed as a TransparentUpgradeableProxy.
/// @dev This contract does NOT enforce the timelock, it only forwards calls to the underlying `ValidatorTimelock`
/// after checking multisig approvals. The delay getters therefore read through to it and the setters revert.
contract EraMultisigValidator is IEraMultisigValidator, ValidatorTimelock, EIP712Upgradeable {
    /// @dev EIP-712 typehash for the ExecuteBatches struct.
    bytes32 internal constant EXECUTE_BATCHES_TYPEHASH =
        keccak256(
            "ExecuteBatches(address chainAddress,uint256 processBatchFrom,uint256 processBatchTo,bytes batchData)"
        );

    /// @dev EIP-712 typehash for the Approval struct, which a member's one-time key signs to approve a hash.
    bytes32 internal constant APPROVAL_TYPEHASH = keccak256("Approval(bytes32 keysRoot,bytes32 hash)");

    /// @inheritdoc IEraMultisigValidator
    address public override validatorTimelock;

    /// @dev Members and approvals from when members were plain addresses. Unused, kept for the storage layout.
    mapping(address => bool) private __DEPRECATED_executionMultisigMember;
    mapping(address => mapping(bytes32 => bool)) private __DEPRECATED_individualApprovals;
    mapping(bytes32 => address[]) private __DEPRECATED_hashApprovers;

    /// @inheritdoc IEraMultisigValidator
    uint256 public override threshold;

    /// @inheritdoc IEraMultisigValidator
    mapping(bytes32 keysRoot => bool isMember) public override executionMultisigMember;

    /// @inheritdoc IEraMultisigValidator
    mapping(address key => bool used) public override usedKeys;

    /// @inheritdoc IEraMultisigValidator
    mapping(bytes32 keysRoot => mapping(bytes32 hash => bool approved)) public override individualApprovals;

    /// @dev Members that have approved a given hash. Iterated at execution time to count only current members.
    mapping(bytes32 hash => bytes32[] keysRoots) internal hashApprovers;

    /// @dev Reserved storage space to allow for layout changes in future upgrades.
    uint256[40] private __gap;

    constructor(address _bridgeHub) ValidatorTimelock(_bridgeHub) {
        _disableInitializers();
    }

    /// @dev Disable the inherited 2-param `initialize` from `ValidatorTimelock` / `IValidatorTimelock`.
    function initialize(address, uint32) external pure override(ValidatorTimelock, IValidatorTimelock) {
        revert InitializeNotAvailable();
    }

    /// @inheritdoc IEraMultisigValidator
    function initialize(
        address _initialOwner,
        uint32 _initialExecutionDelay,
        address _validatorTimelock
    ) external initializer {
        _validatorTimelockInit(_initialOwner, _initialExecutionDelay);
        _initializeEraMultisig(_validatorTimelock);
    }

    /// @dev Shared initialization logic for EIP-712 and the validator timelock address.
    function _initializeEraMultisig(address _validatorTimelock) internal {
        // Initialize the required EIP-712 domain to generate signatures for batch hashes
        __EIP712_init("EraMultisigValidator", "1");
        if (_validatorTimelock.code.length == 0) {
            revert AddressHasNoCode(_validatorTimelock);
        }
        validatorTimelock = _validatorTimelock;
    }

    /// @inheritdoc IEraMultisigValidator
    function approveHash(
        bytes32 _keysRoot,
        bytes32 _hash,
        bytes calldata _signature,
        bytes32[] calldata _proof
    ) external {
        if (!executionMultisigMember[_keysRoot]) {
            revert NotSigner();
        }
        if (individualApprovals[_keysRoot][_hash]) {
            revert AlreadySigned();
        }
        // The key signs a digest computed here, never `_hash` itself: from a public key alone, anyone can make a valid
        // signature of some random hash, which would let them use up a key whose public key an approval exposed.
        (address key, ECDSAUpgradeable.RecoverError error) = ECDSAUpgradeable.tryRecover(
            approvalDigest(_keysRoot, _hash),
            _signature
        );
        if (error != ECDSAUpgradeable.RecoverError.NoError) {
            revert InvalidKeySignature();
        }
        if (!MerkleProofUpgradeable.verifyCalldata(_proof, _keysRoot, _keyLeaf(key))) {
            revert KeyNotInPool(_keysRoot, key);
        }
        if (usedKeys[key]) {
            revert KeyAlreadyUsed(key);
        }
        usedKeys[key] = true;
        individualApprovals[_keysRoot][_hash] = true;
        hashApprovers[_hash].push(_keysRoot);
        emit HashApproved(_keysRoot, key, _hash);
    }

    /// @inheritdoc IEraMultisigValidator
    function approvalDigest(bytes32 _keysRoot, bytes32 _hash) public view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(APPROVAL_TYPEHASH, _keysRoot, _hash)));
    }

    /// @inheritdoc IEraMultisigValidator
    function getApprovals(bytes32 _hash) public view returns (uint256) {
        uint256 count = 0;
        bytes32[] storage approvers = hashApprovers[_hash];
        uint256 length = approvers.length;
        for (uint256 i = 0; i < length; ++i) {
            if (executionMultisigMember[approvers[i]]) {
                ++count;
            }
        }
        return count;
    }

    /// @inheritdoc IEraMultisigValidator
    function changeThreshold(uint256 _newThreshold) external onlyOwner {
        threshold = _newThreshold;
        emit ThresholdChanged(_newThreshold);
    }

    /// @inheritdoc IEraMultisigValidator
    function changeExecutionMultisigMember(
        bytes32[] calldata _keysRootsToAdd,
        bytes32[] calldata _keysRootsToRemove
    ) external onlyOwner {
        uint256 removeLength = _keysRootsToRemove.length;
        for (uint256 i = 0; i < removeLength; ++i) {
            bytes32 keysRoot = _keysRootsToRemove[i];
            if (!executionMultisigMember[keysRoot]) {
                revert MemberDoesNotExist(keysRoot);
            }
            executionMultisigMember[keysRoot] = false;
            emit MultisigMemberChanged(keysRoot, false);
        }
        uint256 addLength = _keysRootsToAdd.length;
        for (uint256 i = 0; i < addLength; ++i) {
            bytes32 keysRoot = _keysRootsToAdd[i];
            if (executionMultisigMember[keysRoot]) {
                revert MemberAlreadyExists(keysRoot);
            }
            executionMultisigMember[keysRoot] = true;
            emit MultisigMemberChanged(keysRoot, true);
        }
    }

    /// @inheritdoc IValidatorTimelock
    /// @dev Skips `_recordBatchCommitment` since this contract is upstream of the downstream
    /// `ValidatorTimelock` which records and enforces the timelock itself.
    function commitBatchesSharedBridge(
        address _chainAddress,
        uint256,
        uint256,
        bytes calldata
    ) public override(ValidatorTimelock, IValidatorTimelock) onlyRole(_chainAddress, COMMITTER_ROLE) {
        _propagateToAddress(_getPropagationAddress(_chainAddress));
    }

    /// @inheritdoc IValidatorTimelock
    function submitAirbenderV3Proof(
        address _chainAddress,
        bytes calldata
    ) public override(ValidatorTimelock, IValidatorTimelock) onlyRole(_chainAddress, PROVER_ROLE) {
        _propagateToAddress(_getPropagationAddress(_chainAddress));
    }

    /// @inheritdoc IValidatorTimelock
    function recordAirbenderV3AggregatedBatches(
        address _chainAddress,
        bytes32[] calldata
    ) public override(ValidatorTimelock, IValidatorTimelock) onlyRole(_chainAddress, PROVER_ROLE) {
        _propagateToAddress(_getPropagationAddress(_chainAddress));
    }

    /// @inheritdoc IValidatorTimelock
    /// @dev In addition to the base role check, this override requires that the execution parameters
    /// have been approved by at least `threshold` multisig members before forwarding.
    function executeBatchesSharedBridge(
        address _chainAddress,
        uint256 _processBatchFrom,
        uint256 _processBatchTo,
        bytes calldata _batchData
    ) public override(ValidatorTimelock, IValidatorTimelock) onlyRole(_chainAddress, EXECUTOR_ROLE) {
        bytes32 approvedHash = calculateHash(_chainAddress, _processBatchFrom, _processBatchTo, _batchData);
        if (getApprovals(approvedHash) < threshold) {
            revert NotEnoughSignatures();
        }
        _propagateToAddress(_getPropagationAddress(_chainAddress));
    }

    /// @dev Returns `validatorTimelock` so that all inherited forwarding functions route calls
    /// to the downstream `ValidatorTimelock` rather than directly to the ZK chain.
    function _getPropagationAddress(address) internal view override returns (address) {
        return validatorTimelock;
    }

    /// @inheritdoc IValidatorTimelock
    /// @dev Reads the downstream `ValidatorTimelock`, which enforces the delay. Local storage is unused.
    function executionDelay() public view override(ValidatorTimelock, IValidatorTimelock) returns (uint32) {
        return IValidatorTimelock(validatorTimelock).executionDelay();
    }

    /// @inheritdoc IValidatorTimelock
    /// @dev Read through to the downstream `ValidatorTimelock`, see `executionDelay`.
    function chainExecutionDelay(
        address _chainAddress
    ) public view override(ValidatorTimelock, IValidatorTimelock) returns (uint32) {
        return IValidatorTimelock(validatorTimelock).chainExecutionDelay(_chainAddress);
    }

    /// @inheritdoc IValidatorTimelock
    /// @dev Read through to the downstream `ValidatorTimelock`, see `executionDelay`.
    function getExecutionDelay(
        address _chainAddress
    ) public view override(ValidatorTimelock, IValidatorTimelock) returns (uint32) {
        return IValidatorTimelock(validatorTimelock).getExecutionDelay(_chainAddress);
    }

    /// @dev Disabled: writing here would not affect the enforced delay. Set it on the downstream timelock.
    function setExecutionDelay(uint32) external pure override(ValidatorTimelock, IValidatorTimelock) {
        revert ExecutionDelayNotConfigurable();
    }

    /// @dev Disabled, see `setExecutionDelay`.
    function increaseChainExecutionDelay(
        address,
        uint32
    ) external pure override(ValidatorTimelock, IValidatorTimelock) {
        revert ExecutionDelayNotConfigurable();
    }

    /// @dev Disabled, see `setExecutionDelay`.
    function setChainExecutionDelay(address, uint32) external pure override(ValidatorTimelock, IValidatorTimelock) {
        revert ExecutionDelayNotConfigurable();
    }

    /// @inheritdoc IEraMultisigValidator
    function calculateHash(
        address _chainAddress,
        uint256 _processBatchFrom,
        uint256 _processBatchTo,
        bytes calldata _batchData
    ) public view returns (bytes32) {
        return
            _hashTypedDataV4(
                keccak256(
                    abi.encode(
                        EXECUTE_BATCHES_TYPEHASH,
                        _chainAddress,
                        _processBatchFrom,
                        _processBatchTo,
                        keccak256(_batchData)
                    )
                )
            );
    }

    /// @dev The leaf of `_key` in a pool's Merkle tree, as in OpenZeppelin's `StandardMerkleTree` of `address` values.
    function _keyLeaf(address _key) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(_key))));
    }
}

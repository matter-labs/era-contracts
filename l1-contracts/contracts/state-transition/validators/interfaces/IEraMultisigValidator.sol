// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IValidatorTimelock} from "./IValidatorTimelock.sol";

/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
/// @notice Execution multisig whose members sign with one-time keys. A member is the Merkle root of its pool of
/// one-time key addresses.
interface IEraMultisigValidator is IValidatorTimelock {
    /// @notice Emitted when a member approves a batch execution hash.
    /// @param keysRoot The approving member.
    /// @param key The one-time key that signed the approval. It can't sign again.
    /// @param hash The approved batch execution hash.
    event HashApproved(bytes32 indexed keysRoot, address indexed key, bytes32 indexed hash);

    /// @notice Emitted when the approval threshold is changed.
    /// @param newThreshold The new threshold value.
    event ThresholdChanged(uint256 newThreshold);

    /// @notice Emitted when a member is added or removed.
    /// @param keysRoot The Merkle root of the member's one-time key pool.
    /// @param isMember Whether the root is now a member.
    event MultisigMemberChanged(bytes32 indexed keysRoot, bool isMember);

    /// @notice The downstream `ValidatorTimelock` to which calls are forwarded.
    function validatorTimelock() external view returns (address);

    /// @notice Whether the Merkle root of a one-time key pool is a member of the execution multisig.
    function executionMultisigMember(bytes32 _keysRoot) external view returns (bool);

    /// @notice Whether a one-time key has already signed an approval.
    function usedKeys(address _key) external view returns (bool);

    /// @notice Whether a member has approved a given execution hash.
    function individualApprovals(bytes32 _keysRoot, bytes32 _hash) external view returns (bool);

    /// @notice Returns the number of approvals for a given hash from current members. Approvals from removed members
    /// are not counted.
    /// @param _hash The execution hash to query.
    function getApprovals(bytes32 _hash) external view returns (uint256);

    /// @notice The number of approvals required before `executeBatchesSharedBridge` can proceed.
    function threshold() external view returns (uint256);

    /// @notice Initializer for a fresh proxy deployment.
    /// @param _initialOwner The initial owner of this contract.
    /// @param _initialExecutionDelay The initial execution delay for the timelock.
    /// @param _validatorTimelock The address of the downstream `ValidatorTimelock` (must be a deployed contract).
    function initialize(address _initialOwner, uint32 _initialExecutionDelay, address _validatorTimelock) external;

    /// @notice Records a member's approval of an execution hash, signed by an unused key from the member's pool.
    /// Anyone can submit it: the signature authorizes the approval.
    /// @dev Reverts if `_keysRoot` is not a member or has already approved `_hash`, if the signature is invalid, or if
    /// the signing key is not in the pool or has already been used.
    /// @param _keysRoot The approving member.
    /// @param _hash The execution hash to approve (computed via `calculateHash`).
    /// @param _signature The one-time key's 65-byte ECDSA signature of `approvalDigest(_keysRoot, _hash)`.
    /// @param _proof The Merkle proof that the signing key is in the pool committed to by `_keysRoot`.
    function approveHash(
        bytes32 _keysRoot,
        bytes32 _hash,
        bytes calldata _signature,
        bytes32[] calldata _proof
    ) external;

    /// @notice The digest a member's one-time key signs to approve `_hash`: the EIP-712 hash of
    /// `Approval(bytes32 keysRoot,bytes32 hash)`. It ties the signature to the member, this contract and the chain.
    /// @param _keysRoot The approving member.
    /// @param _hash The execution hash to approve.
    function approvalDigest(bytes32 _keysRoot, bytes32 _hash) external view returns (bytes32);

    /// @notice Updates the number of approvals required for execution.
    /// @param _newThreshold The new approval threshold.
    function changeThreshold(uint256 _newThreshold) external;

    /// @notice Adds and/or removes members of the execution multisig. Removals are applied first, so a member rotates
    /// to a new pool by removing its old root and adding the new one in one call.
    /// @param _keysRootsToAdd Merkle roots of the pools to grant membership.
    /// @param _keysRootsToRemove Merkle roots of the pools to revoke membership.
    function changeExecutionMultisigMember(
        bytes32[] calldata _keysRootsToAdd,
        bytes32[] calldata _keysRootsToRemove
    ) external;

    /// @notice Computes the EIP-712 digest used for multisig approval of a batch execution.
    /// @param _chainAddress The address of the ZK chain.
    /// @param _processBatchFrom The first batch number in the range.
    /// @param _processBatchTo The last batch number in the range.
    /// @param _batchData The batch execution data.
    /// @return The EIP-712 typed data hash of the execution parameters.
    function calculateHash(
        address _chainAddress,
        uint256 _processBatchFrom,
        uint256 _processBatchTo,
        bytes calldata _batchData
    ) external view returns (bytes32);
}

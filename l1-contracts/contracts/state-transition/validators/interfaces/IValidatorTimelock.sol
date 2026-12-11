// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IL1Bridgehub} from "../../../core/bridgehub/IL1Bridgehub.sol";
import {IExecutor} from "../../chain-interfaces/IExecutor.sol";
import {ICommitter} from "../../chain-interfaces/ICommitter.sol";
import {IChainUpgrader} from "../../chain-interfaces/IChainUpgrader.sol";

/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
/// @dev Note: In our CTM we have a single implementation of ValidatorTimelock for everyone,
/// so the interface must remain backwards compatible as the same timelock is utilized
/// for chains with different protocol versions.
interface IValidatorTimelock is IExecutor, ICommitter, IChainUpgrader {
    /// @notice Struct specifying which validator roles to grant or revoke in a single call.
    /// @param rotatePrecommitterRole Whether to rotate the PRECOMMITTER_ROLE.
    /// @param rotateCommitterRole Whether to rotate the COMMITTER_ROLE.
    /// @param rotateReverterRole Whether to rotate the REVERTER_ROLE.
    /// @param rotateProverRole Whether to rotate the PROVER_ROLE.
    /// @param rotateExecutorRole Whether to rotate the EXECUTOR_ROLE.
    /// @param rotateUpgraderRole Whether to rotate the UPGRADER_ROLE.
    struct ValidatorRotationParams {
        bool rotatePrecommitterRole;
        bool rotateCommitterRole;
        bool rotateReverterRole;
        bool rotateProverRole;
        bool rotateExecutorRole;
        bool rotateUpgraderRole;
    }

    /// @notice The ecosystem-wide delay between committing and executing batches is changed.
    event NewExecutionDelay(uint256 _newExecutionDelay);

    /// @notice The chain-specific delay between committing and executing batches is changed.
    /// @param _chainAddress The address of the ZK chain (i.e. its DiamondProxy) the delay belongs to.
    /// @param _newExecutionDelay The new chain-specific execution delay.
    event NewChainExecutionDelay(address indexed _chainAddress, uint256 _newExecutionDelay);

    /// @notice Role hash for addresses allowed to precommit batches on a chain.
    function PRECOMMITTER_ROLE() external view returns (bytes32);
    /// @notice Role hash for addresses allowed to commit batches on a chain.
    function COMMITTER_ROLE() external view returns (bytes32);
    /// @notice Role hash for addresses allowed to revert batches on a chain.
    function REVERTER_ROLE() external view returns (bytes32);
    /// @notice Role hash for addresses allowed to prove batches on a chain.
    function PROVER_ROLE() external view returns (bytes32);
    /// @notice Role hash for addresses allowed to execute batches on a chain.
    function EXECUTOR_ROLE() external view returns (bytes32);
    /// @notice Role hash for addresses allowed to upgrade chains.
    function UPGRADER_ROLE() external view returns (bytes32);
    /// @notice Optional admin role hash for managing PRECOMMITTER_ROLE assignments.
    /// @dev Note, that it is optional, meaning that by default the admin role is held by the chain admin
    function OPTIONAL_PRECOMMITTER_ADMIN_ROLE() external view returns (bytes32);
    /// @notice Optional admin role hash for managing COMMITTER_ROLE assignments.
    /// @dev Note, that it is optional, meaning that by default the admin role is held by the chain admin
    function OPTIONAL_COMMITTER_ADMIN_ROLE() external view returns (bytes32);
    /// @notice Optional admin role hash for managing REVERTER_ROLE assignments.
    /// @dev Note, that it is optional, meaning that by default the admin role is held by the chain admin
    function OPTIONAL_REVERTER_ADMIN_ROLE() external view returns (bytes32);
    /// @notice Optional admin role hash for managing PROVER_ROLE assignments.
    /// @dev Note, that it is optional, meaning that by default the admin role is held by the chain admin
    function OPTIONAL_PROVER_ADMIN_ROLE() external view returns (bytes32);
    /// @notice Optional admin role hash for managing EXECUTOR_ROLE assignments.
    /// @dev Note, that it is optional, meaning that by default the admin role is held by the chain admin
    function OPTIONAL_EXECUTOR_ADMIN_ROLE() external view returns (bytes32);
    /// @notice Optional admin role hash for managing UPGRADER_ROLE assignments.
    /// @dev Note, that it is optional, meaning that by default the admin role is held by the chain admin
    function OPTIONAL_UPGRADER_ADMIN_ROLE() external view returns (bytes32);

    /// @notice The address of the bridgehub
    function BRIDGE_HUB() external view returns (IL1Bridgehub);
    /// @notice The maximal execution delay that either the ecosystem owner or a chain admin can set.
    function MAX_EXECUTION_DELAY() external view returns (uint32);
    /// @dev The ecosystem-wide delay between committing and executing batches. A lower bound per chain.
    function executionDelay() external view returns (uint32);
    /// @dev The chain-specific delay, `0` if unset. Use `getExecutionDelay` for the enforced value.
    /// @param _chainAddress The address of the ZK chain (i.e. its DiamondProxy).
    function chainExecutionDelay(address _chainAddress) external view returns (uint32);
    /// @notice The delay enforced for `_chainAddress`: `max(executionDelay, chainExecutionDelay)`.
    /// @param _chainAddress The address of the ZK chain (i.e. its DiamondProxy).
    function getExecutionDelay(address _chainAddress) external view returns (uint32);
    /// @dev Part of the IBase interface. Not used in this contract.
    function getName() external pure returns (string memory);

    /// @notice Initializer for the contract.
    /// @dev Expected to be delegatecalled in the constructor of the TransparentUpgradeableProxy
    /// @param _initialOwner The initial owner of the Validator timelock.
    /// @param _initialExecutionDelay The initial execution delay, i.e. minimal time between a batch is committed and executed.
    function initialize(address _initialOwner, uint32 _initialExecutionDelay) external;
    /// @dev Set the ecosystem-wide delay. Owner only, capped by `MAX_EXECUTION_DELAY`.
    function setExecutionDelay(uint32 _executionDelay) external;
    /// @notice Raises the execution delay of a single chain. Chain admin only.
    /// @param _chainAddress The address of the ZK chain (i.e. its DiamondProxy).
    /// @param _newExecutionDelay The new delay. Must exceed `getExecutionDelay` and not `MAX_EXECUTION_DELAY`.
    /// @dev Only ever increases. Lowering it again requires the owner via `setChainExecutionDelay`.
    function increaseChainExecutionDelay(address _chainAddress, uint32 _newExecutionDelay) external;
    /// @notice Sets a chain's execution delay to any value, including a lower one. Owner only.
    /// @param _chainAddress The address of the ZK chain (i.e. its DiamondProxy).
    /// @param _newExecutionDelay The new delay, capped by `MAX_EXECUTION_DELAY`.
    /// @dev The only way to decrease a delay a chain admin has increased.
    function setChainExecutionDelay(address _chainAddress, uint32 _newExecutionDelay) external;
    /// @dev Returns the timestamp when `_l2BatchNumber` was committed.
    function getCommittedBatchTimestamp(address _chainAddress, uint256 _l2BatchNumber) external view returns (uint256);

    /// @notice Revokes the specified validator roles for a given validator on the target chain.
    /// @param _chainAddress The address identifier of the ZK chain.
    /// @param _validator The address of the validator to update.
    /// @param params Flags indicating which roles to revoke.
    /// @dev Note that the access control is managed by the inner `revokeRole` functions.
    function removeValidatorRoles(
        address _chainAddress,
        address _validator,
        ValidatorRotationParams memory params
    ) external;
    /// @notice Convenience wrapper to revoke all validator roles for a given validator on the target chain.
    /// @param _chainAddress The address identifier of the ZK chain.
    /// @param _validator The address of the validator to remove.
    function removeValidator(address _chainAddress, address _validator) external;
    /// @notice Convenience wrapper to revoke all validator roles for a given validator on the target chain.
    /// @param _chainId The chain Id of the ZK chain.
    /// @param _validator The address of the validator to remove.
    function removeValidatorForChainId(uint256 _chainId, address _validator) external;
    /// @notice Grants the specified validator roles for a given validator on the target chain.
    /// @param _chainAddress The address identifier of the ZK chain.
    /// @param _validator The address of the validator to update.
    /// @param params Flags indicating which roles to grant.
    function addValidatorRoles(
        address _chainAddress,
        address _validator,
        ValidatorRotationParams memory params
    ) external;
    /// @notice Convenience wrapper to grant all validator roles for a given validator on the target chain.
    /// @param _chainAddress The address identifier of the ZK chain.
    /// @param _validator The address of the validator to add.
    function addValidator(address _chainAddress, address _validator) external;
    /// @notice Convenience wrapper to grant all validator roles for a given validator on the target chain.
    /// @param _chainId The chain Id of the ZK chain.
    /// @param _validator The address of the validator to add.
    function addValidatorForChainId(uint256 _chainId, address _validator) external;
    /// @notice Convenience wrapper to retrieve whether a certain address has a role for a chain.
    /// @param _chainId The chain Id of the ZK chain.
    /// @param _role The bytes32 ID of the role.
    /// @param _address The address that may have the role.
    function hasRoleForChainId(uint256 _chainId, bytes32 _role, address _address) external view returns (bool);

    /// @notice Submits `_proof` to the chain's Airbender v3 verifier, which records its public input for the chain's
    /// `proveBatchesSharedBridge`, see {docs/era-airbender-v3-verifier.md}.
    /// @param _chainAddress The chain whose Airbender v3 verifier receives the proof.
    /// @param _proof The proof, without a selector.
    function submitAirbenderV3Proof(address _chainAddress, bytes calldata _proof) external;

    /// @notice Has the chain's Airbender v3 verifier record each of `_batchPublicInputs` for the chain's
    /// `proveBatchesSharedBridge`, once their `keccak256` was verified by sending an aggregated proof to its
    /// `GkrWhirVerifier` directly, see {docs/era-airbender-v3-verifier.md}.
    /// @param _chainAddress The chain whose Airbender v3 verifier records the batch public inputs.
    /// @param _batchPublicInputs The public inputs of the aggregated batch proofs, in the aggregator's order.
    function recordAirbenderV3AggregatedBatches(address _chainAddress, bytes32[] calldata _batchPublicInputs) external;

    // Chain interaction functions
    /// @dev Make a call to the zkChain diamond contract with the same calldata.
    function precommitSharedBridge(address _chainAddress, uint256 _l2BlockNumber, bytes calldata _l2Block) external;
    /// @dev Records the timestamp for all provided committed batches and make
    /// a call to the zkChain diamond contract with the same calldata.
    function commitBatchesSharedBridge(
        address _chainAddress,
        uint256 _processBatchFrom,
        uint256 _processBatchTo,
        bytes calldata _batchData
    ) external;
    /// @dev Make a call to the zkChain diamond contract with the same calldata.
    /// Note: If the batch is reverted, it needs to be committed first before the execution.
    /// So it's safe to not override the committed batches.
    function revertBatchesSharedBridge(address _chainAddress, uint256 _newLastBatch) external;
    /// @dev Make a call to the zkChain diamond contract with the same calldata.
    /// Note: We don't track the time when batches are proven, since all information about
    /// the batch is known on the commit stage and the proved is not finalized (may be reverted).
    function proveBatchesSharedBridge(
        address _chainAddress,
        uint256 _processBatchFrom,
        uint256 _processBatchTo,
        bytes calldata _proofData
    ) external;
    /// @dev Check that batches were committed at least X time ago and
    /// make a call to the zkChain diamond contract with the same calldata.
    /// @dev Settlement fee payer address is encoded within _batchData to maintain interface stability.
    function executeBatchesSharedBridge(
        address _chainAddress,
        uint256 _processBatchFrom,
        uint256 _processBatchTo,
        bytes calldata _batchData
    ) external;
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ReentrancyGuard} from "../../common/ReentrancyGuard.sol";
import {IExecutor} from "../chain-interfaces/IExecutor.sol";
import {ICommitter} from "../chain-interfaces/ICommitter.sol";
import {IGetters} from "../chain-interfaces/IGetters.sol";
import {IL1Bridgehub} from "../../core/bridgehub/IL1Bridgehub.sol";
import {AirbenderV3Submission} from "../libraries/AirbenderV3Submission.sol";
import {NotAZKChain} from "../../common/L1ContractErrors.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable-v4/proxy/utils/Initializable.sol";

/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
/// @notice Smart contract used as an entry point for settling batches in Priority Mode.
/// It allows anyone to commit, prove, and execute batches in one go.
///
/// @dev The smart contract is intended to be used for Stage 1 ZK chains when their operators
/// fail to process priority transactions and priority mode is activated.
/// The chain contract is responsible for enforcing proper access control
/// (i.e., ensuring that only this contract can settle batches after Priority Mode is entered).
/// @dev Expected to be deployed as a TransparentUpgradeableProxy.
contract PermissionlessValidator is ReentrancyGuard, Initializable {
    /// @notice The bridgehub the chains passed to `settleBatchesWithAirbenderV3Proof` must be registered in.
    IL1Bridgehub public immutable BRIDGE_HUB;

    /// @param _bridgehub The bridgehub of the chains this contract settles.
    constructor(address _bridgehub) {
        BRIDGE_HUB = IL1Bridgehub(_bridgehub);
        // Disable initialization to prevent Parity hack.
        _disableInitializers();
    }

    /// @notice Initializes the contract.
    function initialize() external initializer reentrancyGuardInitializer {}

    /// @notice Commit, prove, and execute the same batch range atomically.
    /// @param _chainAddress The ZKsync chain contract address where to settle batches.
    /// @param _processBatchFrom The first batch in the range.
    /// @param _processBatchTo The last batch in the range.
    /// @param _commitData The calldata blob for the commit step.
    /// @param _proveData The calldata blob for the prove step.
    /// @param _executeData The calldata blob for the execute step.
    function settleBatchesSharedBridge(
        address _chainAddress,
        uint256 _processBatchFrom,
        uint256 _processBatchTo,
        bytes calldata _commitData,
        bytes calldata _proveData,
        bytes calldata _executeData
    ) external nonReentrant {
        _settle({
            _chainAddress: _chainAddress,
            _processBatchFrom: _processBatchFrom,
            _processBatchTo: _processBatchTo,
            _commitData: _commitData,
            _proveData: _proveData,
            _executeData: _executeData
        });
    }

    /// @notice `settleBatchesSharedBridge`, first submitting `_airbenderV3Proof` to the chain's Airbender v3 verifier.
    /// @dev The chain must be registered in `BRIDGE_HUB`: the Airbender v3 verifier only accepts submissions through
    /// this contract and the `ValidatorTimelock`. A chain that is not in priority mode rejects the commit, which reverts
    /// the submission with it.
    /// @param _chainAddress The ZKsync chain contract address where to settle batches.
    /// @param _processBatchFrom The first batch in the range.
    /// @param _processBatchTo The last batch in the range.
    /// @param _commitData The calldata blob for the commit step.
    /// @param _proveData The calldata blob for the prove step.
    /// @param _executeData The calldata blob for the execute step.
    /// @param _airbenderV3Proof The Airbender v3 proof, without a selector.
    function settleBatchesWithAirbenderV3Proof(
        address _chainAddress,
        uint256 _processBatchFrom,
        uint256 _processBatchTo,
        bytes calldata _commitData,
        bytes calldata _proveData,
        bytes calldata _executeData,
        bytes calldata _airbenderV3Proof
    ) external nonReentrant {
        if (BRIDGE_HUB.getZKChain(IGetters(_chainAddress).getChainId()) != _chainAddress) {
            revert NotAZKChain(_chainAddress);
        }
        AirbenderV3Submission.submit(_chainAddress, _airbenderV3Proof);
        _settle({
            _chainAddress: _chainAddress,
            _processBatchFrom: _processBatchFrom,
            _processBatchTo: _processBatchTo,
            _commitData: _commitData,
            _proveData: _proveData,
            _executeData: _executeData
        });
    }

    function _settle(
        address _chainAddress,
        uint256 _processBatchFrom,
        uint256 _processBatchTo,
        bytes calldata _commitData,
        bytes calldata _proveData,
        bytes calldata _executeData
    ) internal {
        ICommitter(_chainAddress).commitBatchesSharedBridge(
            _chainAddress,
            _processBatchFrom,
            _processBatchTo,
            _commitData
        );
        IExecutor(_chainAddress).proveBatchesSharedBridge(
            _chainAddress,
            _processBatchFrom,
            _processBatchTo,
            _proveData
        );
        IExecutor(_chainAddress).executeBatchesSharedBridge(
            _chainAddress,
            _processBatchFrom,
            _processBatchTo,
            _executeData
        );
    }
}

// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {ZKChainBase} from "./ZKChainBase.sol";
import {IChainConfig} from "../../chain-interfaces/IChainConfig.sol";
import {IChainConfigChanges} from "../../chain-interfaces/IChainConfigChanges.sol";
import {ISelfDescribingFacet} from "../../chain-interfaces/ISelfDescribingFacet.sol";
import {IChainTypeManager} from "../../IChainTypeManager.sol";
import {RollupDAManager} from "../../data-availability/RollupDAManager.sol";
import {IServerNotifier} from "../../../governance/IServerNotifier.sol";
import {L2DACommitmentScheme, PubdataContent} from "../../../common/Config.sol";
import {
    ChainConfigUpdateMismatch,
    DuplicateChainConfigChange,
    EmptyChainConfigUpdate,
    MalformedChainConfigChange,
    Unauthorized,
    UnsupportedChainConfigChange
} from "../../../common/L1ContractErrors.sol";

// While formally the following import is not used, it is needed to inherit documentation from it
import {IZKChainBase} from "../../chain-interfaces/IZKChainBase.sol";

/// @title ChainConfig Contract applies the chain's configuration updates scheduled on the ServerNotifier.
/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
contract ChainConfigFacet is ZKChainBase, IChainConfig, ISelfDescribingFacet {
    /// @notice An update decoded from its `IChainConfigChanges` calls.
    /// @dev A `sets*` flag marks a field the update lists; the value next to it is meaningful only then.
    // solhint-disable-next-line gas-struct-packing
    struct DecodedChainConfigUpdate {
        bool setsDAValidatorPair;
        address l1DAValidator;
        L2DACommitmentScheme l2DACommitmentScheme;
        bool setsPubdataContent;
        PubdataContent pubdataContent;
        bool setsMaxTxGasLimit;
        uint64 maxTxGasLimit;
        bool setsL1TxFiltering;
        bool l1TxFilteringEnabled;
        bool setsLargeContracts;
        bool largeContractsEnabled;
    }

    /// @inheritdoc IZKChainBase
    // solhint-disable-next-line const-name-snakecase
    string public constant override getName = "ChainConfigFacet";

    /// @notice The RollupDAManager that lists the DA validator pairs a permanent rollup may use.
    /// @dev Internal: AdminFacet serves the `ROLLUP_DA_MANAGER()` getter.
    RollupDAManager internal immutable ROLLUP_DA_MANAGER;

    constructor(RollupDAManager _rollupDAManager) {
        ROLLUP_DA_MANAGER = _rollupDAManager;
    }

    /// @notice Checks that the message sender is the chain admin, the chain type manager or its ValidatorTimelock.
    /// @dev Unlike `onlyAdminOrChainTypeManagerOrValidator`, a validator whitelisted on the chain directly is not
    /// accepted: the ValidatorTimelock checks the caller's `UPGRADER_ROLE` before it forwards the call.
    modifier onlyAdminOrChainTypeManagerOrValidatorTimelock() {
        if (
            msg.sender != s.admin &&
            msg.sender != s.chainTypeManager &&
            msg.sender != IChainTypeManager(s.chainTypeManager).validatorTimelockPostV29()
        ) {
            revert Unauthorized(msg.sender);
        }
        _;
    }

    /// @inheritdoc IChainConfig
    function validateChainConfigUpdate(bytes[] calldata _changes) external view notPriorityMode {
        _validateChainConfigChanges(_decodeChainConfigChanges(_changes));
    }

    /// @inheritdoc IChainConfig
    // The only state-changing external call goes to the CTM's ServerNotifier, which does not call back.
    // slither-disable-next-line reentrancy-no-eth
    function applyChainConfigUpdate(
        address, // _chainAddress (unused in this specific implementation)
        bytes[] calldata _expectedChanges
    ) external onlyAdminOrChainTypeManagerOrValidatorTimelock onlySettlementLayer notPriorityMode {
        bytes[] memory scheduledChanges = IServerNotifier(IChainTypeManager(s.chainTypeManager).serverNotifierAddress())
            .consumeChainConfigUpdate(s.chainId);
        bytes32 scheduledHash = keccak256(abi.encode(scheduledChanges));
        bytes32 expectedHash = keccak256(abi.encode(_expectedChanges));
        if (scheduledHash != expectedHash) {
            revert ChainConfigUpdateMismatch(expectedHash, scheduledHash);
        }

        DecodedChainConfigUpdate memory changes = _decodeChainConfigChanges(_expectedChanges);
        // The chain's state may have changed since the update was scheduled.
        _validateChainConfigChanges(changes);

        if (changes.setsDAValidatorPair) {
            _setDAValidatorPair(changes.l1DAValidator, changes.l2DACommitmentScheme);
        }

        // The DA pair is not part of the config hash: the committer checks it per batch, so it needs no boundary.
        bytes32 oldConfigHash = _getZKsyncOSChainConfigHash();
        if (changes.setsPubdataContent) {
            _setPubdataContent(changes.pubdataContent);
        }
        if (changes.setsMaxTxGasLimit) {
            _setZKsyncOSMaxTxGasLimit(changes.maxTxGasLimit);
        }
        if (changes.setsL1TxFiltering) {
            _setZKsyncOSL1TxFiltering(changes.l1TxFilteringEnabled);
        }
        if (changes.setsLargeContracts) {
            _setZKsyncOSLargeContractsEnabled(changes.largeContractsEnabled);
        }
        if (_getZKsyncOSChainConfigHash() != oldConfigHash) {
            _enforceNoUnverifiedBatchesForChainConfigUpdate();
        }

        emit ChainConfigUpdateApplied(_expectedChanges);
    }

    /// @notice Decodes the `IChainConfigChanges` calls of an update.
    /// @param _changes The calls to decode: at least one, each exactly the calldata of a supported setter and each
    /// field at most once.
    /// @return changes The fields the update lists.
    function _decodeChainConfigChanges(
        bytes[] calldata _changes
    ) internal pure returns (DecodedChainConfigUpdate memory changes) {
        uint256 length = _changes.length;
        if (length == 0) {
            revert EmptyChainConfigUpdate();
        }
        for (uint256 i = 0; i < length; ++i) {
            bytes4 selector = bytes4(_changes[i]);
            if (selector == IChainConfigChanges.setDAValidatorPair.selector) {
                changes.setsDAValidatorPair = _markChanged(changes.setsDAValidatorPair, selector);
                (changes.l1DAValidator, changes.l2DACommitmentScheme) = abi.decode(
                    _arguments(_changes[i], 2),
                    (address, L2DACommitmentScheme)
                );
            } else if (selector == IChainConfigChanges.setPubdataContent.selector) {
                changes.setsPubdataContent = _markChanged(changes.setsPubdataContent, selector);
                changes.pubdataContent = abi.decode(_arguments(_changes[i], 1), (PubdataContent));
            } else if (selector == IChainConfigChanges.setZKsyncOSMaxTxGasLimit.selector) {
                changes.setsMaxTxGasLimit = _markChanged(changes.setsMaxTxGasLimit, selector);
                changes.maxTxGasLimit = abi.decode(_arguments(_changes[i], 1), (uint64));
            } else if (selector == IChainConfigChanges.setZKsyncOSL1TxFiltering.selector) {
                changes.setsL1TxFiltering = _markChanged(changes.setsL1TxFiltering, selector);
                changes.l1TxFilteringEnabled = abi.decode(_arguments(_changes[i], 1), (bool));
            } else if (selector == IChainConfigChanges.setZKsyncOSLargeContractsEnabled.selector) {
                changes.setsLargeContracts = _markChanged(changes.setsLargeContracts, selector);
                changes.largeContractsEnabled = abi.decode(_arguments(_changes[i], 1), (bool));
            } else {
                revert UnsupportedChainConfigChange(selector);
            }
        }
    }

    /// @notice Returns the ABI-encoded arguments of a change, reverting unless the change is exactly as long as its
    /// setter's calldata.
    /// @dev Every setter takes static arguments, one word each.
    /// @param _change The change.
    /// @param _argumentCount The number of arguments its setter takes.
    /// @return The change without its selector.
    function _arguments(bytes calldata _change, uint256 _argumentCount) internal pure returns (bytes calldata) {
        if (_change.length != 4 + 32 * _argumentCount) {
            revert MalformedChainConfigChange(bytes4(_change));
        }
        return _change[4:];
    }

    /// @notice Reverts if a field is listed twice.
    /// @param _alreadyListed Whether an earlier change listed the field.
    /// @param _selector The selector of the change.
    /// @return Always `true`, the field's new `sets*` flag.
    function _markChanged(bool _alreadyListed, bytes4 _selector) internal pure returns (bool) {
        if (_alreadyListed) {
            revert DuplicateChainConfigChange(_selector);
        }
        return true;
    }

    /// @notice Runs the checks of the setters of the fields an update lists.
    /// @param _changes The decoded update.
    function _validateChainConfigChanges(DecodedChainConfigUpdate memory _changes) internal view {
        if (_changes.setsDAValidatorPair) {
            _validateDAValidatorPair(ROLLUP_DA_MANAGER, _changes.l1DAValidator, _changes.l2DACommitmentScheme);
        }
        if (_changes.setsPubdataContent) {
            _validatePubdataContentChange();
        }
        if (_changes.setsMaxTxGasLimit) {
            _validateZKsyncOSMaxTxGasLimit(_changes.maxTxGasLimit);
        }
        if (_changes.setsL1TxFiltering) {
            _validateZKsyncOSL1TxFiltering(_changes.l1TxFilteringEnabled);
        }
    }

    /// @inheritdoc ISelfDescribingFacet
    /// @dev GENERATED by `yarn l1 facet-selectors --fix` from this facet's ABI: every externally
    ///      served function except the unregistered helper views `getName()` and `selectors()`
    ///      (see `Utils.getAllSelectors`), in ascending selector order. Guarded against drift by
    ///      FacetSelfDescription.t.sol and `yarn l1 facet-selectors --check`.
    function selectors() public pure returns (bytes4[] memory result) {
        uint32[2] memory list = [
            // applyChainConfigUpdate(address,bytes[])
            uint32(0xa22be6d9),
            // validateChainConfigUpdate(bytes[])
            uint32(0xa781bca8)
        ];
        uint256 count = list.length;
        result = new bytes4[](count);
        for (uint256 i = 0; i < count; ++i) {
            result[i] = bytes4(list[i]);
        }
    }
}

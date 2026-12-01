// SPDX-License-Identifier: MIT
// We use a floating point pragma here so it can be used within other projects that interact with the ZKsync ecosystem without using our exact pragma version.
pragma solidity ^0.8.21;

import {IZKChainBase} from "./IZKChainBase.sol";
import {IChainConfigApplier} from "./IChainConfigApplier.sol";
import {L2DACommitmentScheme, PubdataContent} from "../../common/Config.sol";

/// @notice The target values of a scheduled chain configuration update.
/// See {protocol-docs/chain-config.md#scheduled-configuration-updates}.
/// @param l1DAValidator The L1 DA validator, set together with `l2DACommitmentScheme` as by `setDAValidatorPair`.
/// @param l2DACommitmentScheme The L2 DA commitment scheme.
/// @param pubdataContent The pubdata content, as set by `setPubdataContent`.
/// @param maxTxGasLimit The ZKsync OS single-transaction gas limit, as set by `setZKsyncOSMaxTxGasLimit`.
/// @param l1TxFilteringEnabled Whether L1 transaction filtering is enabled, as set by `setZKsyncOSL1TxFiltering`.
/// @param largeContractsEnabled Whether large contracts are enabled, as set by `setZKsyncOSLargeContractsEnabled`.
// solhint-disable-next-line gas-struct-packing
struct ChainConfigUpdate {
    address l1DAValidator;
    L2DACommitmentScheme l2DACommitmentScheme;
    PubdataContent pubdataContent;
    uint64 maxTxGasLimit;
    bool l1TxFilteringEnabled;
    bool largeContractsEnabled;
}

/// @title The interface of the ChainConfig Contract that applies the configuration updates scheduled on the ServerNotifier.
/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
interface IChainConfig is IZKChainBase, IChainConfigApplier {
    /// @notice The scheduled configuration update was applied.
    event ChainConfigUpdateApplied(ChainConfigUpdate update);

    /// @notice Reverts if a field `_update` changes fails its setter's checks, or in active Priority Mode. The
    /// ServerNotifier calls it when the update is scheduled. See
    /// {protocol-docs/chain-config.md#scheduled-configuration-updates}.
    /// @param _update The target values of the configuration the update covers.
    function validateChainConfigUpdate(ChainConfigUpdate calldata _update) external view;

    /// @inheritdoc IChainConfigApplier
    function applyChainConfigUpdate(address _chainAddress) external override;
}

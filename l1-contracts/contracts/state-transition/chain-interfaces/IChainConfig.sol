// SPDX-License-Identifier: MIT
// We use a floating point pragma here so it can be used within other projects that interact with the ZKsync ecosystem without using our exact pragma version.
pragma solidity ^0.8.21;

import {IZKChainBase} from "./IZKChainBase.sol";

/// @title The interface of the ChainConfig Contract that validates the configuration updates scheduled on the ServerNotifier.
/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
interface IChainConfig is IZKChainBase {
    /// @notice Reverts if `_changes` is not a valid update or a change in it fails its setter's checks, if the chain
    /// settles elsewhere, or in active Priority Mode. The ServerNotifier calls it when the update is scheduled. See
    /// {protocol-docs/chain-config.md#scheduled-configuration-updates}.
    /// @param _changes The `IAdmin` setter calls of the update.
    function validateChainConfigUpdate(bytes[] calldata _changes) external view;
}

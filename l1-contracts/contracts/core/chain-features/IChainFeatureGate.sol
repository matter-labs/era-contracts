// SPDX-License-Identifier: MIT
// We use a floating point pragma here so it can be used within other projects that interact with the ZKsync ecosystem without using our exact pragma version.
pragma solidity ^0.8.21;

/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
interface IChainFeatureGate {
    /// @notice `feature` was enabled or disabled for `chainId`.
    event ChainFeatureSet(uint256 indexed chainId, bytes32 indexed feature, bool enabled);

    /// @notice Whether `_feature` is enabled for `_chainId`; false for a feature the gate does not know.
    /// See {protocol-docs/chain-features.md}.
    /// @param _chainId The chain.
    /// @param _feature The feature id.
    function isChainFeatureEnabled(uint256 _chainId, bytes32 _feature) external view returns (bool);

    /// @notice Enables or disables `_feature` for `_chainId`. Who may call it, whether the feature can be disabled
    /// again and whether it is also sent to the chain's L2 Bridgehub depend on the feature.
    /// See {protocol-docs/chain-features.md}.
    /// @param _chainId The chain.
    /// @param _feature The feature id.
    /// @param _enabled Whether the feature is enabled.
    function setChainFeatureEnabled(uint256 _chainId, bytes32 _feature, bool _enabled) external;
}

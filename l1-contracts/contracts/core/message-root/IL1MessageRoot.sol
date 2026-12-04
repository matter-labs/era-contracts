// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

/**
 * @author Matter Labs
 * @notice MessageRoot contract is responsible for storing and aggregating the roots of the batches from different chains into the MessageRoot.
 * @custom:security-contact security@matterlabs.dev
 */
interface IL1MessageRoot {
    function v31UpgradeChainBatchNumber(uint256 _chainId) external view returns (uint256);

    /// @notice Whether interop was enabled for the chain before v0.36.0, which moved the flag to the
    /// `ChainRegistrationSender`. Nothing writes it any more; the sender's v0.36.0 upgrade copies it.
    /// See {protocol-docs/chain-features.md#upgrading-to-v0360}.
    /// @param _chainId The chain to query.
    // solhint-disable-next-line func-name-mixedcase
    function __DEPRECATED_interopEnabled(uint256 _chainId) external view returns (bool);

    /// @notice Returns whether interop is enabled for the chain, as the `ChainRegistrationSender` records it; false for
    /// unknown chains. Kept for the callers that read it here. See {protocol-docs/chain-features.md#upgrading-to-v0360}.
    /// @param _chainId The chain to query.
    function isInteropEnabled(uint256 _chainId) external view returns (bool);
}

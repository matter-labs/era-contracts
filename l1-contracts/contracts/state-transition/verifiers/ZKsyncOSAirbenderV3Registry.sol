// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

/// @title Verification registry of the ZKsync OS Airbender v3 verifier
/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
/// @notice The registry the vendored `GkrWhirVerifier` is constructed with, see {protocol-docs/airbender-v3-verifier.md}.
/// `GkrWhirVerifier` reports every statement it accepts with `markVerified` and then returns the statement.
/// `ZKsyncOSAirbenderV3Verifier` checks that returned statement itself, and reaches `GkrWhirVerifier` from the `view`
/// function `IVerifier.verify`, so the report runs under STATICCALL: this registry keeps no state and accepts every
/// report.
contract ZKsyncOSAirbenderV3Registry {
    /// @notice Accepts a statement `GkrWhirVerifier` verified and records nothing.
    /// @dev `GkrWhirVerifier`'s `IVerificationRegistry.markVerified(bytes32 publicInput, bytes32 auxInput)`.
    function markVerified(bytes32, bytes32) external pure {}
}

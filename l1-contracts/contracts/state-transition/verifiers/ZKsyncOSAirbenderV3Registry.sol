// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

/// @title Verification registry of the ZKsync OS Airbender v3 verifier
/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
/// @notice Records the statements the vendored `GkrWhirVerifier` accepts, see {docs/airbender-v3-verifier.md}.
/// Anyone may record a statement: each record is keyed by its reporter, so a reader counts only the records of the
/// verifier it trusts.
contract ZKsyncOSAirbenderV3Registry {
    /// @notice Emitted when `verifier` records the statement `(publicInput, auxInput)`.
    event MarkedVerified(address indexed verifier, bytes32 publicInput, bytes32 auxInput);

    /// @notice Whether a statement was recorded, by `keccak256(abi.encode(verifier, publicInput, auxInput))`.
    mapping(bytes32 statementKey => bool recorded) public isVerified;

    /// @notice Records that the caller verified `(_publicInput, _auxInput)`.
    /// @dev `GkrWhirVerifier`'s `IVerificationRegistry.markVerified(bytes32 publicInput, bytes32 auxInput)`.
    /// @param _publicInput The verified public input.
    /// @param _auxInput The verified auxiliary input: the recursion chain hash.
    function markVerified(bytes32 _publicInput, bytes32 _auxInput) external {
        isVerified[keccak256(abi.encode(msg.sender, _publicInput, _auxInput))] = true;
        emit MarkedVerified(msg.sender, _publicInput, _auxInput);
    }
}

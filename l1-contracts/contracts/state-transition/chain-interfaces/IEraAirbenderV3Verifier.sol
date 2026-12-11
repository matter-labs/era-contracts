// SPDX-License-Identifier: MIT

pragma solidity ^0.8.21;

/// @title Era Airbender v3 verifier interface
/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
interface IEraAirbenderV3Verifier {
    /// @notice The `GkrWhirVerifier` this contract deployed and accepts records from. Provers send it the raw proof.
    // solhint-disable-next-line func-name-mixedcase
    function GKR_WHIR_VERIFIER() external view returns (address);

    /// @notice Whether `GKR_WHIR_VERIFIER` verified `_publicInput` under an accepted chain hash.
    /// @param _publicInput The unshifted public input `GKR_WHIR_VERIFIER` verified.
    function isVerified(bytes32 _publicInput) external view returns (bool);

    /// @notice Hash of the verifier's creation code, setup, final PC and accepted chain hashes, see
    /// {docs/era-airbender-v3-verifier.md}.
    function verificationKeyHash() external view returns (bytes32);
}

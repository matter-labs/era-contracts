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

    /// @notice Records each of `_batchPublicInputs` as verified, for `isVerified`, if their `keccak256` is an aggregated
    /// statement `GKR_WHIR_VERIFIER` verified, see {isAggregateVerified}. Callable by anyone: it only expands what the
    /// verifier accepted.
    /// @param _batchPublicInputs The public inputs of the aggregated batch proofs, in the aggregator's order: the
    /// unshifted 32-byte statements single-batch proofs of those batches would record. At least two.
    function recordAggregatedBatches(bytes32[] calldata _batchPublicInputs) external;

    /// @notice Whether `GKR_WHIR_VERIFIER` verified `_aggregatePublicInput` under an accepted aggregated chain hash.
    /// @param _aggregatePublicInput The aggregated proof's public input: `keccak256` of its batch public inputs.
    function isAggregateVerified(bytes32 _aggregatePublicInput) external view returns (bool);

    /// @notice Hash of the verifier's creation code, setup, final PC and accepted chain hashes, see
    /// {docs/era-airbender-v3-verifier.md}.
    function verificationKeyHash() external view returns (bytes32);
}

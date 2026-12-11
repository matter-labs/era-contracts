// SPDX-License-Identifier: MIT

pragma solidity ^0.8.21;

/// @title Era Airbender v3 verifier interface
/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
interface IEraAirbenderV3Verifier {
    /// @notice The `GkrWhirVerifier` this contract deployed and submits proofs to.
    // solhint-disable-next-line func-name-mixedcase
    function GKR_WHIR_VERIFIER() external view returns (address);

    /// @notice The `ValidatorTimelock` allowed to call `submitProof` and `recordAggregatedBatches`.
    // solhint-disable-next-line func-name-mixedcase
    function VALIDATOR_TIMELOCK() external view returns (address);

    /// @notice Verifies `_proof` with `GKR_WHIR_VERIFIER` and records the public input it returns for `_chainAddress`.
    /// @param _chainAddress The chain the proof is recorded for.
    /// @param _proof The proof, without a selector.
    function submitProof(address _chainAddress, bytes calldata _proof) external;

    /// @notice Records each of `_batchPublicInputs` for `_chainAddress` if their `keccak256` is an aggregated statement
    /// `GKR_WHIR_VERIFIER` verified, see {isAggregateVerified}.
    /// @param _chainAddress The chain the batch public inputs are recorded for.
    /// @param _batchPublicInputs The public inputs of the aggregated batch proofs, in the aggregator's order: the
    /// unshifted 32-byte statements `submitProof` would record for each batch. At least two.
    function recordAggregatedBatches(address _chainAddress, bytes32[] calldata _batchPublicInputs) external;

    /// @notice Whether `_publicInput` was recorded for `_chainAddress`.
    /// @param _chainAddress The chain the public input was recorded for.
    /// @param _publicInput The unshifted public input `GKR_WHIR_VERIFIER` verified.
    function isVerified(address _chainAddress, bytes32 _publicInput) external view returns (bool);

    /// @notice Whether `GKR_WHIR_VERIFIER`, called directly with an aggregated proof, reported `_aggregatePublicInput`
    /// under an accepted aggregated chain hash. Not per chain.
    /// @param _aggregatePublicInput The aggregated proof's public input: `keccak256` of its batch public inputs.
    function isAggregateVerified(bytes32 _aggregatePublicInput) external view returns (bool);

    /// @notice Hash of the verifier's creation code, setup, final PC and accepted chain hashes, see
    /// {docs/era-airbender-v3-verifier.md}.
    function verificationKeyHash() external view returns (bytes32);
}

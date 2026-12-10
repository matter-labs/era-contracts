// SPDX-License-Identifier: MIT

pragma solidity ^0.8.21;

/// @dev Transient slot that is non-zero while `IEraAirbenderV3Verifier.submitProof` runs.
uint256 constant ERA_AIRBENDER_V3_SUBMISSION_SLOT = uint256(keccak256("ERA_AIRBENDER_V3_SUBMISSION_SLOT")) - 1;

/// @title Era Airbender v3 verifier interface
/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
interface IEraAirbenderV3Verifier {
    /// @notice The `GkrWhirVerifier` this contract deployed and accepts records from.
    // solhint-disable-next-line func-name-mixedcase
    function GKR_WHIR_VERIFIER() external view returns (address);

    /// @notice The `ValidatorTimelock` allowed to call `submitProof`.
    // solhint-disable-next-line func-name-mixedcase
    function VALIDATOR_TIMELOCK() external view returns (address);

    /// @notice The `PermissionlessValidator` allowed to call `submitProof`.
    // solhint-disable-next-line func-name-mixedcase
    function PERMISSIONLESS_VALIDATOR() external view returns (address);

    /// @notice Sends `_proof`, as raw calldata, to `GKR_WHIR_VERIFIER`, which records its public input. Records are
    /// accepted only during this call.
    /// @param _proof The proof, without a selector.
    function submitProof(bytes calldata _proof) external;

    /// @notice Whether `GKR_WHIR_VERIFIER` verified `_publicInput` under an accepted chain hash.
    function isVerified(bytes32 _publicInput) external view returns (bool);
}

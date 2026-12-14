// SPDX-License-Identifier: MIT

pragma solidity ^0.8.21;

import {IVerifier} from "./IVerifier.sol";
import {IEraAirbenderV3Verifier} from "./IEraAirbenderV3Verifier.sol";

/// @title Era multi-proof verifier interface
/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
/// @dev Masks use the `*_PROOF_SYSTEM_MASK` bits from `Config.sol`.
interface IEraMultiProofVerifier {
    /// @return The Boojum verifier.
    // solhint-disable-next-line func-name-mixedcase
    function BOOJUM_VERIFIER() external view returns (IVerifier);

    /// @return The Airbender v3 verifier, or zero for a Boojum-only deployment.
    // solhint-disable-next-line func-name-mixedcase
    function AIRBENDER_VERIFIER() external view returns (IEraAirbenderV3Verifier);

    /// @notice Whether an empty proof skips verification.
    // solhint-disable-next-line func-name-mixedcase
    function IS_TESTNET_VERIFIER() external view returns (bool);

    /// @notice Mask of the proof systems this deployment has a verifier for.
    function supportedProofSystems() external view returns (uint8);

    /// @notice Mask of the proof systems a batch must be proved against under `_disabledProofSystems`.
    /// @dev Reverts if that would leave no proof system.
    function requiredProofSystems(uint8 _disabledProofSystems) external view returns (uint8);

    /// @notice The proof type accepted in `_proof[0]`.
    function acceptedProofType() external view returns (uint256);
}

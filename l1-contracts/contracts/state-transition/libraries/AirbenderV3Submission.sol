// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {IGetters} from "../chain-interfaces/IGetters.sol";
import {IEraMultiProofVerifier} from "../chain-interfaces/IEraMultiProofVerifier.sol";
import {IEraAirbenderV3Verifier} from "../chain-interfaces/IEraAirbenderV3Verifier.sol";
import {AirbenderV3VerifierNotSet} from "../../common/L1ContractErrors.sol";

/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
library AirbenderV3Submission {
    /// @notice Submits `_proof` to the Airbender v3 verifier of `_chainAddress`'s `EraMultiProofVerifier`.
    /// @param _chainAddress The chain whose verifier receives the proof.
    /// @param _proof The proof, without a selector.
    function submit(address _chainAddress, bytes calldata _proof) internal {
        address airbenderVerifier = address(
            IEraMultiProofVerifier(IGetters(_chainAddress).getVerifier()).AIRBENDER_VERIFIER()
        );
        if (airbenderVerifier == address(0)) {
            revert AirbenderV3VerifierNotSet(_chainAddress);
        }
        IEraAirbenderV3Verifier(airbenderVerifier).submitProof(_proof);
    }
}

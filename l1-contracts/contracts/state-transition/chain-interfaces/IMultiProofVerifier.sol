// SPDX-License-Identifier: MIT
// We use a floating point pragma here so it can be used within other projects that interact with the ZKsync ecosystem without using our exact pragma version.
pragma solidity ^0.8.21;

import {IVerifier} from "./IVerifier.sol";
import {IZKsyncOSVerifier} from "./IZKsyncOSVerifier.sol";

/// @title The interface of the multi-proof verifier, which requires the proofs each chain's switches select.
/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
/// @dev See {docs/multi-proof-verification.md}.
interface IMultiProofVerifier is IVerifier, IZKsyncOSVerifier {
    /// @notice Emitted when the owner sets `airbenderV2Optional`.
    event AirbenderV2OptionalSet(bool oldAirbenderV2Optional, bool newAirbenderV2Optional);

    /// @notice Inner verifier for Airbender proofs, meaning Airbender v2. It is the ZKsync OS verifier, which owns the
    /// PLONK sub-verifier this contract exposes.
    // solhint-disable-next-line func-name-mixedcase
    function AIRBENDER_VERIFIER() external view returns (IVerifier);

    /// @notice Verifier for the aggregated ZiSK proof. It reconstructs the ZiSK public values from its own pinned VKs
    /// and checks the SNARK for every range size, single batch or many.
    // solhint-disable-next-line func-name-mixedcase
    function ZISK_RANGE_VERIFIER() external view returns (IVerifier);

    /// @notice Inner verifier for Airbender v3 proofs: a ZKsync OS verifier whose PLONK sub-verifier slot holds
    /// `ZKsyncOSAirbenderV3Verifier`.
    // solhint-disable-next-line func-name-mixedcase
    function AIRBENDER_V3_VERIFIER() external view returns (IVerifier);

    /// @notice Verifies a proof using an explicitly supplied chain's policy.
    /// @dev Used by the testnet wrapper to preserve its caller's context. The chain's executor calls `verify`, which
    /// always uses msg.sender as the chain.
    /// @param _chain Chain whose disabled proof systems determine the accepted format.
    /// @param _publicInputs Batch public inputs.
    /// @param _proof Encoded proof.
    function verifyForChain(
        address _chain,
        uint256[] calldata _publicInputs,
        uint256[] calldata _proof
    ) external view returns (bool);

    /// @notice Whether a chain may opt out of Airbender v2 by setting the `ProofSystem.Airbender` bit of its disabled
    /// proof systems. That bit is Airbender v2 (`AIRBENDER_VERIFIER`). Airbender v3 has no such bit and is always
    /// required, whatever this flag says.
    /// @dev Read at every verification: when the owner clears it, a chain that opted out fails to prove until its
    /// admin enables Airbender v2 again.
    function airbenderV2Optional() external view returns (bool);

    /// @notice Sets whether chains may opt out of Airbender v2. Only the owner (CTM governance) can call it.
    /// @param _airbenderV2Optional Whether a chain may set the `ProofSystem.Airbender` (Airbender v2) bit of its
    /// disabled proof systems.
    function setAirbenderV2Optional(bool _airbenderV2Optional) external;
}

// SPDX-License-Identifier: MIT

pragma solidity ^0.8.21;

import {IVerifier} from "./IVerifier.sol";

/// @notice Interface for the ZKsync OS verifier getters.
interface IZKsyncOSVerifier {
    /// @notice Returns the required real proof type for the chain's disable mask. Reverts on a mask the verifier
    /// does not support.
    /// @param _disabledProofSystems The calling chain's disabled proof systems.
    /// @return The accepted real proof type: 2 for Airbender alone, 6 for Airbender and Airbender v3, 7 for
    /// Airbender, Airbender v3 and ZiSK, 8 for Airbender v3 alone, or 9 for Airbender v3 and ZiSK. Types 8 and 9
    /// are for a chain that opted out of Airbender v2, which a multi-proof verifier allows only while its owner lets
    /// chains do so.
    function getProofMode(uint8 _disabledProofSystems) external view returns (uint256);

    function PLONK_VERIFIER() external view returns (IVerifier);

    /// @notice Whether this is a testnet verifier that supports mock proof verification.
    function isTestnetVerifier() external view returns (bool);
}

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ChainCreationParamsConfig, CTMDeployedAddresses} from "../../deploy-scripts/utils/Types.sol";

// Keep the deployment ABI's field order.
// solhint-disable-next-line gas-struct-packing
struct Config {
    uint256 l1ChainId;
    address deployerAddress;
    address ownerAddress;
    bytes32 zkTokenAssetId;
    bool testnetVerifier;
    MultiProofConfig multiProof;
    ContractsConfig contracts;
}

/// @notice Deploy-time settings of the ZiSK multi-proof lane. They sit in
///         their own struct so that `Config` stays within the stack budget the
///         optimizer-free coverage build allows.
struct MultiProofConfig {
    address ziskRangeVerifierAddr;
}

struct ContractsConfig {
    address multicall3Addr;
    uint256 validatorTimelockExecutionDelay;
    address governanceSecurityCouncilAddress;
    uint256 governanceMinDelay;
    bytes diamondCutData;
    uint256 maxNumberOfChains;
    // questionable
    address availL1DAValidator;
    ChainCreationParamsConfig chainCreationParams;
}

/// @title IDeployCTM
/// @notice Interface for the Chain Type Manager (CTM) deployment script
interface IDeployCTM {
    /// @notice Runs the deployment with a specific bridgehub
    /// @param bridgehub The address of the bridgehub contract
    /// @param reuseGovAndAdmin Whether to reuse existing governance and admin contracts
    function runWithBridgehub(address bridgehub, bool reuseGovAndAdmin) external;

    /// @notice Same as `runWithBridgehub`, with the input/output TOML paths
    /// (project-root relative) supplied by the caller instead of the
    /// conventional defaults.
    function runInner(
        string calldata inputPath,
        string calldata outputPath,
        address bridgehub,
        bool reuseGovAndAdmin
    ) external;

    /// @notice Runs the deployment for testing purposes
    /// @param bridgehub The address of the bridgehub contract
    function runForTest(address bridgehub) external;

    /// @notice Returns the deployed contract addresses
    /// @return The CTMDeployedAddresses struct containing all deployed addresses
    function getAddresses() external view returns (CTMDeployedAddresses memory);

    /// @notice Returns the deployment configuration
    /// @return The Config struct containing deployment parameters
    function getConfig() external view returns (Config memory);

    /// @notice Saves the diamond selectors to a file
    function saveDiamondSelectors() external;
}

// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

import {INativeTokenVaultBase} from "./INativeTokenVaultBase.sol";

/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
interface IL2NativeTokenVault is INativeTokenVaultBase {
    /// @notice Finalizes a mint from the interop handler authorized for the source chain.
    /// @param _interopHandler Local handler that authenticated and delivered the bundle to the asset router.
    /// @param _chainId Proven source chain of the bundle.
    /// @param _assetId Asset being transferred.
    /// @param _data Transfer data from the authenticated source router.
    function bridgeMintFromInterop(
        address _interopHandler,
        uint256 _chainId,
        bytes32 _assetId,
        bytes calldata _data
    ) external payable;

    event FinalizeDeposit(
        address indexed l1Sender,
        address indexed l2Receiver,
        address indexed l2Token,
        uint256 amount
    );

    event WithdrawalInitiated(
        address indexed l2Sender,
        address indexed l1Receiver,
        address indexed l2Token,
        uint256 amount
    );

    /// @notice Emitted when the bridged-token beacon is set.
    /// @param l2TokenBeacon The beacon every bridged-token proxy points to.
    /// @param beaconProxyRuntimeCodeHash `keccak256(type(BeaconProxy).runtimeCode)` of the proxy the vault
    /// deploys via CREATE2. Before the OS-only cut this field carried a governance-supplied EraVM bytecode
    /// hash under the name `l2TokenProxyBytecodeHash`; the topic layout is unchanged.
    event L2TokenBeaconUpdated(address indexed l2TokenBeacon, bytes32 indexed beaconProxyRuntimeCodeHash);

    function l2TokenAddress(address _l1Token) external view returns (address);

    /// @notice The base token asset ID
    function BASE_TOKEN_ASSET_ID() external view returns (bytes32);

    /// @notice The wrapped base token (WETH) address
    function WETH_TOKEN() external view returns (address);
}

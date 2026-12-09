// SPDX-License-Identifier: MIT

pragma solidity ^0.8.21;

/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
/// @notice An asset handler's interop finalization entry point.
/// See {protocol-docs/bridging.md#finalization-destination-side}.
interface IInteropAssetHandler {
    /// @notice Finalizes a transfer after validating its delivery context.
    /// @param _interopHandler Actual caller of the local asset router's receiveMessage.
    /// @param _senderAddress Claimed asset router on the source chain.
    /// @param _chainId Claimed source chain of the transfer.
    /// @param _assetId Asset being transferred.
    /// @param _data Transfer data from the source router.
    function bridgeMintFromInterop(
        address _interopHandler,
        address _senderAddress,
        uint256 _chainId,
        bytes32 _assetId,
        bytes calldata _data
    ) external payable;
}

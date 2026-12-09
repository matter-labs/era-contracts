// SPDX-License-Identifier: MIT

pragma solidity ^0.8.24;

import {BundleExecutionBase} from "./BundleExecutionBase.sol";
import {IERC7786Recipient} from "../IERC7786Recipient.sol";
import {InteroperableAddress} from "../../vendor/draft-InteroperableAddress.sol";
import {InteropBundle, CallStatus} from "../../common/Messaging.sol";
import {UnbundlingNotAllowed} from "../InteropErrors.sol";
import {InvalidSelector, NonEmptyMsgValue, PayloadTooShort, Unauthorized} from "../../common/L1ContractErrors.sol";

/// @notice Extends bundle execution with ERC-7786 rescue dispatch.
abstract contract InteropHandlerBase is BundleExecutionBase, IERC7786Recipient {
    /// @notice The selector of the derived contract's `executeBundle`, used by `receiveMessage` dispatch.
    /// @dev It differs per layer because the proof type in the signature differs.
    function _getExecuteBundleSelector() internal view virtual returns (bytes4);

    /// @notice The selector of the derived contract's `verifyBundle`, used by `receiveMessage` dispatch.
    function _getVerifyBundleSelector() internal view virtual returns (bytes4);

    /// @notice Proof-specific `receiveMessage` handler for the `executeBundle` selector. The derived contract
    /// decodes its own proof type, re-checks execution permission for `sender`, and re-enters `executeBundle`.
    function _receiveExecuteBundle(
        bytes calldata _payload,
        uint256 _senderChainId,
        address _senderAddress,
        bytes calldata _sender
    ) internal virtual;

    /// @notice Proof-specific `receiveMessage` handler for the `verifyBundle` selector (permissionless).
    function _receiveVerifyBundle(bytes calldata _payload) internal virtual;

    /// @notice ERC-7786 recipient entry point, used as a rescue mechanism when the sender is a contract whose
    ///         unbundler/executor is itself: it cannot call `unbundleBundle`/`executeBundle` directly, so it
    ///         sends a bundle whose call targets this handler's `receiveMessage` with the encoded call.
    /// @dev The proof-specific execute/verify branches are delegated to virtual hooks (`_receiveExecuteBundle`
    ///      / `_receiveVerifyBundle`) implemented per layer; the unbundle branch is proof-agnostic and handled
    ///      here. The dispatched selectors are the derived contract's own `executeBundle`/`verifyBundle`
    ///      selectors (which differ per layer by proof type). NOTE: changing one of these selectors makes rescue
    ///      messages already sent with the old one unexecutable, so it may only change while none can be in
    ///      flight ({protocol-docs/interop.md#receivemessage-rescue-path}).
    /// @param sender ERC-7930 interoperable address of the message sender.
    /// @param payload ABI-encoded function call data with selector and parameters.
    /// @return selector The function selector of this receiveMessage function, as per ERC-7786.
    function receiveMessage(
        bytes32,
        /* receiveId */
        bytes calldata sender,
        bytes calldata payload
    ) external payable override returns (bytes4) {
        require(msg.sender == address(this), Unauthorized(msg.sender));
        // None of the dispatched operations uses value, and the handler cannot pay it out again.
        require(msg.value == 0, NonEmptyMsgValue());

        // Revert cleanly on a payload too short to carry a selector, instead of the slice-out-of-bounds panic.
        require(payload.length >= 4, PayloadTooShort());
        bytes4 selector = bytes4(payload[:4]);

        (uint256 senderChainId, address senderAddress) = InteroperableAddress.parseEvmV1Calldata(sender);

        if (selector == _getExecuteBundleSelector()) {
            _receiveExecuteBundle(payload, senderChainId, senderAddress, sender);
        } else if (selector == _getVerifyBundleSelector()) {
            _receiveVerifyBundle(payload);
        } else if (selector == this.unbundleBundle.selector) {
            _handleUnbundleBundle(payload, senderChainId, senderAddress, sender);
        } else {
            revert InvalidSelector(selector);
        }

        return IERC7786Recipient.receiveMessage.selector;
    }
    /// @notice Shared `receiveMessage` handler for the (proof-agnostic) unbundle branch.
    function _handleUnbundleBundle(
        bytes calldata payload,
        uint256 senderChainId,
        address senderAddress,
        bytes calldata sender
    ) internal {
        (bytes memory bundle, CallStatus[] memory providedCallStatus) = abi.decode(payload[4:], (bytes, CallStatus[]));

        (InteropBundle memory interopBundle, bytes32 bundleHash, ) = _getBundleData(bundle);

        (uint256 unbundlerChainId, address unbundlerAddress) = InteroperableAddress.parseEvmV1(
            interopBundle.bundleAttributes.unbundlerAddress
        );

        require(
            (unbundlerChainId == senderChainId || unbundlerChainId == 0) && unbundlerAddress == senderAddress,
            UnbundlingNotAllowed(bundleHash, sender, interopBundle.bundleAttributes.unbundlerAddress)
        );

        this.unbundleBundle(bundle, providedCallStatus);
    }
}

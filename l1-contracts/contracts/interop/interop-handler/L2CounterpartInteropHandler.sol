// SPDX-License-Identifier: MIT

pragma solidity ^0.8.24;

import {L2_NATIVE_TOKEN_VAULT} from "../../common/l2-helpers/L2ContractInterfaces.sol";
import {L2_BRIDGEHUB_ADDR} from "../../common/l2-helpers/L2ContractAddresses.sol";
import {InteropHandlerBase} from "./InteropHandlerBase.sol";
import {MessageInclusionProof} from "../../common/Messaging.sol";
import {INTEROP_ROOT_WRITERS_FEATURE} from "../../common/Config.sol";
import {IL2Bridgehub} from "../../core/bridgehub/IL2Bridgehub.sol";
import {ChainFeatureNotEnabled, InvalidInteropRootSource, OneWayCallValueNotZero} from "../InteropErrors.sol";

/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
/// @notice Executes one-way bundles from mirror settlement layers.
contract L2CounterpartInteropHandler is InteropHandlerBase {
    /// @notice Executes a bundle proven against a current writer root.
    /// @param _bundle ABI-encoded bundle.
    /// @param _proof Inclusion proof for the registered interop center's message.
    function executeBundle(bytes calldata _bundle, MessageInclusionProof calldata _proof) external {
        IL2Bridgehub bridgehub = IL2Bridgehub(L2_BRIDGEHUB_ADDR);
        require(_proof.chainId != bridgehub.L1_CHAIN_ID(), InvalidInteropRootSource(_proof.chainId));
        require(
            bridgehub.isChainFeatureEnabled(INTEROP_ROOT_WRITERS_FEATURE),
            ChainFeatureNotEnabled(INTEROP_ROOT_WRITERS_FEATURE)
        );
        _executeOneWayBundle(_bundle, _proof, true);
    }

    function _handleCallValue(uint256 _value, uint256) internal pure override {
        require(_value == 0, OneWayCallValueNotZero(_value));
    }

    function _getExpectedDestinationBaseTokenAssetId() internal view override returns (bytes32) {
        return L2_NATIVE_TOKEN_VAULT.BASE_TOKEN_ASSET_ID();
    }
}

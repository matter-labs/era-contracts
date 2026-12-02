// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {IChainFeatureGate} from "./IChainFeatureGate.sol";
import {
    INTEROP_FEATURE,
    INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE,
    TRANSACTION_FILTERING_FEATURE,
    VALIDIUM_FEATURE
} from "./ChainFeatures.sol";
import {ChainFeatureIsOneWay, UnknownChainFeature} from "./ChainFeatureErrors.sol";

import {IL1Bridgehub} from "../bridgehub/IL1Bridgehub.sol";
import {IChainRegistrationSender} from "../chain-registration/IChainRegistrationSender.sol";
import {IL1MessageRoot} from "../message-root/IL1MessageRoot.sol";
import {IOwnable} from "../../common/interfaces/IOwnable.sol";

import {Unauthorized, ZeroAddress} from "../../common/L1ContractErrors.sol";
import {InteropAlreadyEnabled, ZKChainNotRegistered} from "../bridgehub/L1BridgehubErrors.sol";

/// @notice The rules of a chain feature.
/// @param governanceOnly Whether only the Bridgehub owner may set the feature. Otherwise the Bridgehub admin may too.
/// @param oneWay Whether the feature can never be disabled again.
/// @param sentToL2 Whether each change is also sent to the chain's own L2 Bridgehub, where the chain's contracts
/// read it. A feature that only L1 reads is not sent.
struct ChainFeatureRules {
    bool governanceOnly;
    bool oneWay;
    bool sentToL2;
}

/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
/// @notice The ecosystem's switch for the protocol features that are opt-in per chain. Each feature has its own
/// rules; a feature the gate does not know cannot be set. See {protocol-docs/chain-features.md}.
/// @dev Expected to be used as a proxy implementation on L1. It has no owner: its authorities are the Bridgehub's
/// owner and admin.
contract ChainFeatureGate is IChainFeatureGate {
    /// @notice The Bridgehub whose chains the gate serves.
    IL1Bridgehub public immutable BRIDGE_HUB;

    /// @dev The features the gate stores. Interop is stored by the `L1MessageRoot`.
    mapping(uint256 chainId => mapping(bytes32 feature => bool enabled)) internal storedFeatures;

    /// @param _bridgehub The Bridgehub whose chains the gate serves.
    constructor(IL1Bridgehub _bridgehub) {
        require(address(_bridgehub) != address(0), ZeroAddress());
        BRIDGE_HUB = _bridgehub;
    }

    /// @inheritdoc IChainFeatureGate
    function isChainFeatureEnabled(uint256 _chainId, bytes32 _feature) external view returns (bool) {
        if (_feature == INTEROP_FEATURE) {
            return _messageRoot().isInteropEnabled(_chainId);
        }
        return storedFeatures[_chainId][_feature];
    }

    /// @inheritdoc IChainFeatureGate
    function setChainFeatureEnabled(uint256 _chainId, bytes32 _feature, bool _enabled) external {
        ChainFeatureRules memory rules = _rules(_feature);
        require(
            msg.sender == IOwnable(address(BRIDGE_HUB)).owner() ||
                (!rules.governanceOnly && msg.sender == BRIDGE_HUB.admin()),
            Unauthorized(msg.sender)
        );
        require(BRIDGE_HUB.getZKChain(_chainId) != address(0), ZKChainNotRegistered());
        require(_enabled || !rules.oneWay, ChainFeatureIsOneWay(_feature));

        if (_feature == INTEROP_FEATURE) {
            // The message root runs the remaining checks and reverts if interop is already enabled.
            _messageRoot().enableInterop(
                _chainId,
                !storedFeatures[_chainId][INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE]
            );
        } else {
            if (_feature == INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE) {
                // The waiver is only read when interop is enabled. Freezing it then records whether a chain
                // enabled through the gate skipped the second-proof checks.
                require(!_messageRoot().isInteropEnabled(_chainId), InteropAlreadyEnabled(_chainId));
            }
            storedFeatures[_chainId][_feature] = _enabled;
        }
        emit ChainFeatureSet(_chainId, _feature, _enabled);

        if (rules.sentToL2) {
            IChainRegistrationSender(BRIDGE_HUB.chainRegistrationSender()).sendChainFeature(
                _chainId,
                _feature,
                _enabled
            );
        }
    }

    /// @notice Returns the rules of `_feature`, and reverts for a feature the gate does not know.
    /// @dev A new feature is added here together with the code that reads it, which takes a new implementation
    /// of the gate: see {protocol-docs/chain-features.md#adding-a-feature}.
    /// @param _feature The feature id.
    function _rules(bytes32 _feature) internal pure virtual returns (ChainFeatureRules memory) {
        if (_feature == INTEROP_FEATURE) {
            return ChainFeatureRules({governanceOnly: true, oneWay: true, sentToL2: false});
        }
        if (_feature == INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE) {
            return ChainFeatureRules({governanceOnly: true, oneWay: false, sentToL2: false});
        }
        if (_feature == VALIDIUM_FEATURE || _feature == TRANSACTION_FILTERING_FEATURE) {
            return ChainFeatureRules({governanceOnly: false, oneWay: false, sentToL2: false});
        }
        revert UnknownChainFeature(_feature);
    }

    function _messageRoot() internal view returns (IL1MessageRoot) {
        return IL1MessageRoot(address(BRIDGE_HUB.messageRoot()));
    }
}

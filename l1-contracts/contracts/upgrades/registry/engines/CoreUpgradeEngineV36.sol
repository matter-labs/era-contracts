// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {ProxyAdmin} from "@openzeppelin/contracts-v4/proxy/transparent/ProxyAdmin.sol";
import {
    ITransparentUpgradeableProxy,
    TransparentUpgradeableProxy
} from "@openzeppelin/contracts-v4/proxy/transparent/TransparentUpgradeableProxy.sol";

import {DefaultProxyUpgradeEngine} from "./DefaultProxyUpgradeEngine.sol";
import {ProxyUpgradeContext, ProxyUpgradeRow} from "../RegistryTypes.sol";
import {IL1Bridgehub} from "../../../core/bridgehub/IL1Bridgehub.sol";
import {ChainFeatureGate} from "../../../core/chain-features/ChainFeatureGate.sol";
import {ChainFeatureGateMisconfigured} from "../../../core/chain-features/ChainFeatureErrors.sol";
import {ZeroAddress} from "../../../common/L1ContractErrors.sol";

/// @title CoreUpgradeEngineV36
/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
/// @notice The engine of the v36 core transition. v36 introduces the `ChainFeatureGate`, which no earlier
///         ecosystem has: after the swaps, the engine deploys the gate's proxy under the executor's `ProxyAdmin`
///         and points the Bridgehub at it. A later v36 patch upgrades that proxy to its newly deployed gate
///         implementation. The Bridgehub only has the setter once it runs its v36 implementation.
/// @dev Why an engine and not an inventory row: {docs/registry-driven-upgrades.md#enum-indexed-proxy-inventories}.
/// @dev No state variables, only immutables: this code runs in the executor's storage (see
///      {DefaultProxyUpgradeEngine}).
contract CoreUpgradeEngineV36 is DefaultProxyUpgradeEngine {
    /// @notice The Bridgehub this transition upgrades.
    IL1Bridgehub public immutable BRIDGEHUB;

    /// @notice The `ChainFeatureGate` implementation the gate's proxy runs.
    address public immutable CHAIN_FEATURE_GATE_IMPLEMENTATION;

    /// @notice The gate implementation the prepare read from the live proxy; zero before v36.
    address public immutable EXPECTED_CHAIN_FEATURE_GATE_IMPLEMENTATION;

    /// @param _bridgehub The Bridgehub this transition upgrades.
    /// @param _chainFeatureGateImplementation The `ChainFeatureGate` implementation, built for `_bridgehub`.
    /// @param _expectedChainFeatureGateImplementation The implementation the live gate ran during the prepare.
    constructor(
        IL1Bridgehub _bridgehub,
        address _chainFeatureGateImplementation,
        address _expectedChainFeatureGateImplementation
    ) {
        require(address(_bridgehub) != address(0), ZeroAddress());
        require(_chainFeatureGateImplementation != address(0), ZeroAddress());
        BRIDGEHUB = _bridgehub;
        CHAIN_FEATURE_GATE_IMPLEMENTATION = _chainFeatureGateImplementation;
        EXPECTED_CHAIN_FEATURE_GATE_IMPLEMENTATION = _expectedChainFeatureGateImplementation;
    }

    /// @inheritdoc DefaultProxyUpgradeEngine
    /// @dev A replay skips a gate already at its target. A patch upgrades only the gate implementation its prepare
    ///      read from the live proxy. The `BRIDGE_HUB` check alone does not distinguish other ecosystem proxies.
    function _afterSwaps(ProxyUpgradeContext memory _context, ProxyUpgradeRow[] memory) internal override {
        address chainFeatureGate = BRIDGEHUB.chainFeatureGate();
        if (chainFeatureGate == address(0)) {
            require(
                EXPECTED_CHAIN_FEATURE_GATE_IMPLEMENTATION == address(0),
                ChainFeatureGateMisconfigured(chainFeatureGate)
            );
            // The gate has no initializer: its authorities are the Bridgehub's owner and admin.
            chainFeatureGate = address(
                new TransparentUpgradeableProxy(CHAIN_FEATURE_GATE_IMPLEMENTATION, _context.proxyAdmin, "")
            );
            BRIDGEHUB.setChainFeatureGate(chainFeatureGate);
            return;
        }

        ProxyAdmin proxyAdmin = ProxyAdmin(_context.proxyAdmin);
        ITransparentUpgradeableProxy proxy = ITransparentUpgradeableProxy(chainFeatureGate);
        address currentImplementation = proxyAdmin.getProxyImplementation(proxy);
        require(
            ChainFeatureGate(chainFeatureGate).BRIDGE_HUB() == BRIDGEHUB,
            ChainFeatureGateMisconfigured(chainFeatureGate)
        );
        if (currentImplementation == CHAIN_FEATURE_GATE_IMPLEMENTATION) {
            return;
        }
        require(
            currentImplementation == EXPECTED_CHAIN_FEATURE_GATE_IMPLEMENTATION,
            ChainFeatureGateMisconfigured(chainFeatureGate)
        );
        proxyAdmin.upgrade(proxy, CHAIN_FEATURE_GATE_IMPLEMENTATION);
    }

    /// @inheritdoc DefaultProxyUpgradeEngine
    /// @dev The gate the Bridgehub names must be a proxy the executor's `ProxyAdmin` administers, run this
    ///      engine's implementation and serve this Bridgehub. `getProxyImplementation` reverts for a proxy
    ///      this `ProxyAdmin` does not administer.
    function _checkPostconditions(
        ProxyUpgradeContext memory _context,
        ProxyUpgradeRow[] memory
    ) internal view override {
        address chainFeatureGate = BRIDGEHUB.chainFeatureGate();
        ProxyAdmin proxyAdmin = ProxyAdmin(_context.proxyAdmin);
        ITransparentUpgradeableProxy proxy = ITransparentUpgradeableProxy(chainFeatureGate);
        require(
            proxyAdmin.getProxyImplementation(proxy) == CHAIN_FEATURE_GATE_IMPLEMENTATION &&
                ChainFeatureGate(chainFeatureGate).BRIDGE_HUB() == BRIDGEHUB,
            ChainFeatureGateMisconfigured(chainFeatureGate)
        );
    }
}

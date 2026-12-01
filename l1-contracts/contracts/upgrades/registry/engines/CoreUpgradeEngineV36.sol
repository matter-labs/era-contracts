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
///         and points the Bridgehub at it. The Bridgehub only has the setter once it runs its v36 implementation.
/// @dev Why an engine and not an inventory row: {docs/registry-driven-upgrades.md#enum-indexed-proxy-inventories}.
/// @dev No state variables, only immutables: this code runs in the executor's storage (see
///      {DefaultProxyUpgradeEngine}).
contract CoreUpgradeEngineV36 is DefaultProxyUpgradeEngine {
    /// @notice The Bridgehub this transition upgrades.
    IL1Bridgehub public immutable BRIDGEHUB;

    /// @notice The `ChainFeatureGate` implementation the gate's proxy runs.
    address public immutable CHAIN_FEATURE_GATE_IMPLEMENTATION;

    /// @param _bridgehub The Bridgehub this transition upgrades.
    /// @param _chainFeatureGateImplementation The `ChainFeatureGate` implementation, built for `_bridgehub`.
    constructor(IL1Bridgehub _bridgehub, address _chainFeatureGateImplementation) {
        require(address(_bridgehub) != address(0), ZeroAddress());
        require(_chainFeatureGateImplementation != address(0), ZeroAddress());
        BRIDGEHUB = _bridgehub;
        CHAIN_FEATURE_GATE_IMPLEMENTATION = _chainFeatureGateImplementation;
    }

    /// @inheritdoc DefaultProxyUpgradeEngine
    /// @dev A transition applied again finds a gate and deploys nothing; {_checkPostconditions} then holds that
    ///      gate to the same conditions as a new one.
    function _afterSwaps(ProxyUpgradeContext memory _context, ProxyUpgradeRow[] memory) internal override {
        if (BRIDGEHUB.chainFeatureGate() != address(0)) {
            return;
        }
        // The gate has no initializer: its authorities are the Bridgehub's owner and admin.
        address chainFeatureGate = address(
            new TransparentUpgradeableProxy(CHAIN_FEATURE_GATE_IMPLEMENTATION, _context.proxyAdmin, "")
        );
        BRIDGEHUB.setChainFeatureGate(chainFeatureGate);
    }

    /// @inheritdoc DefaultProxyUpgradeEngine
    /// @dev The gate the Bridgehub names must be a proxy the executor's `ProxyAdmin` administers, run this
    ///      engine's implementation and serve this Bridgehub. `getProxyAdmin` and `getProxyImplementation` revert
    ///      for anything the `ProxyAdmin` does not administer.
    function _checkPostconditions(
        ProxyUpgradeContext memory _context,
        ProxyUpgradeRow[] memory
    ) internal view override {
        address chainFeatureGate = BRIDGEHUB.chainFeatureGate();
        ProxyAdmin proxyAdmin = ProxyAdmin(_context.proxyAdmin);
        ITransparentUpgradeableProxy proxy = ITransparentUpgradeableProxy(chainFeatureGate);
        require(
            chainFeatureGate != address(0) &&
                proxyAdmin.getProxyAdmin(proxy) == address(proxyAdmin) &&
                proxyAdmin.getProxyImplementation(proxy) == CHAIN_FEATURE_GATE_IMPLEMENTATION &&
                ChainFeatureGate(chainFeatureGate).BRIDGE_HUB() == BRIDGEHUB,
            ChainFeatureGateMisconfigured(chainFeatureGate)
        );
    }
}

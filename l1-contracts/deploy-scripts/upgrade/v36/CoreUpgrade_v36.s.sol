// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

// solhint-disable gas-custom-errors

import {DefaultCoreUpgrade} from "../default-upgrade/DefaultCoreUpgrade.s.sol";
import {Utils} from "../../utils/Utils.sol";
import {BRIDGEHUB_CHAIN_FEATURE_GATE_SLOT} from "../../utils/StorageSlots.sol";

/// @notice Core (ecosystem) side of the v36 upgrade — a REGISTRY-DRIVEN edge from v35. It changes the
///         `L1MessageRoot` and `ChainRegistrationSender` implementations, and gives the L1 wiring setters
///         of the Bridgehub, the CTMDeploymentTracker, the ChainAssetHandler, the Nullifier and the
///         AssetRouter to the upgrade authority as well as the owner. It also changes the `L1InteropHandler`,
///         `L1ChainAssetHandler` and `L1AssetRouter` code (security hardening). The base pipeline deploys them and
///         pins them in a Core-domain `ProxyUpgradeTransition`, which the merged bundle applies through
///         `CoreUpgradeExecutor.applyL1Upgrade`. This prepare emits no governance call of its own.
///
///         v36 also introduces the `ChainFeatureGate`, which no v35 ecosystem has. The prepare deploys its
///         implementation, and the transition's engine, `CoreUpgradeEngineV36`, deploys its proxy and points the
///         Bridgehub at it after the swaps. The gate is not an inventory member: every v35 `CoreUpgradeExecutor`
///         has the inventory length compiled in, so the inventory cannot grow on this edge.
///         A v36 patch reruns this prepare with a new salt; the engine pins the gate implementation read from the
///         live proxy and upgrades that proxy to the patch's newly deployed implementation. A stale replay
///         after a later gate move reverts.
// solhint-disable-next-line contract-name-capwords
contract CoreUpgrade_v36 is DefaultCoreUpgrade {
    /// @inheritdoc DefaultCoreUpgrade
    function changedEcosystemImplementations() internal view virtual override returns (string[] memory names) {
        names = new string[](8);
        names[0] = "L1MessageRoot";
        names[1] = "ChainRegistrationSender";
        names[2] = "L1Bridgehub";
        names[3] = "CTMDeploymentTracker";
        names[4] = "L1ChainAssetHandler";
        names[5] = "L1Nullifier";
        names[6] = "L1AssetRouter";
        names[7] = "L1InteropHandler";
    }

    /// @inheritdoc DefaultCoreUpgrade
    /// @dev Also deploys the `ChainFeatureGate` implementation the engine builds or upgrades the gate's proxy
    ///      over. A prepare rerun under the same salt finds the same implementation.
    function deployNewEcosystemContractsL1() public virtual override {
        super.deployNewEcosystemContractsL1();
        coreAddresses.bridgehub.implementations.chainFeatureGate = deploySimpleContract("ChainFeatureGate");
    }

    /// @inheritdoc DefaultCoreUpgrade
    function deployProxyUpgradeEngine() internal virtual override returns (address) {
        return deploySimpleContract("CoreUpgradeEngineV36");
    }

    /// @dev The engine is built for this ecosystem's Bridgehub, the gate implementation this prepare deployed,
    ///      and the source implementation read from the live gate (zero for a v35 Bridgehub).
    function getCreationCalldata(string memory _contractName) internal view virtual override returns (bytes memory) {
        if (compareStrings(_contractName, "CoreUpgradeEngineV36")) {
            return
                abi.encode(
                    coreAddresses.bridgehub.proxies.bridgehub,
                    coreAddresses.bridgehub.implementations.chainFeatureGate,
                    _liveChainFeatureGateImplementation()
                );
        }
        return super.getCreationCalldata(_contractName);
    }

    /// @dev Read the appended Bridgehub slot: v35 has no getter and leaves this slot zero. A typed getter call
    ///      cannot distinguish that missing getter from a failure on a v36 Bridgehub.
    function _liveChainFeatureGateImplementation() internal view returns (address) {
        bytes32 value = vm.load(coreAddresses.bridgehub.proxies.bridgehub, BRIDGEHUB_CHAIN_FEATURE_GATE_SLOT);
        address gate = address(uint160(uint256(value)));
        return gate == address(0) ? address(0) : Utils.getImplementation(gate);
    }
}

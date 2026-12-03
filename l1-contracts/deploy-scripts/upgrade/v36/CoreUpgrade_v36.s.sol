// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

// solhint-disable gas-custom-errors

import {ProxyUpgradeRow} from "contracts/upgrades/registry/RegistryTypes.sol";
import {L1EcosystemContract} from "contracts/upgrades/registry/libraries/ContractIdentifiers.sol";

import {DefaultCoreUpgrade} from "../default-upgrade/DefaultCoreUpgrade.s.sol";

/// @notice Core (ecosystem) side of the v36 upgrade — a REGISTRY-DRIVEN edge from v35. It changes the
///         `L1MessageRoot` and `ChainRegistrationSender` implementations, and gives the L1 wiring setters
///         of the Bridgehub, the CTMDeploymentTracker, the ChainAssetHandler, the Nullifier and the
///         AssetRouter to the upgrade authority as well as the owner. It also changes the `L1InteropHandler`,
///         `L1ChainAssetHandler` and `L1AssetRouter` code (security hardening). The base pipeline deploys them and
///         pins them in a Core-domain `ProxyUpgradeTransition`, which the merged bundle applies through
///         `CoreUpgradeExecutor.applyL1Upgrade`. This prepare emits no governance call of its own.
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
    /// @dev The sender's swap runs its `initializeUpgrade`, which copies the interop flags from the `L1MessageRoot`
    ///      ({protocol-docs/chain-features.md#upgrading-to-v0360}). It reads them through the new message root, so it
    ///      relies on the rows running in `L1EcosystemContract` order, which puts the message root's first.
    ///      protocol-ops holds the flag to `Inventory::reinitializes`: change both together.
    function _coreProxyUpgradeRows() internal view virtual override returns (ProxyUpgradeRow[] memory rows) {
        rows = super._coreProxyUpgradeRows();
        rows[uint256(L1EcosystemContract.ChainRegistrationSender)].callInitializeUpgrade = true;
    }
}

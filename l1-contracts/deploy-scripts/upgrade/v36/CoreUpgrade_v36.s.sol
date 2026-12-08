// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

// solhint-disable gas-custom-errors

import {IBridgehubBase} from "contracts/core/bridgehub/IBridgehubBase.sol";
import {ProxyUpgradeRow} from "contracts/upgrades/registry/RegistryTypes.sol";
import {L1EcosystemContract} from "contracts/upgrades/registry/libraries/ContractIdentifiers.sol";

import {DefaultCoreUpgrade} from "../default-upgrade/DefaultCoreUpgrade.s.sol";

/// @notice Core (ecosystem) side of the v36 upgrade — a REGISTRY-DRIVEN edge from v35. It changes the
///         `L1MessageRoot` and `ChainRegistrationSender` implementations, and gives the L1 wiring setters
///         of the Bridgehub, the CTMDeploymentTracker, the ChainAssetHandler, the Nullifier and the
///         AssetRouter to the upgrade authority as well as the owner. It also changes the `L1InteropHandler`,
///         `L1ChainAssetHandler`, `L1AssetRouter` and `L1NativeTokenVault` code. The base pipeline deploys them and
///         pins them in a Core-domain `ProxyUpgradeTransition`, which the merged bundle applies through
///         `CoreUpgradeExecutor.applyL1Upgrade`. This prepare emits no governance call of its own.
// solhint-disable-next-line contract-name-capwords
contract CoreUpgrade_v36 is DefaultCoreUpgrade {
    /// @notice The native token vault's storage slot of v0.35.0's `chainBalanceBackfillPending` mapping, which
    ///         v0.36.0 keeps as `__DEPRECATED_chainBalanceBackfillPending`.
    uint256 internal constant V35_BACKFILL_PENDING_SLOT = 259;

    /// @inheritdoc DefaultCoreUpgrade
    function prepareEcosystemUpgrade() public virtual override {
        _requireNoChainPendingV35Backfill();
        super.prepareEcosystemUpgrade();
    }

    /// @notice Refuses the upgrade while the native token vault still marks a chain pending its v0.35.0 backfill
    ///         ({protocol-docs/interop-gating.md#backfill}).
    /// @dev Reads the mapping's slot because v0.36.0 removed its getter: a v0.36.x patch reruns this prepare over a
    ///      v0.36.0 vault.
    function _requireNoChainPendingV35Backfill() internal view {
        address nativeTokenVault = coreAddresses.bridges.proxies.l1NativeTokenVault;
        uint256[] memory chainIds = IBridgehubBase(coreAddresses.bridgehub.proxies.bridgehub).getAllZKChainChainIDs();
        uint256 length = chainIds.length;
        for (uint256 i = 0; i < length; ++i) {
            uint256 chainId = chainIds[i];
            bytes32 pending = vm.load(nativeTokenVault, keccak256(abi.encode(chainId, V35_BACKFILL_PENDING_SLOT)));
            require(
                pending == bytes32(0),
                string.concat(
                    "core upgrade refused: chain ",
                    vm.toString(chainId),
                    " is pending its v0.35.0 backfill: set it and call markBackfilled first"
                )
            );
        }
    }

    /// @inheritdoc DefaultCoreUpgrade
    function changedEcosystemImplementations() internal view virtual override returns (string[] memory names) {
        names = new string[](9);
        names[0] = "L1MessageRoot";
        names[1] = "ChainRegistrationSender";
        names[2] = "L1Bridgehub";
        names[3] = "CTMDeploymentTracker";
        names[4] = "L1ChainAssetHandler";
        names[5] = "L1Nullifier";
        names[6] = "L1AssetRouter";
        names[7] = "L1NativeTokenVault";
        names[8] = "L1InteropHandler";
    }

    /// @inheritdoc DefaultCoreUpgrade
    /// @dev The vault's swap runs its `initializeUpgrade`, which stores the Bridgehub's sender. The sender's swap runs
    ///      its own, which copies the interop flags from the `L1MessageRoot`
    ///      ({protocol-docs/chain-features.md#upgrading-to-v0360}). It reads them through the new message root, so it
    ///      relies on the rows running in `L1EcosystemContract` order, which puts the message root's first.
    ///      protocol-ops holds the flags to `Inventory::reinitializes`: change both together.
    function _coreProxyUpgradeRows() internal view virtual override returns (ProxyUpgradeRow[] memory rows) {
        rows = super._coreProxyUpgradeRows();
        rows[uint256(L1EcosystemContract.L1NativeTokenVault)].callInitializeUpgrade = true;
        rows[uint256(L1EcosystemContract.ChainRegistrationSender)].callInitializeUpgrade = true;
    }
}

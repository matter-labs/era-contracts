// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {IChainTypeManager} from "../state-transition/IChainTypeManager.sol";
import {IUpgradePreconditionChecker} from "../upgrades/IUpgradePreconditionChecker.sol";
import {IChainConfigApplier} from "../state-transition/chain-interfaces/IChainConfigApplier.sol";

/// @notice A chain configuration update its admin scheduled.
/// @param changes The `IAdmin` setter calls of the update.
/// @param timestamp The timestamp from which the update can be applied; `0` if none is scheduled.
struct ScheduledChainConfigUpdate {
    bytes[] changes;
    uint256 timestamp;
}

/// @title IServerNotifier
/// @notice Events and external API for ServerNotifier.
interface IServerNotifier is IChainConfigApplier {
    /// @notice Emitted to notify the server before a chain migrates to the ZK gateway.
    /// @param chainId The identifier for the chain initiating migration to the ZK gateway.
    /// @param migrationNumber The migration number for this migration.
    event MigrateToGateway(uint256 indexed chainId, uint256 migrationNumber);

    /// @notice Emitted to notify the server before a chain migrates from the ZK gateway.
    /// @param chainId The identifier for the chain initiating migration from the ZK gateway.
    /// @param migrationNumber The migration number for this migration.
    event MigrateFromGateway(uint256 indexed chainId, uint256 migrationNumber);

    /// @notice Emitted whenever an upgrade timestamp is set.
    /// @param chainId The ID of the chain where the upgrade is scheduled.
    /// @param protocolVersion The protocol version being scheduled.
    /// @param upgradeTimestamp UNIX timestamp when the upgrade is expected.
    event UpgradeTimestampUpdated(uint256 indexed chainId, uint256 indexed protocolVersion, uint256 upgradeTimestamp);

    /// @notice Emitted when a protocol version's precondition checker changes.
    /// @param protocolVersion The old protocol version the checker guards scheduling from.
    /// @param checker The registered checker; zero when deregistered.
    event UpgradePreconditionCheckerSet(uint256 indexed protocolVersion, address checker);

    /// @notice Emitted when a chain admin schedules a configuration update.
    /// @param chainId The ID of the chain the update is for.
    /// @param changes The `IAdmin` setter calls of the update.
    /// @param timestamp UNIX timestamp from which the update can be applied.
    event ChainConfigUpdateScheduled(uint256 indexed chainId, bytes[] changes, uint256 timestamp);

    /// @notice Emitted when a chain admin cancels the scheduled configuration update.
    /// @param chainId The ID of the chain the update was for.
    event ChainConfigUpdateCancelled(uint256 indexed chainId);

    /// @notice Emitted when the scheduled configuration update of a chain is applied.
    /// @param chainId The ID of the chain the update was for.
    /// @param changes The `IAdmin` setter calls the update consisted of.
    event ChainConfigUpdateApplied(uint256 indexed chainId, bytes[] changes);

    /// @notice Returns the upgrade timestamp for a specific chain ID and protocol version.
    /// @param _chainId The ID of the chain to query.
    /// @param _oldProtocolVersion The protocol version to query.
    /// @return The timestamp at which the upgrade is expected.
    function protocolVersionToUpgradeTimestamp(
        uint256 _chainId,
        uint256 _oldProtocolVersion
    ) external view returns (uint256);

    /// @notice The CTM whose chain admins the notifier serves.
    /// @dev The CTM-domain executor reads it on every engine leg, so every notifier implementation keeps it.
    function chainTypeManager() external view returns (IChainTypeManager);

    function setChainTypeManager(IChainTypeManager _chainTypeManager) external;

    function migrateToGateway(uint256 _chainId) external;

    function migrateFromGateway(uint256 _chainId) external;

    function setUpgradeTimestamp(uint256 _chainId, uint256 _upgradeTimestamp) external;

    /// @notice Returns the checker for upgrades from a protocol version, or zero if none.
    /// @param _oldProtocolVersion The protocol version chains upgrade *from*.
    function upgradePreconditionChecker(
        uint256 _oldProtocolVersion
    ) external view returns (IUpgradePreconditionChecker);

    /// @notice Sets the checker for a protocol version; see {docs/upgrade-scheduling.md}.
    /// @param _oldProtocolVersion The protocol version chains upgrade *from*.
    /// @param _checker The checker to consult in `setUpgradeTimestamp`; zero to deregister.
    function setUpgradePreconditionChecker(uint256 _oldProtocolVersion, IUpgradePreconditionChecker _checker) external;

    /// @notice Returns the configuration update scheduled for a chain.
    /// @param _chainId The ID of the chain to query.
    /// @return changes The `IAdmin` setter calls of the update.
    /// @return timestamp The timestamp from which the update can be applied; `0` if no update is scheduled.
    function chainConfigUpdates(uint256 _chainId) external view returns (bytes[] memory changes, uint256 timestamp);

    /// @notice Schedules a configuration update of a chain that has none scheduled. Only the chain admin.
    /// See {docs/chain-config.md#scheduled-configuration-updates}.
    /// @param _chainId The ID of the chain the update is for.
    /// @param _changes The `IAdmin` setter calls of the update.
    /// @param _timestamp The timestamp from which the update can be applied.
    function scheduleChainConfigUpdate(uint256 _chainId, bytes[] calldata _changes, uint256 _timestamp) external;

    /// @notice Cancels the configuration update scheduled for a chain. Only the chain admin.
    /// @dev Cancelling an update that is due strands the blocks a node already produced under it.
    /// See {docs/chain-config.md#scheduled-configuration-updates}.
    /// @param _chainId The ID of the chain the update is for.
    function cancelChainConfigUpdate(uint256 _chainId) external;
}

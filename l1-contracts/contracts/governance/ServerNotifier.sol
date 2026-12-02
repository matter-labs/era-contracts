// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {Ownable2Step} from "@openzeppelin/contracts-v4/access/Ownable2Step.sol";
import {Initializable} from "@openzeppelin/contracts-v4/proxy/utils/Initializable.sol";
import {
    ChainConfigUpdateAlreadyDue,
    ChainConfigUpdateMismatch,
    CutDataForProtocolVersionNotAvailable,
    NoPendingChainConfigUpdate,
    NotAZKChain,
    Unauthorized,
    UpgradeTimestampNotReached,
    ZeroAddress,
    ZeroUpgradeTimestamp
} from "../common/L1ContractErrors.sol";
import {ReentrancyGuard} from "../common/ReentrancyGuard.sol";
import {IServerNotifier, ScheduledChainConfigUpdate} from "./IServerNotifier.sol";
import {IUpgradePreconditionChecker} from "../upgrades/IUpgradePreconditionChecker.sol";
import {IChainTypeManager} from "../state-transition/IChainTypeManager.sol";
import {IChainConfig} from "../state-transition/chain-interfaces/IChainConfig.sol";
import {IChainConfigApplier} from "../state-transition/chain-interfaces/IChainConfigApplier.sol";
import {IGetters} from "../state-transition/chain-interfaces/IGetters.sol";
import {NotSettlementLayer} from "../state-transition/L1StateTransitionErrors.sol";
import {IBridgehubBase} from "../core/bridgehub/IBridgehubBase.sol";
import {IChainAssetHandlerBase} from "../core/chain-asset-handler/IChainAssetHandler.sol";
import {IL1ChainAssetHandler} from "../core/chain-asset-handler/IL1ChainAssetHandler.sol";
import {ChainNotReadyForMigration} from "../core/bridgehub/L1BridgehubErrors.sol";

/// @title ServerNotifier
/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
/// @notice This contract lets chain admins notify the server of migrations, upgrade timestamps and scheduled chain
///         config updates, and applies those updates once they are due.
/// @dev The proxy sits under the CTM-domain `ProxyAdmin`, and its `owner` is the CTM's governing
///      authority: the bound `CTMUpgradeExecutor` (see {docs/upgrade-operations.md}).
contract ServerNotifier is Ownable2Step, ReentrancyGuard, Initializable, IServerNotifier {
    /// @notice The chainTypeManager, which is used to retrieve chain administrator addresses.
    IChainTypeManager public chainTypeManager;

    /// @notice Maps each chainId => protocolVersion => expected upgrade timestamp.
    mapping(uint256 chainId => mapping(uint256 oldProtocolVersion => uint256 upgradeTimestamp))
        public protocolVersionToUpgradeTimestamp;

    /// @inheritdoc IServerNotifier
    mapping(uint256 oldProtocolVersion => IUpgradePreconditionChecker checker)
        public
        override upgradePreconditionChecker;

    /// @notice Maps each chainId => the configuration update its admin scheduled.
    mapping(uint256 chainId => ScheduledChainConfigUpdate update) internal chainConfigUpdates;

    /// @notice Modifier to ensure the caller is the administrator of the specified chain.
    /// @param _chainId The ID of the chain that requires the caller to be an admin.
    modifier onlyChainAdmin(uint256 _chainId) {
        if (msg.sender != chainTypeManager.getChainAdmin(_chainId)) {
            revert Unauthorized(msg.sender);
        }
        _;
    }

    /// @dev Initialize the implementation to prevent Parity hack.
    constructor() {
        _disableInitializers();
    }

    /// @notice Initializes the contract by setting the initial owner.
    /// @param _initialOwner The address that will be set as the contract owner.
    function initialize(address _initialOwner) public initializer reentrancyGuardInitializer {
        if (_initialOwner == address(0)) {
            revert ZeroAddress();
        }
        _transferOwnership(_initialOwner);
    }

    /// @notice Sets the chainTypeManager contract which is responsible for providing chain administrator information.
    /// @param _chainTypeManager The address of the chainTypeManager contract.
    /// @dev Callable only by the current owner.
    function setChainTypeManager(IChainTypeManager _chainTypeManager) external onlyOwner {
        if (address(_chainTypeManager) == address(0)) {
            revert ZeroAddress();
        }
        chainTypeManager = IChainTypeManager(_chainTypeManager);
    }

    /// @notice Emits an event to signal that the chain is migrating to a gateway.
    /// @param _chainId The identifier of the chain that is migrating.
    /// @dev Restricted to the chain administrator.
    /// @dev The migration number is incremented by 1 to match the value that ChainAssetHandler will emit after increment.
    function migrateToGateway(uint256 _chainId) external onlyChainAdmin(_chainId) {
        uint256 migrationNumber = _getMigrationNumber(_chainId) + 1;
        address bridgehub = chainTypeManager.BRIDGE_HUB();

        // Footgun check
        address chainAssetHandler = IBridgehubBase(bridgehub).chainAssetHandler();
        require(
            IL1ChainAssetHandler(chainAssetHandler).isReadyForMigration(_chainId),
            ChainNotReadyForMigration(_chainId)
        );

        emit MigrateToGateway(_chainId, migrationNumber);
    }

    /// @notice Emits an event to signal that the chain is migrating from a gateway.
    /// @param _chainId The identifier of the chain that is migrating.
    /// @dev Restricted to the chain administrator.
    /// @dev The migration number is incremented by 1 to match the value that ChainAssetHandler will emit after increment.
    function migrateFromGateway(uint256 _chainId) external onlyChainAdmin(_chainId) {
        uint256 migrationNumber = _getMigrationNumber(_chainId) + 1;
        emit MigrateFromGateway(_chainId, migrationNumber);
    }

    /// @notice Gets the migration number for a chain from the ChainAssetHandler.
    /// @param _chainId The identifier of the chain.
    /// @return The current migration number for the chain.
    function _getMigrationNumber(uint256 _chainId) internal view returns (uint256) {
        address bridgehub = chainTypeManager.BRIDGE_HUB();
        address chainAssetHandler = IBridgehubBase(bridgehub).chainAssetHandler();
        return IChainAssetHandlerBase(chainAssetHandler).migrationNumber(_chainId);
    }

    /// @notice Set the expected upgrade timestamp for a specific protocol version. Only allowed to be called by ChainAdmin.
    /// @param _chainId The chainId of the ZKsync chain for which the upgrade timestamp is being set.
    /// @param _upgradeTimestamp The timestamp at which the chain node should expect the upgrade to happen.
    function setUpgradeTimestamp(uint256 _chainId, uint256 _upgradeTimestamp) external onlyChainAdmin(_chainId) {
        if (_upgradeTimestamp == 0) {
            revert ZeroUpgradeTimestamp();
        }
        uint256 oldProtocolVersion = chainTypeManager.getProtocolVersion(_chainId);
        // The committed transition proves an upgrade is actually scheduled for the version the
        // chain departs from.
        if (chainTypeManager.upgradeTransition(oldProtocolVersion) == address(0)) {
            revert CutDataForProtocolVersionNotAvailable(oldProtocolVersion);
        }
        IUpgradePreconditionChecker checker = upgradePreconditionChecker[oldProtocolVersion];
        if (address(checker) != address(0)) {
            checker.checkUpgradePreconditions(_chainId, chainTypeManager.getZKChain(_chainId));
        }
        protocolVersionToUpgradeTimestamp[_chainId][oldProtocolVersion] = _upgradeTimestamp;
        emit UpgradeTimestampUpdated(_chainId, oldProtocolVersion, _upgradeTimestamp);
    }

    /// @inheritdoc IServerNotifier
    function setUpgradePreconditionChecker(
        uint256 _oldProtocolVersion,
        IUpgradePreconditionChecker _checker
    ) external onlyOwner {
        upgradePreconditionChecker[_oldProtocolVersion] = _checker;
        emit UpgradePreconditionCheckerSet(_oldProtocolVersion, address(_checker));
    }

    /// @inheritdoc IServerNotifier
    function scheduledChainConfigUpdate(
        uint256 _chainId
    ) external view returns (bytes[] memory changes, uint256 timestamp) {
        ScheduledChainConfigUpdate storage update = chainConfigUpdates[_chainId];
        return (update.changes, update.timestamp);
    }

    /// @inheritdoc IServerNotifier
    function scheduleChainConfigUpdate(
        uint256 _chainId,
        bytes[] calldata _changes,
        uint256 _timestamp
    ) external onlyChainAdmin(_chainId) {
        if (_timestamp == 0) {
            revert ZeroUpgradeTimestamp();
        }
        uint256 scheduledTimestamp = chainConfigUpdates[_chainId].timestamp;
        // A node may already run the due update, so replacing it takes an explicit `cancelChainConfigUpdate`.
        if (scheduledTimestamp != 0 && block.timestamp >= scheduledTimestamp) {
            revert ChainConfigUpdateAlreadyDue(scheduledTimestamp);
        }
        IChainConfig(chainTypeManager.getZKChain(_chainId)).validateChainConfigUpdate(_changes);

        delete chainConfigUpdates[_chainId];
        ScheduledChainConfigUpdate storage update = chainConfigUpdates[_chainId];
        // The legacy code generator cannot copy a nested calldata array to storage in one assignment.
        uint256 length = _changes.length;
        for (uint256 i = 0; i < length; ++i) {
            update.changes.push(_changes[i]);
        }
        update.timestamp = _timestamp;
        emit ChainConfigUpdateScheduled(_chainId, _changes, _timestamp);
    }

    /// @inheritdoc IServerNotifier
    function cancelChainConfigUpdate(uint256 _chainId) external onlyChainAdmin(_chainId) {
        if (chainConfigUpdates[_chainId].timestamp == 0) {
            revert NoPendingChainConfigUpdate();
        }
        delete chainConfigUpdates[_chainId];
        emit ChainConfigUpdateCancelled(_chainId);
    }

    /// @inheritdoc IChainConfigApplier
    /// @dev Only the chain type manager's ValidatorTimelock, which checks the caller's `UPGRADER_ROLE`, or the chain
    /// admin. Calls each change on the chain; the setters accept this contract and check their values again.
    function applyChainConfigUpdate(address _chainAddress, bytes[] calldata _expectedChanges) external {
        uint256 chainId = IGetters(_chainAddress).getChainId();
        if (chainTypeManager.getZKChain(chainId) != _chainAddress) {
            revert NotAZKChain(_chainAddress);
        }
        if (
            msg.sender != chainTypeManager.validatorTimelockPostV29() &&
            msg.sender != chainTypeManager.getChainAdmin(chainId)
        ) {
            revert Unauthorized(msg.sender);
        }
        // Applied anywhere else, the update would not reach the chain's live configuration.
        if (IGetters(_chainAddress).getSettlementLayer() != address(0)) {
            revert NotSettlementLayer();
        }
        uint256 timestamp = chainConfigUpdates[chainId].timestamp;
        if (timestamp == 0) {
            revert NoPendingChainConfigUpdate();
        }
        if (block.timestamp < timestamp) {
            revert UpgradeTimestampNotReached(timestamp, block.timestamp);
        }
        bytes[] memory scheduledChanges = chainConfigUpdates[chainId].changes;
        bytes32 scheduledHash = keccak256(abi.encode(scheduledChanges));
        bytes32 expectedHash = keccak256(abi.encode(_expectedChanges));
        if (scheduledHash != expectedHash) {
            revert ChainConfigUpdateMismatch(expectedHash, scheduledHash);
        }
        delete chainConfigUpdates[chainId];

        uint256 length = _expectedChanges.length;
        for (uint256 i = 0; i < length; ++i) {
            // slither-disable-next-line calls-loop
            (bool success, bytes memory returnData) = _chainAddress.call(_expectedChanges[i]);
            if (!success) {
                // Propagate an error if the call fails.
                assembly {
                    revert(add(returnData, 0x20), mload(returnData))
                }
            }
        }
        emit ChainConfigUpdateApplied(chainId, _expectedChanges);
    }
}

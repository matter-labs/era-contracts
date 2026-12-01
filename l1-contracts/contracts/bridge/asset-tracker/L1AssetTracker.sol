// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts-v4/token/ERC20/IERC20.sol";

import {
    GatewayToL1TokenBalanceMigrationData,
    L1ToGatewayTokenBalanceMigrationData,
    MigrationConfirmationData
} from "../../common/Messaging.sol";
import {
    GW_ASSET_TRACKER_ADDR,
    L2_ASSET_TRACKER_ADDR,
    L2_CHAIN_ASSET_HANDLER_ADDR
} from "../../common/l2-helpers/L2ContractAddresses.sol";
import {INativeTokenVaultBase} from "../ntv/INativeTokenVaultBase.sol";
import {InvalidChainId, InvalidProof, Unauthorized, ZeroAddress} from "../../common/L1ContractErrors.sol";
import {
    IMessageRootBase,
    V31_UPGRADE_CHAIN_BATCH_NUMBER_PLACEHOLDER_VALUE
} from "../../core/message-root/IMessageRoot.sol";
import {IBridgehubBase} from "../../core/bridgehub/IBridgehubBase.sol";
import {FinalizeL1DepositParams, IL1Nullifier} from "../../bridge/interfaces/IL1Nullifier.sol";
import {IMailbox} from "../../state-transition/chain-interfaces/IMailbox.sol";
import {IL1NativeTokenVault} from "../../bridge/ntv/IL1NativeTokenVault.sol";
import {IGetters} from "../../state-transition/chain-interfaces/IGetters.sol";
import {IChainTypeManager} from "../../state-transition/IChainTypeManager.sol";
import {IShutdownClaimDistributor} from "../shutdown/IShutdownClaimDistributor.sol";
import {ShutdownDistributorInstaller} from "../shutdown/ShutdownDistributorInstaller.sol";

import {TransientPrimitivesLib} from "../../common/libraries/TransientPrimitives/TransientPrimitives.sol";
import {
    AmountToKeepOnL1NotUint256,
    AssetBalanceNotOnL1,
    AssetIdNotRegistered,
    ChainNotShutdown,
    NoChainBalanceToSend,
    SettlementLayerCannotBeShutdown,
    NotShutdownChainNativeAsset,
    ShutdownChainNativeAsset,
    ShutdownChainNativeAssetAlreadyMinted,
    ShutdownDistributorNotInitialized,
    AssetNotMigratedFromNTV,
    ChainAdminNotOwner,
    ChainIsShutdown,
    ChainBalanceMustBeZeroBeforeMigration,
    ChainValidatorNotRemoved,
    TransactionFiltererNotSet,
    InvalidAssetMigrationNumber,
    InvalidChainMigrationNumber,
    InvalidMigrationAmount,
    InvalidMigrationNumber,
    InvalidSender,
    InvalidSettlementLayer,
    InvalidShutdownDistributor,
    InvalidVersion,
    InvalidWithdrawalChainId,
    AssetAlreadyRegistered,
    NotMigratedChain,
    OnlyWhitelistedSettlementLayer,
    TransientBalanceChangeAlreadySet,
    ZKsyncOSChainCannotBeShutdown
} from "./AssetTrackerErrors.sol";
import {AssetTrackerBase} from "./AssetTrackerBase.sol";
import {MAX_TOKEN_BALANCE, TOKEN_BALANCE_MIGRATION_DATA_VERSION} from "./IAssetTrackerBase.sol";
import {IGWAssetTracker} from "./IGWAssetTracker.sol";
import {IL1AssetTracker} from "./IL1AssetTracker.sol";
import {IL2AssetTracker} from "./IL2AssetTracker.sol";
import {DataEncoding} from "../../common/libraries/DataEncoding.sol";
import {IChainAssetHandlerBase} from "../../core/chain-asset-handler/IChainAssetHandler.sol";
import {IL2ChainAssetHandler} from "../../core/chain-asset-handler/IL2ChainAssetHandler.sol";
import {IL1MessageRoot} from "../../core/message-root/IL1MessageRoot.sol";
import {MIGRATION_NUMBER_SETTLEMENT_LAYER_TO_L1} from "../../common/Config.sol";

contract L1AssetTracker is AssetTrackerBase, IL1AssetTracker {
    IBridgehubBase public immutable BRIDGE_HUB;

    INativeTokenVaultBase public immutable NATIVE_TOKEN_VAULT;

    IMessageRootBase public immutable MESSAGE_ROOT;

    IL1Nullifier public immutable L1_NULLIFIER;

    IChainAssetHandlerBase public chainAssetHandler;

    mapping(uint256 chainId => mapping(bytes32 assetId => InteropL1Info info)) internal interopInfo;

    /// @notice The shutdown state of each chain. All zero for chains that are not shut down.
    /// @dev Both fields are set together by the governance (owner) via `shutdownChain`. After that, `chainAdmin` never
    /// changes, and `distributor` can only be replaced by the governance via `setShutdownDistributor`, which rejects
    /// the zero address. So once `chainAdmin` is non-zero, `distributor` is always a non-zero address set by the
    /// governance.
    mapping(uint256 chainId => ShutdownChainInfo info) public shutdownChainInfo;

    /// @notice Whether the chain admin has minted the given token native to the shut down chain for the distributor.
    mapping(uint256 chainId => mapping(bytes32 assetId => bool isMinted)) public isShutdownChainNativeAssetMinted;

    function _nativeTokenVault() internal view override returns (INativeTokenVaultBase) {
        return NATIVE_TOKEN_VAULT;
    }

    modifier onlyWhitelistedSettlementLayer(uint256 _callerChainId) {
        require(
            BRIDGE_HUB.whitelistedSettlementLayers(_callerChainId) &&
                BRIDGE_HUB.getZKChain(_callerChainId) == msg.sender,
            OnlyWhitelistedSettlementLayer(BRIDGE_HUB.getZKChain(_callerChainId), msg.sender)
        );
        _;
    }

    /// @notice Modifier to ensure the caller is the specified chain.
    /// @param _chainId The ID of the chain that has to be the caller.
    modifier onlyChain(uint256 _chainId) {
        if (msg.sender != BRIDGE_HUB.getZKChain(_chainId)) {
            revert Unauthorized(msg.sender);
        }
        _;
    }

    /*//////////////////////////////////////////////////////////////
                    Initialization
    //////////////////////////////////////////////////////////////*/

    constructor(address _bridgehub, address _nativeTokenVault, address _messageRoot) reentrancyGuardInitializer {
        _disableInitializers();

        BRIDGE_HUB = IBridgehubBase(_bridgehub);
        NATIVE_TOKEN_VAULT = INativeTokenVaultBase(_nativeTokenVault);
        MESSAGE_ROOT = IMessageRootBase(_messageRoot);
        L1_NULLIFIER = IL1Nullifier(IL1NativeTokenVault(_nativeTokenVault).L1_NULLIFIER());
    }

    function initialize(address _owner) external reentrancyGuardInitializer initializer {
        require(_owner != address(0), ZeroAddress());
        _transferOwnership(_owner);
    }

    function setAddresses() external onlyOwner {
        chainAssetHandler = IChainAssetHandlerBase(BRIDGE_HUB.chainAssetHandler());
    }

    function _requireRegistered(bytes32 _assetId) internal {
        if (!isAssetRegistered[_assetId]) {
            revert AssetIdNotRegistered(_assetId);
        }
    }

    /// @notice This function is used to migrate the token balance from the NTV to the AssetTracker for V31 upgrade.
    /// @dev The only way to register a legacy token.
    /// @dev Note, that this function performs O(number of chains) calls to NTV. It relies on the fact
    /// that the max number of chains is bound by 100, so this function should be always processable.
    /// @dev We need to migrate the balance for every single chain first to ensure that the `preV31ChainBalance`
    /// is set correctly for the origin chain.
    /// @dev After all the pre-31 tokens are registered, this function can be deleted.
    /// @param _assetId The asset id of the token to migrate the token balance for.
    function registerLegacyToken(bytes32 _assetId) public {
        IL1NativeTokenVault l1NTV = IL1NativeTokenVault(address(NATIVE_TOKEN_VAULT));
        uint256 originChainId = NATIVE_TOKEN_VAULT.originChainId(_assetId);
        require(originChainId != 0, InvalidChainId());

        // This function is only intended to be used for legacy tokens that have not yet been registered.
        if (isAssetRegistered[_assetId]) {
            revert AssetAlreadyRegistered(_assetId);
        }

        uint256[] memory allZKChainIds = BRIDGE_HUB.getAllZKChainChainIDs();
        uint256 allZKChainIdsLength = allZKChainIds.length;

        uint256 totalBridgedOut = 0;

        for (uint256 i = 0; i < allZKChainIdsLength; ++i) {
            uint256 chainId = allZKChainIds[i];
            // This require should never be triggered in production, it is an invariant check
            // chainBalance inside the L1AT should never be incremented until the token is registered.
            if (chainBalance[chainId][_assetId] != 0) {
                revert ChainBalanceMustBeZeroBeforeMigration(chainId, _assetId, chainBalance[chainId][_assetId]);
            }

            // Origin chain id will be handled later in this function.
            if (chainId == originChainId) {
                continue;
            }

            // slither-disable-next-line reentrancy-eth,reentrancy-no-eth
            uint256 migratedBalance = l1NTV.migrateTokenBalanceToAssetTracker(chainId, _assetId);

            chainBalance[chainId][_assetId] = migratedBalance;
            interopInfo[chainId][_assetId].preV31ChainBalance = migratedBalance;
            totalBridgedOut += migratedBalance;
        }
        // Similar to the above, it is just an invariant check that should never be hit
        if (chainBalance[block.chainid][_assetId] != 0) {
            revert ChainBalanceMustBeZeroBeforeMigration(
                block.chainid,
                _assetId,
                chainBalance[block.chainid][_assetId]
            );
        }

        // The token is not native to L1, so we also have to account for the amount bridged to L1.
        if (originChainId != block.chainid) {
            address tokenAddress = NATIVE_TOKEN_VAULT.tokenAddress(_assetId);
            // Note, that here we have an implicit invariant that the token's total supply
            // can never be changed before this migration happens. So until a token is registered, all withdrawals must fail.
            // Note, that if a token is a bridged token native to L2, its representation on L1
            // is deployed by NativeTokenVault as `BridgedStandardERC20`, so we can safely assume the returned value
            // will be correct.
            uint256 migratedBalance = IERC20(tokenAddress).totalSupply();
            chainBalance[block.chainid][_assetId] = migratedBalance;
            interopInfo[block.chainid][_assetId].preV31ChainBalance = migratedBalance;
            totalBridgedOut += migratedBalance;
        }

        // Handling origin chain case.
        chainBalance[originChainId][_assetId] = MAX_TOKEN_BALANCE - totalBridgedOut;
        interopInfo[originChainId][_assetId].preV31ChainBalance = MAX_TOKEN_BALANCE - totalBridgedOut;
        isAssetRegistered[_assetId] = true;
    }

    /// @inheritdoc AssetTrackerBase
    function registerNewTokenIfNeeded(bytes32 _assetId, uint256 _originChainId) public override onlyNativeTokenVault {
        if (!isAssetRegistered[_assetId]) {
            _registerNewTokenInner(_originChainId, _assetId);
        }
    }

    /// @notice An internal function used to register a new token.
    /// @param _originChainId The origin chain id of the token to register.
    /// @param _assetId The asset id of the token to register.
    /// @dev Note, that it assumes that the token is not registered yet. It is important
    /// that the caller double checks it.
    function _registerNewTokenInner(uint256 _originChainId, bytes32 _assetId) internal {
        isAssetRegistered[_assetId] = true;
        chainBalance[_originChainId][_assetId] = MAX_TOKEN_BALANCE;
        // For any new native token, we treat `preV31ChainBalance` as if at the moment of the inception
        // there was an infinite deposit to the chain.
        interopInfo[_originChainId][_assetId].preV31ChainBalance = MAX_TOKEN_BALANCE;
    }

    /*//////////////////////////////////////////////////////////////
                    Token deposits and withdrawals
    //////////////////////////////////////////////////////////////*/

    /// @notice Called on the L1 when a deposit to the chain happens.
    /// @dev As the chain does not update its balance when settling on L1.
    /// @param _chainId The destination chain id of the transfer.
    function handleChainBalanceIncreaseOnL1(
        uint256 _chainId,
        bytes32 _assetId,
        uint256 _amount,
        uint256 // _tokenOriginChainId
    ) external onlyNativeTokenVault {
        require(!isChainShutdown(_chainId), ChainIsShutdown());
        _requireRegistered(_assetId);
        uint256 currentSettlementLayer = BRIDGE_HUB.settlementLayer(_chainId);
        if (_tokenCanSkipMigrationOnSettlementLayer(_chainId, _assetId)) {
            _forceSetAssetMigrationNumber(_chainId, _assetId);
        }

        uint256 chainToUpdate = currentSettlementLayer == block.chainid ? _chainId : currentSettlementLayer;
        if (currentSettlementLayer != block.chainid) {
            bytes32 baseTokenAssetId = BRIDGE_HUB.baseTokenAssetId(_chainId);
            if (baseTokenAssetId != _assetId) {
                _setTransientBalanceChange(_chainId, _assetId, _amount);
            }
        } else {
            interopInfo[_chainId][_assetId].totalDepositedFromL1 += _amount;
        }

        chainBalance[chainToUpdate][_assetId] += _amount;
        _decreaseChainBalance(block.chainid, _assetId, _amount);
    }

    /// @notice We set the transient balance change so the Mailbox can consume it so the Gateway can keep track of the balance change.
    function _setTransientBalanceChange(uint256 _chainId, bytes32 _assetId, uint256 _amount) internal {
        uint256 key = uint256(keccak256(abi.encode(_chainId)));
        uint256 storedAssetId = TransientPrimitivesLib.getUint256(key);
        uint256 storedAmount = TransientPrimitivesLib.getUint256(key + 1);
        require(storedAssetId == 0, TransientBalanceChangeAlreadySet(storedAssetId, storedAmount));
        require(storedAmount == 0, TransientBalanceChangeAlreadySet(storedAssetId, storedAmount));
        TransientPrimitivesLib.set(key, uint256(_assetId));
        TransientPrimitivesLib.set(key + 1, _amount);
    }

    /// @notice Called on the L1 by the gateway's mailbox when a deposit happens
    /// @notice Used for deposits via Gateway.
    /// @dev Note that this function assumes that all whitelisted settlement layers are trusted.
    function consumeBalanceChange(
        uint256 _callerChainId,
        uint256 _chainId
    ) external onlyWhitelistedSettlementLayer(_callerChainId) returns (bytes32 assetId, uint256 amount) {
        uint256 key = uint256(keccak256(abi.encode(_chainId)));
        assetId = bytes32(TransientPrimitivesLib.getUint256(key));
        amount = TransientPrimitivesLib.getUint256(key + 1);
        TransientPrimitivesLib.set(key, 0);
        TransientPrimitivesLib.set(key + 1, 0);
    }

    /// @notice Called on the L1 when a withdrawal from the chain happens, or when a failed deposit is undone.
    /// @dev As the chain does not update its balance when settling on L1.
    function handleChainBalanceDecreaseOnL1(
        uint256 _chainId,
        bytes32 _assetId,
        uint256 _amount
    ) external onlyNativeTokenVault {
        // Once a chain is shut down, its users can only get their funds via the shutdown distributor,
        // whose snapshot is expected to include all unfinalized withdrawals, unclaimed failed deposits and unprocessed
        // priority operations (deposits included).
        require(!isChainShutdown(_chainId), ChainIsShutdown());
        uint256 chainToUpdate = _getWithdrawalChain(_chainId);
        _requireRegistered(_assetId);

        if (chainToUpdate == _chainId) {
            interopInfo[_chainId][_assetId].totalClaimedOnL1 += _amount;
        }

        _decreaseChainBalance(chainToUpdate, _assetId, _amount);
        chainBalance[block.chainid][_assetId] += _amount;
    }

    /// @notice Determines which chain's balance should be updated for a withdrawal operation.
    /// @dev This function handles the complex logic around V31 upgrade transitions and settlement layer changes.
    /// @dev The key insight is that before V31, withdrawals affected the chain's own balance, but after V31,
    /// @dev withdrawals from Gateway-settled chains affect the Gateway's balance instead.
    /// @param _chainId The ID of the chain from which the withdrawal is being processed.
    /// @return chainToUpdate The chain ID whose balance should be decremented for this withdrawal.
    function _getWithdrawalChain(uint256 _chainId) internal view returns (uint256 chainToUpdate) {
        (uint256 settlementLayer, uint256 l2BatchNumber) = L1_NULLIFIER.getTransientSettlementLayer();
        // This is the batch starting from which it is the responsibility of all the settlement layers to ensure that
        // all withdrawals coming from the chain are backed by the balance of this settlement layer.
        // Note, that since this method is used for claiming failed deposits, it implies that any failed deposit that has been processed
        // while the chain settled on top of Gateway, has been accredited to Gateway's balance.
        // For all the batches smaller than that, the responsibility lies with the chain itself.
        uint256 v31UpgradeChainBatchNumber = IL1MessageRoot(address(MESSAGE_ROOT)).v31UpgradeChainBatchNumber(_chainId);

        // While a pre-existing chain still holds the placeholder, it has not finalized its v31 upgrade marker yet.
        // The marker is written atomically inside the chain's own diamond upgrade, which is exactly the point at which
        // the chain flips to the v31 protocol. Therefore, during this window the chain is still running the pre-v31
        // protocol and every executed (hence finalizable) batch is necessarily pre-v31. Pre-v31 batches are always the
        // responsibility of the chain itself (the settlement-layer accountability model only applies from the marker
        // onwards), so we attribute the withdrawal to the chain rather than reverting. This keeps withdrawals available
        // for all chains throughout the ecosystem upgrade window, and is safe because no post-v31 (settlement-layer
        // backed) batch can exist for the chain before its marker is set.
        if (v31UpgradeChainBatchNumber == V31_UPGRADE_CHAIN_BATCH_NUMBER_PLACEHOLDER_VALUE) {
            return _chainId;
        }

        /// For chains that were settling on GW before V31, we need to update the chain's chainBalance until the chain updates to V31.
        /// Logic: If no settlement layer OR the batch number is before V31 upgrade, update the chain itself.
        /// Otherwise, update the settlement layer (Gateway) balance.
        chainToUpdate = settlementLayer == 0 || l2BatchNumber < v31UpgradeChainBatchNumber ? _chainId : settlementLayer;
    }

    /// @notice This function is used to register tokens that are only deployed on L2.
    /// @dev This is needed e.g. to enable interop for a token native to the chain that has never
    /// been withdrawn to L1.
    function _autoRegisterTokenFromMigration(uint256 _originChainId, bytes32 _assetId) internal {
        // Firstly, we need to check whether we have already registered the token
        if (isAssetRegistered[_assetId]) {
            return;
        }

        // Token has never been registered, but there are two cases here:
        // - The token existed prior to v31 and we simply did not migrate its balance from NTV.
        // - The token is indeed bridged from L2 for the first time.
        // We distinguish the cases above by querying NTV.

        address tokenAddress = NATIVE_TOKEN_VAULT.tokenAddress(_assetId);

        if (tokenAddress != address(0)) {
            revert AssetNotMigratedFromNTV(_assetId);
        }

        _registerNewTokenInner(_originChainId, _assetId);
    }

    /*//////////////////////////////////////////////////////////////
                    Chain shutdown
    //////////////////////////////////////////////////////////////*/

    /// @notice Whether the chain has been irreversibly shut down.
    function isChainShutdown(uint256 _chainId) public view returns (bool) {
        return shutdownChainInfo[_chainId].chainAdmin != address(0);
    }

    /// @notice Irreversibly shuts down a chain.
    /// @dev Only callable by the governance (owner), once the governance has voted for the shutdown. No chain facets
    /// are involved: the chain is made inert in the same governance multicall, before this function is called:
    /// 1. the governance accepts the chain admin role, which the chain admin has offered with `setPendingAdmin` once
    ///    it is ready for the shutdown. Until then `acceptAdmin` reverts, and with it the whole multicall;
    /// 2. the ValidatorTimelocks are removed from the chain's validators (`ChainTypeManager.setValidator`),
    ///    so no batches can be committed, proven or executed;
    /// 3. a transaction filterer that rejects all transactions (`DenyAllTransactionFilterer`) is installed, replacing
    ///    the chain's filterer if it had one, so no deposits or other L1->L2 transactions can be requested.
    /// The governance stays the chain admin afterwards, for any future rescue operations.
    /// @dev The function checks what it can read on-chain: the admin, the timelock validators and that a filterer is set.
    /// It can not check that the filterer rejects everything, that the chain has no validators other than the
    /// ValidatorTimelocks, that the admin that handed the chain over is still the installer's `CHAIN_ADMIN` (the
    /// installer only checks it when deployed), that the distributor is a proxy administered by the governance whose
    /// implementation is a `ShutdownDistributorInstaller` pinned to the audited distributor, that every custom bridge
    /// holding funds of the chain outside the native token vault handles the shutdown (see below), or that the chain
    /// never was a settlement layer (it only checks that it is not one now, and a Gateway that the governance removed
    /// from the settlement layers may still hold the balances of the chains that settled on it), so these have to be
    /// reviewed off-chain before the governance proposal is executed.
    /// @dev No value can reach the chain after the shutdown, whatever the filterer: every deposit, including the base
    /// token `mintValue` of any L1->L2 transaction, goes through `handleChainBalanceIncreaseOnL1`, which rejects shut
    /// down chains. Service transactions skip the filterer, but they always have zero `mintValue` and `l2Value` and,
    /// with no validators, can never be processed.
    /// @dev From this point on, no deposits, withdrawals or failed deposit claims can be processed for the chain
    /// through the native token vault, and the funds it holds for the chain can only be sent to the shutdown
    /// distributor. Funds that a custom bridge holds for the chain outside the native token vault are not covered
    /// here: the bridge itself has to stop serving the chain once `isChainShutdown` is true and send those funds to
    /// the chain's distributor.
    /// @param _chainId The id of the chain to shut down.
    /// @param _distributor The claim distributor: a proxy whose admin is the governance, with the
    /// `ShutdownDistributorInstaller` implementation for this chain and this asset tracker, until the chain admin
    /// installs the real distributor. Its `CHAIN_ADMIN` is recorded as the chain admin, so the distributor must not be
    /// installed yet.
    function shutdownChain(uint256 _chainId, address _distributor) external onlyOwner {
        require(!isChainShutdown(_chainId), ChainIsShutdown());
        ShutdownDistributorInstaller installer = ShutdownDistributorInstaller(_distributor);
        address chainAdmin = installer.CHAIN_ADMIN();
        require(chainAdmin != address(0), ZeroAddress());
        // The installer only lets the chain admin install the distributor once it is recorded here for its chain.
        require(
            installer.CHAIN_ID() == _chainId && address(installer.L1_ASSET_TRACKER()) == address(this),
            InvalidShutdownDistributor(_chainId, _distributor)
        );
        // Shutdown is only supported for chains that settle on L1, so that all their balances are tracked here
        // under their own `chainId`.
        require(BRIDGE_HUB.settlementLayer(_chainId) == block.chainid, InvalidSettlementLayer());
        // Settlement layers hold balances of the chains settling on top of them, shutting them down is not supported.
        require(!BRIDGE_HUB.whitelistedSettlementLayers(_chainId), SettlementLayerCannotBeShutdown(_chainId));
        // `sendShutdownChainFunds` sends the chain's `chainBalance` in this contract, which has to represent its whole
        // balance: what its users hold on the chain plus their unfinalized withdrawals, unclaimed failed deposits and
        // unprocessed deposits. A chain that migrated to a settlement layer since v31, even if it is back on L1, may
        // have part of it recorded under the settlement layer instead, so it is rejected. Earlier migrations (e.g.
        // Era's to Gateway and back) are not counted by the migration number and do not matter: until v31, the
        // balances were always recorded under the chain itself.
        uint256 chainMigrationNumber = _getChainMigrationNumber(_chainId);
        require(chainMigrationNumber == 0, InvalidChainMigrationNumber(chainMigrationNumber, 0));

        IGetters zkChain = IGetters(BRIDGE_HUB.getZKChain(_chainId));
        // ZKsync OS chains are not supported: once such a chain permanently allows Priority Mode, anyone can activate
        // it and process batches without the ValidatorTimelock, so removing the validators would not make it inert.
        require(!zkChain.getZKsyncOS(), ZKsyncOSChainCannotBeShutdown(_chainId));
        address currentAdmin = zkChain.getAdmin();
        require(currentAdmin == owner(), ChainAdminNotOwner(_chainId, currentAdmin));
        require(zkChain.getTransactionFilterer() != address(0), TransactionFiltererNotSet(_chainId));

        IChainTypeManager chainTypeManager = IChainTypeManager(zkChain.getChainTypeManager());
        address validatorTimelock = chainTypeManager.validatorTimelock();
        require(!zkChain.isValidator(validatorTimelock), ChainValidatorNotRemoved(_chainId, validatorTimelock));
        address validatorTimelockPostV29 = chainTypeManager.validatorTimelockPostV29();
        require(
            !zkChain.isValidator(validatorTimelockPostV29),
            ChainValidatorNotRemoved(_chainId, validatorTimelockPostV29)
        );

        shutdownChainInfo[_chainId] = ShutdownChainInfo({chainAdmin: chainAdmin, distributor: _distributor});
        emit ChainShutdown(_chainId, zkChain.getTotalBatchesExecuted(), chainAdmin);
        emit ShutdownDistributorSet(_chainId, _distributor);
    }

    /// @notice Replaces the claim distributor of a shut down chain.
    /// @dev Only callable by the governance, as a rescue operation: the distributor is normally set by `shutdownChain`.
    /// Only affects the balances that are not yet sent.
    /// @param _chainId The id of the shut down chain.
    /// @param _distributor The address of the distributor.
    function setShutdownDistributor(uint256 _chainId, address _distributor) external onlyOwner {
        require(isChainShutdown(_chainId), ChainNotShutdown(_chainId));
        require(_distributor != address(0), ZeroAddress());
        shutdownChainInfo[_chainId].distributor = _distributor;
        emit ShutdownDistributorSet(_chainId, _distributor);
    }

    /// @notice Mints the amount of a token native to the shut down chain that its users can no longer get otherwise,
    /// for the distributor: what they held on the chain at shutdown plus their unfinalized withdrawals, unclaimed
    /// failed deposits and unprocessed deposits of it.
    /// @dev Only callable by the chain admin recorded at shutdown (`shutdownChainInfo`), which is responsible for it,
    /// once per asset.
    /// The amount comes on top of what has already been withdrawn to L1, which its owners already hold.
    /// @dev Only the assets that L1 knows are native to the chain can be minted: a token is registered on L1 with the
    /// first withdrawal of it that is finalized there. To include a token that was never withdrawn to L1, a withdrawal
    /// of it has to be finalized before the shutdown.
    /// @param _chainId The id of the shut down chain.
    /// @param _assetId The asset native to the chain.
    /// @param _amount The amount of the asset to mint.
    function mintShutdownChainNativeAsset(uint256 _chainId, bytes32 _assetId, uint256 _amount) external nonReentrant {
        // The chain admin is only recorded when the chain is shut down, so this also requires the shutdown.
        require(msg.sender == shutdownChainInfo[_chainId].chainAdmin, Unauthorized(msg.sender));
        require(
            NATIVE_TOKEN_VAULT.originChainId(_assetId) == _chainId,
            NotShutdownChainNativeAsset(_chainId, _assetId)
        );
        require(
            !isShutdownChainNativeAssetMinted[_chainId][_assetId],
            ShutdownChainNativeAssetAlreadyMinted(_chainId, _assetId)
        );
        isShutdownChainNativeAssetMinted[_chainId][_assetId] = true;
        _sendShutdownChainFunds(_chainId, _assetId, _amount);
    }

    /// @notice Sends the L1 balance of a shut down chain in `_assetId` to its distributor.
    /// @dev Permissionless: anyone can trigger it once the distributor is installed.
    /// @dev Tokens native to the chain have no funds locked on L1: the part of the supply that has been withdrawn
    /// is already held by users on L1, and the chain admin mints the rest via `mintShutdownChainNativeAsset`.
    /// @dev The distributor pays the exact amounts in its Merkle tree and is installed before the funds are sent, so
    /// for a token that takes a fee on transfer it receives less than `amount`: the claims of such a token have to be
    /// computed from the amount the distributor will receive, or left out of the tree.
    /// @param _chainId The id of the shut down chain.
    /// @param _assetId The asset to send.
    /// @return amount The amount sent to the distributor.
    function sendShutdownChainFunds(uint256 _chainId, bytes32 _assetId) external nonReentrant returns (uint256 amount) {
        require(NATIVE_TOKEN_VAULT.originChainId(_assetId) != _chainId, ShutdownChainNativeAsset(_chainId, _assetId));
        amount = chainBalance[_chainId][_assetId];
        _sendShutdownChainFunds(_chainId, _assetId, amount);
    }

    /// @dev Sends `_amount` of the shut down chain's `_assetId` to its distributor. Accounting-wise it behaves like
    /// a withdrawal of the amount to L1.
    function _sendShutdownChainFunds(uint256 _chainId, bytes32 _assetId, uint256 _amount) internal {
        require(isChainShutdown(_chainId), ChainNotShutdown(_chainId));
        // Never zero: once the chain is shut down, the distributor is always a non-zero address set by the governance.
        address distributor = shutdownChainInfo[_chainId].distributor;
        // The distributor proxy starts with the `ShutdownDistributorInstaller` implementation, until the chain admin
        // installs the distributor. Until then, `MERKLE_ROOT()` is zero, so the funds stay in the vault,
        // where the governance can still redirect them by replacing the distributor.
        require(
            IShutdownClaimDistributor(distributor).MERKLE_ROOT() != bytes32(0),
            ShutdownDistributorNotInitialized(_chainId)
        );
        _requireRegistered(_assetId);

        // Shutdown is only supported for chains that did not migrate to a settlement layer since v31, so no balance of
        // the asset is held by a settlement layer.
        require(assetMigrationNumber[_chainId][_assetId] == 0, AssetBalanceNotOnL1(_chainId, _assetId));
        require(_amount != 0, NoChainBalanceToSend(_chainId, _assetId));

        _migrateFunds({_fromChainId: _chainId, _toChainId: block.chainid, _assetId: _assetId, _amount: _amount});
        interopInfo[_chainId][_assetId].totalClaimedOnL1 += _amount;

        IL1NativeTokenVault(address(NATIVE_TOKEN_VAULT)).transferShutdownChainFunds(_assetId, distributor, _amount);

        emit ShutdownChainFundsSent(_chainId, _assetId, distributor, _amount);
    }

    /*//////////////////////////////////////////////////////////////
                    Gateway related token balance migration
    //////////////////////////////////////////////////////////////*/

    /// @notice Finalizes a token migration from L1 to Gateway.
    /// @param _finalizeWithdrawalParams Message inclusion proof parameters.
    function receiveL1ToGatewayMigrationOnL1(FinalizeL1DepositParams calldata _finalizeWithdrawalParams) external {
        _proveMessageInclusion(_finalizeWithdrawalParams);

        // slither-disable-next-line unused-return
        (, L1ToGatewayTokenBalanceMigrationData memory data) = DataEncoding.decodeL1ToGatewayTokenBalanceMigrationData(
            _finalizeWithdrawalParams.message
        );
        require(data.version == TOKEN_BALANCE_MIGRATION_DATA_VERSION, InvalidVersion());
        require(
            assetMigrationNumber[data.chainId][data.assetId] < data.chainMigrationNumber,
            InvalidAssetMigrationNumber()
        );

        // We check the assetId to make sure the chain is not lying about it.
        DataEncoding.assetIdCheck(data.tokenOriginChainId, data.assetId, data.originToken);
        _autoRegisterTokenFromMigration(data.tokenOriginChainId, data.assetId);

        uint256 currentSettlementLayer = BRIDGE_HUB.settlementLayer(data.chainId);
        require(currentSettlementLayer != block.chainid, NotMigratedChain());
        require(data.chainId == _finalizeWithdrawalParams.chainId, InvalidWithdrawalChainId());

        uint256 chainMigrationNumber = _getChainMigrationNumber(data.chainId);
        require(
            chainMigrationNumber == data.chainMigrationNumber,
            InvalidChainMigrationNumber(chainMigrationNumber, data.chainMigrationNumber)
        );

        // We check parity here to make sure that we migrated the token balance back to L1 from Gateway.
        require(
            (assetMigrationNumber[data.chainId][data.assetId]) % 2 == 0,
            InvalidMigrationNumber(chainMigrationNumber, assetMigrationNumber[data.chainId][data.assetId])
        );

        uint256 amountToKeep = _toKeepDuringL1ToGWMigration({
            _chainId: data.chainId,
            _assetId: data.assetId,
            _totalWithdrawalsToL1: data.totalWithdrawalsToL1,
            _totalSuccessfulDepositsFromL1: data.totalSuccessfulDepositsFromL1,
            _preV31TotalSupply: data.totalPreV31TotalSupply
        });
        uint256 fromChainBalance = chainBalance[data.chainId][data.assetId];
        require(fromChainBalance >= amountToKeep, InvalidMigrationAmount(fromChainBalance, amountToKeep));
        uint256 amountToMigrate = fromChainBalance - amountToKeep;

        _migrateFunds({
            _fromChainId: data.chainId,
            _toChainId: currentSettlementLayer,
            _assetId: data.assetId,
            _amount: amountToMigrate
        });

        assetMigrationNumber[data.chainId][data.assetId] = data.chainMigrationNumber;

        MigrationConfirmationData memory migrationConfirmationData = MigrationConfirmationData({
            chainId: data.chainId,
            assetId: data.assetId,
            tokenOriginChainId: data.tokenOriginChainId,
            originToken: data.originToken,
            amount: amountToMigrate,
            assetMigrationNumber: data.chainMigrationNumber,
            isL1ToGateway: true
        });

        _sendConfirmationToChains(currentSettlementLayer, migrationConfirmationData);
    }

    /// @notice Finalizes a token migration from Gateway to L1.
    /// @param _finalizeWithdrawalParams Message inclusion proof parameters.
    function receiveGatewayToL1MigrationOnL1(FinalizeL1DepositParams calldata _finalizeWithdrawalParams) external {
        _proveMessageInclusion(_finalizeWithdrawalParams);

        // slither-disable-next-line unused-return
        (, GatewayToL1TokenBalanceMigrationData memory data) = DataEncoding.decodeGatewayToL1TokenBalanceMigrationData(
            _finalizeWithdrawalParams.message
        );
        require(data.version == TOKEN_BALANCE_MIGRATION_DATA_VERSION, InvalidVersion());
        require(
            assetMigrationNumber[data.chainId][data.assetId] < data.chainMigrationNumber,
            InvalidAssetMigrationNumber()
        );

        DataEncoding.assetIdCheck(data.tokenOriginChainId, data.assetId, data.originToken);

        // Such messages are only allowed once the chain has settled on Gateway and returned back.
        uint256 chainMigrationNumber = _getChainMigrationNumber(data.chainId);
        require(
            chainMigrationNumber == MIGRATION_NUMBER_SETTLEMENT_LAYER_TO_L1,
            InvalidChainMigrationNumber(chainMigrationNumber, MIGRATION_NUMBER_SETTLEMENT_LAYER_TO_L1)
        );
        require(
            data.chainMigrationNumber == chainMigrationNumber,
            InvalidChainMigrationNumber(chainMigrationNumber, data.chainMigrationNumber)
        );

        // It is expected that before a chain gets any balance of a token on GW, it is registered on L1AssetTracker.
        // This requirement should never be violated in production, it is an invariant check.
        _requireRegistered(data.assetId);

        // We only allow whitelisted settlement layers' messages to be processed by this function, since
        // it updates various chain-related parameters such as assetMigrationNumber.
        // It does mean that if a past settlement layer does not have this status anymore, such messages
        // won't be processable. This limitation will be fixed in the future releases.
        require(BRIDGE_HUB.whitelistedSettlementLayers(_finalizeWithdrawalParams.chainId), InvalidWithdrawalChainId());

        // From all the requirements at the start of the file it follows that `assetMigrationNumber[data.chainId][data.assetId] < chainMigrationNumber = MIGRATION_NUMBER_SETTLEMENT_LAYER_TO_L1`,
        // i.e. assetMigrationNumber[data.chainId][data.assetId] must be equal to either 0 or 1.
        // We also double check the same invariant for `data.assetMigrationNumber`, which should be also either 0 or 1.
        // This check does not serve a specific purpose, since `data.assetMigrationNumber` is not used anywhere later, it is an invariant check.
        require(data.assetMigrationNumber == 0 || data.assetMigrationNumber == 1, InvalidAssetMigrationNumber());

        _migrateFunds({
            _fromChainId: _finalizeWithdrawalParams.chainId,
            _toChainId: data.chainId,
            _assetId: data.assetId,
            _amount: data.amount
        });

        assetMigrationNumber[data.chainId][data.assetId] = chainMigrationNumber;

        MigrationConfirmationData memory migrationConfirmationData = MigrationConfirmationData({
            chainId: data.chainId,
            assetId: data.assetId,
            tokenOriginChainId: data.tokenOriginChainId,
            originToken: data.originToken,
            amount: data.amount,
            assetMigrationNumber: chainMigrationNumber,
            isL1ToGateway: false
        });

        _sendConfirmationToChains(_finalizeWithdrawalParams.chainId, migrationConfirmationData);
    }

    /// @notice used to pause deposits on Gateway from L1 for migration back to L1.
    function requestPauseDepositsForChainOnGateway(uint256 _chainId) external onlyChain(_chainId) {
        uint256 settlementLayer = BRIDGE_HUB.settlementLayer(_chainId);
        require(settlementLayer != block.chainid, InvalidSettlementLayer());
        /// It sends it to the L2 ChainAssetHandler to keep the GWAssetTracker small.
        _sendToChain(
            settlementLayer,
            L2_CHAIN_ASSET_HANDLER_ADDR,
            abi.encodeCall(IL2ChainAssetHandler.requestPauseDepositsForChainOnGateway, (_chainId))
        );
        emit IL1AssetTracker.PauseDepositsForChainRequested(_chainId, settlementLayer);
    }

    function _sendConfirmationToChains(
        uint256 _settlementLayerChainId,
        MigrationConfirmationData memory _migrationConfirmationData
    ) internal {
        // We send the confirmMigrationOnGateway first, so that withdrawals are definitely paused until the migration is confirmed on GW.
        // Note: confirmMigrationOnL2 is a L1->GW->L2 tx if the chain is settling on Gateway.
        _sendToChain(
            _settlementLayerChainId,
            GW_ASSET_TRACKER_ADDR,
            abi.encodeCall(IGWAssetTracker.confirmMigrationOnGateway, (_migrationConfirmationData))
        );
        _sendToChain(
            _migrationConfirmationData.chainId,
            L2_ASSET_TRACKER_ADDR,
            abi.encodeCall(IL2AssetTracker.confirmMigrationOnL2, (_migrationConfirmationData))
        );
    }

    /// @notice Migrates token balance from one chain to another by updating chainBalance mappings.
    /// @dev This is an internal accounting function that moves balance between chains without actual token transfers.
    /// @param _fromChainId The chain ID from which to decrease the balance.
    /// @param _toChainId The chain ID to which to increase the balance.
    /// @param _assetId The asset ID of the token being migrated.
    /// @param _amount The amount of tokens to migrate.
    function _migrateFunds(uint256 _fromChainId, uint256 _toChainId, bytes32 _assetId, uint256 _amount) internal {
        _decreaseChainBalance(_fromChainId, _assetId, _amount);
        chainBalance[_toChainId][_assetId] += _amount;
    }

    /// @notice Computes how much balance must remain on L1 when moving accounting to Gateway.
    /// @dev Conceptually it should cover the finalization of all outstanding withdrawals or claimed failed deposits
    /// *that would reduce the chainBalance of the chain*. One could say it is `totalWithdrawalsToL1 + totalFailedDepositsFromL1 - totalClaimed`.
    /// Note, both `totalWithdrawalsToL1` and `totalFailedDepositsFromL1` must only refer to messages that happened when the chain
    /// settled on L1, while `totalClaimed` should only include claims for such withdrawals/failed deposits.
    /// For non-base tokens, failed L1 -> L2 deposits may later be claimed back on L1 and so naturally fit this model.
    /// Base token is different: failed deposits are refunded on L2 to the refundRecipient instead of being claimed on L1.
    /// We still use the same aggregate formula below, but the term `(totalDepositedFromL1 - totalSuccessfulDepositsFromL1)`
    /// should be read as "deposits that did not end up in the chain's finalized L2 supply while settling on L1", not as a
    /// statement that every such failed deposit will later be claimed on L1.
    /// We calculate `totalFailedDepositsFromL1` as the difference between the total deposits for when the chain settled on L1 and the total successful
    /// deposits from the same period. All in all, we get the following formula:
    /// `amountToKeep = totalWithdrawalsToL1 + (totalDepositedFromL1 - totalSuccessfulDepositsFromL1) - totalClaimedOnL1`.
    /// For some of the older tokens, we did not track either of the values above, so when the token is registered inside this contract, we remember
    /// its pre-v31 chain balance, which is equal to `totalDepositedFromL1BeforeV31 - totalClaimedOnL1BeforeV31`.
    /// For similar reasons the chain should return its pre-v31 totalSupply on L2, which is equal to `totalSuccessfulDepositsFromL1 - totalWithdrawalsToL1`.
    /// All-in-all, we get the following formula:
    /// `amountToKeep = preV31ChainBalance + totalWithdrawalsToL1 + (totalDepositedFromL1 - totalSuccessfulDepositsFromL1) - totalClaimedOnL1 - _preV31TotalSupply`
    /// @param _chainId Chain id being migrated.
    /// @param _assetId Asset id being migrated.
    /// @param _totalWithdrawalsToL1 Total withdrawals tracked on L2 since v31 accounting started.
    /// @param _totalSuccessfulDepositsFromL1 Total successful deposits tracked on L2 since v31 accounting started.
    /// @param _preV31TotalSupply Token total supply snapshot captured on L2 before first post-v31 bridge action.
    /// @return amountToKeep The amount that must stay on L1.
    function _toKeepDuringL1ToGWMigration(
        uint256 _chainId,
        bytes32 _assetId,
        uint256 _totalWithdrawalsToL1,
        uint256 _totalSuccessfulDepositsFromL1,
        uint256 _preV31TotalSupply
    ) internal view returns (uint256 amountToKeep) {
        InteropL1Info memory info = interopInfo[_chainId][_assetId];

        // Additional explanation for the math:
        // Let's define:
        // w1,...,wn -- all withdrawals
        // d1,...,dm -- all deposits
        // s1,...,st -- all successful deposits
        // c1,...,cv -- all claims on L1.
        // ​
        // In essence we want to keep on L1 the following:
        // (w1 + ... + wn) + (d1 + ... + dm) - (s1 + ... + st) - (c1 + ... + cv)
        // ​
        // preV31ChainBalance = d1 + ... + d_m* - c1 + ... + cv* for some m* and v*, i.e. for some segment right before the rest of the deposits and claims started being tracked separately.
        // So by making preV31ChainBalance + totalDepositedFromL1 - totalClaimedOnL1 we calculate the
        // (d1 + ... + dm) - (c1 + ... + cv) part
        // Similarly, _preV31TotalSupply = (s1 + ... + st*) - (w1 + ... + wn*) and by adding the values after the upgrade we get (s1 + ... + st) - (w1 + ... + wn)

        // The numbers in question are large especially for native tokens as their
        // preV31ChainBalance and _preV31TotalSupply are very close to 2^256-1, so
        // we need to work around overflows.
        // It is expected however, that the resulting value is within the valid range for 2^256-1.
        uint256 wraps = 0;
        unchecked {
            amountToKeep = info.preV31ChainBalance + _totalWithdrawalsToL1;
            // Overflow => went above 2^256-1.
            if (amountToKeep < info.preV31ChainBalance) {
                ++wraps;
            }

            amountToKeep += info.totalDepositedFromL1;

            // Overflow => went above 2^256-1.
            if (amountToKeep < info.totalDepositedFromL1) {
                ++wraps;
            }

            amountToKeep -= _totalSuccessfulDepositsFromL1;
            // Underflow => went below 0.
            if (amountToKeep > type(uint256).max - _totalSuccessfulDepositsFromL1) {
                --wraps;
            }

            amountToKeep -= info.totalClaimedOnL1;
            // Underflow => went below 0.
            if (amountToKeep > type(uint256).max - info.totalClaimedOnL1) {
                --wraps;
            }

            amountToKeep -= _preV31TotalSupply;
            // Underflow => went below 0.
            if (amountToKeep > type(uint256).max - _preV31TotalSupply) {
                --wraps;
            }
        }

        require(wraps == 0, AmountToKeepOnL1NotUint256());
    }

    /// @notice Sends a transaction to a specific chain through its mailbox.
    /// @dev This is a helper function that resolves the chain address and sends an L2 service transaction.
    /// @param _chainId The target chain ID to send the transaction to.
    /// @param _to The address of the contract to call on the target chain.
    /// @param _data The encoded function call data to send.
    function _sendToChain(uint256 _chainId, address _to, bytes memory _data) internal {
        address zkChain = BRIDGE_HUB.getZKChain(_chainId);
        // slither-disable-next-line unused-return
        IMailbox(zkChain).requestL2ServiceTransaction(_to, _data);
    }

    /// @notice Verifies that a message was properly included in the L2->L1 message system.
    /// @param _finalizeWithdrawalParams The parameters containing the message and its inclusion proof.
    function _proveMessageInclusion(FinalizeL1DepositParams calldata _finalizeWithdrawalParams) internal view {
        require(
            _finalizeWithdrawalParams.l2Sender == L2_ASSET_TRACKER_ADDR ||
                _finalizeWithdrawalParams.l2Sender == GW_ASSET_TRACKER_ADDR,
            InvalidSender()
        );
        bool success = MESSAGE_ROOT.proveL1DepositParamsInclusion(_finalizeWithdrawalParams);
        if (!success) {
            revert InvalidProof();
        }
    }

    function _getChainMigrationNumber(uint256 _chainId) internal view override returns (uint256) {
        return chainAssetHandler.migrationNumber(_chainId);
    }
}

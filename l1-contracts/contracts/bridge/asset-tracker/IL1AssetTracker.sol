// SPDX-License-Identifier: MIT
// We use a floating point pragma here so it can be used within other projects that interact with the ZKsync ecosystem without using our exact pragma version.
pragma solidity ^0.8.21;

import {FinalizeL1DepositParams} from "../../common/Messaging.sol";
import {IBridgehubBase} from "../../core/bridgehub/IBridgehubBase.sol";

interface IL1AssetTracker {
    /// @notice Per-(chainId, assetId) migration accounting stored on L1.
    /// @param preV31ChainBalance Chain balance right before the v31 upgrade.
    /// - For non-native tokens it is exactly equal to chainBalance before the *ecosystem* upgraded to v31 (0 for new tokens).
    /// - For tokens native to the chain, we imagine that it received 2^256-1 token deposit at the inception point and so
    /// all the balances that are not present on the chain are from claimed withdrawals, i.e. for a token that was bridged
    /// before v31 it is equal to `2^256-1 - <sum of other chainBalances, including l1>`. For new tokens it is exactly `2^256-1`.
    /// @param totalDepositedFromL1 Total amount deposited from L1 to the chain since v31 accounting started. Note, that it is not
    /// just about any L1->L2 deposit, but only those that debited the chainBalance on L1 directly and it is assumed that every such
    /// deposit will be processed while the chain is still settling on L1. It is the responsibility of the chain admin to ensure that.
    /// @param totalClaimedOnL1 Total amount claimed on L1 (withdrawals and failed deposits) since v31 accounting started. Note, that it is not just
    /// about any claim, but claims that affect `chainBalance` of the chain (i.e. the respective failed deposits or withdrawals were submitted
    /// while the chain was settling on L1).
    /// @dev It is the responsibility of the *chain* to ensure that all deposits are processed before the migration to Gateway is complete
    /// and vice versa, i.e. all deposits are either fully processed on L1 or fully processed while it settles on ZK Gateway. In case the chain violates
    /// this rule, invalid migration amount can be migrated, but it must only affect the chain and its users.
    struct InteropL1Info {
        uint256 preV31ChainBalance;
        uint256 totalDepositedFromL1;
        uint256 totalClaimedOnL1;
    }

    /// @notice The shutdown state of a chain.
    /// @param chainAdmin The admin of the chain at the moment the governance approved its shutdown. The governance
    /// becomes the chain's admin at shutdown, so this address is recorded separately. It is responsible for installing
    /// the distributor and for minting the tokens native to the chain.
    /// @param distributor The claim distributor to which the L1 funds of the chain are sent. It is expected to be the
    /// Merkle distributor used for the ZKsync Lite sunset (`ZkSyncLiteSunsetClaimDistributorL1`), whose root commits to
    /// the final balances of the users of the chain.
    struct ShutdownChainInfo {
        address chainAdmin;
        address distributor;
    }

    event PauseDepositsForChainRequested(uint256 indexed chainId, uint256 indexed settlementLayer);

    /// @notice Emitted when the governance irreversibly shuts down a chain.
    /// @param batchNumber The number of executed batches of the chain at shutdown. The distributor's Merkle snapshot
    /// takes the L2 balances after this batch, the final state of the chain, and the L1 claims (unfinalized
    /// withdrawals, unclaimed failed deposits and unprocessed priority operations) as of the block of this event. L1
    /// keeps paying those claims until this block, so a snapshot taken earlier pays some of them twice.
    /// @param chainAdmin The admin of the chain before the governance took over.
    event ChainShutdown(uint256 indexed chainId, uint256 batchNumber, address chainAdmin);

    /// @notice Emitted when the governance sets the distributor for a shut down chain.
    event ShutdownDistributorSet(uint256 indexed chainId, address indexed distributor);

    /// @notice Emitted when the L1 funds of a shut down chain are sent to its distributor, or tokens native to the chain
    /// are minted for it.
    event ShutdownChainFundsSent(
        uint256 indexed chainId,
        bytes32 indexed assetId,
        address indexed distributor,
        uint256 amount
    );

    function BRIDGE_HUB() external view returns (IBridgehubBase);

    function handleChainBalanceIncreaseOnL1(
        uint256 _chainId,
        bytes32 _assetId,
        uint256 _amount,
        uint256 _tokenOriginChainId
    ) external;

    function handleChainBalanceDecreaseOnL1(uint256 _chainId, bytes32 _assetId, uint256 _amount) external;

    function receiveL1ToGatewayMigrationOnL1(FinalizeL1DepositParams calldata _finalizeWithdrawalParams) external;

    function receiveGatewayToL1MigrationOnL1(FinalizeL1DepositParams calldata _finalizeWithdrawalParams) external;

    function registerLegacyToken(bytes32 _assetId) external;

    function consumeBalanceChange(
        uint256 _callerChainId,
        uint256 _chainId
    ) external returns (bytes32 assetId, uint256 amount);

    function setAddresses() external;

    function requestPauseDepositsForChainOnGateway(uint256 _chainId) external;

    function isChainShutdown(uint256 _chainId) external view returns (bool);

    function shutdownChainInfo(uint256 _chainId) external view returns (address chainAdmin, address distributor);

    function shutdownChain(uint256 _chainId, address _distributor) external;

    function setShutdownDistributor(uint256 _chainId, address _distributor) external;

    function isShutdownChainNativeAssetMinted(uint256 _chainId, bytes32 _assetId) external view returns (bool);

    function mintShutdownChainNativeAsset(uint256 _chainId, bytes32 _assetId, uint256 _amount) external;

    function sendShutdownChainFunds(uint256 _chainId, bytes32 _assetId) external returns (uint256 amount);
}

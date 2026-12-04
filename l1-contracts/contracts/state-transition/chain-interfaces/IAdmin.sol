// SPDX-License-Identifier: MIT
// We use a floating point pragma here so it can be used within other projects that interact with the ZKsync ecosystem without using our exact pragma version.
pragma solidity ^0.8.21;

import {IZKChainBase} from "../chain-interfaces/IZKChainBase.sol";
import {IChainUpgrader} from "../chain-interfaces/IChainUpgrader.sol";

import {Diamond} from "../libraries/Diamond.sol";
import {FeeParams, PubdataPricingMode} from "../chain-deps/ZKChainStorage.sol";
import {ProofSystem, L2DACommitmentScheme, PubdataContent} from "../../common/Config.sol";

/// @title The interface of the Admin Contract that controls access rights for contract management.
/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
interface IAdmin is IZKChainBase, IChainUpgrader {
    /// @notice Starts the transfer of admin rights. Only the current admin can propose a new pending one.
    /// @notice New admin can accept admin rights by calling `acceptAdmin` function.
    /// @param _newPendingAdmin Address of the new admin
    function setPendingAdmin(address _newPendingAdmin) external;

    /// @notice Accepts transfer of admin rights. Only pending admin can accept the role.
    function acceptAdmin() external;

    /// @notice Change validator status (active or not active)
    /// @param _validator Validator address
    /// @param _active Active flag
    function setValidator(address _validator, bool _active) external;

    /// @notice Change the max L2 gas limit for L1 -> L2 transactions
    /// @param _newPriorityTxMaxGasLimit The maximum number of L2 gas that a user can request for L1 -> L2 transactions,
    /// at most `PRIORITY_TX_MAX_GAS_LIMIT`.
    function setPriorityTxMaxGasLimit(uint256 _newPriorityTxMaxGasLimit) external;

    /// @notice Change the ZKsync OS single-transaction gas limit (EIP-7825).
    /// @dev Callable on the active settlement layer instance after all committed batches are verified.
    /// See {protocol-docs/chain-config.md} for the configuration-update policy.
    /// @dev Only the chain admin, or the ServerNotifier applying the update the admin scheduled; see
    /// {protocol-docs/chain-config.md#scheduled-configuration-updates}.
    /// @param _newMaxTxGasLimit The new single-transaction gas limit; must not be below
    /// `ZKSYNC_OS_DEFAULT_MAX_TX_GAS_LIMIT`
    function setZKsyncOSMaxTxGasLimit(uint64 _newMaxTxGasLimit) external;

    /// @notice Enables or disables operator filtering of ZKsync OS priority transactions. Enabling it needs the
    /// chain's `ZKsyncOSL1TxFiltering` feature: see {protocol-docs/chain-features.md#features}.
    /// @dev Only the chain admin, or the ServerNotifier applying the update the admin scheduled; see
    /// {protocol-docs/chain-config.md#scheduled-configuration-updates}.
    /// @param _enabled Whether L1 transaction filtering is enabled.
    function setZKsyncOSL1TxFiltering(bool _enabled) external;

    /// @notice Enables or disables the larger ZKsync OS contract size limits.
    /// @dev Only the chain admin, or the ServerNotifier applying the update the admin scheduled; see
    /// {protocol-docs/chain-config.md#scheduled-configuration-updates}.
    /// @param _enabled Whether to enable large contracts.
    function setZKsyncOSLargeContractsEnabled(bool _enabled) external;

    /// @notice Change the fee params for L1->L2 transactions
    /// @param _newFeeParams The new fee params
    function changeFeeParams(FeeParams calldata _newFeeParams) external;

    /// @notice Change the token multiplier for L1->L2 transactions
    function setTokenMultiplier(uint128 _nominator, uint128 _denominator) external;

    /// @notice Change the pubdata pricing mode before the first batch is processed
    /// @param _pricingMode The new pubdata pricing mode
    function setPubdataPricingMode(PubdataPricingMode _pricingMode) external;

    /// @notice Set the transaction filterer. A non-zero one needs the chain's `TransactionFiltering` feature: see
    /// {protocol-docs/chain-features.md#features}.
    function setTransactionFilterer(address _transactionFilterer) external;

    /// @notice Sets the transaction filterer used in Priority Mode.
    /// By default, there is no transaction filtering in Priority Mode. This is the recommended setup.
    /// However, for some chains (e.g., Prividium or Gateway), a custom filterer may be required
    /// for correct system operation. This function allows ZK Governance to set it.
    function setPriorityModeTransactionFilterer(address _priorityModeTransactionFilterer) external;

    /// @notice Allow Priority Mode to be activated on the chain (does not activate it).
    function permanentlyAllowPriorityMode() external;

    /// @notice Deactivate Priority Mode and return the chain to normal mode.
    function deactivatePriorityMode() external;

    /// @notice Activates the Priority Mode if the whitelisted operator fails
    /// to process priority transactions within the allotted time.
    /// @dev Priority Mode is an escape hatch mechanism in which anyone can settle batches (only with L1 -> L2 transactions).
    /// @dev Priority Mode can be activated if:
    ///      1. The Chain Admin has explicitly enabled the Priority Mode feature.
    ///      2. A priority transaction has been outstanding for at least `PRIORITY_EXPIRATION` since it was requested.
    function activatePriorityMode() external;

    /// @inheritdoc IChainUpgrader
    function upgradeChainFromVersion(address _chainAddress, uint256 _protocolVersion) external override;

    /// @notice Executes a proposed governor upgrade
    /// @dev Only the ChainTypeManager contract can execute the upgrade
    /// @param _diamondCut The diamond cut parameters to be executed
    function executeUpgrade(Diamond.DiamondCutData calldata _diamondCut) external;

    /// @notice Instantly pause the functionality of all freezable facets & their selectors
    /// @dev Only the governance mechanism may freeze Diamond Proxy
    function freezeDiamond() external;

    /// @notice Unpause the functionality of all freezable facets & their selectors
    /// @dev Only the CTM can unfreeze Diamond Proxy
    function unfreezeDiamond() external;

    /// @notice Runs the genesis upgrade of a freshly created chain.
    /// @dev Takes no arguments: the genesis engine comes from the CTM's pinned release and
    /// everything the engine needs from this chain's own storage and the Bridgehub.
    function genesisUpgrade() external;

    /// @notice Returns address of the RollupDAManager of the ZK Chain.
    function getRollupDAManager() external view returns (address);

    /// @notice Set the L1 DA validator address as well as the L2 DA commitment scheme. A pair the `RollupDAManager`
    /// does not allow needs the chain's `Validium` feature: see {protocol-docs/chain-features.md#features}.
    /// @dev While in principle it is possible that updating only one of the values is needed,
    /// usually these should work in pair and L1 validator typically expects a specific input from the L2 Validator.
    /// That's why we change those together to prevent admins of chains from shooting themselves in the foot.
    /// @dev Only the chain admin, or the ServerNotifier applying the update the admin scheduled; see
    /// {protocol-docs/chain-config.md#scheduled-configuration-updates}.
    /// @param _l1DAValidator The address of the L1 DA validator
    /// @param _l2DACommitmentScheme The scheme of the L2 DA commitment
    function setDAValidatorPair(address _l1DAValidator, L2DACommitmentScheme _l2DACommitmentScheme) external;

    /// @notice Sets the pubdata content. Orthogonal to the DA commitment scheme: it selects whether
    /// the whole pubdata (`FULL_PUBDATA`) or only the mandatory L2->L1 log region (`LOGS_ONLY`) is
    /// committed. Committed into the batch public input via the chain config hash, so it is enforced by
    /// the batch proof. Anything but `FULL_PUBDATA` needs the chain's `Validium` feature: see
    /// {protocol-docs/chain-features.md#features}.
    /// @dev Only the chain admin, or the ServerNotifier applying the update the admin scheduled; see
    /// {protocol-docs/chain-config.md#scheduled-configuration-updates}.
    /// @param _pubdataContent The new pubdata content.
    function setPubdataContent(PubdataContent _pubdataContent) external;

    /// @notice Enables or disables one proof system for a ZKsync OS chain.
    /// @dev Callable by the chain admin, except that two cases are reserved for the Bridgehub owner: disabling on a
    /// chain that permanently requires its second proof system, and any change while Priority Mode is active.
    /// See {protocol-docs/interop-gating.md#second-proof-system-requirement}.
    /// @param _proofSystem Proof system to configure; only ProofSystem.Zisk is supported on ZKsync OS.
    /// @param _enabled Whether the selected proof system is enabled.
    function setProofSystemStatus(ProofSystem _proofSystem, bool _enabled) external;

    /// @notice Makes the chain as permanent rollup.
    /// @dev This is a security feature needed for chains that should be
    /// trusted to keep their data available even if the chain admin becomes malicious
    /// and tries to set the DA validator pair to something which does not publish DA to Ethereum.
    /// @dev DANGEROUS: once activated, there is no way back!
    function makePermanentRollup() external;

    /// @notice Permanently requires the chain's second proof system, a precondition for enabling interop.
    /// See {protocol-docs/interop-gating.md#second-proof-system-requirement}.
    /// @dev DANGEROUS: once activated, there is no way back!
    function permanentlyRequireSecondProofSystem() external;

    /// @notice Validator's status changed
    event ValidatorStatusUpdate(address indexed validatorAddress, bool isActive);

    /// @notice pendingAdmin is changed
    /// @dev Also emitted when new admin is accepted and in this case, `newPendingAdmin` would be zero address
    event NewPendingAdmin(address indexed oldPendingAdmin, address indexed newPendingAdmin);

    /// @notice Admin changed
    event NewAdmin(address indexed oldAdmin, address indexed newAdmin);

    /// @notice Priority transaction max L2 gas limit changed
    event NewPriorityTxMaxGasLimit(uint256 oldPriorityTxMaxGasLimit, uint256 newPriorityTxMaxGasLimit);

    /// @notice ZKsync OS single-transaction gas limit (EIP-7825) changed
    event NewZKsyncOSMaxTxGasLimit(uint64 oldMaxTxGasLimit, uint64 newMaxTxGasLimit);

    /// @notice ZKsync OS L1 transaction filtering changed.
    event NewZKsyncOSL1TxFiltering(bool oldEnabled, bool newEnabled);

    /// @notice ZKsync OS large-contract support changed.
    event NewZKsyncOSLargeContracts(bool oldEnabled, bool newEnabled);

    /// @notice Fee params for L1->L2 transactions changed
    event NewFeeParams(FeeParams oldFeeParams, FeeParams newFeeParams);

    /// @notice Validium mode status changed
    event PubdataPricingModeUpdate(PubdataPricingMode validiumMode);

    /// @notice The transaction filterer has been updated
    event NewTransactionFilterer(address oldTransactionFilterer, address newTransactionFilterer);

    /// @notice The address of the transaction filterer contract used when Priority Mode is activated
    event NewPriorityModeTransactionFilterer(address oldTransactionFilterer, address newTransactionFilterer);

    /// @notice BaseToken multiplier for L1->L2 transactions changed
    event NewBaseTokenMultiplier(
        uint128 oldNominator,
        uint128 oldDenominator,
        uint128 newNominator,
        uint128 newDenominator
    );

    /// @notice Emitted when an upgrade is executed.
    event ExecuteUpgrade(Diamond.DiamondCutData diamondCut);

    /// @notice Emitted when the contract is frozen.
    event Freeze();

    /// @notice Emitted when the contract is unfrozen.
    event Unfreeze();

    /// @notice New L2 DA commitment scheme set
    event NewL2DACommitmentScheme(
        L2DACommitmentScheme indexed oldL2DACommitmentScheme,
        L2DACommitmentScheme indexed newL2DACommitmentScheme
    );

    /// @notice New pubdata content set
    event NewPubdataContent(PubdataContent indexed oldPubdataContent, PubdataContent indexed newPubdataContent);

    /// @notice The set of proof systems the chain does not require changed
    event NewDisabledProofSystems(uint8 indexed oldDisabledProofSystems, uint8 indexed newDisabledProofSystems);

    event NewL1DAValidator(address indexed oldL1DAValidator, address indexed newL1DAValidator);

    event BridgeMint(address indexed _account, uint256 _amount);

    event PriorityModeAllowed();

    event PriorityModeDeactivated();

    /// @notice Emitted when Priority Mode is activated for the chain.
    event PriorityModeActivated();

    /// @notice The chain permanently required its second proof system.
    event SecondProofSystemRequired();
}

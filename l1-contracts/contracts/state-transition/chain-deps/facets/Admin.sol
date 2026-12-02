// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {IAdmin} from "../../chain-interfaces/IAdmin.sol";
import {ISelfDescribingFacet} from "../../chain-interfaces/ISelfDescribingFacet.sol";
import {Diamond} from "../../libraries/Diamond.sol";
import {
    ProofSystem,
    L2DACommitmentScheme,
    PubdataContent,
    PRIORITY_TX_MAX_GAS_LIMIT,
    MAX_PRICE_CHANGE_DENOMINATOR,
    MAX_PRICE_CHANGE_NUMERATOR,
    PRICE_REFERENCE_L1_GAS,
    PRICE_UPDATE_INTERVAL,
    PRIORITY_EXPIRATION,
    REQUIRED_L2_GAS_PRICE_PER_PUBDATA,
    ZKSYNC_OS_DEFAULT_MAX_TX_GAS_LIMIT,
    ZKSYNC_OS_MAX_BLOCK_GAS_LIMIT,
    ZKSYNC_OS_MULTI_PROOF_VERIFICATION_TYPE
} from "../../../common/Config.sol";
import {FeeParams, PubdataPricingMode} from "../ZKChainStorage.sol";
import {ZKChainBase} from "./ZKChainBase.sol";
import {IChainTypeManager} from "../../IChainTypeManager.sol";
import {IL1GenesisUpgrade} from "../../../upgrades/IL1GenesisUpgrade.sol";
import {
    L1DAValidatorAddressIsZero,
    NotL1,
    PriorityModeAlreadyAllowed,
    SecondProofSystemAlreadyRequired,
    ExecutedIsNotConsistentWithVerified,
    VerifiedIsNotConsistentWithCommitted
} from "../../L1StateTransitionErrors.sol";
import {
    AlreadyPermanentRollup,
    PubdataContentLockedForPermanentRollup,
    DenominatorIsZero,
    DiamondAlreadyFrozen,
    DiamondNotFrozen,
    FeeParamsChangeTooLarge,
    InvalidDAForPermanentRollup,
    InvalidProofSystem,
    InvalidL2DACommitmentScheme,
    InvalidPubdataPricingMode,
    NonFullPubdataContentForPermanentRollup,
    NotMultiProofMode,
    PriorityModeActivationTooEarly,
    PriorityModeIsNotAllowed,
    PriorityModeRequiresPermanentRollup,
    PriorityOpsRequestTimestampMissing,
    PriorityTxPubdataExceedsMaxPubDataPerBatch,
    ProtocolIdMismatch,
    ProtocolIdNotGreater,
    TokenMultiplierChangeTooFrequent,
    TooMuchGas,
    Unauthorized,
    UpgradeTimestampNotReached,
    NotCompatibleWithPriorityMode,
    ZKsyncOSChainConfigUpdateWithUnverifiedBatches,
    ZKsyncOSMaxTxGasLimitTooHigh,
    ZKsyncOSMaxTxGasLimitTooLow
} from "../../../common/L1ContractErrors.sol";
import {RollupDAManager} from "../../data-availability/RollupDAManager.sol";
import {PriorityTree} from "../../libraries/PriorityTree.sol";
import {IServerNotifier} from "../../../governance/IServerNotifier.sol";
import {IOwnable} from "../../../common/interfaces/IOwnable.sol";
import {IZKsyncOSVerifier} from "../../chain-interfaces/IZKsyncOSVerifier.sol";
import {IL1Bridgehub} from "../../../core/bridgehub/IL1Bridgehub.sol";
import {IChainFeatureGate} from "../../../core/chain-features/IChainFeatureGate.sol";
import {TRANSACTION_FILTERING_FEATURE, VALIDIUM_FEATURE} from "../../../core/chain-features/ChainFeatures.sol";
import {ChainFeatureNotEnabled} from "../../../core/chain-features/ChainFeatureErrors.sol";

// While formally the following import is not used, it is needed to inherit documentation from it
import {IZKChainBase} from "../../chain-interfaces/IZKChainBase.sol";

/// @title Admin Contract controls access rights for contract management.
/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
contract AdminFacet is ZKChainBase, IAdmin, ISelfDescribingFacet {
    using PriorityTree for PriorityTree.Tree;

    /// @inheritdoc IZKChainBase
    // solhint-disable-next-line const-name-snakecase
    string public constant override getName = "AdminFacet";

    /// @notice The chain id of L1. This contract can be deployed on multiple layers, but this value is still equal to the
    /// L1 that is at the most base layer.
    uint256 internal immutable L1_CHAIN_ID;

    /// @notice The address that is responsible for determining whether a certain DA pair is allowed for rollups.
    RollupDAManager public immutable ROLLUP_DA_MANAGER;

    constructor(uint256 _l1ChainId, RollupDAManager _rollupDAManager) {
        L1_CHAIN_ID = _l1ChainId;
        ROLLUP_DA_MANAGER = _rollupDAManager;
    }

    modifier onlyL1() {
        _onlyL1();
        _;
    }

    function _onlyL1() internal view {
        if (block.chainid != L1_CHAIN_ID) {
            revert NotL1(block.chainid);
        }
    }

    /// @dev Validates batch count consistency: executed <= verified <= committed
    function _validateBatchConsistency(uint256 _executed, uint256 _verified, uint256 _committed) internal pure {
        if (_executed > _verified) {
            revert ExecutedIsNotConsistentWithVerified(_executed, _verified);
        }
        if (_verified > _committed) {
            revert VerifiedIsNotConsistentWithCommitted(_verified, _committed);
        }
    }

    /// @dev Performs diamond cut and emits ExecuteUpgrade event
    function _executeDiamondCut(Diamond.DiamondCutData memory _diamondCut) internal {
        Diamond.diamondCut(_diamondCut);
        // Repeats the check of `BaseZkSyncUpgrade._setVerifier`, for an upgrade that sets the verifier without it.
        // See {protocol-docs/interop-gating.md#second-proof-system-requirement}.
        if (s.secondProofSystemRequired) {
            uint256 proofMode = IZKsyncOSVerifier(address(s.verifier)).getProofMode(0);
            if (proofMode != ZKSYNC_OS_MULTI_PROOF_VERIFICATION_TYPE) {
                revert NotMultiProofMode(proofMode);
            }
        }
        emit ExecuteUpgrade(_diamondCut);
    }

    /// @inheritdoc IAdmin
    function setPendingAdmin(address _newPendingAdmin) external onlyAdmin {
        // Save previous value into the stack to put it into the event later
        address oldPendingAdmin = s.pendingAdmin;
        // Change pending admin
        s.pendingAdmin = _newPendingAdmin;
        emit NewPendingAdmin(oldPendingAdmin, _newPendingAdmin);
    }

    /// @inheritdoc IAdmin
    function acceptAdmin() external {
        address pendingAdmin = s.pendingAdmin;
        // Only proposed by current admin address can claim the admin rights
        if (msg.sender != pendingAdmin) {
            revert Unauthorized(msg.sender);
        }

        address previousAdmin = s.admin;
        s.admin = pendingAdmin;
        delete s.pendingAdmin;

        emit NewPendingAdmin(pendingAdmin, address(0));
        emit NewAdmin(previousAdmin, pendingAdmin);
    }

    /// @inheritdoc IAdmin
    function setValidator(address _validator, bool _active) external onlyChainTypeManager {
        s.validators[_validator] = _active;
        emit ValidatorStatusUpdate(_validator, _active);
    }

    /// @inheritdoc IAdmin
    function setPriorityTxMaxGasLimit(uint256 _newPriorityTxMaxGasLimit) external onlyChainTypeManager onlyL1 {
        if (_newPriorityTxMaxGasLimit > PRIORITY_TX_MAX_GAS_LIMIT) {
            revert TooMuchGas();
        }

        uint256 oldPriorityTxMaxGasLimit = s.priorityTxMaxGasLimit;
        s.priorityTxMaxGasLimit = _newPriorityTxMaxGasLimit;
        emit NewPriorityTxMaxGasLimit(oldPriorityTxMaxGasLimit, _newPriorityTxMaxGasLimit);
    }

    /// @inheritdoc IAdmin
    function setZKsyncOSMaxTxGasLimit(uint64 _newMaxTxGasLimit) external onlyAdmin onlySettlementLayer notPriorityMode {
        // The cap may only be raised above Ethereum's EIP-7825 single-tx gas limit, never below.
        if (_newMaxTxGasLimit < ZKSYNC_OS_DEFAULT_MAX_TX_GAS_LIMIT) {
            revert ZKsyncOSMaxTxGasLimitTooLow();
        }
        // The cap must not exceed the ZKsync OS block gas limit: a higher value will halt the block production.
        if (_newMaxTxGasLimit > ZKSYNC_OS_MAX_BLOCK_GAS_LIMIT) {
            revert ZKsyncOSMaxTxGasLimitTooHigh();
        }
        _enforceNoUnverifiedBatchesForChainConfigUpdate();

        uint64 oldMaxTxGasLimit = _getZKsyncOSMaxTxGasLimit();
        s.zksyncOSMaxTxGasLimit = _newMaxTxGasLimit;
        emit NewZKsyncOSMaxTxGasLimit(oldMaxTxGasLimit, _newMaxTxGasLimit);
    }

    /// @inheritdoc IAdmin
    function setZKsyncOSL1TxFiltering(bool _enabled) external onlyAdmin onlySettlementLayer notPriorityMode {
        if (_enabled && s.priorityModeInfo.canBeActivated) {
            revert NotCompatibleWithPriorityMode();
        }
        if (_enabled) {
            _requireChainFeature(TRANSACTION_FILTERING_FEATURE);
        }
        _enforceNoUnverifiedBatchesForChainConfigUpdate();

        bool oldEnabled = s.zksyncOSL1TxFilteringEnabled;
        s.zksyncOSL1TxFilteringEnabled = _enabled;
        emit NewZKsyncOSL1TxFiltering(oldEnabled, _enabled);
    }

    /// @inheritdoc IAdmin
    function setZKsyncOSLargeContractsEnabled(bool _enabled) external onlyAdmin onlySettlementLayer notPriorityMode {
        _enforceNoUnverifiedBatchesForChainConfigUpdate();

        bool oldEnabled = s.zksyncOSLargeContractsEnabled;
        s.zksyncOSLargeContractsEnabled = _enabled;
        emit NewZKsyncOSLargeContracts(oldEnabled, _enabled);
    }

    /// @notice Enforces the configuration-update boundary described in {protocol-docs/chain-config.md}.
    function _enforceNoUnverifiedBatchesForChainConfigUpdate() internal view {
        if (s.totalBatchesCommitted != s.totalBatchesVerified) {
            revert ZKsyncOSChainConfigUpdateWithUnverifiedBatches(s.totalBatchesVerified, s.totalBatchesCommitted);
        }
    }

    /// @notice Reverts unless the ecosystem enabled `_feature` for this chain on its `ChainFeatureGate`.
    /// See {protocol-docs/chain-features.md}.
    /// @param _feature The feature id.
    function _requireChainFeature(bytes32 _feature) internal view {
        IChainFeatureGate gate = IChainFeatureGate(IL1Bridgehub(s.bridgehub).chainFeatureGate());
        if (!gate.isChainFeatureEnabled(s.chainId, _feature)) {
            revert ChainFeatureNotEnabled(_feature);
        }
    }

    /// @inheritdoc IAdmin
    function changeFeeParams(FeeParams calldata _newFeeParams) external onlyAdminOrChainTypeManager onlyL1 {
        _enforceMinUpdateInterval();

        // Double checking that the new fee params are valid, i.e.
        // the maximal pubdata per batch is not less than the maximal pubdata per priority transaction.
        if (_newFeeParams.maxPubdataPerBatch < _newFeeParams.priorityTxMaxPubdata) {
            revert PriorityTxPubdataExceedsMaxPubDataPerBatch();
        }

        FeeParams memory oldFeeParams = s.feeParams;

        // we cannot change pubdata pricing mode
        if (_newFeeParams.pubdataPricingMode != oldFeeParams.pubdataPricingMode) {
            revert InvalidPubdataPricingMode();
        }

        // When priority mode can be activated (stage1), enforce bounds on price and capacity fields.
        // For non-stage1 chains, these bounds are not enforced.
        if (s.priorityModeInfo.canBeActivated) {
            _enforcePriceChangeBound({
                _oldFeeParams: oldFeeParams,
                _newFeeParams: _newFeeParams,
                _oldNominator: s.baseTokenGasPriceMultiplierNominator,
                _oldDenominator: s.baseTokenGasPriceMultiplierDenominator,
                _newNominator: s.baseTokenGasPriceMultiplierNominator,
                _newDenominator: s.baseTokenGasPriceMultiplierDenominator
            });

            // Capacity fields must not be changed at all when priority mode can be activated.
            // Reducing pubdata per tx/batch or gas per batch could restrict important transactions
            // and undermine the safety guarantees of priority mode.
            require(
                _newFeeParams.priorityTxMaxPubdata == oldFeeParams.priorityTxMaxPubdata,
                NotCompatibleWithPriorityMode()
            );
            require(
                _newFeeParams.maxPubdataPerBatch == oldFeeParams.maxPubdataPerBatch,
                NotCompatibleWithPriorityMode()
            );
            require(_newFeeParams.maxL2GasPerBatch == oldFeeParams.maxL2GasPerBatch, NotCompatibleWithPriorityMode());
        }

        s.feeParams = _newFeeParams;
        s.lastFeeParamsUpdateTimestamp = block.timestamp;

        emit NewFeeParams(oldFeeParams, _newFeeParams);
    }

    /// @inheritdoc IAdmin
    function setTokenMultiplier(uint128 _nominator, uint128 _denominator) external onlyAdminOrChainTypeManager onlyL1 {
        if (_denominator == 0) {
            revert DenominatorIsZero();
        }

        _enforceMinUpdateInterval();

        // Match changeFeeParams(): price-change bounds are only enforced for chains that can
        // activate priority mode. Non-stage1 chains retain flexibility for fee tuning.
        if (s.priorityModeInfo.canBeActivated) {
            _enforcePriceChangeBound({
                _oldFeeParams: s.feeParams,
                _newFeeParams: s.feeParams,
                _oldNominator: s.baseTokenGasPriceMultiplierNominator,
                _oldDenominator: s.baseTokenGasPriceMultiplierDenominator,
                _newNominator: _nominator,
                _newDenominator: _denominator
            });
        }

        uint128 oldNominator = s.baseTokenGasPriceMultiplierNominator;
        uint128 oldDenominator = s.baseTokenGasPriceMultiplierDenominator;

        s.baseTokenGasPriceMultiplierNominator = _nominator;
        s.baseTokenGasPriceMultiplierDenominator = _denominator;
        s.lastTokenMultiplierUpdateTimestamp = block.timestamp;

        emit NewBaseTokenMultiplier(oldNominator, oldDenominator, _nominator, _denominator);
    }

    /// @notice Ensures that neither fee params nor token multiplier have been updated within the last PRICE_UPDATE_INTERVAL.
    function _enforceMinUpdateInterval() internal view {
        uint256 lastFeeParamsUpdateTimestamp = s.lastFeeParamsUpdateTimestamp;
        uint256 lastTokenMultiplierUpdateTimestamp = s.lastTokenMultiplierUpdateTimestamp;
        uint256 lastUpdateTimestamp = lastFeeParamsUpdateTimestamp > lastTokenMultiplierUpdateTimestamp
            ? lastFeeParamsUpdateTimestamp
            : lastTokenMultiplierUpdateTimestamp;
        if (lastUpdateTimestamp != 0 && block.timestamp < lastUpdateTimestamp + PRICE_UPDATE_INTERVAL) {
            revert TokenMultiplierChangeTooFrequent(lastUpdateTimestamp + PRICE_UPDATE_INTERVAL);
        }
    }

    function _enforcePriceChangeBound(
        FeeParams memory _oldFeeParams,
        FeeParams memory _newFeeParams,
        uint128 _oldNominator,
        uint128 _oldDenominator,
        uint128 _newNominator,
        uint128 _newDenominator
    ) internal pure {
        // An unset multiplier is left only on a chain that allowed Priority Mode before v36; it prices at 0 here.
        uint256 oldPrice = _safeDerivedL2GasPrice(_oldFeeParams, _oldNominator, _oldDenominator);
        uint256 newPrice = _safeDerivedL2GasPrice(_newFeeParams, _newNominator, _newDenominator);

        // Note that the allowed range is intentionally computed with the configured ratio and its
        // reciprocal using integer arithmetic. This means the effective bounds are asymmetric:
        // with 13/10, increases are capped just below +30% due to rounding down, while decreases
        // are capped at approximately -23.08% (10/13), not -30%.
        uint256 maxAllowedPrice = (oldPrice * MAX_PRICE_CHANGE_NUMERATOR) / MAX_PRICE_CHANGE_DENOMINATOR;
        if (newPrice > maxAllowedPrice) {
            revert FeeParamsChangeTooLarge(oldPrice, newPrice, maxAllowedPrice);
        }

        uint256 minAllowedPrice = (oldPrice * MAX_PRICE_CHANGE_DENOMINATOR) / MAX_PRICE_CHANGE_NUMERATOR;
        if (newPrice < minAllowedPrice) {
            revert FeeParamsChangeTooLarge(oldPrice, newPrice, minAllowedPrice);
        }
    }

    function _safeDerivedL2GasPrice(
        FeeParams memory _feeParams,
        uint128 _multiplierNominator,
        uint128 _multiplierDenominator
    ) internal pure returns (uint256) {
        if (_multiplierDenominator == 0 || _feeParams.maxPubdataPerBatch == 0 || _feeParams.maxL2GasPerBatch == 0) {
            return 0;
        }

        return
            _deriveL2GasPriceFromParams({
                _feeParams: _feeParams,
                _multiplierNominator: _multiplierNominator,
                _multiplierDenominator: _multiplierDenominator,
                _l1GasPrice: PRICE_REFERENCE_L1_GAS,
                _gasPerPubdata: REQUIRED_L2_GAS_PRICE_PER_PUBDATA
            });
    }

    /// @inheritdoc IAdmin
    function setPubdataPricingMode(PubdataPricingMode _pricingMode) external onlyAdmin onlyL1 {
        if (s.priorityModeInfo.canBeActivated) {
            revert NotCompatibleWithPriorityMode();
        }
        s.feeParams.pubdataPricingMode = _pricingMode;
        emit PubdataPricingModeUpdate(_pricingMode);
    }

    /// @inheritdoc IAdmin
    function setTransactionFilterer(address _transactionFilterer) external onlyAdmin onlyL1 {
        if (s.priorityModeInfo.canBeActivated) {
            revert NotCompatibleWithPriorityMode();
        }
        if (_transactionFilterer != address(0)) {
            _requireChainFeature(TRANSACTION_FILTERING_FEATURE);
        }
        _setTransactionFilterer(_transactionFilterer);
    }

    function _setTransactionFilterer(address _transactionFilterer) internal {
        address oldTransactionFilterer = s.transactionFilterer;
        s.transactionFilterer = _transactionFilterer;
        emit NewTransactionFilterer(oldTransactionFilterer, _transactionFilterer);
    }

    /// @inheritdoc IAdmin
    function getRollupDAManager() external view returns (address) {
        return address(ROLLUP_DA_MANAGER);
    }

    /// @inheritdoc IAdmin
    function setDAValidatorPair(
        address _l1DAValidator,
        L2DACommitmentScheme _l2DACommitmentScheme
    ) external onlyAdmin notPriorityMode {
        if (_l1DAValidator == address(0)) {
            revert L1DAValidatorAddressIsZero();
        }

        if (_l2DACommitmentScheme == L2DACommitmentScheme.NONE) {
            revert InvalidL2DACommitmentScheme(_l2DACommitmentScheme);
        }

        if (!ROLLUP_DA_MANAGER.isPairAllowed(_l1DAValidator, _l2DACommitmentScheme)) {
            if (s.isPermanentRollup) {
                revert InvalidDAForPermanentRollup();
            }
            _requireChainFeature(VALIDIUM_FEATURE);
        }

        _setDAValidatorPair(_l1DAValidator, _l2DACommitmentScheme);
    }

    /// @inheritdoc IAdmin
    function setPubdataContent(PubdataContent _pubdataContent) external onlyAdmin notPriorityMode {
        // A permanent rollup is locked to `FULL_PUBDATA` — its pubdata content can never be changed (in particular it
        // can never be relaxed to `LOGS_ONLY`), mirroring how the permanent-rollup flag itself is one-way.
        if (s.isPermanentRollup) {
            revert PubdataContentLockedForPermanentRollup();
        }
        if (_pubdataContent != PubdataContent.FULL_PUBDATA) {
            _requireChainFeature(VALIDIUM_FEATURE);
        }
        _enforceNoUnverifiedBatchesForChainConfigUpdate();
        emit NewPubdataContent(s.pubdataContent, _pubdataContent);
        s.pubdataContent = _pubdataContent;
    }

    /// @inheritdoc IAdmin
    function setProofSystemStatus(ProofSystem _proofSystem, bool _enabled) external {
        // In Priority Mode the proof mode is part of what a permissionless settler proves against, so only
        // governance may change it there. See {protocol-docs/system/contracts/chain_management/stage1.md}.
        address authorized = s.priorityModeInfo.activated || (!_enabled && s.secondProofSystemRequired)
            ? IOwnable(s.bridgehub).owner()
            : s.admin;
        if (msg.sender != authorized) {
            revert Unauthorized(msg.sender);
        }
        if (_proofSystem != ProofSystem.Zisk) {
            revert InvalidProofSystem(uint8(_proofSystem));
        }
        // The emergency switch must also work while committed batches wait for a proof.
        uint8 proofSystemMask = uint8(1 << uint8(_proofSystem));
        uint8 oldDisabledProofSystems = s.disabledProofSystems;
        uint8 newDisabledProofSystems = _enabled
            ? oldDisabledProofSystems & ~proofSystemMask
            : oldDisabledProofSystems | proofSystemMask;
        s.disabledProofSystems = newDisabledProofSystems;
        emit NewDisabledProofSystems(oldDisabledProofSystems, newDisabledProofSystems);
    }

    /// @inheritdoc IAdmin
    function makePermanentRollup() external onlyAdmin onlySettlementLayer {
        if (s.isPermanentRollup) {
            revert AlreadyPermanentRollup();
        }

        // A permanent rollup must publish the full pubdata, so the chain must already be in `FULL_PUBDATA` mode.
        if (s.pubdataContent != PubdataContent.FULL_PUBDATA) {
            revert NonFullPubdataContentForPermanentRollup();
        }

        if (!ROLLUP_DA_MANAGER.isPairAllowed(s.l1DAValidator, s.l2DACommitmentScheme)) {
            // The correct data availability pair should be set beforehand.
            revert InvalidDAForPermanentRollup();
        }

        s.isPermanentRollup = true;
    }

    /// @inheritdoc IAdmin
    function permanentlyRequireSecondProofSystem() external onlyAdmin onlySettlementLayer {
        if (s.secondProofSystemRequired) {
            revert SecondProofSystemAlreadyRequired();
        }
        uint256 proofMode = _getProofMode();
        if (proofMode != ZKSYNC_OS_MULTI_PROOF_VERIFICATION_TYPE) {
            revert NotMultiProofMode(proofMode);
        }

        s.secondProofSystemRequired = true;
        emit SecondProofSystemRequired();
    }

    /// @inheritdoc IAdmin
    function setPriorityModeTransactionFilterer(
        address _priorityModeTransactionFilterer
    ) external onlyChainTypeManager onlySettlementLayer onlyL1 {
        if (s.priorityModeInfo.canBeActivated) {
            _setTransactionFilterer(_priorityModeTransactionFilterer);
        }
        emit NewPriorityModeTransactionFilterer(
            s.priorityModeInfo.transactionFilterer,
            _priorityModeTransactionFilterer
        );
        s.priorityModeInfo.transactionFilterer = _priorityModeTransactionFilterer;
    }

    /// @inheritdoc IAdmin
    function permanentlyAllowPriorityMode() external onlyAdmin onlySettlementLayer onlyL1 {
        if (s.priorityModeInfo.canBeActivated) {
            revert PriorityModeAlreadyAllowed();
        }
        if (s.zksyncOSL1TxFilteringEnabled) {
            revert NotCompatibleWithPriorityMode();
        }
        // See {protocol-docs/system/contracts/chain_management/stage1.md}.
        if (s.pausedDepositsTimestamp != 0) {
            revert NotCompatibleWithPriorityMode();
        }
        // See {protocol-docs/system/contracts/chain_management/stage1.md}.
        if (s.baseTokenGasPriceMultiplierDenominator == 0) {
            revert NotCompatibleWithPriorityMode();
        }
        // Ensure that there is at least one priority tx with a non-zero request timestamp.
        // This guarantees that activatePriorityMode can actually function, since it relies on
        // the timestamp of the first unprocessed tx. After the v31 upgrade, old priority txs
        // don't have timestamps populated, so we require new ones to exist first.
        uint256 firstUnprocessedTx = s.priorityTree.getFirstUnprocessedPriorityTx();
        if (s.priorityTree.getSize() == 0) {
            revert PriorityOpsRequestTimestampMissing(firstUnprocessedTx);
        }
        if (s.priorityOpsRequestTimestamp[firstUnprocessedTx] == 0) {
            revert PriorityOpsRequestTimestampMissing(firstUnprocessedTx);
        }
        // Set a transaction filterer that is compatible with Priority Mode.
        //
        // In the common case, ZK Governance does not override `priorityModeInfo.transactionFilterer`,
        // so most of the time transaction filtering will be disabled.
        //
        // For some chains (e.g., Prividium or Gateway), a custom filterer may be required
        // for correct system operation. This lets ZK Governance choose whether to remove the
        // transaction filterer entirely or set the one best suited for the special chain needs.
        _setTransactionFilterer(s.priorityModeInfo.transactionFilterer);
        s.priorityModeInfo.canBeActivated = true;
        emit PriorityModeAllowed();
    }

    /// @inheritdoc IAdmin
    function deactivatePriorityMode() external onlyPriorityMode onlyChainTypeManager onlySettlementLayer onlyL1 {
        s.priorityModeInfo.activated = false;
        emit PriorityModeDeactivated();
    }

    /// @inheritdoc IAdmin
    function activatePriorityMode() external onlySettlementLayer onlyL1 notPriorityMode nonReentrant {
        if (!s.priorityModeInfo.canBeActivated) {
            revert PriorityModeIsNotAllowed();
        }
        if (!s.isPermanentRollup) {
            revert PriorityModeRequiresPermanentRollup();
        }
        uint256 firstUnprocessedTx = s.priorityTree.getFirstUnprocessedPriorityTx();
        uint256 unprocessedTxRequestedAt = s.priorityOpsRequestTimestamp[firstUnprocessedTx];
        // A zero timestamp means we don't have a recorded "requested at" time for this priority tx.
        // This can happen when:
        //  - the priority queue is empty, or
        //  - immediately after the chain upgraded to the v31 protocol version.
        //
        // In the upgrade case, priority transactions may already exist in the contract state,
        // but `priorityOpsRequestTimestamp` has not been populated for "old" priority transactions.
        if (unprocessedTxRequestedAt == 0) {
            revert PriorityOpsRequestTimestampMissing(firstUnprocessedTx);
        }
        uint256 earliestActivationTimestamp = unprocessedTxRequestedAt + PRIORITY_EXPIRATION;
        if (block.timestamp < earliestActivationTimestamp) {
            revert PriorityModeActivationTooEarly(earliestActivationTimestamp, block.timestamp);
        }
        s.priorityModeInfo.activated = true;
        // Revert all batches that are not finalized yet to allow the `PermissionlessValidator`
        // to commit, prove, and execute batches in one go.
        _revertBatches(s.totalBatchesExecuted);
        emit PriorityModeActivated();
    }

    /*//////////////////////////////////////////////////////////////
                            UPGRADE EXECUTION
    //////////////////////////////////////////////////////////////*/

    /// @inheritdoc IAdmin
    function upgradeChainFromVersion(
        address, // _chainAddress (unused in this specific implementation)
        uint256 _oldProtocolVersion
    ) external onlyAdminOrChainTypeManagerOrValidator {
        // The cut comes from this chain's own ChainTypeManager, which composed it from the
        // transition it committed for this edge — the caller supplies no bytes, so there is
        // nothing to check it against and nothing to substitute.
        Diamond.DiamondCutData memory diamondCut = IChainTypeManager(s.chainTypeManager).upgradeCutForVersion(
            _oldProtocolVersion
        );

        if (s.protocolVersion != _oldProtocolVersion) {
            revert ProtocolIdMismatch(s.protocolVersion, _oldProtocolVersion);
        }

        // Check that the auto upgrade timestamp has passed if the sender is not admin or chainTypeManager.
        // The timestamp is keyed on _oldProtocolVersion (the version we are upgrading *from*), because
        // the new version is not known until the diamond cut is executed.
        if (msg.sender != s.admin && msg.sender != s.chainTypeManager) {
            IServerNotifier serverNotifier = IServerNotifier(
                IChainTypeManager(s.chainTypeManager).serverNotifierAddress()
            );
            uint256 timestamp = serverNotifier.protocolVersionToUpgradeTimestamp(s.chainId, _oldProtocolVersion);
            if (timestamp == 0 || block.timestamp < timestamp) {
                revert UpgradeTimestampNotReached(timestamp, block.timestamp);
            }
        }
        _executeDiamondCut(diamondCut);
        if (s.protocolVersion <= _oldProtocolVersion) {
            revert ProtocolIdNotGreater();
        }
    }

    /// @inheritdoc IAdmin
    function executeUpgrade(Diamond.DiamondCutData calldata _diamondCut) external onlyChainTypeManager {
        _executeDiamondCut(_diamondCut);
    }

    /// @inheritdoc IAdmin
    /// @dev we have to set the chainId at genesis, as blockhashzero is the same for all chains with the same chainId
    function genesisUpgrade() external onlyChainTypeManager {
        address l1GenesisUpgrade = IChainTypeManager(s.chainTypeManager).l1GenesisUpgrade();
        Diamond.FacetCut[] memory emptyArray;
        Diamond.DiamondCutData memory cutData = Diamond.DiamondCutData({
            facetCuts: emptyArray,
            initAddress: l1GenesisUpgrade,
            initCalldata: abi.encodeCall(IL1GenesisUpgrade.genesisUpgrade, ())
        });

        _executeDiamondCut(cutData);
    }

    /*//////////////////////////////////////////////////////////////
                            CONTRACT FREEZING
    //////////////////////////////////////////////////////////////*/

    /// @inheritdoc IAdmin
    function freezeDiamond() external onlyChainTypeManager {
        Diamond.DiamondStorage storage diamondStorage = Diamond.getDiamondStorage();

        // diamond proxy is frozen already
        if (diamondStorage.isFrozen) {
            revert DiamondAlreadyFrozen();
        }
        diamondStorage.isFrozen = true;

        emit Freeze();
    }

    /// @inheritdoc IAdmin
    function unfreezeDiamond() external onlyChainTypeManager {
        Diamond.DiamondStorage storage diamondStorage = Diamond.getDiamondStorage();

        // diamond proxy is not frozen
        if (!diamondStorage.isFrozen) {
            revert DiamondNotFrozen();
        }
        diamondStorage.isFrozen = false;

        emit Unfreeze();
    }

    /// @inheritdoc ISelfDescribingFacet
    /// @dev GENERATED by `yarn l1 facet-selectors --fix` from this facet's ABI: every externally
    ///      served function except the unregistered helper views `getName()` and `selectors()`
    ///      (see `Utils.getAllSelectors`), in ascending selector order. Guarded against drift by
    ///      FacetSelfDescription.t.sol and `yarn l1 facet-selectors --check`.
    function selectors() public pure returns (bytes4[] memory result) {
        uint32[27] memory list = [
            // upgradeChainFromVersion(address,uint256)
            uint32(0x03129ad9),
            // acceptAdmin()
            uint32(0x0e18b681),
            // setZKsyncOSLargeContractsEnabled(bool)
            uint32(0x120c12c2),
            // unfreezeDiamond()
            uint32(0x17338945),
            // permanentlyAllowPriorityMode()
            uint32(0x1b48b94a),
            // permanentlyRequireSecondProofSystem()
            uint32(0x1d1178d3),
            // setTransactionFilterer(address)
            uint32(0x21f603d7),
            // setTokenMultiplier(uint128,uint128)
            uint32(0x235d9eb5),
            // deactivatePriorityMode()
            uint32(0x23b31192),
            // setDAValidatorPair(address,uint8)
            uint32(0x2765d079),
            // freezeDiamond()
            uint32(0x27ae4c16),
            // setZKsyncOSMaxTxGasLimit(uint64)
            uint32(0x2f257a5c),
            // setValidator(address,bool)
            uint32(0x4623c91d),
            // setPendingAdmin(address)
            uint32(0x4dd18bf5),
            // activatePriorityMode()
            uint32(0x60eae0e7),
            // changeFeeParams((uint8,uint32,uint32,uint32,uint32,uint64))
            uint32(0x64bf8d66),
            // makePermanentRollup()
            uint32(0x6e762e98),
            // executeUpgrade(((address,uint8,bool,bytes4[])[],address,bytes))
            uint32(0xa9f6d941),
            // getRollupDAManager()
            uint32(0xb4fcb577),
            // setPriorityTxMaxGasLimit(uint256)
            uint32(0xbe6f11cf),
            // setPriorityModeTransactionFilterer(address)
            uint32(0xc5f1f1f5),
            // genesisUpgrade()
            uint32(0xd241f618),
            // setZKsyncOSL1TxFiltering(bool)
            uint32(0xdf16d0a3),
            // setPubdataContent(uint8)
            uint32(0xe51935f5),
            // setPubdataPricingMode(uint8)
            uint32(0xe76db865),
            // setProofSystemStatus(uint8,bool)
            uint32(0xf4560a66),
            // ROLLUP_DA_MANAGER()
            uint32(0xf9afb97e)
        ];
        uint256 count = list.length;
        result = new bytes4[](count);
        for (uint256 i = 0; i < count; ++i) {
            result[i] = bytes4(list[i]);
        }
    }
}

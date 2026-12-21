// SPDX-License-Identifier: MIT

pragma solidity ^0.8.24;

import {
    L2_BASE_TOKEN_HOLDER,
    L2_NATIVE_TOKEN_VAULT,
    L2_SYSTEM_CONTEXT_SYSTEM_CONTRACT
} from "../../common/l2-helpers/L2ContractInterfaces.sol";
import {
    L2_ATOMIC_FLOW_MANAGER_ADDR,
    L2_BRIDGEHUB_ADDR,
    L2_COMPLEX_UPGRADER_ADDR
} from "../../common/l2-helpers/L2ContractAddresses.sol";
import {InteropHandlerBase} from "./InteropHandlerBase.sol";
import {V31_INTEROP_HANDLER_L1_CHAIN_ID_SLOT} from "../InteropConstants.sol";
import {IL2InteropHandler} from "./IL2InteropHandler.sol";
import {IAtomicFlowManager} from "../../atomic-interop/IAtomicFlowManager.sol";
import {AtomicFinalityProof, AtomicFlowPreimage} from "../../atomic-interop/IAtomicInterop.sol";
import {BundleStatus, InteropBundle, MessageInclusionProof} from "../../common/Messaging.sol";
import {InvalidSelector, Unauthorized} from "../../common/L1ContractErrors.sol";
import {L1_TO_L2_INTEROP_FEATURE} from "../../common/Config.sol";
import {IL2Bridgehub} from "../../core/bridgehub/IL2Bridgehub.sol";
import {
    ChainFeatureNotEnabled,
    CounterpartSourceChain,
    InvalidInteropRootSource,
    NotSettlingOnL1
} from "../InteropErrors.sol";

/// @title L2InteropHandler
/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
/// @notice Handles atomic L2 bundles and one-way transfers from the settlement L1.
contract L2InteropHandler is InteropHandlerBase, IL2InteropHandler {
    /// @dev Only allows calls from the complex upgrader contract on L2.
    modifier onlyUpgrader() {
        if (msg.sender != L2_COMPLEX_UPGRADER_ADDR) {
            revert Unauthorized(msg.sender);
        }
        _;
    }

    /// @notice Locks the reentrancy guard. Called once by the complex upgrader during genesis/upgrade.
    /// @dev The handler holds no configurable state; this only locks the guard (which also prevents a second
    /// initialization via `SlotOccupied`).
    function initL2() public reentrancyGuardInitializer onlyUpgrader {}

    /// @notice Clears the L1 chain id that mainnet v31's handler left outside the current storage layout.
    /// @dev See {protocol-docs/interop/architecture.md#l2interophandler-storage-across-the-v31--v33-upgrade}.
    function updateL2() public onlyUpgrader {
        uint256 v31L1ChainIdSlot = V31_INTEROP_HANDLER_L1_CHAIN_ID_SLOT;
        assembly {
            sstore(v31L1ChainIdSlot, 0)
        }
    }

    /*//////////////////////////////////////////////////////////////
                    Atomic acceptance / execution / verification
    //////////////////////////////////////////////////////////////*/

    /// @inheritdoc IL2InteropHandler
    /// @dev Runs every contract-level check that execution would run on the bundle itself, so a leg this
    /// chain accepts cannot later fail them. The bundle's `executionAddress` restricts execution only.
    function acceptAtomicBundle(
        bytes memory _bundle,
        AtomicFlowPreimage calldata _flowPreimage,
        uint256 _lowNullifierIndex
    ) public override {
        (InteropBundle memory interopBundle, bytes32 bundleHash, BundleStatus status) = _getBundleData(_bundle);
        _ensureNotPaused();
        _validateVerifiable(bundleHash, interopBundle, interopBundle.sourceChainId, status);

        IAtomicFlowManager(L2_ATOMIC_FLOW_MANAGER_ADDR).accept(
            bundleHash,
            interopBundle.sourceChainId,
            _lowNullifierIndex,
            _flowPreimage
        );
    }

    /// @notice Executes a full atomic interop bundle. Instead of an L1-message inclusion proof it requires
    /// (via the AtomicFlowManager) that every leg of the flow was committed in its source chain's IMT or, for
    /// an accepted flow, that every chain of the flow inserted its participation value, before the deadline,
    /// and that this bundle is one of the flow's legs.
    /// @dev No gateway-settlement requirement: an atomic bundle's cross-chain binding comes from the flow's
    /// IMT inclusion proofs authenticated against the interop root. This release supports only L1 as the
    /// settlement layer — the flow's `settlementLayerChainId` must equal the L1 chain id, enforced in
    /// {AtomicFlowManager}/{AtomicInteropProof} (`ManagerSettlementLayerNotL1`). No
    /// nonReentrant guard: replay safety is by CEI (`_markFullyExecutedAndRun` sets `FullyExecuted` before
    /// running any call), so a reentrant call for this bundle hits the status check; a global lock would also
    /// block legitimate nested interop.
    /// @param _bundle ABI-encoded InteropBundle to execute (carries the `atomicBundle` attribute at send time).
    /// @param _finality The flow definition (`flowId`, legs, deadline) + one IMT inclusion proof per commitment.
    function executeAtomicBundle(bytes memory _bundle, AtomicFinalityProof calldata _finality) public override {
        (InteropBundle memory interopBundle, bytes32 bundleHash, BundleStatus status) = _getBundleData(_bundle);

        // Shared pre-gate validation (pause/permission/executability).
        _validateExecutable(bundleHash, interopBundle, status);

        // Destination-context gate, explicit here since the atomic execute path has no verify step to carry it.
        // `proofChainId` is the bundle's own `sourceChainId` (self-binding), so the source-chain sub-check is a
        // no-op; source-chain authenticity is instead established by `requireFlowFinalized` below.
        _validateBundleDestinationContext(bundleHash, interopBundle, interopBundle.sourceChainId);

        // Atomicity gate: prove the whole flow was committed before the deadline. Skipped if already verified.
        if (status != BundleStatus.Verified) {
            IAtomicFlowManager(L2_ATOMIC_FLOW_MANAGER_ADDR).requireFlowFinalized(bundleHash, _finality);
        }

        _markFullyExecutedAndRun(bundleHash, interopBundle);
    }

    /// @notice Verifies receipt of an atomic bundle without executing its calls, enabling the verify->unbundle flow.
    /// @param _bundle ABI-encoded InteropBundle to verify.
    /// @param _finality The flow definition + one IMT inclusion proof per commitment.
    function verifyAtomicBundle(bytes memory _bundle, AtomicFinalityProof calldata _finality) public override {
        (InteropBundle memory interopBundle, bytes32 bundleHash, BundleStatus status) = _getBundleData(_bundle);

        _validateVerifiable(bundleHash, interopBundle, interopBundle.sourceChainId, status);

        // Atomicity gate, then mark verified.
        IAtomicFlowManager(L2_ATOMIC_FLOW_MANAGER_ADDR).requireFlowFinalized(bundleHash, _finality);

        _markVerified(bundleHash);
    }

    /*//////////////////////////////////////////////////////////////
                        One-way bundle execution
    //////////////////////////////////////////////////////////////*/

    /// @inheritdoc IL2InteropHandler
    function executeBundle(bytes calldata _bundle, MessageInclusionProof calldata _proof) external override {
        IL2Bridgehub bridgehub = IL2Bridgehub(L2_BRIDGEHUB_ADDR);
        uint256 l1ChainId = bridgehub.L1_CHAIN_ID();
        require(_proof.chainId == l1ChainId, InvalidInteropRootSource(_proof.chainId));
        require(
            bridgehub.isChainFeatureEnabled(L1_TO_L2_INTEROP_FEATURE),
            ChainFeatureNotEnabled(L1_TO_L2_INTEROP_FEATURE)
        );
        uint256 settlementLayer = L2_SYSTEM_CONTEXT_SYSTEM_CONTRACT.currentSettlementLayerChainId();
        require(settlementLayer == l1ChainId, NotSettlingOnL1(settlementLayer));
        _executeOneWayBundle(_bundle, _proof, false);
    }

    function _getBundleData(
        bytes memory _bundle
    ) internal view override returns (InteropBundle memory bundle, bytes32 bundleHash, BundleStatus status) {
        (bundle, bundleHash, status) = super._getBundleData(_bundle);
        IL2Bridgehub bridgehub = IL2Bridgehub(L2_BRIDGEHUB_ADDR);
        require(
            bundle.sourceChainId != bridgehub.L1_CHAIN_ID() &&
                bridgehub.interopCounterparts(bundle.sourceChainId).interopCenter == address(0),
            CounterpartSourceChain(bundle.sourceChainId)
        );
    }

    /*//////////////////////////////////////////////////////////////
                    receiveMessage dispatch hooks
    //////////////////////////////////////////////////////////////*/

    /// @inheritdoc InteropHandlerBase
    function _dispatchRescue(
        bytes calldata _payload,
        uint256 _senderChainId,
        address _senderAddress,
        bytes calldata _sender
    ) internal override {
        bytes4 selector = bytes4(_payload[:4]);
        require(
            selector == this.executeAtomicBundle.selector || selector == this.verifyAtomicBundle.selector,
            InvalidSelector(selector)
        );
        (bytes memory bundle, AtomicFinalityProof memory proof) = abi.decode(
            _payload[4:],
            (bytes, AtomicFinalityProof)
        );
        if (selector == this.verifyAtomicBundle.selector) {
            this.verifyAtomicBundle(bundle, proof);
            return;
        }
        (InteropBundle memory interopBundle, bytes32 bundleHash, ) = _getBundleData(bundle);
        _requireRescueExecutionAllowed({
            _bundleHash: bundleHash,
            _interopBundle: interopBundle,
            _senderChainId: _senderChainId,
            _senderAddress: _senderAddress,
            _sender: _sender
        });
        this.executeAtomicBundle(bundle, proof);
    }

    /*//////////////////////////////////////////////////////////////
                        Environment-specific hooks
    //////////////////////////////////////////////////////////////*/

    /// @inheritdoc InteropHandlerBase
    function _handleCallValue(uint256 _value, uint256 _sourceChainId) internal override {
        if (_value > 0) {
            // Transfer base tokens from the BaseTokenHolder instead of minting.
            L2_BASE_TOKEN_HOLDER.give(address(this), _value, _sourceChainId);
        }
    }

    /// @inheritdoc InteropHandlerBase
    function _getExpectedDestinationBaseTokenAssetId() internal view override returns (bytes32) {
        return L2_NATIVE_TOKEN_VAULT.BASE_TOKEN_ASSET_ID();
    }

    /// @notice Allows the contract to receive native ETH from L2_BASE_TOKEN_HOLDER.
    /// @dev This is required because L2_BASE_TOKEN_HOLDER.give() transfers ETH to this contract
    ///      before forwarding it to the interop call recipient.
    receive() external payable {
        if (msg.sender != address(L2_BASE_TOKEN_HOLDER)) {
            revert Unauthorized(msg.sender);
        }
    }
}

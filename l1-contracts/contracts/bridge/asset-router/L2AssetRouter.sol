// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {L2_COUNTERPART_INTEROP_HANDLER_ADDR} from "../../common/l2-helpers/L2ContractAddresses.sol";
import {IL2AssetRouter} from "./IL2AssetRouter.sol";
import {IL2CrossChainSender} from "../interfaces/IL2CrossChainSender.sol";
import {AssetRouterBase} from "./AssetRouterBase.sol";
import {IL1AssetRouter} from "./IL1AssetRouter.sol";
import {IL2NativeTokenVault} from "../ntv/IL2NativeTokenVault.sol";
import {IL2AssetHandler} from "../interfaces/IL2AssetHandler.sol";
import {IL2Bridgehub} from "../../core/bridgehub/IL2Bridgehub.sol";

import {IBridgehubBase, L2TransactionRequestTwoBridgesInner} from "../../core/bridgehub/IBridgehubBase.sol";
import {AddressAliasHelper} from "../../vendor/AddressAliasHelper.sol";
import {ReentrancyGuard} from "../../common/ReentrancyGuard.sol";
import {DataEncoding} from "../../common/libraries/DataEncoding.sol";

import {InteropCallStarter} from "../../common/Messaging.sol";
import {IAtomicRecoverable} from "../../atomic-interop/IAtomicRecoverable.sol";
import {
    L2_ATOMIC_FLOW_MANAGER_ADDR,
    L2_BRIDGEHUB_ADDR,
    L2_COMPLEX_UPGRADER_ADDR,
    L2_INTEROP_CENTER_ADDR,
    L2_INTEROP_HANDLER_ADDR,
    L2_NATIVE_TOKEN_VAULT_ADDR
} from "../../common/l2-helpers/L2ContractAddresses.sol";
import {
    AssetHandlerDoesNotExist,
    AssetIdNotSupported,
    EmptyAddress,
    RecoverToL1NotSupported,
    Unauthorized
} from "../../common/L1ContractErrors.sol";
import {IERC7786Attributes} from "../../interop/IERC7786Attributes.sol";
import {AssetHandlerNotAllowed} from "../L1BridgeContractErrors.sol";
import {InteroperableAddress} from "../../vendor/draft-InteroperableAddress.sol";

/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
/// @notice The L2 side of asset routing: routes L1 <-> L2 and L2 <-> L2 asset transfers to per-asset
/// handlers. See {protocol-docs/bridging.md#asset-routing-burn--mint}.
/// @dev Important: L2 contracts are not allowed to have any immutable variables or constructors. This is needed for compatibility with ZKsyncOS.
contract L2AssetRouter is AssetRouterBase, IL2AssetRouter, ReentrancyGuard, IAtomicRecoverable {
    /// @dev Deprecated: previously stored the L2 Bridgehub. Now the address is resolved via
    /// `_getBridgehub()` → `L2_BRIDGEHUB_ADDR` constant. Kept as an empty slot to preserve storage layout.
    IL2Bridgehub private __DEPRECATED_BRIDGE_HUB;

    /// @dev Chain ID of L1 for bridging reasons.
    /// @dev Note, that while it is a simple storage variable, the name is in capslock for the backward compatibility with
    /// the old version where it was an immutable.
    uint256 public L1_CHAIN_ID;

    /// @dev Deprecated slot, retained to preserve the upgradeable storage layout.
    /// Formerly `ERA_CHAIN_ID` (the chain id of Era, kept for legacy reasons). No longer read or written.
    // slither-disable-next-line uninitialized-state
    uint256 private __DEPRECATED_ERA_CHAIN_ID;

    /// @dev The address of the L1 asset router counterpart.
    /// @dev Note, that while it is a simple storage variable, the name is in capslock for the backward compatibility with
    /// the old version where it was an immutable.
    IL1AssetRouter public L1_ASSET_ROUTER;

    /// @dev Deprecated slot, retained to preserve the upgradeable storage layout.
    /// Formerly `L2_LEGACY_SHARED_BRIDGE` (the L2 legacy shared bridge). No longer read or written.
    // slither-disable-next-line uninitialized-state
    address private __DEPRECATED_L2_LEGACY_SHARED_BRIDGE;

    /// @dev The asset id of the base token.
    /// @dev Note, that while it is a simple storage variable, the name is in capslock for the backward compatibility with
    /// the old version where it was an immutable.
    bytes32 public BASE_TOKEN_ASSET_ID;

    /// @notice Returns the bridgehub contract.
    function _getBridgehub() internal view virtual override returns (IBridgehubBase) {
        return IBridgehubBase(L2_BRIDGEHUB_ADDR);
    }

    /// @notice Returns the native token vault address. Virtual for private interop override.
    function _getNativeTokenVaultAddr() internal view virtual returns (address) {
        return L2_NATIVE_TOKEN_VAULT_ADDR;
    }

    /// @notice Returns the interop center address. Virtual for private interop override.
    function _getInteropCenterAddr() internal view virtual returns (address) {
        return L2_INTEROP_CENTER_ADDR;
    }

    /// @notice Returns the canonical atomic-flow manager address, the only caller allowed into
    /// `recoverAtomicCall`. Chains without the atomic-flow stack have nothing deployed there, so the
    /// auth gate never passes. Virtual for private interop override.
    function _getAtomicFlowManagerAddr() internal view virtual returns (address) {
        return L2_ATOMIC_FLOW_MANAGER_ADDR;
    }

    /// @notice Checks that the message sender is the asset-router counterpart for messages originating on L1.
    modifier onlyAssetRouterCounterpart(uint256 _sourceChainId) {
        if (_sourceChainId == L1_CHAIN_ID) {
            // For messages originating on L1, only the L1 Asset Router counterpart may call this function.
            require(
                AddressAliasHelper.undoL1ToL2Alias(msg.sender) == address(L1_ASSET_ROUTER),
                Unauthorized(msg.sender)
            );
        } else {
            revert Unauthorized(msg.sender);
        }
        _;
    }

    /// @notice Checks that the message sender is the L1 asset-router counterpart or this contract itself.
    /// @dev Self-calls are used for interop flows where the destination L2AssetRouter re-enters its own finalize path.
    modifier onlyAssetRouterCounterpartOrSelf(uint256 _sourceChainId) {
        if (_sourceChainId == L1_CHAIN_ID) {
            // For messages originating on L1, only the L1 Asset Router counterpart may call this function.
            if (
                (AddressAliasHelper.undoL1ToL2Alias(msg.sender) != address(L1_ASSET_ROUTER)) &&
                msg.sender != address(this)
            ) {
                revert Unauthorized(msg.sender);
            }
        } else {
            if (msg.sender != address(this)) {
                revert Unauthorized(msg.sender);
            }
        }
        _;
    }

    /// @notice Checks that the message sender is the interop center.
    modifier onlyL2InteropCenter() {
        require(msg.sender == _getInteropCenterAddr(), Unauthorized(msg.sender));
        _;
    }

    /// @notice Checks that the message sender is the canonical atomic-flow manager.
    modifier onlyAtomicFlowManager() {
        require(msg.sender == _getAtomicFlowManagerAddr(), Unauthorized(msg.sender));
        _;
    }

    /// @dev Only allows calls from the complex upgrader contract on L2.
    modifier onlyUpgrader() {
        if (msg.sender != L2_COMPLEX_UPGRADER_ADDR) {
            revert Unauthorized(msg.sender);
        }
        _;
    }

    /// @notice Initializes the contract.
    /// @dev This function is used to initialize the contract with the initial values.
    /// @param _l1ChainId The chain id of L1.
    /// @param _l1AssetRouter The address of the L1 asset router.
    /// @param _baseTokenAssetId The asset id of the base token.
    /// @param _aliasedOwner The address of the owner of the contract.
    function initL2(
        uint256 _l1ChainId,
        IL1AssetRouter _l1AssetRouter,
        bytes32 _baseTokenAssetId,
        address _aliasedOwner
    ) public reentrancyGuardInitializer onlyUpgrader {
        _disableInitializers();
        updateL2(_l1ChainId, _l1AssetRouter, _baseTokenAssetId, _aliasedOwner);
        _setAssetHandler(_baseTokenAssetId, L2_NATIVE_TOKEN_VAULT_ADDR);
    }

    /// @notice Updates the contract.
    /// @dev This function is used to initialize the new implementation of L2AssetRouter on existing chains during
    /// the upgrade.
    /// @param _l1ChainId The chain id of L1.
    /// @param _l1AssetRouter The address of the L1 asset router.
    /// @param _baseTokenAssetId The asset id of the base token.
    /// @param _aliasedOwner The expected owner. If the current owner is different (e.g. a temporary
    ///        multisig on a chain that predates decentralized governance), it will be reset.
    function updateL2(
        uint256 _l1ChainId,
        IL1AssetRouter _l1AssetRouter,
        bytes32 _baseTokenAssetId,
        address _aliasedOwner
    ) public onlyUpgrader {
        require(address(_l1AssetRouter) != address(0), EmptyAddress());
        L1_CHAIN_ID = _l1ChainId;
        L1_ASSET_ROUTER = _l1AssetRouter;
        BASE_TOKEN_ASSET_ID = _baseTokenAssetId;
        // Reset the owner to the expected (aliased L1) governance; pre-v31 ZKsync OS testnets ran with a
        // temporary multisig owner.
        if (owner() != _aliasedOwner) {
            _transferOwnership(_aliasedOwner);
        }
    }

    /// @inheritdoc IL2AssetRouter
    /// @dev WARNING: overwriting an already-set handler is dangerous in this release. Atomic-interop
    /// timeout recovery ({recoverAtomicCall}) resolves the handler through this mutable mapping at
    /// CLAIM time, not at burn time, so rotating the handler while burns are in flight misroutes their
    /// recovery to the new handler (which may revert — blocking the refund — or no-op, consuming it).
    /// Migrations should use a new asset id instead of re-pointing an existing one. See the
    /// handler-rotation known issue in
    /// protocol-docs/atomicity/security.md#known-issues-and-accepted-limitations.
    function setAssetHandlerAddress(
        uint256 _sourceChainId,
        bytes32 _assetId,
        address _assetHandlerAddress
    ) external override onlyAssetRouterCounterpart(_sourceChainId) {
        _setAssetHandler(_assetId, _assetHandlerAddress);
    }

    /// @inheritdoc AssetRouterBase
    /// @dev WARNING: overwriting an already-set handler is dangerous in this release — see
    /// {setAssetHandlerAddress}.
    function setAssetHandlerAddressThisChain(
        bytes32 _assetRegistrationData,
        address _assetHandlerAddress
    ) external override {
        _setAssetHandlerAddressThisChain(_getNativeTokenVaultAddr(), _assetRegistrationData, _assetHandlerAddress);
    }

    /// @inheritdoc AssetRouterBase
    /// @dev Interop calls are delivered by the L2 interop handler system contract.
    function _getInteropHandler() internal pure override returns (address) {
        return L2_INTEROP_HANDLER_ADDR;
    }

    function _isInteropHandler(address _caller) internal pure override returns (bool) {
        return _caller == L2_INTEROP_HANDLER_ADDR || _caller == L2_COUNTERPART_INTEROP_HANDLER_ADDR;
    }

    function _interopFinalizationPayload(bytes calldata _payload) internal view override returns (bytes memory) {
        (uint256 sourceChainId, bytes32 assetId, bytes memory transferData) = abi.decode(
            _payload[4:],
            (uint256, bytes32, bytes)
        );
        return abi.encodeCall(this.finalizeInteropDeposit, (msg.sender, sourceChainId, assetId, transferData));
    }

    /// @inheritdoc AssetRouterBase
    /// @dev Counterpart messages must come through the dedicated handler from the registered router.
    /// Atomic messages must come through the atomic handler from the source L2 asset router.
    function _isValidInteropSender(
        uint256 _senderChainId,
        address _senderAddress
    ) internal view override returns (bool) {
        address counterpartAssetRouter = _counterpartAssetRouter(_senderChainId);
        if (counterpartAssetRouter != address(0)) {
            return msg.sender == L2_COUNTERPART_INTEROP_HANDLER_ADDR && _senderAddress == counterpartAssetRouter;
        }
        return
            msg.sender == L2_INTEROP_HANDLER_ADDR && _senderChainId != L1_CHAIN_ID && _senderAddress == address(this);
    }

    /// @notice The asset router of a chain this chain exchanges one-way bundles with, zero for any other chain.
    /// See {protocol-docs/interop.md#counterpart-addressing}.
    function _counterpartAssetRouter(uint256 _chainId) internal view returns (address) {
        return IL2Bridgehub(L2_BRIDGEHUB_ADDR).interopCounterparts(_chainId).assetRouter;
    }

    /// @notice Reverts if an asset with a custom handler crosses a one-way link with a chain other than L1: only the
    /// native token vault applies the rules of that link.
    /// See {protocol-docs/interop.md#one-way-bundles-with-a-writer-source}.
    /// @param _chainId The chain on the other side of the transfer, never L1.
    /// @param _assetId The transferred asset.
    function _checkOneWayAssetHandler(uint256 _chainId, bytes32 _assetId) internal view {
        address assetHandler = assetHandlerAddress[_assetId];
        if (assetHandler == address(0) || assetHandler == _getNativeTokenVaultAddr()) {
            return;
        }
        require(
            _counterpartAssetRouter(_chainId) == address(0),
            AssetHandlerNotAllowed(_chainId, _assetId, assetHandler)
        );
    }

    /*//////////////////////////////////////////////////////////////
                            INITIATE BRIDGE Functions
    //////////////////////////////////////////////////////////////*/

    /// @inheritdoc AssetRouterBase
    function bridgehubDepositBaseToken(
        uint256 _chainId,
        bytes32 _assetId,
        address _originalCaller,
        uint256 _amount
    ) public payable virtual override onlyL2InteropCenter {
        _bridgehubDepositBaseToken(_chainId, _assetId, _originalCaller, _amount);
    }

    /*//////////////////////////////////////////////////////////////
                            Receive transaction Functions
    //////////////////////////////////////////////////////////////*/

    /// @inheritdoc AssetRouterBase
    /// @dev Also callable by the aliased L1 asset router (L1 -> L2 deposits); the chain's own base-token
    /// asset ID is rejected.
    function finalizeDeposit(
        uint256 _sourceChainId,
        bytes32 _assetId,
        bytes calldata _transferData
    ) public payable override onlyAssetRouterCounterpartOrSelf(_sourceChainId) nonReentrant {
        _finalizeL2Deposit(address(0), _sourceChainId, _assetId, _transferData);
    }

    /// @notice Finalizes an authenticated message delivered through either L2 interop handler.
    /// @param _interopHandler Handler that called this router's receiveMessage.
    /// @param _sourceChainId Source chain authenticated by the handler.
    /// @param _assetId Asset being transferred.
    /// @param _transferData Transfer data from the source router.
    function finalizeInteropDeposit(
        address _interopHandler,
        uint256 _sourceChainId,
        bytes32 _assetId,
        bytes calldata _transferData
    ) external payable nonReentrant {
        require(msg.sender == address(this), Unauthorized(msg.sender));
        _finalizeL2Deposit(_interopHandler, _sourceChainId, _assetId, _transferData);
    }

    function _finalizeL2Deposit(
        address _interopHandler,
        uint256 _sourceChainId,
        bytes32 _assetId,
        bytes calldata _transferData
    ) internal {
        require(_assetId != BASE_TOKEN_ASSET_ID, AssetIdNotSupported(BASE_TOKEN_ASSET_ID));
        if (_sourceChainId != L1_CHAIN_ID) {
            _checkOneWayAssetHandler(_sourceChainId, _assetId);
        }
        address vault = _getNativeTokenVaultAddr();
        address handler = assetHandlerAddress[_assetId];
        if (_interopHandler != address(0) && (handler == address(0) || handler == vault)) {
            if (handler == address(0)) {
                _setAssetHandler(_assetId, vault);
            }
            IL2NativeTokenVault(vault).bridgeMintFromInterop{value: msg.value}(
                _interopHandler,
                _sourceChainId,
                _assetId,
                _transferData
            );
        } else {
            _finalizeDeposit(_sourceChainId, _assetId, _transferData, vault);
        }

        emit DepositFinalizedAssetRouter(_sourceChainId, _assetId, _transferData);
    }

    /// @inheritdoc IAtomicRecoverable
    /// @dev Timeout-refund hook of the atomic interop flow: recognizes only `finalizeDeposit` calls and
    /// reverses their burn via the NTV, refunding the original depositor. Returns `false` for any other
    /// call so the {AtomicFlowManager} can skip non-recoverable bundle calls without reverting.
    /// See {protocol-docs/bridging.md#atomic-recovery-hook}.
    function recoverAtomicCall(
        uint256 _destChainId,
        bytes calldata _callData
    ) external onlyAtomicFlowManager nonReentrant returns (bool recovered) {
        // L2->L1 withdrawals are never revertable: `totalWithdrawalsToL1` must stay append-only.
        // See {protocol-docs/bridging.md#security-notes}.
        require(_destChainId != L1_CHAIN_ID, RecoverToL1NotSupported());
        // IMPORTANT: every calldata format this router has EVER produced for atomic-bundle calls must
        // stay recognized (and reversible) here forever. {AtomicFlowManager.claimRefund} flips the leg
        // to `Reverted` regardless of the value returned below, so if an upgraded router stopped
        // recognizing an in-flight burn's encoding, `false` would be returned, the claim would succeed
        // as a no-op, and the burned funds would be stranded permanently. A future encoding change must
        // therefore ADD a recognized format, never replace the old ones. See the per-bundle refund
        // consumption known issue in
        // protocol-docs/atomicity/security.md#known-issues-to-be-fixed-in-this-release.
        if (_callData.length < 4 || bytes4(_callData[:4]) != AssetRouterBase.finalizeDeposit.selector) {
            return false;
        }

        // Decode finalizeDeposit(sourceChainId, assetId, bridgeMintData); the source chain id is unused.
        // slither-disable-next-line unused-return
        (, bytes32 assetId, bytes memory mintData) = abi.decode(_callData[4:], (uint256, bytes32, bytes));
        // Only the asset handler that performed the burn (see {AssetRouterBase._burn}) can reverse it —
        // the mint data is in its own format — so recovery routes through the same `assetHandlerAddress`
        // lookup rather than assuming the NTV. The handler is registered by the burn itself (`_burn`
        // either found it registered or registered the NTV via `tryRegisterTokenFromBurnData`); the
        // lookup is only correct as long as the registration has not been overwritten since — see the
        // handler-rotation known issue in
        // protocol-docs/atomicity/security.md#known-issues-and-accepted-limitations and the warnings on
        // the `setAssetHandlerAddress*` entry points.
        address assetHandler = assetHandlerAddress[assetId];
        require(assetHandler != address(0), AssetHandlerDoesNotExist(assetId));
        IL2AssetHandler(assetHandler).bridgeRecoverFailedTransfer(_destChainId, assetId, mintData);
        return true;
    }

    /// @notice Refunds a timed-out atomic-interop value leg, re-crediting the destination base-token asset
    /// to the depositor.
    /// @dev Manager-gated wrapper symmetric with {bridgehubDepositBaseToken} and the same-base
    /// BaseTokenHolder path; forwards to the NTV, which dispatches through the existing failed-transfer
    /// recovery logic.
    /// @param _chainId The chain the asset was being bridged to at burn time.
    /// @param _assetId The destination base-token asset id that was burned.
    /// @param _receiver The original depositor to refund.
    /// @param _amount The amount to recover.
    function bridgehubRecoverBaseToken(
        uint256 _chainId,
        bytes32 _assetId,
        address _receiver,
        uint256 _amount
    ) external onlyAtomicFlowManager nonReentrant {
        require(_chainId != L1_CHAIN_ID, RecoverToL1NotSupported());
        // Reuse the generic failed-transfer recovery. The base-token deposit (bridgehubDepositBaseToken)
        // discarded its bridge-mint data, so reconstruct the minimal form: `bridgeRecoverFailedTransfer`
        // refunds the mint data's `originalCaller` for `amount`, and the asset is already registered on
        // this chain (it was burned from the depositor), so origin-token / erc20 metadata go unused.
        // solhint-disable-next-line func-named-parameters
        bytes memory mintData = DataEncoding.encodeBridgeMintData(_receiver, _receiver, address(0), _amount, "");
        IL2NativeTokenVault(_getNativeTokenVaultAddr()).bridgeRecoverFailedTransfer(_chainId, _assetId, mintData);
    }

    /// @inheritdoc IL2CrossChainSender
    function initiateIndirectCall(
        uint256 _chainId,
        address _originalCaller,
        uint256 _value,
        bytes calldata _data
    ) external payable onlyL2InteropCenter returns (InteropCallStarter memory interopCallStarter) {
        address ntvAddr = _getNativeTokenVaultAddr();

        L2TransactionRequestTwoBridgesInner memory request = _bridgehubDeposit({
            _chainId: _chainId,
            _originalCaller: _originalCaller,
            _value: _value,
            _data: _data,
            _nativeTokenVault: ntvAddr
        });

        // Echo the requested `interopCallValue` back so the InteropCenter's `IndirectCallValueMismatch`
        // check passes. It is always zero for an indirect call; the bridged token amount travels in the
        // `finalizeDeposit` calldata built above, not as call value.
        bytes[] memory attributes = new bytes[](1);
        attributes[0] = abi.encodeCall(IERC7786Attributes.interopCallValue, _value);

        // For an L2->L1 withdrawal the asset router on L1 lives at a different address than the common
        // L2 one, so target the known L1 asset router; the finalizeDeposit calldata is identical. The same holds
        // for a chain this chain has interop counterparts for.
        address destinationAssetRouter = request.l2Contract;
        if (_chainId == L1_CHAIN_ID) {
            destinationAssetRouter = address(L1_ASSET_ROUTER);
        } else {
            address counterpartAssetRouter = _counterpartAssetRouter(_chainId);
            if (counterpartAssetRouter != address(0)) {
                destinationAssetRouter = counterpartAssetRouter;
                // slither-disable-next-line unused-return
                (bytes32 assetId, ) = DataEncoding.decodeAssetRouterBridgehubDepositData(_data);
                _checkOneWayAssetHandler(_chainId, assetId);
            }
        }
        interopCallStarter = InteropCallStarter({
            to: InteroperableAddress.formatEvmV1(destinationAssetRouter),
            data: request.l2Calldata,
            callAttributes: attributes
        });
    }
}

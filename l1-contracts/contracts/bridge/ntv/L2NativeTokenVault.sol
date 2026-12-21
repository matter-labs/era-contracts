// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {
    L2_BRIDGEHUB_ADDR,
    L2_INTEROP_HANDLER_ADDR,
    L2_COUNTERPART_INTEROP_HANDLER_ADDR
} from "../../common/l2-helpers/L2ContractAddresses.sol";
import {IL2Bridgehub} from "../../core/bridgehub/IL2Bridgehub.sol";
import {BeaconProxy} from "@openzeppelin/contracts-v4/proxy/beacon/BeaconProxy.sol";
import {Create2} from "@openzeppelin/contracts-v4/utils/Create2.sol";
import {IBeacon} from "@openzeppelin/contracts-v4/proxy/beacon/IBeacon.sol";

import {IERC20} from "@openzeppelin/contracts-v4/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts-v4/token/ERC20/utils/SafeERC20.sol";

import {IBridgedStandardToken} from "../interfaces/IBridgedStandardToken.sol";
import {IL2AssetHandler} from "../interfaces/IL2AssetHandler.sol";
import {IL2NativeTokenVault} from "./IL2NativeTokenVault.sol";
import {NativeTokenVaultBase} from "./NativeTokenVaultBase.sol";

import {
    L2_ASSET_ROUTER_ADDR,
    L2_ASSET_TRACKER,
    L2_BASE_TOKEN_HOLDER,
    L2_BASE_TOKEN_SYSTEM_CONTRACT_ADDR,
    L2_COMPLEX_UPGRADER_ADDR
} from "../../common/l2-helpers/L2ContractInterfaces.sol";
import {DataEncoding} from "../../common/libraries/DataEncoding.sol";

import {
    AddressMismatch,
    AssetIdMismatch,
    AssetIdNotSupported,
    ChainIdMismatch,
    EmptyAddress,
    InvalidCaller,
    Unauthorized,
    NonEmptyMsgValue,
    TokensWithFeesNotSupported
} from "../../common/L1ContractErrors.sol";

import {IAssetRouterBase} from "../asset-router/IAssetRouterBase.sol";
import {TokenBridgingData, TokenMetadata} from "../../common/Messaging.sol";

/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
/// @notice The L2 vault escrowing L2-native tokens and minting/burning bridged representations. Note,
/// that it does not support any custom token logic, i.e. rebase tokens' functionality is not supported.
/// See {protocol-docs/bridging.md#native-token-vault}.
/// @dev Important: L2 contracts are not allowed to have any immutable variables or constructors. This is needed for compatibility with ZKsyncOS.
contract L2NativeTokenVault is IL2NativeTokenVault, NativeTokenVaultBase {
    using SafeERC20 for IERC20;

    /// @dev The address of the WETH token.
    /// @dev Note, that while it is a simple storage variable, the name is in capslock for the backward compatibility with
    /// the old version where it was an immutable.
    address public WETH_TOKEN;

    /// @dev The assetId of the base token.
    /// @dev Note, that while it is a simple storage variable, the name is in capslock for the backward compatibility with
    /// the old version where it was an immutable.
    bytes32 public BASE_TOKEN_ASSET_ID;

    /// @dev Chain ID of L1 for bridging reasons.
    /// @dev Note, that while it is a simple storage variable, the name is in capslock for the backward compatibility with
    /// the old version where it was an immutable.
    uint256 public L1_CHAIN_ID;

    /// @dev Deprecated slot, retained to preserve the upgradeable storage layout.
    /// Formerly `L2_LEGACY_SHARED_BRIDGE` (the L2 legacy shared bridge). No longer read or written.
    // slither-disable-next-line uninitialized-state
    address private __DEPRECATED_L2_LEGACY_SHARED_BRIDGE;

    /// @dev Deprecated slot, retained to preserve the upgradeable storage layout.
    /// Formerly `L2_TOKEN_PROXY_BYTECODE_HASH`. The EVM CREATE2 path derives the proxy bytecode
    /// directly from `BeaconProxy`, so this value is no longer read or written.
    // slither-disable-next-line uninitialized-state
    bytes32 private __DEPRECATED_L2_TOKEN_PROXY_BYTECODE_HASH;

    /// @dev The address of the base token on its origin chain
    address public BASE_TOKEN_ORIGIN_TOKEN;

    /// @dev The name of the base token.
    string public BASE_TOKEN_NAME;

    /// @dev The symbol of the base token.
    string public BASE_TOKEN_SYMBOL;

    /// @dev The decimals of the base token.
    uint256 public BASE_TOKEN_DECIMALS;

    /// @inheritdoc IL2AssetHandler
    /// @dev The mint data is forwarded verbatim from the bundle, so the refund targets the data's
    /// `originalCaller` regardless of its `remoteReceiver`. `_chainId` must be the destination chain used
    /// at burn time so `_handleBridgeFromChain` undoes the matching `_handleBridgeToChain`.
    function bridgeRecoverFailedTransfer(
        uint256 _chainId,
        bytes32 _assetId,
        bytes calldata _data
    ) external payable override requireZeroValue(msg.value) onlyAssetRouter whenNotPaused {
        // slither-disable-next-line unused-return
        (address originalCaller, , address originTokenAddress, uint256 amount, bytes memory erc20Data) = DataEncoding
            .decodeBridgeMintData(_data);
        bool isNative = originChainId[_assetId] == block.chainid;
        _disburseFailedTransfer({
            _chainId: _chainId,
            _assetId: _assetId,
            _receiver: originalCaller,
            _amount: amount,
            _isNative: isNative,
            _originToken: originTokenAddress,
            _erc20Data: erc20Data
        });
        emit BridgeRecoverFailedTransfer(_chainId, _assetId, originalCaller, amount);
    }

    function _validateInteropMint(
        address _interopHandler,
        address _senderAddress,
        uint256 _chainId
    ) internal view override {
        address counterpart = IL2Bridgehub(L2_BRIDGEHUB_ADDR).interopCounterparts(_chainId).assetRouter;
        bool hasCounterpart = counterpart != address(0);
        address expected = hasCounterpart && _chainId != L1_CHAIN_ID
            ? L2_COUNTERPART_INTEROP_HANDLER_ADDR
            : L2_INTEROP_HANDLER_ADDR;
        require(_interopHandler == expected, InvalidCaller(_interopHandler));
        require(
            hasCounterpart
                ? _senderAddress == counterpart
                : _chainId != L1_CHAIN_ID && _senderAddress == L2_ASSET_ROUTER_ADDR,
            Unauthorized(_senderAddress)
        );
    }

    /// @dev Only allows calls from the complex upgrader contract on L2.
    modifier onlyUpgrader() {
        if (msg.sender != L2_COMPLEX_UPGRADER_ADDR) {
            revert InvalidCaller(msg.sender);
        }
        _;
    }

    /// @notice Initializes the contract.
    /// @dev This function is used to initialize the contract with the initial values.
    /// @param _l1ChainId The chain id of L1.
    /// @param _aliasedOwner The address of the owner of the contract.
    /// @param _bridgedTokenBeacon The address of the L2 token beacon for legacy chains.
    /// @param _wethToken The address of the L2 weth token.
    /// @param _baseTokenBridgingData The bridging data of the base token.
    /// @param _baseTokenMetadata The metadata of the base token.
    function initL2(
        uint256 _l1ChainId,
        address _aliasedOwner,
        address _bridgedTokenBeacon,
        address _wethToken,
        TokenBridgingData calldata _baseTokenBridgingData,
        TokenMetadata calldata _baseTokenMetadata
    ) public reentrancyGuardInitializer onlyUpgrader {
        _disableInitializers();
        // solhint-disable-next-line func-named-parameters
        updateL2(_l1ChainId, _aliasedOwner, _wethToken, _baseTokenBridgingData, _baseTokenMetadata);
        if (_bridgedTokenBeacon == address(0)) {
            revert EmptyAddress();
        }
        bridgedTokenBeacon = IBeacon(_bridgedTokenBeacon);
        emit L2TokenBeaconUpdated(address(bridgedTokenBeacon), keccak256(type(BeaconProxy).runtimeCode));
    }

    /// @notice Registers the base token in the L2AssetTracker during genesis deployment, if needed.
    function registerBaseTokenIfNeeded() external onlyUpgrader {
        if (L2_ASSET_TRACKER.isAssetRegistered(BASE_TOKEN_ASSET_ID)) {
            return;
        }
        L2_ASSET_TRACKER.registerNewTokenIfNeeded(BASE_TOKEN_ASSET_ID, originChainId[BASE_TOKEN_ASSET_ID]);
    }

    /// @notice Updates the contract.
    /// @dev This function is used to initialize the new implementation of L2NativeTokenVault on existing chains during
    /// the upgrade.
    /// @param _l1ChainId The chain id of L1.
    /// @param _aliasedOwner The expected owner. If the current owner is different (e.g. a temporary
    ///        multisig on a chain that predates decentralized governance), it will be reset.
    /// @param _wethToken The address of the WETH token.
    /// @param _baseTokenBridgingData The bridging data of the base token.
    /// @param _baseTokenMetadata The metadata of the base token.
    function updateL2(
        uint256 _l1ChainId,
        address _aliasedOwner,
        address _wethToken,
        TokenBridgingData calldata _baseTokenBridgingData,
        TokenMetadata calldata _baseTokenMetadata
    ) public onlyUpgrader {
        // Ensure _wethToken is not zero address to maintain WETH security guards
        require(_wethToken != address(0), EmptyAddress());

        // Prevent changing WETH_TOKEN if already set to a different non-zero value
        require(WETH_TOKEN == address(0) || WETH_TOKEN == _wethToken, AddressMismatch(_wethToken, WETH_TOKEN));

        // Prevent changing L1_CHAIN_ID if already set to a different value
        require(L1_CHAIN_ID == 0 || L1_CHAIN_ID == _l1ChainId, ChainIdMismatch());

        // Freeze BASE_TOKEN_ASSET_ID once set (mirrors the WETH_TOKEN / L1_CHAIN_ID guards above): a change
        // would strand in-flight bundles whose snapshotted destinationBaseTokenAssetId no longer matches.
        require(
            BASE_TOKEN_ASSET_ID == bytes32(0) || BASE_TOKEN_ASSET_ID == _baseTokenBridgingData.assetId,
            AssetIdMismatch(BASE_TOKEN_ASSET_ID, _baseTokenBridgingData.assetId)
        );

        WETH_TOKEN = _wethToken;
        BASE_TOKEN_ASSET_ID = _baseTokenBridgingData.assetId;
        L1_CHAIN_ID = _l1ChainId;
        BASE_TOKEN_ORIGIN_TOKEN = _baseTokenBridgingData.originToken;
        BASE_TOKEN_NAME = _baseTokenMetadata.name;
        BASE_TOKEN_SYMBOL = _baseTokenMetadata.symbol;
        BASE_TOKEN_DECIMALS = _baseTokenMetadata.decimals;

        tokenAddress[_baseTokenBridgingData.assetId] = L2_BASE_TOKEN_SYSTEM_CONTRACT_ADDR;
        assetId[L2_BASE_TOKEN_SYSTEM_CONTRACT_ADDR] = _baseTokenBridgingData.assetId;
        originChainId[_baseTokenBridgingData.assetId] = _baseTokenBridgingData.originChainId;

        // Ensure the owner matches the expected governance.
        if (owner() != _aliasedOwner) {
            require(_aliasedOwner != address(0), EmptyAddress());
            _transferOwnership(_aliasedOwner);
        }
    }

    /// @dev Records the token in the L2AssetTracker (total-supply / outbound bookkeeping).
    function _registerTokenInAssetTracker(bytes32 _assetId, uint256 _originChainId) internal override {
        L2_ASSET_TRACKER.registerNewTokenIfNeeded(_assetId, _originChainId);
    }

    /// @notice Deploys the beacon proxy for the L2 token using the EVM CREATE2 opcode.
    /// @param _salt The salt used for beacon proxy deployment of L2 bridged token.
    /// @return proxy The beacon proxy, i.e. L2 bridged token.
    function _deployBeaconProxy(
        bytes32 _salt,
        uint256 /* _tokenOriginChainId */
    ) internal virtual override returns (BeaconProxy proxy) {
        address proxyAddress = Create2.deploy(
            0,
            _salt,
            abi.encodePacked(type(BeaconProxy).creationCode, abi.encode(bridgedTokenBeacon, ""))
        );
        return BeaconProxy(payable(proxyAddress));
    }

    function _withdrawFunds(bytes32 _assetId, address _to, address _token, uint256 _amount) internal override {
        require(_assetId != BASE_TOKEN_ASSET_ID, AssetIdNotSupported(BASE_TOKEN_ASSET_ID));
        IERC20(_token).safeTransfer(_to, _amount);
    }

    /// @dev The base token is escrowed off-vault (in `BaseTokenHolder`) at burn time, so the native/bridged
    /// disbursement branches cannot recover it; return the escrow instead — the inverse of
    /// `burnAndStartBridging`. `_chainId` is the original bridge-out destination.
    function _disburseFailedTransfer(
        uint256 _chainId,
        bytes32 _assetId,
        address _receiver,
        uint256 _amount,
        bool _isNative,
        address _originToken,
        bytes memory _erc20Data
    ) internal override {
        L2_ASSET_TRACKER.assertRecoveryIsAccountingNeutral(_assetId, _chainId);
        if (_assetId == BASE_TOKEN_ASSET_ID) {
            L2_BASE_TOKEN_HOLDER.recoverBaseToken(_receiver, _amount, _chainId);
            return;
        }
        super._disburseFailedTransfer({
            _chainId: _chainId,
            _assetId: _assetId,
            _receiver: _receiver,
            _amount: _amount,
            _isNative: _isNative,
            _originToken: _originToken,
            _erc20Data: _erc20Data
        });
    }

    /*//////////////////////////////////////////////////////////////
                            INTERNAL & HELPER FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    /// @dev Returns the L2 asset router for internal use.
    function _getAssetRouter() internal view virtual override returns (IAssetRouterBase) {
        return IAssetRouterBase(L2_ASSET_ROUTER_ADDR);
    }

    /// @dev Returns the L1 chain ID for internal use.
    function _getL1ChainId() internal view override returns (uint256) {
        return L1_CHAIN_ID;
    }

    /// @dev Returns the base token asset ID for internal use.
    function _getBaseTokenAssetId() internal view override returns (bytes32) {
        return BASE_TOKEN_ASSET_ID;
    }

    /// @dev Returns the WETH token address for internal use.
    function _getWethToken() internal view override returns (address) {
        return WETH_TOKEN;
    }

    /// @inheritdoc NativeTokenVaultBase
    /// @dev EVM CREATE2 derivation over the BeaconProxy creation code and the current beacon.
    function calculateCreate2TokenAddress(
        uint256 _tokenOriginChainId,
        address _nonNativeToken
    ) public view virtual override returns (address) {
        bytes32 salt = _getCreate2Salt(_tokenOriginChainId, _nonNativeToken);
        return
            Create2.computeAddress(
                salt,
                keccak256(abi.encodePacked(type(BeaconProxy).creationCode, abi.encode(bridgedTokenBeacon, "")))
            );
    }

    /// @notice Calculates the salt for the Create2 deployment of the L2 token.
    /// @dev For L1-origin tokens the salt is the plain L1 token address, keeping legacy bridged-token
    /// addresses stable.
    function _getCreate2Salt(
        uint256 _tokenOriginChainId,
        address _l1Token
    ) internal view override returns (bytes32 salt) {
        salt = _tokenOriginChainId == L1_CHAIN_ID
            ? bytes32(uint256(uint160(_l1Token)))
            : keccak256(abi.encode(_tokenOriginChainId, _l1Token));
    }

    /// @dev The base vault escrows a token native to this chain and burns a bridged one. Toward a writer source the
    /// asset tracker may answer that a bridged token is locked here instead.
    /// See {protocol-docs/interop.md#one-way-bundles-with-a-writer-source}.
    function _getTokenAndBridgeToChain(
        bool _isBridgedToken,
        address _tokenAddress,
        uint256 _depositAmount,
        uint256 _chainId,
        bytes32 _assetId,
        address _originalCaller
    ) internal override {
        if (!_isBridgedToken || _assetId == BASE_TOKEN_ASSET_ID) {
            super._getTokenAndBridgeToChain({
                _isBridgedToken: _isBridgedToken,
                _tokenAddress: _tokenAddress,
                _depositAmount: _depositAmount,
                _chainId: _chainId,
                _assetId: _assetId,
                _originalCaller: _originalCaller
            });
            return;
        }
        bool isLocked = L2_ASSET_TRACKER.handleInitiateBridgingOnL2(
            _chainId,
            _assetId,
            _depositAmount,
            originChainId[_assetId]
        );
        require(msg.value == 0, NonEmptyMsgValue());
        if (isLocked) {
            uint256 depositedAmount = _depositFunds(_originalCaller, IERC20(_tokenAddress), _depositAmount);
            require(depositedAmount == _depositAmount, TokensWithFeesNotSupported());
        } else {
            IBridgedStandardToken(_tokenAddress).bridgeBurn(_originalCaller, _depositAmount);
        }
    }

    /// @dev The base vault releases a token native to this chain and mints a bridged one. From a writer source the
    /// asset tracker may answer that a bridged token is released from this vault instead.
    /// See {protocol-docs/interop.md#one-way-bundles-with-a-writer-source}.
    function _bridgeMintToken(
        uint256 _chainId,
        bytes32 _assetId,
        bytes calldata _data
    ) internal override returns (address receiver, uint256 amount) {
        address token = tokenAddress[_assetId];
        // A token this vault never registered was never locked here, so the tracker never answers that it is
        // released, and the base mints it.
        if (token == address(0) || originChainId[_assetId] == block.chainid) {
            return super._bridgeMintToken(_chainId, _assetId, _data);
        }
        // slither-disable-next-line unused-return
        (, receiver, , amount, ) = DataEncoding.decodeBridgeMintData(_data);
        bool isReleased = L2_ASSET_TRACKER.handleFinalizeBridgingOnL2({
            _fromChainId: _chainId,
            _assetId: _assetId,
            _amount: amount,
            _tokenOriginChainId: originChainId[_assetId],
            _tokenAddress: token
        });
        if (isReleased) {
            _withdrawFunds(_assetId, receiver, token, amount);
        } else {
            IBridgedStandardToken(token).bridgeMint(receiver, amount);
        }
    }

    function _handleBridgeToChain(uint256 _chainid, bytes32 _assetId, uint256 _amount) internal virtual override {
        // GW->L2 txs are not allowed and GW-bound transactions go through L1, so no GW-specific
        // handling is needed here (same for `_handleBridgeFromChain` below).
        // A token native to this chain is escrowed whether it is locked for a writer source or not.
        // slither-disable-next-line unused-return
        L2_ASSET_TRACKER.handleInitiateBridgingOnL2(_chainid, _assetId, _amount, originChainId[_assetId]);
    }

    function _handleBridgeFromChain(uint256 _chainId, bytes32 _assetId, uint256 _amount) internal virtual override {
        // A token native to this chain is released whether it was locked for a writer source or not.
        // slither-disable-next-line unused-return
        L2_ASSET_TRACKER.handleFinalizeBridgingOnL2({
            _fromChainId: _chainId,
            _assetId: _assetId,
            _amount: _amount,
            _tokenOriginChainId: originChainId[_assetId],
            _tokenAddress: tokenAddress[_assetId]
        });
    }

    /*//////////////////////////////////////////////////////////////
                            LEGACY FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    /// @notice Calculates L2 wrapped token address corresponding to L1 token counterpart.
    /// @param _l1Token The address of token on L1.
    /// @return expectedToken The address of token on L2.
    function l2TokenAddress(address _l1Token) public view returns (address expectedToken) {
        bytes32 expectedAssetId = DataEncoding.encodeNTVAssetId(L1_CHAIN_ID, _l1Token);
        expectedToken = tokenAddress[expectedAssetId];
    }

    function _getOriginTokenFromAddress(address _token) internal view override returns (address) {
        if (_token == L2_BASE_TOKEN_SYSTEM_CONTRACT_ADDR) {
            return BASE_TOKEN_ORIGIN_TOKEN;
        }
        return super._getOriginTokenFromAddress(_token);
    }

    function _getERC20GettersInner(
        address _token,
        uint256 _originChainId
    ) internal view virtual override returns (bytes memory) {
        if (_token == L2_BASE_TOKEN_SYSTEM_CONTRACT_ADDR) {
            bytes memory name = abi.encode(BASE_TOKEN_NAME);
            bytes memory symbol = abi.encode(BASE_TOKEN_SYMBOL);
            bytes memory decimals = abi.encode(uint8(BASE_TOKEN_DECIMALS));
            return
                DataEncoding.encodeTokenData({
                    _chainId: _originChainId,
                    _name: name,
                    _symbol: symbol,
                    _decimals: decimals
                });
        }
        return super._getERC20GettersInner(_token, _originChainId);
    }
}

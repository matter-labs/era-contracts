// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable-v4/access/Ownable2StepUpgradeable.sol";
import {StorageSlot} from "@openzeppelin/contracts-v4/utils/StorageSlot.sol";

import {IChainRegistrationSender} from "./IChainRegistrationSender.sol";
import {ReentrancyGuard} from "../../common/ReentrancyGuard.sol";
import {IL1CrossChainSender} from "../../bridge/interfaces/IL1CrossChainSender.sol";
import {IProxyUpgradeInitializable} from "../../upgrades/registry/IUpgradeInit.sol";

import {IBridgehubBase, L2TransactionRequestTwoBridgesInner} from "../bridgehub/IBridgehubBase.sol";
import {IMailbox} from "../../state-transition/chain-interfaces/IMailbox.sol";
import {IGetters} from "../../state-transition/chain-interfaces/IGetters.sol";
import {IL1MessageRoot} from "../message-root/IL1MessageRoot.sol";
import {IMessageRootBase} from "../message-root/IMessageRoot.sol";
import {IOwnable} from "../../common/interfaces/IOwnable.sol";

import {L2_BRIDGEHUB_ADDR, L2_INTEROP_ROOT_STORAGE_ADDR} from "../../common/l2-helpers/L2ContractAddresses.sol";
import {
    ERC1967_ADMIN_SLOT,
    TWO_BRIDGES_MAGIC_VALUE,
    ZKSYNC_OS_MULTI_PROOF_VERIFICATION_TYPE
} from "../../common/Config.sol";
import {SEMVER_MINOR_OFFSET} from "../../common/libraries/SemVer.sol";

import {NotMultiProofMode, Unauthorized, UnsupportedEncodingVersion} from "../../common/L1ContractErrors.sol";
import {
    ChainHasNoBatchesInMessageRoot,
    InteropAlreadyEnabled,
    InteropCannotBeDisabled,
    InteropNotEnabled,
    InteropPeerAlreadyAllowed,
    InteropPeerNotAllowed,
    InvalidInteropPeer,
    NoEthAllowed,
    SecondProofSystemNotRequired,
    UnknownChainFeature,
    ZKChainNotRegistered
} from "../bridgehub/L1BridgehubErrors.sol";
import {IL2Bridgehub} from "../bridgehub/IL2Bridgehub.sol";
import {IL2InteropRootStorage} from "../../interop/IL2InteropRootStorage.sol";
import {
    InteropRootSourceAlreadyAssigned,
    InteropRootSourceNotAssigned,
    InteropRootWritersCannotBeDisabled,
    InteropRootWritersNotEnabled,
    InteropRootWritersNotSupported,
    InvalidInteropRootSource
} from "../../interop/InteropErrors.sol";
import {
    INTEROP_FEATURE,
    INTEROP_ROOT_WRITERS_FEATURE,
    INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE
} from "./ChainFeatures.sol";

/// @dev The encoding version of `bridgehubDeposit` data that re-sends the registration of an allowed pair.
/// The retired version `0x01` registered any pair without consent.
bytes1 constant CHAIN_REGISTRATION_SENDER_RESUBMISSION_ENCODING_VERSION = 0x02;

/// @dev The first protocol version, v0.36.0, whose `L2Bridgehub` has `setChainFeatureEnabled` and whose
/// `L2InteropRootStorage` has the interop root writers.
uint256 constant INTEROP_ROOT_WRITERS_MIN_PROTOCOL_VERSION = 36 << SEMVER_MINOR_OFFSET;

/// @author Matter Labs
/// @custom:security-contact security@matterlabs.dev
/// @notice Registers chains on other chains' L2 Bridgehubs to enable interop between them, for the pairs
/// the chain admins whitelisted, holds each chain's features and pushes its interop root writers to its own
/// `L2InteropRootStorage`. See {protocol-docs/interop-gating.md#interop-peer-whitelist},
/// {protocol-docs/chain-features.md} and {protocol-docs/interop.md#interop-root-writers}.
contract ChainRegistrationSender is
    IChainRegistrationSender,
    IL1CrossChainSender,
    IProxyUpgradeInitializable,
    ReentrancyGuard,
    Ownable2StepUpgradeable
{
    IBridgehubBase public immutable BRIDGE_HUB;

    IL1MessageRoot public immutable MESSAGE_ROOT;

    /// @dev Written by the retired consent-free registration and read by nothing.
    mapping(uint256 chainToBeRegistered => mapping(uint256 chainRegisteredOn => bool isRegistered))
        internal __DEPRECATED_chainRegisteredOnChain;

    /// @inheritdoc IChainRegistrationSender
    mapping(uint256 chainId => mapping(uint256 peerChainId => bool allowed)) public interopPeerAllowed;

    /// @inheritdoc IChainRegistrationSender
    mapping(uint256 chainId => mapping(bytes32 feature => bool enabled)) public isChainFeatureEnabled;

    /// @inheritdoc IChainRegistrationSender
    mapping(uint256 chainId => mapping(uint256 sourceChainId => address writer)) public interopRootWriter;

    /// @inheritdoc IChainRegistrationSender
    mapping(uint256 sourceChainId => uint256 assignedChainId) public sourceChainsAssignedChain;

    /// @notice Checks that the message sender is the bridgehub.
    modifier onlyBridgehub() {
        if (msg.sender != address(BRIDGE_HUB)) {
            revert Unauthorized(msg.sender);
        }
        _;
    }

    /// @dev Contract is expected to be used as proxy implementation on L1.
    /// @notice to avoid parity hack
    constructor(IBridgehubBase _bridgehub, IL1MessageRoot _messageRoot) reentrancyGuardInitializer {
        _disableInitializers();
        BRIDGE_HUB = _bridgehub;
        MESSAGE_ROOT = _messageRoot;
    }

    /// @notice Used to initialize the contract.
    /// @dev Also deployed on L2 as a system contract; there the owner and related functions are unused.
    /// @param _owner the owner of the contract
    function initialize(address _owner) external reentrancyGuardInitializer {
        _transferOwnership(_owner);
    }

    /// @inheritdoc IProxyUpgradeInitializable
    /// @dev Copies the interop flags that the `L1MessageRoot` kept before v0.36.0, once; a later call changes nothing.
    /// See {protocol-docs/chain-features.md#upgrading-to-v0360}.
    /// @dev Only the proxy admin, i.e. through `upgradeToAndCall`: a sender deployed after the upgrade is at version 0.
    function initializeUpgrade() external {
        require(msg.sender == StorageSlot.getAddressSlot(ERC1967_ADMIN_SLOT).value, Unauthorized(msg.sender));
        if (_getInitializedVersion() < 2) {
            _copyLegacyInteropFlags();
        }
    }

    function _copyLegacyInteropFlags() private reinitializer(2) {
        uint256[] memory chainIds = BRIDGE_HUB.getAllZKChainChainIDs();
        uint256 chainIdsLength = chainIds.length;
        for (uint256 i = 0; i < chainIdsLength; ++i) {
            uint256 chainId = chainIds[i];
            if (MESSAGE_ROOT.__DEPRECATED_interopEnabled(chainId)) {
                isChainFeatureEnabled[chainId][INTEROP_FEATURE] = true;
                emit ChainFeatureSet(chainId, INTEROP_FEATURE, true);
            }
        }
    }

    /// @inheritdoc IChainRegistrationSender
    function allowInteropPeer(uint256 _chainId, uint256 _peerChainId) external nonReentrant {
        address zkChain = BRIDGE_HUB.getZKChain(_chainId);
        require(zkChain != address(0), ZKChainNotRegistered());
        require(msg.sender == IGetters(zkChain).getAdmin(), Unauthorized(msg.sender));
        _checkPeerPair(_chainId, _peerChainId);
        require(BRIDGE_HUB.getZKChain(_peerChainId) != address(0), ZKChainNotRegistered());
        require(!interopPeerAllowed[_chainId][_peerChainId], InteropPeerAlreadyAllowed(_chainId, _peerChainId));
        require(isChainFeatureEnabled[_chainId][INTEROP_FEATURE], InteropNotEnabled(_chainId));
        require(isChainFeatureEnabled[_peerChainId][INTEROP_FEATURE], InteropNotEnabled(_peerChainId));

        interopPeerAllowed[_chainId][_peerChainId] = true;
        emit InteropPeerAllowed(_chainId, _peerChainId);

        // slither-disable-next-line unused-return
        IMailbox(zkChain).requestL2ServiceTransaction(L2_BRIDGEHUB_ADDR, _getL2RegistrationCalldata(_peerChainId));
    }

    /// @inheritdoc IChainRegistrationSender
    function setChainFeatureEnabled(uint256 _chainId, bytes32 _feature, bool _enabled) external nonReentrant {
        if (
            _feature != INTEROP_FEATURE &&
            _feature != INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE &&
            _feature != INTEROP_ROOT_WRITERS_FEATURE
        ) {
            revert UnknownChainFeature(_feature);
        }
        require(msg.sender == IOwnable(address(BRIDGE_HUB)).owner(), Unauthorized(msg.sender));
        address zkChain = BRIDGE_HUB.getZKChain(_chainId);
        require(zkChain != address(0), ZKChainNotRegistered());

        if (_feature == INTEROP_FEATURE) {
            require(_enabled, InteropCannotBeDisabled(_chainId));
            require(!isChainFeatureEnabled[_chainId][INTEROP_FEATURE], InteropAlreadyEnabled(_chainId));
            _checkInteropPreconditions(_chainId, zkChain);
        } else if (_feature == INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE) {
            require(!isChainFeatureEnabled[_chainId][INTEROP_FEATURE], InteropAlreadyEnabled(_chainId));
        } else {
            require(_enabled, InteropRootWritersCannotBeDisabled());
            _requireInteropRootWritersSupported(_chainId, zkChain);
        }
        isChainFeatureEnabled[_chainId][_feature] = _enabled;
        emit ChainFeatureSet(_chainId, _feature, _enabled);

        if (_feature == INTEROP_ROOT_WRITERS_FEATURE) {
            // slither-disable-next-line unused-return
            IMailbox(zkChain).requestL2ServiceTransaction(
                L2_BRIDGEHUB_ADDR,
                abi.encodeCall(IL2Bridgehub.setChainFeatureEnabled, (INTEROP_ROOT_WRITERS_FEATURE, true))
            );
        }
    }

    /// @inheritdoc IChainRegistrationSender
    function setInteropRootWriter(uint256 _chainId, uint256 _sourceChainId, address _writer) external nonReentrant {
        address zkChain = BRIDGE_HUB.getZKChain(_chainId);
        require(zkChain != address(0), ZKChainNotRegistered());
        // The L2 refuses the chain as its own source, so the service transaction would always fail.
        require(_sourceChainId != _chainId, InvalidInteropRootSource(_sourceChainId));
        require(msg.sender == IGetters(zkChain).getAdmin(), Unauthorized(msg.sender));
        require(isChainFeatureEnabled[_chainId][INTEROP_ROOT_WRITERS_FEATURE], InteropRootWritersNotEnabled());
        require(
            sourceChainsAssignedChain[_sourceChainId] == _chainId,
            InteropRootSourceNotAssigned(_chainId, _sourceChainId)
        );
        _requireInteropRootWritersSupported(_chainId, zkChain);

        interopRootWriter[_chainId][_sourceChainId] = _writer;
        emit InteropRootWriterSet(_chainId, _sourceChainId, _writer);

        // slither-disable-next-line unused-return
        IMailbox(zkChain).requestL2ServiceTransaction(
            L2_INTEROP_ROOT_STORAGE_ADDR,
            abi.encodeCall(IL2InteropRootStorage.setInteropRootWriter, (_sourceChainId, _writer))
        );
    }

    /// @inheritdoc IChainRegistrationSender
    function assignInteropRootSource(uint256 _sourceChainId, uint256 _chainId) external {
        _requireEcosystemAuthority();
        require(BRIDGE_HUB.getZKChain(_chainId) != address(0), ZKChainNotRegistered());
        // The roots of L1 and of every ZK chain reach a chain through its settlement layer, never through a writer.
        // The Bridgehub registers no chain under an assigned source id afterwards.
        require(
            _sourceChainId != block.chainid && BRIDGE_HUB.getZKChain(_sourceChainId) == address(0),
            InvalidInteropRootSource(_sourceChainId)
        );
        uint256 assignedTo = sourceChainsAssignedChain[_sourceChainId];
        require(assignedTo == 0, InteropRootSourceAlreadyAssigned(_sourceChainId, assignedTo));

        sourceChainsAssignedChain[_sourceChainId] = _chainId;
        emit InteropRootSourceAssigned(_sourceChainId, _chainId);
    }

    /// @inheritdoc IChainRegistrationSender
    // The call to the ZK chain precedes the next pair's write; the function is `nonReentrant`.
    // slither-disable-next-line reentrancy-no-eth
    function deregisterInteropPairs(
        uint256 _chainRegisteredOn,
        uint256[] calldata _chainsToDeregister
    ) external nonReentrant {
        address zkChain = BRIDGE_HUB.getZKChain(_chainRegisteredOn);
        require(zkChain != address(0), ZKChainNotRegistered());
        require(msg.sender == owner() || msg.sender == IGetters(zkChain).getAdmin(), Unauthorized(msg.sender));
        uint256 chainsLength = _chainsToDeregister.length;
        for (uint256 i = 0; i < chainsLength; ++i) {
            uint256 chainToDeregister = _chainsToDeregister[i];
            _checkPeerPair(_chainRegisteredOn, chainToDeregister);

            delete interopPeerAllowed[_chainRegisteredOn][chainToDeregister];
            emit InteropPairDeregistered(_chainRegisteredOn, chainToDeregister);
            // slither-disable-next-line unused-return
            IMailbox(zkChain).requestL2ServiceTransaction(
                L2_BRIDGEHUB_ADDR,
                abi.encodeCall(IL2Bridgehub.deregisterChainForInterop, (chainToDeregister))
            );
        }
    }

    /// @inheritdoc IL1CrossChainSender
    /// @dev Re-sends the registration of an allowed pair via a normal deposit: anyone can trigger it
    /// (via the Bridgehub), but the caller provides the base tokens.
    // slither-disable-next-line locked-ether
    function bridgehubDeposit(
        uint256 _chainRegisteredOn,
        address,
        uint256,
        bytes calldata _data
    ) external payable virtual override onlyBridgehub returns (L2TransactionRequestTwoBridgesInner memory request) {
        if (msg.value != 0) {
            revert NoEthAllowed();
        }
        bytes1 encodingVersion = _data[0];
        if (encodingVersion != CHAIN_REGISTRATION_SENDER_RESUBMISSION_ENCODING_VERSION) {
            revert UnsupportedEncodingVersion();
        }

        uint256 peerChainId = abi.decode(_data[1:], (uint256));
        require(
            interopPeerAllowed[_chainRegisteredOn][peerChainId],
            InteropPeerNotAllowed(_chainRegisteredOn, peerChainId)
        );

        request = L2TransactionRequestTwoBridgesInner({
            magicValue: TWO_BRIDGES_MAGIC_VALUE,
            l2Contract: L2_BRIDGEHUB_ADDR,
            l2Calldata: _getL2RegistrationCalldata(peerChainId),
            factoryDeps: new bytes[](0),
            // `txDataHash` exists so token bridges can recover funds after a failed L2 leg; nothing
            // to recover here, so `bytes32(0)` is fine.
            txDataHash: bytes32(0)
        });
    }

    /// @notice Returns the L2 Bridgehub calldata allowing interop with `_peerChainId`.
    /// @dev Also enforces the atomic-interop timeout precondition: the peer must already have at least
    /// one batch inside this layer's message root. See {protocol-docs/chain-lifecycle.md#interop-registration-chainregistrationsender}.
    /// @param _peerChainId The chain to register.
    function _getL2RegistrationCalldata(uint256 _peerChainId) internal view returns (bytes memory) {
        bytes32 baseTokenAssetId = BRIDGE_HUB.baseTokenAssetId(_peerChainId);
        if (baseTokenAssetId == bytes32(0)) {
            revert ZKChainNotRegistered();
        }
        if (IMessageRootBase(address(MESSAGE_ROOT)).chainTreeLeafCount(_peerChainId) == 0) {
            revert ChainHasNoBatchesInMessageRoot(_peerChainId);
        }
        return abi.encodeCall(IL2Bridgehub.allowInteropPeer, (_peerChainId, baseTokenAssetId));
    }

    /// @notice Reverts unless the chain permanently requires its second proof system in multi-proof mode,
    /// unless it has the waiver.
    /// See {protocol-docs/interop-gating.md#enabling-interop}.
    /// @param _chainId The chain.
    /// @param _zkChain The chain's diamond proxy.
    function _checkInteropPreconditions(uint256 _chainId, address _zkChain) internal view {
        if (!isChainFeatureEnabled[_chainId][INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE]) {
            require(IGetters(_zkChain).isSecondProofSystemRequired(), SecondProofSystemNotRequired(_chainId));
            uint256 proofMode = IGetters(_zkChain).getProofMode();
            require(proofMode == ZKSYNC_OS_MULTI_PROOF_VERIFICATION_TYPE, NotMultiProofMode(proofMode));
        }
    }

    /// @notice Reverts unless the chain runs a protocol version whose L2 has the interop root writers.
    /// @param _chainId The chain.
    /// @param _zkChain The chain's diamond proxy.
    function _requireInteropRootWritersSupported(uint256 _chainId, address _zkChain) internal view {
        // The chain's L2 runs its upgrade transaction before any later service transaction, so a chain that reports
        // the version already has the setters on L2.
        uint256 protocolVersion = IGetters(_zkChain).getProtocolVersion();
        require(
            protocolVersion >= INTEROP_ROOT_WRITERS_MIN_PROTOCOL_VERSION,
            InteropRootWritersNotSupported(_chainId, protocolVersion)
        );
    }

    /// @notice Rejects pairs whose L2 Bridgehub entry must never change: the chain itself, L1, and a chain
    /// settling on the chain, which the chain's L2 Bridgehub registered as a settlement layer.
    /// @param _chainId The chain whose L2 Bridgehub is written.
    /// @param _peerChainId The chain whose entry is written.
    function _checkPeerPair(uint256 _chainId, uint256 _peerChainId) internal view {
        if (
            _peerChainId == _chainId ||
            _peerChainId == block.chainid ||
            BRIDGE_HUB.settlementLayer(_peerChainId) == _chainId
        ) {
            revert InvalidInteropPeer(_chainId, _peerChainId);
        }
    }

    /// @dev Only the owner and the Bridgehub admin decide what the ecosystem as a whole depends on.
    function _requireEcosystemAuthority() internal view {
        require(msg.sender == owner() || msg.sender == BRIDGE_HUB.admin(), Unauthorized(msg.sender));
    }

    /// @inheritdoc IL1CrossChainSender
    /// @dev No-op: failed L1->L2 transactions need no recovery here.
    function bridgehubConfirmL2Transaction(uint256 _chainId, bytes32 _txDataHash, bytes32 _txHash) external override {}
}

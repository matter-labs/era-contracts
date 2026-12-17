// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {
    ITransparentUpgradeableProxy,
    TransparentUpgradeableProxy
} from "@openzeppelin/contracts-v4/proxy/transparent/TransparentUpgradeableProxy.sol";

import {ChainRegistrationSender} from "contracts/core/chain-registration/ChainRegistrationSender.sol";
import {IChainRegistrationSender} from "contracts/core/chain-registration/IChainRegistrationSender.sol";
import {
    INTEROP_FEATURE,
    INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE
} from "contracts/core/chain-registration/ChainFeatures.sol";
import {IBridgehubBase} from "contracts/core/bridgehub/IBridgehubBase.sol";
import {IL1MessageRoot} from "contracts/core/message-root/IL1MessageRoot.sol";
import {IAdmin} from "contracts/state-transition/chain-interfaces/IAdmin.sol";
import {IGetters} from "contracts/state-transition/chain-interfaces/IGetters.sol";
import {IMailbox} from "contracts/state-transition/chain-interfaces/IMailbox.sol";
import {IOwnable} from "contracts/common/interfaces/IOwnable.sol";
import {IProxyUpgradeInitializable} from "contracts/upgrades/registry/IUpgradeInit.sol";
import {RollupDAManager} from "contracts/state-transition/data-availability/RollupDAManager.sol";
import {
    INTEROP_PUBLISHING_DA_MIN_PROTOCOL_MINOR_VERSION,
    L2DACommitmentScheme,
    ZKSYNC_OS_MULTI_PROOF_VERIFICATION_TYPE,
    ZKSYNC_OS_PLONK_VERIFICATION_TYPE
} from "contracts/common/Config.sol";
import {NotMultiProofMode, Unauthorized} from "contracts/common/L1ContractErrors.sol";
import {
    DAValidatorPairNotAllowed,
    InteropAlreadyEnabled,
    InteropCannotBeDisabled,
    ProtocolVersionTooLowForInterop,
    SecondProofSystemNotRequired,
    UnknownChainFeature,
    ZKChainNotRegistered
} from "contracts/core/bridgehub/L1BridgehubErrors.sol";

/// @notice The chain features of `ChainRegistrationSender` alone. The Bridgehub, the message root and the chains are
/// mocked to isolate the feature rules; the end-to-end flow with real contracts is in `EnableInterop.t.sol`.
/// See {docs/chain-features.md}.
contract ChainRegistrationSenderFeaturesUnitTest is Test {
    uint256 internal constant CHAIN_ID = 271;
    uint256 internal constant OTHER_CHAIN_ID = 272;
    uint256 internal constant UNREGISTERED_CHAIN_ID = 123456;
    address internal bridgehub;
    address internal messageRoot;
    address internal chain;
    address internal otherChain;
    address internal proxyAdmin;
    address internal governance;
    address internal ecosystemAdmin;
    ChainRegistrationSender internal sender;

    function setUp() public {
        bridgehub = makeAddr("bridgehub");
        messageRoot = makeAddr("messageRoot");
        chain = makeAddr("chain");
        otherChain = makeAddr("otherChain");
        proxyAdmin = makeAddr("proxyAdmin");
        governance = makeAddr("governance");
        ecosystemAdmin = makeAddr("ecosystemAdmin");

        sender = ChainRegistrationSender(
            address(
                new TransparentUpgradeableProxy(
                    address(new ChainRegistrationSender(IBridgehubBase(bridgehub), IL1MessageRoot(messageRoot))),
                    proxyAdmin,
                    abi.encodeCall(ChainRegistrationSender.initialize, (makeAddr("senderOwner")))
                )
            )
        );

        // Two registered chains on the current version, without interop and ready for it; each test breaks one
        // condition.
        vm.mockCall(bridgehub, abi.encodeCall(IOwnable.owner, ()), abi.encode(governance));
        vm.mockCall(bridgehub, abi.encodeCall(IBridgehubBase.admin, ()), abi.encode(ecosystemAdmin));
        vm.mockCall(bridgehub, abi.encodeCall(IBridgehubBase.getZKChain, (CHAIN_ID)), abi.encode(chain));
        vm.mockCall(bridgehub, abi.encodeCall(IBridgehubBase.getZKChain, (OTHER_CHAIN_ID)), abi.encode(otherChain));
        vm.mockCall(
            bridgehub,
            abi.encodeCall(IBridgehubBase.getZKChain, (UNREGISTERED_CHAIN_ID)),
            abi.encode(address(0))
        );
        _mockSecondProofSystem(chain, true, ZKSYNC_OS_MULTI_PROOF_VERIFICATION_TYPE);
        _mockSecondProofSystem(otherChain, true, ZKSYNC_OS_MULTI_PROOF_VERIFICATION_TYPE);
        _mockDAPairAllowed(chain, true);
        _mockDAPairAllowed(otherChain, true);
        _mockProtocolMinorVersion(chain, INTEROP_PUBLISHING_DA_MIN_PROTOCOL_MINOR_VERSION);
        _mockProtocolMinorVersion(otherChain, INTEROP_PUBLISHING_DA_MIN_PROTOCOL_MINOR_VERSION);
    }

    /*//////////////////////////////////////////////////////////////
                                Interop
    //////////////////////////////////////////////////////////////*/

    function test_interop_enables() public {
        assertFalse(sender.isChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE));

        _expectNoL2Send();
        vm.expectEmit(true, true, false, true, address(sender));
        emit IChainRegistrationSender.ChainFeatureSet(CHAIN_ID, INTEROP_FEATURE, true);
        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, true);

        assertTrue(sender.isChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE));
        assertFalse(sender.isChainFeatureEnabled(OTHER_CHAIN_ID, INTEROP_FEATURE), "other chains untouched");
    }

    function test_interop_revertWhen_alreadyEnabled() public {
        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, true);

        vm.expectRevert(abi.encodeWithSelector(InteropAlreadyEnabled.selector, CHAIN_ID));
        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, true);
    }

    function test_interop_revertWhen_disabling() public {
        vm.expectRevert(abi.encodeWithSelector(InteropCannotBeDisabled.selector, CHAIN_ID));
        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, false);
    }

    /// @notice Enabling interop puts a chain's escrow into the shared pool, so the Bridgehub admin can't do it.
    function test_interop_revertWhen_bridgehubAdmin() public {
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, ecosystemAdmin));
        vm.prank(ecosystemAdmin);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, true);
        assertFalse(sender.isChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE));
    }

    function test_interop_revertWhen_secondProofSystemNotRequired() public {
        _mockSecondProofSystem(chain, false, ZKSYNC_OS_MULTI_PROOF_VERIFICATION_TYPE);

        vm.expectRevert(abi.encodeWithSelector(SecondProofSystemNotRequired.selector, CHAIN_ID));
        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, true);
        assertFalse(sender.isChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE));
    }

    function test_interop_revertWhen_daPairNotAllowed() public {
        _mockDAPairAllowed(chain, false);

        vm.expectRevert(abi.encodeWithSelector(DAValidatorPairNotAllowed.selector, CHAIN_ID));
        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, true);
        assertFalse(sender.isChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE));
    }

    function testFuzz_interop_enablesOnALaterVersion(uint32 _minorVersion) public {
        _minorVersion = uint32(
            bound(_minorVersion, INTEROP_PUBLISHING_DA_MIN_PROTOCOL_MINOR_VERSION, type(uint32).max)
        );
        _mockProtocolMinorVersion(chain, _minorVersion);

        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, true);
        assertTrue(sender.isChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE));
    }

    /// @notice A chain on facets older than the minimum, which don't keep it on a publishing DA pair, can't be
    /// enabled. See {docs/interop-gating.md#enabling-interop}.
    function testFuzz_interop_revertWhen_previousReleaseFacets(uint32 _minorVersion) public {
        _minorVersion = uint32(bound(_minorVersion, 0, INTEROP_PUBLISHING_DA_MIN_PROTOCOL_MINOR_VERSION - 1));
        _mockProtocolMinorVersion(chain, _minorVersion);

        vm.expectRevert(abi.encodeWithSelector(ProtocolVersionTooLowForInterop.selector, CHAIN_ID, _minorVersion));
        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, true);
        assertFalse(sender.isChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE));
    }

    /// @notice The second proof system waiver does not cover data availability: a waived chain must still publish
    /// its interop data. See {docs/interop-gating.md#publishing-da-requirement}.
    function test_waiver_revertWhen_daPairNotAllowed() public {
        _mockDAPairAllowed(chain, false);
        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);

        vm.expectRevert(abi.encodeWithSelector(DAValidatorPairNotAllowed.selector, CHAIN_ID));
        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, true);
        assertFalse(sender.isChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE));
    }

    /// @notice Nor does it cover the facets: a waived chain on older ones can't be enabled either.
    function test_waiver_revertWhen_previousReleaseFacets() public {
        uint32 previousMinorVersion = INTEROP_PUBLISHING_DA_MIN_PROTOCOL_MINOR_VERSION - 1;
        _mockProtocolMinorVersion(chain, previousMinorVersion);
        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);

        vm.expectRevert(
            abi.encodeWithSelector(ProtocolVersionTooLowForInterop.selector, CHAIN_ID, previousMinorVersion)
        );
        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, true);
        assertFalse(sender.isChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE));
    }

    function test_interop_revertWhen_notMultiProofMode() public {
        _mockSecondProofSystem(chain, true, ZKSYNC_OS_PLONK_VERIFICATION_TYPE);

        vm.expectRevert(abi.encodeWithSelector(NotMultiProofMode.selector, ZKSYNC_OS_PLONK_VERIFICATION_TYPE));
        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, true);
        assertFalse(sender.isChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE));
    }

    /*//////////////////////////////////////////////////////////////
                    Second proof system waiver
    //////////////////////////////////////////////////////////////*/

    /// @notice With the waiver, neither the requirement nor the proof mode is read, so a single-proof chain is
    /// enabled; the waiver is per chain.
    function test_waiver_letsInteropSkipTheSecondProofSystem() public {
        _mockSecondProofSystem(chain, false, ZKSYNC_OS_PLONK_VERIFICATION_TYPE);
        _mockSecondProofSystem(otherChain, false, ZKSYNC_OS_PLONK_VERIFICATION_TYPE);

        vm.expectEmit(true, true, false, true, address(sender));
        emit IChainRegistrationSender.ChainFeatureSet(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
        assertTrue(sender.isChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE));

        vm.expectCall(chain, abi.encodeCall(IGetters.isSecondProofSystemRequired, ()), 0);
        vm.expectCall(chain, abi.encodeCall(IGetters.getProofMode, ()), 0);
        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, true);
        assertTrue(sender.isChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE));

        vm.expectRevert(abi.encodeWithSelector(SecondProofSystemNotRequired.selector, OTHER_CHAIN_ID));
        vm.prank(governance);
        sender.setChainFeatureEnabled(OTHER_CHAIN_ID, INTEROP_FEATURE, true);
    }

    function test_waiver_canBeWithdrawnBeforeInterop() public {
        _mockSecondProofSystem(chain, false, ZKSYNC_OS_PLONK_VERIFICATION_TYPE);
        vm.startPrank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, false);
        vm.stopPrank();
        assertFalse(sender.isChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE));

        vm.expectRevert(abi.encodeWithSelector(SecondProofSystemNotRequired.selector, CHAIN_ID));
        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, true);
    }

    /// @notice Once interop is enabled the waiver is frozen, in both directions. For a chain enabled through the
    /// sender, it records whether the second-proof checks were skipped.
    function test_waiver_revertWhen_interopEnabled() public {
        vm.startPrank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, true);
        sender.setChainFeatureEnabled(OTHER_CHAIN_ID, INTEROP_FEATURE, true);
        vm.stopPrank();

        vm.expectRevert(abi.encodeWithSelector(InteropAlreadyEnabled.selector, CHAIN_ID));
        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, false);

        vm.expectRevert(abi.encodeWithSelector(InteropAlreadyEnabled.selector, OTHER_CHAIN_ID));
        vm.prank(governance);
        sender.setChainFeatureEnabled(OTHER_CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);

        assertTrue(sender.isChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE));
        assertFalse(sender.isChainFeatureEnabled(OTHER_CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE));
    }

    function test_waiver_revertWhen_bridgehubAdmin() public {
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, ecosystemAdmin));
        vm.prank(ecosystemAdmin);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
    }

    /*//////////////////////////////////////////////////////////////
                    The v0.36.0 upgrade's copy
    //////////////////////////////////////////////////////////////*/

    /// @notice The upgrade copies the interop flag of every chain the Bridgehub lists from the message root, and
    /// those chains are then enabled like any other. See {docs/chain-features.md#upgrading-to-v0360}.
    function testFuzz_initializeUpgrade_copiesTheMessageRootsInteropFlags(bool _chain, bool _otherChain) public {
        _mockLegacyInterop(_chain, _otherChain);

        if (_chain) {
            vm.expectEmit(true, true, false, true, address(sender));
            emit IChainRegistrationSender.ChainFeatureSet(CHAIN_ID, INTEROP_FEATURE, true);
        }
        if (_otherChain) {
            vm.expectEmit(true, true, false, true, address(sender));
            emit IChainRegistrationSender.ChainFeatureSet(OTHER_CHAIN_ID, INTEROP_FEATURE, true);
        }
        _upgradeAndCall(abi.encodeCall(IProxyUpgradeInitializable.initializeUpgrade, ()));

        assertEq(sender.isChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE), _chain);
        assertEq(sender.isChainFeatureEnabled(OTHER_CHAIN_ID, INTEROP_FEATURE), _otherChain);
        if (_chain) {
            vm.expectRevert(abi.encodeWithSelector(InteropAlreadyEnabled.selector, CHAIN_ID));
            vm.prank(governance);
            sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, true);
        }
    }

    /// @notice Only the proxy admin runs the copy.
    function test_initializeUpgrade_revertWhen_notProxyAdmin() public {
        _mockLegacyInterop(true, false);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, governance));
        vm.prank(governance);
        IProxyUpgradeInitializable(address(sender)).initializeUpgrade();
    }

    /// @notice The copy runs once: a later upgrade that calls `initializeUpgrade` again, as a v0.36.x prepare replacing
    /// the sender does, applies and copies nothing.
    function test_initializeUpgrade_copiesOnlyOnce() public {
        _mockLegacyInterop(true, false);
        _upgradeAndCall(abi.encodeCall(IProxyUpgradeInitializable.initializeUpgrade, ()));

        _mockLegacyInterop(true, true);
        vm.recordLogs();
        _upgradeAndCall(abi.encodeCall(IProxyUpgradeInitializable.initializeUpgrade, ()));

        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != IChainRegistrationSender.ChainFeatureSet.selector, "nothing is copied");
        }
        assertTrue(sender.isChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE));
        assertFalse(sender.isChainFeatureEnabled(OTHER_CHAIN_ID, INTEROP_FEATURE));
    }

    /*//////////////////////////////////////////////////////////////
                            Every feature
    //////////////////////////////////////////////////////////////*/

    /// @notice Neither a chain's admin nor the sender's own owner can enable a feature.
    function test_revertWhen_notOwnerOrBridgehubAdmin() public {
        address chainAdmin = makeAddr("chainAdmin");
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, chainAdmin));
        vm.prank(chainAdmin);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);

        address senderOwner = sender.owner();
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, senderOwner));
        vm.prank(senderOwner);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
    }

    function test_revertWhen_chainNotRegistered() public {
        vm.expectRevert(ZKChainNotRegistered.selector);
        vm.prank(governance);
        sender.setChainFeatureEnabled(UNREGISTERED_CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
    }

    /// @notice A feature the sender doesn't know can't be set, by anyone: a mistyped id reverts, and nobody can
    /// set a future feature's id before its rules exist.
    function testFuzz_revertWhen_unknownFeature(bytes32 _feature, bool _enabled) public {
        vm.assume(_feature != INTEROP_FEATURE && _feature != INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE);
        vm.expectRevert(abi.encodeWithSelector(UnknownChainFeature.selector, _feature));
        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, _feature, _enabled);
        assertFalse(sender.isChainFeatureEnabled(CHAIN_ID, _feature));
    }

    /*//////////////////////////////////////////////////////////////
                                Helpers
    //////////////////////////////////////////////////////////////*/

    /// @dev Mocks the chain's DA validator pair and whether its RollupDAManager allows it.
    function _mockDAPairAllowed(address _chain, bool _allowed) internal {
        address rollupDAManager = makeAddr("rollupDAManager");
        address l1DAValidator = makeAddr("l1DAValidator");
        L2DACommitmentScheme scheme = L2DACommitmentScheme.BLOBS_AND_PUBDATA_KECCAK256;
        vm.mockCall(_chain, abi.encodeCall(IGetters.getDAValidatorPair, ()), abi.encode(l1DAValidator, scheme));
        vm.mockCall(_chain, abi.encodeCall(IAdmin.getRollupDAManager, ()), abi.encode(rollupDAManager));
        vm.mockCall(
            rollupDAManager,
            abi.encodeCall(RollupDAManager.isPairAllowed, (l1DAValidator, scheme)),
            abi.encode(_allowed)
        );
    }

    function _mockProtocolMinorVersion(address _chain, uint32 _minorVersion) internal {
        vm.mockCall(
            _chain,
            abi.encodeCall(IGetters.getSemverProtocolVersion, ()),
            abi.encode(uint32(0), _minorVersion, uint32(0))
        );
    }

    function _mockSecondProofSystem(address _chain, bool _required, uint256 _proofMode) internal {
        vm.mockCall(_chain, abi.encodeCall(IGetters.isSecondProofSystemRequired, ()), abi.encode(_required));
        vm.mockCall(_chain, abi.encodeCall(IGetters.getProofMode, ()), abi.encode(_proofMode));
    }

    /// @dev The Bridgehub lists both chains; the message root's flag of each.
    function _mockLegacyInterop(bool _chain, bool _otherChain) internal {
        uint256[] memory chainIds = new uint256[](2);
        chainIds[0] = CHAIN_ID;
        chainIds[1] = OTHER_CHAIN_ID;
        vm.mockCall(bridgehub, abi.encodeCall(IBridgehubBase.getAllZKChainChainIDs, ()), abi.encode(chainIds));
        vm.mockCall(
            messageRoot,
            abi.encodeCall(IL1MessageRoot.__DEPRECATED_interopEnabled, (CHAIN_ID)),
            abi.encode(_chain)
        );
        vm.mockCall(
            messageRoot,
            abi.encodeCall(IL1MessageRoot.__DEPRECATED_interopEnabled, (OTHER_CHAIN_ID)),
            abi.encode(_otherChain)
        );
    }

    /// @dev Upgrades the sender to a new implementation calling `_data`, as the proxy admin does in an upgrade.
    function _upgradeAndCall(bytes memory _data) internal {
        address implementation = _newImplementation();
        vm.prank(proxyAdmin);
        ITransparentUpgradeableProxy(payable(address(sender))).upgradeToAndCall(implementation, _data);
    }

    function _newImplementation() internal returns (address) {
        return address(new ChainRegistrationSender(IBridgehubBase(bridgehub), IL1MessageRoot(messageRoot)));
    }

    function _expectNoL2Send() internal {
        vm.expectCall(chain, abi.encodeWithSelector(IMailbox.requestL2ServiceTransaction.selector), 0);
    }

    // add this to be excluded from coverage report
    function test() internal virtual {}
}

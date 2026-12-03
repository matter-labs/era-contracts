// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts-v4/proxy/transparent/TransparentUpgradeableProxy.sol";

import {
    CHAIN_FEATURES_MIN_PROTOCOL_VERSION,
    ChainRegistrationSender
} from "contracts/core/chain-registration/ChainRegistrationSender.sol";
import {IChainRegistrationSender} from "contracts/core/chain-registration/IChainRegistrationSender.sol";
import {
    INTEROP_FEATURE,
    INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE,
    TRANSACTION_FILTERING_FEATURE,
    VALIDIUM_FEATURE,
    ZKSYNC_OS_L1_TX_FILTERING_FEATURE
} from "contracts/core/chain-registration/ChainFeatures.sol";
import {IBridgehubBase} from "contracts/core/bridgehub/IBridgehubBase.sol";
import {IL2Bridgehub} from "contracts/core/bridgehub/IL2Bridgehub.sol";
import {IL1MessageRoot} from "contracts/core/message-root/IL1MessageRoot.sol";
import {IGetters} from "contracts/state-transition/chain-interfaces/IGetters.sol";
import {IMailbox} from "contracts/state-transition/chain-interfaces/IMailbox.sol";
import {IOwnable} from "contracts/common/interfaces/IOwnable.sol";
import {L2_BRIDGEHUB_ADDR} from "contracts/common/l2-helpers/L2ContractAddresses.sol";
import {Unauthorized} from "contracts/common/L1ContractErrors.sol";
import {
    ChainFeaturesNotSupported,
    InteropAlreadyEnabled,
    InteropCannotBeDisabled,
    UnknownChainFeature,
    ZKChainNotRegistered
} from "contracts/core/bridgehub/L1BridgehubErrors.sol";

import {
    ChainRegistrationSenderWithTestFeatures,
    L2_TEST_FEATURE
} from "test/foundry/mocks/ChainRegistrationSenderWithTestFeatures.sol";

/// @notice The chain features of `ChainRegistrationSender` alone. The Bridgehub, the message root and the chain are
/// mocked to isolate the feature rules; the end-to-end flows with real contracts are in the integration tests
/// `EnableInterop.t.sol` and `ChainFeatures.t.sol`. No production feature is sent to L2, so that path runs on the test
/// feature of `ChainRegistrationSenderWithTestFeatures`. See {protocol-docs/chain-features.md}.
contract ChainRegistrationSenderFeaturesUnitTest is Test {
    uint256 internal constant CHAIN_ID = 271;
    uint256 internal constant OTHER_CHAIN_ID = 272;
    uint256 internal constant UNREGISTERED_CHAIN_ID = 123456;
    address internal bridgehub;
    address internal messageRoot;
    address internal chain;
    address internal governance;
    address internal ecosystemAdmin;
    ChainRegistrationSender internal sender;

    function setUp() public {
        bridgehub = makeAddr("bridgehub");
        messageRoot = makeAddr("messageRoot");
        chain = makeAddr("chain");
        governance = makeAddr("governance");
        ecosystemAdmin = makeAddr("ecosystemAdmin");

        sender = ChainRegistrationSender(
            address(
                new TransparentUpgradeableProxy(
                    address(new ChainRegistrationSenderWithTestFeatures(IBridgehubBase(bridgehub))),
                    makeAddr("proxyAdmin"),
                    abi.encodeCall(ChainRegistrationSender.initialize, (makeAddr("senderOwner")))
                )
            )
        );

        // Two registered chains on the current version, without interop; each test breaks one condition.
        vm.mockCall(bridgehub, abi.encodeCall(IOwnable.owner, ()), abi.encode(governance));
        vm.mockCall(bridgehub, abi.encodeCall(IBridgehubBase.admin, ()), abi.encode(ecosystemAdmin));
        vm.mockCall(bridgehub, abi.encodeCall(IBridgehubBase.messageRoot, ()), abi.encode(messageRoot));
        vm.mockCall(bridgehub, abi.encodeCall(IBridgehubBase.getZKChain, (CHAIN_ID)), abi.encode(chain));
        vm.mockCall(
            bridgehub,
            abi.encodeCall(IBridgehubBase.getZKChain, (OTHER_CHAIN_ID)),
            abi.encode(makeAddr("otherChain"))
        );
        vm.mockCall(
            bridgehub,
            abi.encodeCall(IBridgehubBase.getZKChain, (UNREGISTERED_CHAIN_ID)),
            abi.encode(address(0))
        );
        _mockProtocolVersion(CHAIN_FEATURES_MIN_PROTOCOL_VERSION);
        vm.mockCall(
            chain,
            abi.encodeWithSelector(IMailbox.requestL2ServiceTransaction.selector),
            abi.encode(bytes32(0))
        );
        _mockInteropEnabled(CHAIN_ID, false);
        _mockInteropEnabled(OTHER_CHAIN_ID, false);
        vm.mockCall(messageRoot, abi.encodeWithSelector(IL1MessageRoot.enableInterop.selector), "");
    }

    /*//////////////////////////////////////////////////////////////
                                Interop
    //////////////////////////////////////////////////////////////*/

    /// @notice Interop is stored by the message root: the sender checks who calls and forwards, requiring the
    /// second proof system unless the chain has the waiver.
    function test_interop_enablesOnMessageRoot() public {
        vm.expectCall(messageRoot, abi.encodeCall(IL1MessageRoot.enableInterop, (CHAIN_ID, true)));
        _expectNoL2Send();
        vm.expectEmit(true, true, false, true, address(sender));
        emit IChainRegistrationSender.ChainFeatureSet(CHAIN_ID, INTEROP_FEATURE, true);
        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, true);
    }

    function test_interop_readsMessageRoot() public {
        assertFalse(sender.isChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE));
        _mockInteropEnabled(CHAIN_ID, true);
        assertTrue(sender.isChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE));
        assertFalse(sender.isChainFeatureEnabled(OTHER_CHAIN_ID, INTEROP_FEATURE), "other chains untouched");
    }

    /// @notice The message root's own checks decide: whatever it reverts with reaches the caller, and no event is left.
    function test_interop_revertWhen_messageRootReverts() public {
        vm.mockCallRevert(
            messageRoot,
            abi.encodeCall(IL1MessageRoot.enableInterop, (CHAIN_ID, true)),
            abi.encodeWithSelector(InteropAlreadyEnabled.selector, CHAIN_ID)
        );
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
        vm.expectCall(messageRoot, abi.encodeWithSelector(IL1MessageRoot.enableInterop.selector), 0);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, ecosystemAdmin));
        vm.prank(ecosystemAdmin);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, true);
    }

    /*//////////////////////////////////////////////////////////////
                    Second proof system waiver
    //////////////////////////////////////////////////////////////*/

    function test_waiver_letsInteropSkipTheSecondProofSystem() public {
        vm.expectEmit(true, true, false, true, address(sender));
        emit IChainRegistrationSender.ChainFeatureSet(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
        assertTrue(sender.isChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE));

        vm.expectCall(messageRoot, abi.encodeCall(IL1MessageRoot.enableInterop, (CHAIN_ID, false)));
        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, true);

        // The waiver is per chain.
        vm.expectCall(messageRoot, abi.encodeCall(IL1MessageRoot.enableInterop, (OTHER_CHAIN_ID, true)));
        vm.prank(governance);
        sender.setChainFeatureEnabled(OTHER_CHAIN_ID, INTEROP_FEATURE, true);
    }

    function test_waiver_canBeWithdrawnBeforeInterop() public {
        vm.startPrank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, false);
        vm.stopPrank();
        assertFalse(sender.isChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE));

        vm.expectCall(messageRoot, abi.encodeCall(IL1MessageRoot.enableInterop, (CHAIN_ID, true)));
        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, true);
    }

    /// @notice Once interop is enabled the waiver is frozen, in both directions. For a chain enabled through the
    /// sender, it records whether the second-proof checks were skipped.
    function test_waiver_revertWhen_interopEnabled() public {
        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
        _mockInteropEnabled(CHAIN_ID, true);

        vm.expectRevert(abi.encodeWithSelector(InteropAlreadyEnabled.selector, CHAIN_ID));
        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, false);

        _mockInteropEnabled(OTHER_CHAIN_ID, true);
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
                Validium and the two transaction filterings
    //////////////////////////////////////////////////////////////*/

    /// @notice The Bridgehub owner or admin enables and disables each of them per chain, independently of the others.
    /// The sender stores them; none is sent to L2, so none needs the chain's L2 Bridgehub to have the setter.
    function test_chainAdminOptIns_byOwnerOrBridgehubAdmin() public {
        _mockProtocolVersion(CHAIN_FEATURES_MIN_PROTOCOL_VERSION - 1);
        bytes32[3] memory features = [
            VALIDIUM_FEATURE,
            TRANSACTION_FILTERING_FEATURE,
            ZKSYNC_OS_L1_TX_FILTERING_FEATURE
        ];
        _expectNoL2Send();
        for (uint256 i = 0; i < features.length; ++i) {
            vm.expectEmit(true, true, false, true, address(sender));
            emit IChainRegistrationSender.ChainFeatureSet(CHAIN_ID, features[i], true);
            vm.prank(ecosystemAdmin);
            sender.setChainFeatureEnabled(CHAIN_ID, features[i], true);
            assertTrue(sender.isChainFeatureEnabled(CHAIN_ID, features[i]));
            assertFalse(sender.isChainFeatureEnabled(OTHER_CHAIN_ID, features[i]));
            for (uint256 j = 0; j < features.length; ++j) {
                if (j != i) {
                    assertFalse(sender.isChainFeatureEnabled(CHAIN_ID, features[j]));
                }
            }

            vm.expectEmit(true, true, false, true, address(sender));
            emit IChainRegistrationSender.ChainFeatureSet(CHAIN_ID, features[i], false);
            vm.prank(governance);
            sender.setChainFeatureEnabled(CHAIN_ID, features[i], false);
            assertFalse(sender.isChainFeatureEnabled(CHAIN_ID, features[i]));
        }
    }

    /*//////////////////////////////////////////////////////////////
                            Sent to L2
    //////////////////////////////////////////////////////////////*/

    /// @notice A feature that is not governance-only can be set by the Bridgehub owner and admin, and one that is
    /// sent to L2 goes to the chain's L2 Bridgehub on every change.
    function test_l2Feature_byOwnerOrBridgehubAdmin() public {
        _expectL2Send(true, 1);
        vm.expectEmit(true, true, false, true, address(sender));
        emit IChainRegistrationSender.ChainFeatureSet(CHAIN_ID, L2_TEST_FEATURE, true);
        vm.prank(ecosystemAdmin);
        sender.setChainFeatureEnabled(CHAIN_ID, L2_TEST_FEATURE, true);
        assertTrue(sender.isChainFeatureEnabled(CHAIN_ID, L2_TEST_FEATURE));
        assertFalse(sender.isChainFeatureEnabled(OTHER_CHAIN_ID, L2_TEST_FEATURE));

        _expectL2Send(false, 1);
        vm.expectEmit(true, true, false, true, address(sender));
        emit IChainRegistrationSender.ChainFeatureSet(CHAIN_ID, L2_TEST_FEATURE, false);
        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, L2_TEST_FEATURE, false);
        assertFalse(sender.isChainFeatureEnabled(CHAIN_ID, L2_TEST_FEATURE));
    }

    /// @notice Setting the same value again sends it again, which is how a failed L2 transaction is retried.
    function test_l2Feature_resends() public {
        _expectL2Send(true, 2);
        vm.startPrank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, L2_TEST_FEATURE, true);
        sender.setChainFeatureEnabled(CHAIN_ID, L2_TEST_FEATURE, true);
        vm.stopPrank();
    }

    /// @notice If the chain's mailbox doesn't take the service transaction, nothing changes on L1 either.
    function test_l2Feature_revertWhen_mailboxReverts() public {
        vm.mockCallRevert(
            chain,
            abi.encodeWithSelector(IMailbox.requestL2ServiceTransaction.selector),
            "not supported"
        );
        vm.expectRevert("not supported");
        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, L2_TEST_FEATURE, true);
        assertFalse(sender.isChainFeatureEnabled(CHAIN_ID, L2_TEST_FEATURE));
    }

    /// @notice A chain whose L2 Bridgehub doesn't have the setter yet can't get a feature that is sent to L2: the
    /// service transaction would fail on L2 while L1 shows the feature enabled.
    function test_l2Feature_revertWhen_protocolVersionTooOld() public {
        uint256 oldVersion = CHAIN_FEATURES_MIN_PROTOCOL_VERSION - 1;
        _mockProtocolVersion(oldVersion);
        vm.expectRevert(abi.encodeWithSelector(ChainFeaturesNotSupported.selector, CHAIN_ID, oldVersion));
        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, L2_TEST_FEATURE, true);
        assertFalse(sender.isChainFeatureEnabled(CHAIN_ID, L2_TEST_FEATURE));
    }

    /*//////////////////////////////////////////////////////////////
                            Every feature
    //////////////////////////////////////////////////////////////*/

    /// @notice Neither a chain's admin nor the sender's own owner can enable a feature: the Bridgehub's owner and
    /// admin decide which chains use it.
    function test_revertWhen_notOwnerOrBridgehubAdmin() public {
        address chainAdmin = makeAddr("chainAdmin");
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, chainAdmin));
        vm.prank(chainAdmin);
        sender.setChainFeatureEnabled(CHAIN_ID, VALIDIUM_FEATURE, true);

        address senderOwner = sender.owner();
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, senderOwner));
        vm.prank(senderOwner);
        sender.setChainFeatureEnabled(CHAIN_ID, VALIDIUM_FEATURE, true);
    }

    function test_revertWhen_chainNotRegistered() public {
        vm.expectRevert(ZKChainNotRegistered.selector);
        vm.prank(governance);
        sender.setChainFeatureEnabled(UNREGISTERED_CHAIN_ID, VALIDIUM_FEATURE, true);
    }

    /// @notice A feature the sender doesn't know can't be set, by anyone: a mistyped id reverts, and nobody can
    /// set a future feature's id before its rules exist.
    function testFuzz_revertWhen_unknownFeature(bytes32 _feature, bool _enabled) public {
        vm.assume(
            _feature != INTEROP_FEATURE &&
                _feature != INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE &&
                _feature != VALIDIUM_FEATURE &&
                _feature != TRANSACTION_FILTERING_FEATURE &&
                _feature != ZKSYNC_OS_L1_TX_FILTERING_FEATURE &&
                _feature != L2_TEST_FEATURE
        );
        vm.expectRevert(abi.encodeWithSelector(UnknownChainFeature.selector, _feature));
        vm.prank(governance);
        sender.setChainFeatureEnabled(CHAIN_ID, _feature, _enabled);
        assertFalse(sender.isChainFeatureEnabled(CHAIN_ID, _feature));
    }

    /// @notice The production sender knows only the production features.
    function test_productionSender_knowsOnlyProductionFeatures() public {
        ChainRegistrationSender production = new ChainRegistrationSender(IBridgehubBase(bridgehub));

        vm.expectRevert(abi.encodeWithSelector(UnknownChainFeature.selector, L2_TEST_FEATURE));
        vm.prank(governance);
        production.setChainFeatureEnabled(CHAIN_ID, L2_TEST_FEATURE, true);

        vm.startPrank(governance);
        production.setChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
        production.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, true);
        production.setChainFeatureEnabled(CHAIN_ID, VALIDIUM_FEATURE, true);
        production.setChainFeatureEnabled(CHAIN_ID, TRANSACTION_FILTERING_FEATURE, true);
        production.setChainFeatureEnabled(CHAIN_ID, ZKSYNC_OS_L1_TX_FILTERING_FEATURE, true);
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
                                Helpers
    //////////////////////////////////////////////////////////////*/

    function _mockInteropEnabled(uint256 _chainId, bool _enabled) internal {
        vm.mockCall(messageRoot, abi.encodeCall(IL1MessageRoot.isInteropEnabled, (_chainId)), abi.encode(_enabled));
    }

    function _mockProtocolVersion(uint256 _protocolVersion) internal {
        vm.mockCall(chain, abi.encodeCall(IGetters.getProtocolVersion, ()), abi.encode(_protocolVersion));
    }

    /// @dev `_count` sends of `L2_TEST_FEATURE` to `CHAIN_ID`'s L2 Bridgehub.
    function _expectL2Send(bool _enabled, uint64 _count) internal {
        vm.expectCall(
            chain,
            abi.encodeCall(
                IMailbox.requestL2ServiceTransaction,
                (L2_BRIDGEHUB_ADDR, abi.encodeCall(IL2Bridgehub.setChainFeatureEnabled, (L2_TEST_FEATURE, _enabled)))
            ),
            _count
        );
    }

    function _expectNoL2Send() internal {
        vm.expectCall(chain, abi.encodeWithSelector(IMailbox.requestL2ServiceTransaction.selector), 0);
    }

    // add this to be excluded from coverage report
    function test() internal virtual {}
}

// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts-v4/proxy/transparent/TransparentUpgradeableProxy.sol";

import {ChainFeatureGate} from "contracts/core/chain-features/ChainFeatureGate.sol";
import {IChainFeatureGate} from "contracts/core/chain-features/IChainFeatureGate.sol";
import {
    INTEROP_FEATURE,
    INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE,
    TRANSACTION_FILTERING_FEATURE,
    VALIDIUM_FEATURE
} from "contracts/core/chain-features/ChainFeatures.sol";
import {ChainFeatureIsOneWay, UnknownChainFeature} from "contracts/core/chain-features/ChainFeatureErrors.sol";
import {IBridgehubBase} from "contracts/core/bridgehub/IBridgehubBase.sol";
import {IL1Bridgehub} from "contracts/core/bridgehub/IL1Bridgehub.sol";
import {IChainRegistrationSender} from "contracts/core/chain-registration/IChainRegistrationSender.sol";
import {IL1MessageRoot} from "contracts/core/message-root/IL1MessageRoot.sol";
import {IOwnable} from "contracts/common/interfaces/IOwnable.sol";
import {Unauthorized, ZeroAddress} from "contracts/common/L1ContractErrors.sol";
import {InteropAlreadyEnabled, ZKChainNotRegistered} from "contracts/core/bridgehub/L1BridgehubErrors.sol";

import {
    ChainFeatureGateWithTestFeatures,
    L2_TEST_FEATURE,
    ONE_WAY_TEST_FEATURE
} from "test/foundry/mocks/ChainFeatureGateWithTestFeatures.sol";

/// @notice `ChainFeatureGate` alone. The Bridgehub, the message root and the registration sender are mocked to
/// isolate the gate's rules; the end-to-end flows with real contracts are in the integration tests
/// `EnableInterop.t.sol` and `ChainFeatureGate.t.sol`. No production feature is sent to L2, and none that the
/// Bridgehub admin sets is one-way, so those rules run on the test features of `ChainFeatureGateWithTestFeatures`.
/// See {protocol-docs/chain-features.md}.
contract ChainFeatureGateUnitTest is Test {
    uint256 internal constant CHAIN_ID = 271;
    uint256 internal constant OTHER_CHAIN_ID = 272;
    uint256 internal constant UNREGISTERED_CHAIN_ID = 123456;
    address internal bridgehub;
    address internal messageRoot;
    address internal registrationSender;
    address internal governance;
    address internal ecosystemAdmin;
    ChainFeatureGate internal gate;

    function setUp() public {
        bridgehub = makeAddr("bridgehub");
        messageRoot = makeAddr("messageRoot");
        registrationSender = makeAddr("registrationSender");
        governance = makeAddr("governance");
        ecosystemAdmin = makeAddr("ecosystemAdmin");

        gate = ChainFeatureGate(
            address(
                new TransparentUpgradeableProxy(
                    address(new ChainFeatureGateWithTestFeatures(IL1Bridgehub(bridgehub))),
                    makeAddr("proxyAdmin"),
                    ""
                )
            )
        );

        // Two registered chains without interop; each test breaks one condition.
        vm.mockCall(bridgehub, abi.encodeCall(IOwnable.owner, ()), abi.encode(governance));
        vm.mockCall(bridgehub, abi.encodeCall(IBridgehubBase.admin, ()), abi.encode(ecosystemAdmin));
        vm.mockCall(bridgehub, abi.encodeCall(IBridgehubBase.messageRoot, ()), abi.encode(messageRoot));
        vm.mockCall(
            bridgehub,
            abi.encodeCall(IBridgehubBase.chainRegistrationSender, ()),
            abi.encode(registrationSender)
        );
        vm.mockCall(bridgehub, abi.encodeCall(IBridgehubBase.getZKChain, (CHAIN_ID)), abi.encode(makeAddr("chain")));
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
        _mockInteropEnabled(CHAIN_ID, false);
        _mockInteropEnabled(OTHER_CHAIN_ID, false);
        vm.mockCall(messageRoot, abi.encodeWithSelector(IL1MessageRoot.enableInterop.selector), "");
        vm.mockCall(registrationSender, abi.encodeWithSelector(IChainRegistrationSender.sendChainFeature.selector), "");
    }

    function test_constructor_revertWhen_zeroBridgehub() public {
        vm.expectRevert(ZeroAddress.selector);
        new ChainFeatureGate(IL1Bridgehub(address(0)));
    }

    function test_bridgehub() public view {
        assertEq(address(gate.BRIDGE_HUB()), bridgehub);
    }

    /*//////////////////////////////////////////////////////////////
                                Interop
    //////////////////////////////////////////////////////////////*/

    /// @notice Interop is stored by the message root: the gate checks who calls and forwards, requiring the
    /// second proof system unless the chain has the waiver.
    function test_interop_enablesOnMessageRoot() public {
        vm.expectCall(messageRoot, abi.encodeCall(IL1MessageRoot.enableInterop, (CHAIN_ID, true)));
        vm.expectCall(
            registrationSender,
            abi.encodeWithSelector(IChainRegistrationSender.sendChainFeature.selector),
            0
        );
        vm.expectEmit(true, true, false, true, address(gate));
        emit IChainFeatureGate.ChainFeatureSet(CHAIN_ID, INTEROP_FEATURE, true);
        vm.prank(governance);
        gate.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, true);
    }

    function test_interop_readsMessageRoot() public {
        assertFalse(gate.isChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE));
        _mockInteropEnabled(CHAIN_ID, true);
        assertTrue(gate.isChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE));
        assertFalse(gate.isChainFeatureEnabled(OTHER_CHAIN_ID, INTEROP_FEATURE), "other chains untouched");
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
        gate.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, true);
    }

    function test_interop_revertWhen_disabling() public {
        vm.expectRevert(abi.encodeWithSelector(ChainFeatureIsOneWay.selector, INTEROP_FEATURE));
        vm.prank(governance);
        gate.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, false);
    }

    /// @notice Enabling interop puts a chain's escrow into the shared pool, so the Bridgehub admin can't do it.
    function test_interop_revertWhen_bridgehubAdmin() public {
        vm.expectCall(messageRoot, abi.encodeWithSelector(IL1MessageRoot.enableInterop.selector), 0);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, ecosystemAdmin));
        vm.prank(ecosystemAdmin);
        gate.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, true);
    }

    /*//////////////////////////////////////////////////////////////
                    Second proof system waiver
    //////////////////////////////////////////////////////////////*/

    function test_waiver_letsInteropSkipTheSecondProofSystem() public {
        vm.expectEmit(true, true, false, true, address(gate));
        emit IChainFeatureGate.ChainFeatureSet(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
        vm.prank(governance);
        gate.setChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
        assertTrue(gate.isChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE));

        vm.expectCall(messageRoot, abi.encodeCall(IL1MessageRoot.enableInterop, (CHAIN_ID, false)));
        vm.prank(governance);
        gate.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, true);

        // The waiver is per chain.
        vm.expectCall(messageRoot, abi.encodeCall(IL1MessageRoot.enableInterop, (OTHER_CHAIN_ID, true)));
        vm.prank(governance);
        gate.setChainFeatureEnabled(OTHER_CHAIN_ID, INTEROP_FEATURE, true);
    }

    function test_waiver_canBeWithdrawnBeforeInterop() public {
        vm.startPrank(governance);
        gate.setChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
        gate.setChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, false);
        vm.stopPrank();
        assertFalse(gate.isChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE));

        vm.expectCall(messageRoot, abi.encodeCall(IL1MessageRoot.enableInterop, (CHAIN_ID, true)));
        vm.prank(governance);
        gate.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, true);
    }

    /// @notice Once interop is enabled the waiver is frozen, in both directions. For a chain enabled through the
    /// gate, it records whether the second-proof checks were skipped.
    function test_waiver_revertWhen_interopEnabled() public {
        vm.prank(governance);
        gate.setChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
        _mockInteropEnabled(CHAIN_ID, true);

        vm.expectRevert(abi.encodeWithSelector(InteropAlreadyEnabled.selector, CHAIN_ID));
        vm.prank(governance);
        gate.setChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, false);

        _mockInteropEnabled(OTHER_CHAIN_ID, true);
        vm.expectRevert(abi.encodeWithSelector(InteropAlreadyEnabled.selector, OTHER_CHAIN_ID));
        vm.prank(governance);
        gate.setChainFeatureEnabled(OTHER_CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);

        assertTrue(gate.isChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE));
        assertFalse(gate.isChainFeatureEnabled(OTHER_CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE));
    }

    function test_waiver_revertWhen_bridgehubAdmin() public {
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, ecosystemAdmin));
        vm.prank(ecosystemAdmin);
        gate.setChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
    }

    /*//////////////////////////////////////////////////////////////
                    Validium and transaction filtering
    //////////////////////////////////////////////////////////////*/

    /// @notice The Bridgehub owner or admin enables and disables each of them per chain. The gate stores them, and
    /// neither is sent to L2.
    function test_chainAdminOptIns_byOwnerOrBridgehubAdmin() public {
        bytes32[2] memory features = [VALIDIUM_FEATURE, TRANSACTION_FILTERING_FEATURE];
        vm.expectCall(
            registrationSender,
            abi.encodeWithSelector(IChainRegistrationSender.sendChainFeature.selector),
            0
        );
        for (uint256 i = 0; i < features.length; ++i) {
            vm.expectEmit(true, true, false, true, address(gate));
            emit IChainFeatureGate.ChainFeatureSet(CHAIN_ID, features[i], true);
            vm.prank(ecosystemAdmin);
            gate.setChainFeatureEnabled(CHAIN_ID, features[i], true);
            assertTrue(gate.isChainFeatureEnabled(CHAIN_ID, features[i]));
            assertFalse(gate.isChainFeatureEnabled(OTHER_CHAIN_ID, features[i]));

            vm.expectEmit(true, true, false, true, address(gate));
            emit IChainFeatureGate.ChainFeatureSet(CHAIN_ID, features[i], false);
            vm.prank(governance);
            gate.setChainFeatureEnabled(CHAIN_ID, features[i], false);
            assertFalse(gate.isChainFeatureEnabled(CHAIN_ID, features[i]));
        }
    }

    /*//////////////////////////////////////////////////////////////
                            Rules
    //////////////////////////////////////////////////////////////*/

    /// @notice A feature that is not governance-only can be set by the Bridgehub owner and admin, and one that is
    /// sent to L2 goes to the chain's L2 Bridgehub through the registration sender on every change.
    function test_l2Feature_byOwnerOrBridgehubAdmin() public {
        vm.expectCall(
            registrationSender,
            abi.encodeCall(IChainRegistrationSender.sendChainFeature, (CHAIN_ID, L2_TEST_FEATURE, true))
        );
        vm.expectEmit(true, true, false, true, address(gate));
        emit IChainFeatureGate.ChainFeatureSet(CHAIN_ID, L2_TEST_FEATURE, true);
        vm.prank(ecosystemAdmin);
        gate.setChainFeatureEnabled(CHAIN_ID, L2_TEST_FEATURE, true);
        assertTrue(gate.isChainFeatureEnabled(CHAIN_ID, L2_TEST_FEATURE));
        assertFalse(gate.isChainFeatureEnabled(OTHER_CHAIN_ID, L2_TEST_FEATURE));

        vm.expectCall(
            registrationSender,
            abi.encodeCall(IChainRegistrationSender.sendChainFeature, (CHAIN_ID, L2_TEST_FEATURE, false))
        );
        vm.expectEmit(true, true, false, true, address(gate));
        emit IChainFeatureGate.ChainFeatureSet(CHAIN_ID, L2_TEST_FEATURE, false);
        vm.prank(governance);
        gate.setChainFeatureEnabled(CHAIN_ID, L2_TEST_FEATURE, false);
        assertFalse(gate.isChainFeatureEnabled(CHAIN_ID, L2_TEST_FEATURE));
    }

    /// @notice Setting the same value again sends it again, which is how a failed L2 transaction is retried.
    function test_l2Feature_resends() public {
        vm.expectCall(
            registrationSender,
            abi.encodeCall(IChainRegistrationSender.sendChainFeature, (CHAIN_ID, L2_TEST_FEATURE, true)),
            2
        );
        vm.startPrank(governance);
        gate.setChainFeatureEnabled(CHAIN_ID, L2_TEST_FEATURE, true);
        gate.setChainFeatureEnabled(CHAIN_ID, L2_TEST_FEATURE, true);
        vm.stopPrank();
    }

    /// @notice If the chain's L2 can't take the feature, nothing changes on L1 either.
    function test_l2Feature_revertWhen_senderReverts() public {
        vm.mockCallRevert(
            registrationSender,
            abi.encodeCall(IChainRegistrationSender.sendChainFeature, (CHAIN_ID, L2_TEST_FEATURE, true)),
            "not supported"
        );
        vm.expectRevert("not supported");
        vm.prank(governance);
        gate.setChainFeatureEnabled(CHAIN_ID, L2_TEST_FEATURE, true);
        assertFalse(gate.isChainFeatureEnabled(CHAIN_ID, L2_TEST_FEATURE));
    }

    function test_oneWayFeature_cannotBeDisabled() public {
        vm.prank(ecosystemAdmin);
        gate.setChainFeatureEnabled(CHAIN_ID, ONE_WAY_TEST_FEATURE, true);

        vm.expectRevert(abi.encodeWithSelector(ChainFeatureIsOneWay.selector, ONE_WAY_TEST_FEATURE));
        vm.prank(governance);
        gate.setChainFeatureEnabled(CHAIN_ID, ONE_WAY_TEST_FEATURE, false);
        assertTrue(gate.isChainFeatureEnabled(CHAIN_ID, ONE_WAY_TEST_FEATURE));
    }

    /// @notice A chain's admin can't enable a feature for its chain: the ecosystem decides which chains use it.
    function test_revertWhen_notOwnerOrBridgehubAdmin() public {
        address chainAdmin = makeAddr("chainAdmin");
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, chainAdmin));
        vm.prank(chainAdmin);
        gate.setChainFeatureEnabled(CHAIN_ID, L2_TEST_FEATURE, true);
    }

    function test_revertWhen_chainNotRegistered() public {
        vm.expectRevert(ZKChainNotRegistered.selector);
        vm.prank(governance);
        gate.setChainFeatureEnabled(UNREGISTERED_CHAIN_ID, L2_TEST_FEATURE, true);
    }

    /// @notice A feature the gate doesn't know can't be set, by anyone: a mistyped id reverts, and nobody can
    /// set a future feature's id before its rules exist.
    function testFuzz_revertWhen_unknownFeature(bytes32 _feature, bool _enabled) public {
        vm.assume(
            _feature != INTEROP_FEATURE &&
                _feature != INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE &&
                _feature != VALIDIUM_FEATURE &&
                _feature != TRANSACTION_FILTERING_FEATURE &&
                _feature != L2_TEST_FEATURE &&
                _feature != ONE_WAY_TEST_FEATURE
        );
        vm.expectRevert(abi.encodeWithSelector(UnknownChainFeature.selector, _feature));
        vm.prank(governance);
        gate.setChainFeatureEnabled(CHAIN_ID, _feature, _enabled);
        assertFalse(gate.isChainFeatureEnabled(CHAIN_ID, _feature));
    }

    /// @notice The production gate knows only the production features.
    function test_productionGate_knowsOnlyProductionFeatures() public {
        ChainFeatureGate production = new ChainFeatureGate(IL1Bridgehub(bridgehub));

        vm.expectRevert(abi.encodeWithSelector(UnknownChainFeature.selector, L2_TEST_FEATURE));
        vm.prank(governance);
        production.setChainFeatureEnabled(CHAIN_ID, L2_TEST_FEATURE, true);

        vm.startPrank(governance);
        production.setChainFeatureEnabled(CHAIN_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
        production.setChainFeatureEnabled(CHAIN_ID, INTEROP_FEATURE, true);
        production.setChainFeatureEnabled(CHAIN_ID, VALIDIUM_FEATURE, true);
        production.setChainFeatureEnabled(CHAIN_ID, TRANSACTION_FILTERING_FEATURE, true);
        vm.stopPrank();
    }

    function _mockInteropEnabled(uint256 _chainId, bool _enabled) internal {
        vm.mockCall(messageRoot, abi.encodeCall(IL1MessageRoot.isInteropEnabled, (_chainId)), abi.encode(_enabled));
    }

    // add this to be excluded from coverage report
    function test() internal virtual {}
}

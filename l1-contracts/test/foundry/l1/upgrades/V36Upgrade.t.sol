// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {V36Upgrade} from "contracts/upgrades/V36Upgrade.sol";
import {CTMTransition} from "contracts/upgrades/registry/objects/CTMTransition.sol";
import {IBridgehubBase} from "contracts/core/bridgehub/IBridgehubBase.sol";
import {IChainRegistrationSender} from "contracts/core/chain-registration/IChainRegistrationSender.sol";
import {INTEROP_FEATURE} from "contracts/core/chain-registration/ChainFeatures.sol";
import {IAdmin} from "contracts/state-transition/chain-interfaces/IAdmin.sol";
import {IGetters} from "contracts/state-transition/chain-interfaces/IGetters.sol";
import {RollupDAManager} from "contracts/state-transition/data-availability/RollupDAManager.sol";
import {L2DACommitmentScheme} from "contracts/common/Config.sol";
import {PublishingDANotAllowed} from "contracts/state-transition/L1StateTransitionErrors.sol";

import {BaseUpgradeUtils} from "./_SharedBaseUpgradeUtils.t.sol";
import {DefaultUpgradeTest, DummyDefaultUpgrade} from "./DefaultUpgrade.t.sol";

contract DummyV36Upgrade is V36Upgrade, BaseUpgradeUtils {}

/// @notice `V36Upgrade` passes the whole `DefaultUpgrade` suite, and refuses a chain with interop enabled on a DA
///         validator pair its RollupDAManager doesn't allow (see `ZKChainBase._requireInteropDAPairAllowed`). That the
///         manager is the one the cuts install is covered by `UpgradeIntegrationTestLocalNewRollupDAManager`.
contract V36UpgradeTest is DefaultUpgradeTest {
    address internal mockChainRegistrationSender = makeAddr("mockChainRegistrationSender");
    address internal mockRollupDAManager = makeAddr("mockRollupDAManager");
    address internal l1DAValidator = makeAddr("l1DAValidator");

    function setUp() public override {
        super.setUp();
        // No chain has interop unless a test enables it.
        vm.mockCall(
            mockBridgehub,
            abi.encodeCall(IBridgehubBase.chainRegistrationSender, ()),
            abi.encode(mockChainRegistrationSender)
        );
        vm.mockCall(
            mockChainRegistrationSender,
            abi.encodeWithSelector(IChainRegistrationSender.isChainFeatureEnabled.selector),
            abi.encode(false)
        );
    }

    /// @dev Same ABI as `DummyDefaultUpgrade`, so the inherited tests drive it through that type.
    function _newEngine() internal override returns (DummyDefaultUpgrade) {
        return DummyDefaultUpgrade(address(new DummyV36Upgrade()));
    }

    function test_revertWhen_upgradeFromTransition_interopChainOnAPairNotAllowed() public {
        CTMTransition transition = _defaultTransition(0);
        _mockInterop(true);
        _mockPairAllowed(false);

        vm.expectRevert(PublishingDANotAllowed.selector);
        engine.upgradeFromTransition(address(transition));

        _mockPairAllowed(true);
        engine.upgradeFromTransition(address(transition));
        assertEq(engine.getProtocolVersion(), protocolVersion);
    }

    /// @dev Without interop the pair is not read.
    function test_upgradeFromTransition_chainWithoutInteropOnAPairNotAllowed() public {
        _mockInterop(false);
        _mockPairAllowed(false);

        vm.expectCall(address(engine), abi.encodeCall(IAdmin.getRollupDAManager, ()), 0);
        engine.upgradeFromTransition(address(_defaultTransition(0)));
        assertEq(engine.getProtocolVersion(), protocolVersion);
    }

    /// @dev The L1 copy of a chain that settles elsewhere keeps no DA pair: the flag is not read.
    function test_upgradeFromTransition_interopChainSettledElsewhere() public {
        _mockInterop(true);
        _mockPairAllowed(false);
        address settlementLayer = makeAddr("settlementLayer");
        engine.setSettlementLayer(settlementLayer);
        // The settlement layer's copy must be upgraded first.
        vm.mockCall(settlementLayer, abi.encodeCall(IGetters.getProtocolVersion, ()), abi.encode(protocolVersion));

        vm.expectCall(mockBridgehub, abi.encodeCall(IBridgehubBase.chainRegistrationSender, ()), 0);
        engine.upgradeFromTransition(address(_defaultTransition(0)));
        assertEq(engine.getProtocolVersion(), protocolVersion);
    }

    /// @dev The engine plays the chain diamond and has no AdminFacet, so `getRollupDAManager` is mocked on it.
    function _mockPairAllowed(bool _allowed) internal {
        engine.setDAValidatorPair(l1DAValidator, L2DACommitmentScheme.BLOBS_ZKSYNC_OS);
        vm.mockCall(address(engine), abi.encodeCall(IAdmin.getRollupDAManager, ()), abi.encode(mockRollupDAManager));
        vm.mockCall(
            mockRollupDAManager,
            abi.encodeCall(RollupDAManager.isPairAllowed, (l1DAValidator, L2DACommitmentScheme.BLOBS_ZKSYNC_OS)),
            abi.encode(_allowed)
        );
    }

    function _mockInterop(bool _enabled) internal {
        vm.mockCall(
            mockChainRegistrationSender,
            abi.encodeCall(IChainRegistrationSender.isChainFeatureEnabled, (ETH_CHAIN_ID, INTEROP_FEATURE)),
            abi.encode(_enabled)
        );
    }
}

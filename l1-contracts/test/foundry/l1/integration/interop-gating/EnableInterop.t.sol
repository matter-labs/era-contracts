// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IChainRegistrationSender} from "contracts/core/chain-registration/IChainRegistrationSender.sol";
import {
    INTEROP_FEATURE,
    INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE
} from "contracts/core/chain-registration/ChainFeatures.sol";
import {IAdmin} from "contracts/state-transition/chain-interfaces/IAdmin.sol";
import {IGetters} from "contracts/state-transition/chain-interfaces/IGetters.sol";
import {
    INTEROP_PUBLISHING_DA_MIN_PROTOCOL_MINOR_VERSION,
    L2DACommitmentScheme,
    ProofSystem,
    ZKSYNC_OS_PLONK_VERIFICATION_TYPE
} from "contracts/common/Config.sol";
import {NotMultiProofMode, Unauthorized} from "contracts/common/L1ContractErrors.sol";
import {
    DAValidatorPairNotAllowed,
    InteropAlreadyEnabled,
    InteropCannotBeDisabled,
    ProtocolVersionTooLowForInterop,
    SecondProofSystemNotRequired,
    ZKChainNotRegistered
} from "contracts/core/bridgehub/L1BridgehubErrors.sol";
import {PublishingDANotAllowed} from "contracts/state-transition/L1StateTransitionErrors.sol";

import {InteropGatingDeployer} from "../_SharedInteropGatingDeployer.t.sol";

/// @notice Enabling interop through the `ChainRegistrationSender`, and the preconditions it checks.
/// See {docs/interop-gating.md#enabling-interop} and {docs/chain-features.md}.
contract EnableInteropTest is InteropGatingDeployer {
    uint256 internal constant UNREGISTERED_CHAIN_ID = 123456;

    uint256 internal chainId;
    address internal chain;
    address internal governance;
    IChainRegistrationSender internal sender;

    function setUp() public {
        _deployInteropGatingEcosystem();
        chainId = zkChainIds[0];
        chain = getZKChainAddress(chainId);
        governance = addresses.bridgehubOwnerAddress;
        sender = addresses.chainRegistrationSender;
    }

    function test_enableInterop() public {
        _permanentlyRequireSecondProofSystem(chainId);
        assertFalse(sender.isChainFeatureEnabled(chainId, INTEROP_FEATURE));

        vm.expectEmit(true, true, true, true, address(sender));
        emit IChainRegistrationSender.ChainFeatureSet(chainId, INTEROP_FEATURE, true);
        vm.prank(governance);
        sender.setChainFeatureEnabled(chainId, INTEROP_FEATURE, true);

        assertTrue(sender.isChainFeatureEnabled(chainId, INTEROP_FEATURE));
        assertFalse(sender.isChainFeatureEnabled(zkChainIds[1], INTEROP_FEATURE), "other chains stay disabled");
    }

    /// @notice Governance may enable a chain it trusts for reasons checked offchain: with the waiver, a chain
    /// that neither required its second proof system nor runs in multi-proof mode is enabled. The waiver stays
    /// readable afterwards and can no longer be changed.
    function test_enableInterop_withSecondProofSystemWaiver() public {
        vm.prank(_chainAdmin(chainId));
        IAdmin(chain).setProofSystemStatus(ProofSystem.Zisk, false);

        vm.startPrank(governance);
        sender.setChainFeatureEnabled(chainId, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
        vm.expectEmit(true, true, true, true, address(sender));
        emit IChainRegistrationSender.ChainFeatureSet(chainId, INTEROP_FEATURE, true);
        sender.setChainFeatureEnabled(chainId, INTEROP_FEATURE, true);
        vm.stopPrank();

        assertTrue(sender.isChainFeatureEnabled(chainId, INTEROP_FEATURE));
        assertFalse(IGetters(chain).isSecondProofSystemRequired(), "the chain stays without the requirement");
        assertEq(IGetters(chain).getProofMode(), ZKSYNC_OS_PLONK_VERIFICATION_TYPE, "the chain stays single-proof");

        assertTrue(sender.isChainFeatureEnabled(chainId, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE));
        vm.prank(governance);
        vm.expectRevert(abi.encodeWithSelector(InteropAlreadyEnabled.selector, chainId));
        sender.setChainFeatureEnabled(chainId, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, false);
    }

    /// @notice Enabling is one-way: a later emergency ZiSK-off leaves the chain enabled, and it can be neither
    /// disabled nor enabled again.
    function test_enableInterop_isOneWay() public {
        _enableInterop(chainId);
        vm.prank(governance);
        IAdmin(chain).setProofSystemStatus(ProofSystem.Zisk, false);
        assertTrue(sender.isChainFeatureEnabled(chainId, INTEROP_FEATURE));

        vm.prank(governance);
        vm.expectRevert(abi.encodeWithSelector(InteropCannotBeDisabled.selector, chainId));
        sender.setChainFeatureEnabled(chainId, INTEROP_FEATURE, false);

        vm.prank(governance);
        vm.expectRevert(abi.encodeWithSelector(InteropAlreadyEnabled.selector, chainId));
        sender.setChainFeatureEnabled(chainId, INTEROP_FEATURE, true);

        assertTrue(sender.isChainFeatureEnabled(chainId, INTEROP_FEATURE));
    }

    /// @notice Neither a chain's admin nor the Bridgehub admin can enable interop or grant the waiver.
    function test_enableInterop_revertWhen_notGovernance() public {
        _permanentlyRequireSecondProofSystem(chainId);
        address chainAdmin = makeAddr("chainAdmin");
        vm.prank(_chainAdmin(chainId));
        IAdmin(chain).setPendingAdmin(chainAdmin);
        vm.prank(chainAdmin);
        IAdmin(chain).acceptAdmin();

        _expectEnableInteropRevert(chainAdmin, chainId, abi.encodeWithSelector(Unauthorized.selector, chainAdmin));

        address bridgehubAdmin = addresses.bridgehub.admin();
        assertNotEq(bridgehubAdmin, governance);
        _expectEnableInteropRevert(
            bridgehubAdmin,
            chainId,
            abi.encodeWithSelector(Unauthorized.selector, bridgehubAdmin)
        );
        vm.prank(bridgehubAdmin);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, bridgehubAdmin));
        sender.setChainFeatureEnabled(chainId, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
    }

    function test_enableInterop_revertWhen_chainNotRegistered() public {
        _expectEnableInteropRevert(
            governance,
            UNREGISTERED_CHAIN_ID,
            abi.encodeWithSelector(ZKChainNotRegistered.selector)
        );
    }

    function test_enableInterop_revertWhen_secondProofSystemNotRequired() public {
        _expectEnableInteropRevert(
            governance,
            chainId,
            abi.encodeWithSelector(SecondProofSystemNotRequired.selector, chainId)
        );
    }

    /// @notice A chain on a DA validator pair the RollupDAManager doesn't allow can't be enabled, with or without
    /// the waiver. See {docs/interop-gating.md#publishing-da-requirement}.
    function test_enableInterop_revertWhen_daPairNotAllowed() public {
        _permanentlyRequireSecondProofSystem(chainId);
        vm.prank(_chainAdmin(chainId));
        IAdmin(chain).setDAValidatorPair(makeAddr("validiumL1DAValidator"), L2DACommitmentScheme.EMPTY_NO_DA);
        _expectEnableInteropRevert(
            governance,
            chainId,
            abi.encodeWithSelector(DAValidatorPairNotAllowed.selector, chainId)
        );

        vm.prank(governance);
        sender.setChainFeatureEnabled(chainId, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
        _expectEnableInteropRevert(
            governance,
            chainId,
            abi.encodeWithSelector(DAValidatorPairNotAllowed.selector, chainId)
        );
    }

    /// @notice Once interop is enabled, the chain admin can't switch to a DA validator pair the RollupDAManager
    /// doesn't allow.
    function test_enableInterop_validiumPairRejectedAfterwards() public {
        _enableInterop(chainId);
        (address l1DAValidator, L2DACommitmentScheme scheme) = IGetters(chain).getDAValidatorPair();

        vm.prank(_chainAdmin(chainId));
        vm.expectRevert(PublishingDANotAllowed.selector);
        IAdmin(chain).setDAValidatorPair(makeAddr("validiumL1DAValidator"), L2DACommitmentScheme.EMPTY_NO_DA);

        (address l1DAValidatorAfter, L2DACommitmentScheme schemeAfter) = IGetters(chain).getDAValidatorPair();
        assertEq(l1DAValidatorAfter, l1DAValidator, "the L1 DA validator stays");
        assertEq(uint8(schemeAfter), uint8(scheme), "the commitment scheme stays");
    }

    /// @notice A waiver granted and withdrawn again leaves the requirement in force.
    function test_enableInterop_revertWhen_waiverWithdrawn() public {
        vm.startPrank(governance);
        sender.setChainFeatureEnabled(chainId, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
        sender.setChainFeatureEnabled(chainId, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, false);
        vm.stopPrank();

        _expectEnableInteropRevert(
            governance,
            chainId,
            abi.encodeWithSelector(SecondProofSystemNotRequired.selector, chainId)
        );
    }

    /// @notice A chain under the requirement that runs on a single prover after an emergency ZiSK-off can't be enabled.
    function test_enableInterop_revertWhen_notMultiProofMode() public {
        _permanentlyRequireSecondProofSystem(chainId);
        vm.prank(governance);
        IAdmin(chain).setProofSystemStatus(ProofSystem.Zisk, false);

        _expectEnableInteropRevert(
            governance,
            chainId,
            abi.encodeWithSelector(NotMultiProofMode.selector, ZKSYNC_OS_PLONK_VERIFICATION_TYPE)
        );
    }

    /// @dev A chain on facets older than v0.36.0 can't be enabled, even with the waiver: those facets would let it
    /// leave the publishing DA pair. The protocol version is mocked to isolate the old facet set;
    /// `UpgradeTest_Local` enables a previous release's chain before and after its upgrade.
    function test_enableInterop_withSecondProofSystemWaiver_revertWhen_previousReleaseFacets() public {
        uint32 previousMinorVersion = INTEROP_PUBLISHING_DA_MIN_PROTOCOL_MINOR_VERSION - 1;
        vm.mockCall(
            chain,
            abi.encodeCall(IGetters.getSemverProtocolVersion, ()),
            abi.encode(uint32(0), previousMinorVersion, uint32(0))
        );

        vm.prank(governance);
        sender.setChainFeatureEnabled(chainId, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
        _expectEnableInteropRevert(
            governance,
            chainId,
            abi.encodeWithSelector(ProtocolVersionTooLowForInterop.selector, chainId, previousMinorVersion)
        );
    }

    function _expectEnableInteropRevert(address _caller, uint256 _chainId, bytes memory _revertData) internal {
        vm.prank(_caller);
        vm.expectRevert(_revertData);
        sender.setChainFeatureEnabled(_chainId, INTEROP_FEATURE, true);
        assertFalse(sender.isChainFeatureEnabled(_chainId, INTEROP_FEATURE));
    }

    // add this to be excluded from coverage report
    function test() internal override {}
}

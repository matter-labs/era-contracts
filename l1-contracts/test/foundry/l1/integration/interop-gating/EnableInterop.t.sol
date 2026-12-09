// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IChainRegistrationSender} from "contracts/core/chain-registration/IChainRegistrationSender.sol";
import {
    INTEROP_FEATURE,
    INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE
} from "contracts/core/chain-registration/ChainFeatures.sol";
import {IAdmin} from "contracts/state-transition/chain-interfaces/IAdmin.sol";
import {IGetters} from "contracts/state-transition/chain-interfaces/IGetters.sol";
import {L2DACommitmentScheme, ProofSystem, ZKSYNC_OS_PLONK_VERIFICATION_TYPE} from "contracts/common/Config.sol";
import {NotMultiProofMode, Unauthorized} from "contracts/common/L1ContractErrors.sol";
import {
    InteropAlreadyEnabled,
    InteropCannotBeDisabled,
    PublishingDANotRequired,
    SecondProofSystemNotRequired,
    ZKChainNotRegistered
} from "contracts/core/bridgehub/L1BridgehubErrors.sol";

import {PublishingDANotAllowed} from "contracts/state-transition/L1StateTransitionErrors.sol";

import {InteropGatingDeployer} from "../_SharedInteropGatingDeployer.t.sol";

/// @notice Enabling interop through the `ChainRegistrationSender`, and the preconditions it checks.
/// See {protocol-docs/interop-gating.md#enabling-interop} and {protocol-docs/chain-features.md}.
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
        // The tests below break the other preconditions; the publishing DA ones use the second chain.
        _permanentlyRequirePublishingDA(chainId);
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

    /// @notice A chain that may still switch to a validium DA pair can't be enabled, with or without the waiver.
    /// See {protocol-docs/interop-gating.md#publishing-da-requirement}.
    function test_enableInterop_revertWhen_publishingDANotRequired() public {
        uint256 otherChainId = zkChainIds[1];
        _permanentlyRequireSecondProofSystem(otherChainId);
        _expectEnableInteropRevert(
            governance,
            otherChainId,
            abi.encodeWithSelector(PublishingDANotRequired.selector, otherChainId)
        );

        vm.prank(governance);
        sender.setChainFeatureEnabled(otherChainId, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
        _expectEnableInteropRevert(
            governance,
            otherChainId,
            abi.encodeWithSelector(PublishingDANotRequired.selector, otherChainId)
        );
    }

    /// @notice Once enabled, the chain admin can't move the chain to a DA pair that publishes nothing to L1, so the
    /// interop data of the chain stays reconstructible from L1.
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

    /// @dev A diamond whose facets predate the requirement has no `isSecondProofSystemRequired`, so the proxy reverts
    /// with "F". The getter is mocked to revert that way, isolating the old facet set.
    function test_enableInterop_revertWhen_oldDiamond() public {
        vm.mockCallRevert(chain, abi.encodeCall(IGetters.isSecondProofSystemRequired, ()), bytes("F"));

        _expectEnableInteropRevert(governance, chainId, bytes("F"));
    }

    /// @dev With the waiver the second proof system getter is never read, but the publishing DA one is, and an
    /// old diamond lacks both: it has to be upgraded before it can be enabled. Both getters are mocked to revert
    /// the way the proxy does.
    function test_enableInterop_withSecondProofSystemWaiver_revertWhen_oldDiamond() public {
        vm.mockCallRevert(chain, abi.encodeCall(IGetters.isSecondProofSystemRequired, ()), bytes("F"));
        vm.mockCallRevert(chain, abi.encodeCall(IGetters.isPublishingDARequired, ()), bytes("F"));

        vm.prank(governance);
        sender.setChainFeatureEnabled(chainId, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
        _expectEnableInteropRevert(governance, chainId, bytes("F"));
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

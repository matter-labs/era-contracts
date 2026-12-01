// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IL1MessageRoot} from "contracts/core/message-root/IL1MessageRoot.sol";
import {IChainFeatureGate} from "contracts/core/chain-features/IChainFeatureGate.sol";
import {
    INTEROP_FEATURE,
    INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE
} from "contracts/core/chain-features/ChainFeatures.sol";
import {ChainFeatureIsOneWay} from "contracts/core/chain-features/ChainFeatureErrors.sol";
import {IAdmin} from "contracts/state-transition/chain-interfaces/IAdmin.sol";
import {IGetters} from "contracts/state-transition/chain-interfaces/IGetters.sol";
import {ProofSystem, ZKSYNC_OS_PLONK_VERIFICATION_TYPE} from "contracts/common/Config.sol";
import {NotMultiProofMode, Unauthorized} from "contracts/common/L1ContractErrors.sol";
import {
    InteropAlreadyEnabled,
    SecondProofSystemNotRequired,
    ZKChainNotRegistered
} from "contracts/core/bridgehub/L1BridgehubErrors.sol";

import {InteropGatingDeployer} from "../_SharedInteropGatingDeployer.t.sol";

/// @notice Enabling interop through the `ChainFeatureGate`, and the preconditions `L1MessageRoot.enableInterop`
/// checks. See {protocol-docs/interop-gating.md#enabling-interop} and {protocol-docs/chain-features.md}.
contract EnableInteropTest is InteropGatingDeployer {
    uint256 internal constant UNREGISTERED_CHAIN_ID = 123456;

    uint256 internal chainId;
    address internal chain;
    address internal governance;
    IChainFeatureGate internal gate;

    function setUp() public {
        _deployInteropGatingEcosystem();
        chainId = zkChainIds[0];
        chain = getZKChainAddress(chainId);
        governance = addresses.bridgehubOwnerAddress;
        gate = addresses.chainFeatureGate;
    }

    function test_enableInterop() public {
        _permanentlyRequireSecondProofSystem(chainId);
        assertFalse(gate.isChainFeatureEnabled(chainId, INTEROP_FEATURE));

        vm.expectEmit(true, true, true, true, address(messageRoot));
        emit IL1MessageRoot.InteropEnabled(chainId);
        vm.expectEmit(true, true, true, true, address(gate));
        emit IChainFeatureGate.ChainFeatureSet(chainId, INTEROP_FEATURE, true);
        vm.prank(governance);
        gate.setChainFeatureEnabled(chainId, INTEROP_FEATURE, true);

        assertTrue(messageRoot.isInteropEnabled(chainId));
        assertTrue(gate.isChainFeatureEnabled(chainId, INTEROP_FEATURE), "the gate reads the message root");
        assertFalse(messageRoot.isInteropEnabled(zkChainIds[1]), "other chains stay disabled");
        assertFalse(gate.isChainFeatureEnabled(zkChainIds[1], INTEROP_FEATURE));
    }

    /// @notice Governance may enable a chain it trusts for reasons checked offchain: with the waiver, a chain
    /// that neither required its second proof system nor runs in multi-proof mode is enabled. The waiver stays
    /// readable afterwards and can no longer be changed.
    function test_enableInterop_withSecondProofSystemWaiver() public {
        vm.prank(_chainAdmin(chainId));
        IAdmin(chain).setProofSystemStatus(ProofSystem.Zisk, false);

        vm.startPrank(governance);
        gate.setChainFeatureEnabled(chainId, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
        vm.expectEmit(true, true, true, true, address(messageRoot));
        emit IL1MessageRoot.InteropEnabled(chainId);
        gate.setChainFeatureEnabled(chainId, INTEROP_FEATURE, true);
        vm.stopPrank();

        assertTrue(messageRoot.isInteropEnabled(chainId));
        assertFalse(IGetters(chain).isSecondProofSystemRequired(), "the chain stays without the requirement");
        assertEq(IGetters(chain).getProofMode(), ZKSYNC_OS_PLONK_VERIFICATION_TYPE, "the chain stays single-proof");

        assertTrue(gate.isChainFeatureEnabled(chainId, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE));
        vm.prank(governance);
        vm.expectRevert(abi.encodeWithSelector(InteropAlreadyEnabled.selector, chainId));
        gate.setChainFeatureEnabled(chainId, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, false);
    }

    /// @notice Enabling is one-way: a later emergency ZiSK-off leaves the chain enabled, and it can be neither
    /// disabled nor enabled again.
    function test_enableInterop_isOneWay() public {
        _enableInterop(chainId);
        vm.prank(governance);
        IAdmin(chain).setProofSystemStatus(ProofSystem.Zisk, false);
        assertTrue(messageRoot.isInteropEnabled(chainId));

        vm.prank(governance);
        vm.expectRevert(abi.encodeWithSelector(ChainFeatureIsOneWay.selector, INTEROP_FEATURE));
        gate.setChainFeatureEnabled(chainId, INTEROP_FEATURE, false);

        vm.prank(governance);
        vm.expectRevert(abi.encodeWithSelector(InteropAlreadyEnabled.selector, chainId));
        gate.setChainFeatureEnabled(chainId, INTEROP_FEATURE, true);

        assertTrue(messageRoot.isInteropEnabled(chainId));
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
        gate.setChainFeatureEnabled(chainId, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
    }

    /// @notice The message root takes the call only from the gate, so the feature's rules can't be skipped, by
    /// governance either.
    function test_enableInterop_revertWhen_messageRootCalledDirectly() public {
        _permanentlyRequireSecondProofSystem(chainId);

        vm.prank(governance);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, governance));
        messageRoot.enableInterop(chainId, true);

        assertFalse(messageRoot.isInteropEnabled(chainId));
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

    /// @notice A waiver granted and withdrawn again leaves the requirement in force.
    function test_enableInterop_revertWhen_waiverWithdrawn() public {
        vm.startPrank(governance);
        gate.setChainFeatureEnabled(chainId, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
        gate.setChainFeatureEnabled(chainId, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, false);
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

    /// @dev With the waiver the getter missing on an old diamond is never read, so such a chain can be enabled.
    function test_enableInterop_withSecondProofSystemWaiver_oldDiamond() public {
        vm.mockCallRevert(chain, abi.encodeCall(IGetters.isSecondProofSystemRequired, ()), bytes("F"));

        vm.startPrank(governance);
        gate.setChainFeatureEnabled(chainId, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
        gate.setChainFeatureEnabled(chainId, INTEROP_FEATURE, true);
        vm.stopPrank();

        assertTrue(messageRoot.isInteropEnabled(chainId));
    }

    function testFuzz_isInteropEnabled_unknownChain(uint256 _chainId) public view {
        vm.assume(_chainId != chainId && _chainId != zkChainIds[1]);
        assertFalse(messageRoot.isInteropEnabled(_chainId));
        assertFalse(gate.isChainFeatureEnabled(_chainId, INTEROP_FEATURE));
    }

    function _expectEnableInteropRevert(address _caller, uint256 _chainId, bytes memory _revertData) internal {
        vm.prank(_caller);
        vm.expectRevert(_revertData);
        gate.setChainFeatureEnabled(_chainId, INTEROP_FEATURE, true);
        assertFalse(messageRoot.isInteropEnabled(_chainId));
    }

    // add this to be excluded from coverage report
    function test() internal override {}
}

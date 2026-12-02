// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {ProxyAdmin} from "@openzeppelin/contracts-v4/proxy/transparent/ProxyAdmin.sol";
import {ITransparentUpgradeableProxy} from "@openzeppelin/contracts-v4/proxy/transparent/TransparentUpgradeableProxy.sol";

import {IChainFeatureGate} from "contracts/core/chain-features/IChainFeatureGate.sol";
import {ChainFeatureNotEnabled, UnknownChainFeature} from "contracts/core/chain-features/ChainFeatureErrors.sol";
import {VALIDIUM_FEATURE} from "contracts/core/chain-features/ChainFeatures.sol";
import {IL1Bridgehub} from "contracts/core/bridgehub/IL1Bridgehub.sol";
import {IL2Bridgehub} from "contracts/core/bridgehub/IL2Bridgehub.sol";
import {IAdmin} from "contracts/state-transition/chain-interfaces/IAdmin.sol";
import {IGetters} from "contracts/state-transition/chain-interfaces/IGetters.sol";
import {ETH_TOKEN_ADDRESS, PubdataContent} from "contracts/common/Config.sol";
import {Unauthorized} from "contracts/common/L1ContractErrors.sol";

import {InteropGatingDeployer} from "./_SharedInteropGatingDeployer.t.sol";
import {
    ChainFeatureGateWithTestFeatures,
    L2_TEST_FEATURE
} from "test/foundry/mocks/ChainFeatureGateWithTestFeatures.sol";

/// @notice The `ChainFeatureGate` of a deployed ecosystem, and a feature that is sent to L2 end to end. Enabling
/// interop through the gate is in `EnableInterop.t.sol`. See {protocol-docs/chain-features.md}.
contract ChainFeatureGateTests is InteropGatingDeployer {
    /// @dev Not one the shared deployer picks, so the run leaves the committed config of chain 11 alone.
    uint256 internal constant VALIDIUM_CHAIN_ID = 20;

    uint256 internal chainId;
    uint256 internal peerChainId;
    address internal governance;
    IChainFeatureGate internal gate;

    function setUp() public {
        _deployInteropGatingEcosystem();
        chainId = zkChainIds[0];
        peerChainId = zkChainIds[1];
        governance = addresses.bridgehubOwnerAddress;
        gate = addresses.chainFeatureGate;
    }

    function test_deployment() public view {
        assertEq(addresses.bridgehub.chainFeatureGate(), address(gate));
        assertEq(address(addresses.chainFeatureGate.BRIDGE_HUB()), address(addresses.bridgehub));
    }

    /// @notice The deployed gate knows no feature that is sent to L2.
    function test_revertWhen_unknownFeature() public {
        vm.prank(governance);
        vm.expectRevert(abi.encodeWithSelector(UnknownChainFeature.selector, L2_TEST_FEATURE));
        gate.setChainFeatureEnabled(chainId, L2_TEST_FEATURE, true);
    }

    /// @notice Only the Bridgehub owner or the upgrade authority points the Bridgehub at a gate.
    function test_setChainFeatureGate_revertWhen_bridgehubAdmin() public {
        address bridgehubAdmin = addresses.bridgehub.admin();
        vm.prank(bridgehubAdmin);
        vm.expectRevert();
        addresses.bridgehub.setChainFeatureGate(makeAddr("otherGate"));
        assertEq(addresses.bridgehub.chainFeatureGate(), address(gate));
    }

    /// @notice Enabling a feature that is sent to L2 queues a service transaction setting it on the chain's own L2
    /// Bridgehub, and on no other chain; disabling it sends the new value the same way.
    function test_l2Feature_sentToOwnChain() public {
        _addTestFeatures();
        address bridgehubAdmin = addresses.bridgehub.admin();
        uint256 peerPriorityTxs = IGetters(getZKChainAddress(peerChainId)).getTotalPriorityTxs();

        vm.expectEmit(true, true, false, true, address(gate));
        emit IChainFeatureGate.ChainFeatureSet(chainId, L2_TEST_FEATURE, true);
        vm.recordLogs();
        vm.prank(bridgehubAdmin);
        gate.setChainFeatureEnabled(chainId, L2_TEST_FEATURE, true);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertTrue(gate.isChainFeatureEnabled(chainId, L2_TEST_FEATURE));
        assertFalse(gate.isChainFeatureEnabled(peerChainId, L2_TEST_FEATURE));
        assertEq(
            _priorityTxCalldata(logs, chainId),
            abi.encodeCall(IL2Bridgehub.setChainFeatureEnabled, (L2_TEST_FEATURE, true))
        );
        assertEq(IGetters(getZKChainAddress(peerChainId)).getTotalPriorityTxs(), peerPriorityTxs);

        vm.recordLogs();
        vm.prank(governance);
        gate.setChainFeatureEnabled(chainId, L2_TEST_FEATURE, false);
        logs = vm.getRecordedLogs();

        assertFalse(gate.isChainFeatureEnabled(chainId, L2_TEST_FEATURE));
        assertEq(
            _priorityTxCalldata(logs, chainId),
            abi.encodeCall(IL2Bridgehub.setChainFeatureEnabled, (L2_TEST_FEATURE, false))
        );
    }

    /// @notice A chain's admin can neither set a feature for its own chain nor send one to its L2 around the gate.
    function test_l2Feature_revertWhen_chainAdmin() public {
        _addTestFeatures();
        address chainAdmin = _chainAdmin(chainId);
        assertNotEq(chainAdmin, governance);
        assertNotEq(chainAdmin, addresses.bridgehub.admin());

        vm.prank(chainAdmin);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, chainAdmin));
        gate.setChainFeatureEnabled(chainId, L2_TEST_FEATURE, true);

        vm.prank(chainAdmin);
        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, chainAdmin));
        addresses.chainRegistrationSender.sendChainFeature(chainId, L2_TEST_FEATURE, true);
    }

    /// @notice A chain's admin uses an opt-in only once the Bridgehub admin enables it for the chain, and can still
    /// turn the opt-in off after the feature is disabled again. Validium stands for every opt-in the gate stores.
    function test_chainAdminOptIn_enabledByBridgehubAdmin() public {
        address chain = getZKChainAddress(chainId);
        address chainAdmin = _chainAdmin(chainId);

        vm.prank(chainAdmin);
        vm.expectRevert(abi.encodeWithSelector(ChainFeatureNotEnabled.selector, VALIDIUM_FEATURE));
        IAdmin(chain).setPubdataContent(PubdataContent.LOGS_ONLY);

        vm.prank(addresses.bridgehub.admin());
        gate.setChainFeatureEnabled(chainId, VALIDIUM_FEATURE, true);
        assertFalse(gate.isChainFeatureEnabled(peerChainId, VALIDIUM_FEATURE));
        vm.prank(chainAdmin);
        IAdmin(chain).setPubdataContent(PubdataContent.LOGS_ONLY);
        assertEq(uint8(IGetters(chain).getPubdataContent()), uint8(PubdataContent.LOGS_ONLY));

        vm.prank(governance);
        gate.setChainFeatureEnabled(chainId, VALIDIUM_FEATURE, false);
        vm.prank(chainAdmin);
        IAdmin(chain).setPubdataContent(PubdataContent.FULL_PUBDATA);
        assertEq(uint8(IGetters(chain).getPubdataContent()), uint8(PubdataContent.FULL_PUBDATA));
    }

    /// @notice Registering a chain in validium mode enables its Validium feature, so its admin can set validium DA
    /// right after; a chain registered as a rollup does not get it.
    function test_registerZKChain_validiumModeEnablesValidium() public {
        uint256 validiumChainId = _deployZKChainInner(ETH_TOKEN_ADDRESS, VALIDIUM_CHAIN_ID, true);
        assertTrue(gate.isChainFeatureEnabled(validiumChainId, VALIDIUM_FEATURE));
        assertFalse(gate.isChainFeatureEnabled(chainId, VALIDIUM_FEATURE));
        assertFalse(gate.isChainFeatureEnabled(peerChainId, VALIDIUM_FEATURE));

        address chain = getZKChainAddress(validiumChainId);
        vm.prank(_chainAdmin(validiumChainId));
        IAdmin(chain).setPubdataContent(PubdataContent.LOGS_ONLY);
        assertEq(uint8(IGetters(chain).getPubdataContent()), uint8(PubdataContent.LOGS_ONLY));
    }

    /// @dev Upgrades the gate to one that also knows the test features, as an upgrade that ships a feature would.
    function _addTestFeatures() internal {
        address implementation = address(
            new ChainFeatureGateWithTestFeatures(IL1Bridgehub(address(addresses.bridgehub)))
        );
        ProxyAdmin proxyAdmin = ProxyAdmin(ecosystemAddresses.shared.transparentProxyAdmin);
        vm.prank(proxyAdmin.owner());
        proxyAdmin.upgrade(ITransparentUpgradeableProxy(address(gate)), implementation);
    }

    // add this to be excluded from coverage report
    function test() internal override {}
}

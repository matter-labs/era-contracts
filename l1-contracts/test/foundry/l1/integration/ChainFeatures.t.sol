// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {ProxyAdmin} from "@openzeppelin/contracts-v4/proxy/transparent/ProxyAdmin.sol";
import {ITransparentUpgradeableProxy} from "@openzeppelin/contracts-v4/proxy/transparent/TransparentUpgradeableProxy.sol";

import {IChainRegistrationSender} from "contracts/core/chain-registration/IChainRegistrationSender.sol";
import {TRANSACTION_FILTERING_FEATURE, VALIDIUM_FEATURE} from "contracts/core/chain-registration/ChainFeatures.sol";
import {ChainFeatureNotEnabled} from "contracts/state-transition/L1StateTransitionErrors.sol";
import {IBridgehubBase} from "contracts/core/bridgehub/IBridgehubBase.sol";
import {IL2Bridgehub} from "contracts/core/bridgehub/IL2Bridgehub.sol";
import {IAdmin} from "contracts/state-transition/chain-interfaces/IAdmin.sol";
import {IGetters} from "contracts/state-transition/chain-interfaces/IGetters.sol";
import {ETH_TOKEN_ADDRESS, PubdataContent} from "contracts/common/Config.sol";
import {ChainAdminOwnable} from "contracts/governance/ChainAdminOwnable.sol";
import {IChainAdminOwnable} from "contracts/governance/IChainAdminOwnable.sol";
import {PrividiumTransactionFilterer} from "contracts/transactionFilterer/PrividiumTransactionFilterer.sol";

import {IChainTypeManager} from "contracts/state-transition/IChainTypeManager.sol";
import {SemVer} from "contracts/common/libraries/SemVer.sol";

import {AdminFunctions} from "deploy-scripts/AdminFunctions.s.sol";
import {DeployPrividiumTransactionFilterer} from "deploy-scripts/DeployPrividiumTransactionFilterer.s.sol";
import {DeployGatewayTransactionFilterer} from "deploy-scripts/gateway/DeployGatewayTransactionFilterer.s.sol";
import {ProtocolVersionFeatures} from "deploy-scripts/utils/ProtocolVersionFeatures.sol";

import {InteropGatingDeployer} from "./_SharedInteropGatingDeployer.t.sol";
import {
    ChainRegistrationSenderWithTestFeatures,
    L2_TEST_FEATURE
} from "test/foundry/mocks/ChainRegistrationSenderWithTestFeatures.sol";

/// @notice The chain features of a deployed ecosystem's `ChainRegistrationSender`, and a feature that is sent to L2
/// end to end. Enabling interop is in `EnableInterop.t.sol`. See {protocol-docs/chain-features.md}.
contract ChainFeaturesTests is InteropGatingDeployer {
    /// @dev Not one the shared deployer picks, so the run leaves the committed config of chain 11 alone.
    uint256 internal constant VALIDIUM_CHAIN_ID = 20;

    uint256 internal chainId;
    uint256 internal peerChainId;
    address internal governance;
    IChainRegistrationSender internal sender;

    function setUp() public {
        _deployInteropGatingEcosystem();
        chainId = zkChainIds[0];
        peerChainId = zkChainIds[1];
        governance = addresses.bridgehubOwnerAddress;
        sender = addresses.chainRegistrationSender;
    }

    /// @notice Enabling a feature that is sent to L2 queues a service transaction setting it on the chain's own L2
    /// Bridgehub, and on no other chain; disabling it sends the new value the same way.
    function test_l2Feature_sentToOwnChain() public {
        _addTestFeatures();
        address bridgehubAdmin = addresses.bridgehub.admin();
        uint256 peerPriorityTxs = IGetters(getZKChainAddress(peerChainId)).getTotalPriorityTxs();

        vm.expectEmit(true, true, false, true, address(sender));
        emit IChainRegistrationSender.ChainFeatureSet(chainId, L2_TEST_FEATURE, true);
        vm.recordLogs();
        vm.prank(bridgehubAdmin);
        sender.setChainFeatureEnabled(chainId, L2_TEST_FEATURE, true);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertTrue(sender.isChainFeatureEnabled(chainId, L2_TEST_FEATURE));
        assertFalse(sender.isChainFeatureEnabled(peerChainId, L2_TEST_FEATURE));
        assertEq(
            _priorityTxCalldata(logs, chainId),
            abi.encodeCall(IL2Bridgehub.setChainFeatureEnabled, (L2_TEST_FEATURE, true))
        );
        assertEq(IGetters(getZKChainAddress(peerChainId)).getTotalPriorityTxs(), peerPriorityTxs);

        vm.recordLogs();
        vm.prank(governance);
        sender.setChainFeatureEnabled(chainId, L2_TEST_FEATURE, false);
        logs = vm.getRecordedLogs();

        assertFalse(sender.isChainFeatureEnabled(chainId, L2_TEST_FEATURE));
        assertEq(
            _priorityTxCalldata(logs, chainId),
            abi.encodeCall(IL2Bridgehub.setChainFeatureEnabled, (L2_TEST_FEATURE, false))
        );
    }

    /// @notice A chain's admin uses an opt-in only once the Bridgehub admin enables it for the chain, and can still
    /// turn the opt-in off after the feature is disabled again. Validium stands for every opt-in.
    function test_chainAdminOptIn_enabledByBridgehubAdmin() public {
        address chain = getZKChainAddress(chainId);
        address chainAdmin = _chainAdmin(chainId);

        vm.prank(chainAdmin);
        vm.expectRevert(abi.encodeWithSelector(ChainFeatureNotEnabled.selector, VALIDIUM_FEATURE));
        IAdmin(chain).setPubdataContent(PubdataContent.LOGS_ONLY);

        vm.prank(addresses.bridgehub.admin());
        sender.setChainFeatureEnabled(chainId, VALIDIUM_FEATURE, true);
        assertFalse(sender.isChainFeatureEnabled(peerChainId, VALIDIUM_FEATURE));
        vm.prank(chainAdmin);
        IAdmin(chain).setPubdataContent(PubdataContent.LOGS_ONLY);
        assertEq(uint8(IGetters(chain).getPubdataContent()), uint8(PubdataContent.LOGS_ONLY));

        vm.prank(governance);
        sender.setChainFeatureEnabled(chainId, VALIDIUM_FEATURE, false);
        vm.prank(chainAdmin);
        IAdmin(chain).setPubdataContent(PubdataContent.FULL_PUBDATA);
        assertEq(uint8(IGetters(chain).getPubdataContent()), uint8(PubdataContent.FULL_PUBDATA));
    }

    /// @notice Registering a chain in validium mode enables its Validium feature, so its admin can set validium DA
    /// right after; a chain registered as a rollup does not get it.
    function test_registerZKChain_validiumModeEnablesValidium() public {
        uint256 validiumChainId = _deployZKChainInner(ETH_TOKEN_ADDRESS, VALIDIUM_CHAIN_ID, true);
        assertTrue(sender.isChainFeatureEnabled(validiumChainId, VALIDIUM_FEATURE));
        assertFalse(sender.isChainFeatureEnabled(chainId, VALIDIUM_FEATURE));
        assertFalse(sender.isChainFeatureEnabled(peerChainId, VALIDIUM_FEATURE));

        address chain = getZKChainAddress(validiumChainId);
        vm.prank(_chainAdmin(validiumChainId));
        IAdmin(chain).setPubdataContent(PubdataContent.LOGS_ONLY);
        assertEq(uint8(IGetters(chain).getPubdataContent()), uint8(PubdataContent.LOGS_ONLY));
    }

    /// @notice On a CTM from before chain features, registering a chain in validium mode skips the Validium step: the
    /// sender there has no feature methods, which the mocked revert stands for.
    function test_registerZKChain_validiumSkippedBeforeChainFeatures() public {
        vm.mockCall(
            address(addresses.chainTypeManager),
            abi.encodeCall(IChainTypeManager.protocolVersion, ()),
            abi.encode(SemVer.packSemVer(0, ProtocolVersionFeatures.CHAIN_FEATURES - 1, 0))
        );
        vm.mockCallRevert(address(sender), abi.encodeWithSelector(sender.setChainFeatureEnabled.selector), "");

        uint256 validiumChainId = _deployZKChainInner(ETH_TOKEN_ADDRESS, VALIDIUM_CHAIN_ID, true);

        vm.clearMockedCalls();
        assertNotEq(getZKChainAddress(validiumChainId), address(0));
        assertFalse(sender.isChainFeatureEnabled(validiumChainId, VALIDIUM_FEATURE));
    }

    /// @notice Prividium onboarding enables the chain's Transaction filtering through the Bridgehub admin before it
    /// sets the filterer, which the chain's admin can't do without the feature; for a chain that already has the
    /// feature, the step sends nothing.
    function test_prividiumOnboarding_enablesTransactionFiltering() public {
        address chain = getZKChainAddress(chainId);
        DeployPrividiumTransactionFilterer script = new DeployPrividiumTransactionFilterer();

        vm.prank(_chainAdmin(chainId));
        vm.expectRevert(abi.encodeWithSelector(ChainFeatureNotEnabled.selector, TRANSACTION_FILTERING_FEATURE));
        IAdmin(chain).setTransactionFilterer(makeAddr("filterer"));

        _handAdminToChainAdminOwnable(chain);
        vm.expectEmit(true, true, true, true, address(sender));
        emit IChainRegistrationSender.ChainFeatureSet(chainId, TRANSACTION_FILTERING_FEATURE, true);
        script.run(address(addresses.bridgehub), chainId, true);

        assertTrue(sender.isChainFeatureEnabled(chainId, TRANSACTION_FILTERING_FEATURE));
        assertFalse(sender.isChainFeatureEnabled(peerChainId, TRANSACTION_FILTERING_FEATURE));
        address filterer = IGetters(chain).getTransactionFilterer();
        assertNotEq(filterer, address(0));
        assertTrue(PrividiumTransactionFilterer(filterer).depositsAllowed());

        vm.recordLogs();
        script.enableTransactionFiltering(address(addresses.bridgehub), chainId);
        assertEq(vm.getRecordedLogs().length, 0, "nothing is sent again");
    }

    /// @notice The Gateway filterer helper enables the chain's Transaction filtering before it sets the filterer.
    function test_gatewayFiltererHelper_enablesTransactionFiltering() public {
        address chain = getZKChainAddress(chainId);
        _handAdminToChainAdminOwnable(chain);

        new DeployGatewayTransactionFilterer().deployAndSetOnChain(address(addresses.bridgehub), chainId);

        assertTrue(sender.isChainFeatureEnabled(chainId, TRANSACTION_FILTERING_FEATURE));
        assertNotEq(IGetters(chain).getTransactionFilterer(), address(0));
    }

    /// @notice On a CTM from before chain features, enabling Transaction filtering sends nothing: the sender there has
    /// no feature methods, which the mocked revert stands for.
    function test_enableTransactionFiltering_skippedBeforeChainFeatures() public {
        address ctm = addresses.bridgehub.chainTypeManager(chainId);
        vm.mockCall(
            ctm,
            abi.encodeCall(IChainTypeManager.protocolVersion, ()),
            abi.encode(SemVer.packSemVer(0, ProtocolVersionFeatures.CHAIN_FEATURES - 1, 0))
        );
        vm.mockCallRevert(address(sender), abi.encodeWithSelector(sender.isChainFeatureEnabled.selector), "");

        vm.recordLogs();
        new AdminFunctions().enableTransactionFiltering(address(addresses.bridgehub), chainId);
        assertEq(vm.getRecordedLogs().length, 0, "nothing is sent");

        vm.clearMockedCalls();
        assertFalse(sender.isChainFeatureEnabled(chainId, TRANSACTION_FILTERING_FEATURE));
    }

    /// @dev `DeployPrividiumTransactionFilterer` sets the filterer through the chain's `ChainAdmin`, while the test
    /// chains' admin is an EOA.
    function _handAdminToChainAdminOwnable(address _chain) internal {
        ChainAdminOwnable chainAdmin = new ChainAdminOwnable(makeAddr("chainAdminOwner"), address(0));
        vm.prank(IGetters(_chain).getAdmin());
        IAdmin(_chain).setPendingAdmin(address(chainAdmin));
        IChainAdminOwnable.Call[] memory calls = new IChainAdminOwnable.Call[](1);
        calls[0] = IChainAdminOwnable.Call({target: _chain, value: 0, data: abi.encodeCall(IAdmin.acceptAdmin, ())});
        vm.prank(chainAdmin.owner());
        chainAdmin.multicall(calls, true);
    }

    /// @dev Upgrades the sender to one that also knows the test feature, as an upgrade that ships a feature would.
    function _addTestFeatures() internal {
        address implementation = address(
            new ChainRegistrationSenderWithTestFeatures(IBridgehubBase(address(addresses.bridgehub)))
        );
        ProxyAdmin proxyAdmin = ProxyAdmin(ecosystemAddresses.shared.transparentProxyAdmin);
        vm.prank(proxyAdmin.owner());
        proxyAdmin.upgrade(ITransparentUpgradeableProxy(address(sender)), implementation);
    }

    // add this to be excluded from coverage report
    function test() internal override {}
}

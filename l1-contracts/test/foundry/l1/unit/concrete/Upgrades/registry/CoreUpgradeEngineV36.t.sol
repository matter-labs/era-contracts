// SPDX-License-Identifier: MIT

pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ProxyAdmin} from "@openzeppelin/contracts-v4/proxy/transparent/ProxyAdmin.sol";
import {
    ITransparentUpgradeableProxy,
    TransparentUpgradeableProxy
} from "@openzeppelin/contracts-v4/proxy/transparent/TransparentUpgradeableProxy.sol";

import {L1Bridgehub} from "contracts/core/bridgehub/L1Bridgehub.sol";
import {IL1Bridgehub} from "contracts/core/bridgehub/IL1Bridgehub.sol";
import {IBridgehubBase} from "contracts/core/bridgehub/IBridgehubBase.sol";
import {ChainFeatureGate} from "contracts/core/chain-features/ChainFeatureGate.sol";
import {ChainRegistrationSender} from "contracts/core/chain-registration/ChainRegistrationSender.sol";
import {ChainFeatureGateMisconfigured} from "contracts/core/chain-features/ChainFeatureErrors.sol";
import {CoreUpgrade_v36} from "deploy-scripts/upgrade/v36/CoreUpgrade_v36.s.sol";
import {BRIDGEHUB_CHAIN_FEATURE_GATE_SLOT} from "deploy-scripts/utils/StorageSlots.sol";
import {CoreUpgradeExecutor} from "contracts/upgrades/registry/executors/CoreUpgradeExecutor.sol";
import {CoreUpgradeEngineV36} from "contracts/upgrades/registry/engines/CoreUpgradeEngineV36.sol";
import {ProxyUpgradeTransition} from "contracts/upgrades/registry/objects/ProxyUpgradeTransition.sol";
import {IProxyUpgradeTransition} from "contracts/upgrades/registry/objects/IProxyUpgradeTransition.sol";
import {
    ProxyUpgradeDomain,
    ProxyUpgradeRow,
    ProxyUpgradeTransitionManifest
} from "contracts/upgrades/registry/RegistryTypes.sol";
import {
    L1_ECOSYSTEM_CONTRACT_COUNT,
    L1EcosystemContract
} from "contracts/upgrades/registry/libraries/ContractIdentifiers.sol";
import {Unauthorized, ZeroAddress} from "contracts/common/L1ContractErrors.sol";

contract CoreUpgradeV36CalldataHarness is CoreUpgrade_v36 {
    function engineArgs(address _bridgehub, address _target) external returns (bytes memory) {
        coreAddresses.bridgehub.proxies.bridgehub = _bridgehub;
        coreAddresses.bridgehub.implementations.chainFeatureGate = _target;
        return getCreationCalldata("CoreUpgradeEngineV36");
    }
}

/// @notice `CoreUpgradeEngineV36`, applied through a real `CoreUpgradeExecutor` to a real Bridgehub proxy: in the
///         leg that swaps the Bridgehub, the engine deploys the `ChainFeatureGate` proxy and points the Bridgehub
///         at it. The edge from a previous release's ecosystem is in `UpgradeTest_Local.t.sol`.
contract CoreUpgradeEngineV36Test is Test {
    address internal governance = makeAddr("governance");

    ProxyAdmin internal proxyAdmin;
    CoreUpgradeExecutor internal coreExecutor;
    L1Bridgehub internal bridgehubImpl;
    L1Bridgehub internal bridgehub;
    address internal gateImpl;

    function setUp() public {
        proxyAdmin = new ProxyAdmin();
        coreExecutor = new CoreUpgradeExecutor(governance, proxyAdmin);
        proxyAdmin.transferOwnership(address(coreExecutor));

        bridgehubImpl = new L1Bridgehub(governance, 100);
        bridgehub = L1Bridgehub(
            address(
                new TransparentUpgradeableProxy(
                    address(bridgehubImpl),
                    address(proxyAdmin),
                    abi.encodeCall(L1Bridgehub.initialize, (governance))
                )
            )
        );
        gateImpl = address(new ChainFeatureGate(IL1Bridgehub(address(bridgehub))));
    }

    function test_constructor_revertWhen_zeroAddress() public {
        vm.expectRevert(ZeroAddress.selector);
        new CoreUpgradeEngineV36(IL1Bridgehub(address(0)), gateImpl, address(0));
        vm.expectRevert(ZeroAddress.selector);
        new CoreUpgradeEngineV36(IL1Bridgehub(address(bridgehub)), address(0), address(0));
    }

    /// @notice The real v36 prepare encodes zero before the gate exists, then pins the live implementation on a
    ///         patch. The engine's constructor arguments are not supplied by an operator.
    function test_preparePinsTheLiveGateImplementation() public {
        CoreUpgradeV36CalldataHarness prepare = new CoreUpgradeV36CalldataHarness();
        (address namedBridgehub, address target, address source) = abi.decode(
            prepare.engineArgs(address(bridgehub), gateImpl),
            (address, address, address)
        );
        assertEq(namedBridgehub, address(bridgehub));
        assertEq(target, gateImpl);
        assertEq(source, address(0));

        (IProxyUpgradeTransition transition, ) = _transition(gateImpl);
        vm.prank(governance);
        coreExecutor.applyL1Upgrade(transition);

        address nextGateImpl = address(new ChainFeatureGate(IL1Bridgehub(address(bridgehub))));
        (, target, source) = abi.decode(
            prepare.engineArgs(address(bridgehub), nextGateImpl),
            (address, address, address)
        );
        assertEq(target, nextGateImpl);
        assertEq(source, gateImpl);
    }

    /// @notice The leg swaps the Bridgehub, deploys the gate's proxy under the ecosystem `ProxyAdmin` and wires
    ///         it, with no governance call to the Bridgehub.
    function test_deploysAndWiresTheChainFeatureGate() public {
        assertEq(bridgehub.chainFeatureGate(), address(0));
        (IProxyUpgradeTransition transition, address newImpl) = _transition(gateImpl);

        vm.prank(governance);
        coreExecutor.applyL1Upgrade(transition);

        ITransparentUpgradeableProxy gate = ITransparentUpgradeableProxy(bridgehub.chainFeatureGate());
        assertTrue(address(gate) != address(0), "the engine wired a gate");
        assertEq(proxyAdmin.getProxyAdmin(gate), address(proxyAdmin), "the ecosystem ProxyAdmin administers the gate");
        assertEq(proxyAdmin.getProxyImplementation(gate), gateImpl, "the gate runs the engine's implementation");
        assertEq(
            address(uint160(uint256(vm.load(address(bridgehub), BRIDGEHUB_CHAIN_FEATURE_GATE_SLOT)))),
            address(gate),
            "the prepare reads the Bridgehub's gate slot"
        );
        assertEq(address(ChainFeatureGate(address(gate)).BRIDGE_HUB()), address(bridgehub));
        assertEq(
            proxyAdmin.getProxyImplementation(ITransparentUpgradeableProxy(address(bridgehub))),
            newImpl,
            "the row is applied"
        );
        assertEq(bridgehub.owner(), governance, "governance still owns the Bridgehub");
        assertEq(proxyAdmin.owner(), address(coreExecutor), "the executor still owns the ProxyAdmin");
    }

    /// @notice A transition applied again finds the gate and keeps it.
    function test_appliedAgain_keepsTheChainFeatureGate() public {
        (IProxyUpgradeTransition transition, ) = _transition(gateImpl);

        vm.prank(governance);
        coreExecutor.applyL1Upgrade(transition);
        address gate = bridgehub.chainFeatureGate();

        vm.prank(governance);
        coreExecutor.applyL1Upgrade(transition);
        assertEq(bridgehub.chainFeatureGate(), gate, "no second gate");
    }

    /// @notice A later v36 patch deploys a new gate implementation under a new salt. Its core leg upgrades the
    ///         existing gate proxy, leaving its address unchanged.
    function test_patchUpgradesTheExistingChainFeatureGate() public {
        (IProxyUpgradeTransition firstTransition, address firstBridgehubImpl) = _transition(gateImpl);
        vm.prank(governance);
        coreExecutor.applyL1Upgrade(firstTransition);

        address gate = bridgehub.chainFeatureGate();
        bridgehubImpl = L1Bridgehub(firstBridgehubImpl);
        address nextGateImpl = address(new ChainFeatureGate(IL1Bridgehub(address(bridgehub))));
        (IProxyUpgradeTransition patchTransition, ) = _transition(nextGateImpl);

        vm.prank(governance);
        coreExecutor.applyL1Upgrade(patchTransition);

        assertEq(bridgehub.chainFeatureGate(), gate, "the patch keeps the gate proxy");
        assertEq(proxyAdmin.getProxyImplementation(ITransparentUpgradeableProxy(gate)), nextGateImpl);
    }

    /// @notice Replaying the old core transition after another core-only leg moved the gate must not downgrade it.
    function test_staleCoreReplayCannotDowngradeTheGate() public {
        (IProxyUpgradeTransition firstTransition, ) = _transition(gateImpl);
        vm.prank(governance);
        coreExecutor.applyL1Upgrade(firstTransition);

        address gate = bridgehub.chainFeatureGate();
        address nextGateImpl = address(new ChainFeatureGate(IL1Bridgehub(address(bridgehub))));
        IProxyUpgradeTransition laterTransition = _gateOnlyTransition(nextGateImpl, gateImpl);
        vm.prank(governance);
        coreExecutor.applyL1Upgrade(laterTransition);

        vm.prank(governance);
        vm.expectRevert(abi.encodeWithSelector(ChainFeatureGateMisconfigured.selector, gate));
        coreExecutor.applyL1Upgrade(firstTransition);
        assertEq(proxyAdmin.getProxyImplementation(ITransparentUpgradeableProxy(gate)), nextGateImpl);
    }

    /// @notice A Bridgehub that already names a gate for another Bridgehub fails the leg before that gate can
    ///         be upgraded. A proxy under another `ProxyAdmin` and a non-proxy also fail.
    function test_revertWhen_bridgehubNamesAnotherGate() public {
        (IProxyUpgradeTransition transition, ) = _transition(gateImpl);

        address otherImplementation = address(new ChainFeatureGate(IL1Bridgehub(makeAddr("otherBridgehub"))));
        address gate = address(new TransparentUpgradeableProxy(otherImplementation, address(proxyAdmin), ""));
        _expectLegReverts(transition, gate, abi.encodeWithSelector(ChainFeatureGateMisconfigured.selector, gate));

        // Built before the pointer moved, so its source pin rejects this proxy; the BRIDGE_HUB check alone would not.
        address senderImpl = address(new ChainRegistrationSender(IBridgehubBase(address(bridgehub))));
        gate = address(new TransparentUpgradeableProxy(senderImpl, address(proxyAdmin), ""));
        _expectLegReverts(transition, gate, abi.encodeWithSelector(ChainFeatureGateMisconfigured.selector, gate));

        gate = address(new TransparentUpgradeableProxy(gateImpl, address(new ProxyAdmin()), ""));
        _expectLegReverts(transition, gate, "");

        _expectLegReverts(transition, makeAddr("notAProxy"), "");
    }

    /// @notice A gate the Bridgehub named before the prepare fails the leg if it serves another Bridgehub, even
    ///         though the prepare pinned its implementation as the source.
    function test_revertWhen_pinnedGateServesAnotherBridgehub() public {
        address otherImplementation = address(new ChainFeatureGate(IL1Bridgehub(makeAddr("otherBridgehub"))));
        address gate = address(new TransparentUpgradeableProxy(otherImplementation, address(proxyAdmin), ""));
        vm.prank(governance);
        bridgehub.setChainFeatureGate(gate);

        (IProxyUpgradeTransition transition, ) = _transition(gateImpl);
        _expectLegReverts(transition, gate, abi.encodeWithSelector(ChainFeatureGateMisconfigured.selector, gate));
    }

    /// @notice A patch pinned to the live gate fails the leg if the Bridgehub's gate was cleared after the prepare,
    ///         rather than deploying a second gate without the first one's per-chain features.
    function test_revertWhen_gateClearedAfterPrepare() public {
        (IProxyUpgradeTransition firstTransition, ) = _transition(gateImpl);
        vm.prank(governance);
        coreExecutor.applyL1Upgrade(firstTransition);

        IProxyUpgradeTransition patchTransition = _gateOnlyTransition(
            address(new ChainFeatureGate(IL1Bridgehub(address(bridgehub)))),
            gateImpl
        );
        _expectLegReverts(
            patchTransition,
            address(0),
            abi.encodeWithSelector(ChainFeatureGateMisconfigured.selector, address(0))
        );
    }

    /// @notice An implementation built for another Bridgehub fails the leg, and nothing is left behind.
    function test_revertWhen_implementationServesAnotherBridgehub() public {
        address foreignImpl = address(new ChainFeatureGate(IL1Bridgehub(makeAddr("otherBridgehub"))));
        (IProxyUpgradeTransition transition, ) = _transition(foreignImpl);

        vm.prank(governance);
        vm.expectPartialRevert(ChainFeatureGateMisconfigured.selector);
        coreExecutor.applyL1Upgrade(transition);

        assertEq(bridgehub.chainFeatureGate(), address(0), "the leg reverted as a whole");
    }

    /// @notice The engine holds no authority of its own: called directly it cannot point the Bridgehub anywhere.
    function test_revertWhen_calledOutsideTheExecutor() public {
        (IProxyUpgradeTransition transition, ) = _transition(gateImpl);
        address engine = transition.proxyUpgradeEngine();

        vm.expectRevert(abi.encodeWithSelector(Unauthorized.selector, engine));
        vm.prank(engine);
        bridgehub.setChainFeatureGate(makeAddr("gate"));
    }

    /// @dev Governance points the Bridgehub at `_gate`, then the leg must revert, with `_revertData` when given.
    function _expectLegReverts(
        IProxyUpgradeTransition _coreTransition,
        address _gate,
        bytes memory _revertData
    ) internal {
        vm.prank(governance);
        bridgehub.setChainFeatureGate(_gate);

        vm.prank(governance);
        if (_revertData.length == 0) {
            vm.expectRevert();
        } else {
            vm.expectRevert(_revertData);
        }
        coreExecutor.applyL1Upgrade(_coreTransition);
        assertEq(bridgehub.chainFeatureGate(), _gate, "the leg reverted as a whole");
    }

    /// @dev A core transition that swaps the Bridgehub and pins a `CoreUpgradeEngineV36` over `_gateImpl`.
    function _transition(address _gateImpl) internal returns (IProxyUpgradeTransition transition, address newImpl) {
        newImpl = address(new L1Bridgehub(governance, 100));
        ProxyUpgradeRow[] memory inventory = new ProxyUpgradeRow[](L1_ECOSYSTEM_CONTRACT_COUNT);
        inventory[uint256(L1EcosystemContract.L1Bridgehub)] = ProxyUpgradeRow({
            proxy: address(bridgehub),
            expectedOldImpl: address(bridgehubImpl),
            implNew: newImpl,
            callInitializeUpgrade: false
        });
        transition = new ProxyUpgradeTransition(
            ProxyUpgradeTransitionManifest({
                domain: ProxyUpgradeDomain.Core,
                proxyUpgrades: inventory,
                proxyUpgradeEngine: address(
                    new CoreUpgradeEngineV36(IL1Bridgehub(address(bridgehub)), _gateImpl, _currentGateImplementation())
                )
            })
        );
    }

    function _gateOnlyTransition(
        address _gateImpl,
        address _expectedGateImpl
    ) internal returns (IProxyUpgradeTransition) {
        return
            new ProxyUpgradeTransition(
                ProxyUpgradeTransitionManifest({
                    domain: ProxyUpgradeDomain.Core,
                    proxyUpgrades: new ProxyUpgradeRow[](L1_ECOSYSTEM_CONTRACT_COUNT),
                    proxyUpgradeEngine: address(
                        new CoreUpgradeEngineV36(IL1Bridgehub(address(bridgehub)), _gateImpl, _expectedGateImpl)
                    )
                })
            );
    }

    function _currentGateImplementation() internal view returns (address) {
        address gate = bridgehub.chainFeatureGate();
        return gate == address(0) ? address(0) : proxyAdmin.getProxyImplementation(ITransparentUpgradeableProxy(gate));
    }

    // add this to be excluded from coverage report
    function test() internal virtual {}
}

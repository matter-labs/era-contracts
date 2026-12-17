// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";

import {ProxyAdmin} from "@openzeppelin/contracts-v4/proxy/transparent/ProxyAdmin.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts-v4/proxy/transparent/TransparentUpgradeableProxy.sol";

import {UpgradeSafetyChecks} from "deploy-scripts/upgrade/default-upgrade/UpgradeSafetyChecks.sol";
import {DefaultCoreUpgrade} from "deploy-scripts/upgrade/default-upgrade/DefaultCoreUpgrade.s.sol";
import {DefaultCTMUpgrade} from "deploy-scripts/upgrade/default-upgrade/DefaultCTMUpgrade.s.sol";
import {CoreUpgrade_v36} from "deploy-scripts/upgrade/v36/CoreUpgrade_v36.s.sol";
import {Utils} from "deploy-scripts/utils/Utils.sol";
import {MAINNET_CHAIN_ID, SEPOLIA_CHAIN_ID} from "contracts/common/Config.sol";
import {ProxyUpgradeRow} from "contracts/upgrades/registry/RegistryTypes.sol";
import {CTMContract} from "contracts/upgrades/registry/libraries/ContractIdentifiers.sol";
import {MultisigCommitter} from "contracts/state-transition/validators/MultisigCommitter.sol";
import {ValidatorTimelock} from "contracts/state-transition/validators/ValidatorTimelock.sol";
import {IBridgehubBase} from "contracts/core/bridgehub/IBridgehubBase.sol";
import {IChainTypeManager} from "contracts/state-transition/IChainTypeManager.sol";
import {IGetters} from "contracts/state-transition/chain-interfaces/IGetters.sol";
import {SemVer} from "contracts/common/libraries/SemVer.sol";
import {DummyBridgehub} from "contracts/dev-contracts/test/DummyBridgehub.sol";
import {L1NativeTokenVault} from "contracts/bridge/ntv/L1NativeTokenVault.sol";
import {IL1Nullifier} from "contracts/bridge/interfaces/IL1Nullifier.sol";

/// @dev The library is `internal`; this harness is the only way to call it from a test.
contract UpgradeSafetyChecksHarness {
    function requireValidatorTimelockAtVersion2(address _proxy) external view {
        UpgradeSafetyChecks.requireValidatorTimelockAtVersion2(_proxy);
    }

    function requireCoreUpgradeTargetHasNoLegacyChains(address _bridgehub) external view {
        UpgradeSafetyChecks.requireCoreUpgradeTargetHasNoLegacyChains(_bridgehub);
    }
}

/// @dev A vault still holding the pending flag v0.35.0's initializer set for a chain. No v0.36.0 call sets one, so the
///      helper writes the deprecated mapping itself, through the vault's own storage layout.
contract L1NativeTokenVaultWithV35PendingChain is L1NativeTokenVault {
    constructor() L1NativeTokenVault(address(0), address(0), IL1Nullifier(address(0))) {}

    function markPendingAsV35Did(uint256 _chainId) external {
        __DEPRECATED_chainBalanceBackfillPending[_chainId] = true;
    }

    // add this to be excluded from coverage report
    function test() internal virtual {}
}

/// @dev Stubs what the core prepare does after its safety check (deploying the ecosystem, saving the output), which
///      these tests don't need, and records whether it got that far.
contract DefaultCoreUpgradeSafetyCheckHarness is DefaultCoreUpgrade {
    bool public reachedDeployment;

    function setBridgehub(address _bridgehub) external {
        coreAddresses.bridgehub.proxies.bridgehub = _bridgehub;
    }

    function deployNewEcosystemContractsL1() public override {
        reachedDeployment = true;
    }

    function deployEcosystemUpgradeObjects() public override {}

    function saveOutput(string memory) internal override {}
}

/// @dev The v0.36.0 core prepare with the same stubs as {DefaultCoreUpgradeSafetyCheckHarness}.
// solhint-disable-next-line contract-name-capwords
contract CoreUpgradeV36SafetyCheckHarness is CoreUpgrade_v36 {
    bool public reachedDeployment;

    function setBridgehubAndVault(address _bridgehub, address _nativeTokenVault) external {
        coreAddresses.bridgehub.proxies.bridgehub = _bridgehub;
        coreAddresses.bridges.proxies.l1NativeTokenVault = _nativeTokenVault;
    }

    function deployNewEcosystemContractsL1() public override {
        reachedDeployment = true;
    }

    function deployEcosystemUpgradeObjects() public override {}

    function saveOutput(string memory) internal override {}
}

/// @dev Exposes the CTM prepare's row builder, with the validator timelock set to a proxy the test builds.
contract DefaultCTMUpgradeSafetyCheckHarness is DefaultCTMUpgrade {
    function setValidatorTimelock(address _proxy, address _implNew) external {
        ctmAddresses.stateTransition.proxies.validatorTimelock = _proxy;
        ctmAddresses.stateTransition.implementations.validatorTimelock = _implNew;
    }

    function ctmProxyUpgradeRows() external view returns (ProxyUpgradeRow[] memory) {
        return _ctmProxyUpgradeRows();
    }
}

/// @notice The checks the upgrade prepares run against live state, and the prepares running them. See
/// {docs/registry-driven-upgrades.md#preconditions-checked-against-live-state}.
/// @dev The timelock cases use real proxies. The bridgehub cases mock the bridgehub, its chain type managers and
///      its chains: the check reads nothing else of them.
contract UpgradeSafetyChecksTest is Test {
    UpgradeSafetyChecksHarness internal checks;
    address internal dummyBridgehub;

    address internal bridgehub = makeAddr("bridgehub");
    address internal zksyncOSCTM = makeAddr("zksyncOSCTM");
    address internal eraCTM = makeAddr("eraCTM");

    function setUp() public {
        checks = new UpgradeSafetyChecksHarness();
        dummyBridgehub = address(new DummyBridgehub());
        vm.mockCall(zksyncOSCTM, abi.encodeCall(IChainTypeManager.isZKsyncOS, ()), abi.encode(true));
        vm.mockCall(eraCTM, abi.encodeCall(IChainTypeManager.isZKsyncOS, ()), abi.encode(false));
    }

    // ─────────────────────────── validator timelock ───────────────────────────

    function _timelockAtVersion1() internal returns (address) {
        return
            address(
                new TransparentUpgradeableProxy(
                    address(new ValidatorTimelock(dummyBridgehub)),
                    address(new ProxyAdmin()),
                    abi.encodeCall(ValidatorTimelock.initialize, (makeAddr("owner"), 0))
                )
            );
    }

    function _timelockAtVersion2() internal returns (address) {
        return
            address(
                new TransparentUpgradeableProxy(
                    address(new MultisigCommitter(dummyBridgehub)),
                    address(new ProxyAdmin()),
                    abi.encodeCall(MultisigCommitter.initializeV2, (makeAddr("owner"), 0))
                )
            );
    }

    function _expectTimelockBelowVersion2Revert(address _proxy) internal {
        vm.expectRevert(
            bytes(
                string.concat(
                    "validator timelock ",
                    vm.toString(_proxy),
                    " is below initializer version 2: move it with upgradeAndCall(MultisigCommitter, reinitializeV2) first"
                )
            )
        );
    }

    function test_validatorTimelockAtVersion2_passes() public {
        checks.requireValidatorTimelockAtVersion2(_timelockAtVersion2());
    }

    function test_revertWhen_validatorTimelockIsAtVersion1() public {
        address proxy = _timelockAtVersion1();

        _expectTimelockBelowVersion2Revert(proxy);
        checks.requireValidatorTimelockAtVersion2(proxy);
    }

    // ─────────────────────────── core upgrade target ───────────────────────────

    function _registerChain(uint256 _chainId, address _ctm, uint256 _protocolVersion) internal {
        address chain = makeAddr(string.concat("chain", vm.toString(_chainId)));
        vm.mockCall(bridgehub, abi.encodeCall(IBridgehubBase.chainTypeManager, (_chainId)), abi.encode(_ctm));
        vm.mockCall(bridgehub, abi.encodeCall(IBridgehubBase.getZKChain, (_chainId)), abi.encode(chain));
        vm.mockCall(chain, abi.encodeCall(IGetters.getProtocolVersion, ()), abi.encode(_protocolVersion));
    }

    function _setChainIds(uint256[] memory _chainIds) internal {
        vm.mockCall(bridgehub, abi.encodeCall(IBridgehubBase.getAllZKChainChainIDs, ()), abi.encode(_chainIds));
    }

    function test_coreUpgradeTarget_withOnlyZKsyncOSChainsAtV33OrLater_passes() public {
        uint256[] memory chainIds = new uint256[](2);
        chainIds[0] = 5790;
        chainIds[1] = 51703;
        _setChainIds(chainIds);
        _registerChain(5790, zksyncOSCTM, SemVer.packSemVer(0, 33, 2));
        _registerChain(51703, zksyncOSCTM, SemVer.packSemVer(0, 35, 0));

        checks.requireCoreUpgradeTargetHasNoLegacyChains(bridgehub);
    }

    function test_revertWhen_coreUpgradeTargetHostsAnEraVMChain() public {
        uint256[] memory chainIds = new uint256[](2);
        chainIds[0] = 5790;
        chainIds[1] = 324;
        _setChainIds(chainIds);
        _registerChain(5790, zksyncOSCTM, SemVer.packSemVer(0, 33, 2));
        _registerChain(324, eraCTM, SemVer.packSemVer(0, 33, 0));

        vm.expectRevert(bytes("core upgrade refused: chain 324 is on an EraVM chain type manager"));
        checks.requireCoreUpgradeTargetHasNoLegacyChains(bridgehub);
    }

    function test_revertWhen_coreUpgradeTargetHostsAChainBelowV33() public {
        uint256[] memory chainIds = new uint256[](1);
        chainIds[0] = 36900;
        _setChainIds(chainIds);
        _registerChain(36900, zksyncOSCTM, SemVer.packSemVer(0, 31, 2));

        vm.expectRevert(bytes("core upgrade refused: chain 36900 is on minor version 31, below 33"));
        checks.requireCoreUpgradeTargetHasNoLegacyChains(bridgehub);
    }

    function test_coreUpgradeTarget_operatorOverride_passes() public {
        uint256[] memory chainIds = new uint256[](1);
        chainIds[0] = 36900;
        _setChainIds(chainIds);
        _registerChain(36900, zksyncOSCTM, SemVer.packSemVer(0, 31, 2));
        vm.setEnv(UpgradeSafetyChecks.ALLOW_LEGACY_CHAINS_ENV, "true");

        checks.requireCoreUpgradeTargetHasNoLegacyChains(bridgehub);

        vm.setEnv(UpgradeSafetyChecks.ALLOW_LEGACY_CHAINS_ENV, "false");
    }

    // ─────────────────────────── core prepare ───────────────────────────

    function _corePrepareOverAnEraVMChain() internal returns (DefaultCoreUpgradeSafetyCheckHarness script) {
        uint256[] memory chainIds = new uint256[](1);
        chainIds[0] = 324;
        _setChainIds(chainIds);
        _registerChain(324, eraCTM, SemVer.packSemVer(0, 33, 0));

        script = new DefaultCoreUpgradeSafetyCheckHarness();
        script.setBridgehub(bridgehub);
    }

    function test_revertWhen_mainnetCorePrepareTargetsAnEraVMChain() public {
        DefaultCoreUpgradeSafetyCheckHarness script = _corePrepareOverAnEraVMChain();
        vm.chainId(MAINNET_CHAIN_ID);

        vm.expectRevert(bytes("core upgrade refused: chain 324 is on an EraVM chain type manager"));
        script.prepareEcosystemUpgrade();
    }

    function test_corePrepareOffMainnet_skipsTheLegacyChainCheck() public {
        DefaultCoreUpgradeSafetyCheckHarness script = _corePrepareOverAnEraVMChain();
        vm.chainId(SEPOLIA_CHAIN_ID);

        script.prepareEcosystemUpgrade();

        assertTrue(script.reachedDeployment(), "the prepare goes on to deploy");
    }

    // ─────────────────────────── v0.35.0 backfill ───────────────────────────

    function _v36CorePrepareOverTwoChains()
        internal
        returns (CoreUpgradeV36SafetyCheckHarness script, L1NativeTokenVaultWithV35PendingChain vault)
    {
        uint256[] memory chainIds = new uint256[](2);
        chainIds[0] = 5790;
        chainIds[1] = 51703;
        _setChainIds(chainIds);
        vault = new L1NativeTokenVaultWithV35PendingChain();
        script = new CoreUpgradeV36SafetyCheckHarness();
        script.setBridgehubAndVault(bridgehub, address(vault));
    }

    /// @dev Unlike the legacy-chain check, this one runs on every network.
    function test_revertWhen_v36CorePrepareFindsAChainPendingItsV35Backfill() public {
        (
            CoreUpgradeV36SafetyCheckHarness script,
            L1NativeTokenVaultWithV35PendingChain vault
        ) = _v36CorePrepareOverTwoChains();
        vault.markPendingAsV35Did(5790);
        vm.chainId(SEPOLIA_CHAIN_ID);

        vm.expectRevert(
            bytes(
                "core upgrade refused: chain 5790 is pending its v0.35.0 backfill: set it and call markBackfilled first"
            )
        );
        script.prepareEcosystemUpgrade();
    }

    function test_revertWhen_v36CorePrepareFindsTheLastChainPendingItsV35Backfill() public {
        (
            CoreUpgradeV36SafetyCheckHarness script,
            L1NativeTokenVaultWithV35PendingChain vault
        ) = _v36CorePrepareOverTwoChains();
        vault.markPendingAsV35Did(51703);

        vm.expectRevert(
            bytes(
                "core upgrade refused: chain 51703 is pending its v0.35.0 backfill: set it and call markBackfilled first"
            )
        );
        script.prepareEcosystemUpgrade();
    }

    function test_v36CorePrepare_withNoChainPendingItsV35Backfill_deploys() public {
        (CoreUpgradeV36SafetyCheckHarness script, ) = _v36CorePrepareOverTwoChains();

        script.prepareEcosystemUpgrade();

        assertTrue(script.reachedDeployment(), "the prepare goes on to deploy");
    }

    // ─────────────────────────── CTM prepare ───────────────────────────

    function test_revertWhen_ctmPrepareSwapsAValidatorTimelockAtVersion1() public {
        address proxy = _timelockAtVersion1();
        DefaultCTMUpgradeSafetyCheckHarness script = new DefaultCTMUpgradeSafetyCheckHarness();
        script.setValidatorTimelock(proxy, address(new MultisigCommitter(dummyBridgehub)));

        _expectTimelockBelowVersion2Revert(proxy);
        script.ctmProxyUpgradeRows();
    }

    function test_ctmPrepareSwapsAValidatorTimelockAtVersion2() public {
        address proxy = _timelockAtVersion2();
        address liveImpl = Utils.getImplementation(proxy);
        address newImpl = address(new MultisigCommitter(dummyBridgehub));
        DefaultCTMUpgradeSafetyCheckHarness script = new DefaultCTMUpgradeSafetyCheckHarness();
        script.setValidatorTimelock(proxy, newImpl);

        ProxyUpgradeRow memory row = script.ctmProxyUpgradeRows()[uint256(CTMContract.ValidatorTimelock)];

        assertEq(row.proxy, proxy, "row proxy");
        assertEq(row.expectedOldImpl, liveImpl, "row expected old implementation");
        assertEq(row.implNew, newImpl, "row new implementation");
    }

    /// @dev The check guards a swap only: a run that deploys no new timelock implementation leaves the proxy alone.
    function test_ctmPrepareWithoutATimelockSwap_skipsTheVersionCheck() public {
        DefaultCTMUpgradeSafetyCheckHarness script = new DefaultCTMUpgradeSafetyCheckHarness();
        script.setValidatorTimelock(_timelockAtVersion1(), address(0));

        ProxyUpgradeRow memory row = script.ctmProxyUpgradeRows()[uint256(CTMContract.ValidatorTimelock)];

        assertEq(row.proxy, address(0), "no timelock row");
    }
}

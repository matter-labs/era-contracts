// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// solhint-disable no-console, gas-custom-errors

import {stdToml} from "forge-std/StdToml.sol";
import {Vm} from "forge-std/Vm.sol";

import {DefaultCoreUpgrade} from "deploy-scripts/upgrade/default-upgrade/DefaultCoreUpgrade.s.sol";
import {DefaultCTMUpgrade} from "deploy-scripts/upgrade/default-upgrade/DefaultCTMUpgrade.s.sol";
import {CoreUpgrade_v36} from "deploy-scripts/upgrade/v36/CoreUpgrade_v36.s.sol";
import {UpgradeKind} from "deploy-scripts/upgrade/default-upgrade/UpgradeParams.sol";
import {IChainAdminMulticall, Utils as DeployScriptUtils} from "deploy-scripts/utils/Utils.sol";

import {IChainTypeManager} from "contracts/state-transition/IChainTypeManager.sol";
import {IGetters} from "contracts/state-transition/chain-interfaces/IGetters.sol";
import {IOwnable} from "contracts/common/interfaces/IOwnable.sol";
import {IBridgehubBase} from "contracts/core/bridgehub/IBridgehubBase.sol";
import {IChainAssetHandlerBase} from "contracts/core/chain-asset-handler/IChainAssetHandler.sol";
import {IChainRegistrationSender} from "contracts/core/chain-registration/IChainRegistrationSender.sol";
import {INTEROP_FEATURE} from "contracts/core/chain-registration/ChainFeatures.sol";
import {ICoreUpgradeExecutor} from "contracts/upgrades/registry/executors/ICoreUpgradeExecutor.sol";
import {ICTMUpgradeExecutor} from "contracts/upgrades/registry/executors/ICTMUpgradeExecutor.sol";
import {IProxyUpgradeTransition} from "contracts/upgrades/registry/objects/IProxyUpgradeTransition.sol";
import {ICTMTransition} from "contracts/upgrades/registry/objects/ICTMTransition.sol";
import {ICTMRelease} from "contracts/upgrades/registry/objects/ICTMRelease.sol";
import {ProxyUpgradeDomain, ProxyUpgradeRow} from "contracts/upgrades/registry/RegistryTypes.sol";
import {ProxyUpgradeRowLib} from "contracts/upgrades/registry/libraries/ProxyUpgradeRowLib.sol";
import {IL1InteropFeeManager} from "contracts/core/interop-fee/IL1InteropFeeManager.sol";
import {ETH_TOKEN_ADDRESS} from "contracts/common/Config.sol";
import {CTMContract, L1EcosystemContract} from "contracts/upgrades/registry/libraries/ContractIdentifiers.sol";

import {IValidatorTimelock} from "contracts/state-transition/validators/interfaces/IValidatorTimelock.sol";
import {IServerNotifier} from "contracts/governance/IServerNotifier.sol";
import {Call} from "contracts/governance/Common.sol";
import {IAdminFunctions} from "contracts/script-interfaces/IAdminFunctions.sol";
import {AdminFunctions} from "deploy-scripts/AdminFunctions.s.sol";

import {UpgradeIntegrationReleaseFixture} from "./UpgradeTest_Local.t.sol";
import {LiveL2Table} from "./UpgradeTestFresh_Local.t.sol";
import {RegistryPostState} from "../unit/concrete/Upgrades/registry/RegistryPostState.sol";

/*//////////////////////////////////////////////////////////////
            THE VERSION SCRIPTS THE RECURRING HOPS RUN
//////////////////////////////////////////////////////////////*/

/// @notice The shared base of every recurring hop in this file: the real `DefaultCTMUpgrade`
///         pipeline with the L2 table read off the live release, as the local fixture cannot afford
///         rebuilding it from every L2 artifact (see `CTMUpgradeForLocalTest`), plus read access to the
///         objects the prepare deployed. Everything this file tests — the declaration, the objects, the
///         version and release invariants — runs unmocked.
abstract contract RecurringCTMUpgradeForTests is DefaultCTMUpgrade {
    /// @dev The fixture's release edge is L1-only and keeps the live genesis upgrade (see `CTMUpgradeForLocalTest`),
    ///      so a recurring edge over it keeps that one too rather than reading it as an undeclared change.
    function _canReuseReleaseMember(string memory _name, address _live) internal virtual override returns (bool) {
        if (compareStrings(_name, "L1GenesisUpgrade")) {
            return true;
        }
        return super._canReuseReleaseMember(_name, _live);
    }

    function getL2BytecodeInfoTable() internal view override returns (bytes[] memory) {
        return LiveL2Table.table(newConfig.ctm);
    }

    function getL2SystemProxyBytecodeInfo() internal view override returns (bytes memory) {
        return LiveL2Table.shell(newConfig.ctm);
    }

    /// @dev Keeps the live genesis batch with the live table: the genesis config may already describe new L2 code.
    function initializeConfigFromArgs(
        address _ctmProxy,
        address _rollupDAManager,
        bytes32 _create2FactorySalt,
        string memory _newConfigPath,
        address _governance,
        bytes32 _zkTokenAssetId,
        bool _testnetVerifier
    ) internal override {
        super.initializeConfigFromArgs({
            ctmProxy: _ctmProxy,
            rollupDAManager: _rollupDAManager,
            create2FactorySalt: _create2FactorySalt,
            newConfigPath: _newConfigPath,
            governance: _governance,
            zkTokenAssetId: _zkTokenAssetId,
            testnetVerifier: _testnetVerifier
        });
        (bytes32 batchHash, uint64 leafIndex) = LiveL2Table.genesisBatch(_ctmProxy);
        config.contracts.chainCreationParams.genesisRoot = batchHash;
        config.contracts.chainCreationParams.genesisRollupLeafIndex = leafIndex;
    }

    /// @notice The transition this prepare deployed, zero when it deployed none.
    function preparedTransition() external view returns (address) {
        return upgradeAddresses.ctmTransition;
    }

    /// @notice The CTM-domain infrastructure transition this prepare deployed, zero when it deployed none.
    function preparedInfrastructure() external view returns (address) {
        return upgradeAddresses.ctmInfrastructureTransition;
    }

    /// @notice The engine this prepare DEPLOYED, before any object pinned it — zero when the hop
    ///         deployed none. Distinct from `committedChainUpgradeEngine`, which reads the pin back.
    function preparedChainUpgradeEngine() external view returns (address) {
        return upgradeAddresses.chainUpgradeEngine;
    }

    /// @notice Where `deploySimpleContract("DefaultUpgrade")` WOULD land this run, so a test can
    ///         assert that an infrastructure-only hop left that address codeless.
    function predictedChainUpgradeEngineAddress() external view returns (address) {
        (address factory, bytes32 salt) = getCreate2FactoryParams();
        bytes memory bytecode = abi.encodePacked(
            getCreationCode("DefaultUpgrade"),
            getCreationCalldata("DefaultUpgrade")
        );
        return vm.computeCreate2Address(salt, keccak256(bytecode), factory);
    }
}

/// @notice THE infrastructure-only hop: one fresh `ValidatorTimelock` implementation behind the
///         CTM-domain proxy, and nothing else. The DECLARATION is what makes it one — the version
///         numbers are held against it, never read to derive it.
contract CTMUpgradeValidatorTimelockOnly is RecurringCTMUpgradeForTests {
    function upgradeKind() public pure override returns (UpgradeKind) {
        return UpgradeKind.InfrastructureOnly;
    }

    function deployNewCTMContracts() public override {
        super.deployNewCTMContracts();
        ctmAddresses.stateTransition.implementations.validatorTimelock = deploySimpleContract("ValidatorTimelock");
    }
}

/// @notice An infrastructure-only hop that swaps the `L1InteropFeeManager` implementation behind its
///         CTM-domain proxy, through the inventory slot the enum gives it.
contract CTMUpgradeInteropFeeManagerOnly is RecurringCTMUpgradeForTests {
    function upgradeKind() public pure override returns (UpgradeKind) {
        return UpgradeKind.InfrastructureOnly;
    }

    function deployNewCTMContracts() public override {
        super.deployNewCTMContracts();
        ctmAddresses.stateTransition.implementations.interopFeeManager = deploySimpleContract("L1InteropFeeManager");
    }
}

/// @notice A chain-release hop: a fresh verifier pair, which the release then pins and the
///         transition carries across a version edge. Nothing about the CTM-domain proxies moves.
contract CTMUpgradeVerifierRelease is RecurringCTMUpgradeForTests {
    function deployNewCTMContracts() public override {
        super.deployNewCTMContracts();
        deployVerifiers();
    }
}

/// @notice A MIXED hop: the infrastructure row of the first script and the release edge of the
///         second, in one upgrade.
contract CTMUpgradeMixed is RecurringCTMUpgradeForTests {
    function deployNewCTMContracts() public override {
        super.deployNewCTMContracts();
        deployVerifiers();
        ctmAddresses.stateTransition.implementations.validatorTimelock = deploySimpleContract("ValidatorTimelock");
    }
}

/// @notice A chain-release hop that changes no release member: every member is reused and only
///         the version moves.
contract CTMUpgradeVersionOnly is RecurringCTMUpgradeForTests {}

/// @notice An infrastructure-only hop that deploys nothing at all — the empty upgrade.
contract CTMUpgradeEmpty is RecurringCTMUpgradeForTests {
    function upgradeKind() public pure override returns (UpgradeKind) {
        return UpgradeKind.InfrastructureOnly;
    }
}

/// @notice An ORPHANED deployment: a fresh `PermissionlessValidator` implementation, which no row
///         builder installs and which the version does not name as deliberately uninstalled.
contract CTMUpgradeOrphanedDeployment is RecurringCTMUpgradeForTests {
    function upgradeKind() public pure override returns (UpgradeKind) {
        return UpgradeKind.InfrastructureOnly;
    }

    function deployNewCTMContracts() public override {
        super.deployNewCTMContracts();
        ctmAddresses.stateTransition.implementations.validatorTimelock = deploySimpleContract("ValidatorTimelock");
        ctmAddresses.stateTransition.implementations.permissionlessValidator = deploySimpleContract(
            "PermissionlessValidator"
        );
    }
}

/// @notice The ecosystem side of most hops in this file: none of them changes an ecosystem
///         singleton, so nothing is deployed and no core transition exists for the bundle to apply.
///         That the CTM legs alone carry the change is the point.
contract CoreUpgradeNoEcosystemLeg is DefaultCoreUpgrade {}

/// @notice A core prepare whose local `L1MessageRoot` build differs from the live one (simulated:
///         the fixture's live code is this build) while the version declares no change.
contract CoreUpgradeUndeclaredChange is CoreUpgradeNoEcosystemLeg {
    function _canReuseEcosystemImplementation(string memory _name, address _live) internal override returns (bool) {
        if (keccak256(bytes(_name)) == keccak256(bytes("L1MessageRoot"))) {
            return false;
        }
        return super._canReuseEcosystemImplementation(_name, _live);
    }
}

/// @notice `L1MessageRoot` declared as this version's change. The fixture's live one already runs
///         this build, the shape of a constructor-only change: the declaration alone decides.
contract CoreUpgradeDeclaredChange is CoreUpgradeNoEcosystemLeg {
    function changedEcosystemImplementations() internal pure override returns (string[] memory names) {
        names = new string[](1);
        names[0] = "L1MessageRoot";
    }
}

/// @notice The two ecosystem proxies that gained row builders last (`L1InteropHandler`,
///         `ChainRegistrationSender`), declared as this version's changes.
contract CoreUpgradeDeclaredInteropAndRegistration is CoreUpgradeNoEcosystemLeg {
    function changedEcosystemImplementations() internal pure override returns (string[] memory names) {
        names = new string[](2);
        names[0] = "L1InteropHandler";
        names[1] = "ChainRegistrationSender";
    }
}

/// @notice A v0.36.x patch replacing the `ChainRegistrationSender` through the v0.36.0 core script, whose sender row
///         calls `initializeUpgrade`.
// solhint-disable-next-line contract-name-capwords
contract CoreUpgradeV36PatchOfTheSender is CoreUpgrade_v36 {
    function changedEcosystemImplementations() internal pure override returns (string[] memory names) {
        names = new string[](1);
        names[0] = "ChainRegistrationSender";
    }
}

/// @notice The ecosystem counterpart of `CTMUpgradeOrphanedDeployment`: a fresh
///         `ChainRegistrationSender` implementation whose row builder this version script dropped —
///         the shape of a row builder nobody wrote, which the check exists to catch.
contract CoreUpgradeOrphanedDeployment is DefaultCoreUpgrade {
    function deployNewEcosystemContractsL1() public override {
        coreAddresses.bridgehub.implementations.chainRegistrationSender = deploySimpleContract(
            "ChainRegistrationSender"
        );
    }

    function _coreProxyUpgradeRows() internal view override returns (ProxyUpgradeRow[] memory rows) {
        rows = super._coreProxyUpgradeRows();
        delete rows[uint256(L1EcosystemContract.ChainRegistrationSender)];
    }
}

/*//////////////////////////////////////////////////////////////
                              TESTS
//////////////////////////////////////////////////////////////*/

/// @notice RECURRING prepares run through the real production pipeline, on the registry-driven
///         ecosystem the release fixture leaves behind. The subject is what preparation can
///         EMIT: an infrastructure-only upgrade (the fleet-wide saving the model exists for — see
///         "Infrastructure-only upgrades" in {docs/ecosystem-upgrade-coordination.md}),
///         a chain-release one, a mixed one, and the shapes it must refuse. Each prepared hop is
///         executed as the canonical ordered bundle of its legs (see {_upgradeBundle}).
/// @dev Everything here drives `DefaultCoreUpgrade`/`DefaultCTMUpgrade` themselves; the object
///      layer is covered separately by `RegistryIndividualUpgrade.t.sol`, which cannot show that
///      PREPARATION can produce these shapes.
contract UpgradeIntegrationTestRecurringLocal is UpgradeIntegrationReleaseFixture, RegistryPostState {
    using stdToml for string;

    /// @dev The upgrade input whose target EQUALS the version the release edge left live (the genesis
    ///      version, as it names none): what an infrastructure-only hop must be given.
    string internal constant SAME_VERSION_INPUT = RELEASE_UPGRADE_INPUT;
    /// @dev The upgrade input naming the next minor: what a chain-release hop is given.
    string internal constant NEXT_VERSION_INPUT = "/upgrade-envs/foundry-upgrade-recurring.toml";
    /// @dev The upgrade input one minor past {NEXT_VERSION_INPUT}: a hop departing from the version
    ///      a first chain-release hop left the CTM at.
    string internal constant LAGGING_CHAINS_INPUT = "/upgrade-envs/foundry-upgrade-recurring-lagging.toml";

    /// @dev The version a chain-release hop targets: {NEXT_VERSION_INPUT}'s `latest_protocol_version`, read
    ///      rather than restated so the fixture inputs alone carry the version numbers.
    function _nextVersion() internal view returns (uint256) {
        return
            vm.readFile(string.concat(vm.projectRoot(), NEXT_VERSION_INPUT)).readUint(
                "$.contracts.latest_protocol_version"
            );
    }

    /// @dev Fresh per release, as production rotates the CREATE2 salt every release — without which
    ///      a redeployment of unchanged code lands back on the live address.
    bytes32 internal constant HOP_SALT = keccak256("recurring-hop");
    /// @dev The salt of a SECOND hop in one test, rotated like `HOP_SALT` between releases.
    bytes32 internal constant SECOND_HOP_SALT = keccak256("recurring-hop-2");

    /// @dev Everything an infrastructure-only upgrade must leave exactly as it found it.
    struct ChainFacingState {
        uint256 ctmProtocolVersion;
        address ctmCurrentRelease;
        uint256 chainProtocolVersion;
        uint256 departingVersionDeadline;
        address committedTransitionForDepartingVersion;
        bytes32 pendingL2UpgradeTxHash;
        address chainVerifier;
    }

    /// @dev What `protocol-ops` passes a recurring prepare, resolved once from the fixture.
    struct HopInputs {
        address bridgehub;
        address ctm;
        address rollupDAManager;
        address governance;
        address eip7702Checker;
    }

    HopInputs internal inputs;
    address internal governanceOwner;
    address internal chainAssetHandler;
    address internal validatorTimelockProxy;

    function setUp() public override {
        super.setUp();

        inputs = HopInputs({
            bridgehub: previousRelease.bridgehub,
            ctm: ctmUpgrade.getCTMAddress(),
            rollupDAManager: ctmUpgrade.getAddresses().daAddresses.daContracts.rollupDAManager,
            governance: previousRelease.governance,
            // Carried forward from the previous prepare's output, as the runbook requires: a fresh
            // checker changes the Mailbox's immutable and drags a facet cut behind it.
            eip7702Checker: ctmUpgrade.getAddresses().admin.eip7702Checker
        });

        governanceOwner = IOwnable(address(coreUpgrade.getCoreUpgradeExecutor())).owner();
        assertEq(
            IOwnable(IOwnable(inputs.ctm).owner()).owner(),
            governanceOwner,
            "fixture: one governance owns both executors"
        );
        chainAssetHandler = IBridgehubBase(inputs.bridgehub).chainAssetHandler();
        validatorTimelockProxy = ctmUpgrade.getAddresses().stateTransition.proxies.validatorTimelock;
    }

    // ───────────────────────────── happy paths ─────────────────────────────

    /// @notice THE gap this file closes: production preparation emits an infrastructure row and NO
    ///         transition, so a `ValidatorTimelock` swap costs no protocol version. Proves, on the
    ///         prepared objects and then on chain: no transition and no engine were deployed, the
    ///         CTM-domain object carries the row and nothing else, and after
    ///         `applyInfrastructureUpgrade` nothing chain-facing has moved.
    function test_infrastructureOnlyPrepare_swapsOneProxyAndMovesNoVersion() public {
        CoreUpgradeNoEcosystemLeg core = new CoreUpgradeNoEcosystemLeg();
        RecurringCTMUpgradeForTests hop = new CTMUpgradeValidatorTimelockOnly();
        _prepareHop(core, hop, SAME_VERSION_INPUT, "recurring-infra-only");

        // ── No chain-version machinery was deployed at all ──
        assertEq(hop.preparedTransition(), address(0), "an infrastructure-only hop deploys no transition");
        assertEq(hop.preparedChainUpgradeEngine(), address(0), "an infrastructure-only hop deploys no upgrade engine");
        assertEq(hop.committedChainUpgradeEngine(), address(0), "no engine is committed, so none may be reported");
        assertEq(
            hop.predictedChainUpgradeEngineAddress().code.length,
            0,
            "nothing was deployed at the address an engine would have taken"
        );
        assertEq(hop.getChainUpgradeDiamondCutData().length, 0, "no chain crosses this edge, so there is no cut");
        assertEq(address(core.coreTransition()), address(0), "this hop changes no ecosystem singleton");
        assertEq(
            hop.getNewProtocolVersion(),
            hop.getOldProtocolVersion(),
            "the prepare's own view of the edge moves no version"
        );

        // ── The CTM-domain object carries the row, and nothing else ──
        IProxyUpgradeTransition infrastructure = IProxyUpgradeTransition(hop.preparedInfrastructure());
        assertTrue(address(infrastructure).code.length != 0, "the prepare must deploy the infrastructure object");
        assertEq(uint8(infrastructure.domain()), uint8(ProxyUpgradeDomain.CTM), "a CTM-domain object");
        assertEq(_upgradeBundle(core, hop).length, 1, "the bundle is the one infrastructure leg");

        ProxyUpgradeRow[] memory rows = infrastructure.rows();
        assertEq(rows.length, 1, "exactly one participating row");
        address implNew = hop.getAddresses().stateTransition.implementations.validatorTimelock;
        assertEq(rows[0].proxy, validatorTimelockProxy, "the row names the live timelock proxy");
        assertEq(rows[0].implNew, implNew, "the row names the implementation this run deployed");
        assertEq(
            rows[0].expectedOldImpl,
            DeployScriptUtils.getImplementation(validatorTimelockProxy),
            "the row departs from what the proxy runs today"
        );
        assertTrue(implNew != rows[0].expectedOldImpl, "the fixture must actually replace the implementation");

        // ── Execute it, and hold the whole chain-facing surface still ──
        ChainFacingState memory before = _snapshotChainFacing();
        _runUpgrade(core, hop);

        assertEq(
            DeployScriptUtils.getImplementation(validatorTimelockProxy),
            implNew,
            "the timelock proxy points at the new implementation"
        );
        _assertChainFacingUnchanged(before);
    }

    /// @notice The fee manager's implementation swap is a checked row like any other CTM-domain
    ///         proxy's: preparation puts it in the `L1InteropFeeManager` slot, and
    ///         `applyInfrastructureUpgrade` applies it through the CTM-domain ProxyAdmin, keeping the
    ///         proxy's state.
    function test_interopFeeManagerPrepare_swapsTheFeeManagerThroughItsSlot() public {
        address feeManager = IChainTypeManager(inputs.ctm).L1_INTEROP_FEE_MANAGER();
        address feeOwner = IOwnable(feeManager).owner();
        uint256 feePerUnit = 7;
        vm.prank(feeOwner);
        IL1InteropFeeManager(feeManager).setFee(ETH_TOKEN_ADDRESS, feePerUnit);

        CoreUpgradeNoEcosystemLeg core = new CoreUpgradeNoEcosystemLeg();
        RecurringCTMUpgradeForTests hop = new CTMUpgradeInteropFeeManagerOnly();
        _prepareHop(core, hop, SAME_VERSION_INPUT, "recurring-fee-manager");

        assertEq(hop.preparedTransition(), address(0), "an infrastructure-only hop deploys no transition");
        IProxyUpgradeTransition infrastructure = IProxyUpgradeTransition(hop.preparedInfrastructure());
        address implOld = DeployScriptUtils.getImplementation(feeManager);
        address implNew = hop.getAddresses().stateTransition.implementations.interopFeeManager;
        assertTrue(implNew != implOld, "the fixture must actually replace the implementation");
        ProxyUpgradeRow memory row = infrastructure.getManifest().proxyUpgrades[
            uint256(CTMContract.L1InteropFeeManager)
        ];
        assertEq(row.proxy, feeManager, "the slot names the CTM's fee manager proxy");
        assertEq(row.expectedOldImpl, implOld, "the row departs from what the proxy runs today");
        assertEq(row.implNew, implNew, "the row names the implementation this run deployed");
        assertEq(infrastructure.rows().length, 1, "the fee manager row is the only one");

        ChainFacingState memory before = _snapshotChainFacing();
        Call[] memory bundle = _upgradeBundle(core, hop);
        address ctmExecutor = IOwnable(inputs.ctm).owner();
        vm.expectEmit(true, true, true, true, ctmExecutor);
        emit ProxyUpgradeRowLib.ProxyImplementationUpgraded(feeManager, implNew);
        vm.expectEmit(true, true, true, true, ctmExecutor);
        emit ICTMUpgradeExecutor.CTMInfrastructureUpgradeApplied(address(infrastructure));
        _runBundle(bundle);

        assertEq(DeployScriptUtils.getImplementation(feeManager), implNew, "the fee manager runs the new code");
        assertEq(IOwnable(feeManager).owner(), feeOwner, "the swap keeps the owner");
        assertEq(IL1InteropFeeManager(feeManager).feePerUnit(), feePerUnit, "the swap keeps the fee");
        _assertChainFacingUnchanged(before);
    }

    /// @notice A chain-release hop through the same pipeline still works: a fresh verifier is
    ///         pinned by a new release, a transition carries the version edge, and the engine that
    ///         composes each chain's cut is deployed and committed.
    function test_chainReleasePrepare_stillDeploysTheTransitionAndEngine() public {
        uint256 liveVersion = IChainTypeManager(inputs.ctm).protocolVersion();
        address liveRelease = IChainTypeManager(inputs.ctm).currentRelease();
        CoreUpgradeNoEcosystemLeg core = new CoreUpgradeNoEcosystemLeg();
        RecurringCTMUpgradeForTests hop = new CTMUpgradeVerifierRelease();
        _prepareHop(core, hop, NEXT_VERSION_INPUT, "recurring-release");

        string memory ctmOutput = vm.readFile(
            string.concat(vm.projectRoot(), "/script-out/foundry-upgrade/recurring-release-ctm.toml")
        );
        assertNotEq(ctmOutput.readAddress("$.state_transition.airbender_verifier_addr"), address(0));
        assertNotEq(ctmOutput.readAddress("$.state_transition.zisk_verifier_addr"), address(0));
        assertEq(
            ctmOutput.readAddress("$.state_transition.multi_proof_verifier_addr"),
            hop.getAddresses().multiProof.multiProofVerifier
        );

        address transition = hop.preparedTransition();
        assertTrue(transition != address(0), "a chain-release hop deploys a transition");
        assertTrue(hop.preparedChainUpgradeEngine() != address(0), "a chain-release hop deploys an upgrade engine");
        assertEq(
            hop.committedChainUpgradeEngine(),
            hop.preparedChainUpgradeEngine(),
            "the transition pins that engine"
        );
        assertTrue(hop.getChainUpgradeDiamondCutData().length != 0, "chains crossing the edge take a cut");
        assertEq(
            ICTMTransition(transition).oldProtocolVersion(),
            liveVersion,
            "the edge departs from the live version"
        );
        assertEq(
            ICTMTransition(transition).newProtocolVersion(),
            _nextVersion(),
            "the edge targets the input's version"
        );
        assertTrue(ICTMTransition(transition).newRelease() != liveRelease, "a changed verifier publishes a release");

        assertEq(hop.preparedInfrastructure(), address(0), "this hop changes no CTM-domain proxy");
        assertEq(_upgradeBundle(core, hop).length, 1, "the bundle is the one transition leg");

        _runUpgrade(core, hop);
        assertEq(IChainTypeManager(inputs.ctm).protocolVersion(), _nextVersion(), "the CTM committed the edge");
        _assertTransitionApplied(
            IChainTypeManager(inputs.ctm),
            ICTMTransition(transition),
            hop.boundCTMUpgradeExecutor()
        );
        _assertNotifierHeldBy(IChainTypeManager(inputs.ctm), hop.boundCTMUpgradeExecutor());
    }

    function test_chainReleaseEdge_enablesL1TxFilteringThroughAdminScript() public {
        CoreUpgradeNoEcosystemLeg core = new CoreUpgradeNoEcosystemLeg();
        RecurringCTMUpgradeForTests hop = new CTMUpgradeVersionOnly();
        _prepareHop(core, hop, NEXT_VERSION_INPUT, "recurring-filtering");
        _runUpgrade(core, hop);

        IGetters chain = IGetters(_upgradedChainDiamond);
        assertFalse(chain.isZKsyncOSL1TxFilteringEnabled(), "the chain has not enabled filtering");

        IAdminFunctions.ChainUpgradeParams memory params;
        params.chainAddress = _upgradedChainDiamond;
        params.adminAddr = chain.getAdmin();
        params.enableL1TxFiltering = true;
        new AdminFunctions().upgradeChainFromCTM(params);

        assertEq(chain.getProtocolVersion(), _nextVersion(), "the chain crossed the edge");
        assertTrue(chain.isZKsyncOSL1TxFilteringEnabled(), "the chain enabled filtering in the upgrade");
    }

    /// @notice A validator holding `UPGRADER_ROLE` crosses a registry-driven edge through the
    ///         timelock once the chain's upgrade timestamp has passed: the timelock forwards the
    ///         cut-reading call the v35+ Admin facet serves.
    /// @dev The fixture's timelock is the previous release's, so this shows that a timelock of that
    ///      release forwards the cut-reading call. The hop keeps the live verifier: the fixture's
    ///      chains require their second proof system, which the hops' single-proof verifier lacks.
    function test_chainReleaseEdge_isCrossedByAValidatorThroughTheTimelock() public {
        uint256 liveVersion = IChainTypeManager(inputs.ctm).protocolVersion();
        CoreUpgradeNoEcosystemLeg core = new CoreUpgradeNoEcosystemLeg();
        RecurringCTMUpgradeForTests hop = new CTMUpgradeVersionOnly();
        _prepareHop(core, hop, NEXT_VERSION_INPUT, "recurring-validator-crossing");
        _runUpgrade(core, hop);

        address upgrader = makeAddr("upgrader");
        IValidatorTimelock.ValidatorRotationParams memory upgraderOnly;
        upgraderOnly.rotateUpgraderRole = true;
        address serverNotifier = IChainTypeManager(inputs.ctm).serverNotifierAddress();
        address chainAdmin = IGetters(_upgradedChainDiamond).getAdmin();
        Call[] memory adminCalls = new Call[](2);
        adminCalls[0] = Call({
            target: validatorTimelockProxy,
            value: 0,
            data: abi.encodeCall(IValidatorTimelock.addValidatorRoles, (_upgradedChainDiamond, upgrader, upgraderOnly))
        });
        adminCalls[1] = Call({
            target: serverNotifier,
            value: 0,
            data: abi.encodeCall(IServerNotifier.setUpgradeTimestamp, (chainId, block.timestamp))
        });
        vm.prank(IOwnable(chainAdmin).owner());
        IChainAdminMulticall(chainAdmin).multicall(adminCalls, true);

        vm.prank(upgrader);
        IValidatorTimelock(validatorTimelockProxy).upgradeChainFromVersion(_upgradedChainDiamond, liveVersion);

        assertEq(IGetters(_upgradedChainDiamond).getProtocolVersion(), _nextVersion(), "the chain crossed the edge");
        assertEq(
            address(IGetters(_upgradedChainDiamond).getVerifier()),
            ICTMRelease(ICTMTransition(hop.preparedTransition()).newRelease()).verifier(),
            "the chain runs the new release's verifier"
        );
    }

    /// @notice A MIXED hop: the prepare deploys an infrastructure object AND a transition, each on
    ///         its own, and the bundle applies the row before the commit. The two legs are
    ///         independent, so both land.
    function test_mixedPrepare_carriesBothTheRowAndTheTransition() public {
        CoreUpgradeNoEcosystemLeg core = new CoreUpgradeNoEcosystemLeg();
        RecurringCTMUpgradeForTests hop = new CTMUpgradeMixed();
        _prepareHop(core, hop, NEXT_VERSION_INPUT, "recurring-mixed");

        address transition = hop.preparedTransition();
        ProxyUpgradeRow[] memory rows = IProxyUpgradeTransition(hop.preparedInfrastructure()).rows();
        assertTrue(transition != address(0), "a mixed hop still deploys its transition");
        assertEq(rows.length, 1, "and the infrastructure row beside it");
        assertEq(rows[0].proxy, validatorTimelockProxy, "the row names the timelock proxy");
        Call[] memory bundle = _upgradeBundle(core, hop);
        assertEq(bundle.length, 2, "two legs");
        assertEq(
            bundle[0].data,
            abi.encodeCall(
                ICTMUpgradeExecutor.applyInfrastructureUpgrade,
                (IProxyUpgradeTransition(hop.preparedInfrastructure()))
            ),
            "the infrastructure leg first"
        );
        assertEq(
            bundle[1].data,
            abi.encodeCall(ICTMUpgradeExecutor.applyCTMUpgrade, (ICTMTransition(transition))),
            "then the commit"
        );

        _runBundle(bundle);

        assertEq(
            DeployScriptUtils.getImplementation(validatorTimelockProxy),
            rows[0].implNew,
            "the infrastructure leg landed"
        );
        assertEq(IChainTypeManager(inputs.ctm).protocolVersion(), _nextVersion(), "the version leg landed");
    }

    /// @notice Discovery reads a registry-era CTM's release members off its `currentRelease`, not
    ///         off "a chain at the CTM's version": once an edge is committed, no chain need be at
    ///         that version yet. A prepare against such a CTM reuses every live member and builds a
    ///         valid release over them, which the CTM then installs.
    function test_prepareWhileEveryChainLags_reusesTheLiveReleaseMembers() public {
        // A first hop commits the next version; no chain follows it.
        RecurringCTMUpgradeForTests firstHop = new CTMUpgradeVerifierRelease();
        CoreUpgradeNoEcosystemLeg firstCore = new CoreUpgradeNoEcosystemLeg();
        _prepareHop(firstCore, firstHop, NEXT_VERSION_INPUT, "recurring-lagging-first");
        _runUpgrade(firstCore, firstHop);
        uint256 ctmVersion = IChainTypeManager(inputs.ctm).protocolVersion();
        assertEq(ctmVersion, _nextVersion(), "the first hop moved the CTM");
        address[] memory chains = IBridgehubBase(inputs.bridgehub).getAllZKChains();
        assertTrue(chains.length != 0, "the fixture must have chains");
        for (uint256 i = 0; i < chains.length; ++i) {
            assertTrue(IGetters(chains[i]).getProtocolVersion() < ctmVersion, "every chain lags the CTM");
        }
        ICTMRelease liveRelease = ICTMRelease(IChainTypeManager(inputs.ctm).currentRelease());

        RecurringCTMUpgradeForTests secondHop = new CTMUpgradeVersionOnly();
        CoreUpgradeNoEcosystemLeg secondCore = new CoreUpgradeNoEcosystemLeg();
        _prepareHopWithSalt(secondCore, secondHop, LAGGING_CHAINS_INPUT, "recurring-lagging-second", SECOND_HOP_SALT);
        _assertVerifierReuseOutput(
            "/script-out/foundry-upgrade/recurring-lagging-second-ctm.toml",
            liveRelease.verifier()
        );

        // ── Every member of the new release is the live release's ──
        ICTMRelease newRelease = ICTMRelease(secondHop.getAddresses().stateTransition.currentRelease);
        assertTrue(address(newRelease) != address(liveRelease), "a version bump pins a release of its own");
        newRelease.validate();
        assertEq(
            keccak256(abi.encode(newRelease.genesisFacets())),
            keccak256(abi.encode(liveRelease.genesisFacets())),
            "every facet row, freezability included, is the live one"
        );
        assertEq(newRelease.diamondInit(), liveRelease.diamondInit(), "DiamondInit reused");
        assertEq(newRelease.verifier(), liveRelease.verifier(), "verifier reused");
        (address newEngine, , ) = newRelease.genesisParams();
        (address liveEngine, , ) = liveRelease.genesisParams();
        assertEq(newEngine, liveEngine, "genesis engine reused");

        ICTMTransition transition = ICTMTransition(secondHop.preparedTransition());
        assertEq(transition.fromRelease(), address(liveRelease), "the edge departs from the live release");
        assertEq(transition.facetCuts().length, 0, "reusing every facet derives no facet cut");

        // ── The CTM installs it ──
        _runUpgrade(secondCore, secondHop);
        assertEq(
            IChainTypeManager(inputs.ctm).protocolVersion(),
            newRelease.protocolVersion(),
            "the CTM committed the edge"
        );
        assertEq(IChainTypeManager(inputs.ctm).currentRelease(), address(newRelease), "and installed the release");
    }

    // ───────────────────────────── ecosystem implementations ─────────────

    /// @notice The base core prepare deploys only what differs from the live code: on an ecosystem
    ///         already running this build it reuses every implementation and pins no core leg.
    function test_corePrepare_reusesEveryUnchangedImplementation() public {
        CoreUpgradeNoEcosystemLeg core = new CoreUpgradeNoEcosystemLeg();
        core.initializeWithArgs(
            inputs.bridgehub,
            HOP_SALT,
            SAME_VERSION_INPUT,
            "/script-out/foundry-upgrade/recurring-core-reuse-core.toml"
        );
        core.prepareEcosystemUpgrade();

        assertEq(address(core.coreTransition()), address(0), "nothing changed, so there is no core leg");
        address messageRootProxy = core.getDiscoveredBridgehub().proxies.messageRoot;
        assertEq(
            core.getDiscoveredBridgehub().implementations.messageRoot,
            DeployScriptUtils.getImplementation(messageRootProxy),
            "the live implementation is reused"
        );
        address senderProxy = core.getDiscoveredBridgehub().proxies.chainRegistrationSender;
        assertEq(
            core.getDiscoveredBridgehub().implementations.chainRegistrationSender,
            DeployScriptUtils.getImplementation(senderProxy),
            "the live ChainRegistrationSender is reused"
        );
    }

    /// @notice `L1InteropHandler` and `ChainRegistrationSender` are installable like every other
    ///         ecosystem singleton: declared, each is deployed, pinned as a row departing from its
    ///         live implementation, and swapped by the core executor when the core leg executes.
    function test_corePrepare_installsTheInteropHandlerAndRegistrationSender() public {
        CoreUpgradeDeclaredInteropAndRegistration core = new CoreUpgradeDeclaredInteropAndRegistration();
        RecurringCTMUpgradeForTests hop = new CTMUpgradeEmpty();
        _prepareHop(core, hop, SAME_VERSION_INPUT, "recurring-core-interop-registration");

        address senderProxy = IBridgehubBase(inputs.bridgehub).chainRegistrationSender();
        address interopHandlerProxy = core.getDiscoveredBridges().proxies.l1InteropHandler;
        assertTrue(interopHandlerProxy != address(0), "the fixture has an L1 interop handler proxy");
        ProxyUpgradeRow[] memory rows = core.coreTransition().rows();
        assertEq(rows.length, 2, "exactly the two declared replacements");
        address[2] memory proxies = [interopHandlerProxy, senderProxy];
        address[2] memory implsNew = [
            core.getDiscoveredBridges().implementations.l1InteropHandler,
            core.getDiscoveredBridgehub().implementations.chainRegistrationSender
        ];
        for (uint256 i = 0; i < 2; ++i) {
            assertEq(rows[i].proxy, proxies[i], "rows follow the inventory order");
            assertEq(rows[i].expectedOldImpl, DeployScriptUtils.getImplementation(proxies[i]), "from live");
            assertEq(rows[i].implNew, implsNew[i], "to this run's deployment");
            assertTrue(rows[i].implNew != rows[i].expectedOldImpl, "a real replacement");
        }

        assertEq(_upgradeBundle(core, hop).length, 1, "the bundle is the one core leg");
        _runUpgrade(core, hop);
        for (uint256 i = 0; i < 2; ++i) {
            assertEq(DeployScriptUtils.getImplementation(proxies[i]), implsNew[i], "the core executor swapped it");
        }
    }

    /// @notice A v0.36.x patch that replaces the sender after the release edge calls its `initializeUpgrade` again: the
    ///         swap applies and copies nothing. See {docs/chain-features.md#upgrading-to-v0360}.
    function test_v36PatchReplacingTheSender_appliesAndCopiesNothing() public {
        CoreUpgradeV36PatchOfTheSender core = new CoreUpgradeV36PatchOfTheSender();
        core.initializeWithArgs(
            inputs.bridgehub,
            HOP_SALT,
            SAME_VERSION_INPUT,
            "/script-out/foundry-upgrade/recurring-v36-patch-sender-core.toml"
        );
        core.prepareEcosystemUpgrade();

        IChainRegistrationSender sender = IChainRegistrationSender(
            IBridgehubBase(inputs.bridgehub).chainRegistrationSender()
        );
        ProxyUpgradeRow[] memory rows = core.coreTransition().rows();
        assertEq(rows.length, 1, "the sender is the only row");
        assertEq(rows[0].proxy, address(sender), "on the sender's proxy");
        assertTrue(rows[0].callInitializeUpgrade, "the row calls initializeUpgrade");

        uint256[] memory chainIds = IBridgehubBase(inputs.bridgehub).getAllZKChainChainIDs();
        bool[] memory enabledBefore = new bool[](chainIds.length);
        bool anyEnabled = false;
        for (uint256 i = 0; i < chainIds.length; ++i) {
            enabledBefore[i] = sender.isChainFeatureEnabled(chainIds[i], INTEROP_FEATURE);
            anyEnabled = anyEnabled || enabledBefore[i];
        }
        assertTrue(anyEnabled, "fixture: the release edge copied a chain's interop flag");

        Call[] memory bundle = new Call[](1);
        bundle[0] = Call({
            target: address(core.getCoreUpgradeExecutor()),
            value: 0,
            data: abi.encodeCall(ICoreUpgradeExecutor.applyL1Upgrade, (core.coreTransition()))
        });
        vm.recordLogs();
        _runBundle(bundle);

        assertEq(DeployScriptUtils.getImplementation(address(sender)), rows[0].implNew, "the core executor swapped it");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; ++i) {
            assertFalse(
                logs[i].emitter == address(sender) &&
                    logs[i].topics[0] == IChainRegistrationSender.ChainFeatureSet.selector,
                "nothing is copied again"
            );
        }
        for (uint256 i = 0; i < chainIds.length; ++i) {
            assertEq(sender.isChainFeatureEnabled(chainIds[i], INTEROP_FEATURE), enabledBefore[i], "flags unchanged");
        }
    }

    /// @notice A replacement the version did not declare is refused: it is either an unintended
    ///         scope change or a local build that differs from the one that produced the live code.
    function test_corePrepare_refusesAnUndeclaredReplacement() public {
        CoreUpgradeUndeclaredChange core = new CoreUpgradeUndeclaredChange();
        core.initializeWithArgs(
            inputs.bridgehub,
            HOP_SALT,
            SAME_VERSION_INPUT,
            "/script-out/foundry-upgrade/recurring-core-undeclared-core.toml"
        );
        vm.expectRevert(
            bytes(
                "ecosystem implementation 'L1MessageRoot' would be replaced but this version does not declare it "
                "as changed. Either add it to `changedEcosystemImplementations()`, or the local build differs from "
                "the one that produced the live code."
            )
        );
        core.prepareEcosystemUpgrade();
    }

    /// @notice A declared replacement is deployed and pinned as the core leg's only row, departing
    ///         from what the proxy runs today, even when its runtime code is unchanged (a
    ///         constructor-only change does not show in the codehash); every undeclared
    ///         implementation is reused.
    function test_corePrepare_deploysAndInstallsADeclaredReplacement() public {
        CoreUpgradeDeclaredChange core = new CoreUpgradeDeclaredChange();
        core.initializeWithArgs(
            inputs.bridgehub,
            HOP_SALT,
            SAME_VERSION_INPUT,
            "/script-out/foundry-upgrade/recurring-core-declared-core.toml"
        );
        core.prepareEcosystemUpgrade();

        assertTrue(address(core.coreTransition()) != address(0), "the declared change is a core leg");
        ProxyUpgradeRow[] memory rows = core.coreTransition().rows();
        assertEq(uint8(core.coreTransition().domain()), uint8(ProxyUpgradeDomain.Core), "a Core-domain object");
        address messageRootProxy = core.getDiscoveredBridgehub().proxies.messageRoot;
        assertEq(rows.length, 1, "the one declared replacement is the only row");
        assertEq(rows[0].proxy, messageRootProxy, "on the message root's proxy");
        assertEq(rows[0].expectedOldImpl, DeployScriptUtils.getImplementation(messageRootProxy), "from live");
        assertEq(rows[0].implNew, core.getDiscoveredBridgehub().implementations.messageRoot, "to this run's");
        assertTrue(rows[0].implNew != rows[0].expectedOldImpl, "a real replacement");
        assertEq(rows[0].implNew.codehash, rows[0].expectedOldImpl.codehash, "of the same runtime code");
    }

    /// @notice A recurring CTM prepare finds its executor on the CTM (the CTM's owner, bound to it);
    ///         the output names both objects the merge derives the executor call from.
    function test_recurringPrepare_findsItsExecutorOnTheCTM() public {
        CoreUpgradeNoEcosystemLeg core = new CoreUpgradeNoEcosystemLeg();
        RecurringCTMUpgradeForTests hop = new CTMUpgradeValidatorTimelockOnly();
        _initHop(core, hop, SAME_VERSION_INPUT, "recurring-found-executor");
        _finishPrepare(core, hop);

        address ctmExecutor = IOwnable(inputs.ctm).owner();
        assertEq(hop.boundCTMUpgradeExecutor(), ctmExecutor, "the executor that owns the CTM");
        string memory output = vm.readFile(
            string.concat(vm.projectRoot(), "/script-out/foundry-upgrade/recurring-found-executor-ctm.toml")
        );
        assertEq(output.readAddress("$.registry.ctm_upgrade_executor_addr"), ctmExecutor, "the output names it");
        assertEq(
            output.readAddress("$.registry.ctm_infrastructure_transition_addr"),
            hop.preparedInfrastructure(),
            "and the infrastructure object"
        );
        assertEq(output.readAddress("$.registry.ctm_transition_addr"), address(0), "and no transition");
        assertFalse(vm.keyExistsToml(output, "$.registry.operation_addr"), "no operation is reported");
        _runUpgrade(core, hop);
    }

    /// @notice All three legs from production preparation — a declared ecosystem replacement, a
    ///         CTM-domain row and a release edge — run as ONE ordered bundle: core, then CTM
    ///         infrastructure, then the commit.
    function test_threeLegPrepare_runsAsOneOrderedBundle() public {
        CoreUpgradeDeclaredChange core = new CoreUpgradeDeclaredChange();
        RecurringCTMUpgradeForTests hop = new CTMUpgradeMixed();
        _prepareHop(core, hop, NEXT_VERSION_INPUT, "recurring-three-legs");

        Call[] memory bundle = _upgradeBundle(core, hop);
        assertEq(bundle.length, 3, "three legs");
        assertEq(bundle[0].target, address(core.getCoreUpgradeExecutor()), "the core leg first");
        assertEq(bundle[1].target, hop.boundCTMUpgradeExecutor(), "then the CTM infrastructure leg");
        assertEq(bundle[2].target, hop.boundCTMUpgradeExecutor(), "then the commit");

        address messageRootProxy = core.getDiscoveredBridgehub().proxies.messageRoot;
        address messageRootImplNew = core.getDiscoveredBridgehub().implementations.messageRoot;
        address timelockImplNew = hop.getAddresses().stateTransition.implementations.validatorTimelock;
        _runBundle(bundle);

        assertEq(DeployScriptUtils.getImplementation(messageRootProxy), messageRootImplNew, "the core leg landed");
        assertEq(
            DeployScriptUtils.getImplementation(validatorTimelockProxy),
            timelockImplNew,
            "the infrastructure leg landed"
        );
        assertEq(IChainTypeManager(inputs.ctm).protocolVersion(), _nextVersion(), "the version leg landed");
        _assertTransitionApplied(
            IChainTypeManager(inputs.ctm),
            ICTMTransition(hop.preparedTransition()),
            hop.boundCTMUpgradeExecutor()
        );
        _assertNotifierHeldBy(IChainTypeManager(inputs.ctm), hop.boundCTMUpgradeExecutor());
    }

    // ───────────────────────────── refusals ─────────────────────────────

    /// @notice An upgrade that changes nothing is refused at PREPARATION, where the message can name
    ///         the three legs, rather than leaving an empty governance bundle nothing on-chain flags.
    function test_emptyUpgrade_isRefusedAtPreparation() public {
        CoreUpgradeNoEcosystemLeg core = new CoreUpgradeNoEcosystemLeg();
        RecurringCTMUpgradeForTests hop = new CTMUpgradeEmpty();
        _initHop(core, hop, SAME_VERSION_INPUT, "recurring-empty");
        core.prepareEcosystemUpgrade();
        assertEq(address(core.coreTransition()), address(0), "the fixture must leave the ecosystem leg empty");
        hop.setCoreTransition(address(core.coreTransition()));

        vm.expectRevert("this upgrade changes nothing: no core transition, no infrastructure row and no transition");
        hop.prepareCTMUpgrade();
    }

    /// @notice The KIND is declared, so the version numbers are checked against it. An
    ///         infrastructure-only script handed an input that names another version is a
    ///         contradiction — the prepare must refuse it, not quietly prepare a release upgrade.
    function test_infrastructureOnlyDeclaration_refusesAVersionMovingInput() public {
        RecurringCTMUpgradeForTests hop = new CTMUpgradeEmpty();
        vm.expectRevert(
            bytes(
                string.concat(
                    "an infrastructure-only upgrade must not move the protocol version: the input names ",
                    vm.toString(_nextVersion()),
                    " and the ChainTypeManager runs ",
                    vm.toString(IChainTypeManager(inputs.ctm).protocolVersion())
                )
            )
        );
        _initCTMHop(hop, NEXT_VERSION_INPUT, "recurring-moving");
    }

    /// @notice The mirror image, and the reason the declaration exists: a CHAIN-RELEASE script
    ///         whose input forgot to move the version is refused too. Were the kind inferred from
    ///         the numbers, this run would silently become an infrastructure-only upgrade.
    function test_chainReleaseDeclaration_refusesAnUnmovedVersion() public {
        RecurringCTMUpgradeForTests hop = new CTMUpgradeVerifierRelease();
        vm.expectRevert("The new protocol version is already present on the ChainTypeManager");
        _initCTMHop(hop, SAME_VERSION_INPUT, "recurring-unmoved");
    }

    /// @notice The general control: a replacement this run deploys that no row installs is refused
    ///         at preparation. `PermissionlessValidator` has no row builder today, so deploying an
    ///         implementation for it produces an address the upgrade never references.
    function test_orphanedDeployment_isRefusedAtPreparation() public {
        CoreUpgradeNoEcosystemLeg core = new CoreUpgradeNoEcosystemLeg();
        RecurringCTMUpgradeForTests hop = new CTMUpgradeOrphanedDeployment();
        _initHop(core, hop, SAME_VERSION_INPUT, "recurring-orphan");
        core.prepareEcosystemUpgrade();
        hop.setCoreTransition(address(core.coreTransition()));

        // The message names the slot and the address so the operator can tell which of the two
        // fixes applies. The address is only known inside the reverted call, so the assertion runs
        // up to it — far enough to prove the diagnostic names the right inventory slot.
        string memory expected = string.concat(
            "orphaned CTM-domain deployment at inventory slot ",
            vm.toString(uint256(CTMContract.PermissionlessValidator)),
            " ("
        );
        try hop.prepareCTMUpgrade() {
            revert("the prepare accepted an orphaned deployment");
        } catch Error(string memory reason) {
            assertEq(_prefix(reason, bytes(expected).length), expected, string.concat("unexpected revert: ", reason));
        }
    }

    /// @notice The same control on the ECOSYSTEM side: a fresh `ChainRegistrationSender`
    ///         implementation that `_coreProxyUpgradeRows()` leaves without a row is refused rather
    ///         than written to an output key nothing reads.
    function test_orphanedEcosystemDeployment_isRefusedAtPreparation() public {
        CoreUpgradeOrphanedDeployment core = new CoreUpgradeOrphanedDeployment();
        core.initializeWithArgs(
            inputs.bridgehub,
            HOP_SALT,
            SAME_VERSION_INPUT,
            "/script-out/foundry-upgrade/recurring-core-orphan-core.toml"
        );

        string memory expected = string.concat(
            "orphaned ecosystem deployment at inventory slot ",
            vm.toString(uint256(L1EcosystemContract.ChainRegistrationSender)),
            " ("
        );
        try core.prepareEcosystemUpgrade() {
            revert("the prepare accepted an orphaned ecosystem deployment");
        } catch Error(string memory reason) {
            assertEq(_prefix(reason, bytes(expected).length), expected, string.concat("unexpected revert: ", reason));
        }
    }

    // ───────────────────────────── helpers ─────────────────────────────

    /// @dev Initializes the CTM side of a hop against the live (upgraded) ecosystem exactly
    ///      as `protocol-ops` does. Kept separate from `_initHop` so a test can put
    ///      `vm.expectRevert` immediately before THIS call.
    function _initCTMHop(
        RecurringCTMUpgradeForTests _hop,
        string memory _input,
        string memory _outName
    ) internal returns (RecurringCTMUpgradeForTests) {
        return _initCTMHopWithSalt(_hop, _input, _outName, HOP_SALT);
    }

    function _initCTMHopWithSalt(
        RecurringCTMUpgradeForTests _hop,
        string memory _input,
        string memory _outName,
        bytes32 _salt
    ) internal returns (RecurringCTMUpgradeForTests) {
        // solhint-disable-next-line func-named-parameters
        _hop.initializeWithArgs(
            inputs.ctm,
            inputs.rollupDAManager,
            _salt,
            _input,
            string.concat("/script-out/foundry-upgrade/", _outName, "-ctm.toml"),
            inputs.governance,
            previousRelease.zkTokenAssetId,
            true
        );
        _hop.setEIP7702Checker(inputs.eip7702Checker);
        return _hop;
    }

    function _initHop(
        CoreUpgradeNoEcosystemLeg _core,
        RecurringCTMUpgradeForTests _hop,
        string memory _input,
        string memory _outName
    ) internal {
        _core.initializeWithArgs(
            inputs.bridgehub,
            HOP_SALT,
            _input,
            string.concat("/script-out/foundry-upgrade/", _outName, "-core.toml")
        );
        _initCTMHop(_hop, _input, _outName);
    }

    /// @dev `_initHop` plus both prepares, wired the way the CLI wires them: the core prepare's
    ///      transition is the CTM prepare's input.
    function _prepareHop(
        CoreUpgradeNoEcosystemLeg _core,
        RecurringCTMUpgradeForTests _hop,
        string memory _input,
        string memory _outName
    ) internal {
        _initHop(_core, _hop, _input, _outName);
        _finishPrepare(_core, _hop);
    }

    /// @dev {_prepareHop} under `_salt` for both prepares.
    function _prepareHopWithSalt(
        CoreUpgradeNoEcosystemLeg _core,
        RecurringCTMUpgradeForTests _hop,
        string memory _input,
        string memory _outName,
        bytes32 _salt
    ) internal {
        _core.initializeWithArgs(
            inputs.bridgehub,
            _salt,
            _input,
            string.concat("/script-out/foundry-upgrade/", _outName, "-core.toml")
        );
        _initCTMHopWithSalt(_hop, _input, _outName, _salt);
        _finishPrepare(_core, _hop);
    }

    function _finishPrepare(CoreUpgradeNoEcosystemLeg _core, RecurringCTMUpgradeForTests _hop) internal {
        _core.prepareEcosystemUpgrade();
        _hop.setCoreTransition(address(_core.coreTransition()));
        _hop.prepareCTMUpgrade();
    }

    /// @dev The governance bundle the merge derives from a prepared hop, in canonical order: the core
    ///      leg, then the CTM infrastructure leg, then the commit — each only when the hop prepared its
    ///      object, so a partial upgrade is the subsequence of its legs.
    function _upgradeBundle(
        DefaultCoreUpgrade _core,
        RecurringCTMUpgradeForTests _hop
    ) internal view returns (Call[] memory calls) {
        address coreTransition = address(_core.coreTransition());
        address infrastructure = _hop.preparedInfrastructure();
        address transition = _hop.preparedTransition();
        uint256 count = (coreTransition != address(0) ? 1 : 0) +
            (infrastructure != address(0) ? 1 : 0) +
            (transition != address(0) ? 1 : 0);
        calls = new Call[](count);
        uint256 next = 0;
        if (coreTransition != address(0)) {
            calls[next++] = Call({
                target: address(_core.getCoreUpgradeExecutor()),
                value: 0,
                data: abi.encodeCall(ICoreUpgradeExecutor.applyL1Upgrade, (IProxyUpgradeTransition(coreTransition)))
            });
        }
        if (infrastructure != address(0)) {
            calls[next++] = Call({
                target: _hop.boundCTMUpgradeExecutor(),
                value: 0,
                data: abi.encodeCall(
                    ICTMUpgradeExecutor.applyInfrastructureUpgrade,
                    (IProxyUpgradeTransition(infrastructure))
                )
            });
        }
        if (transition != address(0)) {
            calls[next++] = Call({
                target: _hop.boundCTMUpgradeExecutor(),
                value: 0,
                data: abi.encodeCall(ICTMUpgradeExecutor.applyCTMUpgrade, (ICTMTransition(transition)))
            });
        }
    }

    /// @dev Runs a prepared hop's whole bundle.
    function _runUpgrade(DefaultCoreUpgrade _core, RecurringCTMUpgradeForTests _hop) internal {
        _runBundle(_upgradeBundle(_core, _hop));
    }

    /// @dev Executes `_bundle` as governance, asserting it takes and lifts no migration pause.
    function _runBundle(Call[] memory _bundle) internal {
        assertTrue(_bundle.length != 0, "a prepared upgrade applies at least one leg");
        bool pausedBefore = IChainAssetHandlerBase(chainAssetHandler).migrationPausedFor(inputs.ctm);
        this.runBundle(_bundle);
        assertEq(
            IChainAssetHandlerBase(chainAssetHandler).migrationPausedFor(inputs.ctm),
            pausedBefore,
            "an upgrade neither takes nor lifts a migration pause"
        );
    }

    /// @dev Executes `_bundle` as governance, in order, ALL OR NOTHING — the way a governance proposal
    ///      runs (the real `Governance` contract's atomicity is UpgradeBundleExecution.t.sol's). Called
    ///      through `this` so a failing call reverts every call before it.
    function runBundle(Call[] memory _bundle) external {
        require(msg.sender == address(this), "test-internal");
        for (uint256 i = 0; i < _bundle.length; ++i) {
            vm.prank(governanceOwner);
            // solhint-disable-next-line avoid-low-level-calls
            (bool ok, bytes memory returnData) = _bundle[i].target.call{value: _bundle[i].value}(_bundle[i].data);
            if (!ok) {
                assembly {
                    revert(add(returnData, 0x20), mload(returnData))
                }
            }
        }
    }

    function _snapshotChainFacing() internal view returns (ChainFacingState memory state) {
        uint256 liveVersion = IChainTypeManager(inputs.ctm).protocolVersion();
        state.ctmProtocolVersion = liveVersion;
        state.ctmCurrentRelease = IChainTypeManager(inputs.ctm).currentRelease();
        state.chainProtocolVersion = IGetters(_upgradedChainDiamond).getProtocolVersion();
        state.departingVersionDeadline = IChainTypeManager(inputs.ctm).protocolVersionDeadline(liveVersion);
        state.committedTransitionForDepartingVersion = IChainTypeManager(inputs.ctm).upgradeTransition(liveVersion);
        state.pendingL2UpgradeTxHash = IGetters(_upgradedChainDiamond).getL2SystemContractsUpgradeTxHash();
        state.chainVerifier = address(IGetters(_upgradedChainDiamond).getVerifier());
    }

    function _assertChainFacingUnchanged(ChainFacingState memory _before) internal view {
        assertEq(
            IChainTypeManager(inputs.ctm).protocolVersion(),
            _before.ctmProtocolVersion,
            "the CTM protocol version must not move"
        );
        assertEq(
            IChainTypeManager(inputs.ctm).currentRelease(),
            _before.ctmCurrentRelease,
            "the release pointer must not move"
        );
        assertEq(
            IGetters(_upgradedChainDiamond).getProtocolVersion(),
            _before.chainProtocolVersion,
            "no chain version may move"
        );
        assertEq(
            IChainTypeManager(inputs.ctm).protocolVersionDeadline(_before.ctmProtocolVersion),
            _before.departingVersionDeadline,
            "no adoption deadline may move"
        );
        assertEq(
            IChainTypeManager(inputs.ctm).upgradeTransition(_before.ctmProtocolVersion),
            _before.committedTransitionForDepartingVersion,
            "no transition may be committed"
        );
        assertEq(
            IGetters(_upgradedChainDiamond).getL2SystemContractsUpgradeTxHash(),
            _before.pendingL2UpgradeTxHash,
            "a pending L2 upgrade must survive untouched"
        );
        assertEq(
            address(IGetters(_upgradedChainDiamond).getVerifier()),
            _before.chainVerifier,
            "the verifier is untouched"
        );
    }

    function _prefix(string memory _value, uint256 _length) private pure returns (string memory) {
        bytes memory raw = bytes(_value);
        if (raw.length < _length) {
            return _value;
        }
        bytes memory out = new bytes(_length);
        for (uint256 i = 0; i < _length; ++i) {
            out[i] = raw[i];
        }
        return string(out);
    }
}

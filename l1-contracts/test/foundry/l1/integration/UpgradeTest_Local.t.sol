// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// solhint-disable gas-custom-errors

import {CTMUpgrade_v36} from "../../../../deploy-scripts/upgrade/v36/CTMUpgrade_v36.s.sol";
import {CoreUpgrade_v36} from "../../../../deploy-scripts/upgrade/v36/CoreUpgrade_v36.s.sol";
import {TransitionReplacement_v36} from "../../../../deploy-scripts/upgrade/v36/TransitionReplacement_v36.s.sol";
import {DefaultCoreUpgrade} from "../../../../deploy-scripts/upgrade/default-upgrade/DefaultCoreUpgrade.s.sol";
import {
    AuthoredL2Side,
    DefaultCTMUpgrade
} from "../../../../deploy-scripts/upgrade/default-upgrade/DefaultCTMUpgrade.s.sol";
import {DefaultChainUpgrade} from "../../../../deploy-scripts/upgrade/default-upgrade/DefaultChainUpgrade.s.sol";
import {UpgradeIntegrationTestBase} from "./UpgradeTestShared.t.sol";
import {LiveL2Table} from "./UpgradeTestFresh_Local.t.sol";
import {ContractHash, PreviousReleaseFixture} from "./utils/PreviousReleaseFixture.sol";
import {EcosystemUpgradeParams} from "../../../../deploy-scripts/upgrade/default-upgrade/UpgradeParams.sol";
import {IBridgehubBase} from "contracts/core/bridgehub/IBridgehubBase.sol";
import {IChainRegistrationSender} from "contracts/core/chain-registration/IChainRegistrationSender.sol";
import {
    INTEROP_FEATURE,
    INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE
} from "contracts/core/chain-registration/ChainFeatures.sol";
import {IL1MessageRoot} from "contracts/core/message-root/IL1MessageRoot.sol";
import {IL1NativeTokenVault} from "contracts/bridge/ntv/IL1NativeTokenVault.sol";
import {
    DAValidatorPairNotAllowed,
    InteropNotEnabled,
    ProtocolVersionTooLowForInterop
} from "contracts/core/bridgehub/L1BridgehubErrors.sol";
import {IOwnable} from "contracts/common/interfaces/IOwnable.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {stdToml} from "forge-std/StdToml.sol";
import {IChainTypeManager} from "contracts/state-transition/IChainTypeManager.sol";
import {ChainTypeManager} from "contracts/state-transition/ChainTypeManager.sol";
import {ValidatorTimelock} from "contracts/state-transition/validators/ValidatorTimelock.sol";
import {IAdmin} from "contracts/state-transition/chain-interfaces/IAdmin.sol";
import {IGetters} from "contracts/state-transition/chain-interfaces/IGetters.sol";
import {IZKChain} from "contracts/state-transition/chain-interfaces/IZKChain.sol";
import {RollupDAManager} from "contracts/state-transition/data-availability/RollupDAManager.sol";
import {PublishingDANotAllowed} from "contracts/state-transition/L1StateTransitionErrors.sol";
import {L2DACommitmentScheme} from "contracts/common/Config.sol";
import {Utils as DeployScriptUtils} from "../../../../deploy-scripts/utils/Utils.sol";
import {IChainAssetHandlerBase} from "contracts/core/chain-asset-handler/IChainAssetHandler.sol";
import {ICTMUpgradeExecutor} from "contracts/upgrades/registry/executors/ICTMUpgradeExecutor.sol";
import {ICTMRelease} from "contracts/upgrades/registry/objects/ICTMRelease.sol";
import {ICTMTransition} from "contracts/upgrades/registry/objects/ICTMTransition.sol";
import {IProxyUpgradeTransition} from "contracts/upgrades/registry/objects/IProxyUpgradeTransition.sol";
import {ChainRouting} from "test-utils/ChainRouting.sol";
import {IL1GenesisUpgrade} from "contracts/upgrades/IL1GenesisUpgrade.sol";
import {GenesisFacet, ProxyUpgradeRow} from "contracts/upgrades/registry/RegistryTypes.sol";
import {L1EcosystemContract} from "contracts/upgrades/registry/libraries/ContractIdentifiers.sol";
import {BytecodeUtils} from "../../../../deploy-scripts/utils/bytecode/BytecodeUtils.s.sol";
import {ContractsBytecodesLib} from "../../../../deploy-scripts/utils/bytecode/ContractsBytecodesLib.sol";
import {SafeCast} from "@openzeppelin/contracts-v4/utils/math/SafeCast.sol";
import {SemVer} from "contracts/common/libraries/SemVer.sol";

/// @notice The release's CTM upgrade over the previous release's L2 table, read off the live release: this fixture
///         is L1-only, and rebuilding the table from every L2 artifact runs out of memory here.
contract CTMUpgradeForLocalTest is CTMUpgrade_v36 {
    /// @dev Every release member the prepare checked for reuse, for {ReleaseDeclaredChangesTest}.
    string[] internal reuseCheckedMembers;

    function reuseChecked() external view returns (string[] memory) {
        return reuseCheckedMembers;
    }

    /// @dev The engine the prepare deploys for an edge departing from `_oldProtocolVersion`.
    function usedUpgradeContract(uint256 _oldProtocolVersion) external returns (address) {
        newConfig.oldProtocolVersion = _oldProtocolVersion;
        return deployUsedUpgradeContract();
    }

    function _canReuseReleaseMember(string memory _name, address _live) internal override returns (bool) {
        reuseCheckedMembers.push(_name);
        // The genesis upgrade counts as L2 state (`CTMTransition._requireL2StateKept`), and this fixture's edge has
        // no L2 side, so it keeps the live one even though v36 changes it.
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

    /// @dev No L2 leg is relayed here, so the edge is L1-only: the base's empty plan, under which the transition
    ///      composes the all-zero L2 transaction. The anvil upgrade test prepares the real L2 leg, but only checks
    ///      that each chain recorded an L2 upgrade transaction; it does not execute it.
    function authorL2Side() internal override returns (AuthoredL2Side memory) {
        return DefaultCTMUpgrade.authorL2Side();
    }
}

/// @notice The release's core upgrade over the previous release's fixture, whose `L1ChainAssetHandler` and
///         `L1MessageRoot` proxies run harness variants: `L1ChainAssetHandlerDev` (installed by the anvil Gateway setup
///         to re-enable chain migrations) and `DummyL1MessageRoot` (deployed with `USE_DUMMY_MESSAGE_ROOT`, it skips
///         proof verification). No release build matches them, so the edge replaces them like declared changes. The
///         anvil upgrade test's `CoreUpgradeForTests_v36` does the same.
contract CoreUpgradeForLocalTest is CoreUpgrade_v36 {
    /// @dev Every ecosystem implementation the prepare checked for reuse, for {ReleaseDeclaredChangesTest}.
    string[] internal reuseCheckedImplementations;

    function reuseChecked() external view returns (string[] memory) {
        return reuseCheckedImplementations;
    }

    function _canReuseEcosystemImplementation(string memory _name, address _live) internal override returns (bool) {
        reuseCheckedImplementations.push(_name);
        return super._canReuseEcosystemImplementation(_name, _live);
    }

    function changedEcosystemImplementations() internal view override returns (string[] memory names) {
        string[] memory declared = super.changedEcosystemImplementations();
        names = new string[](declared.length + 2);
        for (uint256 i = 0; i < declared.length; ++i) {
            names[i] = declared[i];
        }
        names[declared.length] = "L1ChainAssetHandler";
        names[declared.length + 1] = "L1MessageRoot";
    }
}

/// @notice Chain leg for a chain whose admin does not act: the CTM's owner, the executor governance drives through
///         `forward`, crosses it through the CTM's passthrough.
contract ChainUpgradeByCTMOwnerForLocalTest is DefaultChainUpgrade {
    function upgradeChain() public override {
        ChainTypeManager ctm = ChainTypeManager(IZKChain(config.chainDiamondProxyAddress).getChainTypeManager());
        vm.prank(ctm.owner());
        ctm.upgradeChainFromVersion(config.chainChainId, config.oldProtocolVersion);
    }
}

/// @notice The release's replacement prepare over the previous release's L2 table (see {CTMUpgradeForLocalTest}).
contract TransitionReplacementForLocalTest is TransitionReplacement_v36 {
    function preparedReplacement() external view returns (address) {
        return upgradeAddresses.ctmTransition;
    }

    function usedUpgradeContract(uint256 _oldProtocolVersion, uint256 _newProtocolVersion) external returns (address) {
        newConfig.oldProtocolVersion = _oldProtocolVersion;
        setNewProtocolVersion(_newProtocolVersion);
        return deployUsedUpgradeContract();
    }

    function getL2BytecodeInfoTable() internal view override returns (bytes[] memory) {
        return LiveL2Table.table(newConfig.ctm);
    }

    function getL2SystemProxyBytecodeInfo() internal view override returns (bytes memory) {
        return LiveL2Table.shell(newConfig.ctm);
    }
}

/// @notice The current release's upgrade, prepared by the real pipeline over the previous release's frozen L1 state
///         (see {PreviousReleaseFixture}), executed as the bundle the protocol-ops merge derives, with an L1-settled
///         chain of that release crossing it.
/// @dev Abstract so the upgraded ecosystem can be reused: a RECURRING prepare runs against it (see
///      `UpgradeTestRecurring_Local.t.sol`). Heavy execution and event assertions run in `setUp -> internalTest()`
///      (RAM constraint).
abstract contract UpgradeIntegrationReleaseFixture is UpgradeIntegrationTestBase, PreviousReleaseFixture {
    using stdToml for string;

    /// @dev The release's own local upgrade input, which protocol-ops' default prepare reads: it names no
    ///      target version, so the edge goes to the genesis version. Moved by `yarn new-release`.
    string internal constant RELEASE_UPGRADE_INPUT = "/upgrade-envs/v0.36.0-v36/local.toml";

    /// @dev The previous release's L1-settled chain that crosses the edge.
    uint256 internal constant UPGRADED_CHAIN_ID = 10;

    /// @dev A chain of the previous release that governance had not enabled interop for.
    uint256 internal constant CHAIN_WITHOUT_INTEROP_ID = 11;

    PreviousRelease internal previousRelease;

    /// @dev The release the previous release's CTM ran before the edge.
    address internal releaseBeforeUpgrade;

    /// @dev The upgraded chain's RollupDAManager before the edge, which the prepare builds the new
    ///      AdminFacet over.
    address internal rollupDAManagerBeforeUpgrade;

    function createCoreUpgrade() internal override returns (DefaultCoreUpgrade) {
        return new CoreUpgradeForLocalTest();
    }

    function createCTMUpgrade() internal override returns (DefaultCTMUpgrade) {
        return new CTMUpgradeForLocalTest();
    }

    function createChainUpgrade() internal virtual override returns (DefaultChainUpgrade) {
        return new DefaultChainUpgrade();
    }

    /// @dev The env input carries the live checker forward from the previous prepare's output.
    function afterInitHook() internal virtual override {
        ctmUpgrade.setEIP7702Checker(previousRelease.eip7702Checker);
    }

    function _ecosystemUpgradeParams() internal view virtual override returns (EcosystemUpgradeParams memory) {
        return
            EcosystemUpgradeParams({
                bridgehubProxyAddress: previousRelease.bridgehub,
                ctmProxy: previousRelease.chainTypeManager,
                // The env input names none, so protocol-ops resolves it from a chain on the CTM; the
                // prepare's CTM discovery leaves it zero.
                rollupDAManager: rollupDAManagerBeforeUpgrade,
                create2FactorySalt: UPGRADE_CREATE2_FACTORY_SALT,
                upgradeInputPath: ECOSYSTEM_UPGRADE_INPUT,
                ecosystemOutputPath: ECOSYSTEM_OUTPUT,
                governance: previousRelease.governance,
                zkTokenAssetId: previousRelease.zkTokenAssetId
            });
    }

    function _assertVerifierReuseOutput(string memory _outputPath, address _verifier) internal view {
        string memory ctmOutput = vm.readFile(string.concat(vm.projectRoot(), _outputPath));
        assertEq(ctmOutput.readAddress("$.state_transition.verifier_addr"), _verifier);
        assertFalse(ctmOutput.keyExists("$.state_transition.airbender_verifier_addr"));
        assertFalse(ctmOutput.keyExists("$.state_transition.zisk_snark_verifier_addr"));
        assertFalse(ctmOutput.keyExists("$.state_transition.zisk_verifier_addr"));
        assertFalse(ctmOutput.keyExists("$.state_transition.zisk_testnet_verifier_addr"));
        assertFalse(ctmOutput.keyExists("$.state_transition.multi_proof_verifier_addr"));
    }

    function setUp() public virtual {
        _prepareEdge("local-release");

        address bridgehub = coreUpgrade.getDiscoveredBridgehub().proxies.bridgehub;
        bytes32 baseTokenAssetId = IBridgehubBase(bridgehub).baseTokenAssetId(chainId);
        _expectedBaseTokenAssetId = baseTokenAssetId;
        vm.mockCall(bridgehub, abi.encodeCall(IBridgehubBase.baseTokenAssetId, 0), abi.encode(baseTokenAssetId));

        internalTest();
    }

    /// @dev Stands up the previous release with its settled chain and prepares the edge, writing the outputs under
    ///      `_outputTag` so fixtures preparing different edges run in parallel.
    function _prepareEdge(string memory _outputTag) internal {
        previousRelease = _loadPreviousRelease();
        FixtureChain memory chain = _fixtureChain(previousRelease, UPGRADED_CHAIN_ID);
        _prepareSettlement(chain);
        _settleBatch(chain);
        _setPublishingDAPair(previousRelease, chain);
        _installChainAdmin(chain);
        _handAuthorityToGovernance(previousRelease);
        chainId = UPGRADED_CHAIN_ID;
        releaseBeforeUpgrade = IChainTypeManager(previousRelease.chainTypeManager).currentRelease();
        rollupDAManagerBeforeUpgrade = IAdmin(chain.diamondProxy).getRollupDAManager();

        ECOSYSTEM_UPGRADE_INPUT = RELEASE_UPGRADE_INPUT;
        ECOSYSTEM_OUTPUT = string.concat("/script-out/foundry-upgrade/", _outputTag, "-core-out.toml");
        CTM_OUTPUT = string.concat("/script-out/foundry-upgrade/", _outputTag, "-ctm.toml");
        CORE_OUTPUT = string.concat("/script-out/foundry-upgrade/", _outputTag, "-core.toml");
        setupUpgrade();
    }

    /// @dev The CTM leg's CTM-domain `ProxyUpgradeTransition`, zero when the edge swaps no CTM-domain implementation.
    function _ctmInfrastructureTransition() internal view returns (IProxyUpgradeTransition) {
        return
            IProxyUpgradeTransition(
                vm.readFile(string.concat(vm.projectRoot(), CTM_OUTPUT)).readAddress(
                    "$.registry.ctm_infrastructure_transition_addr"
                )
            );
    }

    /// @dev The rows the CTM-domain leg applies, none without one.
    function _ctmInfrastructureRows() internal view returns (ProxyUpgradeRow[] memory rows) {
        IProxyUpgradeTransition transition = _ctmInfrastructureTransition();
        if (address(transition) != address(0)) {
            rows = transition.rows();
        }
    }
}

/// @notice The release edge's own assertions over the fixture above. They follow what the version scripts declare
///         rather than naming the contracts this release changes.
contract UpgradeIntegrationTestLocal is UpgradeIntegrationReleaseFixture {
    using stdToml for string;

    /// @notice The edge's objects re-derive from the build artifact's creation code, the salt each leg's output records
    ///         and the manifest each object serves, as `protocol-ops ecosystem verify-package` re-derives them.
    function test_edgeObjectsAreReproducibleFromTheirReviewedArguments() public view {
        string memory root = vm.projectRoot();
        string memory coreOutput = vm.readFile(string.concat(root, CORE_OUTPUT));
        string memory ctmOutput = vm.readFile(string.concat(root, CTM_OUTPUT));
        (, bytes32 coreSalt) = coreUpgrade.getCreate2FactoryParams();
        (, bytes32 ctmSalt) = ctmUpgrade.getCreate2FactoryParams();
        assertEq(coreOutput.readBytes32("$.create2_factory_salt"), coreSalt, "the core leg's salt");
        assertEq(ctmOutput.readBytes32("$.create2_factory_salt"), ctmSalt, "the CTM leg's salt");

        ICTMTransition transition = ICTMTransition(ctmOutput.readAddress("$.registry.ctm_transition_addr"));
        assertEq(ctmOutput.readAddress("$.registry.ctm_release_addr"), transition.newRelease(), "the pinned release");
        assertEq(
            ctmOutput.readAddress("$.registry.ctm_upgrade_executor_addr"),
            IOwnable(ctmUpgrade.getCTMAddress()).owner(),
            "the executor the merge derives the commit on"
        );
        assertEq(
            DeployScriptUtils.canonicalCreate2Address(
                ctmSalt,
                ContractsBytecodesLib.getCreationCodeEVM("CTMTransition"),
                abi.encode(transition.getManifest())
            ),
            address(transition),
            "the transition re-derives from the manifest it serves"
        );

        address coreTransition = coreOutput.readAddress("$.registry.core_transition_addr");
        assertEq(coreTransition, address(coreUpgrade.coreTransition()), "the output names the core transition");
        if (coreTransition != address(0)) {
            assertEq(
                DeployScriptUtils.canonicalCreate2Address(
                    coreSalt,
                    ContractsBytecodesLib.getCreationCodeEVM("ProxyUpgradeTransition"),
                    abi.encode(IProxyUpgradeTransition(coreTransition).getManifest())
                ),
                coreTransition,
                "the core transition re-derives from the manifest it serves"
            );
        }

        IProxyUpgradeTransition ctmInfrastructure = _ctmInfrastructureTransition();
        if (address(ctmInfrastructure) != address(0)) {
            assertEq(
                DeployScriptUtils.canonicalCreate2Address(
                    ctmSalt,
                    ContractsBytecodesLib.getCreationCodeEVM("ProxyUpgradeTransition"),
                    abi.encode(ctmInfrastructure.getManifest())
                ),
                address(ctmInfrastructure),
                "the CTM-domain transition re-derives from the manifest it serves"
            );
        }
    }

    /// @notice Every member the edge deploys carries a `[member_deployments]` record in the output of the leg that
    ///         deployed it, and re-derives from it, as `protocol-ops ecosystem verify-package` checks
    ///         (`member_construction`). A member the edge reuses is the departing release's and has no record.
    function test_edgeMembersAreReproducibleFromTheirRecords() public view {
        string memory root = vm.projectRoot();
        string memory coreOutput = vm.readFile(string.concat(root, CORE_OUTPUT));
        string memory ctmOutput = vm.readFile(string.concat(root, CTM_OUTPUT));
        (, bytes32 coreSalt) = coreUpgrade.getCreate2FactoryParams();
        (, bytes32 ctmSalt) = ctmUpgrade.getCreate2FactoryParams();
        ICTMTransition transition = ICTMTransition(ctmOutput.readAddress("$.registry.ctm_transition_addr"));
        ICTMRelease newRelease = ICTMRelease(transition.newRelease());
        ICTMRelease oldRelease = ICTMRelease(transition.fromRelease());

        GenesisFacet[] memory facets = newRelease.genesisFacets();
        GenesisFacet[] memory oldFacets = oldRelease.genesisFacets();
        for (uint256 i = 0; i < facets.length; ++i) {
            if (i < oldFacets.length && facets[i].facet == oldFacets[i].facet) {
                continue;
            }
            (string memory name, bytes memory args) = _recordedMember(ctmOutput, ctmSalt, facets[i].facet);
            // The two immutables code identity cannot see, held at their source.
            if (keccak256(bytes(name)) == keccak256("AdminFacet")) {
                (uint256 l1ChainId, address rollupDAManager) = abi.decode(args, (uint256, address));
                assertEq(l1ChainId, block.chainid, "AdminFacet is built for this L1");
                assertEq(rollupDAManager, rollupDAManagerBeforeUpgrade, "AdminFacet is built over the live manager");
            } else if (keccak256(bytes(name)) == keccak256("MailboxFacet")) {
                (, , address eip7702Checker, bool isTestnet) = abi.decode(args, (uint256, address, address, bool));
                assertEq(eip7702Checker, previousRelease.eip7702Checker, "MailboxFacet keeps the live checker");
                assertTrue(isTestnet, "MailboxFacet is built for the env's testnet verifier");
            }
        }
        if (newRelease.diamondInit() != oldRelease.diamondInit()) {
            _recordedMember(ctmOutput, ctmSalt, newRelease.diamondInit());
        }
        (address newGenesisEngine, , ) = newRelease.genesisParams();
        (address oldGenesisEngine, , ) = oldRelease.genesisParams();
        if (newGenesisEngine != oldGenesisEngine) {
            _recordedMember(ctmOutput, ctmSalt, newGenesisEngine);
        }
        _recordedMember(ctmOutput, ctmSalt, transition.chainUpgradeEngine());

        if (address(coreUpgrade.coreTransition()) != address(0)) {
            _recordedMember(coreOutput, coreSalt, coreUpgrade.coreTransition().proxyUpgradeEngine());
            ProxyUpgradeRow[] memory rows = coreUpgrade.coreTransition().rows();
            for (uint256 i = 0; i < rows.length; ++i) {
                _recordedMember(coreOutput, coreSalt, rows[i].implNew);
            }
        }

        IProxyUpgradeTransition ctmInfrastructure = _ctmInfrastructureTransition();
        if (address(ctmInfrastructure) != address(0)) {
            _recordedMember(ctmOutput, ctmSalt, ctmInfrastructure.proxyUpgradeEngine());
            ProxyUpgradeRow[] memory rows = ctmInfrastructure.rows();
            for (uint256 i = 0; i < rows.length; ++i) {
                (string memory name, bytes memory args) = _recordedMember(ctmOutput, ctmSalt, rows[i].implNew);
                // The immutables code identity cannot see, held to the ones the departing implementation runs with.
                if (keccak256(bytes(name)) == keccak256("ChainTypeManager")) {
                    ChainTypeManager departing = ChainTypeManager(rows[i].expectedOldImpl);
                    (
                        address bridgehub,
                        address bytecodesSupplier,
                        address permissionlessValidator,
                        address interopFeeManager
                    ) = abi.decode(args, (address, address, address, address));
                    assertEq(bridgehub, departing.BRIDGE_HUB(), "ChainTypeManager keeps its bridgehub");
                    assertEq(
                        bytecodesSupplier,
                        departing.L1_BYTECODES_SUPPLIER(),
                        "ChainTypeManager keeps its supplier"
                    );
                    assertEq(
                        permissionlessValidator,
                        departing.PERMISSIONLESS_VALIDATOR(),
                        "ChainTypeManager keeps its permissionless validator"
                    );
                    assertEq(
                        interopFeeManager,
                        departing.L1_INTEROP_FEE_MANAGER(),
                        "ChainTypeManager keeps its interop fee manager"
                    );
                } else if (keccak256(bytes(name)) == keccak256("MultisigCommitter")) {
                    assertEq(
                        abi.decode(args, (address)),
                        address(ValidatorTimelock(rows[i].expectedOldImpl).BRIDGE_HUB()),
                        "MultisigCommitter keeps its bridgehub"
                    );
                }
            }
        }
    }

    /// @dev The `[member_deployments]` record of `_member` in `_output`, re-derived: returns the
    ///      recorded contract and constructor arguments once they are proven to land at `_member`.
    function _recordedMember(
        string memory _output,
        bytes32 _salt,
        address _member
    ) private view returns (string memory name, bytes memory args) {
        string memory key = string.concat("$.member_deployments['", vm.toString(_member), "']");
        assertTrue(vm.keyExistsToml(_output, key), string.concat("no record of ", vm.toString(_member)));
        name = _output.readString(string.concat(key, ".contract"));
        args = _output.readBytes(string.concat(key, ".constructor_args"));
        assertEq(
            _output.readAddress(string.concat(key, ".create2_factory")),
            DeployScriptUtils.DETERMINISTIC_CREATE2_ADDRESS,
            "recorded through the deterministic factory"
        );
        assertEq(_output.readBytes32(string.concat(key, ".create2_salt")), _salt, "recorded under the leg's salt");
        assertEq(
            DeployScriptUtils.canonicalCreate2Address(_salt, ContractsBytecodesLib.getCreationCodeEVM(name), args),
            _member,
            string.concat(name, " re-derives from its record")
        );
    }

    /// @notice The edge copies every chain's interop flag from the `L1MessageRoot` to the `ChainRegistrationSender`
    ///         ({docs/chain-features.md#upgrading-to-v0360}). From the edge on, interop is enabled through the
    ///         sender, which the upgraded vault and asset router read directly.
    function test_releaseEdge_movesInteropToTheChainRegistrationSender() public {
        IBridgehubBase bridgehub = IBridgehubBase(previousRelease.bridgehub);
        IChainRegistrationSender sender = IChainRegistrationSender(bridgehub.chainRegistrationSender());
        IL1MessageRoot messageRoot = IL1MessageRoot(address(bridgehub.messageRoot()));
        address bridgehubOwner = IOwnable(address(bridgehub)).owner();

        assertTrue(
            messageRoot.__DEPRECATED_interopEnabled(UPGRADED_CHAIN_ID),
            "the fixture chain had interop before the edge"
        );
        uint256[] memory chainIds = bridgehub.getAllZKChainChainIDs();
        for (uint256 i = 0; i < chainIds.length; ++i) {
            assertEq(
                sender.isChainFeatureEnabled(chainIds[i], INTEROP_FEATURE),
                messageRoot.__DEPRECATED_interopEnabled(chainIds[i]),
                "the edge copied the chain's interop flag"
            );
        }
        assertFalse(sender.isChainFeatureEnabled(CHAIN_WITHOUT_INTEROP_ID, INTEROP_FEATURE));

        ProxyUpgradeRow[] memory rows = coreUpgrade.coreTransition().rows();
        ProxyUpgradeRow memory vaultRow = rows[uint256(L1EcosystemContract.L1NativeTokenVault)];
        assertEq(vaultRow.proxy, previousRelease.nativeTokenVault, "v36 upgrades the native token vault");
        assertTrue(vaultRow.implNew != address(0), "native token vault has a new implementation");
        assertTrue(vaultRow.callInitializeUpgrade, "v36 binds the vault to the sender");
        IL1NativeTokenVault vault = IL1NativeTokenVault(vaultRow.proxy);
        assertEq(address(vault.chainRegistrationSender()), address(sender), "the vault stores the sender");
        bytes32 unusedAssetId = keccak256("v36 interop read");
        vm.expectCall(
            address(sender),
            abi.encodeCall(IChainRegistrationSender.isChainFeatureEnabled, (UPGRADED_CHAIN_ID, INTEROP_FEATURE))
        );
        vault.moveChainBalanceToInteropPool(UPGRADED_CHAIN_ID, unusedAssetId);
        assertTrue(vault.chainBalanceInInteropPool(UPGRADED_CHAIN_ID, unusedAssetId));
        vm.expectRevert(abi.encodeWithSelector(InteropNotEnabled.selector, CHAIN_WITHOUT_INTEROP_ID));
        vault.moveChainBalanceToInteropPool(CHAIN_WITHOUT_INTEROP_ID, unusedAssetId);

        // The chain still runs the previous release's facets, so it can't be enabled before it upgrades, even with
        // the waiver.
        FixtureChain memory chainWithoutInterop = _fixtureChain(previousRelease, CHAIN_WITHOUT_INTEROP_ID);
        (, uint32 previousMinorVersion, ) = IGetters(chainWithoutInterop.diamondProxy).getSemverProtocolVersion();
        vm.startPrank(bridgehubOwner);
        sender.setChainFeatureEnabled(CHAIN_WITHOUT_INTEROP_ID, INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE, true);
        vm.expectRevert(
            abi.encodeWithSelector(
                ProtocolVersionTooLowForInterop.selector,
                CHAIN_WITHOUT_INTEROP_ID,
                previousMinorVersion
            )
        );
        sender.setChainFeatureEnabled(CHAIN_WITHOUT_INTEROP_ID, INTEROP_FEATURE, true);
        vm.stopPrank();

        // Once upgraded, it still needs a publishing DA pair. Settling leaves it on the Validium pair.
        _prepareSettlement(chainWithoutInterop);
        _settleBatch(chainWithoutInterop);
        ChainTypeManager ctm = ChainTypeManager(previousRelease.chainTypeManager);
        uint256 previousVersion = ctmUpgrade.getOldProtocolVersion();
        vm.prank(ctm.owner());
        ctm.upgradeChainFromVersion(CHAIN_WITHOUT_INTEROP_ID, previousVersion);
        vm.prank(bridgehubOwner);
        vm.expectRevert(abi.encodeWithSelector(DAValidatorPairNotAllowed.selector, CHAIN_WITHOUT_INTEROP_ID));
        sender.setChainFeatureEnabled(CHAIN_WITHOUT_INTEROP_ID, INTEROP_FEATURE, true);
        _setPublishingDAPair(previousRelease, chainWithoutInterop);
        vm.prank(bridgehubOwner);
        sender.setChainFeatureEnabled(CHAIN_WITHOUT_INTEROP_ID, INTEROP_FEATURE, true);

        assertTrue(sender.isChainFeatureEnabled(CHAIN_WITHOUT_INTEROP_ID, INTEROP_FEATURE));
    }

    function test_releaseEdge_Local() public view {
        address ctm = ctmUpgrade.getCTMAddress();
        address release = IChainTypeManager(ctm).currentRelease();
        ICTMTransition transition = ICTMTransition(
            IChainTypeManager(ctm).upgradeTransition(ctmUpgrade.getOldProtocolVersion())
        );

        // The version moves on the CTM and on the chain that crossed.
        assertEq(IChainTypeManager(ctm).protocolVersion(), _expectedNewVersion, "CTM protocolVersion not bumped");
        assertEq(
            IGetters(_upgradedChainDiamond).getProtocolVersion(),
            _expectedNewVersion,
            "the chain did not cross the edge"
        );

        // The CTM committed the prepare's transition, from the previous release's release to the one it pins.
        assertTrue(address(transition) != address(0), "no transition committed for the departing version");
        assertEq(transition.fromRelease(), releaseBeforeUpgrade, "the edge departs from the previous release");
        assertEq(transition.newRelease(), release, "the CTM serves the release the transition pins");
        assertEq(release, ctmUpgrade.getAddresses().stateTransition.currentRelease, "release must be the pipeline's");
        assertEq(
            transition.chainUpgradeEngine(),
            ctmUpgrade.committedChainUpgradeEngine(),
            "the engine the prepare reports"
        );

        // Authority stays in the registry model: governance owns the executor, which stays bound to the CTM.
        address executor = IOwnable(ctm).owner();
        assertEq(address(ICTMUpgradeExecutor(executor).CHAIN_TYPE_MANAGER()), ctm, "the CTM left its executor");
        assertEq(IOwnable(executor).owner(), previousRelease.governance, "governance owns the CTM executor");
        assertFalse(
            IChainAssetHandlerBase(IBridgehubBase(previousRelease.bridgehub).chainAssetHandler()).migrationPausedFor(
                ctm
            ),
            "the upgrade takes no migration pause"
        );

        // The crossed chain runs exactly the release, and this L1-only edge leaves no L2 upgrade pending.
        assertEq(
            address(IGetters(_upgradedChainDiamond).getVerifier()),
            ICTMRelease(release).verifier(),
            "the chain runs the pinned release's verifier"
        );
        assertTrue(
            ChainRouting.matchesRelease(ICTMRelease(release), _upgradedChainDiamond),
            "the engine installed exactly the release's routing"
        );
        assertEq(
            IGetters(_upgradedChainDiamond).getL2SystemContractsUpgradeTxHash(),
            bytes32(0),
            "no L2 protocol upgrade transaction on an L1-only edge"
        );
        assertEq(
            IAdmin(_upgradedChainDiamond).getRollupDAManager(),
            rollupDAManagerBeforeUpgrade,
            "the chain keeps its RollupDAManager across the edge"
        );

        // Every ecosystem implementation the core leg replaces is installed.
        if (address(coreUpgrade.coreTransition()) != address(0)) {
            ProxyUpgradeRow[] memory rows = coreUpgrade.coreTransition().rows();
            for (uint256 i = 0; i < rows.length; ++i) {
                assertEq(DeployScriptUtils.getImplementation(rows[i].proxy), rows[i].implNew, "row not installed");
            }
        }

        // Every CTM-domain implementation the CTM leg replaces is installed.
        ProxyUpgradeRow[] memory ctmRows = _ctmInfrastructureRows();
        for (uint256 i = 0; i < ctmRows.length; ++i) {
            assertEq(
                DeployScriptUtils.getImplementation(ctmRows[i].proxy),
                ctmRows[i].implNew,
                "CTM-domain row not installed"
            );
        }

        // The CTM serves the release's genesis engine, and a chain created after the edge geneses from the pinned
        // release at the new version: its pending L2 transaction is the one the release's engine composes for it.
        (address releaseGenesisEngine, , ) = ICTMRelease(release).genesisParams();
        assertEq(
            IChainTypeManager(ctm).l1GenesisUpgrade(),
            releaseGenesisEngine,
            "the CTM serves the release's engine"
        );
        assertTrue(_newChainDiamond != address(0), "new chain not registered");
        assertEq(IGetters(_newChainDiamond).getProtocolVersion(), _expectedNewVersion, "new chain wrong version");
        address bridgehub = coreUpgrade.getDiscoveredBridgehub().proxies.bridgehub;
        assertEq(
            IGetters(_newChainDiamond).getL2SystemContractsUpgradeTxHash(),
            keccak256(
                abi.encode(
                    IL1GenesisUpgrade(releaseGenesisEngine).genesisUpgradeTx(
                        release,
                        bridgehub,
                        NEW_CHAIN_ID,
                        _expectedNewVersion
                    )
                )
            ),
            "the new chain carries the release engine's genesis transaction"
        );
    }
}

/// @notice The release edge over the same fixture, with the chain crossed by the CTM's owner instead of its admin
///         (see {ChainUpgradeByCTMOwnerForLocalTest}).
contract UpgradeIntegrationTestLocalCTMOwnerCrossing is UpgradeIntegrationReleaseFixture {
    function createChainUpgrade() internal override returns (DefaultChainUpgrade) {
        return new ChainUpgradeByCTMOwnerForLocalTest();
    }

    function test_theCTMOwnerCrossesAChainOverTheReleaseEdge() public view {
        address release = IChainTypeManager(ctmUpgrade.getCTMAddress()).currentRelease();
        assertEq(
            IGetters(_upgradedChainDiamond).getProtocolVersion(),
            _expectedNewVersion,
            "the chain crossed the edge"
        );
        assertEq(
            address(IGetters(_upgradedChainDiamond).getVerifier()),
            ICTMRelease(release).verifier(),
            "the chain runs the pinned release's verifier"
        );
        assertTrue(
            ChainRouting.matchesRelease(ICTMRelease(release), _upgradedChainDiamond),
            "the engine installed exactly the release's routing"
        );
    }
}

/// @notice The release's script prepared straight to the release's first patch, as it is for a CTM still on the
///         previous release once the repo moves to that patch: the edge must still swap the CTM-domain
///         implementations `CTMUpgrade_v36` deploys.
contract UpgradeIntegrationTestLocalToReleasePatch is UpgradeIntegrationReleaseFixture {
    function setUp() public override {
        _prepareEdge("local-release-patch");
    }

    function afterInitHook() internal override {
        super.afterInitHook();
        (uint32 major, uint32 minor, ) = SemVer.unpackSemVer(SafeCast.toUint96(ctmUpgrade.getNewProtocolVersion()));
        ctmUpgrade.setNewProtocolVersion(SemVer.packSemVer(major, minor, 1));
    }

    function test_aPatchTargetStillSwapsTheCTMDomainImplementations() public view {
        ProxyUpgradeRow[] memory rows = _ctmInfrastructureRows();
        address[3] memory proxies = [
            ctmUpgrade.getAddresses().stateTransition.proxies.chainTypeManager,
            ctmUpgrade.getAddresses().stateTransition.proxies.validatorTimelock,
            ctmUpgrade.getAddresses().stateTransition.proxies.serverNotifier
        ];
        for (uint256 i = 0; i < proxies.length; ++i) {
            bool swapped = false;
            for (uint256 j = 0; j < rows.length; ++j) {
                if (rows[j].proxy == proxies[i]) {
                    swapped = true;
                }
            }
            assertTrue(swapped, "the CTM-domain leg swaps the proxy");
        }
    }
}

/// @notice The release edge with the release's AdminFacet built over a new RollupDAManager, which does not yet allow the
///         blobs pair the interop-enabled chain runs ({docs/interop-gating.md#publishing-da-requirement}).
contract UpgradeIntegrationTestLocalNewRollupDAManager is UpgradeIntegrationReleaseFixture {
    RollupDAManager internal newRollupDAManager;

    function setUp() public override {
        newRollupDAManager = new RollupDAManager();
        _prepareEdge("local-release-new-da-manager");
    }

    function _ecosystemUpgradeParams() internal view override returns (EcosystemUpgradeParams memory params) {
        params = super._ecosystemUpgradeParams();
        params.rollupDAManager = address(newRollupDAManager);
    }

    /// @dev The departing AdminFacet's manager allows the pair throughout, so only a check against the manager the
    ///      cuts install refuses the crossing.
    function test_revertWhen_theNewRollupDAManagerDoesNotAllowTheInteropChainsPair() public {
        governanceMulticall(coreUpgrade.getOwnerAddress(), _mergeCoreAndCTMGovernanceCalls());
        IBridgehubBase bridgehub = IBridgehubBase(previousRelease.bridgehub);
        assertTrue(
            IChainRegistrationSender(bridgehub.chainRegistrationSender()).isChainFeatureEnabled(
                UPGRADED_CHAIN_ID,
                INTEROP_FEATURE
            ),
            "the edge copied the chain's interop flag"
        );
        address diamond = bridgehub.getZKChain(UPGRADED_CHAIN_ID);
        (address l1DAValidator, L2DACommitmentScheme scheme) = IGetters(diamond).getDAValidatorPair();
        assertTrue(
            RollupDAManager(rollupDAManagerBeforeUpgrade).isPairAllowed(l1DAValidator, scheme),
            "the departing manager allows the pair"
        );

        vm.expectRevert(PublishingDANotAllowed.selector);
        chainUpgrade.upgradeChain();
        // The reverted call leaves its broadcast open.
        vm.stopBroadcast();

        newRollupDAManager.updateDAPair(l1DAValidator, scheme, true);
        chainUpgrade.upgradeChain();
        assertEq(IGetters(diamond).getProtocolVersion(), ctmUpgrade.getNewProtocolVersion(), "the chain crossed");
        assertEq(IAdmin(diamond).getRollupDAManager(), address(newRollupDAManager), "the chain runs the new manager");
    }

    /// @dev A replacement of the edge's transition departs from the same version, so it pins the same engine.
    function test_revertWhen_aReplacementOfTheEdgeTakesTheInteropChainOntoAPairNotAllowed() public {
        governanceMulticall(coreUpgrade.getOwnerAddress(), _mergeCoreAndCTMGovernanceCalls());
        IChainTypeManager ctm = IChainTypeManager(previousRelease.chainTypeManager);
        uint256 departing = ctmUpgrade.getOldProtocolVersion();

        TransitionReplacementForLocalTest replacement = _newReplacement();
        replacement.setReplacedTransition(ctm.upgradeTransition(departing));
        replacement.prepareCTMUpgrade();
        governanceMulticall(coreUpgrade.getOwnerAddress(), replacement.prepareDefaultGovernanceCalls());
        ICTMTransition replacing = ICTMTransition(replacement.preparedReplacement());
        assertEq(ctm.upgradeTransition(departing), address(replacing), "the departure is replaced");
        assertEq(
            replacing.chainUpgradeEngine().codehash,
            BytecodeUtils.getDeployedBytecodeHash("V36Upgrade.sol", "V36Upgrade"),
            "the replacement runs V36Upgrade"
        );

        vm.expectRevert(PublishingDANotAllowed.selector);
        chainUpgrade.upgradeChain();
    }

    /// @dev From the release on, the AdminFacet runs the check itself, so a patch departing from it runs the default
    ///      engine.
    function test_aPatchFromTheReleaseRunsDefaultUpgrade() public {
        address engine = CTMUpgradeForLocalTest(address(ctmUpgrade)).usedUpgradeContract(
            ctmUpgrade.getNewProtocolVersion()
        );
        assertEq(
            engine.codehash,
            BytecodeUtils.getDeployedBytecodeHash("DefaultUpgrade.sol", "DefaultUpgrade"),
            "a patch runs DefaultUpgrade"
        );
    }

    /// @dev A replacement pins the engine of the edge it replaces: `V36Upgrade` only on an edge into the release.
    function test_aReplacementOfAnEdgeNotIntoTheReleaseRunsDefaultUpgrade() public {
        TransitionReplacementForLocalTest replacement = _newReplacement();
        uint256 departing = ctmUpgrade.getOldProtocolVersion();
        uint256 arriving = ctmUpgrade.getNewProtocolVersion();

        assertEq(
            replacement.usedUpgradeContract(departing, _nextPatch(departing)).codehash,
            BytecodeUtils.getDeployedBytecodeHash("DefaultUpgrade.sol", "DefaultUpgrade"),
            "a patch of the previous release runs DefaultUpgrade"
        );
        assertEq(
            replacement.usedUpgradeContract(arriving, _nextPatch(arriving)).codehash,
            BytecodeUtils.getDeployedBytecodeHash("DefaultUpgrade.sol", "DefaultUpgrade"),
            "a patch of the release runs DefaultUpgrade"
        );
        assertEq(
            replacement.usedUpgradeContract(departing, arriving).codehash,
            BytecodeUtils.getDeployedBytecodeHash("V36Upgrade.sol", "V36Upgrade"),
            "the release edge runs V36Upgrade"
        );
    }

    function _newReplacement() internal returns (TransitionReplacementForLocalTest replacement) {
        replacement = new TransitionReplacementForLocalTest();
        replacement.initializeWithArgs({
            ctmProxy: previousRelease.chainTypeManager,
            rollupDAManager: address(newRollupDAManager),
            create2FactorySalt: keccak256("local-release-replacement"),
            newConfigPath: ECOSYSTEM_UPGRADE_INPUT,
            _outputPath: "/script-out/foundry-upgrade/local-release-replacement-ctm.toml",
            governance: previousRelease.governance,
            zkTokenAssetId: previousRelease.zkTokenAssetId,
            testnetVerifier: true
        });
        replacement.setEIP7702Checker(previousRelease.eip7702Checker);
    }

    function _nextPatch(uint256 _protocolVersion) internal pure returns (uint256) {
        (uint32 major, uint32 minor, uint32 patch) = SemVer.unpackSemVer(SafeCast.toUint96(_protocolVersion));
        return SemVer.packSemVer(major, minor, patch + 1);
    }
}

/// @notice The release's own declared changes, without the harness variants the fixtures above add.
contract CoreUpgradeDeclaredChanges is CoreUpgrade_v36 {
    function declaredChanges() external view returns (string[] memory) {
        return changedEcosystemImplementations();
    }
}

/// @notice The release's own declared release-member changes on an edge, which depend on whether it is a patch.
contract CTMUpgradeDeclaredChanges is CTMUpgrade_v36 {
    function declaredChanges(
        uint256 _oldProtocolVersion,
        uint256 _newProtocolVersion
    ) external returns (string[] memory) {
        newConfig.oldProtocolVersion = _oldProtocolVersion;
        setNewProtocolVersion(_newProtocolVersion);
        return changedReleaseMembers();
    }
}

/// @notice Every ecosystem implementation and release member the release's prepare checks for reuse over the
///         previous release's fixture, if its production build differs from the previous release's, is one the
///         release declares as changed. The production prepare compares live code with that build and refuses to
///         replace what the release does not declare; this holds every such contract to it at once, from the
///         previous release's `AllContractsHashes.json` (frozen next to its chain states by `yarn new-release`).
///         A CTM-domain implementation has no reuse check, so one that changed must be one the CTM-domain leg installs.
/// @dev It compares creation code, not runtime code: the prepare keeps a live contract whose runtime code equals the
///      build's, and a constructor-only change leaves the runtime code as it was, so only the declaration redeploys
///      it.
contract ReleaseDeclaredChangesTest is UpgradeIntegrationReleaseFixture {
    using stdJson for string;

    function test_everyChangedContractIsDeclared() public {
        string memory root = vm.projectRoot();
        string memory sourceVersion = vm
            .readFile(string.concat(root, "/test/anvil-interop/config/anvil-config.json"))
            .readString(".upgradeSourceStateVersion");
        ContractHash[] memory previous = _readContractHashes(
            string.concat(root, "/test/anvil-interop/chain-states/", sourceVersion, "/AllContractsHashes.json")
        );
        ContractHash[] memory current = _readContractHashes(string.concat(root, "/../AllContractsHashes.json"));

        string[] memory checked = CoreUpgradeForLocalTest(address(coreUpgrade)).reuseChecked();
        assertGt(checked.length, 0, "the prepare checked no ecosystem implementation for reuse");
        string[] memory declared = new CoreUpgradeDeclaredChanges().declaredChanges();
        for (uint256 i = 0; i < checked.length; ++i) {
            requireDeclaredIfChanged(checked[i], previous, current, declared, "changedEcosystemImplementations()");
        }

        checked = CTMUpgradeForLocalTest(address(ctmUpgrade)).reuseChecked();
        assertGt(checked.length, 0, "the prepare checked no release member for reuse");
        declared = new CTMUpgradeDeclaredChanges().declaredChanges(
            ctmUpgrade.getOldProtocolVersion(),
            ctmUpgrade.getNewProtocolVersion()
        );
        for (uint256 i = 0; i < checked.length; ++i) {
            requireDeclaredIfChanged(checked[i], previous, current, declared, "changedReleaseMembers()");
        }

        // Every CTM-domain implementation slot, by the build its proxy runs (the timelock's runs `MultisigCommitter`).
        string[6] memory ctmDomain = [
            "ChainTypeManager",
            "MultisigCommitter",
            "ServerNotifier",
            "L1InteropFeeManager",
            "PermissionlessValidator",
            "BytecodesSupplier"
        ];
        declared = _ctmInfrastructureMembers();
        for (uint256 i = 0; i < ctmDomain.length; ++i) {
            requireDeclaredIfChanged(ctmDomain[i], previous, current, declared, "deployNewCTMContracts()");
        }
    }

    /// @dev The contracts the CTM-domain leg installs, by their `[member_deployments]` records.
    function _ctmInfrastructureMembers() internal view returns (string[] memory names) {
        string memory ctmOutput = vm.readFile(string.concat(vm.projectRoot(), CTM_OUTPUT));
        ProxyUpgradeRow[] memory rows = _ctmInfrastructureRows();
        names = new string[](rows.length);
        for (uint256 i = 0; i < rows.length; ++i) {
            names[i] = stdToml.readString(
                ctmOutput,
                string.concat("$.member_deployments['", vm.toString(rows[i].implNew), "'].contract")
            );
        }
    }

    /// @notice A constructor-only change: the creation code differs, the runtime code does not.
    function test_refusesAnUndeclaredConstructorOnlyChange() public {
        bytes32 runtimeCode = keccak256("runtime code");
        ContractHash[] memory previous = new ContractHash[](1);
        previous[0] = ContractHash("l1-contracts/L1Nullifier", keccak256("previous creation code"), runtimeCode);
        ContractHash[] memory current = new ContractHash[](1);
        current[0] = ContractHash("l1-contracts/L1Nullifier", keccak256("new creation code"), runtimeCode);

        vm.expectRevert(
            bytes(
                "L1Nullifier changed since the previous release but the release does not declare it: add it to "
                "`changedEcosystemImplementations()`"
            )
        );
        this.requireDeclaredIfChanged(
            "L1Nullifier",
            previous,
            current,
            new string[](0),
            "changedEcosystemImplementations()"
        );

        string[] memory declared = new string[](1);
        declared[0] = "L1Nullifier";
        this.requireDeclaredIfChanged("L1Nullifier", previous, current, declared, "changedEcosystemImplementations()");
    }

    /// @notice Requires `_name` to be in `_declared` if its creation code changed since the previous release.
    /// @dev A contract the previous release did not build has no live code to replace. Public so a test can expect its
    ///      revert.
    function requireDeclaredIfChanged(
        string memory _name,
        ContractHash[] memory _previous,
        ContractHash[] memory _current,
        string[] memory _declared,
        string memory _declaringFunction
    ) public pure {
        (bool built, ContractHash memory current) = _findContractHash(_current, _name);
        require(built, string.concat(_name, " is not in AllContractsHashes.json"));
        (bool previouslyBuilt, ContractHash memory previous) = _findContractHash(_previous, _name);
        if (!previouslyBuilt || previous.evmBytecodeHash == current.evmBytecodeHash) {
            return;
        }
        for (uint256 i = 0; i < _declared.length; ++i) {
            if (keccak256(bytes(_declared[i])) == keccak256(bytes(_name))) {
                return;
            }
        }
        revert(
            string.concat(
                _name,
                " changed since the previous release but the release does not declare it: add it to `",
                _declaringFunction,
                "`"
            )
        );
    }
}

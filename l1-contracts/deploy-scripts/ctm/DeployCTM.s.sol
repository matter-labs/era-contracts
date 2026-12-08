// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2 as console} from "forge-std/Script.sol";
import {stdToml} from "forge-std/StdToml.sol";

import {CTM_PROXY_ADMIN_SALT_DOMAIN, Utils} from "../utils/Utils.sol";
import {Multicall3} from "contracts/dev-contracts/Multicall3.sol";

import {IEIP7702Checker} from "contracts/state-transition/chain-interfaces/IEIP7702Checker.sol";

import {AddressAliasHelper} from "contracts/vendor/AddressAliasHelper.sol";

import {RollupDAManager} from "contracts/state-transition/data-availability/RollupDAManager.sol";

import {IChainTypeManager} from "contracts/state-transition/IChainTypeManager.sol";
import {L1Bridgehub} from "contracts/core/bridgehub/L1Bridgehub.sol";

import {IRollupDAManager} from "../interfaces/IRollupDAManager.sol";
import {IOwnable} from "contracts/common/interfaces/IOwnable.sol";
import {Ownable2Step} from "@openzeppelin/contracts-v4/access/Ownable2Step.sol";
import {ProxyAdmin} from "@openzeppelin/contracts-v4/proxy/transparent/ProxyAdmin.sol";
import {Call} from "contracts/governance/Common.sol";
import {CTMUpgradeExecutor} from "contracts/upgrades/registry/executors/CTMUpgradeExecutor.sol";
import {CoreUpgradeExecutor} from "contracts/upgrades/registry/executors/CoreUpgradeExecutor.sol";
import {CTMExecutorDeployment, UpgradeExecutorsRecord} from "../utils/UpgradeExecutorsRecord.sol";
import {CoreOnGatewayHelper} from "../ecosystem/CoreOnGatewayHelper.sol";

import {ValidatorTimelock} from "contracts/state-transition/validators/ValidatorTimelock.sol";

import {ExecutorFacet} from "contracts/state-transition/chain-deps/facets/Executor.sol";
import {AdminFacet} from "contracts/state-transition/chain-deps/facets/Admin.sol";
import {MailboxFacet} from "contracts/state-transition/chain-deps/facets/Mailbox.sol";
import {GettersFacet} from "contracts/state-transition/chain-deps/facets/Getters.sol";
import {MigratorFacet} from "contracts/state-transition/chain-deps/facets/Migrator.sol";
import {CommitterFacet} from "contracts/state-transition/chain-deps/facets/Committer.sol";
import {ServerNotifier} from "contracts/governance/ServerNotifier.sol";

import {CTMDeployedAddresses, Config, DeployCTMUtils} from "./DeployCTMUtils.s.sol";
import {L2EcosystemContract} from "../ecosystem/CoreContract.sol";
import {CTMContract, DeployCTML1OrGateway} from "./DeployCTML1OrGateway.sol";
import {AddressIntrospector} from "../utils/AddressIntrospector.sol";
import {FixedForceDeploymentsData} from "contracts/state-transition/l2-deps/IL2GenesisUpgrade.sol";

import {IDeployCTM} from "contracts/script-interfaces/IDeployCTM.sol";
import {L2DACommitmentScheme} from "contracts/common/Config.sol";

contract DeployCTMScript is Script, DeployCTMUtils, IDeployCTM {
    using stdToml for string;

    /// @dev The reusable upgrade engine this deployment publishes. Not part of the CTM's address
    ///      set: the CTM holds no pointer to an engine, every transition pins the one it commits.
    address internal deployedChainUpgradeEngine;

    /// @dev The CTM executor this deployment created (see {deployCTMUpgradeExecutor}).
    CTMExecutorDeployment internal ctmUpgradeExecutorDeployment;

    function runWithBridgehub(address bridgehub, bool reuseGovAndAdmin) public {
        console.log("Deploying CTM related contracts");
        runInner({
            inputPath: "/script-config/config-deploy-ctm.toml",
            outputPath: "/script-out/output-deploy-ctm.toml",
            bridgehub: bridgehub,
            reuseGovAndAdmin: reuseGovAndAdmin
        });
    }

    function runForTest(address bridgehub) public {
        _runConfiguredTest(bridgehub, true);
    }

    /// @notice Like runForTest but skips saveDiamondSelectors().
    function runForAnvilTest(address bridgehub) public {
        _runConfiguredTest(bridgehub, false);
    }

    function _runConfiguredTest(address bridgehub, bool shouldSaveSelectors) internal {
        if (shouldSaveSelectors) {
            saveDiamondSelectors();
        }
        runInner({
            inputPath: vm.envString("CTM_CONFIG"),
            outputPath: vm.envString("CTM_OUTPUT"),
            bridgehub: bridgehub,
            reuseGovAndAdmin: false
        });
    }

    function getAddresses() public view virtual returns (CTMDeployedAddresses memory) {
        return ctmAddresses;
    }

    function getConfig() public view returns (Config memory) {
        return config;
    }

    /// @notice The CTM executor this deployment created, with its construction.
    function getCTMUpgradeExecutor() public view returns (CTMExecutorDeployment memory) {
        return ctmUpgradeExecutorDeployment;
    }

    /// @notice Returns the address to use as the deployer/owner for contracts.
    function getDeployerAddress() public view returns (address) {
        return tx.origin;
    }

    function runInner(
        string memory inputPath,
        string memory outputPath,
        address bridgehub,
        bool reuseGovAndAdmin
    ) public {
        string memory root = vm.projectRoot();
        inputPath = string.concat(root, inputPath);
        outputPath = string.concat(root, outputPath);
        // Scratch file for the batch blake2s FFI call lives next to the
        // output file, so concurrent runs (distinct output paths) don't
        // clobber each other's batches.
        _blakeBatchTmpFile = string.concat(outputPath, ".blake-batch.txt");

        initializeConfig(inputPath);

        console.log("Initializing core contracts from BH");
        // Populate discovered addresses via inspector
        coreAddresses = AddressIntrospector.getCoreDeployedAddresses(bridgehub);
        // Read where every upgrade prepare reads it, so the genesis release and the releases after it
        // pin the same L2 Bridgehub cap.
        config.contracts.maxNumberOfChains = L1Bridgehub(bridgehub).MAX_NUMBER_OF_ZK_CHAINS();

        if (reuseGovAndAdmin) {
            ctmAddresses.admin.governance = coreAddresses.shared.governance;
            ctmAddresses.chainAdmin = coreAddresses.shared.bridgehubAdmin;
        } else {
            (ctmAddresses.admin.governance) = deploySimpleContract("Governance");
            (ctmAddresses.chainAdmin) = deploySimpleContract("ChainAdminOwnable");
        }
        // The CTM domain always has its OWN ProxyAdmin, held by the CTM executor (the ecosystem's is
        // the core executor's). Owned by the deployer until {deployCTMUpgradeExecutor} hands it over.
        ctmAddresses.admin.transparentProxyAdmin = deployWithCreate2AndOwner(
            "ProxyAdmin",
            getDeployerAddress(),
            CTM_PROXY_ADMIN_SALT_DOMAIN
        );

        deployEIP7702Checker();
        deployDAValidators();
        deployIfNeededMulticall3();

        (
            ctmAddresses.stateTransition.implementations.bytecodesSupplier,
            ctmAddresses.stateTransition.proxies.bytecodesSupplier
        ) = deployTuppWithContract("BytecodesSupplier");

        deployVerifiers();

        // Deployed so a fresh ecosystem ships with the reusable engine already on-chain. Nothing
        // points at it: each transition pins the engine it commits, and a later prepare building
        // the same code through the CREATE2 factory lands on this very address. It must therefore
        // be the reusable implementation — a one-shot migration like `V32UpgradeZKsyncOS` would be
        // replayed by every upgrade that reused it.
        deployedChainUpgradeEngine = deploySimpleContract("DefaultUpgrade");

        // The single owner chainAdmin does not have a separate control restriction contract.
        // We set to it to zero explicitly so that it is clear to the reader.
        ctmAddresses.admin.accessControlRestrictionAddress = address(0);

        // `MultisigCommitter` derives from `ValidatorTimelock` and the v31 upgrade installs it as the
        // validator implementation, so deploying the plain timelock here would leave a fresh ecosystem
        // without the multisig-commit support an upgraded one has.
        (, ctmAddresses.stateTransition.proxies.validatorTimelock) = deployTuppWithContract("MultisigCommitter");

        (
            ctmAddresses.stateTransition.implementations.permissionlessValidator,
            ctmAddresses.stateTransition.proxies.permissionlessValidator
        ) = deployTuppWithContract("PermissionlessValidator");

        (
            ctmAddresses.stateTransition.implementations.serverNotifier,
            ctmAddresses.stateTransition.proxies.serverNotifier
        ) = deployServerNotifier();

        initializeGeneratedData();

        // The CTM takes the fee manager as an immutable, so it has to exist first.
        (
            ctmAddresses.stateTransition.implementations.interopFeeManager,
            ctmAddresses.stateTransition.proxies.interopFeeManager
        ) = deployTuppWithContract("L1InteropFeeManager");

        deployStateTransitionDiamondFacets();
        (, string memory ctmContractName) = DeployCTML1OrGateway.resolve(CTMContract.ChainTypeManager);
        (
            ctmAddresses.stateTransition.implementations.chainTypeManager,
            ctmAddresses.stateTransition.proxies.chainTypeManager
        ) = deployTuppWithContract(ctmContractName);

        setChainTypeManagerInServerNotifier();

        updateOwners();
        deployCTMUpgradeExecutor();

        saveOutput(outputPath);
    }

    function initializeGeneratedData() internal {
        generatedData.forceDeploymentsData = prepareForceDeploymentsData();
    }

    function deployIfNeededMulticall3() internal {
        // Multicall3 is already deployed on public networks
        if (MULTICALL3_ADDRESS.code.length == 0) {
            address contractAddress = deployViaCreate2(type(Multicall3).creationCode, "");
            console.log("Multicall3 deployed at:", contractAddress);
            config.contracts.multicall3Addr = contractAddress;
        } else {
            config.contracts.multicall3Addr = MULTICALL3_ADDRESS;
        }
    }

    function deployVerifiers() internal {
        // L1 checks ZKsync OS proofs with Airbender v3, whose adapter takes the `VerifierPlonk` slot, see
        // {protocol-docs/airbender-v3-verifier.md}. `GkrWhirVerifier` takes its registry and setup data contract as
        // constructor arguments, so both go first.
        ctmAddresses.gkrWhirVerifierRegistry = deploySimpleContract("ZKsyncOSAirbenderV3Registry");
        ctmAddresses.gkrWhirVerifierSetupData = deploySimpleContract("GkrWhirVerifierSetupData");
        ctmAddresses.gkrWhirVerifier = deploySimpleContract("GkrWhirVerifier");
        ctmAddresses.stateTransition.verifiers.verifierPlonk = deploySimpleContract("ZKsyncOSAirbenderV3Verifier");

        delete ctmAddresses.multiProof;
        (, string memory verifierName) = DeployCTML1OrGateway.resolveMainVerifier(config.testnetVerifier);
        address airbenderVerifier = deploySimpleContract(verifierName);
        if (config.multiProof.enabled) {
            deployMultiProofVerifiers(airbenderVerifier);
        } else {
            ctmAddresses.stateTransition.verifiers.verifier = airbenderVerifier;
        }
    }

    /// @notice Deploys the multiproof verifier and its ZiSK components.
    /// @param _airbenderVerifier Deployed Airbender component.
    function deployMultiProofVerifiers(address _airbenderVerifier) internal {
        // ZiskVerifier wraps a pre-deployed standalone snarkJS Plonk verifier
        // (see verifiers/README.md for its generation and deployment) passed
        // in by address.
        require(
            config.multiProof.ziskPlonkVerifierAddr != address(0),
            "set zisk_plonk_verifier_addr to the deployed snarkJS Plonk verifier"
        );
        // Deploying it is a manual step outside this script, so the address it
        // leaves behind is checked here rather than at the first settlement.
        require(
            config.multiProof.ziskPlonkVerifierAddr.code.length > 0,
            "zisk_plonk_verifier_addr holds no code: deploy the snarkJS Plonk verifier first"
        );
        // Single-VK lane: every proof, single batch or many, verifies through
        // the range verifier, which reconstructs the ZiSK public values from
        // its own pinned VKs. It defaults to the ZiskVerifier deployed below;
        // an operator may override it with a separately deployed aggregator
        // verifier through zisk_range_verifier_addr, which must already hold
        // code as well.
        if (config.multiProof.ziskRangeVerifierAddr != address(0)) {
            require(
                config.multiProof.ziskRangeVerifierAddr.code.length > 0,
                "zisk_range_verifier_addr holds no code: deploy the range verifier first"
            );
        }
        ctmAddresses.multiProof.airbenderVerifier = _airbenderVerifier;
        ctmAddresses.multiProof.ziskVerifier = config.multiProof.ziskRangeVerifierAddr;
        if (ctmAddresses.multiProof.ziskVerifier == address(0)) {
            ctmAddresses.multiProof.ziskVerifier = deploySimpleContract("ZiskVerifier");
        }
        if (config.testnetVerifier) {
            ctmAddresses.multiProof.ziskTestnetVerifier = deploySimpleContract("ZiskTestnetVerifier");
        }
        ctmAddresses.multiProof.multiProofVerifier = deploySimpleContract("MultiProofVerifier");

        if (config.testnetVerifier) {
            // Testnet: wrap MultiProofVerifier with MultiProofTestnetVerifier for mock proof support.
            ctmAddresses.stateTransition.verifiers.verifier = deploySimpleContract("MultiProofTestnetVerifier");
        } else {
            // Prod: use MultiProofVerifier directly.
            ctmAddresses.stateTransition.verifiers.verifier = ctmAddresses.multiProof.multiProofVerifier;
        }
    }

    function setChainTypeManagerInServerNotifier() internal {
        ServerNotifier serverNotifier = ServerNotifier(ctmAddresses.stateTransition.proxies.serverNotifier);
        vm.broadcast(getDeployerAddress());
        serverNotifier.setChainTypeManager(IChainTypeManager(ctmAddresses.stateTransition.proxies.chainTypeManager));
        console.log("ChainTypeManager set in ServerNotifier");
    }

    /// @notice The EIP-7702 checker: a permanent, argument-less CTM-domain singleton that the
    ///         `MailboxFacet` takes as an immutable. Reused when one is already known and runs the
    ///         current code — otherwise the fresh checker would change the Mailbox's immutable and
    ///         force a Mailbox redeploy (and a facet cut on every chain) for an upgrade that
    ///         changes neither. A fresh deployment has none and deploys one.
    function deployEIP7702Checker() internal virtual {
        ctmAddresses.admin.eip7702Checker = _deployReleaseMember("EIP7702Checker", ctmAddresses.admin.eip7702Checker);
    }

    function deployDAValidators() internal {
        ctmAddresses.daAddresses.daContracts.rollupDAManager = deployWithCreate2AndOwner(
            "RollupDAManager",
            getDeployerAddress()
        );
        updateRollupDAManager();

        ctmAddresses.daAddresses.daContracts.rollupSLDAValidator = deploySimpleContract("RollupL1DAValidator");
        ctmAddresses.daAddresses.l1BlobsDAValidatorZKsyncOS = deploySimpleContract("BlobsL1DAValidatorZKsyncOS");

        ctmAddresses.daAddresses.daContracts.validiumDAValidator = deploySimpleContract("ValidiumL1DAValidator");

        if (config.contracts.availL1DAValidator == address(0)) {
            ctmAddresses.daAddresses.availBridge = deploySimpleContract("DummyAvailBridge");
            ctmAddresses.daAddresses.availL1DAValidator = deploySimpleContract("AvailL1DAValidator");
        } else {
            ctmAddresses.daAddresses.availL1DAValidator = config.contracts.availL1DAValidator;
        }
        vm.startBroadcast(getDeployerAddress());
        IRollupDAManager rollupDAManager = IRollupDAManager(ctmAddresses.daAddresses.daContracts.rollupDAManager);
        rollupDAManager.updateDAPair(
            ctmAddresses.daAddresses.daContracts.rollupSLDAValidator,
            getRollupL2DACommitmentScheme(),
            true
        );
        rollupDAManager.updateDAPair(
            ctmAddresses.daAddresses.l1BlobsDAValidatorZKsyncOS,
            L2DACommitmentScheme.BLOBS_ZKSYNC_OS,
            true
        );
        vm.stopBroadcast();
    }

    function updateRollupDAManager() internal virtual {
        IOwnable rollupDAManager = IOwnable(ctmAddresses.daAddresses.daContracts.rollupDAManager);
        address deployer = getDeployerAddress();
        if (rollupDAManager.owner() != deployer) {
            if (rollupDAManager.pendingOwner() == deployer) {
                vm.broadcast(deployer);
                rollupDAManager.acceptOwnership();
            } else {
                require(rollupDAManager.owner() == config.ownerAddress, "Ownership was not set correctly");
            }
        }
    }

    /// @dev The CTM, its ProxyAdmin, the ServerNotifier and the RollupDAManager are not handed out
    ///      here: they go to the CTM executor ({deployCTMUpgradeExecutor}).
    function updateOwners() internal {
        vm.startBroadcast(getDeployerAddress());

        ValidatorTimelock validatorTimelock = ValidatorTimelock(ctmAddresses.stateTransition.proxies.validatorTimelock);
        validatorTimelock.transferOwnership(config.ownerAddress);

        IChainTypeManager ctm = IChainTypeManager(ctmAddresses.stateTransition.proxies.chainTypeManager);
        ctm.setPendingAdmin(ctmAddresses.chainAdmin);

        vm.stopBroadcast();
        console.log("Owners updated");
    }

    /// @notice Deploys the CTM executor and hands it the whole CTM domain — the CTM (whose nomination
    ///         its `acceptCTMOwnership` completes), the CTM-domain ProxyAdmin, the ServerNotifier and
    ///         the RollupDAManager (both accepted through `forward`) — then nominates the ecosystem governance on
    ///         it: the CTM half of the registry-era authority shape. Constructed for the deployer,
    ///         which performs the handover; governance accepts afterwards.
    /// @dev Rides the CREATE2 factory like every deployment of this script.
    function deployCTMUpgradeExecutor() internal {
        address deployer = getDeployerAddress();
        address ctm = ctmAddresses.stateTransition.proxies.chainTypeManager;
        address ctmProxyAdmin = ctmAddresses.admin.transparentProxyAdmin;
        address notifier = ctmAddresses.stateTransition.proxies.serverNotifier;
        address governance = _ecosystemGovernance();
        require(ctm != address(0) && ctmProxyAdmin != address(0), "CTM or its ProxyAdmin not deployed");
        CTMUpgradeExecutor executor = CTMUpgradeExecutor(
            payable(
                deployViaCreate2AndNotify(
                    type(CTMUpgradeExecutor).creationCode,
                    abi.encode(deployer, ctm, ctmProxyAdmin),
                    "CTMUpgradeExecutor"
                )
            )
        );
        ctmUpgradeExecutorDeployment = CTMExecutorDeployment({
            ctmExecutor: address(executor),
            create2Salt: _create2FactorySalt,
            initialOwner: deployer,
            chainTypeManager: ctm,
            ctmProxyAdmin: ctmProxyAdmin
        });

        address rollupDAManager = ctmAddresses.daAddresses.daContracts.rollupDAManager;
        Call[] memory acceptOwnerships = new Call[](2);
        acceptOwnerships[0] = Call({
            target: notifier,
            value: 0,
            data: abi.encodeCall(Ownable2Step.acceptOwnership, ())
        });
        acceptOwnerships[1] = Call({
            target: rollupDAManager,
            value: 0,
            data: abi.encodeCall(Ownable2Step.acceptOwnership, ())
        });
        vm.startBroadcast(deployer);
        IOwnable(ctm).transferOwnership(address(executor));
        executor.acceptCTMOwnership();
        ProxyAdmin(ctmProxyAdmin).transferOwnership(address(executor));
        IOwnable(notifier).transferOwnership(address(executor));
        IOwnable(rollupDAManager).transferOwnership(address(executor));
        executor.forward(acceptOwnerships);
        executor.transferOwnership(governance);
        vm.stopBroadcast();
        console.log("CTM upgrade executor deployed and handed the CTM domain");
    }

    /// @dev The ecosystem governance, read off the core executor `DeployL1CoreContracts` handed the
    ///      ecosystem ProxyAdmin to: the executor's nominee while a fresh ecosystem deployment's
    ///      nomination is still to be accepted — never the deployer that still owns it — and its owner
    ///      afterwards. Both executors end owned by this one governance.
    function _ecosystemGovernance() internal view returns (address governance) {
        address coreExecutor = ProxyAdmin(coreAddresses.shared.transparentProxyAdmin).owner();
        require(
            coreExecutor.code.length != 0,
            "the ecosystem ProxyAdmin is not held by a CoreUpgradeExecutor: the ecosystem predates the registry model"
        );
        require(
            address(CoreUpgradeExecutor(payable(coreExecutor)).PROXY_ADMIN()) ==
                coreAddresses.shared.transparentProxyAdmin,
            "the ecosystem ProxyAdmin owner is not the core executor bound to it"
        );
        governance = Ownable2Step(coreExecutor).pendingOwner();
        if (governance == address(0)) {
            governance = Ownable2Step(coreExecutor).owner();
        }
        require(governance != address(0), "the core executor has no governance");
    }

    function saveOutput(string memory outputPath) internal virtual {
        vm.serializeAddress("bridgehub", "bridgehub_proxy_addr", coreAddresses.bridgehub.proxies.bridgehub);
        vm.serializeAddress("bridges", "l1_nullifier_proxy_addr", coreAddresses.bridges.proxies.l1Nullifier);
        string memory bridges = vm.serializeAddress(
            "bridges",
            "shared_bridge_proxy_addr",
            coreAddresses.bridges.proxies.l1AssetRouter
        );
        // TODO(EVM-744): this has to be renamed to chain type manager
        vm.serializeAddress(
            "state_transition",
            "state_transition_proxy_addr",
            ctmAddresses.stateTransition.proxies.chainTypeManager
        );
        vm.serializeAddress("state_transition", "verifier_addr", ctmAddresses.stateTransition.verifiers.verifier);
        vm.serializeAddress("state_transition", "gkr_whir_verifier_addr", ctmAddresses.gkrWhirVerifier);
        vm.serializeAddress(
            "state_transition",
            "gkr_whir_verifier_setup_data_addr",
            ctmAddresses.gkrWhirVerifierSetupData
        );
        vm.serializeAddress(
            "state_transition",
            "gkr_whir_verifier_registry_addr",
            ctmAddresses.gkrWhirVerifierRegistry
        );
        if (ctmAddresses.multiProof.airbenderVerifier != address(0)) {
            vm.serializeAddress(
                "state_transition",
                "airbender_verifier_addr",
                ctmAddresses.multiProof.airbenderVerifier
            );
        }
        if (ctmAddresses.multiProof.ziskVerifier != address(0)) {
            vm.serializeAddress("state_transition", "zisk_verifier_addr", ctmAddresses.multiProof.ziskVerifier);
        }
        if (ctmAddresses.multiProof.ziskTestnetVerifier != address(0)) {
            vm.serializeAddress(
                "state_transition",
                "zisk_testnet_verifier_addr",
                ctmAddresses.multiProof.ziskTestnetVerifier
            );
        }
        if (ctmAddresses.multiProof.multiProofVerifier != address(0)) {
            vm.serializeAddress(
                "state_transition",
                "multi_proof_verifier_addr",
                ctmAddresses.multiProof.multiProofVerifier
            );
        }
        vm.serializeAddress("state_transition", "genesis_upgrade_addr", ctmAddresses.stateTransition.genesisUpgrade);
        vm.serializeAddress("state_transition", "current_release_addr", ctmAddresses.stateTransition.currentRelease);
        vm.serializeAddress("state_transition", "default_upgrade_addr", deployedChainUpgradeEngine);
        vm.serializeAddress("state_transition", "eip7702_checker_addr", ctmAddresses.admin.eip7702Checker);
        vm.serializeAddress(
            "state_transition",
            "bytecodes_supplier_impl_addr",
            ctmAddresses.stateTransition.implementations.bytecodesSupplier
        );
        vm.serializeAddress(
            "state_transition",
            "interop_fee_manager_proxy_addr",
            ctmAddresses.stateTransition.proxies.interopFeeManager
        );
        string memory stateTransition = vm.serializeAddress(
            "state_transition",
            "bytecodes_supplier_addr",
            ctmAddresses.stateTransition.proxies.bytecodesSupplier
        );

        vm.serializeBytes("contracts_config", "diamond_cut_data", config.contracts.diamondCutData);

        string memory contractsConfig = vm.serializeBytes(
            "contracts_config",
            "force_deployments_data",
            generatedData.forceDeploymentsData
        );
        vm.serializeAddress(
            "deployed_addresses",
            "server_notifier_proxy_addr",
            ctmAddresses.stateTransition.proxies.serverNotifier
        );

        vm.serializeAddress("deployed_addresses", "governance_addr", ctmAddresses.admin.governance);
        vm.serializeAddress("deployed_addresses", "chain_admin", ctmAddresses.chainAdmin);
        vm.serializeString("deployed_addresses", "bridges", bridges);
        vm.serializeAddress(
            "deployed_addresses",
            "transparent_proxy_admin_addr",
            ctmAddresses.admin.transparentProxyAdmin
        );

        vm.serializeAddress(
            "deployed_addresses",
            "validator_timelock_addr",
            ctmAddresses.stateTransition.proxies.validatorTimelock
        );
        vm.serializeAddress(
            "deployed_addresses",
            "l1_rollup_da_manager",
            ctmAddresses.daAddresses.daContracts.rollupDAManager
        );
        vm.serializeAddress(
            "deployed_addresses",
            "rollup_l1_da_validator_addr",
            ctmAddresses.daAddresses.daContracts.rollupSLDAValidator
        );
        vm.serializeAddress(
            "deployed_addresses",
            "no_da_validium_l1_validator_addr",
            ctmAddresses.daAddresses.daContracts.validiumDAValidator
        );
        vm.serializeAddress(
            "deployed_addresses",
            "blobs_zksync_os_l1_da_validator_addr",
            ctmAddresses.daAddresses.l1BlobsDAValidatorZKsyncOS
        );
        vm.serializeAddress(
            "deployed_addresses",
            "avail_l1_da_validator_addr",
            ctmAddresses.daAddresses.availL1DAValidator
        );
        string memory deployedAddresses = vm.serializeString("deployed_addresses", "state_transition", stateTransition);

        vm.serializeUint(
            "chain_creation_params",
            "latest_protocol_version",
            config.contracts.chainCreationParams.latestProtocolVersion
        );
        vm.serializeBytes32("chain_creation_params", "genesis_root", config.contracts.chainCreationParams.genesisRoot);
        vm.serializeUint(
            "chain_creation_params",
            "genesis_rollup_leaf_index",
            config.contracts.chainCreationParams.genesisRollupLeafIndex
        );
        string memory chainCreationParams = vm.serializeBytes32(
            "chain_creation_params",
            "genesis_batch_commitment",
            config.contracts.chainCreationParams.genesisBatchCommitment
        );

        vm.serializeAddress("contracts", "create2_factory_addr", create2FactoryState.create2FactoryAddress);
        string memory contracts = vm.serializeBytes32("contracts", "create2_factory_salt", _create2FactorySalt);

        vm.serializeString("root", "chain_creation_params", chainCreationParams);
        vm.serializeAddress("root", "multicall3_addr", config.contracts.multicall3Addr);
        vm.serializeString("root", "deployed_addresses", deployedAddresses);
        vm.serializeString("root", "contracts", contracts);
        vm.serializeString("root", "contracts_config", contractsConfig);
        string memory toml = vm.serializeString(
            "root",
            "upgrade_executors",
            UpgradeExecutorsRecord.serializeCTM(ctmUpgradeExecutorDeployment)
        );
        vm.writeToml(toml, outputPath);
    }

    /// @dev Pins the ECOSYSTEM governance (the one the CTM executor is nominated to), not
    ///      `ctmAddresses.admin.governance`: without `reuseGovAndAdmin` the latter is the CTM's own.
    function prepareForceDeploymentsData() internal returns (bytes memory) {
        address governance = _ecosystemGovernance();

        FixedForceDeploymentsData memory data = _buildForceDeploymentsData(governance);

        return abi.encode(data);
    }

    /// @dev The `(implementation, proxy)` system-proxy descriptor of `_c` for the genesis
    ///      force-deployments blob, from the cached bytecode infos. Only for the beacon deployer,
    ///      which has no release-table row; every other descriptor comes from {_tableDescriptor}.
    function _getBytecodeInfo(L2EcosystemContract _c) internal virtual returns (bytes memory) {
        (string memory fileName, string memory contractName) = CoreOnGatewayHelper.resolve(_c);
        return
            abi.encode(
                _cachedBytecodeInfo(fileName, contractName),
                _cachedBytecodeInfo("SystemContractProxy.sol", "SystemContractProxy")
            );
    }

    /// @dev The blob field `CTMRelease` requires for `_member`: its table row behind the shell, or
    ///      empty when the row is.
    function _tableDescriptor(
        bytes[] memory _table,
        bytes memory _shell,
        L2EcosystemContract _member
    ) internal pure returns (bytes memory) {
        bytes memory row = _table[uint256(_member)];
        return row.length == 0 ? bytes("") : abi.encode(row, _shell);
    }

    function _buildForceDeploymentsData(
        address _governance
    ) internal virtual returns (FixedForceDeploymentsData memory data) {
        _cacheReleaseBytecodeInfos();
        // The same table the release pins, so its two copies of each implementation agree.
        bytes[] memory table = getL2BytecodeInfoTable();
        bytes memory shell = getL2SystemProxyBytecodeInfo();

        data = FixedForceDeploymentsData({
            l1ChainId: config.l1ChainId,
            l1AssetRouter: coreAddresses.bridges.proxies.l1AssetRouter,
            aliasedL1Governance: AddressAliasHelper.applyL1ToL2Alias(_governance),
            maxNumberOfZKChains: config.contracts.maxNumberOfChains,
            bridgehubBytecodeInfo: _tableDescriptor(table, shell, L2EcosystemContract.L2Bridgehub),
            l2AssetRouterBytecodeInfo: _tableDescriptor(table, shell, L2EcosystemContract.L2AssetRouter),
            l2NtvBytecodeInfo: _tableDescriptor(table, shell, L2EcosystemContract.L2NativeTokenVault),
            messageRootBytecodeInfo: _tableDescriptor(table, shell, L2EcosystemContract.L2MessageRoot),
            beaconDeployerInfo: _getBytecodeInfo(L2EcosystemContract.UpgradeableBeaconDeployer),
            baseTokenHolderBytecodeInfo: _tableDescriptor(table, shell, L2EcosystemContract.BaseTokenHolder),
            chainAssetHandlerBytecodeInfo: _tableDescriptor(table, shell, L2EcosystemContract.L2ChainAssetHandler),
            interopCenterBytecodeInfo: _tableDescriptor(table, shell, L2EcosystemContract.InteropCenter),
            interopHandlerBytecodeInfo: _tableDescriptor(table, shell, L2EcosystemContract.L2InteropHandler),
            assetTrackerBytecodeInfo: _tableDescriptor(table, shell, L2EcosystemContract.L2AssetTracker),
            l2SharedBridgeLegacyImpl: address(0),
            l2BridgedStandardERC20Impl: address(0),
            aliasedChainRegistrationSender: AddressAliasHelper.applyL1ToL2Alias(
                coreAddresses.bridgehub.proxies.chainRegistrationSender
            ),
            // Retained as address(0) for force-deployments ABI compatibility; the legacy forced beacon is gone.
            dangerousTestOnlyForcedBeacon: address(0),
            zkTokenAssetId: config.zkTokenAssetId
        });
    }

    /// @dev Under the CTM-domain ProxyAdmin like every other per-CTM proxy, so its implementation
    ///      swaps ride the same operation rows (see {docs/upgrade-operations.md}).
    function deployServerNotifier() internal returns (address implementation, address proxy) {
        (implementation, proxy) = deployTuppWithContract("ServerNotifier");
    }

    function saveDiamondSelectors() public {
        AdminFacet adminFacet = new AdminFacet(block.chainid, RollupDAManager(address(0)));
        GettersFacet gettersFacet = new GettersFacet();
        MailboxFacet mailboxFacet = new MailboxFacet(
            block.chainid,
            coreAddresses.bridgehub.proxies.chainAssetHandler,
            IEIP7702Checker(address(1)),
            false
        );
        ExecutorFacet executorFacet = new ExecutorFacet();
        MigratorFacet migratorFacet = new MigratorFacet(1, false);
        CommitterFacet committerFacet = new CommitterFacet(1);
        bytes4[] memory adminFacetSelectors = Utils.getAllSelectors(address(adminFacet).code);
        bytes4[] memory gettersFacetSelectors = Utils.getAllSelectors(address(gettersFacet).code);
        bytes4[] memory mailboxFacetSelectors = Utils.getAllSelectors(address(mailboxFacet).code);
        bytes4[] memory executorFacetSelectors = Utils.getAllSelectors(address(executorFacet).code);
        bytes4[] memory migratorFacetSelectors = Utils.getAllSelectors(address(migratorFacet).code);
        bytes4[] memory committerFacetSelectors = Utils.getAllSelectors(address(committerFacet).code);

        string memory root = vm.projectRoot();
        string memory outputPath = string.concat(root, "/script-out/diamond-selectors.toml");

        bytes memory adminFacetSelectorsBytes = abi.encode(adminFacetSelectors);
        bytes memory gettersFacetSelectorsBytes = abi.encode(gettersFacetSelectors);
        bytes memory mailboxFacetSelectorsBytes = abi.encode(mailboxFacetSelectors);
        bytes memory executorFacetSelectorsBytes = abi.encode(executorFacetSelectors);
        bytes memory migratorFacetSelectorsBytes = abi.encode(migratorFacetSelectors);
        bytes memory committerFacetSelectorsBytes = abi.encode(committerFacetSelectors);

        vm.serializeBytes("diamond_selectors", "admin_facet_selectors", adminFacetSelectorsBytes);
        vm.serializeBytes("diamond_selectors", "getters_facet_selectors", gettersFacetSelectorsBytes);
        vm.serializeBytes("diamond_selectors", "mailbox_facet_selectors", mailboxFacetSelectorsBytes);
        vm.serializeBytes("diamond_selectors", "executor_facet_selectors", executorFacetSelectorsBytes);
        vm.serializeBytes("diamond_selectors", "migrator_facet_selectors", migratorFacetSelectorsBytes);
        string memory toml = vm.serializeBytes(
            "diamond_selectors",
            "committer_facet_selectors",
            committerFacetSelectorsBytes
        );

        vm.writeToml(toml, outputPath);
    }

    // add this to be excluded from coverage report
    function test() internal virtual override {}
}

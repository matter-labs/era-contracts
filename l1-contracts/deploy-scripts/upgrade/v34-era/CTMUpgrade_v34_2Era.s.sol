// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

// solhint-disable no-console, gas-custom-errors

import {Script, console2 as console} from "forge-std/Script.sol";
import {stdToml} from "forge-std/StdToml.sol";
import {SafeCast} from "@openzeppelin/contracts-v4/utils/math/SafeCast.sol";
import {ProxyAdmin} from "@openzeppelin/contracts-v4/proxy/transparent/ProxyAdmin.sol";
import {ITransparentUpgradeableProxy} from "@openzeppelin/contracts-v4/proxy/transparent/TransparentUpgradeableProxy.sol";

import {Call} from "contracts/governance/Common.sol";
import {StateTransitionContracts} from "contracts/common/StateTransitionTypes.sol";
import {AIRBENDER_PROOF_SYSTEM_MASK, BOOJUM_PROOF_SYSTEM_MASK, ERA_MULTI_PROOF_TYPE} from "contracts/common/Config.sol";
import {SemVer} from "contracts/common/libraries/SemVer.sol";
import {IL1Bridgehub} from "contracts/core/bridgehub/IL1Bridgehub.sol";
import {L1Bridgehub} from "contracts/core/bridgehub/L1Bridgehub.sol";
import {IChainAssetHandlerBase} from "contracts/core/chain-asset-handler/IChainAssetHandler.sol";
import {IAdmin} from "contracts/state-transition/chain-interfaces/IAdmin.sol";
import {IGetters} from "contracts/state-transition/chain-interfaces/IGetters.sol";
import {IEraMultiProofVerifier} from "contracts/state-transition/chain-interfaces/IEraMultiProofVerifier.sol";
import {IVerifierV2} from "contracts/state-transition/chain-interfaces/IVerifierV2.sol";
import {ChainCreationParams, IChainTypeManager} from "contracts/state-transition/IChainTypeManager.sol";
import {ChainTypeManagerBase} from "contracts/state-transition/ChainTypeManagerBase.sol";
import {Diamond} from "contracts/state-transition/libraries/Diamond.sol";
import {ProposedUpgradeLib} from "contracts/state-transition/libraries/ProposedUpgradeLib.sol";
import {EraAirbenderV3Verifier} from "contracts/state-transition/verifiers/EraAirbenderV3Verifier.sol";
import {EraMultiProofVerifier} from "contracts/state-transition/verifiers/EraMultiProofVerifier.sol";
import {IEraMultisigValidator} from "contracts/state-transition/validators/interfaces/IEraMultisigValidator.sol";
import {IValidatorTimelock} from "contracts/state-transition/validators/interfaces/IValidatorTimelock.sol";
import {PermissionlessValidator} from "contracts/state-transition/validators/PermissionlessValidator.sol";
import {IDefaultUpgrade} from "contracts/upgrades/IDefaultUpgrade.sol";

import {Utils} from "../../utils/Utils.sol";
import {BytecodeUtils} from "../../utils/bytecode/BytecodeUtils.s.sol";
import {DeployCTML1OrGateway} from "../../ctm/DeployCTML1OrGateway.sol";
import {DefaultCTMUpgrade} from "../default-upgrade/DefaultCTMUpgrade.s.sol";
import {UpgradeHelperLib} from "../default-upgrade/UpgradeHelperLib.sol";

/// @notice v34.2 Era: chains get a multi-proof verifier whose Airbender verifier is `EraAirbenderV3Verifier` (proof
/// type 10, `docs/era-airbender-v3-verifier.md`); Boojum and the facets stay. The adapter records a proof only when the
/// CTM's ValidatorTimelock or PermissionlessValidator submits it, so stage 1 first upgrades those (and the input's
/// EraMultisigValidators), then calls `createNewPatchUpgrade`, which builds the cut on chain.
/// @dev The FFLONK verifier is reused: the genesis keeps its key, so the input names a deployed one. The old version
/// may be any earlier patch of the same minor (testnet3 goes from v0.34.0). As in v0.34.1, only `DefaultCTMUpgrade`'s
/// storage and deploy helpers are used, and the test chain's creation params come from a committed output checked
/// against the CTM's hashes (pruning RPCs drop the event logs).
// solhint-disable-next-line contract-name-capwords
contract CTMUpgrade_v34_2Era is Script, DefaultCTMUpgrade {
    using stdToml for string;

    /// @dev `createNewChain`'s `_salt` for the test chain, as in the other upgrade scripts.
    uint256 internal constant TEST_CREATE_CHAIN_SALT = 5;
    /// @dev `EraMultiProofVerifier.verificationKeyHash(uint256)`'s proof types: Boojum FFLONK and Airbender.
    uint256 internal constant BOOJUM_VK_TYPE = 0;
    uint256 internal constant AIRBENDER_VK_TYPE = 2;
    /// @dev The proof type of the layout this patch retires: `[4, boojum 24 words, Airbender PLONK 44 words]`.
    uint256 internal constant ERA_V2_MULTI_PROOF_TYPE = 4;
    uint8 internal constant BOTH_PROOF_SYSTEMS = BOOJUM_PROOF_SYSTEM_MASK | AIRBENDER_PROOF_SYSTEM_MASK;

    /// @notice Parsed input, see `upgrade-envs/v0.34.2-era/<env>.toml`.
    // solhint-disable-next-line gas-struct-packing
    struct PatchInput {
        address ctm;
        bool testnetVerifier;
        uint256 oldProtocolVersion;
        uint256 newProtocolVersion;
        bytes32 create2FactorySalt;
        uint256[] chainIds;
        address boojumVerifier;
        /// @dev The EraMultisigValidator proxies in front of the CTM's ValidatorTimelock; may be empty.
        address[] eraMultisigValidators;
    }

    PatchInput internal patchInput;
    /// @dev The CTM's `ChainCreationParams`, ABI-encoded; checked against its stored hashes.
    bytes internal creationParams;
    address internal oldVerifier;
    bytes32 internal newBoojumVk;
    bytes32 internal newAirbenderVk;
    /// @dev The ProxyAdmin of every validator proxy this patch upgrades.
    address internal validatorsProxyAdmin;
    address internal oldValidatorTimelockImplementation;
    address internal oldPermissionlessValidatorImplementation;
    address[] internal oldEraMultisigValidatorImplementations;
    /// @dev Zero when the input lists no EraMultisigValidator.
    address internal eraMultisigValidatorImplementation;

    function prepare(string memory _permanentValuesPath, string memory _inputPath, string memory _outputPath) public {
        string memory root = vm.projectRoot();
        _loadInput(string.concat(root, _permanentValuesPath), string.concat(root, _inputPath));
        _checkLiveState();
        _initializePatchConfig();
        _checkValidators();

        _deployPatchContracts();
        _checkDeployments();
        newlyGeneratedData.upgradeCutData = abi.encode(_buildUpgradeCut());

        string memory outputPath = string.concat(root, _outputPath);
        _savePatchOutput(outputPath);
        console.log("v34.2: output written to", outputPath);
    }

    // ======================== Input and live-state checks ========================

    function _loadInput(string memory _permanentValuesPath, string memory _inputPath) internal {
        string memory permanent = vm.readFile(_permanentValuesPath);
        require(!permanent.readBool("$.ctm_contracts.ctms[0].is_zk_sync_os"), "v34.2: first CTM is not Era");
        patchInput.ctm = permanent.readAddress("$.ctm_contracts.ctms[0].proxy");

        string memory toml = vm.readFile(_inputPath);
        patchInput.testnetVerifier = toml.readBool("$.testnet_verifier");
        patchInput.oldProtocolVersion = toml.readUint("$.old_protocol_version");
        patchInput.newProtocolVersion = toml.readUint("$.new_protocol_version");
        patchInput.create2FactorySalt = toml.readBytes32("$.create2_factory_salt");
        patchInput.chainIds = toml.readUintArray("$.chain_ids");
        patchInput.boojumVerifier = toml.readAddress("$.boojum_verifier");
        patchInput.eraMultisigValidators = toml.readAddressArray("$.era_multisig_validators");

        string memory paramsToml = vm.readFile(
            string.concat(vm.projectRoot(), toml.readString("$.chain_creation_params_toml"))
        );
        creationParams = paramsToml.readBytes("$.contracts_config.new_chain_creation_params");

        // The keys the provers prove against. The genesis's version label is not checked: it depends on how mainnet
        // takes these keys.
        string memory genesis = vm.readFile(Utils.genesisConfigPath(false));
        newBoojumVk = vm.parseJsonBytes32(genesis, "$.prover.fflonk_snark_wrapper_vk_hash");
        newAirbenderVk = vm.parseJsonBytes32(genesis, "$.prover.airbender_snark_wrapper_vk_hash");
    }

    /// @dev Fail before deploying anything if the input does not describe the live CTM and chains.
    function _checkLiveState() internal {
        IChainTypeManager ctm = IChainTypeManager(patchInput.ctm);
        uint256 oldVersion = patchInput.oldProtocolVersion;
        uint256 newVersion = patchInput.newProtocolVersion;
        require(!ctm.isZKsyncOS(), "v34.2: not an Era CTM");
        require(ctm.protocolVersion() == oldVersion, "v34.2: CTM not on the old version");
        // createNewPatchUpgrade's rule: same major and minor, a higher patch.
        (uint32 oldMajor, uint32 oldMinor, uint32 oldPatch) = SemVer.unpackSemVer(SafeCast.toUint96(oldVersion));
        (uint32 newMajor, uint32 newMinor, uint32 newPatch) = SemVer.unpackSemVer(SafeCast.toUint96(newVersion));
        require(
            newMajor == oldMajor && newMinor == oldMinor && newPatch > oldPatch,
            "v34.2: new version is not a later patch"
        );
        require(ctm.upgradeCutHash(oldVersion) == bytes32(0), "v34.2: old version already has an upgrade");
        // createNewPatchUpgrade would overwrite it.
        require(ctm.protocolVersionVerifier(newVersion) == address(0), "v34.2: new version already has a verifier");
        require(patchInput.create2FactorySalt != bytes32(0), "v34.2: zero salt");

        oldVerifier = ctm.protocolVersionVerifier(oldVersion);
        require(oldVerifier != address(0), "v34.2: no verifier for the old version");
        IEraMultiProofVerifier old = IEraMultiProofVerifier(oldVerifier);
        require(
            old.IS_TESTNET_VERIFIER() == patchInput.testnetVerifier,
            "v34.2: testnet flag differs from the live verifier"
        );
        require(old.acceptedProofType() == ERA_V2_MULTI_PROOF_TYPE, "v34.2: the live verifier is not on the v2 layout");
        require(
            EraMultiProofVerifier(oldVerifier).verificationKeyHash(AIRBENDER_VK_TYPE) != newAirbenderVk,
            "v34.2: genesis Airbender key is the live one"
        );
        _checkBoojumVerifier();

        uint256 chainCount = patchInput.chainIds.length;
        require(chainCount > 0, "v34.2: no chains");
        for (uint256 i = 0; i < chainCount; ++i) {
            address chain = ctm.getZKChain(patchInput.chainIds[i]);
            require(chain != address(0), "v34.2: chain not on the CTM");
            require(IGetters(chain).getProtocolVersion() == oldVersion, "v34.2: chain not on the old version");
            require(IGetters(chain).getVerifier() == oldVerifier, "v34.2: chain verifier is not the CTM's");
            // The patch is registered on this CTM only; a chain settling elsewhere would follow its gateway's.
            require(IGetters(chain).getSettlementLayer() == address(0), "v34.2: chain does not settle on L1");
        }

        // createNewPatchUpgrade carries these forward unchanged; the test chain is created with them.
        ChainCreationParams memory params = abi.decode(creationParams, (ChainCreationParams));
        ChainTypeManagerBase ctmBase = ChainTypeManagerBase(patchInput.ctm);
        require(
            keccak256(abi.encode(params.diamondCut)) == ctmBase.initialCutHash(),
            "v34.2: creation cut is not the CTM's"
        );
        require(
            keccak256(abi.encode(params.forceDeploymentsData)) == ctmBase.initialForceDeploymentHash(),
            "v34.2: force deployments are not the CTM's"
        );
    }

    /// @dev The reused FFLONK verifier: `EraVerifierFflonk`'s code (no immutables, so the runtime hash identifies it)
    ///      with the genesis key, and the live one if the old verifier already proves with that key.
    function _checkBoojumVerifier() internal view {
        address boojumVerifier = patchInput.boojumVerifier;
        require(
            boojumVerifier.codehash ==
                keccak256(BytecodeUtils.readDeployedBytecodeL1(true, "EraVerifierFflonk.sol", "EraVerifierFflonk")),
            "v34.2: boojum_verifier is not EraVerifierFflonk"
        );
        require(
            IVerifierV2(boojumVerifier).verificationKeyHash() == newBoojumVk,
            "v34.2: boojum_verifier's key is not the genesis one"
        );
        if (EraMultiProofVerifier(oldVerifier).verificationKeyHash(BOOJUM_VK_TYPE) == newBoojumVk) {
            require(
                address(IEraMultiProofVerifier(oldVerifier).BOOJUM_VERIFIER()) == boojumVerifier,
                "v34.2: boojum_verifier is not the live one"
            );
        }
    }

    /// @dev Sets every value the deployments and calls read.
    function _initializePatchConfig() internal {
        setCreate2Salt(patchInput.create2FactorySalt);
        config.l1ChainId = block.chainid;
        config.isZKsyncOS = false;
        config.testnetVerifier = patchInput.testnetVerifier;

        IChainTypeManager ctm = IChainTypeManager(patchInput.ctm);
        bridgehub = L1Bridgehub(ctm.BRIDGE_HUB());
        coreAddresses.bridgehub.proxies.bridgehub = address(bridgehub);
        coreAddresses.bridgehub.proxies.chainAssetHandler = bridgehub.chainAssetHandler();
        ctmAddresses.stateTransition.proxies.chainTypeManager = patchInput.ctm;
        ctmAddresses.stateTransition.proxies.serverNotifier = ctm.serverNotifierAddress();
        ctmAddresses.stateTransition.proxies.validatorTimelock = ctm.validatorTimelockPostV29();
        ctmAddresses.stateTransition.proxies.permissionlessValidator = ctm.PERMISSIONLESS_VALIDATOR();
        ctmAddresses.stateTransition.verifiers.verifierFflonk = patchInput.boojumVerifier;
    }

    /// @dev Every validator proxy the patch upgrades must sit behind one ProxyAdmin owned by the CTM's owner, who
    ///      executes stage 1.
    function _checkValidators() internal {
        address timelock = ctmAddresses.stateTransition.proxies.validatorTimelock;
        address permissionless = ctmAddresses.stateTransition.proxies.permissionlessValidator;
        require(timelock != address(0) && permissionless != address(0), "v34.2: CTM validator not set");
        validatorsProxyAdmin = Utils.getProxyAdminAddress(timelock);
        require(validatorsProxyAdmin != address(0), "v34.2: ValidatorTimelock has no ProxyAdmin");
        require(
            ProxyAdmin(validatorsProxyAdmin).owner() == ChainTypeManagerBase(patchInput.ctm).owner(),
            "v34.2: validators' ProxyAdmin is not the CTM owner's"
        );
        require(
            address(IValidatorTimelock(timelock).BRIDGE_HUB()) == address(bridgehub),
            "v34.2: ValidatorTimelock bridgehub"
        );
        require(
            Utils.getProxyAdminAddress(permissionless) == validatorsProxyAdmin,
            "v34.2: PermissionlessValidator ProxyAdmin"
        );
        oldValidatorTimelockImplementation = Utils.getImplementation(timelock);
        oldPermissionlessValidatorImplementation = Utils.getImplementation(permissionless);

        uint256 multisigCount = patchInput.eraMultisigValidators.length;
        for (uint256 i = 0; i < multisigCount; ++i) {
            address multisig = patchInput.eraMultisigValidators[i];
            for (uint256 j = 0; j < i; ++j) {
                require(patchInput.eraMultisigValidators[j] != multisig, "v34.2: EraMultisigValidator listed twice");
            }
            require(
                Utils.getProxyAdminAddress(multisig) == validatorsProxyAdmin,
                "v34.2: EraMultisigValidator ProxyAdmin"
            );
            require(
                IEraMultisigValidator(multisig).validatorTimelock() == timelock,
                "v34.2: EraMultisigValidator is not in front of the CTM's ValidatorTimelock"
            );
            require(
                address(IEraMultisigValidator(multisig).BRIDGE_HUB()) == address(bridgehub),
                "v34.2: EraMultisigValidator bridgehub"
            );
            oldEraMultisigValidatorImplementations.push(Utils.getImplementation(multisig));
        }
    }

    // ======================== Deployments ========================

    /// @dev The deployer's transactions, in order; each one's constructor args are set before it. The setup data
    ///      contract has no source, so it skips `deploySimpleContract`'s Etherscan line.
    function _deployPatchContracts() internal {
        ctmAddresses.l1Specific.gkrWhirVerifierSetupData = deployViaCreate2(
            getCreationCode("GkrWhirVerifierSetupData", false)
        );
        address adapter = deploySimpleContract("EraAirbenderV3Verifier", false);
        ctmAddresses.stateTransition.verifiers.airbenderVerifier = adapter;
        ctmAddresses.l1Specific.gkrWhirVerifier = EraAirbenderV3Verifier(adapter).GKR_WHIR_VERIFIER();
        (, string memory verifierName) = DeployCTML1OrGateway.resolveChainVerifier(false, config.testnetVerifier);
        ctmAddresses.stateTransition.verifiers.verifier = deploySimpleContract(verifierName, false);
        ctmAddresses.stateTransition.defaultUpgrade = deployUsedUpgradeContract();
        ctmAddresses.stateTransition.implementations.validatorTimelock = deploySimpleContract(
            "ValidatorTimelock",
            false
        );
        ctmAddresses.stateTransition.implementations.permissionlessValidator = deploySimpleContract(
            "PermissionlessValidator",
            false
        );
        if (patchInput.eraMultisigValidators.length > 0) {
            eraMultisigValidatorImplementation = deploySimpleContract("EraMultisigValidator", false);
        }
    }

    /// @dev The base has no case for `EraMultisigValidator`; like the other two validators it takes the bridgehub.
    function getCreationCalldata(
        string memory _contractName,
        bool _isZKBytecode
    ) internal view override returns (bytes memory) {
        if (compareStrings(_contractName, "EraMultisigValidator")) {
            return abi.encode(coreAddresses.bridgehub.proxies.bridgehub);
        }
        return super.getCreationCalldata(_contractName, _isZKBytecode);
    }

    /// @dev `DefaultUpgrade`, as v0.34.1: v34's `EraSettlementLayerV34Upgrade` reverts unless every committed batch is
    ///      executed.
    function deployUsedUpgradeContract() internal override returns (address) {
        return deploySimpleContract("DefaultUpgrade", false);
    }

    /// @dev The provers prove against the genesis keys, the Airbender one through the v3 adapter.
    function _checkDeployments() internal view {
        IEraMultiProofVerifier verifier = IEraMultiProofVerifier(ctmAddresses.stateTransition.verifiers.verifier);
        address adapter = ctmAddresses.stateTransition.verifiers.airbenderVerifier;
        require(address(verifier.BOOJUM_VERIFIER()) == patchInput.boojumVerifier, "v34.2: verifier Boojum slot");
        require(address(verifier.AIRBENDER_VERIFIER()) == adapter, "v34.2: verifier Airbender slot");
        require(verifier.IS_TESTNET_VERIFIER() == patchInput.testnetVerifier, "v34.2: verifier testnet flag");
        require(verifier.acceptedProofType() == ERA_MULTI_PROOF_TYPE, "v34.2: verifier proof type");
        require(verifier.supportedProofSystems() == BOTH_PROOF_SYSTEMS, "v34.2: verifier proof systems");
        // The no-argument key is the one the node stores for the patch.
        EraMultiProofVerifier router = EraMultiProofVerifier(address(verifier));
        require(router.verificationKeyHash() == newBoojumVk, "v34.2: verifier key");
        require(router.verificationKeyHash(BOOJUM_VK_TYPE) == newBoojumVk, "v34.2: Boojum key is not the genesis one");
        require(
            router.verificationKeyHash(AIRBENDER_VK_TYPE) == newAirbenderVk,
            "v34.2: Airbender key is not the genesis one"
        );
        require(
            EraAirbenderV3Verifier(adapter).verificationKeyHash() == newAirbenderVk,
            "v34.2: adapter key is not the genesis one"
        );
        require(ctmAddresses.l1Specific.gkrWhirVerifier.code.length > 0, "v34.2: GkrWhirVerifier not deployed");
        (bytes32 setupRuntimeHash, ) = BytecodeUtils.readAirbenderV3ProgramValues();
        require(
            ctmAddresses.l1Specific.gkrWhirVerifierSetupData.codehash == setupRuntimeHash,
            "v34.2: setup data runtime hash"
        );
        // The adapter has no zero checks: anything else would leave the chains no way to record a proof.
        require(
            EraAirbenderV3Verifier(adapter).VALIDATOR_TIMELOCK() ==
                ctmAddresses.stateTransition.proxies.validatorTimelock,
            "v34.2: adapter ValidatorTimelock"
        );
        require(
            EraAirbenderV3Verifier(adapter).PERMISSIONLESS_VALIDATOR() ==
                ctmAddresses.stateTransition.proxies.permissionlessValidator,
            "v34.2: adapter PermissionlessValidator"
        );
        require(
            address(IValidatorTimelock(ctmAddresses.stateTransition.implementations.validatorTimelock).BRIDGE_HUB()) ==
                address(bridgehub),
            "v34.2: ValidatorTimelock implementation bridgehub"
        );
        require(
            address(
                PermissionlessValidator(ctmAddresses.stateTransition.implementations.permissionlessValidator)
                    .BRIDGE_HUB()
            ) == address(bridgehub),
            "v34.2: PermissionlessValidator implementation bridgehub"
        );
        if (eraMultisigValidatorImplementation != address(0)) {
            require(
                address(IEraMultisigValidator(eraMultisigValidatorImplementation).BRIDGE_HUB()) == address(bridgehub),
                "v34.2: EraMultisigValidator implementation bridgehub"
            );
        }
    }

    // ======================== Upgrade data ========================

    /// @dev The cut `createNewPatchUpgrade` builds on chain; chains must pass it to `upgradeChainFromVersion`.
    function _buildUpgradeCut() internal view returns (Diamond.DiamondCutData memory) {
        return
            Diamond.DiamondCutData({
                facetCuts: new Diamond.FacetCut[](0),
                initAddress: ctmAddresses.stateTransition.defaultUpgrade,
                initCalldata: abi.encodeCall(
                    IDefaultUpgrade.upgrade,
                    (ProposedUpgradeLib.emptyProposedUpgrade(patchInput.newProtocolVersion))
                )
            });
    }

    function _upgradeCut() internal view returns (Diamond.DiamondCutData memory) {
        return abi.decode(newlyGeneratedData.upgradeCutData, (Diamond.DiamondCutData));
    }

    // ======================== Calls ========================

    function prepareStage0GovernanceCalls() public view override returns (Call[] memory calls) {
        calls = preparePauseGatewayMigrationsCall();
    }

    /// @dev Re-pauses first: every PUH unfreeze unpauses migrations (an emergency execution's included, and anyone can
    ///      call `PUH.reinforceUnfreeze()` between proposals), and `createNewPatchUpgrade` reverts unless paused. The
    ///      validators are upgraded before the patch is registered, so the submit path exists once a chain can move.
    function prepareStage1GovernanceCalls() public view override returns (Call[] memory calls) {
        Call[] memory validatorUpgrades = _validatorUpgradeCalls();
        uint256 upgradeCount = validatorUpgrades.length;
        calls = new Call[](upgradeCount + 2);
        calls[0] = preparePauseGatewayMigrationsCall()[0];
        for (uint256 i = 0; i < upgradeCount; ++i) {
            calls[1 + i] = validatorUpgrades[i];
        }
        calls[upgradeCount + 1] = Call({
            target: patchInput.ctm,
            value: 0,
            data: abi.encodeCall(
                IChainTypeManager.createNewPatchUpgrade,
                (
                    patchInput.oldProtocolVersion,
                    // Chains still on the old version keep committing and proving with v2 proofs.
                    UpgradeHelperLib.getOldProtocolDeadline(),
                    patchInput.newProtocolVersion,
                    ctmAddresses.stateTransition.verifiers.verifier,
                    ctmAddresses.stateTransition.defaultUpgrade
                )
            )
        });
    }

    /// @dev Plain `ProxyAdmin.upgrade`, as v31's ValidatorTimelock upgrade: the proxies are initialized, and the new
    ///      implementations add no storage that needs it.
    function _validatorUpgradeCalls() internal view returns (Call[] memory calls) {
        uint256 multisigCount = patchInput.eraMultisigValidators.length;
        calls = new Call[](2 + multisigCount);
        calls[0] = _proxyUpgradeCall(
            ctmAddresses.stateTransition.proxies.validatorTimelock,
            ctmAddresses.stateTransition.implementations.validatorTimelock
        );
        calls[1] = _proxyUpgradeCall(
            ctmAddresses.stateTransition.proxies.permissionlessValidator,
            ctmAddresses.stateTransition.implementations.permissionlessValidator
        );
        for (uint256 i = 0; i < multisigCount; ++i) {
            calls[2 + i] = _proxyUpgradeCall(patchInput.eraMultisigValidators[i], eraMultisigValidatorImplementation);
        }
    }

    function _proxyUpgradeCall(address _proxy, address _implementation) internal view returns (Call memory) {
        return
            Call({
                target: validatorsProxyAdmin,
                value: 0,
                data: abi.encodeCall(
                    ProxyAdmin.upgrade,
                    (ITransparentUpgradeableProxy(payable(_proxy)), _implementation)
                )
            });
    }

    function prepareStage2GovernanceCalls() public view override returns (Call[] memory calls) {
        calls = new Call[](1);
        calls[0] = Call({
            target: coreAddresses.bridgehub.proxies.chainAssetHandler,
            value: 0,
            data: abi.encodeCall(IChainAssetHandlerBase.unpauseMigration, ())
        });
    }

    /// @notice The call that moves a chain from the old to the new version, sent to its diamond.
    function _upgradeChainCall(uint256 _chainId) internal view returns (Call memory) {
        address chain = IChainTypeManager(patchInput.ctm).getZKChain(_chainId);
        return
            Call({
                target: chain,
                value: 0,
                data: abi.encodeCall(
                    IAdmin.upgradeChainFromVersion,
                    (chain, patchInput.oldProtocolVersion, _upgradeCut())
                )
            });
    }

    /// @notice Test-only: `createNewChain` of a fresh Era chain on the patched CTM, from the bridgehub admin, with the
    ///         CTM's unchanged creation params.
    function _testCreateChainCall() internal view returns (Call[] memory calls) {
        ChainCreationParams memory params = abi.decode(creationParams, (ChainCreationParams));
        calls = new Call[](1);
        calls[0] = Call({
            target: address(bridgehub),
            value: 0,
            data: abi.encodeCall(
                IL1Bridgehub.createNewChain,
                (
                    ERA_TEST_CREATE_CHAIN_ID,
                    patchInput.ctm,
                    bridgehub.baseTokenAssetId(patchInput.chainIds[0]),
                    TEST_CREATE_CHAIN_SALT,
                    bridgehub.admin(),
                    abi.encode(abi.encode(params.diamondCut), params.forceDeploymentsData),
                    new bytes[](0)
                )
            )
        });
    }

    // ======================== Output ========================

    function _savePatchOutput(string memory _outputPath) internal {
        vm.serializeString("root", "contracts_config", _serializeContractsConfig());
        vm.serializeString("root", "state_transition", _serializeStateTransition());
        vm.serializeString("root", "deployed_addresses", _serializeDeployedAddresses());
        vm.serializeString("root", "contracts", _serializeCreate2());
        vm.serializeString("root", "governance_calls", _serializeGovernanceCalls());
        vm.writeToml(vm.serializeString("root", "test_upgrade_calls", _serializeTestCalls()), _outputPath);
    }

    function _serializeContractsConfig() internal returns (string memory) {
        string memory k = "contracts_config";
        EraMultiProofVerifier old = EraMultiProofVerifier(oldVerifier);
        EraMultiProofVerifier verifier = EraMultiProofVerifier(ctmAddresses.stateTransition.verifiers.verifier);
        bytes memory upgradeCutData = newlyGeneratedData.upgradeCutData;
        vm.serializeUint(k, "old_protocol_version", patchInput.oldProtocolVersion);
        vm.serializeUint(k, "new_protocol_version", patchInput.newProtocolVersion);
        // A string: 2^256 - 1 doesn't fit a TOML integer.
        vm.serializeString(k, "old_protocol_version_deadline", vm.toString(UpgradeHelperLib.getOldProtocolDeadline()));
        vm.serializeAddress(k, "chain_type_manager", patchInput.ctm);
        vm.serializeAddress(k, "old_verifier", oldVerifier);
        vm.serializeUint(k, "old_accepted_proof_type", old.acceptedProofType());
        vm.serializeBytes32(k, "old_verifier_vk_hash", old.verificationKeyHash());
        vm.serializeBytes32(k, "old_boojum_vk_hash", old.verificationKeyHash(BOOJUM_VK_TYPE));
        vm.serializeBytes32(k, "old_airbender_vk_hash", old.verificationKeyHash(AIRBENDER_VK_TYPE));
        vm.serializeAddress(k, "validators_proxy_admin", validatorsProxyAdmin);
        vm.serializeAddress(k, "old_validator_timelock_implementation", oldValidatorTimelockImplementation);
        vm.serializeAddress(k, "old_permissionless_validator_implementation", oldPermissionlessValidatorImplementation);
        vm.serializeAddress(k, "era_multisig_validators", patchInput.eraMultisigValidators);
        vm.serializeAddress(k, "old_era_multisig_validator_implementations", oldEraMultisigValidatorImplementations);
        vm.serializeAddress(k, "verifier", address(verifier));
        vm.serializeUint(k, "accepted_proof_type", verifier.acceptedProofType());
        // The node stores the no-argument key as the patch's snark wrapper key.
        vm.serializeBytes32(k, "verifier_vk_hash", verifier.verificationKeyHash());
        vm.serializeBytes32(k, "boojum_vk_hash", verifier.verificationKeyHash(BOOJUM_VK_TYPE));
        vm.serializeBytes32(k, "airbender_vk_hash", verifier.verificationKeyHash(AIRBENDER_VK_TYPE));
        vm.serializeBytes(k, "upgrade_cut_data", upgradeCutData);
        return vm.serializeBytes32(k, "upgrade_cut_hash", keccak256(upgradeCutData));
    }

    /// @dev `verifier_fflonk_addr` and the two validator proxies are live contracts (protocol-ops checks the adapter's
    ///      constructor args against the latter); the rest are this run's deployments, zero for an EraMultisigValidator
    ///      when none is listed. Key names as `DeployCTM` and `DefaultCTMUpgrade` write them.
    function _serializeStateTransition() internal returns (string memory) {
        string memory k = "state_transition";
        StateTransitionContracts memory proxies = ctmAddresses.stateTransition.proxies;
        StateTransitionContracts memory implementations = ctmAddresses.stateTransition.implementations;
        vm.serializeAddress(k, "chain_type_manager_proxy", patchInput.ctm);
        vm.serializeAddress(k, "validator_timelock_addr", proxies.validatorTimelock);
        vm.serializeAddress(k, "validator_timelock_implementation_addr", implementations.validatorTimelock);
        vm.serializeAddress(k, "permissionless_validator_addr", proxies.permissionlessValidator);
        vm.serializeAddress(k, "permissionless_validator_implementation_addr", implementations.permissionlessValidator);
        vm.serializeAddress(k, "era_multisig_validator_implementation_addr", eraMultisigValidatorImplementation);
        vm.serializeAddress(k, "verifier_addr", ctmAddresses.stateTransition.verifiers.verifier);
        vm.serializeAddress(k, "verifier_fflonk_addr", ctmAddresses.stateTransition.verifiers.verifierFflonk);
        vm.serializeAddress(k, "airbender_verifier_addr", ctmAddresses.stateTransition.verifiers.airbenderVerifier);
        vm.serializeAddress(k, "gkr_whir_verifier_addr", ctmAddresses.l1Specific.gkrWhirVerifier);
        vm.serializeAddress(k, "gkr_whir_verifier_setup_data_addr", ctmAddresses.l1Specific.gkrWhirVerifierSetupData);
        return vm.serializeAddress(k, "default_upgrade_addr", ctmAddresses.stateTransition.defaultUpgrade);
    }

    function _serializeDeployedAddresses() internal returns (string memory) {
        string memory k = "deployed_addresses";
        vm.serializeAddress(k, "chain_asset_handler_addr", coreAddresses.bridgehub.proxies.chainAssetHandler);
        vm.serializeAddress(k, "server_notifier_proxy_addr", ctmAddresses.stateTransition.proxies.serverNotifier);
        return
            vm.serializeAddress(k, "validator_timelock_addr", ctmAddresses.stateTransition.proxies.validatorTimelock);
    }

    /// @dev The CREATE2 factory and the salt every deployment used.
    function _serializeCreate2() internal returns (string memory) {
        (address factory, bytes32 salt) = getCreate2FactoryParams();
        vm.serializeAddress("contracts", "create2_factory_addr", factory);
        return vm.serializeBytes32("contracts", "create2_factory_salt", salt);
    }

    function _serializeGovernanceCalls() internal returns (string memory) {
        string memory k = "governance_calls";
        vm.serializeBytes(k, "stage0_calls", abi.encode(prepareStage0GovernanceCalls()));
        vm.serializeBytes(k, "stage1_calls", abi.encode(prepareStage1GovernanceCalls()));
        return vm.serializeBytes(k, "stage2_calls", abi.encode(prepareStage2GovernanceCalls()));
    }

    /// @dev Test-only calls in the `[test_upgrade_calls]` layout the transaction simulator reads: each value is an
    ///      ABI-encoded `Call[]` sent by the matching `*_caller`.
    function _serializeTestCalls() internal returns (string memory) {
        string memory k = "test_upgrade_calls";
        Call[] memory upgradeChain = new Call[](1);
        upgradeChain[0] = _upgradeChainCall(patchInput.chainIds[0]);
        vm.serializeBytes(k, "test_create_chain_era", abi.encode(_testCreateChainCall()));
        vm.serializeAddress(k, "test_create_chain_era_caller", bridgehub.admin());
        vm.serializeBytes(k, "test_upgrade_chain_era", abi.encode(upgradeChain));
        return
            vm.serializeAddress(
                k,
                "test_upgrade_chain_era_caller",
                IChainTypeManager(patchInput.ctm).getChainAdmin(patchInput.chainIds[0])
            );
    }
}

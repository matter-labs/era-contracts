// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

// solhint-disable no-console, gas-custom-errors

import {Script, console2 as console} from "forge-std/Script.sol";
import {stdToml} from "forge-std/StdToml.sol";
import {Ownable} from "@openzeppelin/contracts-v4/access/Ownable.sol";
import {SafeCast} from "@openzeppelin/contracts-v4/utils/math/SafeCast.sol";

import {Call} from "contracts/governance/Common.sol";
import {IChainAdminOwnable} from "contracts/governance/IChainAdminOwnable.sol";
import {IServerNotifier} from "contracts/governance/IServerNotifier.sol";
import {
    AIRBENDER_PROOF_SYSTEM_MASK,
    BOOJUM_PROOF_SYSTEM_MASK,
    DisabledProofSystems,
    ERA_MULTI_PROOF_TYPE,
    MAINNET_CHAIN_ID,
    ProofSystem,
    SEPOLIA_CHAIN_ID
} from "contracts/common/Config.sol";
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
import {ProposedUpgrade, ProposedUpgradeLib} from "contracts/state-transition/libraries/ProposedUpgradeLib.sol";
import {EraAirbenderV3Verifier} from "contracts/state-transition/verifiers/EraAirbenderV3Verifier.sol";
import {EraMultiProofVerifier} from "contracts/state-transition/verifiers/EraMultiProofVerifier.sol";
import {IDefaultUpgrade} from "contracts/upgrades/IDefaultUpgrade.sol";
import {Bytes} from "contracts/vendor/Bytes.sol";

import {
    EXECUTE_EMERGENCY_UPGRADE_SECURITY_COUNCIL_TYPEHASH,
    EXECUTE_EMERGENCY_UPGRADE_ZK_FOUNDATION_TYPEHASH,
    Utils
} from "../../utils/Utils.sol";
import {EIP712Utils} from "../../utils/EIP712Utils.sol";
import {BytecodeUtils} from "../../utils/bytecode/BytecodeUtils.s.sol";
import {IProtocolUpgradeHandler} from "../../interfaces/IProtocolUpgradeHandler.sol";
import {DeployCTML1OrGateway} from "../../ctm/DeployCTML1OrGateway.sol";
import {DefaultCTMUpgrade} from "../default-upgrade/DefaultCTMUpgrade.s.sol";
import {UpgradeHelperLib} from "../default-upgrade/UpgradeHelperLib.sol";

/// @dev Mainnet's Emergency Upgrade Board (zk-governance `24db0b5e`): the Security Council and the ZK Foundation Safe
///      sign. Stage's Board also has Guardians.
interface ITwoGroupEmergencyUpgradeBoard {
    // solhint-disable-next-line func-name-mixedcase
    function PROTOCOL_UPGRADE_HANDLER() external view returns (address);

    // solhint-disable-next-line func-name-mixedcase
    function SECURITY_COUNCIL() external view returns (address);

    // solhint-disable-next-line func-name-mixedcase
    function ZK_FOUNDATION_SAFE() external view returns (address);

    function eip712Domain()
        external
        view
        returns (
            bytes1 fields,
            string memory name,
            string memory version,
            uint256 chainId,
            address verifyingContract,
            bytes32 salt,
            uint256[] memory extensions
        );
}

/// @dev The Security Council (zk-governance's `Multisig`); its members are Safes.
interface ISecurityCouncilMultisig {
    function members(uint256 _index) external view returns (address);

    // solhint-disable-next-line func-name-mixedcase
    function EIP1271_THRESHOLD() external view returns (uint256);
}

/// @dev A Board signer Safe; `getMessageHash` is its fallback handler's.
interface ISignerSafe {
    // solhint-disable-next-line func-name-mixedcase
    function VERSION() external view returns (string memory);

    function getThreshold() external view returns (uint256);

    function getMessageHash(bytes memory _message) external view returns (bytes32);
}

/// @notice v34.2 Era: a verifier-only patch of an Era CTM. The chains get a multi-proof verifier whose Airbender
/// verifier is `EraAirbenderV3Verifier` (proof type 10, `docs/era-airbender-v3-verifier.md`); the Boojum verifier and
/// everything else stay. A prover records a v3 proof by sending it to `GkrWhirVerifier`, which reports it to the
/// adapter's `markVerified`; records are not tied to a chain.
/// @dev Deploys, through CREATE2 with the input's salt, the Airbender v3 setup data contract, `EraAirbenderV3Verifier`
/// (whose constructor deploys `GkrWhirVerifier`), the multi-proof verifier over the input's FFLONK verifier and the
/// adapter, and `DefaultUpgrade`. Governance and the per-chain calls are v0.34.1's: stage 1 registers the patch with
/// `createNewPatchUpgrade`, which builds the cut on chain and carries the creation params forward; each chain gets its
/// timestamp and `upgradeChainFromVersion` from `protocol_ops chain` bundles.
///
/// The FFLONK verifier is not redeployed: the genesis keeps its key, so the input names a deployed one, checked by code
/// and key. Where the old verifier already has that key it must be the live one. The old version may be any earlier
/// patch of the same minor (testnet3 goes from v0.34.0), as `createNewPatchUpgrade` allows.
///
/// As in v0.34.1, only `DefaultCTMUpgrade`'s storage and deploy helpers are used (its flow is a minor upgrade's), and
/// the test chain's creation params come from a committed output checked against the CTM's hashes, not from event logs,
/// which pruning RPCs drop.
///
/// Optional mainnet inputs:
/// - `previous_upgrade_toml`: chains one minor behind take that upgrade's cut first. Each gets `[chain_upgrades.<id>]`:
///   a guarded timestamp for this patch and the proof-system fallbacks.
/// - `emergency_salt`: the three stages as one two-group Board proposal, `[emergency_proposal]`.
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
    /// @dev The guarded timestamp: in the past, so the node may upgrade at once.
    uint256 internal constant PATCH_UPGRADE_TIMESTAMP = 1;
    /// @dev zk-governance's `SecurityCouncil` has a fixed member count.
    uint256 internal constant SECURITY_COUNCIL_MEMBER_COUNT = 8;
    /// @dev The Board's `EIP712("EmergencyUpgradeBoard", "1")` domain.
    string internal constant BOARD_EIP712_NAME = "EmergencyUpgradeBoard";
    string internal constant BOARD_EIP712_VERSION = "1";
    /// @dev ERC-5267 `fields`: name, version, chain id, verifying contract.
    bytes1 internal constant BOARD_EIP712_FIELDS = 0x0f;
    uint256 internal constant SELECTOR_LENGTH = 4;
    /// @dev `protocol_ops dev execution-runbook`'s network names.
    string internal constant SIMULATOR_MAINNET = "mainnet";
    string internal constant SIMULATOR_SEPOLIA = "sepolia";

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
        /// @dev Zero without `previous_upgrade_toml`.
        uint256 previousProtocolVersion;
        /// @dev Zero: no `[emergency_proposal]`.
        bytes32 emergencySalt;
    }

    /// @notice One `ChainAdmin.multicall` for the ChainAdmin's owner to send.
    struct ChainAdminTx {
        string key;
        /// @dev The simulator list's tag: `timestamp`, `boojum-only` or `airbender-reenable`.
        string tag;
        string description;
        bytes data;
    }

    /// @notice An Emergency Upgrade Board proposal and what its signers sign.
    struct BoardProposal {
        address handler;
        address board;
        address securityCouncil;
        address zkFoundationSafe;
        IProtocolUpgradeHandler.Call[] calls;
        bytes32 id;
        bytes32 domainSeparator;
        bytes32 securityCouncilDigest;
        bytes32 zkFoundationDigest;
    }

    PatchInput internal patchInput;
    /// @dev The CTM's `ChainCreationParams`, ABI-encoded; checked against its stored hashes.
    bytes internal creationParams;
    address internal oldVerifier;
    bytes32 internal newBoojumVk;
    bytes32 internal newAirbenderVk;
    /// @dev `abi.encode(DiamondCutData)` that moves a chain from the previous version to the old one.
    bytes internal previousUpgradeCut;
    address internal previousVerifier;
    /// @dev The input's chains still on the previous version, in input order.
    uint256[] internal previousVersionChains;

    function prepare(string memory _permanentValuesPath, string memory _inputPath, string memory _outputPath) public {
        string memory root = vm.projectRoot();
        _loadInput(string.concat(root, _permanentValuesPath), string.concat(root, _inputPath));
        _checkLiveState();
        _initializePatchConfig();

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

        string memory paramsToml = vm.readFile(
            string.concat(vm.projectRoot(), toml.readString("$.chain_creation_params_toml"))
        );
        creationParams = paramsToml.readBytes("$.contracts_config.new_chain_creation_params");

        if (toml.keyExists("$.previous_upgrade_toml")) {
            string memory previousToml = vm.readFile(
                string.concat(vm.projectRoot(), toml.readString("$.previous_upgrade_toml"))
            );
            patchInput.previousProtocolVersion = previousToml.readUint("$.contracts_config.old_protocol_version");
            previousUpgradeCut = previousToml.readBytes("$.chain_upgrade_diamond_cut");
        }
        if (toml.keyExists("$.emergency_salt")) {
            patchInput.emergencySalt = toml.readBytes32("$.emergency_salt");
            require(patchInput.emergencySalt != bytes32(0), "v34.2: zero emergency salt");
        }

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
        if (patchInput.previousProtocolVersion != 0) {
            _checkPreviousVersion();
        }

        uint256 chainCount = patchInput.chainIds.length;
        require(chainCount > 0, "v34.2: no chains");
        for (uint256 i = 0; i < chainCount; ++i) {
            uint256 chainId = patchInput.chainIds[i];
            address chain = ctm.getZKChain(chainId);
            require(chain != address(0), "v34.2: chain not on the CTM");
            uint256 chainVersion = IGetters(chain).getProtocolVersion();
            address chainVerifier = oldVerifier;
            if (patchInput.previousProtocolVersion != 0 && chainVersion == patchInput.previousProtocolVersion) {
                // Takes the previous cut first; the guarded timestamp needs this getter missing until then.
                previousVersionChains.push(chainId);
                chainVerifier = previousVerifier;
                require(
                    IGetters(chain).facetAddress(IGetters.disabledProofSystems.selector) == address(0),
                    "v34.2: the guard getter already exists on the previous version"
                );
            } else {
                require(chainVersion == oldVersion, "v34.2: chain not on the old version");
            }
            require(IGetters(chain).getVerifier() == chainVerifier, "v34.2: chain verifier is not the CTM's");
            // The patch is registered on this CTM only; a chain settling elsewhere would follow its gateway's.
            require(IGetters(chain).getSettlementLayer() == address(0), "v34.2: chain does not settle on L1");
        }
        require(
            patchInput.previousProtocolVersion == 0 || previousVersionChains.length > 0,
            "v34.2: no chain is on the previous version; drop previous_upgrade_toml"
        );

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

    /// @dev The previous cut is the CTM's for a version one minor behind, and leads to the old version.
    function _checkPreviousVersion() internal {
        IChainTypeManager ctm = IChainTypeManager(patchInput.ctm);
        uint256 previousVersion = patchInput.previousProtocolVersion;
        (uint32 major, uint32 minor, ) = SemVer.unpackSemVer(SafeCast.toUint96(previousVersion));
        (uint32 oldMajor, uint32 oldMinor, ) = SemVer.unpackSemVer(SafeCast.toUint96(patchInput.oldProtocolVersion));
        require(major == oldMajor && minor + 1 == oldMinor, "v34.2: previous version is not one minor behind");
        require(
            ctm.upgradeCutHash(previousVersion) == keccak256(previousUpgradeCut),
            "v34.2: previous_upgrade_toml's cut is not the CTM's"
        );
        Diamond.DiamondCutData memory cut = abi.decode(previousUpgradeCut, (Diamond.DiamondCutData));
        require(
            bytes4(cut.initCalldata) == IDefaultUpgrade.upgrade.selector,
            "v34.2: previous cut's init is not upgrade(ProposedUpgrade)"
        );
        ProposedUpgrade memory proposed = abi.decode(Bytes.slice(cut.initCalldata, SELECTOR_LENGTH), (ProposedUpgrade));
        require(
            proposed.newProtocolVersion == patchInput.oldProtocolVersion,
            "v34.2: previous cut does not lead to the old version"
        );
        require(_addsSelector(cut, IGetters.disabledProofSystems.selector), "v34.2: previous cut adds no guard getter");
        previousVerifier = ctm.protocolVersionVerifier(previousVersion);
        require(previousVerifier != address(0), "v34.2: no verifier for the previous version");
    }

    /// @dev Whether `_cut` adds a facet for `_selector`.
    function _addsSelector(Diamond.DiamondCutData memory _cut, bytes4 _selector) internal pure returns (bool) {
        uint256 facetCount = _cut.facetCuts.length;
        for (uint256 i = 0; i < facetCount; ++i) {
            Diamond.FacetCut memory facetCut = _cut.facetCuts[i];
            if (facetCut.action != Diamond.Action.Add || facetCut.facet == address(0)) {
                continue;
            }
            uint256 selectorCount = facetCut.selectors.length;
            for (uint256 j = 0; j < selectorCount; ++j) {
                if (facetCut.selectors[j] == _selector) {
                    return true;
                }
            }
        }
        return false;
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
        ctmAddresses.stateTransition.verifiers.verifierFflonk = patchInput.boojumVerifier;
    }

    // ======================== Deployments ========================

    /// @dev The four broadcasts, in order. The setup data contract is raw init code with no source, so it is deployed
    ///      without `deploySimpleContract`'s Etherscan verification line. The multi-proof verifier's constructor args
    ///      are `verifierFflonk` and `airbenderVerifier`, both set before it.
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
    ///      call `PUH.reinforceUnfreeze()` between proposals), and `createNewPatchUpgrade` reverts unless paused.
    function prepareStage1GovernanceCalls() public view override returns (Call[] memory calls) {
        calls = new Call[](2);
        calls[0] = preparePauseGatewayMigrationsCall()[0];
        calls[1] = Call({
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
        if (previousVersionChains.length > 0) {
            vm.serializeString("root", "chain_upgrades", _serializeChainUpgrades());
            _writeChainTxLists(_outputPath);
        }
        if (patchInput.emergencySalt != bytes32(0)) {
            vm.serializeString("root", "emergency_proposal", _serializeEmergencyProposal());
        }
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
        vm.serializeAddress(k, "verifier", address(verifier));
        vm.serializeUint(k, "accepted_proof_type", verifier.acceptedProofType());
        // The node stores the no-argument key as the patch's snark wrapper key.
        vm.serializeBytes32(k, "verifier_vk_hash", verifier.verificationKeyHash());
        vm.serializeBytes32(k, "boojum_vk_hash", verifier.verificationKeyHash(BOOJUM_VK_TYPE));
        vm.serializeBytes32(k, "airbender_vk_hash", verifier.verificationKeyHash(AIRBENDER_VK_TYPE));
        vm.serializeBytes(k, "upgrade_cut_data", upgradeCutData);
        return vm.serializeBytes32(k, "upgrade_cut_hash", keccak256(upgradeCutData));
    }

    /// @dev `verifier_fflonk_addr` is the reused one; the other addresses are this run's deployments, under the key
    ///      names `DeployCTM` writes.
    function _serializeStateTransition() internal returns (string memory) {
        string memory k = "state_transition";
        vm.serializeAddress(k, "chain_type_manager_proxy", patchInput.ctm);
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

    // ======================== Chains on the previous version ========================

    /// @dev Per chain on the previous version: `ChainAdmin.multicall`s from its owner. Both hops come from the node or
    ///      `protocol_ops chain upgrade`.
    function _serializeChainUpgrades() internal returns (string memory json) {
        uint256 count = previousVersionChains.length;
        for (uint256 i = 0; i < count; ++i) {
            uint256 chainId = previousVersionChains[i];
            json = vm.serializeString("chain_upgrades", vm.toString(chainId), _serializeChainAdminTxs(chainId));
        }
    }

    function _serializeChainAdminTxs(uint256 _chainId) internal returns (string memory json) {
        address chainAdmin = IChainTypeManager(patchInput.ctm).getChainAdmin(_chainId);
        address owner = Ownable(chainAdmin).owner();
        ChainAdminTx[] memory txs = _chainAdminTxs(_chainId);
        string memory k = string.concat("chain_upgrades.", vm.toString(_chainId));
        uint256 count = txs.length;
        for (uint256 i = 0; i < count; ++i) {
            string memory entry = string.concat(k, ".", txs[i].key);
            vm.serializeAddress(entry, "target", chainAdmin);
            vm.serializeAddress(entry, "sender", owner);
            vm.serializeString(entry, "description", txs[i].description);
            json = vm.serializeString(k, txs[i].key, vm.serializeBytes(entry, "data", txs[i].data));
        }
    }

    /// @dev The guarded timestamp; then, only if v3 proving fails, the Boojum-only fallback and its way back.
    function _chainAdminTxs(uint256 _chainId) internal view returns (ChainAdminTx[] memory txs) {
        address chain = IChainTypeManager(patchInput.ctm).getZKChain(_chainId);
        address serverNotifier = ctmAddresses.stateTransition.proxies.serverNotifier;
        string memory chainName = string.concat("Chain ", vm.toString(_chainId));
        // `setUpgradeTimestamp` keys by the chain's current version: sent before hop 1, it would overwrite hop 1's
        // timestamp. The getter reverts ("F") until the chain is on the old version.
        IChainAdminOwnable.Call[] memory guarded = new IChainAdminOwnable.Call[](2);
        guarded[0] = IChainAdminOwnable.Call({
            target: chain,
            value: 0,
            data: abi.encodeCall(IGetters.disabledProofSystems, ())
        });
        guarded[1] = IChainAdminOwnable.Call({
            target: serverNotifier,
            value: 0,
            data: abi.encodeCall(IServerNotifier.setUpgradeTimestamp, (_chainId, PATCH_UPGRADE_TIMESTAMP))
        });
        txs = new ChainAdminTx[](5);
        txs[0] = ChainAdminTx({
            key: "guarded_v0_34_2_timestamp",
            tag: "timestamp",
            description: string.concat(
                chainName,
                ": ServerNotifier upgrade timestamp for ",
                _versionName(patchInput.newProtocolVersion),
                ". Send right after the chain's upgrade to ",
                _versionName(patchInput.oldProtocolVersion),
                "; it reverts before."
            ),
            data: abi.encodeCall(IChainAdminOwnable.multicall, (guarded, true))
        });
        txs[1] = ChainAdminTx({
            key: "boojum_only_fallback_notify",
            tag: "boojum-only",
            description: string.concat(chainName, ", Boojum-only fallback, 1 of 2: tell the server Airbender is off."),
            data: _chainAdminCall(serverNotifier, _notifyProofSystems(_chainId, true))
        });
        txs[2] = ChainAdminTx({
            key: "boojum_only_fallback_disable",
            tag: "boojum-only",
            description: string.concat(chainName, ", Boojum-only fallback, 2 of 2: stop checking Airbender proofs."),
            data: _chainAdminCall(chain, abi.encodeCall(IAdmin.setProofSystemStatus, (ProofSystem.Airbender, false)))
        });
        txs[3] = ChainAdminTx({
            key: "airbender_reenable_notify",
            tag: "airbender-reenable",
            description: string.concat(chainName, ", Airbender back on, 1 of 2: tell the server both systems are on."),
            data: _chainAdminCall(serverNotifier, _notifyProofSystems(_chainId, false))
        });
        txs[4] = ChainAdminTx({
            key: "airbender_reenable",
            tag: "airbender-reenable",
            description: string.concat(chainName, ", Airbender back on, 2 of 2: check Airbender proofs again."),
            data: _chainAdminCall(chain, abi.encodeCall(IAdmin.setProofSystemStatus, (ProofSystem.Airbender, true)))
        });
    }

    function _notifyProofSystems(uint256 _chainId, bool _airbenderDisabled) internal pure returns (bytes memory) {
        return
            abi.encodeCall(
                IServerNotifier.notifyProofSystemStatus,
                (_chainId, DisabledProofSystems({boojum: false, airbender: _airbenderDisabled}))
            );
    }

    /// @dev `ChainAdmin.multicall([(_target, 0, _data)], true)`.
    function _chainAdminCall(address _target, bytes memory _data) internal pure returns (bytes memory) {
        IChainAdminOwnable.Call[] memory calls = new IChainAdminOwnable.Call[](1);
        calls[0] = IChainAdminOwnable.Call({target: _target, value: 0, data: _data});
        return abi.encodeCall(IChainAdminOwnable.multicall, (calls, true));
    }

    /// @dev `sim-inputs/chain-<id>-txs.json`: `[chain_upgrades.<id>]` as a simulator list, the input of
    ///      `protocol_ops dev execution-runbook` (one runbook per tag).
    function _writeChainTxLists(string memory _outputPath) internal {
        string memory dir = string.concat(_directoryOf(_outputPath), "/sim-inputs");
        vm.createDir(dir, true);
        string memory network = _simulatorNetwork();
        uint256 count = previousVersionChains.length;
        for (uint256 i = 0; i < count; ++i) {
            uint256 chainId = previousVersionChains[i];
            string memory path = string.concat(dir, "/chain-", vm.toString(chainId), "-txs.json");
            vm.writeFile(path, _chainTxList(chainId, network));
        }
    }

    function _chainTxList(uint256 _chainId, string memory _network) internal view returns (string memory json) {
        address chainAdmin = IChainTypeManager(patchInput.ctm).getChainAdmin(_chainId);
        address owner = Ownable(chainAdmin).owner();
        ChainAdminTx[] memory txs = _chainAdminTxs(_chainId);
        json = "[";
        uint256 count = txs.length;
        for (uint256 i = 0; i < count; ++i) {
            json = string.concat(json, i == 0 ? "\n" : ",\n", _simulatorTx(txs[i], _network, owner, chainAdmin));
        }
        json = string.concat(json, "\n]\n");
    }

    /// @dev One simulator entry, laid out as prettier lays it out. The script's own descriptions need no escaping.
    function _simulatorTx(
        ChainAdminTx memory _tx,
        string memory _network,
        address _from,
        address _to
    ) internal pure returns (string memory) {
        return
            string.concat(
                string.concat('  {\n    "description": "', _tx.description, '",\n    "network": "', _network),
                string.concat('",\n    "from": "', vm.toString(_from), '",\n    "to": "', vm.toString(_to)),
                string.concat('",\n    "data": "', vm.toString(_tx.data), '",\n    "tag": "', _tx.tag, '"\n  }')
            );
    }

    function _simulatorNetwork() internal view returns (string memory) {
        if (block.chainid == MAINNET_CHAIN_ID) {
            return SIMULATOR_MAINNET;
        }
        require(block.chainid == SEPOLIA_CHAIN_ID, "v34.2: no simulator network for this L1");
        return SIMULATOR_SEPOLIA;
    }

    /// @dev `_path` up to its last `/`.
    function _directoryOf(string memory _path) internal pure returns (string memory) {
        bytes memory path = bytes(_path);
        uint256 end = path.length;
        while (end > 0 && path[end - 1] != "/") {
            --end;
        }
        require(end > 1, "v34.2: output path has no directory");
        return string(Bytes.slice(path, 0, end - 1));
    }

    /// @dev `v0.34.2` for a packed version.
    function _versionName(uint256 _version) internal pure returns (string memory) {
        (uint32 major, uint32 minor, uint32 patch) = SemVer.unpackSemVer(SafeCast.toUint96(_version));
        return string.concat("v", vm.toString(major), ".", vm.toString(minor), ".", vm.toString(patch));
    }

    // ======================== Emergency Upgrade Board proposal ========================

    /// @dev Stages 0-2 as one proposal for the PUH's Board, as `EmergencyStageUpgradeCalldata` builds it for stage's.
    function _boardProposal() internal view returns (BoardProposal memory proposal) {
        proposal.handler = bridgehub.owner();
        require(
            proposal.handler == Ownable(patchInput.ctm).owner(),
            "v34.2: the bridgehub and the CTM have other owners"
        );
        proposal.board = IProtocolUpgradeHandler(proposal.handler).emergencyUpgradeBoard();
        ITwoGroupEmergencyUpgradeBoard board = ITwoGroupEmergencyUpgradeBoard(proposal.board);
        require(board.PROTOCOL_UPGRADE_HANDLER() == proposal.handler, "v34.2: the Board serves another handler");
        proposal.securityCouncil = board.SECURITY_COUNCIL();
        require(
            proposal.securityCouncil == IProtocolUpgradeHandler(proposal.handler).securityCouncil(),
            "v34.2: the Board and the handler name other Security Councils"
        );
        proposal.zkFoundationSafe = board.ZK_FOUNDATION_SAFE();
        _checkBoardDomain(board);

        proposal.calls = _emergencyCalls();
        proposal.id = keccak256(
            abi.encode(
                IProtocolUpgradeHandler.UpgradeProposal({
                    calls: proposal.calls,
                    executor: proposal.board,
                    salt: patchInput.emergencySalt
                })
            )
        );
        proposal.domainSeparator = EIP712Utils.buildDomainHash(proposal.board, BOARD_EIP712_NAME, BOARD_EIP712_VERSION);
        proposal.securityCouncilDigest = EIP712Utils.buildDigest(
            proposal.domainSeparator,
            keccak256(abi.encode(EXECUTE_EMERGENCY_UPGRADE_SECURITY_COUNCIL_TYPEHASH, proposal.id))
        );
        proposal.zkFoundationDigest = EIP712Utils.buildDigest(
            proposal.domainSeparator,
            keccak256(abi.encode(EXECUTE_EMERGENCY_UPGRADE_ZK_FOUNDATION_TYPEHASH, proposal.id))
        );
    }

    /// @dev The domain `EIP712Utils.buildDomainHash` assumes: the Board's name and version, this chain, the Board.
    function _checkBoardDomain(ITwoGroupEmergencyUpgradeBoard _board) internal view {
        (
            bytes1 fields,
            string memory name,
            string memory version,
            uint256 chainId,
            address verifyingContract,
            ,

        ) = _board.eip712Domain();
        require(
            fields == BOARD_EIP712_FIELDS &&
                keccak256(bytes(name)) == keccak256(bytes(BOARD_EIP712_NAME)) &&
                keccak256(bytes(version)) == keccak256(bytes(BOARD_EIP712_VERSION)) &&
                chainId == block.chainid &&
                verifyingContract == address(_board),
            "v34.2: the Board's EIP-712 domain is not the expected one"
        );
    }

    /// @dev Stages 0, 1 and 2, in order.
    function _emergencyCalls() internal view returns (IProtocolUpgradeHandler.Call[] memory calls) {
        Call[][3] memory stages = [
            prepareStage0GovernanceCalls(),
            prepareStage1GovernanceCalls(),
            prepareStage2GovernanceCalls()
        ];
        calls = new IProtocolUpgradeHandler.Call[](stages[0].length + stages[1].length + stages[2].length);
        uint256 next = 0;
        for (uint256 stage = 0; stage < stages.length; ++stage) {
            uint256 count = stages[stage].length;
            for (uint256 i = 0; i < count; ++i) {
                Call memory stageCall = stages[stage][i];
                calls[next] = IProtocolUpgradeHandler.Call({
                    target: stageCall.target,
                    value: stageCall.value,
                    data: stageCall.data
                });
                ++next;
            }
        }
    }

    /// @dev With `signing_safes.<address>` for each Council member Safe and the ZK Foundation Safe.
    function _serializeEmergencyProposal() internal returns (string memory) {
        BoardProposal memory proposal = _boardProposal();
        string memory k = "emergency_proposal";
        vm.serializeAddress(k, "protocol_upgrade_handler", proposal.handler);
        vm.serializeAddress(k, "executor", proposal.board);
        vm.serializeBytes(k, "calls", abi.encode(proposal.calls));
        vm.serializeBytes32(k, "salt", patchInput.emergencySalt);
        vm.serializeBytes32(k, "proposal_id", proposal.id);
        vm.serializeBytes32(k, "domain_separator", proposal.domainSeparator);
        vm.serializeAddress(k, "security_council", proposal.securityCouncil);
        vm.serializeUint(
            k,
            "security_council_threshold",
            ISecurityCouncilMultisig(proposal.securityCouncil).EIP1271_THRESHOLD()
        );
        vm.serializeBytes32(k, "security_council_digest", proposal.securityCouncilDigest);
        vm.serializeString(
            k,
            "security_council_signatures",
            "abi.encode(address[] signers, bytes[] signatures): at least security_council_threshold member Safes in "
            "ascending order, each with its owners' signatures over its safe_message_hash, packed by ascending owner"
        );
        vm.serializeAddress(k, "zk_foundation_safe", proposal.zkFoundationSafe);
        vm.serializeBytes32(k, "zk_foundation_digest", proposal.zkFoundationDigest);
        vm.serializeString(
            k,
            "zk_foundation_signatures",
            "the Safe's owner signatures over its safe_message_hash, at least its threshold, packed by ascending owner"
        );
        return vm.serializeString(k, "signing_safes", _serializeSigningSafes(proposal));
    }

    function _serializeSigningSafes(BoardProposal memory _proposal) internal returns (string memory json) {
        string memory k = "emergency_proposal.signing_safes";
        ISecurityCouncilMultisig council = ISecurityCouncilMultisig(_proposal.securityCouncil);
        for (uint256 i = 0; i < SECURITY_COUNCIL_MEMBER_COUNT; ++i) {
            address member = council.members(i);
            json = vm.serializeString(
                k,
                vm.toString(member),
                _serializeSigningSafe(member, "security_council", _proposal.securityCouncilDigest)
            );
        }
        address foundation = _proposal.zkFoundationSafe;
        json = vm.serializeString(
            k,
            vm.toString(foundation),
            _serializeSigningSafe(foundation, "zk_foundation", _proposal.zkFoundationDigest)
        );
    }

    /// @dev `safe_message_hash` is what the Safe's owners sign.
    function _serializeSigningSafe(
        address _safe,
        string memory _group,
        bytes32 _digest
    ) internal returns (string memory) {
        string memory k = string.concat("emergency_proposal.signing_safes.", vm.toString(_safe));
        ISignerSafe safe = ISignerSafe(_safe);
        vm.serializeString(k, "group", _group);
        vm.serializeString(k, "version", safe.VERSION());
        vm.serializeUint(k, "threshold", safe.getThreshold());
        return vm.serializeBytes32(k, "safe_message_hash", safe.getMessageHash(abi.encode(_digest)));
    }
}

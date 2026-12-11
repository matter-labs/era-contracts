use anyhow::{Context, Result};

use crate::upgrade_verification::{
    artifacts::{
        required_address_in_value as required_address, CtmArtifact, CtmFlavor,
        EcosystemUpgradeArtifact,
    },
    constants::L2_INTEROP_CENTER_ADDR,
    verifiers::{VerificationResult, Verifiers},
    versions::v33::{
        utils::network_verifier::{Bridgehub as BridgehubContract, L1AssetRouter},
        MAX_NUMBER_OF_ZK_CHAINS,
    },
};

use alloy::{
    primitives::{b256, keccak256, Address, FixedBytes, U256},
    sol_types::{SolCall, SolConstructor, SolValue},
};
use serde::Deserialize;

const GOVERNANCE_TIMER_MAX_ADDITIONAL_DELAY_SECONDS: u64 = 14 * 24 * 60 * 60;
const EXPECTED_GUARDIANS_MEMBER_COUNT: usize = 8;
/// `SecurityCouncil.sol` requires exactly this many members. The live council
/// carries more (12 on stage), so the redeploy copies the first 8 — see
/// `DeployPUHAndGuardians.s.sol::_readFirstMembers`.
const EXPECTED_SECURITY_COUNCIL_MEMBER_COUNT: usize = 8;
const ZK_GOVERNANCE_PUH_FILE: &str = "l1-contracts/ProtocolUpgradeHandler";
/// Zeroed-delay handler deployed on every non-mainnet ecosystem (stage/testnet).
const ZK_GOVERNANCE_TESTNET_PUH_FILE: &str = "l1-contracts/TestnetProtocolUpgradeHandler";
const ZK_GOVERNANCE_GUARDIANS_FILE: &str = "l1-contracts/Guardians";
const ZK_GOVERNANCE_SECURITY_COUNCIL_FILE: &str = "l1-contracts/SecurityCouncil";
const ZK_GOVERNANCE_EMERGENCY_BOARD_FILE: &str = "l1-contracts/EmergencyUpgradeBoard";

/// Expected constructor signatures for every contract deployed by
/// `CoreUpgrade_v33` (i.e. `verify_core_provenance`).
///
/// These declarations exist only to drive `abi_encode` for the expected
/// constructor-args byte slice; they are NOT used as RPC clients. The
/// signatures must match the corresponding Solidity contract under
/// `l1-contracts/contracts/core` / `l1-contracts/contracts/bridge`.
mod core_signatures {
    alloy::sol! {
        contract V33L1Bridgehub {
            constructor(address _owner, uint256 _maxNumberOfZKChains);
        }
        contract V33L1NativeTokenVault {
            constructor(address _wethToken, address _assetRouter, address _l1Nullifier);
        }
        contract V33L1AssetRouter {
            constructor(address _l1WethToken, address _bridgehub, address _l1Nullifier);
        }
        contract V33L1Nullifier {
            constructor(address _bridgehub, address _messageRoot);
        }
        contract V33L1MessageRoot {
            constructor(address _bridgehub, uint256 _eraGatewayChainId, address _chainAssetHandler);
        }
        contract V33L1ChainAssetHandler {
            constructor(address _owner, address _bridgehub);
        }
        contract V33CTMDeploymentTracker {
            constructor(address _bridgehub, address _l1AssetRouter);
        }
        contract V33ChainRegistrationSender {
            constructor(address _bridgehub);
            function initialize(address _owner);
        }
        contract V33L1InteropHandler {
            constructor(address _messageRoot, address _l1AssetRouter);
            function initialize(address _owner);
        }
    }
}

/// Expected constructor signatures for every contract deployed by
/// `CTMUpgrade_v33` (i.e. `verify_ctm_provenance` and
/// `verify_ctm_base_provenance`).
mod ctm_signatures {
    alloy::sol! {
        contract V33AdminFacet {
            constructor(uint256 _l1ChainId, address _rollupDAManager);
        }
        contract V33DiamondInit {
            constructor();
        }
        contract V33ExecutorFacet {
            constructor();
        }
        contract V33CommitterFacet {
            constructor(uint256 _l1ChainId);
        }
        contract V33MailboxFacet {
            constructor(uint256 _l1ChainId, address _chainAssetHandler, address _eip7702Checker, bool _isTestnet);
        }
        contract V33MigratorFacet {
            constructor(uint256 _l1ChainId, bool _isTestnet);
        }
        contract V33ChainTypeManager {
            constructor(
                address _bridgehub,
                address _interopCenter,
                address _l1BytecodesSupplier,
                address _permissionlessValidator
            );
        }
        contract V33ZKsyncOSVerifier {
            constructor(address _plonkVerifier);
        }
        contract V34ZiskVerifier {
            constructor(address _snarkVerifier);
        }
        contract V34ZiskTestnetVerifier {
            constructor(address _innerVerifier);
        }
        contract V34MultiProofVerifier {
            constructor(
                address _airbenderVerifier,
                address _ziskRangeVerifier,
                address _airbenderV3Verifier,
                address _owner,
                bool _airbenderV2Optional
            );
        }
        contract V34MultiProofTestnetVerifier {
            constructor(address _innerVerifier);
        }
        contract V33GovernanceUpgradeTimer {
            constructor(
                uint256 _initialDelay,
                uint256 _maxAdditionalDelay,
                address _timerGovernance,
                address _initialOwner
            );
        }
        contract V33UpgradeStageValidator {
            constructor(address chainTypeManager, uint256 newProtocolVersion);
        }
        contract V33ValidatorTimelock {
            constructor(address _bridgehubAddr);
        }
        contract V33PermissionlessValidator {
            function initialize();
        }
        contract V33BytecodesSupplier {
            function initialize();
        }
    }
}

/// Expected constructor signatures for zk-governance contracts deployed by
/// `DeployPUHAndGuardians.s.sol`, plus read-only views used to reconstruct
/// the exact constructor inputs from the live pre-upgrade PUH state.
mod governance_signatures {
    alloy::sol! {
        contract V33ProtocolUpgradeHandler {
            constructor(
                address _l2ProtocolGovernor,
                address _eraChainTypeManager,
                address _zksyncOSChainTypeManager,
                address _bridgeHub,
                address _l1Nullifier,
                address _l1AssetRouter,
                address _l1NativeTokenVault,
                address _chainAssetHandler,
                uint256 _eraChainId
            );
        }

        contract V33Guardians {
            constructor(
                address _protocolUpgradeHandler,
                address _bridgeHub,
                uint256 _eraChainId,
                address[] _members
            );
        }

        contract V33SecurityCouncil {
            constructor(address _protocolUpgradeHandler, address[] _members);
        }

        contract V33EmergencyUpgradeBoard {
            constructor(
                address _protocolUpgradeHandler,
                address _securityCouncil,
                address _guardians,
                address _zkFoundation
            );
        }

        #[sol(rpc)]
        contract ProtocolUpgradeHandlerView {
            function L2_PROTOCOL_GOVERNOR() external view returns (address);
            function CHAIN_TYPE_MANAGER() external view returns (address);
            function BRIDGE_HUB() external view returns (address);
            function L1_NULLIFIER() external view returns (address);
            function L1_ASSET_ROUTER() external view returns (address);
            function L1_NATIVE_TOKEN_VAULT() external view returns (address);
            function guardians() external view returns (address);
            function securityCouncil() external view returns (address);
            function emergencyUpgradeBoard() external view returns (address);
        }

        #[sol(rpc)]
        contract GuardiansMembersView {
            function members(uint256 _index) external view returns (address);
        }

        #[sol(rpc)]
        contract EmergencyUpgradeBoardView {
            function ZK_FOUNDATION_SAFE() external view returns (address);
        }
    }
}

#[derive(Debug, Deserialize)]
pub struct DeployedAddresses {
    pub(crate) native_token_vault_implementation_addr: Address,
    pub(crate) validator_timelock_addr: Address,
    pub(crate) l1_bytecodes_supplier_addr: Address,
    pub(crate) l1_transitionary_owner: Address,
    pub(crate) l1_rollup_da_manager: Address,
    pub(crate) rollup_l1_da_validator_addr: Address,
    pub(crate) l1_governance_upgrade_timer: Address,
    pub(crate) bridges: Bridges,
    pub(crate) bridgehub: Bridgehub,
    pub(crate) state_transition: StateTransition,
    pub(crate) upgrade_stage_validator: Address,
}

#[derive(Debug, Deserialize)]
pub struct Bridges {
    pub l1_asset_router_implementation_addr: Address,
    pub l1_nullifier_implementation_addr: Address,
}

#[derive(Debug, Deserialize)]
pub struct Bridgehub {
    bridgehub_implementation_addr: Address,
    message_root_proxy_addr: Address,
    message_root_implementation_addr: Address,
    // Note, that while the original file may contain impl addresses,
    // we do not include or verify those here since the correctness of the
    // actual implementation behind the proxies above is already checked.
}

#[derive(Debug, Deserialize)]
pub struct StateTransition {
    pub admin_facet_addr: Address,
    pub default_upgrade_addr: Address,
    pub diamond_init_addr: Address,
    pub executor_facet_addr: Address,
    pub genesis_upgrade_addr: Address,
    pub getters_facet_addr: Address,
    pub mailbox_facet_addr: Address,
    pub migrator_facet_addr: Address,
    pub committer_facet_addr: Address,
    pub state_transition_implementation_addr: Address,
    pub verifier_addr: Address,
    pub verifier_fflonk_addr: Address,
    pub verifier_plonk_addr: Address,
}

/// Deployment provenance.
///
/// For every named v33 implementation that the prepare scripts deploy via
/// CREATE2 (or `Create2AndTransfer`), assert that the executed-bundle log
/// contains a deployment whose init bytecode + abi-encoded constructor
/// args match what we'd expect for that contract. This is the
/// immutables-aware check: it verifies the contract was *produced* from
/// the right inputs, regardless of how immutables get baked into the
/// runtime bytecode.
///
/// The per-CTM TUPPs (`BytecodesSupplier` and `PermissionlessValidator`)
/// are verified with `expect_create2_params_proxy_with_bytecode`, using the
/// live implementation slot and the executed-bundle CREATE2 provenance.
///
/// Larger structural follow-up: unify `EcosystemUpgradeArtifact` and the
/// legacy `UpgradeOutput` into a single v33 TOML reader. The current
/// commit keeps both side-by-side; Phase 6 reuses only the create2
/// machinery from `NetworkVerifier` (which does not depend on
/// `UpgradeOutput`) so the unification can land independently.
pub(crate) async fn verify_v33_provenance(
    artifact: &EcosystemUpgradeArtifact,
    verifiers: &Verifiers,
    result: &mut VerificationResult,
) -> Result<()> {
    result.print_info("== Deployment provenance ==");

    let provider = verifiers.network_verifier.get_l1_provider();
    let l1_chain_id = verifiers
        .network_verifier
        .try_get_l1_chain_id()
        .await
        .unwrap_or_else(|err| panic!("Failed to fetch L1 chain id for provenance: {err}"));

    // Constructor args that are not directly present in the artifact are
    // read from live contracts. The artifact is still the source for the
    // deployed implementation/proxy addresses being checked.
    let bridgehub_addr = verifiers.bridgehub_address;
    let bridgehub = BridgehubContract::new(bridgehub_addr, provider.clone());
    let asset_router_proxy = bridgehub.assetRouter().call().await.unwrap_or_else(|err| {
        panic!("Failed to call Bridgehub.assetRouter() for provenance: {err}")
    });
    let l1_asset_router = L1AssetRouter::new(asset_router_proxy, provider.clone());
    let weth = l1_asset_router
        .L1_WETH_TOKEN()
        .call()
        .await
        .unwrap_or_else(|err| panic!("Failed to call L1AssetRouter.L1_WETH_TOKEN(): {err}"));
    let nullifier = l1_asset_router
        .L1_NULLIFIER()
        .call()
        .await
        .unwrap_or_else(|err| panic!("Failed to call L1AssetRouter.L1_NULLIFIER(): {err}"));
    let ntv_proxy = l1_asset_router
        .nativeTokenVault()
        .call()
        .await
        .unwrap_or_else(|err| panic!("Failed to call L1AssetRouter.nativeTokenVault(): {err}"));

    let governance = bridgehub
        .owner()
        .call()
        .await
        .context("calling Bridgehub.owner() for v33 provenance")?;

    let core_context = CoreProvenanceContext {
        bridgehub_addr,
        asset_router_proxy,
        weth,
        nullifier,
        ntv_proxy,
        governance,
    };
    verify_core_provenance(artifact, verifiers, result, core_context).await?;

    for ctm in &artifact.ctms {
        verify_ctm_provenance(artifact, ctm, verifiers, l1_chain_id, result, core_context).await?;
    }

    let governance_admin = verifiers.network_verifier.get_proxy_admin(governance).await;
    if governance_admin != Address::ZERO && artifact.zk_governance.is_some() {
        verify_zk_governance_provenance(artifact, verifiers, result).await?;
    }

    Ok(())
}

async fn verify_zk_governance_provenance(
    artifact: &EcosystemUpgradeArtifact,
    verifiers: &Verifiers,
    result: &mut VerificationResult,
) -> Result<()> {
    use governance_signatures::*;
    result.print_info("-- zk-governance deployment provenance --");

    let zk_governance = artifact.zk_governance.as_ref().context(
        "zk-governance v33 artifact is missing required top-level [zk_governance] table",
    )?;

    let provider = verifiers.network_verifier.get_l1_provider();
    let current_puh_addr = verifiers.bridgehub_owner;
    let current_puh = ProtocolUpgradeHandlerView::new(current_puh_addr, provider.clone());

    let zksync_os_ctm = artifact
        .ctms
        .iter()
        .find(|ctm| ctm.flavor == CtmFlavor::ZksyncOs)
        .context("zk-governance provenance requires a [ctms.zksync_os] section")?;
    let zksync_os_ctm_proxy = required_address(
        &zksync_os_ctm.value,
        "ctms.zksync_os",
        &["state_transition", "chain_type_manager_proxy"],
    )?;
    let chain_asset_handler = required_address(
        &artifact.core,
        "core",
        &[
            "upgrade_addresses",
            "bridgehub",
            "chain_asset_handler_proxy_addr",
        ],
    )?;

    let l2_protocol_governor = current_puh
        .L2_PROTOCOL_GOVERNOR()
        .call()
        .await
        .context("calling current PUH.L2_PROTOCOL_GOVERNOR() for zk-governance provenance")?;
    let era_ctm = current_puh
        .CHAIN_TYPE_MANAGER()
        .call()
        .await
        .context("calling current PUH.CHAIN_TYPE_MANAGER() for zk-governance provenance")?;
    let bridgehub = current_puh
        .BRIDGE_HUB()
        .call()
        .await
        .context("calling current PUH.BRIDGE_HUB() for zk-governance provenance")?;
    let l1_nullifier = current_puh
        .L1_NULLIFIER()
        .call()
        .await
        .context("calling current PUH.L1_NULLIFIER() for zk-governance provenance")?;
    let l1_asset_router = current_puh
        .L1_ASSET_ROUTER()
        .call()
        .await
        .context("calling current PUH.L1_ASSET_ROUTER() for zk-governance provenance")?;
    let l1_native_token_vault = current_puh
        .L1_NATIVE_TOKEN_VAULT()
        .call()
        .await
        .context("calling current PUH.L1_NATIVE_TOKEN_VAULT() for zk-governance provenance")?;

    let old_guardians = current_puh
        .guardians()
        .call()
        .await
        .context("calling current PUH.guardians() for zk-governance provenance")?;
    let guardians_members = read_guardians_members(verifiers, old_guardians).await?;

    let old_security_council = current_puh
        .securityCouncil()
        .call()
        .await
        .context("calling current PUH.securityCouncil() for zk-governance provenance")?;
    let security_council_members =
        read_multisig_members(verifiers, old_security_council, "SecurityCouncil").await?;
    // DeployPUHAndGuardians redeploys the SecurityCouncil with the first
    // EXPECTED_SECURITY_COUNCIL_MEMBER_COUNT members of the current council
    // (SecurityCouncil.sol enforces exactly that many). Mirror that truncation
    // so the expected ctor args match the on-chain deployment.
    anyhow::ensure!(
        security_council_members.len() >= EXPECTED_SECURITY_COUNCIL_MEMBER_COUNT,
        "current SecurityCouncil at {old_security_council} has {} members, fewer than the {EXPECTED_SECURITY_COUNCIL_MEMBER_COUNT} the redeploy requires",
        security_council_members.len()
    );
    let security_council_members =
        security_council_members[..EXPECTED_SECURITY_COUNCIL_MEMBER_COUNT].to_vec();

    let old_emergency_board = current_puh
        .emergencyUpgradeBoard()
        .call()
        .await
        .context("calling current PUH.emergencyUpgradeBoard() for zk-governance provenance")?;
    let zk_foundation_safe = EmergencyUpgradeBoardView::new(old_emergency_board, provider.clone())
        .ZK_FOUNDATION_SAFE()
        .call()
        .await
        .context("calling current EmergencyUpgradeBoard.ZK_FOUNDATION_SAFE() for provenance")?;

    // On every non-mainnet ecosystem the redeploy uses the zeroed-delay
    // `TestnetProtocolUpgradeHandler`; mainnet uses the real handler. This
    // mirrors `DeployPUHAndGuardians.s.sol`'s `USE_TESTNET_PUH` selection.
    let puh_file = if verifiers.env.is_mainnet() {
        ZK_GOVERNANCE_PUH_FILE
    } else {
        ZK_GOVERNANCE_TESTNET_PUH_FILE
    };

    let puh_ctor_args = V33ProtocolUpgradeHandler::constructorCall::new((
        l2_protocol_governor,
        era_ctm,
        zksync_os_ctm_proxy,
        bridgehub,
        l1_nullifier,
        l1_asset_router,
        l1_native_token_vault,
        chain_asset_handler,
        U256::from(verifiers.era_chain_id),
    ))
    .abi_encode();
    result.expect_create2_params(
        verifiers,
        &zk_governance.new_puh_impl,
        puh_ctor_args,
        puh_file,
    );

    let guardians_ctor_args = V33Guardians::constructorCall::new((
        current_puh_addr,
        bridgehub,
        U256::from(verifiers.era_chain_id),
        guardians_members,
    ))
    .abi_encode();
    result.expect_create2_params(
        verifiers,
        &zk_governance.new_guardians,
        guardians_ctor_args,
        ZK_GOVERNANCE_GUARDIANS_FILE,
    );

    let security_council_ctor_args =
        V33SecurityCouncil::constructorCall::new((current_puh_addr, security_council_members))
            .abi_encode();
    result.expect_create2_params(
        verifiers,
        &zk_governance.new_security_council,
        security_council_ctor_args,
        ZK_GOVERNANCE_SECURITY_COUNCIL_FILE,
    );

    // The new board embeds the *new* SecurityCouncil + Guardians (so it never
    // dangles against the stale set) and preserves the existing ZK Foundation safe.
    let emergency_board_ctor_args = V33EmergencyUpgradeBoard::constructorCall::new((
        current_puh_addr,
        zk_governance.new_security_council,
        zk_governance.new_guardians,
        zk_foundation_safe,
    ))
    .abi_encode();
    result.expect_create2_params(
        verifiers,
        &zk_governance.new_emergency_upgrade_board,
        emergency_board_ctor_args,
        ZK_GOVERNANCE_EMERGENCY_BOARD_FILE,
    );

    Ok(())
}

/// Reads a `Multisig`'s member list (length at storage slot 0, then
/// `members(i)`). Generic over Guardians / SecurityCouncil; unlike
/// [`read_guardians_members`] it does not assert a fixed member count.
async fn read_multisig_members(
    verifiers: &Verifiers,
    multisig_addr: Address,
    label: &str,
) -> Result<Vec<Address>> {
    use governance_signatures::GuardiansMembersView;

    let raw_len = verifiers
        .network_verifier
        .storage_at(&multisig_addr, &FixedBytes::<32>::ZERO)
        .await;
    let members_len = U256::from_be_slice(raw_len.as_slice());
    anyhow::ensure!(
        members_len != U256::ZERO,
        "current {label} at {multisig_addr} has no members"
    );
    let members_len = usize::try_from(members_len)
        .with_context(|| format!("{label} member count {members_len} overflows usize"))?;

    let multisig =
        GuardiansMembersView::new(multisig_addr, verifiers.network_verifier.get_l1_provider());
    let mut members = Vec::with_capacity(members_len);
    for index in 0..members_len {
        let member = multisig
            .members(U256::from(index))
            .call()
            .await
            .with_context(|| format!("calling current {label}.members({index}) for provenance"))?;
        anyhow::ensure!(
            member != Address::ZERO,
            "current {label}.members({index}) returned address(0)"
        );
        members.push(member);
    }
    Ok(members)
}

async fn read_guardians_members(
    verifiers: &Verifiers,
    guardians_addr: Address,
) -> Result<Vec<Address>> {
    use governance_signatures::GuardiansMembersView;

    let raw_len = verifiers
        .network_verifier
        .storage_at(&guardians_addr, &FixedBytes::<32>::ZERO)
        .await;
    let members_len = U256::from_be_slice(raw_len.as_slice());
    anyhow::ensure!(
        members_len == U256::from(EXPECTED_GUARDIANS_MEMBER_COUNT),
        "current Guardians at {guardians_addr} must have exactly {EXPECTED_GUARDIANS_MEMBER_COUNT} members, got {members_len}"
    );

    let guardians =
        GuardiansMembersView::new(guardians_addr, verifiers.network_verifier.get_l1_provider());
    let mut members = Vec::with_capacity(EXPECTED_GUARDIANS_MEMBER_COUNT);
    for index in 0..EXPECTED_GUARDIANS_MEMBER_COUNT {
        let member = guardians
            .members(U256::from(index))
            .call()
            .await
            .with_context(|| {
                format!("calling current Guardians.members({index}) for zk-governance provenance")
            })?;
        anyhow::ensure!(
            member != Address::ZERO,
            "current Guardians.members({index}) returned address(0)"
        );
        members.push(member);
    }
    Ok(members)
}

#[derive(Clone, Copy)]
struct CoreProvenanceContext {
    bridgehub_addr: Address,
    asset_router_proxy: Address,
    weth: Address,
    nullifier: Address,
    ntv_proxy: Address,
    governance: Address,
}

async fn verify_core_provenance(
    artifact: &EcosystemUpgradeArtifact,
    verifiers: &Verifiers,
    result: &mut VerificationResult,
    context: CoreProvenanceContext,
) -> Result<()> {
    use core_signatures::*;
    result.print_info("-- Core deployment provenance --");

    let core = &artifact.core;
    let in_bh =
        |last: &str| required_address(core, "core", &["upgrade_addresses", "bridgehub", last]);
    let in_bridges =
        |last: &str| required_address(core, "core", &["upgrade_addresses", "bridges", last]);

    let chain_asset_handler_impl = in_bh("chain_asset_handler_implementation_addr")?;
    let chain_asset_handler_proxy = in_bh("chain_asset_handler_proxy_addr")?;
    let message_root_impl = in_bh("message_root_implementation_addr")?;
    let message_root_proxy = in_bh("message_root_proxy_addr")?;
    let ntv_impl = required_address(
        core,
        "core",
        &[
            "upgrade_addresses",
            "native_token_vault_implementation_addr",
        ],
    )?;
    let ctmdt_impl = in_bh("ctm_deployment_tracker_implementation_addr")?;
    let asset_router_impl = in_bridges("l1_asset_router_implementation_addr")?;
    let nullifier_impl = in_bridges("l1_nullifier_implementation_addr")?;
    let bridgehub_impl = in_bh("bridgehub_implementation_addr")?;
    let crs_impl = in_bh("chain_registration_sender_implementation_addr")?;
    let crs_proxy = in_bh("chain_registration_sender_proxy_addr")?;
    let interop_handler_impl = in_bridges("l1_interop_handler_implementation_addr")?;
    let interop_handler_proxy = in_bridges("l1_interop_handler_proxy_addr")?;
    let core_proxy_admin = required_address(
        core,
        "core",
        &["upgrade_addresses", "shared", "transparent_proxy_admin"],
    )?;

    // Every env deploys the canonical `L1MessageRoot`: the stage-sepolia variant (which skipped
    // chain 270's settlement check during the v33 rollout) was removed together with the v33
    // stage-1 initializer.
    let message_root_file = "l1-contracts/L1MessageRoot";

    // ChainRegistrationSender impl args are reused for the TUPP impl check below.
    let crs_ctor_args =
        V33ChainRegistrationSender::constructorCall::new((context.bridgehub_addr,)).abi_encode();

    // Single dispatch table: (address, encoded ctor args, expected file).
    let checks: Vec<(Address, Vec<u8>, &str)> = vec![
        // L1ChainAssetHandler impl(_owner=governance, _bridgehub).
        (
            chain_asset_handler_impl,
            V33L1ChainAssetHandler::constructorCall::new((
                context.governance,
                context.bridgehub_addr,
            ))
            .abi_encode(),
            "l1-contracts/L1ChainAssetHandler",
        ),
        // L1MessageRoot(_bridgehub, _eraGatewayChainId, _chainAssetHandler). The v33 flow
        // deploys no Gateway; `DefaultCoreUpgrade` passes 0 for `_eraGatewayChainId`.
        (
            message_root_impl,
            V33L1MessageRoot::constructorCall::new((
                context.bridgehub_addr,
                U256::ZERO,
                chain_asset_handler_proxy,
            ))
            .abi_encode(),
            message_root_file,
        ),
        // L1InteropHandler impl(messageRoot, assetRouter). Deployed on both
        // branches of `deployVersionSpecificEcosystemContractsL1`; only the
        // proxy is conditional (checked below).
        (
            interop_handler_impl,
            V33L1InteropHandler::constructorCall::new((
                message_root_proxy,
                context.asset_router_proxy,
            ))
            .abi_encode(),
            "l1-contracts/L1InteropHandler",
        ),
        // L1NativeTokenVault impl(weth, assetRouter, nullifier).
        (
            ntv_impl,
            V33L1NativeTokenVault::constructorCall::new((
                context.weth,
                context.asset_router_proxy,
                context.nullifier,
            ))
            .abi_encode(),
            "l1-contracts/L1NativeTokenVault",
        ),
        // CTMDeploymentTracker impl(bridgehub, l1AssetRouter).
        (
            ctmdt_impl,
            V33CTMDeploymentTracker::constructorCall::new((
                context.bridgehub_addr,
                context.asset_router_proxy,
            ))
            .abi_encode(),
            "l1-contracts/CTMDeploymentTracker",
        ),
        // L1AssetRouter impl(weth, bridgehub, nullifier).
        (
            asset_router_impl,
            V33L1AssetRouter::constructorCall::new((
                context.weth,
                context.bridgehub_addr,
                context.nullifier,
            ))
            .abi_encode(),
            "l1-contracts/L1AssetRouter",
        ),
        // L1Nullifier impl(bridgehub, messageRoot).
        (
            nullifier_impl,
            V33L1Nullifier::constructorCall::new((context.bridgehub_addr, message_root_proxy))
                .abi_encode(),
            "l1-contracts/L1Nullifier",
        ),
        // L1Bridgehub impl(_owner=governance, _maxNumberOfZKChains).
        (
            bridgehub_impl,
            V33L1Bridgehub::constructorCall::new((
                context.governance,
                U256::from(MAX_NUMBER_OF_ZK_CHAINS),
            ))
            .abi_encode(),
            "l1-contracts/L1Bridgehub",
        ),
        // ChainRegistrationSender impl(bridgehub).
        // Args reused below for the TUPP impl check.
        (
            crs_impl,
            crs_ctor_args.clone(),
            "l1-contracts/ChainRegistrationSender",
        ),
    ];
    for (addr, args, file) in &checks {
        result.expect_create2_params(verifiers, addr, args.as_slice(), file);
    }

    // Like the two CTM-side kept proxies, the ChainRegistrationSender proxy
    // pre-dates this release; only its implementation (checked above, in
    // `checks`) is redeployed here.
    result
        .expect_preexisting_proxy(
            verifiers,
            &crs_proxy,
            core_proxy_admin,
            "ChainRegistrationSender",
        )
        .await;

    // The interop handler proxy is deployed only for an ecosystem that does
    // not already have one. When it is deployed here it is initialized
    // straight to governance — no deployer-then-transfer step — so the TUPP
    // init payload must name the owner, not the deployer.
    if verifiers
        .network_verifier
        .create2_known_bytecodes
        .contains_key(&interop_handler_proxy)
    {
        result
            .expect_create2_params_proxy_with_bytecode(
                verifiers,
                &interop_handler_proxy,
                V33L1InteropHandler::initializeCall::new((context.governance,)).abi_encode(),
                core_proxy_admin,
                V33L1InteropHandler::constructorCall::new((
                    message_root_proxy,
                    context.asset_router_proxy,
                ))
                .abi_encode(),
                "l1-contracts/L1InteropHandler",
            )
            .await;
    } else {
        result
            .expect_preexisting_proxy(
                verifiers,
                &interop_handler_proxy,
                core_proxy_admin,
                "L1InteropHandler",
            )
            .await;
    }

    Ok(())
}

async fn verify_ctm_provenance(
    artifact: &EcosystemUpgradeArtifact,
    ctm: &CtmArtifact,
    verifiers: &Verifiers,
    l1_chain_id: u64,
    result: &mut VerificationResult,
    context: CoreProvenanceContext,
) -> Result<()> {
    use ctm_signatures::*;

    verify_ctm_base_provenance(ctm, verifiers, l1_chain_id, result)?;

    let bridgehub_addr = context.bridgehub_addr;
    let label = ctm.flavor.label();
    result.print_info(&format!("-- CTM deployment provenance: {label} --"));

    let scope = format!("ctms.{label}");
    let in_st = |last: &str| required_address(&ctm.value, &scope, &["state_transition", last]);
    let in_dep = |last: &str| required_address(&ctm.value, &scope, &["deployed_addresses", last]);

    let committer = in_st("committer_facet_addr")?;
    let mailbox = in_st("mailbox_facet_addr")?;
    let migrator = in_st("migrator_facet_addr")?;
    let eip7702 = in_st("eip7702_checker_addr")?;
    let timer = in_dep("l1_governance_upgrade_timer")?;
    let ctm_proxy = in_st("chain_type_manager_proxy")?;
    let stage_validator = in_dep("upgrade_stage_validator")?;
    let timer_governance =
        required_address(&ctm.value, &scope, &["admin", "timer_governance_addr"])?;
    let ecosystem_admin = required_address(&ctm.value, &scope, &["admin", "ecosystem_admin_addr"])?;
    let bytecodes_supplier = in_st("bytecodes_supplier_addr")?;
    let permissionless_validator = in_st("permissionless_validator_addr")?;
    let ctm_impl = in_st("chain_type_manager_implementation_addr")?;
    let validator_timelock_impl = in_st("validator_timelock_implementation_addr")?;
    let transparent_proxy_admin = in_dep("transparent_proxy_admin")?;
    let chain_asset_handler = required_address(
        &artifact.core,
        "core",
        &[
            "upgrade_addresses",
            "bridgehub",
            "chain_asset_handler_proxy_addr",
        ],
    )?;

    let ctm_file = "l1-contracts/ChainTypeManager";

    // Single dispatch table: (address, encoded ctor args, expected file).
    let checks: Vec<(Address, Vec<u8>, &str)> = vec![
        // CommitterFacet(_l1ChainId).
        (
            committer,
            V33CommitterFacet::constructorCall::new((U256::from(l1_chain_id),)).abi_encode(),
            "l1-contracts/CommitterFacet",
        ),
        // MailboxFacet(l1ChainId, chainAssetHandler, eip7702Checker, isTestnet).
        (
            mailbox,
            V33MailboxFacet::constructorCall::new((
                U256::from(l1_chain_id),
                chain_asset_handler,
                eip7702,
                ctm.contracts_config.is_testnet,
            ))
            .abi_encode(),
            "l1-contracts/MailboxFacet",
        ),
        // MigratorFacet(_l1ChainId, _isTestnet).
        (
            migrator,
            V33MigratorFacet::constructorCall::new((
                U256::from(l1_chain_id),
                ctm.contracts_config.is_testnet,
            ))
            .abi_encode(),
            "l1-contracts/MigratorFacet",
        ),
        // GovernanceUpgradeTimer(initialDelay, maxAdditionalDelay, timerGovernance, initialOwner).
        (
            timer,
            V33GovernanceUpgradeTimer::constructorCall::new((
                U256::from(ctm.contracts_config.governance_upgrade_timer_initial_delay),
                U256::from(GOVERNANCE_TIMER_MAX_ADDITIONAL_DELAY_SECONDS),
                timer_governance,
                ecosystem_admin,
            ))
            .abi_encode(),
            "l1-contracts/GovernanceUpgradeTimer",
        ),
        // UpgradeStageValidator(chainTypeManager=ctm_proxy, newProtocolVersion).
        (
            stage_validator,
            V33UpgradeStageValidator::constructorCall::new((
                ctm_proxy,
                U256::from(ctm.contracts_config.new_protocol_version),
            ))
            .abi_encode(),
            "l1-contracts/UpgradeStageValidator",
        ),
        // ChainTypeManager impl(bridgehub, interopCenter, bytecodesSupplier, permissionlessValidator).
        (
            ctm_impl,
            V33ChainTypeManager::constructorCall::new((
                bridgehub_addr,
                L2_INTEROP_CENTER_ADDR,
                bytecodes_supplier,
                permissionless_validator,
            ))
            .abi_encode(),
            ctm_file,
        ),
        // Validator impl(bridgehub). Deployed once per CTM by `CTMUpgrade_v33`;
        // stage-1 governance swaps this behind the per-CTM ValidatorTimelock
        // proxy. v33 deploys `MultisigCommitter` (a superset of ValidatorTimelock
        // with the same `(bridgehub)` constructor) as the default validator impl,
        // so the upgrade does not downgrade proxies already running a
        // MultisigCommitter.
        (
            validator_timelock_impl,
            V33ValidatorTimelock::constructorCall::new((bridgehub_addr,)).abi_encode(),
            "l1-contracts/MultisigCommitter",
        ),
    ];
    for (addr, args, file) in &checks {
        result.expect_create2_params(verifiers, addr, args.as_slice(), file);
    }

    // BytecodesSupplier and PermissionlessValidator are kept across the
    // release: v33 swaps their implementations but reuses the existing
    // proxies, so neither proxy appears in this upgrade's CREATE2
    // deployments. The stage-1 payload pass checks that the governance calls
    // point each one at an implementation deployed here.
    for (proxy, label) in [
        (&bytecodes_supplier, "BytecodesSupplier"),
        (&permissionless_validator, "PermissionlessValidator"),
    ] {
        result
            .expect_preexisting_proxy(verifiers, proxy, transparent_proxy_admin, label)
            .await;
    }

    Ok(())
}

/// Per-CTM provenance for the contracts that ship one copy per CTM
/// (verifiers, DiamondInit, default_upgrade, genesis_upgrade, getters/
/// executor/admin facets, ServerNotifier, EIP7702Checker). Verification
/// iterates per `[ctms.<flavor>]` entry (ZKsync OS only on this build).
///
/// All required addresses come from the CTM's own `[ctms.<flavor>]`
/// section via `required_address`.
fn verify_ctm_base_provenance(
    ctm: &CtmArtifact,
    verifiers: &Verifiers,
    l1_chain_id: u64,
    result: &mut VerificationResult,
) -> Result<()> {
    use ctm_signatures::*;

    let scope = format!("ctms.{}", ctm.flavor.label());

    let verifier_plonk_file = "l1-contracts/ZKsyncOSVerifierPlonk";
    // No-arg CTM contracts. `eip7702_checker_addr` lives in the da-contracts
    // tree; everything else is l1-contracts.
    let no_args: &[(&[&str], &str)] = &[
        // L1GenesisUpgrade() — no ctor args.
        (
            &["state_transition", "genesis_upgrade_addr"],
            "l1-contracts/L1GenesisUpgrade",
        ),
        // GettersFacet() — no ctor args.
        (
            &["state_transition", "getters_facet_addr"],
            "l1-contracts/GettersFacet",
        ),
        // ZKsyncOSVerifierPlonk() — no ctor args.
        (
            &["state_transition", "verifier_plonk_addr"],
            verifier_plonk_file,
        ),
        // ServerNotifier impl() — no ctor args; owner set later via initialize.
        (
            &["state_transition", "server_notifier_implementation_addr"],
            "l1-contracts/ServerNotifier",
        ),
        // EIP7702Checker() — no ctor args; artifact comes from da-contracts.
        (
            &["state_transition", "eip7702_checker_addr"],
            "da-contracts/EIP7702Checker",
        ),
    ];
    for (path, expected_file) in no_args {
        let addr = required_address(&ctm.value, &scope, path)?;
        result.expect_create2_params(verifiers, &addr, Vec::<u8>::new(), expected_file);
    }

    // DefaultUpgradeZKsyncOS() — no ctor args. This is the reusable per-chain upgrade the CTM keeps
    // as its default (`setDefaultUpgrade`), so it must be the generic implementation.
    let default_upgrade = required_address(
        &ctm.value,
        &scope,
        &["state_transition", "default_upgrade_addr"],
    )?;
    result.expect_create2_params(
        verifiers,
        &default_upgrade,
        Vec::<u8>::new(),
        "l1-contracts/DefaultUpgradeZKsyncOS",
    );

    // V34UpgradeZKsyncOS() — no ctor args; the v34 cut's per-chain initializer. Only the v34
    // release script (`CTMUpgrade_v34`) emits it, so it is checked when present.
    if ctm
        .value
        .get("state_transition")
        .and_then(|st| st.get("v34_upgrade_addr"))
        .is_some()
    {
        let v34_upgrade = required_address(
            &ctm.value,
            &scope,
            &["state_transition", "v34_upgrade_addr"],
        )?;
        result.expect_create2_params(
            verifiers,
            &v34_upgrade,
            Vec::<u8>::new(),
            "l1-contracts/V34UpgradeZKsyncOS",
        );
    }

    // DiamondInit() — no constructor arguments.
    let diamond_init = required_address(
        &ctm.value,
        &scope,
        &["state_transition", "diamond_init_addr"],
    )?;
    result.expect_create2_params(
        verifiers,
        &diamond_init,
        V33DiamondInit::constructorCall::new(()).abi_encode(),
        "l1-contracts/DiamondInit",
    );

    // ExecutorFacet() — file is shared across flavors, but the address is
    // per-CTM.
    let executor = required_address(
        &ctm.value,
        &scope,
        &["state_transition", "executor_facet_addr"],
    )?;
    result.expect_create2_params(
        verifiers,
        &executor,
        V33ExecutorFacet::constructorCall::new(()).abi_encode(),
        "l1-contracts/ExecutorFacet",
    );

    // AdminFacet(l1ChainId, rollupDAManager) — rollupDAManager is per-CTM.
    let admin = required_address(
        &ctm.value,
        &scope,
        &["state_transition", "admin_facet_addr"],
    )?;
    let rollup_da_manager = required_address(
        &ctm.value,
        &scope,
        &["deployed_addresses", "l1_rollup_da_manager"],
    )?;
    result.expect_create2_params(
        verifiers,
        &admin,
        V33AdminFacet::constructorCall::new((U256::from(l1_chain_id), rollup_da_manager))
            .abi_encode(),
        "l1-contracts/AdminFacet",
    );

    let layout = expected_verifier_layout(&ctm.value, &scope, verifiers.env.is_mainnet())?;
    for deployment in &layout.deployments {
        result.expect_create2_params(
            verifiers,
            &deployment.address,
            &deployment.constructor_args,
            deployment.file,
        );
    }
    if let Some(error) = layout.error {
        result.report_error(&error);
    }
    let v3 = &layout.airbender_v3_adapter;
    if let Some(args) =
        result.expect_create2_file(verifiers, &v3.adapter, AIRBENDER_V3_ADAPTER_FILE)
    {
        match check_airbender_v3_adapter(v3, &args, &AirbenderV3Pins::IMPORTED) {
            Ok(()) => result.report_ok(&format!(
                "{AIRBENDER_V3_ADAPTER_FILE} at {:#x} deploys the pinned GkrWhirVerifier at {:#x}",
                v3.adapter, v3.gkr_whir_verifier
            )),
            Err(error) => result.report_error(&format!(
                "{AIRBENDER_V3_ADAPTER_FILE} at {:#x}: {error}",
                v3.adapter
            )),
        }
    }

    Ok(())
}

const AIRBENDER_V3_ADAPTER_FILE: &str = "l1-contracts/ZKsyncOSAirbenderV3Verifier";

/// The Airbender v3 verifier the adapter must deploy: the artifacts zksync-airbender v0.7.0-rc.1
/// (`b18faac88`) publishes, imported unmodified into `l1-contracts/contracts/vendor/airbender-v3/`
/// (`verifier.json`, `setup.json`).
#[derive(Debug)]
struct AirbenderV3Pins {
    /// keccak256 of `GkrWhirVerifier`'s creation code, without constructor arguments (`verifier.json`
    /// `creation_code`).
    creation_code_keccak256: FixedBytes<32>,
    /// The setup data contract's runtime hash (`setup.json` `contract.runtime_hash`).
    setup_runtime_hash: FixedBytes<32>,
    /// The wrap program's final PC (`setup.json` `final_pc`).
    final_pc: u32,
}

impl AirbenderV3Pins {
    /// Kept in sync with the imported artifacts and `ZKsyncOSAirbenderV3VerifierTest` by this module's tests.
    const IMPORTED: Self = Self {
        creation_code_keccak256: b256!(
            "c5c184d1ff651cb9947f96ea465f65fa97dbea9c9a816428b98cf482db0b5d62"
        ),
        setup_runtime_hash: b256!(
            "0e6b2c3178d3cbbefec96074e4ad3a4092c58dde7baa8e3ded4cc29b04012bf6"
        ),
        final_pc: 278_032,
    };
}

/// The Airbender v3 adapter's recorded addresses.
#[derive(Debug, Default, PartialEq, Eq)]
struct ExpectedAirbenderV3Adapter {
    adapter: Address,
    setup_data: Address,
    gkr_whir_verifier: Address,
}

/// Holds the adapter's constructor arguments `(creationCode, setupData, setupRuntimeHash, finalPc)`
/// to the pinned verifier and the recorded setup data contract, and the recorded
/// `gkr_whir_verifier_addr` to the address the adapter's constructor CREATE2s it at (zero salt,
/// the adapter as the verifier's registry).
fn check_airbender_v3_adapter(
    expected: &ExpectedAirbenderV3Adapter,
    constructor_args: &[u8],
    pins: &AirbenderV3Pins,
) -> std::result::Result<(), String> {
    type Args = (
        alloy::sol_types::sol_data::Bytes,
        alloy::sol_types::sol_data::Address,
        alloy::sol_types::sol_data::FixedBytes<32>,
        alloy::sol_types::sol_data::Uint<32>,
    );
    let (creation_code, setup_data, setup_runtime_hash, final_pc) =
        <Args as alloy::sol_types::SolType>::abi_decode_params(constructor_args)
            .map_err(|error| format!("undecodable constructor arguments: {error}"))?;
    if keccak256(&creation_code) != pins.creation_code_keccak256 {
        return Err(format!(
            "GkrWhirVerifier creation code hashes to {}, not the pinned {}",
            keccak256(&creation_code),
            pins.creation_code_keccak256
        ));
    }
    if setup_data != expected.setup_data {
        return Err(format!(
            "setup data contract is {setup_data:#x}, not gkr_whir_verifier_setup_data_addr {:#x}",
            expected.setup_data
        ));
    }
    if setup_runtime_hash != pins.setup_runtime_hash || final_pc != pins.final_pc {
        return Err(format!(
            "setup runtime hash {setup_runtime_hash} and final PC {final_pc} are not the pinned {} and {}",
            pins.setup_runtime_hash, pins.final_pc
        ));
    }
    let mut init_code = creation_code.to_vec();
    init_code.extend(
        (
            expected.adapter,
            setup_data,
            setup_runtime_hash,
            U256::from(final_pc),
        )
            .abi_encode_params(),
    );
    let deployed = expected
        .adapter
        .create2(FixedBytes::ZERO, keccak256(&init_code));
    if deployed != expected.gkr_whir_verifier {
        return Err(format!(
            "deploys GkrWhirVerifier at {deployed:#x}, not gkr_whir_verifier_addr {:#x}",
            expected.gkr_whir_verifier
        ));
    }
    Ok(())
}

/// A CREATE2 deployment a CTM's artifact must record.
#[derive(Debug, PartialEq, Eq)]
struct ExpectedDeployment {
    address: Address,
    file: &'static str,
    constructor_args: Vec<u8>,
}

/// What `verify_ctm_base_provenance` holds a CTM's verifier addresses to.
#[derive(Debug, Default, PartialEq, Eq)]
struct ExpectedVerifierLayout {
    deployments: Vec<ExpectedDeployment>,
    /// The Airbender v3 adapter, whose constructor arguments carry the verifier's creation code
    /// and which deploys the verifier itself.
    airbender_v3_adapter: ExpectedAirbenderV3Adapter,
    /// A mismatch between two recorded addresses that no deployment check would catch.
    error: Option<String>,
}

/// The verifiers `DeployCTM.deployMultiProofVerifiers` installs
/// ({protocol-docs/multi-proof-verification.md}), each with the constructor arguments that tie it
/// to the next one, from the addresses under `[ctms.<flavor>.state_transition]`:
///
/// - `airbender_verifier_addr`: the ZKsync OS verifier, over `verifier_plonk_addr`;
/// - `zisk_verifier_addr`: the ZiSK range verifier, over `zisk_snark_verifier_addr`. Both are
///   required: only `ctm init` takes an operator's range verifier (`zisk_range_verifier_addr`),
///   an upgrade always deploys the two;
/// - off mainnet, `zisk_testnet_verifier_addr`, wrapping the range verifier;
/// - the Airbender v3 component ({docs/airbender-v3-verifier.md}): `airbender_v3_adapter_addr`,
///   which deploys `gkr_whir_verifier_addr` itself over `gkr_whir_verifier_setup_data_addr`
///   ([`check_airbender_v3_adapter`]), and `airbender_v3_verifier_addr`, a ZKsync OS verifier of
///   the Airbender one's lane over the adapter. The setup data contract is not Solidity and not in
///   `AllContractsHashes.json`: the verifier's constructor holds its code to the pinned runtime hash;
/// - `multi_proof_verifier_addr`, over the Airbender verifier, the range verifier (the testnet
///   wrapper off mainnet) and the Airbender v3 verifier, owned by CTM governance
///   (`admin.ecosystem_admin_addr`) with `airbenderV2Optional` off: an upgrade never lets chains opt
///   out of Airbender, only a later governance call does;
/// - `verifier_addr`, the one chains use: the multi-proof verifier itself on mainnet, its testnet
///   wrapper elsewhere.
fn expected_verifier_layout(
    ctm: &toml::Value,
    scope: &str,
    is_mainnet: bool,
) -> Result<ExpectedVerifierLayout> {
    use ctm_signatures::*;

    let address = |key: &str| required_address(ctm, scope, &["state_transition", key]);
    let mut layout = ExpectedVerifierLayout::default();
    let mut expect = |address: Address, file: &'static str, constructor_args: Vec<u8>| {
        layout.deployments.push(ExpectedDeployment {
            address,
            file,
            constructor_args,
        })
    };

    let zksync_os_verifier_file = if is_mainnet {
        "l1-contracts/ZKsyncOSVerifier"
    } else {
        "l1-contracts/ZKsyncOSTestnetVerifier"
    };
    let airbender = address("airbender_verifier_addr")?;
    expect(
        airbender,
        zksync_os_verifier_file,
        V33ZKsyncOSVerifier::constructorCall::new((address("verifier_plonk_addr")?,)).abi_encode(),
    );

    let zisk = address("zisk_verifier_addr")?;
    let zisk_snark = address("zisk_snark_verifier_addr")?;
    expect(zisk_snark, "l1-contracts/PilfflonkVerifier", Vec::new());
    expect(
        zisk,
        "l1-contracts/ZiskVerifier",
        V34ZiskVerifier::constructorCall::new((zisk_snark,)).abi_encode(),
    );

    let zisk_range = if is_mainnet {
        zisk
    } else {
        let wrapper = address("zisk_testnet_verifier_addr")?;
        expect(
            wrapper,
            "l1-contracts/ZiskTestnetVerifier",
            V34ZiskTestnetVerifier::constructorCall::new((zisk,)).abi_encode(),
        );
        wrapper
    };

    let airbender_v3_adapter = ExpectedAirbenderV3Adapter {
        adapter: address("airbender_v3_adapter_addr")?,
        setup_data: address("gkr_whir_verifier_setup_data_addr")?,
        gkr_whir_verifier: address("gkr_whir_verifier_addr")?,
    };
    let airbender_v3 = address("airbender_v3_verifier_addr")?;
    expect(
        airbender_v3,
        zksync_os_verifier_file,
        V33ZKsyncOSVerifier::constructorCall::new((airbender_v3_adapter.adapter,)).abi_encode(),
    );

    let multi_proof = address("multi_proof_verifier_addr")?;
    let governance = required_address(ctm, scope, &["admin", "ecosystem_admin_addr"])?;
    expect(
        multi_proof,
        "l1-contracts/MultiProofVerifier",
        V34MultiProofVerifier::constructorCall::new((
            airbender,
            zisk_range,
            airbender_v3,
            governance,
            false,
        ))
        .abi_encode(),
    );

    let verifier = address("verifier_addr")?;
    if is_mainnet {
        if verifier != multi_proof {
            layout.error = Some(format!(
                "{scope}.state_transition.verifier_addr is {verifier:#x}, not the \
                 multi_proof_verifier_addr {multi_proof:#x}"
            ));
        }
    } else {
        layout.deployments.push(ExpectedDeployment {
            address: verifier,
            file: "l1-contracts/MultiProofTestnetVerifier",
            constructor_args: V34MultiProofTestnetVerifier::constructorCall::new((multi_proof,))
                .abi_encode(),
        });
    }
    layout.airbender_v3_adapter = airbender_v3_adapter;

    Ok(layout)
}

#[cfg(test)]
mod tests {
    use alloy::sol_types::SolConstructor;

    use super::{
        check_airbender_v3_adapter, expected_verifier_layout, AirbenderV3Pins,
        ExpectedAirbenderV3Adapter, ExpectedDeployment,
    };
    use alloy::primitives::{keccak256, Address, FixedBytes, U256};
    use alloy::sol_types::SolValue;

    const PLONK: Address = Address::repeat_byte(0x01);
    const AIRBENDER: Address = Address::repeat_byte(0x02);
    const ZISK_SNARK: Address = Address::repeat_byte(0x03);
    const ZISK: Address = Address::repeat_byte(0x04);
    const ZISK_TESTNET: Address = Address::repeat_byte(0x05);
    const MULTI_PROOF: Address = Address::repeat_byte(0x06);
    const MULTI_PROOF_TESTNET: Address = Address::repeat_byte(0x07);
    const V3_SETUP: Address = Address::repeat_byte(0x08);
    const GKR_WHIR: Address = Address::repeat_byte(0x09);
    const V3_ADAPTER: Address = Address::repeat_byte(0x0a);
    const AIRBENDER_V3: Address = Address::repeat_byte(0x0b);
    const GOVERNANCE: Address = Address::repeat_byte(0x0c);

    /// The Airbender v3 component's entries, the same on every lane.
    const AIRBENDER_V3_ENTRIES: [(&str, Address); 4] = [
        ("gkr_whir_verifier_setup_data_addr", V3_SETUP),
        ("gkr_whir_verifier_addr", GKR_WHIR),
        ("airbender_v3_adapter_addr", V3_ADAPTER),
        ("airbender_v3_verifier_addr", AIRBENDER_V3),
    ];

    const V3_ADAPTER_LAYOUT: ExpectedAirbenderV3Adapter = ExpectedAirbenderV3Adapter {
        adapter: V3_ADAPTER,
        setup_data: V3_SETUP,
        gkr_whir_verifier: GKR_WHIR,
    };

    /// A `[ctms.<flavor>]` table whose `state_transition` holds `entries`, with `GOVERNANCE` as
    /// the ecosystem admin.
    fn ctm(entries: &[(&str, Address)]) -> toml::Value {
        let mut state_transition = toml::Table::new();
        for (key, address) in entries {
            state_transition.insert(key.to_string(), format!("{address:#x}").into());
        }
        let mut admin = toml::Table::new();
        admin.insert(
            "ecosystem_admin_addr".to_string(),
            format!("{GOVERNANCE:#x}").into(),
        );
        let mut ctm = toml::Table::new();
        ctm.insert("state_transition".to_string(), state_transition.into());
        ctm.insert("admin".to_string(), admin.into());
        ctm.into()
    }

    /// The multi-proof verifier over `sub_verifiers`, owned by `GOVERNANCE`, with
    /// `airbenderV2Optional` off.
    fn multi_proof_deployment(sub_verifiers: [Address; 3]) -> ExpectedDeployment {
        let [airbender, zisk_range, airbender_v3] = sub_verifiers;
        ExpectedDeployment {
            address: MULTI_PROOF,
            file: "l1-contracts/MultiProofVerifier",
            constructor_args: super::ctm_signatures::V34MultiProofVerifier::constructorCall::new((
                airbender,
                zisk_range,
                airbender_v3,
                GOVERNANCE,
                false,
            ))
            .abi_encode(),
        }
    }

    /// Constructor arguments as the deploy scripts encode them: one word per address.
    fn words(addresses: &[Address]) -> Vec<u8> {
        addresses
            .iter()
            .flat_map(|address| address.into_word().0)
            .collect()
    }

    fn deployment(address: Address, file: &'static str, args: &[Address]) -> ExpectedDeployment {
        ExpectedDeployment {
            address,
            file,
            constructor_args: words(args),
        }
    }

    // The regression: off mainnet `verifier_addr` is the multi-proof testnet wrapper, which the
    // check used to hold to the ZKsync OS testnet verifier's bytecode. Every verifier is now tied
    // to the next one by its constructor arguments.
    #[test]
    fn testnet_verifier_is_the_multi_proof_testnet_wrapper() {
        let mut entries = vec![
            ("verifier_plonk_addr", PLONK),
            ("airbender_verifier_addr", AIRBENDER),
            ("zisk_snark_verifier_addr", ZISK_SNARK),
            ("zisk_verifier_addr", ZISK),
            ("zisk_testnet_verifier_addr", ZISK_TESTNET),
            ("multi_proof_verifier_addr", MULTI_PROOF),
            ("verifier_addr", MULTI_PROOF_TESTNET),
        ];
        entries.extend(AIRBENDER_V3_ENTRIES);
        let layout = expected_verifier_layout(&ctm(&entries), "ctms.zksync_os", false).unwrap();

        assert_eq!(
            layout.deployments,
            vec![
                deployment(AIRBENDER, "l1-contracts/ZKsyncOSTestnetVerifier", &[PLONK]),
                deployment(ZISK_SNARK, "l1-contracts/PilfflonkVerifier", &[]),
                deployment(ZISK, "l1-contracts/ZiskVerifier", &[ZISK_SNARK]),
                deployment(ZISK_TESTNET, "l1-contracts/ZiskTestnetVerifier", &[ZISK]),
                deployment(
                    AIRBENDER_V3,
                    "l1-contracts/ZKsyncOSTestnetVerifier",
                    &[V3_ADAPTER]
                ),
                multi_proof_deployment([AIRBENDER, ZISK_TESTNET, AIRBENDER_V3]),
                deployment(
                    MULTI_PROOF_TESTNET,
                    "l1-contracts/MultiProofTestnetVerifier",
                    &[MULTI_PROOF]
                ),
            ]
        );
        assert_eq!(layout.error, None);
        assert_eq!(layout.airbender_v3_adapter, V3_ADAPTER_LAYOUT);
    }

    // Mainnet has no testnet wrappers: chains use the multi-proof verifier itself, which takes the
    // ZiSK range verifier directly.
    #[test]
    fn mainnet_verifier_is_the_multi_proof_verifier_itself() {
        let entries = [
            ("verifier_plonk_addr", PLONK),
            ("airbender_verifier_addr", AIRBENDER),
            ("zisk_snark_verifier_addr", ZISK_SNARK),
            ("zisk_verifier_addr", ZISK),
            ("multi_proof_verifier_addr", MULTI_PROOF),
        ];
        let with_verifier = |verifier: Address| {
            let mut entries = entries.to_vec();
            entries.extend(AIRBENDER_V3_ENTRIES);
            entries.push(("verifier_addr", verifier));
            expected_verifier_layout(&ctm(&entries), "ctms.zksync_os", true).unwrap()
        };

        let layout = with_verifier(MULTI_PROOF);
        assert_eq!(
            layout.deployments,
            vec![
                deployment(AIRBENDER, "l1-contracts/ZKsyncOSVerifier", &[PLONK]),
                deployment(ZISK_SNARK, "l1-contracts/PilfflonkVerifier", &[]),
                deployment(ZISK, "l1-contracts/ZiskVerifier", &[ZISK_SNARK]),
                deployment(AIRBENDER_V3, "l1-contracts/ZKsyncOSVerifier", &[V3_ADAPTER]),
                multi_proof_deployment([AIRBENDER, ZISK, AIRBENDER_V3]),
            ]
        );
        assert_eq!(layout.error, None);
        assert_eq!(layout.airbender_v3_adapter, V3_ADAPTER_LAYOUT);

        // Any other `verifier_addr` is an error: no deployment check covers it on mainnet.
        let error = with_verifier(MULTI_PROOF_TESTNET).error.unwrap();
        assert!(error.contains("verifier_addr"), "{error}");
        assert!(error.contains("multi_proof_verifier_addr"), "{error}");
    }

    // An upgrade always deploys the ZiSK SNARK verifier and the range verifier over it, so an
    // artifact that names a range verifier without the SNARK verifier is refused: the range
    // verifier would otherwise go unchecked.
    #[test]
    fn a_range_verifier_without_its_snark_verifier_is_refused() {
        let error = expected_verifier_layout(
            &ctm(&[
                ("verifier_plonk_addr", PLONK),
                ("airbender_verifier_addr", AIRBENDER),
                ("zisk_verifier_addr", ZISK),
                ("zisk_testnet_verifier_addr", ZISK_TESTNET),
                ("multi_proof_verifier_addr", MULTI_PROOF),
                ("verifier_addr", MULTI_PROOF_TESTNET),
            ]),
            "ctms.zksync_os",
            false,
        )
        .unwrap_err();
        assert!(
            format!("{error:#}")
                .contains("ctms.zksync_os.state_transition.zisk_snark_verifier_addr"),
            "{error:#}"
        );
    }

    // An artifact without the multi-proof addresses is refused, not checked as a single verifier.
    #[test]
    fn an_artifact_without_the_multi_proof_addresses_is_refused() {
        let error = expected_verifier_layout(
            &ctm(&[("verifier_plonk_addr", PLONK), ("verifier_addr", AIRBENDER)]),
            "ctms.zksync_os",
            false,
        )
        .unwrap_err();
        assert!(
            format!("{error:#}")
                .contains("ctms.zksync_os.state_transition.airbender_verifier_addr"),
            "{error:#}"
        );
    }

    // The Airbender v3 component is required on every lane: an artifact without it is refused.
    #[test]
    fn an_artifact_without_the_airbender_v3_addresses_is_refused() {
        let error = expected_verifier_layout(
            &ctm(&[
                ("verifier_plonk_addr", PLONK),
                ("airbender_verifier_addr", AIRBENDER),
                ("zisk_snark_verifier_addr", ZISK_SNARK),
                ("zisk_verifier_addr", ZISK),
                ("multi_proof_verifier_addr", MULTI_PROOF),
                ("verifier_addr", MULTI_PROOF),
            ]),
            "ctms.zksync_os",
            true,
        )
        .unwrap_err();
        assert!(
            format!("{error:#}")
                .contains("ctms.zksync_os.state_transition.airbender_v3_adapter_addr"),
            "{error:#}"
        );
    }

    // Each mirror encodes one word per parameter of the Solidity constructor it stands for.
    #[test]
    fn verifier_constructor_mirrors_match_solidity_sources() {
        use super::ctm_signatures::*;

        let a = Address::ZERO;
        for (name, source, encoded) in [
            (
                "ZKsyncOSVerifier",
                include_str!(
                    "../../../../../../l1-contracts/contracts/state-transition/verifiers/ZKsyncOSVerifier.sol"
                ),
                V33ZKsyncOSVerifier::constructorCall::new((a,)).abi_encode(),
            ),
            (
                "ZiskVerifier",
                include_str!(
                    "../../../../../../l1-contracts/contracts/state-transition/verifiers/ZiskVerifier.sol"
                ),
                V34ZiskVerifier::constructorCall::new((a,)).abi_encode(),
            ),
            (
                "ZiskTestnetVerifier",
                include_str!(
                    "../../../../../../l1-contracts/contracts/state-transition/verifiers/ZiskTestnetVerifier.sol"
                ),
                V34ZiskTestnetVerifier::constructorCall::new((a,)).abi_encode(),
            ),
            (
                "MultiProofVerifier",
                include_str!(
                    "../../../../../../l1-contracts/contracts/state-transition/verifiers/MultiProofVerifier.sol"
                ),
                V34MultiProofVerifier::constructorCall::new((a, a, a, a, false)).abi_encode(),
            ),
            (
                "MultiProofTestnetVerifier",
                include_str!(
                    "../../../../../../l1-contracts/contracts/state-transition/verifiers/MultiProofTestnetVerifier.sol"
                ),
                V34MultiProofTestnetVerifier::constructorCall::new((a,)).abi_encode(),
            ),
        ] {
            let params = source
                .split_once("constructor(")
                .unwrap_or_else(|| panic!("{name} has no constructor"))
                .1
                .split_once(')')
                .unwrap()
                .0;
            assert_eq!(encoded.len(), params.split(',').count() * 32, "{name}");
        }
        // PilfflonkVerifier is deployed with no arguments.
        assert!(!include_str!(
            "../../../../../../l1-contracts/contracts/state-transition/verifiers/PilfflonkVerifier.sol"
        )
        .contains("constructor("));
        // `check_airbender_v3_adapter` decodes the adapter's arguments as
        // `(bytes, address, bytes32, uint32)`.
        let adapter = include_str!(
            "../../../../../../l1-contracts/contracts/state-transition/verifiers/ZKsyncOSAirbenderV3Verifier.sol"
        );
        let params: Vec<&str> = adapter
            .split_once("constructor(")
            .unwrap()
            .1
            .split_once(')')
            .unwrap()
            .0
            .split(',')
            .map(|param| param.split_whitespace().next().unwrap())
            .collect();
        assert_eq!(params, ["bytes", "address", "bytes32", "uint32"]);
    }

    /// The adapter's constructor arguments for `creation_code` and the address it deploys the
    /// verifier at, with `pins` matching that code.
    fn adapter_fixture(
        creation_code: &[u8],
    ) -> (Vec<u8>, ExpectedAirbenderV3Adapter, AirbenderV3Pins) {
        let pins = AirbenderV3Pins {
            creation_code_keccak256: keccak256(creation_code),
            setup_runtime_hash: FixedBytes::repeat_byte(0x5e),
            final_pc: 275_060,
        };
        let args = (
            creation_code.to_vec(),
            V3_SETUP,
            pins.setup_runtime_hash,
            U256::from(pins.final_pc),
        )
            .abi_encode_params();
        let mut init_code = creation_code.to_vec();
        init_code.extend(
            (
                V3_ADAPTER,
                V3_SETUP,
                pins.setup_runtime_hash,
                U256::from(pins.final_pc),
            )
                .abi_encode_params(),
        );
        let expected = ExpectedAirbenderV3Adapter {
            adapter: V3_ADAPTER,
            setup_data: V3_SETUP,
            gkr_whir_verifier: V3_ADAPTER.create2(FixedBytes::ZERO, keccak256(&init_code)),
        };
        (args, expected, pins)
    }

    #[test]
    fn airbender_v3_adapter_deploys_the_pinned_verifier() {
        let (args, expected, pins) = adapter_fixture(b"verifier creation code");
        check_airbender_v3_adapter(&expected, &args, &pins).unwrap();
    }

    #[test]
    fn airbender_v3_adapter_mismatches_are_refused() {
        let (args, expected, pins) = adapter_fixture(b"verifier creation code");

        let (other_code, ..) = adapter_fixture(b"another verifier");
        let error = check_airbender_v3_adapter(&expected, &other_code, &pins).unwrap_err();
        assert!(error.contains("creation code"), "{error}");

        let other_setup = ExpectedAirbenderV3Adapter {
            setup_data: Address::repeat_byte(0xee),
            ..expected
        };
        let error = check_airbender_v3_adapter(&other_setup, &args, &pins).unwrap_err();
        assert!(
            error.contains("gkr_whir_verifier_setup_data_addr"),
            "{error}"
        );

        let other_pc = AirbenderV3Pins {
            final_pc: pins.final_pc + 1,
            ..pins
        };
        let error = check_airbender_v3_adapter(&expected, &args, &other_pc).unwrap_err();
        assert!(error.contains("final PC"), "{error}");

        let other_verifier = ExpectedAirbenderV3Adapter {
            gkr_whir_verifier: Address::repeat_byte(0xee),
            ..expected
        };
        let error = check_airbender_v3_adapter(&other_verifier, &args, &pins).unwrap_err();
        assert!(error.contains("gkr_whir_verifier_addr"), "{error}");

        let error = check_airbender_v3_adapter(&expected, &args[..64], &pins).unwrap_err();
        assert!(error.contains("undecodable"), "{error}");
    }

    // The pins mirror the imported `verifier.json` and `setup.json` and the adapter test's creation-code pin.
    #[test]
    fn airbender_v3_pins_match_the_imported_artifacts() {
        let pins = AirbenderV3Pins::IMPORTED;
        let manifest: serde_json::Value = serde_json::from_str(include_str!(
            "../../../../../../l1-contracts/contracts/vendor/airbender-v3/setup.json"
        ))
        .unwrap();
        assert_eq!(
            manifest["contract"]["runtime_hash"].as_str().unwrap(),
            pins.setup_runtime_hash.to_string()
        );
        assert_eq!(
            manifest["final_pc"].as_u64().unwrap(),
            u64::from(pins.final_pc)
        );
        let verifier: serde_json::Value = serde_json::from_str(include_str!(
            "../../../../../../l1-contracts/contracts/vendor/airbender-v3/verifier.json"
        ))
        .unwrap();
        let creation_code: alloy::primitives::Bytes =
            verifier["creation_code"].as_str().unwrap().parse().unwrap();
        assert_eq!(keccak256(&creation_code), pins.creation_code_keccak256);
        let adapter_test = include_str!(
            "../../../../../../l1-contracts/test/foundry/l1/unit/concrete/Verifier/ZKsyncOSAirbenderV3VerifierTest.t.sol"
        );
        assert!(adapter_test.contains(&format!(
            "CREATION_CODE_KECCAK256 =\n        {}",
            pins.creation_code_keccak256
        )));
    }

    #[test]
    fn current_constructor_mirrors_match_canonical_contracts() {
        use super::{core_signatures::*, ctm_signatures::*};
        use alloy::primitives::Address;

        for (artifact, encoded, expected_types) in [
            (
                include_str!("../../../../../../l1-contracts/zkstack-out/L1AssetRouter.sol/L1AssetRouter.json"),
                V33L1AssetRouter::constructorCall::new((Address::from([1; 20]), Address::from([2; 20]), Address::from([3; 20]))).abi_encode(),
                vec!["address", "address", "address"],
            ),
            (
                include_str!("../../../../../../l1-contracts/zkstack-out/L1Nullifier.sol/L1Nullifier.json"),
                V33L1Nullifier::constructorCall::new((Address::from([1; 20]), Address::from([2; 20]))).abi_encode(),
                vec!["address", "address"],
            ),
            (
                include_str!("../../../../../../l1-contracts/zkstack-out/Executor.sol/ExecutorFacet.json"),
                V33ExecutorFacet::constructorCall::new(()).abi_encode(),
                vec![],
            ),
        ] {
            let artifact: serde_json::Value = serde_json::from_str(artifact).unwrap();
            let constructor = artifact.as_array().unwrap().iter().find(|entry| entry["type"] == "constructor");
            let types: Vec<_> = constructor.into_iter().flat_map(|entry| entry["inputs"].as_array().unwrap()).map(|input| input["type"].as_str().unwrap()).collect();
            assert_eq!(types, expected_types);
            assert_eq!(encoded.len(), types.len() * 32);
        }

        let diamond_init = include_str!(
            "../../../../../../l1-contracts/contracts/state-transition/chain-deps/DiamondInit.sol"
        );
        let params = diamond_init
            .split_once("constructor(")
            .unwrap()
            .1
            .split_once(')')
            .unwrap()
            .0;
        assert!(params.trim().is_empty());
        assert!(V33DiamondInit::constructorCall::new(())
            .abi_encode()
            .is_empty());
    }

    // The L1Nullifier mirror drifted when the constructor dropped its Era arguments (the Rust side
    // kept encoding four words against the two the deploy scripts record); pin the mirror's
    // parameter list to the Solidity constructor.
    #[test]
    fn l1_nullifier_constructor_matches_solidity_source() {
        let solidity_source =
            include_str!("../../../../../../l1-contracts/contracts/bridge/L1Nullifier.sol");
        let params = solidity_source
            .split_once("constructor(")
            .expect("L1Nullifier constructor must exist")
            .1
            .split_once(')')
            .expect("constructor parameter list must be closed")
            .0;
        assert_eq!(
            params.trim(),
            "IL1Bridgehub _bridgehub, IMessageRootBase _messageRoot",
            "protocol-ops V33L1Nullifier must follow L1Nullifier's constructor"
        );
        // Tie the Rust mirror itself to the source: both constructor parameters are single
        // words, so the encoding the verifier compares against must be exactly one word per
        // Solidity parameter. Reverting the mirror to the four-argument shape fails here (and
        // the two-tuple `constructorCall::new` above stops compiling).
        let solidity_arity = params.split(',').count();
        let encoded = super::core_signatures::V33L1Nullifier::constructorCall::new((
            alloy::primitives::Address::ZERO,
            alloy::primitives::Address::ZERO,
        ))
        .abi_encode();
        assert_eq!(
            encoded.len(),
            solidity_arity * 32,
            "V33L1Nullifier must encode one word per Solidity constructor parameter"
        );
    }
}

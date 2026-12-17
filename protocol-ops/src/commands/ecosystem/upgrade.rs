//! Ecosystem-level upgrade flow.
//!
//! Two top-level commands:
//!
//!   `upgrade-prepare-all` deploys new ecosystem contracts (deployer EOA signs)
//!                         by running `DefaultCoreUpgrade` once + `CTMUpgrade_v34`
//!                         once for the target `--ctm-proxy` on a single anvil fork, then
//!                         executes operational CTM-admin calls such as
//!                         ServerNotifier ProxyAdmin upgrades. Emits per-script
//!                         governance TOMLs.
//!   `upgrade-governance`  runs governance stages 0 + 1 + 2 on one anvil fork
//!                         and emits one Safe bundle (governance owner signs).
//!                         Accepts multiple `--governance-toml` args and orders
//!                         calls by stage across all of them.
//!
//! Stage 2 (unpause migrations) is bundled with stages 0+1 even though the
//! original upgrade flow ran it after the chain upgrade. Bundling means the
//! stage-2 simulation happens against a pre-chain-upgrade L1 fork, which is
//! fine because the unpause-migrations call doesn't depend on v31-only state.
//! Signers get one Safe bundle to approve instead of two separate ones, with
//! no temporal coordination on the multisig side.

use std::fs;
use std::path::{Path, PathBuf};

use alloy::hex;
use alloy::primitives::{Address, Bytes, B256};
use alloy::sol_types::SolCall;
use anyhow::Context;
use clap::Parser;
use serde::{Deserialize, Serialize};

use crate::commands::ecosystem::upgrade_full::UpgradeFull;
use crate::commands::ecosystem::upgrade_inner::{CtmInputs, PrepareInputs, UpgradeInner};
use crate::common::abi::AdminFunctionsAbi;
use crate::common::env_config::EnvConfig;
use crate::common::forge::scripts::{
    ADMIN_FUNCTIONS_INVOCATION, CTM_UPGRADE_V34_SCRIPT_PATH, CURRENT_UPGRADE_LOCAL_INPUT_PATH,
    DEFAULT_CORE_UPGRADE_SCRIPT_PATH, UPGRADE_CORE_OUTPUT_PATH,
};
use crate::common::forge::ForgeRunner;
use crate::common::logger;
use crate::common::output::write_output_if_requested;
use crate::common::paths;
use crate::common::wallets::Wallet;
use crate::common::SharedRunArgs;

// ── upgrade-governance (stages 0 + 1 + 2 on one fork) ─────────────────────

/// Run governance stages 0, 1, and 2 on the same anvil fork. Forge's
/// broadcast log is appended once per stage, so the emitted Safe bundle
/// contains all three governance calls and signers approve them as one
/// atomic Safe transaction.
///
/// Stage 2 (unpause migrations) used to run separately after the chain
/// upgrade. Bundling it here is safe because the unpause call doesn't read
/// any v31-only state at simulation time, and from the multisig side a
/// single bundle is easier to coordinate than two.
#[derive(Debug, Clone, Serialize, Deserialize, Parser)]
pub struct UpgradeGovernanceArgs {
    #[clap(flatten)]
    #[serde(flatten)]
    pub shared: SharedRunArgs,

    #[clap(flatten)]
    #[serde(flatten)]
    pub topology: crate::common::EcosystemArgs,

    /// Path(s) to TOML(s) carrying a top-level `[governance_calls]` table with
    /// hex-encoded `stage0_calls` / `stage1_calls` / `stage2_calls`. Typically
    /// the single merged ecosystem TOML written by `upgrade-prepare-all`
    /// (`<out>/ecosystem.toml`); legacy per-script TOMLs (one core + one per
    /// CTM) also work and may be passed multiple times. All stage-0 calls
    /// (across TOMLs in the order given) execute first, then all stage-1
    /// calls, then all stage-2 calls. Each `governanceExecuteCalls` invocation
    /// lands in the same Safe bundle since the governance owner signs every
    /// stage.
    #[clap(long, num_args = 1..)]
    pub governance_toml: Vec<PathBuf>,
}

#[derive(Serialize)]
struct UpgradeGovernanceOutput {
    stages: &'static str,
    governance_address: String,
}

pub async fn run_upgrade_governance(mut args: UpgradeGovernanceArgs) -> anyhow::Result<()> {
    // ── env preset auto-fills ────────────────────────────────────────
    let env_cfg = args.topology.env_config()?;
    if let Some(ref cfg) = env_cfg {
        let env_out_base = cfg.protocol_ops_out_dir();
        // Default --out to upgrade-envs/.../<env>/protocol-ops/governance
        if args.shared.out.is_none() {
            args.shared.out = Some(env_out_base.join("governance"));
        }
        // Auto-discover the merged ecosystem TOML from the prepare phase
        // output. `upgrade-prepare-all` writes a single `ecosystem.toml`
        // directly at `<env-out>/ecosystem.toml` (canonical tracked path)
        // whose top-level `[governance_calls]` table carries the merged
        // stage 0/1/2 calls (core + per-CTM + PUH/Guardians stage-0), so
        // we no longer need to merge multiple files at replay time.
        if args.governance_toml.is_empty() {
            let candidate = env_out_base.join("ecosystem.toml");
            if candidate.is_file() {
                logger::info(format!(
                    "Auto-discovered ecosystem TOML at {}",
                    candidate.display()
                ));
                args.governance_toml.push(candidate);
            }
        }
    }
    if args.governance_toml.is_empty() {
        anyhow::bail!(
            "no governance TOMLs supplied; pass --governance-toml or run with --env after a prepare phase"
        );
    }

    let bridgehub = args.topology.resolve()?;
    let mut runner = ForgeRunner::new(&args.shared)?;

    // Pick the replay shape based on env config:
    //   - legacy Governance: signer = Ownable owner EOA, helper =
    //     `governanceExecuteCalls` (scheduleTransparent + execute path).
    //   - PUH: signer = the handler itself (anvil impersonates), helper =
    //     `governanceExecuteCallsDirect` (forwards each call).
    let governance_kind = env_cfg
        .as_ref()
        .map(|cfg| cfg.governance_kind())
        .unwrap_or_default();
    let governance_addr =
        crate::common::l1_contracts::resolve_governance(&runner.rpc_url, bridgehub).await?;
    let sender = match governance_kind {
        crate::common::env_config::GovernanceKind::Legacy => {
            runner.prepare_governance_owner(bridgehub).await?
        }
        crate::common::env_config::GovernanceKind::Puh => {
            logger::info(format!(
                "Governance kind = puh; impersonating handler {:#x} directly (fork-only path)",
                governance_addr
            ));
            runner.prepare_sender(governance_addr).await?
        }
    };

    let contracts_path = paths::resolve_l1_contracts_path()?;
    let toml_refs: Vec<&Path> = args.governance_toml.iter().map(|p| p.as_path()).collect();

    let governance_address = replay_governance_stages(
        &mut runner,
        &sender,
        &contracts_path,
        bridgehub,
        toml_refs.as_slice(),
        governance_kind,
    )
    .await?;

    let out_payload = UpgradeGovernanceOutput {
        stages: "0,1,2",
        governance_address: format!("{:#x}", governance_address),
    };
    write_output_if_requested(
        "ecosystem.upgrade-governance",
        &args.shared,
        &runner,
        &serde_json::json!({}),
        &out_payload,
    )
    .await?;

    if let Some(ref out_dir) = args.shared.out {
        logger::outro(format!(
            "Governance stages 0+1+2 complete. Output written to: {}",
            out_dir.display()
        ));
    } else {
        logger::outro("Governance stages 0+1+2 complete.");
    }
    Ok(())
}

// ── governance replay (used by `run_upgrade_governance`) ──────────────────

#[derive(Debug, Deserialize)]
struct GovernanceCalls {
    stage0_calls: String,
    stage1_calls: String,
    stage2_calls: String,
}

#[derive(Debug, Clone, Deserialize)]
struct TestUpgradeCalls {
    test_create_chain: String,
    test_create_chain_caller: String,
    test_upgrade_chain: String,
    test_upgrade_chain_caller: String,
}

#[derive(Debug, Deserialize)]
struct EcosystemUpgradeOutput {
    governance_calls: GovernanceCalls,
}

/// Replay stage 0/1/2 governance calls from one or more prepared TOMLs.
///
/// All stage-0 calls (across the TOMLs in the order given) execute first,
/// then all stage-1, then all stage-2. Each `governanceExecuteCalls`
/// invocation is signed by `sender` (the governance owner) so they merge
/// into one governance Safe bundle. Returns the resolved governance contract
/// address for diagnostics.
pub async fn replay_governance_stages(
    runner: &mut ForgeRunner,
    sender: &Wallet,
    contracts_path: &Path,
    bridgehub: Address,
    governance_tomls: &[&Path],
    governance_kind: crate::common::env_config::GovernanceKind,
) -> anyhow::Result<Address> {
    if governance_tomls.is_empty() {
        anyhow::bail!("at least one --governance-toml must be provided");
    }
    let mut governance_addr = Address::ZERO;
    for stage in 0..=2u8 {
        for toml_path in governance_tomls {
            governance_addr = stage_governance_execute(
                runner,
                sender,
                contracts_path,
                toml_path,
                bridgehub,
                stage,
                governance_kind,
            )
            .await
            .with_context(|| format!("governance stage {stage} ({})", toml_path.display()))?;
        }
    }
    Ok(governance_addr)
}

pub(crate) fn read_governance_stage_calls(
    governance_toml: &Path,
    stage: u8,
) -> anyhow::Result<String> {
    let toml_content = fs::read_to_string(governance_toml).with_context(|| {
        format!(
            "Failed to read governance TOML: {}",
            governance_toml.display()
        )
    })?;
    let upgrade_output: EcosystemUpgradeOutput =
        toml::from_str(&toml_content).context("Failed to parse governance TOML")?;
    Ok(match stage {
        0 => upgrade_output.governance_calls.stage0_calls,
        1 => upgrade_output.governance_calls.stage1_calls,
        2 => upgrade_output.governance_calls.stage2_calls,
        _ => anyhow::bail!("Invalid stage: {}. Must be 0, 1, or 2", stage),
    })
}

async fn stage_governance_execute(
    runner: &mut ForgeRunner,
    sender: &Wallet,
    _contracts_path: &Path,
    governance_toml: &Path,
    bridgehub: Address,
    stage: u8,
    governance_kind: crate::common::env_config::GovernanceKind,
) -> anyhow::Result<Address> {
    let encoded_calls_hex = read_governance_stage_calls(governance_toml, stage)?;

    let governance_addr =
        crate::common::l1_contracts::resolve_governance(&runner.rpc_url, bridgehub)
            .await
            .context("Failed to auto-resolve governance address from bridgehub")?;
    logger::info(format!(
        "Governance (auto-resolved): {:#x}",
        governance_addr
    ));

    let encoded_calls = Bytes::from(
        hex::decode(encoded_calls_hex.trim_start_matches("0x"))
            .context("invalid governance calls hex")?,
    );
    let calldata = match governance_kind {
        crate::common::env_config::GovernanceKind::Legacy => {
            AdminFunctionsAbi::governanceExecuteCallsCall {
                _callsToExecute: encoded_calls,
                _governanceAddr: governance_addr,
            }
            .abi_encode()
        }
        crate::common::env_config::GovernanceKind::Puh => {
            AdminFunctionsAbi::governanceExecuteCallsDirectCall {
                _callsToExecute: encoded_calls,
                _governanceAddr: governance_addr,
            }
            .abi_encode()
        }
    };
    let script = runner
        .script_with_calldata(&ADMIN_FUNCTIONS_INVOCATION, calldata)
        .with_gas_limit(crate::common::forge::DEFAULT_SCRIPT_GAS_LIMIT)
        .with_wallet(sender);

    logger::step(format!("Running governance stage {}", stage));
    logger::info(format!("Governance address: {:#x}", governance_addr));

    runner
        .run(script)
        .with_context(|| format!("Failed to execute forge script for governance stage {stage}"))?;

    logger::success(format!("Governance stage {} completed", stage));
    Ok(governance_addr)
}

// ── upgrade-prepare-all (split-flow orchestrator) ──────────────────────────

/// Unified split-flow prepare. Runs the core script's `noGovernancePrepare` once
/// and the CTM script's `noGovernancePrepare` for the target `--ctm-proxy`, all on a
/// single anvil fork so deployer and operational admin broadcasts emit as one
/// prepare bundle set. The downstream `upgrade-governance` consumes the
/// per-step TOMLs (passed as `--governance-toml` once each).
#[derive(Debug, Clone, Serialize, Deserialize, Parser)]
pub struct UpgradePrepareAllArgs {
    #[clap(flatten)]
    #[serde(flatten)]
    pub shared: SharedRunArgs,

    #[clap(flatten)]
    #[serde(flatten)]
    pub topology: crate::common::EcosystemArgs,

    /// Deployer EOA — the address whose private key you'll later use to
    /// sign the deployer bundle via `ecosystem upgrade-broadcast --key`. The
    /// prepare phase doesn't need the key itself (it's all simulation), but
    /// it does need the address so the emitted Safe bundle's filename / the
    /// in-bundle tx `from` field match the eventual broadcaster. Always
    /// required: we intentionally do not fall back to the env's
    /// `owner_address` because on stage/mainnet that's the
    /// ProtocolUpgradeHandler contract, which isn't a signable EOA.
    #[clap(long)]
    pub deployer_address: Option<Address>,

    /// Target CTM to upgrade. Only a ZKsync OS CTM can be targeted on this
    /// release. It must have at least one registered chain so rollup-DA-manager
    /// auto-resolution works.
    #[clap(long = "ctm-proxy")]
    pub ctm_proxy: Option<Address>,

    #[clap(long)]
    pub create2_factory_salt: Option<B256>,

    #[clap(
        long,
        default_value = CURRENT_UPGRADE_LOCAL_INPUT_PATH
    )]
    pub upgrade_input_path: String,

    /// Override the core-prepare output TOML path (relative to l1-contracts
    /// root). Defaults to the canonical `script-out/upgrade-core.toml`.
    #[clap(long, default_value = UPGRADE_CORE_OUTPUT_PATH, hide = true)]
    pub core_output_path: String,

    /// Core upgrade script; historical releases must select their own script and input.
    #[clap(long, default_value = DEFAULT_CORE_UPGRADE_SCRIPT_PATH)]
    pub core_script_path: String,

    /// CTM upgrade script; historical releases must select their own script and input.
    #[clap(long, default_value = CTM_UPGRADE_V34_SCRIPT_PATH)]
    pub ctm_script_path: String,

    /// Path to a TOML file describing the CTM inputs (proxy + optional
    /// overrides). Mutually exclusive with the direct CTM flags
    /// (`--ctm-proxy`, `--bytecodes-supplier-address`,
    /// `--rollup-da-manager-address`). The file must contain exactly one CTM,
    /// and anything that is not a ZKsync OS CTM fails the prepare.
    ///
    /// Schema:
    /// ```toml
    /// [[ctm]]
    /// proxy = "0x..."
    /// bytecodes_supplier = "0x..."           # optional
    /// rollup_da_manager  = "0x..."           # optional
    /// ```
    #[clap(long, conflicts_with_all = [
        "ctm_proxy",
        "bytecodes_supplier_address",
        "rollup_da_manager_address",
    ])]
    pub ctm_config: Option<PathBuf>,

    /// Override the bytecodes supplier address. Auto-resolved from the CTM's
    /// `L1_BYTECODES_SUPPLIER()` getter when omitted.
    #[clap(long)]
    pub bytecodes_supplier_address: Option<Address>,

    /// Override the rollup DA manager address. Auto-resolved from a
    /// representative ZK chain on the CTM when omitted.
    #[clap(long)]
    pub rollup_da_manager_address: Option<Address>,

    /// Also redeploy the zk-governance set (ProtocolUpgradeHandler impl,
    /// Guardians, SecurityCouncil, EmergencyUpgradeBoard) from the sibling
    /// `zk-governance` checkout and fold the four calls that wire it into the
    /// live PUH proxy into stage 0.
    ///
    /// Off by default, and deliberately not implied by `governance_kind =
    /// "puh"`: swapping the governance set is release-specific work that v31
    /// happened to carry (its CREATE2 salt seed is `b"v31:gov"`), not a step
    /// every protocol upgrade wants. A release that only moves the protocol
    /// version must leave the live handler alone. Requires a PUH-governed env.
    #[clap(long, default_value_t = false)]
    pub redeploy_zk_governance: bool,

    /// Prepare an upgrade that only replaces the ZKsync OS verifier (a new VK; facets, L2 and
    /// governance untouched) instead of the release: `ZKsyncOSVerifierOnlyUpgrade` with
    /// `upgrade-envs/<--upgrade>/<--env>.toml` as its input, which also carries the salt, and
    /// `upgrade-envs/permanent-values/<--env>.toml` for the env's `governance_kind`. Writes
    /// `upgrade-envs/<--upgrade>/output/<--env>/ecosystem.toml`. What `upgrade.toml`'s
    /// `verifier_only = true` runs.
    #[clap(
        long,
        requires_all = ["upgrade", "env"],
        conflicts_with_all = ["ctm_config", "create2_factory_salt", "redeploy_zk_governance"]
    )]
    #[serde(default)]
    pub verifier_only: bool,

    /// With `--verifier-only`: the upgrade directory under `upgrade-envs/`.
    #[clap(long, requires = "verifier_only")]
    #[serde(default)]
    pub upgrade: Option<String>,
}

#[derive(Debug, Deserialize)]
struct CtmConfigFile {
    #[serde(rename = "ctm", default)]
    ctms: Vec<CtmConfigEntry>,
}

#[derive(Debug, Deserialize)]
struct CtmConfigEntry {
    proxy: Address,
    #[serde(default)]
    bytecodes_supplier: Option<Address>,
    #[serde(default)]
    rollup_da_manager: Option<Address>,
}

#[derive(Serialize)]
struct UpgradePrepareAllOutput {
    core_governance_toml: String,
    ctm_governance_tomls: Vec<CtmGovernanceTomlEntry>,
    /// Merged ecosystem TOML written to `<env-out>/ecosystem.toml`, when
    /// `--out` is set. Contains top-level `[governance_calls]` (merged stage
    /// 0/1/2 hex), `[core]` (the CTM-agnostic core prepare output), and one
    /// `[ctms.zksync_os]` table carrying the CTM diamond cut +
    /// contracts config (this release only upgrades ZKsyncOS CTMs). Downstream
    /// `upgrade-governance --env <env>` and `verify-upgrade` both consume this
    /// single file.
    #[serde(skip_serializing_if = "Option::is_none")]
    merged_ecosystem_toml: Option<String>,
    puh_proxy: String,
    new_puh_impl: String,
    new_guardians: String,
    new_security_council: String,
    new_emergency_upgrade_board: String,
    puh_proxy_admin: String,
}

#[derive(Serialize)]
struct CtmGovernanceTomlEntry {
    ctm_proxy: String,
    governance_toml: String,
}

// ── ecosystem list-ctms ──────────────────────────────────────────────────

/// Enumerate every CTM registered on the supplied Bridgehub and print a
/// starter `--ctm-config` TOML. Used to discover the Atlas (ZKsyncOS) CTM
/// address on stage/testnet/mainnet without manual `cast call` chasing.
#[derive(Debug, Clone, Serialize, Deserialize, Parser)]
pub struct ListCtmsArgs {
    #[clap(flatten)]
    #[serde(flatten)]
    pub topology: crate::common::EcosystemArgs,

    /// L1 RPC URL to query.
    #[clap(long, default_value = "http://localhost:8545")]
    pub l1_rpc_url: String,

    /// Optional path to write the starter TOML to. When omitted, the TOML
    /// is printed to stdout.
    #[clap(long)]
    pub out: Option<PathBuf>,
}

pub async fn run_list_ctms(args: ListCtmsArgs) -> anyhow::Result<()> {
    let bridgehub = args.topology.resolve()?;
    let ctms = crate::common::l1_contracts::discover_all_ctms(&args.l1_rpc_url, bridgehub)
        .await
        .context("Failed to discover CTMs from bridgehub")?;
    if ctms.is_empty() {
        anyhow::bail!("Bridgehub {bridgehub:#x} has no registered chains, so no CTMs to list");
    }

    let mut out = String::new();
    out.push_str("# Generated by `protocol-ops ecosystem list-ctms`.\n");
    out.push_str(&format!("# Bridgehub: {bridgehub:#x}\n"));
    out.push_str(&format!("# L1 RPC:    {}\n", args.l1_rpc_url));
    out.push_str("#\n");
    out.push_str(
        "# `bytecodes_supplier` and `rollup_da_manager` are commented out so the\n\
         # prepare flow auto-resolves them from the CTM's on-chain getters.\n",
    );
    for (proxy, witness_chain) in &ctms {
        out.push_str("\n[[ctm]]\n");
        out.push_str(&format!(
            "# witness chain (any chain registered on this CTM): {witness_chain}\n"
        ));
        out.push_str(&format!("proxy = \"{proxy:#x}\"\n"));
        out.push_str("# bytecodes_supplier = \"0x...\"\n");
        out.push_str("# rollup_da_manager  = \"0x...\"\n");
    }

    if let Some(path) = &args.out {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        fs::write(path, &out)
            .with_context(|| format!("Failed to write CTM config TOML to {}", path.display()))?;
        logger::success(format!("CTM config TOML written to: {}", path.display()));
    } else {
        // Print directly so a caller can `> ctm-config.toml` it.
        print!("{}", out);
    }
    Ok(())
}

/// The `--env` preset for `upgrade-prepare-all`, from the release dir `--upgrade-env-dir` selects (the current
/// release's by default). That dir is the only release selector: an explicit `--upgrade-input-path` must sit in
/// it, so the input, the CREATE2 salts and the output dir always belong to the same release.
fn prepare_env_config(args: &UpgradePrepareAllArgs) -> anyhow::Result<Option<EnvConfig>> {
    let Some(cfg) = args.topology.env_config()? else {
        return Ok(None);
    };
    if args.upgrade_input_path != CURRENT_UPGRADE_LOCAL_INPUT_PATH {
        let input_dir = paths::resolve_l1_contracts_path()?
            .join(args.upgrade_input_path.trim_start_matches('/'))
            .parent()
            .map(Path::to_path_buf)
            .context("--upgrade-input-path has no parent directory")?;
        let env_dir = cfg
            .upgrade_input_path
            .parent()
            .context("env input has no parent directory")?;
        anyhow::ensure!(
            input_dir == env_dir,
            "--upgrade-input-path {} is not in the release dir {} that --env {} reads its salts and owner from; \
             select that release with --upgrade-env-dir instead",
            args.upgrade_input_path,
            env_dir.display(),
            cfg.env
        );
    }
    Ok(Some(cfg))
}

/// The env's upgrade input (`/<release dir>/<env>.toml`, relative to `l1-contracts/`) from the release dir
/// `cfg` was loaded from, so the input, the salts and the output dir belong to the same release.
///
/// Fails closed on a missing file rather than keeping the CLI default. The default is the *local* input, so a
/// silent fallback would hand a real environment local's values for the keys the input does supply —
/// `era_chain_id` and `governance_upgrade_timer_initial_delay`. Failing here also catches a mistyped `--env`.
fn per_env_upgrade_input(cfg: &EnvConfig) -> anyhow::Result<String> {
    let per_env_abs = &cfg.upgrade_input_path;
    anyhow::ensure!(
        per_env_abs.exists(),
        "no upgrade input for --env {} at {}. Add it — an empty file is fine if the environment needs \
         nothing from the input — because this command will not fall back to the local default, which \
         would silently give this environment local's `era_chain_id` and \
         `governance_upgrade_timer_initial_delay`.",
        cfg.env,
        per_env_abs.display()
    );
    let relative = per_env_abs
        .strip_prefix(paths::resolve_l1_contracts_path()?)
        .with_context(|| format!("{} is outside l1-contracts", per_env_abs.display()))?;
    Ok(format!("/{}", relative.display()))
}

pub async fn run_upgrade_prepare_all(mut args: UpgradePrepareAllArgs) -> anyhow::Result<()> {
    if args.verifier_only {
        return run_verifier_only_prepare(&args).await;
    }
    // ── env preset auto-fills ────────────────────────────────────────
    let env_cfg = prepare_env_config(&args)?;
    if let Some(ref cfg) = env_cfg {
        // Default --out to the environment preset's protocol-ops preparation directory.
        if args.shared.out.is_none() {
            args.shared.out = Some(cfg.protocol_ops_out_dir().join("prepare"));
        }
        // Note: we intentionally do *not* default `--deployer-address` from
        // the env's `owner_address`. On stage / mainnet the env's
        // `owner_address` is the ProtocolUpgradeHandler (a contract owned by
        // governance) — it's the *semantic* owner of the ecosystem, not the
        // EOA that signs deployment txs. Using it as the broadcaster only
        // works on a fork via `anvil_impersonateAccount`; on a real chain
        // nobody can sign as that contract. The caller must pass
        // `--deployer-address <real-EOA>` (or derive it from the broadcast
        // signer's private key — use `cast wallet address`).
        // Resolve --upgrade-input-path from --env, unless the caller passed one explicitly
        // (see `per_env_upgrade_input`).
        if args.upgrade_input_path == CURRENT_UPGRADE_LOCAL_INPUT_PATH {
            let per_env_rel = per_env_upgrade_input(cfg)?;
            logger::info(format!("Using per-env upgrade input: {per_env_rel}"));
            args.upgrade_input_path = per_env_rel;
        }
    }
    // Auto-fill the CREATE2 salt from the per-version upgrade input
    // (`<current upgrade-env dir>/<env>.toml [contracts]
    // create2_factory_salt`). Recording the salt in version control makes
    // re-prepares reproducible (same addresses every run regardless of who
    // runs it), so deployer-bundle broadcasts can land at addresses that
    // match a later re-prepare's references. Caller can still override
    // with explicit `--create2-factory-salt`.
    if args.create2_factory_salt.is_none() {
        if let Some(cfg) = env_cfg.as_ref() {
            if let Some(salt) = cfg.create2_factory_salt_for_upgrade()? {
                logger::info(format!(
                    "Using create2_factory_salt from {}: {salt:#x}",
                    cfg.upgrade_input_path.display(),
                ));
                args.create2_factory_salt = Some(salt);
            }
        }
    }

    // Plumb the per-regen legacy-Gov ceremony salt down to every forge
    // script the prepare flow spawns. `Utils.executeCalls` / `executeUpgrade`
    // read this via `vm.envOr("LEGACY_GOV_SALT", bytes32(0))`. Child
    // processes inherit env vars from this process, so a single `set_var`
    // here covers every script in the pipeline.
    if let Some(cfg) = env_cfg.as_ref() {
        if let Some(salt) = cfg.v31_legacy_gov_salt()? {
            logger::info(format!(
                "Using legacy_gov_salt from {}: {salt:#x}",
                cfg.upgrade_input_path.display(),
            ));
            std::env::set_var("LEGACY_GOV_SALT", format!("{salt:#x}"));
        }
    }

    let deployer_address = args.deployer_address.ok_or_else(|| {
        anyhow::anyhow!(
            "--deployer-address is required. Pass an EOA whose private key you control \
             (e.g. derive it with `cast wallet address --private-key $(cat ~/.test_pk)`); \
             we no longer auto-fall back to the env's `owner_address` because that is the \
             ecosystem's governance contract on stage/mainnet — not a signable EOA."
        )
    })?;

    // ── CTM list resolution ─────────────────────────────────────────
    let ctms = if let Some(cfg_path) = &args.ctm_config {
        load_ctm_config(cfg_path)?
    } else if let Some(proxy) = args.ctm_proxy {
        vec![CtmInputs {
            proxy,
            bytecodes_supplier: args.bytecodes_supplier_address,
            rollup_da_manager: args.rollup_da_manager_address,
        }]
    } else if let Some(ref cfg) = env_cfg {
        let entries = cfg.ctms();
        if entries.is_empty() {
            anyhow::bail!(
                "permanent-values/{}.toml has no [[ctm_contracts.ctms]] entries — fill them in or pass --ctm-config / --ctm-proxy explicitly",
                cfg.env
            );
        }
        let zero = Address::ZERO;
        for (i, e) in entries.iter().enumerate() {
            if e.bytecodes_supplier == Some(zero) {
                anyhow::bail!(
                    "permanent-values/{}.toml [[ctm_contracts.ctms]][{}] proxy={:#x}: bytecodes_supplier still 0x0 (TODO marker) — fill it in",
                    cfg.env,
                    i,
                    e.proxy
                );
            }
        }
        let ctms = entries
            .iter()
            .map(|e| CtmInputs {
                proxy: e.proxy,
                bytecodes_supplier: e.bytecodes_supplier,
                rollup_da_manager: e.rollup_da_manager,
            })
            .collect::<Vec<_>>();
        ctms
    } else {
        anyhow::bail!(
            "either --ctm-config, --ctm-proxy, or --env <name> (with [[ctm_contracts.ctms]] in permanent-values) must be provided"
        );
    };
    if ctms.len() != 1 {
        anyhow::bail!(
            "this release prepares exactly one ZKsync OS CTM; received {} entries",
            ctms.len()
        );
    }

    let bridgehub = args.topology.resolve()?;
    let zk_token_asset_id = match env_cfg.as_ref() {
        Some(cfg) => cfg.zk_token_asset_id().ok_or_else(|| {
            anyhow::anyhow!(
                "permanent-values/{}.toml is missing top-level `zk_token_asset_id`; \
                 named envs must define it explicitly because there is no canonical network-wide value",
                cfg.env
            )
        })?,
        None => crate::types::L1Network::from_l1_rpc(&args.shared.l1_rpc_url)?
            .zk_token_asset_id()?,
    };
    // Declared per environment: true everywhere except mainnet. Required rather than defaulted —
    // guessing it wrong installs a verifier that accepts unproven batches.
    let testnet_verifier = match env_cfg.as_ref() {
        Some(cfg) => cfg.testnet_verifier().ok_or_else(|| {
            anyhow::anyhow!(
                "permanent-values/{}.toml is missing top-level `testnet_verifier`; it must be \
                 declared explicitly (true for every env except mainnet)",
                cfg.env
            )
        })?,
        None => {
            logger::info(
                "No --env given: assuming a local/anvil ecosystem and the testnet verifier"
                    .to_string(),
            );
            true
        }
    };

    let mut runner = ForgeRunner::new(&args.shared)?;
    let deployer = runner.prepare_sender(deployer_address).await?;

    let contracts_path = paths::resolve_l1_contracts_path()?;

    let create2_factory_salt_per_ctm = match env_cfg.as_ref() {
        Some(cfg) => {
            let map = cfg.create2_factory_salt_for_upgrade_per_ctm()?;
            if map.is_empty() {
                None
            } else {
                logger::info(format!(
                    "Using {} per-CTM create2 salts from {}",
                    map.len(),
                    cfg.upgrade_input_path.display()
                ));
                Some(map)
            }
        }
        None => None,
    };

    let inputs = PrepareInputs {
        ctms,
        create2_factory_salt: args.create2_factory_salt,
        create2_factory_salt_per_ctm,
        upgrade_input_path: args.upgrade_input_path.clone(),
        core_output_path: args.core_output_path.clone(),
        core_script_path: args.core_script_path.clone(),
        ctm_script_path: args.ctm_script_path.clone(),
        zk_token_asset_id,
        testnet_verifier,
    };
    let proxies: Vec<crate::common::env_config::OwnableProxyEntry> = env_cfg
        .as_ref()
        .map(|cfg| cfg.ownable_proxies().to_vec())
        .unwrap_or_default();
    let full = UpgradeFull::new(UpgradeInner::new(&contracts_path, bridgehub))
        .with_ownable_proxies(proxies);
    let prepared = full.prepare(&mut runner, &deployer, &inputs).await?;

    // `ensureCtmsAndProxyAdminsOwnedByGovernanceWithWraps` wrote one
    // `acceptOwnership()` Call per Ownable2Step CTM whose pendingOwner is PUH.
    // Those calls must execute as PUH via the governance ceremony — folded
    // into stage 0 below, alongside the PUH/Guardians redeploy calls.
    let pre_gov_accept_calls = read_pre_governance_accept_ownership_calls(&contracts_path)?;

    // Phase 1b on the same fork: redeploy ProtocolUpgradeHandler + Guardians
    // and capture the stage-0 governance calls that wire them into the live
    // PUH proxy. Only meaningful on PUH-governed envs (stage / mainnet) —
    // legacy-Governance envs (e.g. testnet's internal `0xc4fd…` bridgehub
    // owned by ZKsync `Governance.sol`) don't have a PUH to redeploy, so we
    // skip this step entirely and the merged ecosystem.toml carries only
    // the core + per-CTM calls.
    let governance_kind = env_cfg
        .as_ref()
        .map(|c| c.governance_kind())
        .unwrap_or_default();
    let is_puh_governed = governance_kind == crate::common::env_config::GovernanceKind::Puh;
    // Every prepared CTM is ZKsync OS (prepare rejects anything else); the first
    // one in input order is the representative passed to the PUH redeploy.
    let zksync_os_ctm_proxy = prepared.ctm_tomls.first().map(|e| e.proxy);
    anyhow::ensure!(
        !args.redeploy_zk_governance || is_puh_governed,
        "--redeploy-zk-governance requires a PUH-governed environment"
    );
    let puh_outcome = if args.redeploy_zk_governance {
        let mut puh_inputs =
            crate::commands::ecosystem::zk_governance::ZkGovernanceInputs::from_env(
                env_cfg.as_ref(),
                bridgehub,
            );
        puh_inputs.zksync_os_ctm = zksync_os_ctm_proxy;
        Some(
            crate::commands::ecosystem::zk_governance::deploy_puh_guardians(
                &mut runner,
                &deployer,
                &puh_inputs,
            )
            .await
            .context("PUH/Guardians redeploy step")?,
        )
    } else if is_puh_governed {
        logger::info(
            "Skipping PUH/Guardians redeploy: this release does not ship a new zk-governance \
             set, so the live ProtocolUpgradeHandler is left as-is. Pass \
             --redeploy-zk-governance to include it.",
        );
        None
    } else {
        logger::info(
            "Skipping PUH/Guardians redeploy (governance_kind != \"puh\" — env uses legacy Governance.sol)",
        );
        None
    };

    // Merge core + per-CTM governance calls + (when present) the in-memory
    // PUH/Guardians stage-0 calls into a single `<env-out>/ecosystem.toml`. The Solidity
    // scripts each emit their own toml under `script-out/` (forge
    // requirement), but downstream (PUVT + governance replay) only consumes
    // the merged file.
    // Write the merged TOML straight to the canonical tracked path
    // (`<env-out>/ecosystem.toml`) — that's the file reviewers diff and the
    // path every downstream consumer (PUVT, simulator emitter, fork tests)
    // reads from. The `prepare/` subtree under `--out` keeps the per-bundle
    // intermediates (safe.json + manifest.json + executed.json) which stay
    // untracked.
    let merged_ecosystem = if let Some(out_dir) = args.shared.out.clone() {
        let canonical_dir = out_dir.parent().ok_or_else(|| {
            anyhow::anyhow!(
                "--out ({}) has no parent directory; cannot derive canonical ecosystem.toml path",
                out_dir.display()
            )
        })?;
        let merged_path = canonical_dir.join("ecosystem.toml");
        let mut extra_stage0: Vec<crate::common::governance_calls::GovernanceCall> = puh_outcome
            .as_ref()
            .map(|o| o.stage0_calls.clone())
            .unwrap_or_default();
        extra_stage0.extend(pre_gov_accept_calls.iter().cloned());
        write_merged_ecosystem_toml(
            &prepared.core_toml,
            &prepared.ctm_tomls,
            &extra_stage0,
            puh_outcome.as_ref(),
            inputs.zk_token_asset_id,
            &merged_path,
        )?;
        logger::info(format!(
            "Wrote merged ecosystem.toml → {}",
            merged_path.display()
        ));
        let extra_verification_logs_path = canonical_dir.join("extra-verification-logs.txt");
        runner.write_extra_verification_logs(&extra_verification_logs_path)?;
        logger::info(format!(
            "Wrote extra verification logs → {}",
            extra_verification_logs_path.display()
        ));
        Some(merged_path)
    } else {
        None
    };

    let ctm_governance_tomls: Vec<CtmGovernanceTomlEntry> = prepared
        .ctm_tomls
        .iter()
        .map(|entry| CtmGovernanceTomlEntry {
            ctm_proxy: format!("{:#x}", entry.proxy),
            governance_toml: entry.toml.display().to_string(),
        })
        .collect();

    let out_payload = UpgradePrepareAllOutput {
        core_governance_toml: prepared.core_toml.display().to_string(),
        ctm_governance_tomls,
        merged_ecosystem_toml: merged_ecosystem.as_ref().map(|p| p.display().to_string()),
        puh_proxy: puh_outcome
            .as_ref()
            .map(|o| format!("{:#x}", o.puh_proxy))
            .unwrap_or_default(),
        new_puh_impl: puh_outcome
            .as_ref()
            .map(|o| format!("{:#x}", o.new_puh_impl))
            .unwrap_or_default(),
        new_guardians: puh_outcome
            .as_ref()
            .map(|o| format!("{:#x}", o.new_guardians))
            .unwrap_or_default(),
        new_security_council: puh_outcome
            .as_ref()
            .map(|o| format!("{:#x}", o.new_security_council))
            .unwrap_or_default(),
        new_emergency_upgrade_board: puh_outcome
            .as_ref()
            .map(|o| format!("{:#x}", o.new_emergency_upgrade_board))
            .unwrap_or_default(),
        puh_proxy_admin: puh_outcome
            .as_ref()
            .map(|o| format!("{:#x}", o.proxy_admin))
            .unwrap_or_default(),
    };
    write_output_if_requested(
        "ecosystem.upgrade-prepare-all",
        &args.shared,
        &runner,
        &serde_json::json!({}),
        &out_payload,
    )
    .await?;

    logger::success("upgrade-prepare-all completed");
    Ok(())
}

/// `upgrade-prepare-all --verifier-only`: the verifier-only prepare script on the fork, as a dry
/// run. Its deployments are the deployer's bundle under `--out` (default
/// `upgrade-envs/<upgrade>/output/<env>/prepare/`), packed like the release's.
async fn run_verifier_only_prepare(args: &UpgradePrepareAllArgs) -> anyhow::Result<()> {
    let upgrade = args
        .upgrade
        .as_deref()
        .ok_or_else(|| anyhow::anyhow!("--verifier-only needs --upgrade"))?;
    crate::common::upgrade_descriptor::ensure_verifier_only_script(upgrade)?;
    let env = args
        .topology
        .env
        .as_deref()
        .ok_or_else(|| anyhow::anyhow!("--verifier-only needs --env"))?;
    let deployer = args
        .deployer_address
        .ok_or_else(|| anyhow::anyhow!("--deployer-address is required"))?;
    let input = crate::common::upgrade_descriptor::verifier_only_input(upgrade, env)?;
    anyhow::ensure!(
        input.is_file(),
        "no verifier-only input for --env {env} at {}",
        input.display()
    );
    let output_dir = crate::common::env_config::protocol_ops_out_dir(upgrade, env)?;
    let out = args
        .shared
        .out
        .clone()
        .unwrap_or_else(|| output_dir.join("prepare"));
    let script = crate::common::upgrade_descriptor::verifier_only_prepare(upgrade)?;
    run_forge_script_prepare(
        upgrade,
        &script,
        env,
        &args.shared.l1_rpc_url,
        deployer,
        &out,
        &output_dir.join("extra-verification-logs.txt"),
    )
    .await?;
    let ecosystem_toml = output_dir.join("ecosystem.toml");
    anyhow::ensure!(
        ecosystem_toml.is_file(),
        "{} did not write {}",
        script.script,
        ecosystem_toml.display()
    );
    logger::success(format!(
        "upgrade-prepare-all --verifier-only completed: {}",
        ecosystem_toml.display()
    ));
    Ok(())
}

/// Read each per-script governance TOML and write a single merged TOML
/// containing all stage 0/1/2 calls in source-order (core first, then CTMs
/// in the order they were prepared). `extra_stage0` is appended to stage 0 after the
/// file-sourced calls — used for the PUH/Guardians redeploy calls emitted
/// in-memory by [`puh_guardians::deploy_puh_guardians`].
/// Merge the core + per-CTM prepare TOMLs (plus optional in-memory PUH
/// stage-0 calls) into a single ecosystem TOML at `dst`. Shape:
///
/// ```toml
/// [governance_calls]              # merged stage 0/1/2 hex across all sources
/// stage0_calls = "0x..."
/// stage1_calls = "0x..."
/// stage2_calls = "0x..."
///
/// [test_upgrade_calls]            # optional: copied from CTM prepare output
/// test_create_chain_zkos = "0x..."
/// test_create_chain_zkos_caller = "0x..."
/// test_upgrade_chain_zkos = "0x..."
/// test_upgrade_chain_zkos_caller = "0x..."
///
/// [core]                          # whole core TOML minus its [governance_calls]
/// ...
///
/// [ctms.zksync_os]                # whole CTM TOML minus its [governance_calls];
/// ...                             # one section per ZKsyncOS CTM.
/// ...
///
/// [zk_governance]                 # only when the PUH governance set was redeployed
/// new_puh_impl = "0x..."
/// new_guardians = "0x..."
/// new_security_council = "0x..."
/// new_emergency_upgrade_board = "0x..."
/// ```
fn write_merged_ecosystem_toml(
    core_toml: &Path,
    ctm_entries: &[crate::commands::ecosystem::upgrade_inner::CtmPrepareEntry],
    extra_stage0: &[crate::common::governance_calls::GovernanceCall],
    zk_governance: Option<&crate::commands::ecosystem::zk_governance::ZkGovernanceOutcome>,
    _zk_token_asset_id: B256,
    dst: &Path,
) -> anyhow::Result<()> {
    use crate::common::governance_calls::{empty_calls_hex, encode_calls, merge_call_array_hex};
    use toml::value::{Table, Value};

    if let Some(parent) = dst.parent() {
        fs::create_dir_all(parent)?;
    }

    // Read each source as a generic TOML table; pop [governance_calls] (always
    // present) and optional [test_upgrade_calls] out so governance can be
    // merged at top level and test calls can be lifted to top-level
    // `ecosystem.toml`.
    fn load_and_split(
        path: &Path,
    ) -> anyhow::Result<(Table, GovernanceCalls, Option<TestUpgradeCalls>)> {
        let raw = fs::read_to_string(path).with_context(|| format!("read {}", path.display()))?;
        let mut value: Table =
            toml::from_str(&raw).with_context(|| format!("parse {}", path.display()))?;
        let gov = value
            .remove("governance_calls")
            .with_context(|| format!("missing [governance_calls] in {}", path.display()))?;
        let gov: GovernanceCalls = gov
            .try_into()
            .with_context(|| format!("invalid [governance_calls] in {}", path.display()))?;

        let test = value
            .remove("test_upgrade_calls")
            .map(|v| {
                v.try_into()
                    .with_context(|| format!("invalid [test_upgrade_calls] in {}", path.display()))
            })
            .transpose()?;

        Ok((value, gov, test))
    }

    let (mut core_body, core_gov, _core_test_calls) = load_and_split(core_toml)?;
    let misc_body = match core_body.remove("misc") {
        Some(Value::Table(table)) => Some(table),
        Some(other) => anyhow::bail!(
            "[misc] in {} must be a table (got {})",
            core_toml.display(),
            other.type_str()
        ),
        None => None,
    };

    let mut ctms_table: Table = Table::new();
    let mut stage0: Vec<String> = vec![core_gov.stage0_calls];
    let mut stage1: Vec<String> = vec![core_gov.stage1_calls];
    let mut stage2: Vec<String> = vec![core_gov.stage2_calls];
    let mut zksync_os_test_calls: Option<TestUpgradeCalls> = None;

    // `UpgradeInner::prepare` rejects any non-ZKsync-OS CTM, so every CTM that
    // reaches the merge is ZKsync OS. The merge keys per-CTM sections by the fixed
    // `zksync_os` label, so two CTMs in one upgrade collide here.
    for entry in ctm_entries {
        let (body, gov, test_calls) = load_and_split(&entry.toml)?;
        let label = "zksync_os";
        if ctms_table.contains_key(label) {
            anyhow::bail!(
                "duplicate CTM section `{label}`: a single upgrade merges at most one ZKsyncOS CTM"
            );
        }
        ctms_table.insert(label.to_string(), Value::Table(body));
        stage0.push(gov.stage0_calls);
        stage1.push(gov.stage1_calls);
        stage2.push(gov.stage2_calls);

        if let Some(test_calls) = test_calls {
            zksync_os_test_calls = Some(test_calls);
        }
    }

    if !extra_stage0.is_empty() {
        stage0.push(format!("0x{}", hex::encode(encode_calls(extra_stage0))));
    }

    let merge = |chunks: &[String]| -> anyhow::Result<String> {
        if chunks.is_empty() {
            Ok(empty_calls_hex())
        } else {
            merge_call_array_hex(&chunks.iter().map(String::as_str).collect::<Vec<_>>())
        }
    };
    let s0 = merge(&stage0)?;
    let s1 = merge(&stage1)?;
    let s2 = merge(&stage2)?;

    let mut governance_calls_table = Table::new();
    governance_calls_table.insert("stage0_calls".into(), Value::String(s0));
    governance_calls_table.insert("stage1_calls".into(), Value::String(s1));
    governance_calls_table.insert("stage2_calls".into(), Value::String(s2));

    // Build the document with [governance_calls] first, then optional
    // [test_upgrade_calls], then [core], [ctms.*], optional [zk_governance],
    // and [misc] last. `toml::to_string` orders keys as inserted.
    let mut doc = Table::new();
    doc.insert(
        "governance_calls".into(),
        Value::Table(governance_calls_table),
    );
    if let Some(test_calls) = zksync_os_test_calls {
        let mut test_table = Table::new();
        test_table.insert(
            "test_create_chain_zkos".into(),
            Value::String(test_calls.test_create_chain),
        );
        test_table.insert(
            "test_create_chain_zkos_caller".into(),
            Value::String(test_calls.test_create_chain_caller),
        );
        test_table.insert(
            "test_upgrade_chain_zkos".into(),
            Value::String(test_calls.test_upgrade_chain),
        );
        test_table.insert(
            "test_upgrade_chain_zkos_caller".into(),
            Value::String(test_calls.test_upgrade_chain_caller),
        );
        doc.insert("test_upgrade_calls".into(), Value::Table(test_table));
    }
    doc.insert("core".into(), Value::Table(core_body));
    doc.insert("ctms".into(), Value::Table(ctms_table));
    if let Some(zk_governance) = zk_governance {
        let mut table = Table::new();
        table.insert(
            "new_puh_impl".into(),
            Value::String(format!("{:#x}", zk_governance.new_puh_impl)),
        );
        table.insert(
            "new_guardians".into(),
            Value::String(format!("{:#x}", zk_governance.new_guardians)),
        );
        table.insert(
            "new_security_council".into(),
            Value::String(format!("{:#x}", zk_governance.new_security_council)),
        );
        table.insert(
            "new_emergency_upgrade_board".into(),
            Value::String(format!("{:#x}", zk_governance.new_emergency_upgrade_board)),
        );
        doc.insert("zk_governance".into(), Value::Table(table));
    }
    if let Some(body) = misc_body {
        doc.insert("misc".into(), Value::Table(body));
    }

    let body = format!(
        "# Auto-generated by `protocol-ops ecosystem upgrade-prepare-all`.\n\
         # Merged ecosystem upgrade artifact: top-level [governance_calls] holds\n\
         # the combined stage 0/1/2 hex from {} prepare TOML(s). Optional\n\
         # [test_upgrade_calls] is copied from the per-CTM prepare output under\n\
         # `*_zkos` keys. [core] mirrors the\n\
         # core prepare output (minus its own [governance_calls]); [ctms.zksync_os]\n\
         # mirrors the ZKsyncOS CTM prepare output\n\
         # for downstream verification. [misc] carries shared metadata used\n\
         # by verification. When [zk_governance] is present, it names\n\
         # the zk-governance contracts deployed in stage 0 and used by PUVT for\n\
         # CREATE2 provenance checks.\n\n{}",
        1 + ctm_entries.len(),
        toml::to_string(&doc).context("serialize merged ecosystem TOML")?
    );
    fs::write(dst, body)
        .with_context(|| format!("Failed to write merged ecosystem TOML: {}", dst.display()))?;
    logger::info(format!(
        "Merged ecosystem TOML written to: {}",
        dst.display()
    ));
    Ok(())
}

/// Read the `acceptOwnership()` Call list written by
/// `AdminFunctions.ensureCtmsAndProxyAdminsOwnedByGovernanceWithWraps`
/// (in `<l1-contracts>/script-out/pre-governance-accept-ownerships.toml`):
/// one per CTM, and one per CTM ValidatorTimelock, whose `pendingOwner` is
/// governance after the prepare pre-step.
/// Returns an empty vector when the file doesn't exist (e.g. a prior regen
/// without this step) — the merge step then has nothing to fold and the
/// behavior matches the pre-refactor "no extra stage-0 calls" path.
pub(super) fn read_pre_governance_accept_ownership_calls(
    contracts_path: &Path,
) -> anyhow::Result<Vec<crate::common::governance_calls::GovernanceCall>> {
    let path = contracts_path
        .join("script-out")
        .join("pre-governance-accept-ownerships.toml");
    if !path.exists() {
        return Ok(Vec::new());
    }
    let raw = fs::read_to_string(&path).with_context(|| format!("read {}", path.display()))?;
    let parsed: toml::Table =
        toml::from_str(&raw).with_context(|| format!("parse {}", path.display()))?;
    // foundry's `vm.serializeBytes(objectKey, valueKey, value)` + `vm.writeToml(_, path)`
    // emits `valueKey = "0x..."` at the root of the TOML — the `objectKey`
    // is just the serialization identifier, not a nested table. So the
    // file's top-level key is `calls`, not `pre_governance_accept_ownerships.calls`.
    let hex_str = parsed
        .get("calls")
        .and_then(|v| v.as_str())
        .with_context(|| format!("missing calls in {}", path.display()))?;
    crate::common::governance_calls::decode_calls(hex_str).with_context(|| {
        format!(
            "decode pre_governance_accept_ownerships.calls from {}",
            path.display()
        )
    })
}

/// Read the multi-CTM config TOML and return per-CTM inputs. This release
/// only upgrades ZKsyncOS CTMs; prepare fails on anything else.
fn load_ctm_config(path: &Path) -> anyhow::Result<Vec<CtmInputs>> {
    let content = fs::read_to_string(path)
        .with_context(|| format!("Failed to read CTM config TOML: {}", path.display()))?;
    let parsed: CtmConfigFile = toml::from_str(&content)
        .with_context(|| format!("Failed to parse CTM config TOML: {}", path.display()))?;

    if parsed.ctms.is_empty() {
        anyhow::bail!(
            "CTM config TOML has no `[[ctm]]` entries: {}",
            path.display()
        );
    }

    let ctms: Vec<CtmInputs> = parsed
        .ctms
        .into_iter()
        .map(|e| CtmInputs {
            proxy: e.proxy,
            bytecodes_supplier: e.bytecodes_supplier,
            rollup_da_manager: e.rollup_da_manager,
        })
        .collect();

    Ok(ctms)
}

// ─── forge-script upgrades ───────────────────────────────────────────────────────

/// Prepare a `forge-script` upgrade (see `upgrade_descriptor`): run its entry point on
/// `l1_rpc_url` as `deployer` and write the deployer's transactions as Safe bundles plus
/// `manifest.json` under `out` — the packaging `upgrade-prepare-all` uses, so the deploy
/// bundle, its replay and its broadcast are shared with the `prepare-all` flow. The
/// `forge verify-contract` lines the script logs for its deployments go to
/// `verification_logs`, which the deploy bundle carries for the Etherscan step.
///
/// The script runs as a dry run: forge records the transactions without sending them, so
/// the fork stays at its pre-upgrade state and the caller can replay the packed bundle on it.
pub async fn run_forge_script_prepare(
    upgrade_name: &str,
    upgrade: &crate::common::upgrade_descriptor::ForgeScriptUpgrade,
    env: &str,
    l1_rpc_url: &str,
    deployer: Address,
    out: &Path,
    verification_logs: &Path,
) -> anyhow::Result<()> {
    let shared = crate::common::SharedRunArgs {
        l1_rpc_url: l1_rpc_url.to_string(),
        out: Some(out.to_path_buf()),
        subdir: None,
        forge_args: Default::default(),
    };
    let mut runner = ForgeRunner::new(&shared)?;
    let wallet = runner.prepare_sender(deployer).await?;
    let script = runner
        .script_path_from_root(
            &crate::common::paths::resolve_l1_contracts_path()?,
            upgrade.script_path(),
        )
        .with_calldata(&Bytes::from(upgrade.calldata(env)?))
        .with_ffi()
        .with_gas_limit(crate::common::forge::DEFAULT_SCRIPT_GAS_LIMIT)
        .with_wallet(&wallet);
    logger::step(format!("Running {} for {env} (dry run)", upgrade.script));
    runner
        .run(script)
        .with_context(|| format!("failed to execute {}", upgrade.script))?;
    runner.write_extra_verification_logs(verification_logs)?;
    crate::common::output::write_output_if_requested(
        &format!("ecosystem.prepare.{upgrade_name}"),
        &shared,
        &runner,
        &serde_json::json!({
            "upgrade": upgrade_name,
            "env": env,
            "script": upgrade.script,
            "signature": upgrade.signature,
            "args": upgrade.args_for(env),
        }),
        &serde_json::json!({}),
    )
    .await
}

/// Run a `forge-script` upgrade's `[execution]` script for `env` on `l1_rpc_url` (read-only: a
/// simulation without a sender), which writes `output/<env>/<execution.output>`.
pub fn run_execution_script(
    execution: &crate::common::upgrade_descriptor::ExecutionScript,
    env: &str,
    l1_rpc_url: &str,
) -> anyhow::Result<()> {
    let shared = crate::common::SharedRunArgs {
        l1_rpc_url: l1_rpc_url.to_string(),
        out: None,
        subdir: None,
        forge_args: Default::default(),
    };
    let mut runner = ForgeRunner::new(&shared)?;
    let script = runner
        .script_path_from_root(
            &crate::common::paths::resolve_l1_contracts_path()?,
            execution.script_path(),
        )
        .with_calldata(&Bytes::from(execution.calldata(env)?))
        .with_gas_limit(crate::common::forge::DEFAULT_SCRIPT_GAS_LIMIT);
    logger::step(format!(
        "Running {} for {env} (read-only)",
        execution.script
    ));
    runner
        .run(script)
        .with_context(|| format!("failed to execute {}", execution.script))
}

#[cfg(test)]
mod release_script_tests {
    use super::*;
    use crate::common::forge::scripts::{CURRENT_UPGRADE_ENV_DIR, UPGRADE_V33_ENV_DIR};
    use clap::CommandFactory;

    #[test]
    fn prepare_defaults_to_current_release() {
        let args = UpgradePrepareAllArgs::try_parse_from(["prepare"]).unwrap();
        assert_eq!(args.ctm_script_path, CTM_UPGRADE_V34_SCRIPT_PATH);
        assert_eq!(args.core_script_path, DEFAULT_CORE_UPGRADE_SCRIPT_PATH);
        assert_eq!(args.upgrade_input_path, CURRENT_UPGRADE_LOCAL_INPUT_PATH);
        let help = UpgradePrepareAllArgs::command()
            .render_long_help()
            .to_string();
        assert!(help.contains("--ctm-script-path"));
        assert!(help.contains("--upgrade-input-path"));
    }

    /// The Foundry full-flow upgrade test (`UpgradeTest_Local`) must run the scripts this command prepares
    /// with by default: its CTM test subclass extends the default CTM script, and the shared base constructs
    /// the default core script. A release that changes a default here fails this until that test is moved
    /// onto the new script too.
    #[test]
    fn prepare_defaults_match_the_foundry_full_flow_test() {
        let contract_name = |script_path: &str| -> String {
            let file = script_path.rsplit('/').next().unwrap();
            file.trim_end_matches(".s.sol").to_string()
        };
        let read = |relative: &str| {
            std::fs::read_to_string(crate::common::paths::path_from_root(relative)).unwrap()
        };
        let args = UpgradePrepareAllArgs::try_parse_from(["prepare"]).unwrap();

        let local_test = read("l1-contracts/test/foundry/l1/integration/UpgradeTest_Local.t.sol");
        let ctm = contract_name(&args.ctm_script_path);
        assert!(
            local_test.contains(&format!(" is {ctm} {{")),
            "UpgradeTest_Local's CTM test subclass must extend the default CTM script {ctm}"
        );
        let shared_base = read("l1-contracts/test/foundry/l1/integration/UpgradeTestShared.t.sol");
        let core = contract_name(&args.core_script_path);
        assert!(
            shared_base.contains(&format!("new {core}()")),
            "UpgradeTestShared must construct the default core script {core}"
        );
    }

    /// A release-specific default script must belong to the current release: `yarn new-release` moves the
    /// upgrade-env dir but not the script defaults, so a stale `v<N>/` default would silently prepare the
    /// next release with the previous release's scripts.
    #[test]
    fn release_specific_defaults_belong_to_the_current_release() {
        let current_minor = CURRENT_UPGRADE_ENV_DIR
            .split("/v0.")
            .nth(1)
            .and_then(|rest| rest.split('.').next())
            .unwrap();
        let args = UpgradePrepareAllArgs::try_parse_from(["prepare"]).unwrap();
        for script in [&args.ctm_script_path, &args.core_script_path] {
            if let Some(rest) = script.strip_prefix("deploy-scripts/upgrade/v") {
                let script_minor = rest.split('/').next().unwrap();
                assert_eq!(
                    script_minor, current_minor,
                    "{script} is not the current release's script"
                );
            }
        }
    }

    /// `--upgrade-env-dir` selects the env's input as well as its salts and output dir, so a prepare never mixes
    /// one release's input with another's salts.
    #[test]
    fn upgrade_env_dir_selects_the_per_env_input() {
        let historical = UpgradePrepareAllArgs::try_parse_from([
            "prepare",
            "--env",
            "stage",
            "--upgrade-env-dir",
            UPGRADE_V33_ENV_DIR.trim_start_matches('/'),
        ])
        .unwrap();
        let cfg = prepare_env_config(&historical).unwrap().unwrap();
        assert_eq!(
            per_env_upgrade_input(&cfg).unwrap(),
            format!("{UPGRADE_V33_ENV_DIR}/stage.toml")
        );

        let current = UpgradePrepareAllArgs::try_parse_from(["prepare", "--env", "stage"]).unwrap();
        let cfg = prepare_env_config(&current).unwrap().unwrap();
        assert_eq!(
            per_env_upgrade_input(&cfg).unwrap(),
            format!("{CURRENT_UPGRADE_ENV_DIR}/stage.toml")
        );
    }

    /// `--upgrade-env-dir` is the only release selector: an explicit `--upgrade-input-path` from another
    /// release's dir is rejected rather than mixed with the selected release's salts; one inside it is accepted.
    #[test]
    fn explicit_input_must_sit_in_the_selected_release_dir() {
        let mixed = UpgradePrepareAllArgs::try_parse_from([
            "prepare",
            "--env",
            "stage",
            "--upgrade-input-path",
            &format!("{UPGRADE_V33_ENV_DIR}/stage.toml"),
        ])
        .unwrap();
        assert!(prepare_env_config(&mixed).is_err());

        let consistent = UpgradePrepareAllArgs::try_parse_from([
            "prepare",
            "--env",
            "stage",
            "--upgrade-env-dir",
            UPGRADE_V33_ENV_DIR.trim_start_matches('/'),
            "--upgrade-input-path",
            &format!("{UPGRADE_V33_ENV_DIR}/stage.toml"),
        ])
        .unwrap();
        let cfg = prepare_env_config(&consistent).unwrap().unwrap();
        assert!(cfg.create2_factory_salt_for_upgrade().unwrap().is_some());
        assert!(cfg
            .protocol_ops_out_dir()
            .ends_with("upgrade-envs/v0.33.0-atomic-interop/output/stage"));
    }
}

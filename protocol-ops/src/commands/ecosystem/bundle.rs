//! The **deploy bundle**: the deployer calls a generation run computed on a fork,
//! packed with the provenance needed to broadcast and re-verify them elsewhere.
//!
//! Solidity output is not byte-stable across build environments, so the CREATE2 init
//! code inside `prepare/*.safe.json` — and with it every address and all governance
//! calldata — belongs to the machine that compiled it. The bundle is what transfers:
//! whoever broadcasts it deploys that exact bytecode. `bundle-metadata.json` records
//! where it came from and the SHA-256 of every other file, so a consumer can check it.
//!
//! Three commands:
//! - `rehearse-upgrade` (GENERATE): fork L1, prepare the upgrade, pack the bundle, replay
//!   every bundle under impersonation and run the upgrade's checks. What "prepare" and
//!   "checks" mean comes from `upgrade-envs/<upgrade>/upgrade.toml`: v31 is
//!   `upgrade-prepare-all` + PUVT, a `forge-script` upgrade runs one script and its own checks.
//!   A `forge-script` upgrade with an `[execution]` script also gets `EXECUTE.md`, the
//!   runbook of the txs whoever executes sends by hand, checked on the same fork, in each
//!   env the script applies to.
//! - `replay-bundle` (CONSUME): rehearse a packed bundle on a fresh fork, broadcast the
//!   deployer's bundles for real, or only run PUVT against an already-upgraded chain.
//! - `verify-bundle`: the integrity check on its own.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use alloy::primitives::{Address, Bytes, U256};
use alloy::providers::Provider;
use alloy::sol_types::SolCall;
use anyhow::Context;
use clap::Parser;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::commands::ecosystem::broadcast::{self, UpgradeBroadcastArgs};
use crate::commands::ecosystem::forge_checks::{self, ForkOrigin};
use crate::commands::ecosystem::pending_governance;
use crate::commands::ecosystem::upgrade::{self, UpgradePrepareAllArgs};
use crate::commands::ecosystem::verify_upgrade::{self, VerifyUpgradeArgs};
use crate::common::anvil::{evm_revert, evm_snapshot, send_impersonated_tx, set_balance};
use crate::common::env_config::{
    default_protocol_ops_out_dir, protocol_ops_out_dir, EnvConfig, DEFAULT_UPGRADE,
};
use crate::common::ethereum::{get_provider, get_read_provider};
use crate::common::execution_runbook;
use crate::common::private_key::pk_to_address;
use crate::common::upgrade_descriptor::{ExecutionScript, ForgeScriptUpgrade, UpgradeDescriptor};
use crate::common::{logger, paths};

// ─── Constants ───────────────────────────────────────────────────────────────────

pub const DEPLOY_BUNDLE_SCHEMA: &str = "zksync-ecosystem-upgrade-deploy-bundle/1";
pub const BUNDLE_METADATA_FILE: &str = "bundle-metadata.json";
const MANIFEST_FILE: &str = "prepare/manifest.json";
/// Generation outputs a bundle must carry, besides the `prepare/*.safe.json` files the manifest names.
const REQUIRED_BUNDLE_FILES: [&str; 2] = [MANIFEST_FILE, "ecosystem.toml"];
/// The L1 deployments' `forge verify-contract` commands, which the deploy workflow replays on Etherscan.
const EXTRA_VERIFICATION_LOGS: &str = "extra-verification-logs.txt";
/// Etherscan verification command logs; `gw-verification-logs.txt` only exists on gateway-enabled envs.
const OPTIONAL_BUNDLE_FILES: [&str; 2] = [EXTRA_VERIFICATION_LOGS, "gw-verification-logs.txt"];
/// The per-env real-network broadcast log, committed under `output/<env>/` and read by PUVT.
/// A run's own log carries the same basename inside the bundle work dir.
const TRANSACTIONS_LOG: &str = "transactions.txt";

/// The reviewed zk-governance commit for v31 (same default as the generate workflow input).
const DEFAULT_ZK_GOVERNANCE_COMMIT: &str = "9b06a16159cd58add109f25598e79731450d1772";

/// Anvil port of each env's generate fork; a replay of the same env uses port + 1, so a
/// replay can run next to a rehearsal of the same env.
const ENV_ANVIL_PORTS: [(&str, u16); 5] = [
    ("stage", 29_545),
    ("testnet", 29_547),
    ("mainnet", 29_549),
    ("adi", 29_551),
    ("testnet3", 29_553),
];
const REPLAY_PORT_OFFSET: u16 = 1;
const ANVIL_GAS_PRICE_WEI: u64 = 1_000_000_000;
const ANVIL_STARTUP_TIMEOUT_MS: u64 = 60_000;
const FORGE_MEMORY_LIMIT: &str = "--additional-args=--memory-limit=536870912";
const FUNDING_TX_GAS_LIMIT: u64 = 500_000;

/// Tracked paths whose modification changes the bytecode or calldata a generation run
/// produces. `contracts_worktree_dirty` is scoped to these, so the generated files the run
/// itself rewrites (`output/<env>/`, `zkstack-out/`) do not count.
const CONTRACT_SOURCE_PATHSPECS: [&str; 11] = [
    "*/foundry.toml",
    "AllContractsHashes.json",
    "SystemConfig.json",
    "configs/genesis",
    "da-contracts/contracts",
    "l1-contracts/contracts",
    "l1-contracts/deploy-scripts",
    "l1-contracts/upgrade-envs/permanent-values",
    "l2-contracts/contracts",
    "protocol-ops/src",
    "system-contracts/contracts",
];

/// [`CONTRACT_SOURCE_PATHSPECS`] plus the upgrade's own input TOMLs.
fn contract_source_pathspecs(upgrade: &str) -> Vec<String> {
    let mut pathspecs: Vec<String> = CONTRACT_SOURCE_PATHSPECS
        .iter()
        .map(|s| s.to_string())
        .collect();
    // Git's default wildcard can cross directory separators. Use glob magic
    // so generated output/<env>/ecosystem.toml is not mistaken for an input.
    pathspecs.push(format!(":(glob)l1-contracts/upgrade-envs/{upgrade}/*.toml"));
    pathspecs
}

alloy::sol! {
    #[sol(rpc)]
    contract IBridgehub {
        function assetRouter() external view returns (address);
    }
    #[sol(rpc)]
    contract IL1AssetRouter {
        function nativeTokenVault() external view returns (address);
    }
    #[sol(rpc)]
    contract INativeTokenVault {
        function tokenAddress(bytes32 assetId) external view returns (address);
    }
    contract IBridgedStandardERC20 {
        function bridgeMint(address account, uint256 amount) external;
    }
    contract IL1AssetTracker {
        function registerLegacyToken(bytes32 assetId) external;
    }
}

// ─── Bundle metadata ─────────────────────────────────────────────────────────────

/// `bundle-metadata.json`: provenance plus the digest of every other file in the bundle.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DeployBundleMetadata {
    pub schema: String,
    pub upgrade: String,
    pub env: String,
    pub contracts_commit: String,
    pub contracts_worktree_dirty: bool,
    pub all_contracts_hashes_sha256: String,
    pub l1: L1Provenance,
    pub deployer_address: Option<Address>,
    pub zk_governance_commit: Option<String>,
    pub toolchain: Toolchain,
    pub generated_by: Option<GeneratedBy>,
    /// Bundle-relative POSIX path → SHA-256, for every file except this one.
    pub files: BTreeMap<String, String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct L1Provenance {
    pub chain_id: Option<u64>,
    /// The L1 height the bundles were computed against; replays fork there.
    pub forked_at_block: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Toolchain {
    pub forge: String,
    pub rustc: String,
    pub foundry_zksync: Option<String>,
}

/// The GitHub Actions run that packed the bundle; absent when packed by hand.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GeneratedBy {
    pub workflow_run: String,
    pub runner_os: Option<String>,
}

/// `prepare/manifest.json` as `upgrade-prepare-all` writes it, as far as the bundle needs it.
#[derive(Debug, Deserialize)]
struct BundleManifest {
    bundles: Vec<ManifestBundle>,
}

#[derive(Debug, Deserialize)]
struct ManifestBundle {
    file: String,
    target: Address,
}

/// Facts about the generation run that the bundle records but cannot derive from its files.
#[derive(Debug, Default, Clone)]
pub struct BundleProvenance {
    pub deployer: Option<Address>,
    pub forked_at_block: Option<u64>,
    pub zk_governance_commit: Option<String>,
    pub foundry_zksync_version: Option<String>,
}

fn sha256_file(path: &Path) -> anyhow::Result<String> {
    let bytes = fs::read(path).with_context(|| format!("read {}", path.display()))?;
    Ok(hex::encode(Sha256::digest(bytes)))
}

fn read_manifest(path: &Path) -> anyhow::Result<BundleManifest> {
    let manifest: BundleManifest = crate::common::files::read_json_file(path)?;
    anyhow::ensure!(
        !manifest.bundles.is_empty(),
        "{} lists no bundles",
        path.display()
    );
    for bundle in &manifest.bundles {
        anyhow::ensure!(
            Path::new(&bundle.file)
                .file_name()
                .map(|n| n == bundle.file.as_str())
                == Some(true),
            "{}: bundle file {:?} is not a bare file name",
            path.display(),
            bundle.file
        );
    }
    Ok(manifest)
}

/// A rehearsal replays every signer, but a real broadcast has only the deployer's key.
fn ensure_deployer_only(manifest_path: &Path, deployer: Address) -> anyhow::Result<()> {
    let others: Vec<String> = read_manifest(manifest_path)?
        .bundles
        .into_iter()
        .filter(|bundle| bundle.target != deployer)
        .map(|bundle| format!("{} ({:#x})", bundle.file, bundle.target))
        .collect();
    anyhow::ensure!(
        others.is_empty(),
        "{}: a real broadcast can't send bundles signed by others than the deployer \
         {deployer:#x}: {}",
        manifest_path.display(),
        others.join(", ")
    );
    Ok(())
}

/// Every bundle's transactions, which [`ensure_deployer_only`] has made the deployer's.
fn deployer_transactions(manifest_path: &Path) -> anyhow::Result<Vec<forge_checks::SafeTx>> {
    #[derive(Deserialize)]
    struct SafeFile {
        transactions: Vec<forge_checks::SafeTx>,
    }
    let dir = manifest_path
        .parent()
        .ok_or_else(|| anyhow::anyhow!("{} has no parent", manifest_path.display()))?;
    let mut txs = Vec::new();
    for bundle in read_manifest(manifest_path)?.bundles {
        let file: SafeFile = crate::common::files::read_json_file(dir.join(&bundle.file))?;
        txs.extend(file.transactions);
    }
    Ok(txs)
}

fn stays_inside_bundle(relative: &str) -> bool {
    !relative.is_empty()
        && !Path::new(relative).is_absolute()
        && !relative.split('/').any(|segment| segment == "..")
}

/// Trimmed stdout of a command, or `None` when it cannot run or exits non-zero.
fn try_capture(command: &str, args: &[&str], cwd: &Path) -> Option<String> {
    let output = Command::new(command)
        .args(args)
        .current_dir(cwd)
        .output()
        .ok()?;
    output
        .status
        .success()
        .then(|| String::from_utf8_lossy(&output.stdout).trim().to_string())
}

fn github_run_provenance() -> Option<GeneratedBy> {
    let server = std::env::var("GITHUB_SERVER_URL").ok()?;
    let repository = std::env::var("GITHUB_REPOSITORY").ok()?;
    let run_id = std::env::var("GITHUB_RUN_ID").ok()?;
    Some(GeneratedBy {
        workflow_run: format!("{server}/{repository}/actions/runs/{run_id}"),
        runner_os: std::env::var("RUNNER_OS").ok(),
    })
}

/// Every regular file below `directory`, as directory-relative POSIX paths.
fn list_files(directory: &Path, prefix: &str, out: &mut Vec<String>) -> anyhow::Result<()> {
    for entry in fs::read_dir(directory).with_context(|| format!("list {}", directory.display()))? {
        let entry = entry?;
        let name = entry.file_name().to_string_lossy().into_owned();
        if entry.file_type()?.is_dir() {
            list_files(&entry.path(), &format!("{prefix}{name}/"), out)?;
        } else {
            out.push(format!("{prefix}{name}"));
        }
    }
    Ok(())
}

/// Copy a generation run's deployer calls, `ecosystem.toml` and verification logs from
/// `output_dir` into `bundle_dir` and write `bundle-metadata.json` next to them.
pub fn pack_deploy_bundle(
    env_cfg: &EnvConfig,
    upgrade: &str,
    output_dir: &Path,
    bundle_dir: &Path,
    repository_root: &Path,
    provenance: &BundleProvenance,
) -> anyhow::Result<DeployBundleMetadata> {
    for relative in REQUIRED_BUNDLE_FILES {
        let path = output_dir.join(relative);
        anyhow::ensure!(
            path.is_file(),
            "generation output not found: {}",
            path.display()
        );
    }
    let manifest = read_manifest(&output_dir.join(MANIFEST_FILE))?;

    if bundle_dir.exists() {
        fs::remove_dir_all(bundle_dir)
            .with_context(|| format!("clear {}", bundle_dir.display()))?;
    }
    fs::create_dir_all(bundle_dir.join("prepare"))?;
    let bundle_files = manifest
        .bundles
        .iter()
        .map(|bundle| format!("prepare/{}", bundle.file));
    for relative in REQUIRED_BUNDLE_FILES
        .into_iter()
        .map(str::to_string)
        .chain(bundle_files)
    {
        fs::copy(output_dir.join(&relative), bundle_dir.join(&relative))
            .with_context(|| format!("copy {relative} into the bundle"))?;
    }
    for relative in OPTIONAL_BUNDLE_FILES {
        let source = output_dir.join(relative);
        if source.is_file() && fs::metadata(&source)?.len() > 0 {
            fs::copy(&source, bundle_dir.join(relative))
                .with_context(|| format!("copy {relative}"))?;
        }
    }

    let mut relative_paths = Vec::new();
    list_files(bundle_dir, "", &mut relative_paths)?;
    relative_paths.sort();
    let files = relative_paths
        .iter()
        .map(|relative| Ok((relative.clone(), sha256_file(&bundle_dir.join(relative))?)))
        .collect::<anyhow::Result<BTreeMap<_, _>>>()?;

    let pathspecs = contract_source_pathspecs(upgrade);
    let git_status_args: Vec<&str> = ["status", "--porcelain", "--"]
        .into_iter()
        .chain(pathspecs.iter().map(String::as_str))
        .collect();
    let source_status = try_capture("git", &git_status_args, repository_root);
    match source_status.as_deref() {
        Some("") => {}
        Some(dirty) => logger::warn(format!(
            "contract sources differ from the commit; the bundle is marked dirty:
{dirty}"
        )),
        None => logger::warn("git status failed; the bundle is marked dirty"),
    }
    let metadata = DeployBundleMetadata {
        schema: DEPLOY_BUNDLE_SCHEMA.to_string(),
        upgrade: upgrade.to_string(),
        env: env_cfg.env.clone(),
        contracts_commit: try_capture("git", &["rev-parse", "HEAD"], repository_root)
            .unwrap_or_else(|| "unknown".to_string()),
        contracts_worktree_dirty: source_status
            .as_deref()
            .is_none_or(|status| !status.is_empty()),
        all_contracts_hashes_sha256: sha256_file(&repository_root.join("AllContractsHashes.json"))?,
        l1: L1Provenance {
            chain_id: env_cfg.l1_chain_id(),
            forked_at_block: provenance.forked_at_block,
        },
        deployer_address: provenance.deployer,
        zk_governance_commit: provenance.zk_governance_commit.clone(),
        toolchain: Toolchain {
            forge: try_capture("forge", &["--version"], repository_root)
                .and_then(|out| out.lines().next().map(str::to_string))
                .unwrap_or_else(|| "unknown".to_string()),
            rustc: try_capture("rustc", &["--version"], repository_root)
                .unwrap_or_else(|| "unknown".to_string()),
            foundry_zksync: provenance.foundry_zksync_version.clone(),
        },
        generated_by: github_run_provenance(),
        files,
    };
    let json = serde_json::to_string_pretty(&metadata)? + "\n";
    fs::write(bundle_dir.join(BUNDLE_METADATA_FILE), json).context("write bundle-metadata.json")?;

    verify_bundle_integrity(bundle_dir)?;
    logger::success(format!("Deploy bundle packed: {}", bundle_dir.display()));
    Ok(metadata)
}

/// Check a deploy bundle against its own metadata: every listed file must be present with
/// the recorded SHA-256, the manifest and `ecosystem.toml` must be among them, and every
/// bundle file the manifest names must be covered. The metadata is the root of trust; the
/// (digest-protected) manifest is the source of truth for what gets broadcast.
pub fn verify_bundle_integrity(bundle_dir: &Path) -> anyhow::Result<DeployBundleMetadata> {
    let fail = |message: String| anyhow::anyhow!("deploy bundle integrity check failed: {message}");
    let metadata_path = bundle_dir.join(BUNDLE_METADATA_FILE);
    let metadata: DeployBundleMetadata = crate::common::files::read_json_file(&metadata_path)
        .map_err(|error| fail(format!("{error:#}")))?;
    if metadata.schema != DEPLOY_BUNDLE_SCHEMA {
        return Err(fail(format!("unsupported schema {:?}", metadata.schema)));
    }
    for required in REQUIRED_BUNDLE_FILES {
        if !metadata.files.contains_key(required) {
            return Err(fail(format!("metadata.files does not include {required}")));
        }
    }
    for (relative, expected) in &metadata.files {
        if !stays_inside_bundle(relative) {
            return Err(fail(format!(
                "{relative}: path must stay inside the bundle"
            )));
        }
        let path = bundle_dir.join(relative);
        if !path.is_file() {
            return Err(fail(format!(
                "{relative} is listed in the metadata but missing"
            )));
        }
        let actual = sha256_file(&path)?;
        if &actual != expected {
            return Err(fail(format!(
                "SHA-256 mismatch for {relative}: expected {expected}, got {actual}"
            )));
        }
    }
    let manifest = read_manifest(&bundle_dir.join(MANIFEST_FILE))
        .map_err(|error| fail(format!("{error:#}")))?;
    for bundle in &manifest.bundles {
        let relative = format!("prepare/{}", bundle.file);
        if !metadata.files.contains_key(&relative) {
            return Err(fail(format!(
                "{relative} is in the manifest but not in the metadata"
            )));
        }
    }
    logger::info(format!(
        "Deploy bundle integrity: OK ({} bundle(s), {} file(s))",
        manifest.bundles.len(),
        metadata.files.len()
    ));
    Ok(metadata)
}

// ─── Fork helpers ────────────────────────────────────────────────────────────────

fn anvil_port(env: &str) -> anyhow::Result<u16> {
    ENV_ANVIL_PORTS
        .iter()
        .find(|(name, _)| *name == env)
        .map(|(_, port)| *port)
        .ok_or_else(|| {
            anyhow::anyhow!("no anvil port assigned to env '{env}'; add one to ENV_ANVIL_PORTS")
        })
}

/// Start an anvil fork of `fork_url` on `port`, pinned to `fork_block` when given, with every
/// account impersonatable. The fork is stopped when the returned instance is dropped.
fn start_fork(
    port: u16,
    fork_url: &str,
    fork_block: Option<u64>,
) -> anyhow::Result<alloy::node_bindings::AnvilInstance> {
    let mut anvil = alloy::node_bindings::Anvil::new()
        .port(port)
        .fork(fork_url)
        .arg("--auto-impersonate")
        .arg("--disable-block-gas-limit")
        .arg("--gas-price")
        .arg(ANVIL_GAS_PRICE_WEI.to_string())
        .timeout(ANVIL_STARTUP_TIMEOUT_MS);
    if let Some(block) = fork_block {
        anvil = anvil.fork_block_number(block);
    }
    anvil.try_spawn().with_context(|| {
        format!("spawn anvil fork on port {port} (is the port free and anvil installed?)")
    })
}

/// Pin the next block's base fee to the gas price the bundles were priced at, so the
/// EIP-1559 escalation cannot make priority deposits fail with `MsgValueTooLow`.
async fn pin_base_fee(rpc_url: &str) -> anyhow::Result<()> {
    get_provider(rpc_url)?
        .raw_request::<_, serde_json::Value>(
            "anvil_setNextBlockBaseFeePerGas".into(),
            serde_json::json!([format!("{ANVIL_GAS_PRICE_WEI:#x}")]),
        )
        .await
        .context("anvil_setNextBlockBaseFeePerGas")?;
    Ok(())
}

/// Give every bundle signer ETH for gas and ZK for base-token burns, and pre-register the
/// ZK asset id so the gateway priority deposits in the bundles pass `_requireRegistered`
/// (in production that registration is a governance stage-2 call, which replays later).
/// Fork only: every call is impersonated.
async fn fund_bundle_targets(
    rpc_url: &str,
    env_cfg: &EnvConfig,
    deployer: Address,
    manifest_path: &Path,
    ecosystem_toml_path: &Path,
) -> anyhow::Result<()> {
    let provider = get_provider(rpc_url)?;
    let asset_router = IBridgehub::new(env_cfg.bridgehub(), provider.clone())
        .assetRouter()
        .call()
        .await
        .context("Bridgehub.assetRouter()")?;
    let native_token_vault = IL1AssetRouter::new(asset_router, provider.clone())
        .nativeTokenVault()
        .call()
        .await
        .context("L1AssetRouter.nativeTokenVault()")?;
    let zk_asset_id = env_cfg.zk_token_asset_id().ok_or_else(|| {
        anyhow::anyhow!(
            "{} has no zk_token_asset_id",
            env_cfg.permanent_values_path.display()
        )
    })?;
    let zk_token = INativeTokenVault::new(native_token_vault, provider.clone())
        .tokenAddress(zk_asset_id)
        .call()
        .await
        .context("NativeTokenVault.tokenAddress(zk)")?;
    logger::info(format!(
        "Asset router {asset_router:#x} | NTV {native_token_vault:#x} | ZK token {zk_token:#x}"
    ));
    set_balance(rpc_url, native_token_vault).await?;

    let manifest = read_manifest(manifest_path)?;
    let targets: BTreeSet<Address> = manifest
        .bundles
        .iter()
        .map(|bundle| bundle.target)
        .collect();
    // Gateway-enabled envs burn ZK (the new gateway's base token) in a priority tx, so the
    // mint must succeed there; elsewhere the ZK token is L1-native and the NTV cannot mint it,
    // which is fine because nothing burns it.
    let has_gateway = env_cfg.new_gateway().is_some();
    let zk_funding = U256::from(10u8).pow(U256::from(30u8));
    for target in &targets {
        set_balance(rpc_url, *target).await?;
        let mint = IBridgedStandardERC20::bridgeMintCall {
            account: *target,
            amount: zk_funding,
        }
        .abi_encode();
        logger::info(format!(
            "  bridgeMint({target:#x}){}",
            if has_gateway { "" } else { " [best-effort]" }
        ));
        let minted = send_impersonated_tx(
            rpc_url,
            native_token_vault,
            zk_token,
            Bytes::from(mint),
            FUNDING_TX_GAS_LIMIT,
        )
        .await;
        if has_gateway {
            minted.context("ZK funding is required on a gateway-enabled env")?;
        }
    }

    // `upgrade-prepare-all` writes the address under `[core]`; older outputs had it top-level.
    let ecosystem: toml::Value = crate::common::files::read_toml_file(ecosystem_toml_path)?;
    let Some(asset_tracker) = [ecosystem.get("core"), Some(&ecosystem)]
        .into_iter()
        .flatten()
        .find_map(|table| table.get("asset_tracker_proxy_addr"))
        .and_then(toml::Value::as_str)
        .and_then(|value| value.parse::<Address>().ok())
    else {
        logger::warn(format!(
            "asset_tracker_proxy_addr not found in {} — skipping registerLegacyToken",
            ecosystem_toml_path.display()
        ));
        return Ok(());
    };
    logger::info(format!(
        "  registerLegacyToken({zk_asset_id:#x}) on {asset_tracker:#x}"
    ));
    let register = IL1AssetTracker::registerLegacyTokenCall {
        assetId: zk_asset_id,
    }
    .abi_encode();
    // Already registered on this fork is fine.
    let _ = send_impersonated_tx(
        rpc_url,
        deployer,
        asset_tracker,
        Bytes::from(register),
        FUNDING_TX_GAS_LIMIT,
    )
    .await;
    Ok(())
}

/// Where a run reads the manifest and `ecosystem.toml`, and where it writes its own state.
struct BundlePaths {
    manifest: PathBuf,
    ecosystem_toml: PathBuf,
    work_dir: PathBuf,
}

/// Replay the whole manifest under impersonation (fork only).
async fn broadcast_impersonated(rpc_url: &str, paths: &BundlePaths) -> anyhow::Result<()> {
    logger::step("upgrade-broadcast (impersonated)");
    fs::create_dir_all(&paths.work_dir)?;
    pin_base_fee(rpc_url).await?;
    let args = [
        "upgrade-broadcast".to_string(),
        "--manifest".into(),
        paths.manifest.display().to_string(),
        "--l1-rpc-url".into(),
        rpc_url.to_string(),
        "--unlocked".into(),
        "--out".into(),
        paths.work_dir.join("executed.json").display().to_string(),
    ];
    broadcast::run(UpgradeBroadcastArgs::try_parse_from(args)?).await
}

/// Decide whether a real-chain `replay-bundle` run may proceed, given the chain id the
/// bundle records and the one the endpoint reports. Returns the warnings to surface.
///
/// The bundle's metadata is the authority on which chain it is for; the env name is not.
/// The deployer address is baked into some deployments' init code, so its key is valid on
/// every chain — a wrong `--rpc` would otherwise receive real, correctly signed
/// transactions. Mirrors the `cast chain-id` preflight the Deploy workflow runs before it
/// exports any secret.
fn ensure_bundle_chain_id(
    recorded: Option<u64>,
    actual: u64,
    is_broadcast: bool,
) -> anyhow::Result<Vec<String>> {
    match recorded {
        Some(expected) => {
            anyhow::ensure!(
                actual == expected,
                "--rpc reports chain id {actual}, but the bundle was computed for chain id \
                 {expected}. Refusing to continue: the deployer key is valid on both, so a \
                 broadcast here would land real transactions on the wrong chain."
            );
            Ok(Vec::new())
        }
        // Only bundles packed before `l1.chain_id` was recorded. `--verify-only` is
        // read-only, so it may proceed unconfirmed; a broadcast may not.
        None => {
            anyhow::ensure!(
                !is_broadcast,
                "bundle metadata records no l1.chain_id, so the target chain cannot be \
                 confirmed. Refusing to broadcast; re-pack the bundle with a current \
                 protocol_ops."
            );
            Ok(vec![format!(
                "bundle metadata records no l1.chain_id; cannot confirm --rpc (chain id \
                 {actual}) is the chain this bundle was computed for"
            )])
        }
    }
}

/// Pick the receipt journal PUVT resolves CREATE2 deployments from: an explicit
/// `--transactions-log`, else the journal this command writes itself.
///
/// The default only exists if *this* machine did the broadcast, so a consumer verifying
/// someone else's must pass one. Failing with the artifact to fetch beats a bare
/// missing-file error.
fn resolve_transactions_log(
    override_path: Option<&Path>,
    default_path: PathBuf,
) -> anyhow::Result<PathBuf> {
    match override_path {
        Some(path) => {
            anyhow::ensure!(
                path.is_file(),
                "--transactions-log {} does not exist",
                path.display()
            );
            Ok(path.to_path_buf())
        }
        None => {
            anyhow::ensure!(
                default_path.is_file(),
                "no receipt journal at {} — this run did not broadcast, so there is nothing \
                 to resolve CREATE2 deployments from. Verifying a broadcast performed \
                 elsewhere needs that broadcast's journal: download \
                 `deploy-result/transactions.txt` from the Deploy workflow run \
                 (artifact `ecosystem-upgrade-deploy-result-<env>`) and pass it as \
                 --transactions-log.",
                default_path.display()
            );
            Ok(default_path)
        }
    }
}

/// Run PUVT against `rpc_url`. It resolves CREATE2 deployments from transaction hashes, so
/// this run's own log is verified and the committed real-network log is passed alongside it
/// as a reference.
///
/// The two logs are kept apart rather than concatenated. Only this run's deploys are
/// salt-gated: they must carry the salts the env config declares, which is what catches a
/// prepare that fell back to a random salt. The committed log records a *previous* regen's
/// broadcast, whose deploys carry that regen's salts — and because every regen rotates
/// `create2_factory_salt`, gating them would turn the whole committed file into errors.
async fn verify_upgrade(
    env_cfg: &EnvConfig,
    rpc_url: &str,
    gateway_rpc_url: Option<&str>,
    zk_governance_commit: &str,
    paths: &BundlePaths,
    transactions_log_override: Option<&Path>,
) -> anyhow::Result<()> {
    logger::step("verify-upgrade (PUVT)");
    // `--gw-rpc-url` overrides the env's declared Gateway RPC; PUVT needs one
    // for every env with `[new_gateway]`.
    let gateway_rpc_url = gateway_rpc_url.or_else(|| env_cfg.gw_rpc_url());
    fs::create_dir_all(&paths.work_dir)?;
    let transactions_log = resolve_transactions_log(
        transactions_log_override,
        paths.work_dir.join(TRANSACTIONS_LOG),
    )?;
    let reference_log = default_protocol_ops_out_dir(&env_cfg.env)?.join(TRANSACTIONS_LOG);
    let mut args = [
        "verify-upgrade".to_string(),
        "--env".into(),
        env_cfg.env.clone(),
        "--ecosystem-toml".into(),
        paths.ecosystem_toml.display().to_string(),
        "--l1-rpc-url".into(),
        rpc_url.to_string(),
        "--transactions-log".into(),
        transactions_log.display().to_string(),
        "--zk-governance-commit".into(),
        zk_governance_commit.to_string(),
    ]
    .to_vec();
    if reference_log.is_file() {
        args.extend([
            "--reference-transactions-log".to_string(),
            reference_log.display().to_string(),
        ]);
    }
    if let Some(url) = gateway_rpc_url {
        args.extend(["--gw-rpc-url".to_string(), url.to_string()]);
    }
    verify_upgrade::run(VerifyUpgradeArgs::try_parse_from(args)?).await
}

/// Fund the bundle's signers on a fork. v31 also mints ZK and registers the legacy token
/// ([`fund_bundle_targets`]); a `forge-script` upgrade's signers only need ETH.
async fn fund_signers(
    descriptor: &UpgradeDescriptor,
    rpc_url: &str,
    env_cfg: &EnvConfig,
    deployer: Address,
    paths: &BundlePaths,
) -> anyhow::Result<()> {
    logger::step("fund every bundle signer");
    match descriptor {
        UpgradeDescriptor::PrepareAll {} => {
            fund_bundle_targets(
                rpc_url,
                env_cfg,
                deployer,
                &paths.manifest,
                &paths.ecosystem_toml,
            )
            .await
        }
        UpgradeDescriptor::ForgeScript(_) => {
            let manifest = read_manifest(&paths.manifest)?;
            let targets: BTreeSet<Address> = manifest
                .bundles
                .iter()
                .map(|bundle| bundle.target)
                .chain([deployer])
                .collect();
            for target in targets {
                set_balance(rpc_url, target).await?;
            }
            Ok(())
        }
    }
}

/// Where a bundle's effects are checked: a fork it was replayed on (may send impersonated
/// transactions) or a real chain it was broadcast to (read-only).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum CheckTarget {
    Fork,
    Chain,
}

/// Check the upgrade's effects: PUVT for v31, else the upgrade's command and/or the built-ins.
/// `fork`: for the fork target only.
#[allow(clippy::too_many_arguments)]
async fn check_upgrade(
    descriptor: &UpgradeDescriptor,
    target: CheckTarget,
    env_cfg: &EnvConfig,
    rpc_url: &str,
    gateway_rpc_url: Option<&str>,
    zk_governance_commit: &str,
    paths: &BundlePaths,
    transactions_log_override: Option<&Path>,
    fork: Option<ForkOrigin<'_>>,
) -> anyhow::Result<()> {
    match descriptor {
        UpgradeDescriptor::PrepareAll {} => {
            verify_upgrade(
                env_cfg,
                rpc_url,
                gateway_rpc_url,
                zk_governance_commit,
                paths,
                transactions_log_override,
            )
            .await
        }
        UpgradeDescriptor::ForgeScript(upgrade) => {
            check_forge_script_upgrade(upgrade, target, env_cfg, rpc_url, paths, fork).await
        }
    }
}

/// Every checker runs; the run then fails listing each failure.
#[derive(Default)]
struct CheckFailures(Vec<String>);

impl CheckFailures {
    fn record(&mut self, checker: &str, result: anyhow::Result<()>) {
        if let Err(error) = result {
            // An RPC error can quote the URL.
            let error = forge_checks::redact_urls(&format!("{error:#}"));
            logger::error(format!("{checker} failed: {error}"));
            self.0.push(format!("{checker}: {error}"));
        }
    }

    fn finish(self) -> anyhow::Result<()> {
        anyhow::ensure!(
            self.0.is_empty(),
            "{} check(s) failed:\n  - {}",
            self.0.len(),
            self.0.join("\n  - ")
        );
        Ok(())
    }
}

/// Chain: the built-in publication, then `verify_chain`. Fork: `verify_fork` (in a snapshot
/// when the built-ins follow), then the built-ins and `fork_tests`.
async fn check_forge_script_upgrade(
    upgrade: &ForgeScriptUpgrade,
    target: CheckTarget,
    env_cfg: &EnvConfig,
    rpc_url: &str,
    paths: &BundlePaths,
    fork: Option<ForkOrigin<'_>>,
) -> anyhow::Result<()> {
    let mut failures = CheckFailures::default();
    let (name, command) = match target {
        CheckTarget::Fork => ("verify_fork", &upgrade.verify_fork),
        CheckTarget::Chain => ("verify_chain", &upgrade.verify_chain),
    };
    let run_command = || {
        command
            .as_ref()
            .map(|command| run_upgrade_check(command, &env_cfg.env, rpc_url, &paths.ecosystem_toml))
    };
    if target == CheckTarget::Fork && command.is_some() {
        let snapshot = if upgrade.builtin_checks {
            Some(evm_snapshot(rpc_url).await)
        } else {
            None
        };
        if let Some(result) = run_command() {
            failures.record(name, result);
        }
        if let Some(snapshot) = snapshot {
            let restored = async { evm_revert(rpc_url, &snapshot?).await }.await;
            if restored.is_err() {
                // The built-ins would start from verify_fork's state, not the bundle's.
                failures.record("snapshot around verify_fork", restored);
                return failures.finish();
            }
        }
    }
    if upgrade.builtin_checks {
        logger::step("built-in checks");
        match forge_checks::UpgradeOutput::read(&paths.ecosystem_toml) {
            Ok(output) => {
                let publication =
                    forge_checks::check_publication(rpc_url, &output, env_cfg.bridgehub()).await;
                failures.record("publication", publication);
                if target == CheckTarget::Fork {
                    builtin_fork_checks(
                        upgrade,
                        env_cfg,
                        rpc_url,
                        paths,
                        &output,
                        fork,
                        &mut failures,
                    )
                    .await;
                }
            }
            Err(error) => failures.record("built-in checks", Err(error)),
        }
    }
    if target == CheckTarget::Chain {
        if let Some(result) = run_command() {
            failures.record(name, result);
        }
    }
    failures.finish()
}

/// `fork_tests` run only after a complete replay.
async fn builtin_fork_checks(
    upgrade: &ForgeScriptUpgrade,
    env_cfg: &EnvConfig,
    rpc_url: &str,
    paths: &BundlePaths,
    output: &forge_checks::UpgradeOutput,
    fork: Option<ForkOrigin<'_>>,
    failures: &mut CheckFailures,
) {
    let Some(fork) = fork else {
        failures.record("built-in checks", Err(anyhow::anyhow!("no fork block")));
        return;
    };
    let fork_block = fork.block;
    let provenance = async {
        let factory = env_cfg
            .create2_factory()
            .ok_or_else(|| anyhow::anyhow!("permanent values have no create2_factory_addr"))?;
        let txs = deployer_transactions(&paths.manifest)?;
        forge_checks::check_provenance(rpc_url, output, factory, &txs, fork_block).await
    };
    failures.record("provenance", provenance.await);
    logger::step("built-in replay");
    let last_execute_input_dir = upgrade
        .needs_last_execute_input(&env_cfg.env)
        .then_some(paths.work_dir.as_path());
    let replay =
        forge_checks::replay(rpc_url, env_cfg, output, fork_block, last_execute_input_dir).await;
    match replay {
        Ok(chains) if !upgrade.fork_tests.is_empty() => {
            logger::step("fork_tests");
            let result = forge_checks::run_fork_tests(
                &upgrade.fork_tests,
                &env_cfg.env,
                rpc_url,
                fork,
                &chains,
                &paths.ecosystem_toml,
                &paths.work_dir,
            );
            failures.record("fork_tests", result);
        }
        Ok(_) => {}
        Err(error) => {
            failures.record("replay", Err(error));
            if !upgrade.fork_tests.is_empty() {
                logger::warn("fork_tests not run: they need a complete replay");
            }
        }
    }
}

/// Run a `forge-script` upgrade's check command from `l1-contracts/`.
fn run_upgrade_check(
    command: &[String],
    env: &str,
    rpc_url: &str,
    ecosystem_toml: &Path,
) -> anyhow::Result<()> {
    let (program, args) = command
        .split_first()
        .ok_or_else(|| anyhow::anyhow!("empty upgrade check command"))?;
    logger::step(format!("upgrade check: {}", command.join(" ")));
    let status = std::process::Command::new(program)
        .args(args)
        .current_dir(crate::common::paths::resolve_l1_contracts_path()?)
        .env("L1_RPC_URL", rpc_url)
        .env("ECOSYSTEM_TOML", ecosystem_toml)
        .env("UPGRADE_ENV", env)
        .status()
        .with_context(|| format!("failed to start {program}"))?;
    anyhow::ensure!(
        status.success(),
        "upgrade check failed ({status}): {}",
        command.join(" ")
    );
    Ok(())
}

// ─── rehearse-upgrade ────────────────────────────────────────────────────────────

#[derive(Debug, Clone, Parser)]
pub struct RehearseUpgradeArgs {
    /// Environment: basename of the config pair `permanent-values/<env>.toml` + `v0.31.0-interopB/<env>.toml`.
    #[clap(long)]
    pub env: String,
    /// The upgrade to generate: a directory under `upgrade-envs/` with an `upgrade.toml`.
    #[clap(long, default_value = DEFAULT_UPGRADE)]
    pub upgrade: String,
    /// L1 RPC to fork. Nothing is signed and nothing touches this chain.
    #[clap(long)]
    pub fork_url: String,
    /// The EOA whose bundles are the deployer's. Impersonated on the fork; it is also baked
    /// into the init code of some deployments, so whoever broadcasts must be this account.
    #[clap(long)]
    pub deployer_address: Address,
    /// Pin the fork to this L1 height (blank = tip). Needed once the upgrade is live, when
    /// ownership has moved off the deployer and a tip fork would revert.
    #[clap(long)]
    pub fork_block: Option<u64>,
    /// Gateway RPC for PUVT's read-only gateway checks; needed only for envs with `[new_gateway]`.
    /// Defaults to the env's `[new_gateway] rpc_url` (permanent-values).
    #[clap(long)]
    pub gw_rpc_url: Option<String>,
    /// zk-governance commit PUVT verifies the governance bytecodes against; recorded in the bundle.
    #[clap(long, default_value = DEFAULT_ZK_GOVERNANCE_COMMIT)]
    pub zk_governance_commit: String,
    /// foundry-zksync version used for the build; recorded in the bundle (part of the bytecode identity).
    #[clap(long)]
    pub foundry_zksync_version: Option<String>,
}

/// Fork L1, prepare the upgrade, pack the deploy bundle, replay it and run PUVT.
pub async fn run_rehearse_upgrade(args: RehearseUpgradeArgs) -> anyhow::Result<()> {
    let env_cfg = EnvConfig::load(&args.env)?;
    let descriptor = UpgradeDescriptor::load(&args.upgrade)?;
    anyhow::ensure!(
        !matches!(descriptor, UpgradeDescriptor::PrepareAll {}) || args.upgrade == DEFAULT_UPGRADE,
        "`prepare-all` is the {DEFAULT_UPGRADE} flow; {} cannot use it",
        args.upgrade
    );
    let output_dir = protocol_ops_out_dir(&args.upgrade, &env_cfg.env)?;
    logger::info(format!(
        "Upgrade {} | env {} | bridgehub {:#x} | gateway {} | deployer {:#x} (impersonated)",
        args.upgrade,
        env_cfg.env,
        env_cfg.bridgehub(),
        if env_cfg.new_gateway().is_some() {
            "yes"
        } else {
            "no"
        },
        args.deployer_address
    ));

    // Wipe the previous run's output, keeping only the committed real-network transaction log.
    fs::create_dir_all(&output_dir)?;
    for entry in fs::read_dir(&output_dir)? {
        let entry = entry?;
        if entry.file_name() != TRANSACTIONS_LOG {
            let path = entry.path();
            if path.is_dir() {
                fs::remove_dir_all(&path)?;
            } else {
                fs::remove_file(&path)?;
            }
        }
    }
    let paths = BundlePaths {
        manifest: output_dir.join(MANIFEST_FILE),
        ecosystem_toml: output_dir.join("ecosystem.toml"),
        work_dir: output_dir.join("fork-rehearsal"),
    };

    let anvil = start_fork(anvil_port(&env_cfg.env)?, &args.fork_url, args.fork_block)?;
    let rpc_url = anvil.endpoint();
    let forked_at_block = get_provider(&rpc_url)?
        .get_block_number()
        .await
        .context("eth_blockNumber")?;
    logger::info(format!("Forked L1 at block {forked_at_block} on {rpc_url}"));
    pending_governance::apply(&descriptor, &env_cfg.env, &rpc_url).await?;

    match &descriptor {
        UpgradeDescriptor::PrepareAll {} => {
            logger::step("upgrade-prepare-all (this takes ~12 min)");
            let prepare_args = [
                "upgrade-prepare-all".to_string(),
                "--env".into(),
                env_cfg.env.clone(),
                "--l1-rpc-url".into(),
                rpc_url.clone(),
                "--deployer-address".into(),
                format!("{:#x}", args.deployer_address),
                "--out".into(),
                output_dir.join("prepare").display().to_string(),
                FORGE_MEMORY_LIMIT.into(),
            ];
            upgrade::run_upgrade_prepare_all(UpgradePrepareAllArgs::try_parse_from(prepare_args)?)
                .await?;
        }
        UpgradeDescriptor::ForgeScript(upgrade) => {
            upgrade::run_forge_script_prepare(
                &args.upgrade,
                upgrade,
                &env_cfg.env,
                &rpc_url,
                args.deployer_address,
                &output_dir.join("prepare"),
                &output_dir.join(EXTRA_VERIFICATION_LOGS),
            )
            .await?;
            anyhow::ensure!(
                paths.ecosystem_toml.is_file(),
                "{} did not write {}",
                upgrade.script,
                paths.ecosystem_toml.display()
            );
            ensure_deployer_only(&paths.manifest, args.deployer_address)?;
        }
    }

    logger::step("pack the deploy bundle");
    pack_deploy_bundle(
        &env_cfg,
        &args.upgrade,
        &output_dir,
        &output_dir.join("deploy-bundle"),
        &paths::contracts_root(),
        &BundleProvenance {
            deployer: Some(args.deployer_address),
            forked_at_block: Some(forked_at_block),
            zk_governance_commit: Some(args.zk_governance_commit.clone()),
            foundry_zksync_version: args.foundry_zksync_version.clone(),
        },
    )?;

    fund_signers(
        &descriptor,
        &rpc_url,
        &env_cfg,
        args.deployer_address,
        &paths,
    )
    .await?;
    broadcast_impersonated(&rpc_url, &paths).await?;
    if let UpgradeDescriptor::ForgeScript(upgrade) = &descriptor {
        match upgrade.execution_for(&env_cfg.env) {
            Some(execution) => {
                write_execution_runbook(
                    &args.upgrade,
                    execution,
                    &env_cfg,
                    &rpc_url,
                    &output_dir,
                    forked_at_block,
                )
                .await?
            }
            None if upgrade.execution.is_some() => logger::info(format!(
                "[execution] does not list env {}: no {}",
                env_cfg.env,
                execution_runbook::RUNBOOK_FILE
            )),
            None => {}
        }
    }
    check_upgrade(
        &descriptor,
        CheckTarget::Fork,
        &env_cfg,
        &rpc_url,
        args.gw_rpc_url.as_deref(),
        &args.zk_governance_commit,
        &paths,
        None,
        Some(ForkOrigin {
            url: &args.fork_url,
            block: forked_at_block,
        }),
    )
    .await?;
    drop(anvil);
    logger::success("Done");
    Ok(())
}

/// Run the upgrade's `[execution]` script on the fork, where the deploy bundle was just
/// replayed; replay the transactions it wrote, each from its sender (the fork is restored
/// afterwards, so the upgrade's own checks still start from the pre-governance state); and
/// write `EXECUTE.md` next to them with what the replay measured.
async fn write_execution_runbook(
    upgrade_name: &str,
    execution: &ExecutionScript,
    env_cfg: &EnvConfig,
    rpc_url: &str,
    output_dir: &Path,
    forked_at_block: u64,
) -> anyhow::Result<()> {
    logger::step("execution runbook");
    upgrade::run_execution_script(execution, &env_cfg.env, rpc_url)?;
    let source = output_dir.join(&execution.output);
    anyhow::ensure!(
        source.is_file(),
        "{} did not write {}",
        execution.script,
        source.display()
    );
    let path = output_dir.join(execution_runbook::RUNBOOK_FILE);
    let options = execution_runbook::LoadOptions {
        chain_id: env_cfg.l1_chain_id(),
        upgrade: Some(upgrade_name.to_string()),
        env: Some(env_cfg.env.clone()),
        names: execution_runbook::env_names(env_cfg),
        ..Default::default()
    };
    let mut runbook = execution_runbook::load(&source, &path, &options)?;
    runbook.facts = Some(
        execution_runbook::check_on_fork(
            rpc_url,
            &runbook,
            forked_at_block,
            Some("the deploy bundle"),
        )
        .await?,
    );
    execution_runbook::write(&runbook, &path)?;
    logger::success(format!("Execution runbook: {}", path.display()));
    Ok(())
}

// ─── replay-bundle ───────────────────────────────────────────────────────────────

#[derive(Debug, Clone, Parser)]
pub struct ReplayBundleArgs {
    /// The unpacked deploy bundle directory.
    #[clap(long)]
    pub bundle: PathBuf,
    /// Rehearse: fork this L1 RPC at the bundle's recorded height and replay every bundle under impersonation.
    #[clap(long, conflicts_with_all = ["rpc", "key", "verify_only"])]
    pub fork_url: Option<String>,
    /// Use this chain as-is: with `--key` broadcast the deployer's bundles for real, with `--verify-only` just run the upgrade's checks (PUVT for v31).
    #[clap(long, requires = "rpc_mode")]
    pub rpc: Option<String>,
    /// Deployer private key for a real broadcast; only its bundles are sent (`--skip-unkeyed`).
    #[clap(long, group = "rpc_mode", requires = "rpc")]
    pub key: Option<String>,
    /// Run PUVT only, against a chain the bundle was already broadcast to.
    #[clap(long, group = "rpc_mode", requires = "rpc")]
    pub verify_only: bool,
    /// Gateway RPC for PUVT's read-only gateway checks; needed only for envs with `[new_gateway]`.
    /// Defaults to the env's `[new_gateway] rpc_url` (permanent-values).
    #[clap(long)]
    pub gw_rpc_url: Option<String>,
    /// zk-governance commit for PUVT; defaults to the one recorded in the bundle.
    #[clap(long)]
    pub zk_governance_commit: Option<String>,
    /// The receipt journal PUVT resolves CREATE2 deployments from: one 0x-prefixed L1 tx
    /// hash per line. Defaults to the journal this command writes itself, which only
    /// exists if *this* machine did the broadcast. A `--verify-only` consumer verifying
    /// someone else's broadcast has to pass the journal that broadcast produced —
    /// `deploy-result/transactions.txt` from the Deploy workflow's run artifact.
    #[clap(long)]
    pub transactions_log: Option<PathBuf>,
}

/// How a deploy bundle is consumed.
enum ReplayMode {
    Rehearse {
        fork_url: String,
    },
    Broadcast {
        rpc_url: String,
        key: String,
        signer: Address,
    },
    Verify {
        rpc_url: String,
    },
}

fn replay_mode(args: &ReplayBundleArgs) -> anyhow::Result<ReplayMode> {
    match (&args.fork_url, &args.rpc, &args.key, args.verify_only) {
        (Some(fork_url), None, None, false) => Ok(ReplayMode::Rehearse { fork_url: fork_url.clone() }),
        (None, Some(rpc_url), Some(key), false) => Ok(ReplayMode::Broadcast {
            rpc_url: rpc_url.clone(),
            key: key.clone(),
            signer: pk_to_address(key).context("--key is not a valid private key")?,
        }),
        (None, Some(rpc_url), None, true) => Ok(ReplayMode::Verify { rpc_url: rpc_url.clone() }),
        _ => anyhow::bail!(
            "pass exactly one of: --fork-url <l1-rpc> | --rpc <l1-rpc> --key <0xhex> | --rpc <l1-rpc> --verify-only"
        ),
    }
}

pub async fn run_replay_bundle(args: ReplayBundleArgs) -> anyhow::Result<()> {
    let mode = replay_mode(&args)?;
    let bundle_dir = fs::canonicalize(&args.bundle)
        .with_context(|| format!("deploy bundle not found: {}", args.bundle.display()))?;
    let metadata = verify_bundle_integrity(&bundle_dir)?;
    let env_cfg = EnvConfig::load(&metadata.env)?;
    // The bundle names the upgrade it was generated for; its descriptor says how to check it.
    let descriptor = UpgradeDescriptor::load(&metadata.upgrade)?;
    let deployer = metadata
        .deployer_address
        .ok_or_else(|| anyhow::anyhow!("bundle metadata has no deployer_address"))?;
    if let ReplayMode::Broadcast { signer, .. } = &mode {
        anyhow::ensure!(
            *signer == deployer,
            "the supplied private key belongs to {signer:#x}, not the bundle deployer {deployer:#x}"
        );
    }
    // PUVT recognises deployed code through the checkout's AllContractsHashes.json.
    let local_hashes = sha256_file(&paths::contracts_root().join("AllContractsHashes.json"))?;
    anyhow::ensure!(
        local_hashes == metadata.all_contracts_hashes_sha256,
        "AllContractsHashes.json differs from the bundle's (bundle {}, commit {}; local {}). \
         PUVT will not recognise the deployed bytecode: check out {} first.",
        metadata.all_contracts_hashes_sha256,
        metadata.contracts_commit,
        local_hashes,
        metadata.contracts_commit
    );
    let zk_governance_commit = args
        .zk_governance_commit
        .clone()
        .or(metadata.zk_governance_commit.clone())
        .unwrap_or_else(|| DEFAULT_ZK_GOVERNANCE_COMMIT.to_string());
    // Replay state goes next to the env's other outputs, never into the bundle (the handoff artifact).
    let paths = BundlePaths {
        manifest: bundle_dir.join(MANIFEST_FILE),
        ecosystem_toml: bundle_dir.join("ecosystem.toml"),
        work_dir: protocol_ops_out_dir(&metadata.upgrade, &env_cfg.env)?.join("replay"),
    };
    logger::info(format!(
        "Env {} | bundle {} | deployer {deployer:#x}",
        env_cfg.env,
        bundle_dir.display()
    ));
    // --verify-only sends nothing.
    if matches!(descriptor, UpgradeDescriptor::ForgeScript(_))
        && !matches!(mode, ReplayMode::Verify { .. })
    {
        ensure_deployer_only(&paths.manifest, deployer)?;
    }

    // Which chain the bundle is for is recorded in its metadata, never inferred from the
    // env name. Confirm the endpoint agrees BEFORE anything is signed: the deployer address
    // is baked into some init code, so the same key is valid on every chain and a wrong
    // `--rpc` would otherwise receive real, correctly signed transactions. Mirrors the
    // `cast chain-id` preflight the Deploy workflow runs before it exports any secret.
    if let ReplayMode::Broadcast { rpc_url, .. } | ReplayMode::Verify { rpc_url } = &mode {
        let actual = get_read_provider(rpc_url)?
            .get_chain_id()
            .await
            .context("eth_chainId on --rpc")?;
        let is_broadcast = matches!(mode, ReplayMode::Broadcast { .. });
        for warning in ensure_bundle_chain_id(metadata.l1.chain_id, actual, is_broadcast)? {
            logger::warn(&warning);
        }
    }

    match mode {
        ReplayMode::Rehearse { fork_url } => {
            if metadata.l1.forked_at_block.is_none() {
                logger::warn("the bundle records no fork height; forking at the chain tip, which reverts if the upgrade is live");
            }
            let anvil = start_fork(
                anvil_port(&env_cfg.env)? + REPLAY_PORT_OFFSET,
                &fork_url,
                metadata.l1.forked_at_block,
            )?;
            let rpc_url = anvil.endpoint();
            // `forked_at_block` may be absent; the fork's height is certain.
            let fork_block = get_provider(&rpc_url)?
                .get_block_number()
                .await
                .context("eth_blockNumber")?;
            pending_governance::apply(&descriptor, &env_cfg.env, &rpc_url).await?;
            fund_signers(&descriptor, &rpc_url, &env_cfg, deployer, &paths).await?;
            broadcast_impersonated(&rpc_url, &paths).await?;
            check_upgrade(
                &descriptor,
                CheckTarget::Fork,
                &env_cfg,
                &rpc_url,
                args.gw_rpc_url.as_deref(),
                &zk_governance_commit,
                &paths,
                args.transactions_log.as_deref(),
                Some(ForkOrigin {
                    url: &fork_url,
                    block: fork_block,
                }),
            )
            .await?;
            drop(anvil);
        }
        ReplayMode::Broadcast { rpc_url, key, .. } => {
            logger::step("upgrade-broadcast (signing the deployer's bundles)");
            fs::create_dir_all(&paths.work_dir)?;
            let broadcast_args = [
                "upgrade-broadcast".to_string(),
                "--manifest".into(),
                paths.manifest.display().to_string(),
                "--l1-rpc-url".into(),
                rpc_url.clone(),
                "--key".into(),
                format!("{deployer:#x}={key}"),
                "--skip-unkeyed".into(),
                "--out".into(),
                paths.work_dir.join("executed.json").display().to_string(),
            ];
            broadcast::run(UpgradeBroadcastArgs::try_parse_from(broadcast_args)?).await?;
            check_upgrade(
                &descriptor,
                CheckTarget::Chain,
                &env_cfg,
                &rpc_url,
                args.gw_rpc_url.as_deref(),
                &zk_governance_commit,
                &paths,
                args.transactions_log.as_deref(),
                None,
            )
            .await?;
        }
        ReplayMode::Verify { rpc_url } => {
            check_upgrade(
                &descriptor,
                CheckTarget::Chain,
                &env_cfg,
                &rpc_url,
                args.gw_rpc_url.as_deref(),
                &zk_governance_commit,
                &paths,
                args.transactions_log.as_deref(),
                None,
            )
            .await?;
        }
    }
    logger::success("Done");
    Ok(())
}

// ─── verify-bundle ───────────────────────────────────────────────────────────────

#[derive(Debug, Clone, Parser)]
pub struct VerifyBundleArgs {
    /// The unpacked deploy bundle directory.
    pub bundle: PathBuf,
}

pub fn run_verify_bundle(args: VerifyBundleArgs) -> anyhow::Result<()> {
    verify_bundle_integrity(&args.bundle).map(|_| ())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn source_provenance_excludes_generated_outputs_but_tracks_inputs() {
        let repo = tempfile::tempdir().unwrap();
        let input = "l1-contracts/upgrade-envs/v0.31.0-interopB/mainnet.toml";
        let output = "l1-contracts/upgrade-envs/v0.31.0-interopB/output/mainnet/ecosystem.toml";
        let source = "l1-contracts/contracts/Example.sol";
        for path in [input, output, source] {
            write(&repo.path().join(path), "original\n");
        }
        for args in [vec!["init"], vec!["add", "."]] {
            assert!(try_capture("git", &args, repo.path()).is_some());
        }
        assert!(try_capture(
            "git",
            &[
                "-c",
                "user.name=Test",
                "-c",
                "user.email=test@example.invalid",
                "-c",
                "commit.gpgsign=false",
                "commit",
                "-m",
                "fixture"
            ],
            repo.path(),
        )
        .is_some());
        let status = || {
            let pathspecs = contract_source_pathspecs(DEFAULT_UPGRADE);
            let args: Vec<&str> = ["status", "--porcelain", "--"]
                .into_iter()
                .chain(pathspecs.iter().map(String::as_str))
                .collect();
            try_capture("git", &args, repo.path()).unwrap()
        };
        assert!(status().is_empty());
        write(&repo.path().join(output), "regenerated\n");
        assert!(
            status().is_empty(),
            "generated TOML must not mark sources dirty"
        );
        for path in [input, source] {
            write(&repo.path().join(path), "changed\n");
            assert!(
                status().contains(path),
                "modified input must mark sources dirty: {path}"
            );
            write(&repo.path().join(path), "original\n");
            assert!(status().is_empty());
        }
    }

    const TARGET: &str = "0x0000000000000000000000000000000000000002";

    fn write(path: &Path, content: &str) {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, content).unwrap();
    }

    /// A metadata file whose digests match what is on disk under `bundle`.
    fn write_metadata(bundle: &Path, files: &[&str]) -> DeployBundleMetadata {
        let metadata = DeployBundleMetadata {
            schema: DEPLOY_BUNDLE_SCHEMA.to_string(),
            upgrade: DEFAULT_UPGRADE.to_string(),
            env: "stage".to_string(),
            contracts_commit: "test".to_string(),
            contracts_worktree_dirty: false,
            all_contracts_hashes_sha256: "0".repeat(64),
            l1: L1Provenance {
                chain_id: Some(1),
                forked_at_block: Some(1),
            },
            deployer_address: Some(TARGET.parse().unwrap()),
            zk_governance_commit: None,
            toolchain: Toolchain {
                forge: "test".into(),
                rustc: "test".into(),
                foundry_zksync: None,
            },
            generated_by: None,
            files: files
                .iter()
                .map(|file| (file.to_string(), sha256_file(&bundle.join(file)).unwrap()))
                .collect(),
        };
        write(
            &bundle.join(BUNDLE_METADATA_FILE),
            &serde_json::to_string_pretty(&metadata).unwrap(),
        );
        metadata
    }

    fn valid_bundle() -> tempfile::TempDir {
        let dir = tempfile::tempdir().unwrap();
        write(
            &dir.path().join("prepare/01.safe.json"),
            r#"{"transactions":[]}"#,
        );
        write(
            &dir.path().join(MANIFEST_FILE),
            &format!(r#"{{"bundles":[{{"index":1,"file":"01.safe.json","target":"{TARGET}"}}]}}"#),
        );
        write(
            &dir.path().join("ecosystem.toml"),
            "old_protocol_version = 1\n",
        );
        write_metadata(
            dir.path(),
            &["ecosystem.toml", "prepare/01.safe.json", MANIFEST_FILE],
        );
        dir
    }

    fn error_of(result: anyhow::Result<DeployBundleMetadata>) -> String {
        format!(
            "{:#}",
            result.expect_err("expected the integrity check to fail")
        )
    }

    /// Every committed env config must load and expose a usable topology. Catches schema
    /// mistakes in a new env's config pair (e.g. `bridgehub_proxy_address` outside
    /// `[contracts]`, or a CTM array that resolves to nothing).
    #[test]
    fn every_committed_env_config_loads() {
        if crate::common::paths::resolve_l1_contracts_path().is_err() {
            return; // no checkout around the test binary
        }
        for env in ["stage", "testnet", "mainnet", "adi", "testnet3"] {
            let cfg = EnvConfig::load(env).unwrap_or_else(|e| panic!("{env}: {e:#}"));
            assert_ne!(cfg.bridgehub(), Address::ZERO, "{env}: bridgehub is unset");
            assert!(
                !cfg.ctms().is_empty(),
                "{env}: no [[ctm_contracts.ctms]] entries"
            );
            assert!(
                cfg.zk_token_asset_id().is_some(),
                "{env}: zk_token_asset_id is unset"
            );
            assert!(anvil_port(env).is_ok(), "{env}: no anvil port assigned");
        }
    }

    #[test]
    fn accepts_a_bundle_whose_files_match_their_digests() {
        let dir = valid_bundle();
        let metadata = verify_bundle_integrity(dir.path()).unwrap();
        assert_eq!(metadata.files.len(), 3);
    }

    #[test]
    fn rejects_modified_transaction_bytes() {
        let dir = valid_bundle();
        write(
            &dir.path().join("prepare/01.safe.json"),
            r#"{"transactions":[] }"#,
        );
        assert!(error_of(verify_bundle_integrity(dir.path()))
            .contains("SHA-256 mismatch for prepare/01.safe.json"));
    }

    #[test]
    fn rejects_a_manifest_naming_a_file_the_metadata_does_not_cover() {
        let dir = valid_bundle();
        write(
            &dir.path().join(MANIFEST_FILE),
            &format!(r#"{{"bundles":[{{"index":1,"file":"02.safe.json","target":"{TARGET}"}}]}}"#),
        );
        write_metadata(
            dir.path(),
            &["ecosystem.toml", "prepare/01.safe.json", MANIFEST_FILE],
        );
        assert!(error_of(verify_bundle_integrity(dir.path()))
            .contains("prepare/02.safe.json is in the manifest but not in the metadata"));
    }

    #[test]
    fn rejects_files_outside_the_bundle() {
        let dir = valid_bundle();
        let mut metadata = write_metadata(
            dir.path(),
            &["ecosystem.toml", "prepare/01.safe.json", MANIFEST_FILE],
        );
        metadata
            .files
            .insert("../outside.txt".to_string(), "0".repeat(64));
        write(
            &dir.path().join(BUNDLE_METADATA_FILE),
            &serde_json::to_string(&metadata).unwrap(),
        );
        assert!(error_of(verify_bundle_integrity(dir.path()))
            .contains("path must stay inside the bundle"));
    }

    #[test]
    fn a_forge_script_manifest_must_be_the_deployers_alone() {
        const OTHER: &str = "0x0000000000000000000000000000000000000003";
        let dir = valid_bundle();
        let manifest = dir.path().join(MANIFEST_FILE);
        let deployer: Address = TARGET.parse().unwrap();
        ensure_deployer_only(&manifest, deployer).unwrap();

        write(
            &manifest,
            &format!(
                r#"{{"bundles":[{{"index":1,"file":"01.safe.json","target":"{TARGET}"}},{{"index":2,"file":"02.safe.json","target":"{OTHER}"}}]}}"#
            ),
        );
        let error = ensure_deployer_only(&manifest, deployer)
            .unwrap_err()
            .to_string();
        assert!(
            error.contains(&format!("02.safe.json ({OTHER})")),
            "{error}"
        );
        assert!(!error.contains("01.safe.json"), "{error}");
    }

    #[test]
    fn packs_the_generation_output_with_a_digest_for_every_file() {
        let dir = tempfile::tempdir().unwrap();
        let output = dir.path().join("output");
        let repo = dir.path().join("repository");
        write(&repo.join("AllContractsHashes.json"), "[]");
        write(&output.join("ecosystem.toml"), "old_protocol_version = 1\n");
        write(
            &output.join("prepare/01.safe.json"),
            r#"{"transactions":[]}"#,
        );
        write(
            &output.join(MANIFEST_FILE),
            &format!(r#"{{"bundles":[{{"index":1,"file":"01.safe.json","target":"{TARGET}"}}]}}"#),
        );
        let Ok(env_cfg) = EnvConfig::load("stage") else {
            return; // no checkout around the test binary
        };
        let provenance = BundleProvenance {
            deployer: Some(TARGET.parse().unwrap()),
            forked_at_block: Some(42),
            ..BundleProvenance::default()
        };
        let bundle = dir.path().join("packed");
        let metadata = pack_deploy_bundle(
            &env_cfg,
            DEFAULT_UPGRADE,
            &output,
            &bundle,
            &repo,
            &provenance,
        )
        .unwrap();

        let files: Vec<_> = metadata.files.keys().cloned().collect();
        assert_eq!(
            files,
            ["ecosystem.toml", "prepare/01.safe.json", MANIFEST_FILE]
        );
        assert_eq!(metadata.l1.forked_at_block, Some(42));
        assert!(
            metadata.contracts_worktree_dirty,
            "a non-git directory must count as dirty"
        );
        assert!(bundle.join(BUNDLE_METADATA_FILE).is_file());
        verify_bundle_integrity(&bundle).unwrap();
    }

    #[test]
    fn replay_mode_requires_exactly_one_target() {
        let base = ReplayBundleArgs {
            bundle: PathBuf::from("."),
            fork_url: None,
            rpc: Some("http://localhost:8545".into()),
            key: None,
            verify_only: false,
            gw_rpc_url: None,
            zk_governance_commit: None,
            transactions_log: None,
        };
        assert!(replay_mode(&base).is_err(), "--rpc alone must be rejected");
        assert!(replay_mode(&ReplayBundleArgs {
            verify_only: true,
            ..base.clone()
        })
        .is_ok());
    }

    #[test]
    fn every_failing_checker_is_reported() {
        let mut failures = CheckFailures::default();
        failures.record("verify_fork", Err(anyhow::anyhow!("exit status 1")));
        failures.record("publication", Ok(()));
        failures.record("provenance", Err(anyhow::anyhow!("unidentified init code")));
        // reqwest's error names the URL.
        let timeout = anyhow::anyhow!("error sending request for url (https://eth.example/v2/KEY)");
        failures.record("replay", Err(timeout.context("eth_call")));
        let message = failures.finish().unwrap_err().to_string();
        assert!(message.starts_with("3 check(s) failed"), "{message}");
        assert!(
            message.contains("replay: eth_call: error sending request for url (<url>)"),
            "{message}"
        );
        assert!(!message.contains("KEY"), "{message}");
        assert!(message.contains("verify_fork: exit status 1"), "{message}");
        assert!(
            message.contains("provenance: unidentified init code"),
            "{message}"
        );
        assert!(!message.contains("publication"), "{message}");
        assert!(CheckFailures::default().finish().is_ok());
    }

    // ─── chain-id preflight (P1) ────────────────────────────────────────────

    #[test]
    fn a_matching_chain_id_passes_with_no_warnings() {
        assert_eq!(
            ensure_bundle_chain_id(Some(1), 1, true).unwrap(),
            Vec::<String>::new()
        );
        assert_eq!(
            ensure_bundle_chain_id(Some(11155111), 11155111, false).unwrap(),
            Vec::<String>::new()
        );
    }

    /// The deployer key is valid on every chain, so a wrong `--rpc` would otherwise take
    /// real signed transactions. This must fail before anything is broadcast.
    #[test]
    fn a_mismatched_chain_id_is_refused_in_both_rpc_modes() {
        for is_broadcast in [true, false] {
            let err = ensure_bundle_chain_id(Some(1), 11155111, is_broadcast)
                .expect_err("a chain-id mismatch must be refused");
            let msg = err.to_string();
            assert!(msg.contains("11155111"), "{msg}");
            assert!(msg.contains("chain id 1"), "{msg}");
        }
    }

    /// Bundles packed before `l1.chain_id` was recorded cannot be confirmed. Read-only
    /// verification may still proceed, but a broadcast may not.
    #[test]
    fn an_unrecorded_chain_id_blocks_broadcast_but_warns_for_verify() {
        let err = ensure_bundle_chain_id(None, 1, true)
            .expect_err("broadcasting an unconfirmable bundle must be refused");
        assert!(err.to_string().contains("Refusing to broadcast"), "{err}");

        let warnings = ensure_bundle_chain_id(None, 1, false).expect("verify may proceed");
        assert_eq!(warnings.len(), 1);
        assert!(warnings[0].contains("no l1.chain_id"), "{}", warnings[0]);
    }

    // ─── receipt journal resolution (P2) ────────────────────────────────────

    #[test]
    fn an_explicit_journal_is_used_when_it_exists() {
        let dir = tempfile::tempdir().unwrap();
        let journal = dir.path().join("deploy-result").join(TRANSACTIONS_LOG);
        write(&journal, "0xabc\n");
        assert_eq!(
            resolve_transactions_log(Some(&journal), dir.path().join("unused")).unwrap(),
            journal
        );
    }

    #[test]
    fn a_missing_explicit_journal_names_the_path() {
        let dir = tempfile::tempdir().unwrap();
        let missing = dir.path().join("nope.txt");
        let err = resolve_transactions_log(Some(&missing), dir.path().join("unused"))
            .expect_err("a missing --transactions-log must fail");
        assert!(err.to_string().contains("nope.txt"), "{err}");
    }

    #[test]
    fn the_local_journal_is_the_default() {
        let dir = tempfile::tempdir().unwrap();
        let local = dir.path().join("replay").join(TRANSACTIONS_LOG);
        write(&local, "0xabc\n");
        assert_eq!(
            resolve_transactions_log(None, local.clone()).unwrap(),
            local
        );
    }

    /// A downloaded bundle carries no journal, so `--verify-only` on a consumer machine
    /// must say which artifact to fetch rather than report a missing file.
    #[test]
    fn a_consumer_with_no_journal_is_told_which_artifact_to_download() {
        let dir = tempfile::tempdir().unwrap();
        let err = resolve_transactions_log(None, dir.path().join("replay").join(TRANSACTIONS_LOG))
            .expect_err("no journal must fail");
        let msg = err.to_string();
        assert!(msg.contains("deploy-result/transactions.txt"), "{msg}");
        assert!(msg.contains("--transactions-log"), "{msg}");
    }
}

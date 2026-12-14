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
//!   "checks" mean comes from `upgrade-envs/<upgrade>/upgrade.toml`: `prepare-all` is the
//!   release's `upgrade-prepare-all` + `verify-bootstrap`, the registry verifier (only for
//!   [`DEFAULT_UPGRADE`]); a `forge-script` upgrade runs one script and its own checks.
//!   A `forge-script` upgrade also gets `EXECUTE.md`, the runbook of the txs whoever
//!   executes sends by hand, checked on the same fork: on a ProtocolUpgradeHandler env from
//!   its `[execution]` script, on a legacy-`Governance` env from the `[governance_operations]`
//!   its prepare wrote.
//! - `replay-bundle` (CONSUME): rehearse a packed bundle on a fresh fork, broadcast the
//!   deployer's bundles for real, or only run the upgrade's checks against a chain the
//!   deployer's bundles were already broadcast to.
//! - `verify-bundle`: the integrity check on its own.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use alloy::primitives::{Address, Bytes, B256, U256};
use alloy::providers::Provider;
use alloy::sol_types::SolCall;
use anyhow::Context;
use clap::Parser;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::commands::ecosystem::broadcast::{self, UpgradeBroadcastArgs};
use crate::commands::ecosystem::deployer_plan;
use crate::commands::ecosystem::upgrade::{self, GovernanceReplay, UpgradePrepareAllArgs};
use crate::commands::ecosystem::verifier_only_check;
use crate::commands::ecosystem::verify_bootstrap::{self, VerifyBootstrapArgs};
use crate::common::anvil::{send_impersonated_tx, set_balance};
use crate::common::env_config::{protocol_ops_out_dir, EnvConfig, GovernanceKind, DEFAULT_UPGRADE};
use crate::common::ethereum::get_provider;
use crate::common::execution_runbook;
use crate::common::forge::ForgeRunner;
use crate::common::governance_calls::{decode_calls, GovernanceCall};
use crate::common::private_key::pk_to_address;
use crate::common::upgrade_descriptor::{verifier_only_input, UpgradeDescriptor, EXECUTION_OUTPUT};
use crate::common::{logger, paths, SharedRunArgs};
use crate::upgrade_verification::registry::package::has_registry_summary;

// ─── Constants ───────────────────────────────────────────────────────────────────

pub const DEPLOY_BUNDLE_SCHEMA: &str = "zksync-ecosystem-upgrade-deploy-bundle/1";
pub const BUNDLE_METADATA_FILE: &str = "bundle-metadata.json";
pub(crate) const MANIFEST_FILE: &str = "prepare/manifest.json";
/// Generation outputs a bundle must carry, besides the `prepare/*.safe.json` files the manifest names.
const REQUIRED_BUNDLE_FILES: [&str; 2] = [MANIFEST_FILE, "ecosystem.toml"];
/// The L1 deployments' `forge verify-contract` commands, which the deploy workflow replays on Etherscan.
const EXTRA_VERIFICATION_LOGS: &str = "extra-verification-logs.txt";
/// Etherscan verification command logs; `gw-verification-logs.txt` only exists on gateway-enabled envs.
const OPTIONAL_BUNDLE_FILES: [&str; 2] = [EXTRA_VERIFICATION_LOGS, "gw-verification-logs.txt"];
/// Anvil port of each env's generate fork; a replay of the same env uses port + 1, so a
/// replay can run next to a rehearsal of the same env.
const ENV_ANVIL_PORTS: [(&str, u16); 8] = [
    ("stage", 29_545),
    ("testnet", 29_547),
    ("mainnet", 29_549),
    ("adi", 29_551),
    ("testnet3", 29_553),
    ("zksync-os-mainnet", 29_555),
    ("stage3", 29_557),
    ("anvil-interop", 29_559),
];
const REPLAY_PORT_OFFSET: u16 = 1;
/// [`fork_with_upgrade`]'s fork takes whichever port is free: it runs beside any env's
/// rehearsal or replay, and nothing outside the process needs to find it.
const ANY_FREE_PORT: u16 = 0;
/// Gas limit of a governance call sent on [`fork_with_upgrade`]'s fork.
const GOVERNANCE_CALL_GAS_LIMIT: u64 = 30_000_000;
const ANVIL_GAS_PRICE_WEI: u64 = 1_000_000_000;
const ANVIL_STARTUP_TIMEOUT_MS: u64 = 60_000;
const FORGE_MEMORY_LIMIT: &str = "--additional-args=--memory-limit=536870912";
const FUNDING_TX_GAS_LIMIT: u64 = 500_000;

/// Tracked paths whose modification changes the bytecode or calldata a generation run
/// produces. `contracts_worktree_dirty` is scoped to these, so the generated files the run
/// itself rewrites (`output/<env>/`, `zkstack-out/`) do not count.
const CONTRACT_SOURCE_PATHSPECS: [&str; 13] = [
    "*/foundry.toml",
    "*/remappings.txt",
    "AllContractsHashes.json",
    "SystemConfig.json",
    "configs/genesis",
    "l1-contracts/contracts",
    "l1-contracts/deploy-scripts",
    "l1-contracts/dev",
    // The links to the `lib/` submodules.
    "l1-contracts/lib",
    "l1-contracts/upgrade-envs/permanent-values",
    "l2-contracts/contracts",
    "protocol-ops/src",
    "system-contracts/contracts",
];

/// Set in the protocol-ops image (`docker/protocol/Dockerfile`): the commits its sources and its
/// zk-governance checkout were built from.
const IMAGE_CONTRACTS_COMMIT_ENV: &str = "PROTOCOL_OPS_CONTRACTS_COMMIT";
const IMAGE_ZK_GOVERNANCE_COMMIT_ENV: &str = "PROTOCOL_OPS_ZK_GOVERNANCE_COMMIT";
/// Set by `protocol-ops.sh --tag`: the image reference it ran and that image's registry digest.
const IMAGE_REFERENCE_ENV: &str = "PROTOCOL_OPS_IMAGE";
const IMAGE_DIGEST_ENV: &str = "PROTOCOL_OPS_IMAGE_DIGEST";

/// [`CONTRACT_SOURCE_PATHSPECS`] plus the upgrade's own input TOMLs.
pub(crate) fn contract_source_pathspecs(upgrade: &str) -> Vec<String> {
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
}

// ─── Bundle metadata ─────────────────────────────────────────────────────────────

/// `bundle-metadata.json`: provenance plus the digest of every other file in the bundle.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DeployBundleMetadata {
    pub schema: String,
    pub upgrade: String,
    pub env: String,
    pub contracts_commit: String,
    /// Whether [`CONTRACT_SOURCE_PATHSPECS`] differed from `contracts_commit`. Absent when
    /// generated in the protocol-ops image, which has no repository: it runs its commit's configs
    /// unless a `docker run` mounts others, which it can't tell.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub contracts_worktree_dirty: Option<bool>,
    pub all_contracts_hashes_sha256: String,
    pub l1: L1Provenance,
    pub deployer_address: Option<Address>,
    pub zk_governance_commit: Option<String>,
    pub toolchain: Toolchain,
    pub generated_by: Option<GeneratedBy>,
    /// The protocol-ops image the bundle was generated in; absent when generated from a checkout.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub protocol_ops_image: Option<ImageProvenance>,
    /// Bundle-relative POSIX path → SHA-256, for every file except this one.
    pub files: BTreeMap<String, String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ImageProvenance {
    /// The reference the run was started with: `<repo>:<tag>` or `<repo>@sha256:<digest>`.
    pub reference: String,
    /// `<repo>@sha256:<digest>`; absent for an image that never came from a registry.
    pub digest: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct L1Provenance {
    pub chain_id: Option<u64>,
    /// The L1 height the bundles were computed against; replays fork there.
    pub forked_at_block: Option<u64>,
    /// Whether that height was pinned (`--fork-block`) rather than the chain tip: a rehearsal
    /// against state the chain has since moved past, e.g. an environment already upgraded.
    #[serde(default)]
    pub fork_block_pinned: bool,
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
    pub fork_block_pinned: bool,
    pub zk_governance_commit: Option<String>,
    pub foundry_zksync_version: Option<String>,
}

fn sha256_file(path: &Path) -> anyhow::Result<String> {
    let bytes = fs::read(path).with_context(|| format!("read {}", path.display()))?;
    Ok(hex::encode(Sha256::digest(bytes)))
}

fn read_manifest(path: &Path) -> anyhow::Result<BundleManifest> {
    let manifest: BundleManifest = crate::common::files::read_json_file(path)?;
    // No bundles is a valid result: the prepare skips every contract that already exists at its
    // CREATE2 address, so a regeneration after the deployment has nothing to send. The checks
    // that follow still verify the deployed contracts.
    if manifest.bundles.is_empty() {
        logger::info(format!(
            "{} lists no bundles: every contract is already deployed",
            path.display()
        ));
    }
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

fn env_value(name: &str) -> Option<String> {
    std::env::var(name).ok().filter(|value| !value.is_empty())
}

/// The commit the protocol-ops image this runs in was built from; `None` outside the image.
pub(crate) fn image_contracts_commit() -> Option<String> {
    env_value(IMAGE_CONTRACTS_COMMIT_ENV)
}

fn image_provenance() -> Option<ImageProvenance> {
    Some(ImageProvenance {
        reference: env_value(IMAGE_REFERENCE_ENV)?,
        digest: env_value(IMAGE_DIGEST_ENV),
    })
}

/// The zk-governance commit the redeploy is built from: the image's (`image`), which `flag` may
/// only repeat, else `flag`.
fn zk_governance_commit(
    flag: Option<&str>,
    image: Option<String>,
) -> anyhow::Result<Option<String>> {
    match (flag, image) {
        (Some(flag), Some(image)) if flag != image => anyhow::bail!(
            "--zk-governance-commit {flag}, but this protocol-ops image holds zk-governance {image}"
        ),
        (_, Some(image)) => Ok(Some(image)),
        (flag, None) => Ok(flag.map(str::to_string)),
    }
}

/// `image_commit`, the commit the protocol-ops image was built from, else the checkout's HEAD.
fn contracts_commit(repository_root: &Path, image_commit: Option<&str>) -> String {
    image_commit
        .map(str::to_string)
        .or_else(|| try_capture("git", &["rev-parse", "HEAD"], repository_root))
        .unwrap_or_else(|| "unknown".to_string())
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

    let image_commit = image_contracts_commit();
    let contracts_worktree_dirty = image_commit.is_none().then(|| {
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
        source_status.is_none_or(|status| !status.is_empty())
    });
    let metadata = DeployBundleMetadata {
        schema: DEPLOY_BUNDLE_SCHEMA.to_string(),
        upgrade: upgrade.to_string(),
        env: env_cfg.env.clone(),
        contracts_commit: contracts_commit(repository_root, image_commit.as_deref()),
        contracts_worktree_dirty,
        all_contracts_hashes_sha256: sha256_file(&repository_root.join("AllContractsHashes.json"))?,
        l1: L1Provenance {
            chain_id: env_cfg.l1_chain_id(),
            forked_at_block: provenance.forked_at_block,
            fork_block_pinned: provenance.fork_block_pinned,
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
        protocol_ops_image: image_provenance(),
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

/// Start an anvil fork of `fork_url` on `port` (0: one the system picks), pinned to `fork_block`
/// when given, with every account impersonatable. The fork is stopped when the returned instance is dropped.
fn start_fork(
    port: u16,
    fork_url: &str,
    fork_block: Option<u64>,
) -> anyhow::Result<alloy::node_bindings::AnvilInstance> {
    let mut anvil = crate::common::anvil::simulation_fork(fork_url)
        .port(port)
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

/// Give every bundle signer ETH for gas and ZK for base-token burns. Fork only: every call is
/// impersonated.
///
/// The v31 flow also pre-registered the ZK asset id on the `L1AssetTracker` here so that
/// gateway priority deposits passed `_requireRegistered`; this release has no L1 asset
/// tracker, so there is nothing to register.
async fn fund_bundle_targets(
    rpc_url: &str,
    env_cfg: &EnvConfig,
    manifest_path: &Path,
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
    // Best-effort: where the ZK token is L1-native the NTV cannot mint it, which is fine because
    // nothing in the upgrade burns it.
    let zk_funding = U256::from(10u8).pow(U256::from(30u8));
    for target in &targets {
        set_balance(rpc_url, *target).await?;
        let mint = IBridgedStandardERC20::bridgeMintCall {
            account: *target,
            amount: zk_funding,
        }
        .abi_encode();
        logger::info(format!("  bridgeMint({target:#x}) [best-effort]"));
        let _ = send_impersonated_tx(
            rpc_url,
            native_token_vault,
            zk_token,
            Bytes::from(mint),
            FUNDING_TX_GAS_LIMIT,
        )
        .await;
    }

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
    pin_base_fee(rpc_url).await?;
    broadcast_manifest_impersonated(rpc_url, paths).await
}

/// [`broadcast_impersonated`] without the base fee pin, for a fork whose fees are its owner's.
async fn broadcast_manifest_impersonated(rpc_url: &str, paths: &BundlePaths) -> anyhow::Result<()> {
    logger::step("upgrade-broadcast (impersonated)");
    fs::create_dir_all(&paths.work_dir)?;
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

/// The `verify-bootstrap` invocation for a `prepare-all` bundle: its `ecosystem.toml`, held
/// against `rpc_url` with the reviewer inputs the env config supplies.
///
/// A package records neither the expected governance owner nor the CREATE2 salts, so both come
/// from the upgrade input the bundle was generated from: the env's `owner_address`
/// (`bridgehub.owner()`, the signer of the governance bundle) and its core and per-CTM salts.
/// Executor records the package does not carry itself (an ordinary upgrade's executors were
/// deployed by `ecosystem init` / `ctm init`) are the caller's `--executor-record` files.
fn package_verification_args(
    env_cfg: &EnvConfig,
    rpc_url: &str,
    ecosystem_toml: &Path,
    executor_records: &[PathBuf],
) -> anyhow::Result<VerifyBootstrapArgs> {
    let expected_governance_owner = env_cfg.owner_address()?.ok_or_else(|| {
        anyhow::anyhow!(
            "the {} upgrade input has no owner_address: the governance owner the upgrade must \
             be driven by is a reviewer input of verify-bootstrap",
            env_cfg.env
        )
    })?;
    let mut create2_salts: Vec<B256> = env_cfg
        .create2_factory_salt_for_upgrade()?
        .into_iter()
        .chain(
            env_cfg
                .create2_factory_salt_for_upgrade_per_ctm()?
                .into_values(),
        )
        .collect();
    create2_salts.sort();
    create2_salts.dedup();
    Ok(VerifyBootstrapArgs {
        ecosystem_toml: ecosystem_toml.to_path_buf(),
        l1_rpc_url: rpc_url.to_string(),
        expected_governance_owner: Some(expected_governance_owner),
        create2_salts,
        executor_records: executor_records.to_vec(),
        contract_hashes: None,
        env: Some(env_cfg.env.clone()),
        expected_bridgehub: None,
    })
}

/// Run `verify-bootstrap`, the registry verifier, on the bundle's `ecosystem.toml` against
/// `rpc_url`: after the deployer's bundles landed there, before governance signs. It re-derives
/// every object from the reviewed creation code, so the contracts must be built
/// (`l1-contracts/out`) from the commit whose `AllContractsHashes.json` the bundle records.
async fn verify_package(
    env_cfg: &EnvConfig,
    rpc_url: &str,
    paths: &BundlePaths,
    executor_records: &[PathBuf],
) -> anyhow::Result<()> {
    logger::step("verify-bootstrap (registry verifier)");
    verify_bootstrap::run(package_verification_args(
        env_cfg,
        rpc_url,
        &paths.ecosystem_toml,
        executor_records,
    )?)
    .await
}

/// Fund the bundle's signers on a fork. `prepare-all` also mints ZK ([`fund_bundle_targets`]);
/// a `forge-script` upgrade's signers only need ETH.
async fn fund_signers(
    descriptor: &UpgradeDescriptor,
    rpc_url: &str,
    env_cfg: &EnvConfig,
    deployer: Address,
    paths: &BundlePaths,
) -> anyhow::Result<()> {
    logger::step("fund every bundle signer");
    match descriptor {
        UpgradeDescriptor::PrepareAll => {
            fund_bundle_targets(rpc_url, env_cfg, &paths.manifest).await
        }
        UpgradeDescriptor::VerifierOnly | UpgradeDescriptor::ForgeScript(_) => {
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
    /// `fork_block_pinned` as the bundle records it.
    Chain {
        fork_block_pinned: bool,
    },
}

/// Check the upgrade's effects: `verify-bootstrap` for `prepare-all`, the built-in checks of a
/// verifier-only upgrade, the upgrade's declared command otherwise.
async fn check_upgrade(
    descriptor: &UpgradeDescriptor,
    upgrade_name: &str,
    target: CheckTarget,
    env_cfg: &EnvConfig,
    rpc_url: &str,
    paths: &BundlePaths,
    executor_records: &[PathBuf],
) -> anyhow::Result<()> {
    match descriptor {
        UpgradeDescriptor::PrepareAll => {
            verify_package(env_cfg, rpc_url, paths, executor_records).await
        }
        UpgradeDescriptor::VerifierOnly => {
            let input = verifier_only_input(upgrade_name, &env_cfg.env)?;
            match target {
                CheckTarget::Fork => {
                    verifier_only_check::check_fork(rpc_url, &paths.ecosystem_toml, &input).await
                }
                CheckTarget::Chain { fork_block_pinned } => {
                    verifier_only_check::check_chain(
                        rpc_url,
                        &paths.ecosystem_toml,
                        &input,
                        fork_block_pinned,
                    )
                    .await
                }
            }
        }
        UpgradeDescriptor::ForgeScript(upgrade) => {
            let command = match target {
                CheckTarget::Fork => &upgrade.verify_fork,
                CheckTarget::Chain { .. } => &upgrade.verify_chain,
            };
            run_upgrade_check(command, &env_cfg.env, rpc_url, &paths.ecosystem_toml)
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

/// `--gw-rpc-url` is still accepted on `rehearse-upgrade` / `replay-bundle` for callers that
/// pass it unconditionally, but the release's checks (`verify-bootstrap`) read L1 only.
fn warn_ignored_gw_rpc_url(gw_rpc_url: Option<&str>) {
    if gw_rpc_url.is_some() {
        logger::warn("--gw-rpc-url is ignored: the release's checks have no Gateway side");
    }
}

// ─── rehearse-upgrade ────────────────────────────────────────────────────────────

#[derive(Debug, Clone, Parser)]
pub struct RehearseUpgradeArgs {
    /// Environment: basename of the config pair `permanent-values/<env>.toml` + `<upgrade>/<env>.toml`.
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
    /// Accepted so existing callers (the generate workflow passes it when `GW_RPC_URL` is set)
    /// keep working, and ignored: the release's checks have no Gateway side.
    #[clap(long, hide = true)]
    pub gw_rpc_url: Option<String>,
    /// zk-governance commit the governance redeploy's sources (`ZK_GOVERNANCE_DIR`) are checked
    /// out at; recorded in the bundle as provenance. In the protocol-ops image, the one it holds.
    #[clap(long)]
    pub zk_governance_commit: Option<String>,
    /// An `[upgrade_executors]` record file for `verify-bootstrap --executor-record`, repeatable
    /// (`prepare-all` only). Needed when the package does not carry the records of the executors
    /// it drives itself, as an ordinary upgrade's package does not.
    #[clap(long = "executor-record")]
    pub executor_records: Vec<PathBuf>,
    /// foundry-zksync version used for the build; recorded in the bundle (part of the bytecode identity).
    #[clap(long)]
    pub foundry_zksync_version: Option<String>,
}

/// Fork L1, prepare the upgrade, pack the deploy bundle, replay it and run the upgrade's checks.
pub async fn run_rehearse_upgrade(args: RehearseUpgradeArgs) -> anyhow::Result<()> {
    warn_ignored_gw_rpc_url(args.gw_rpc_url.as_deref());
    let zk_governance_commit = zk_governance_commit(
        args.zk_governance_commit.as_deref(),
        env_value(IMAGE_ZK_GOVERNANCE_COMMIT_ENV),
    )?;
    let env_cfg = EnvConfig::load(&args.env)?;
    let descriptor = UpgradeDescriptor::load_runnable(&args.upgrade)?;
    anyhow::ensure!(
        !matches!(descriptor, UpgradeDescriptor::PrepareAll) || args.upgrade == DEFAULT_UPGRADE,
        "`prepare-all` is the {DEFAULT_UPGRADE} flow; {} cannot use it",
        args.upgrade
    );
    let output_dir = protocol_ops_out_dir(&args.upgrade, &env_cfg.env)?;
    logger::info(format!(
        "Upgrade {} | env {} | bridgehub {:#x} | deployer {:#x} (impersonated)",
        args.upgrade,
        env_cfg.env,
        env_cfg.bridgehub(),
        args.deployer_address
    ));

    // Remove what the previous run wrote, so nothing stale survives into this one. Only those
    // entries: the env dir also holds committed files no run regenerates (the real-network
    // `transactions.txt`, READMEs).
    fs::create_dir_all(&output_dir)?;
    for name in PIPELINE_OUTPUTS {
        let path = output_dir.join(name);
        if path.is_dir() {
            fs::remove_dir_all(&path)?;
        } else if path.exists() {
            fs::remove_file(&path)?;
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

    match &descriptor {
        UpgradeDescriptor::PrepareAll => {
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
        UpgradeDescriptor::VerifierOnly => {
            logger::step("upgrade-prepare-all --verifier-only");
            let prepare_args = [
                "upgrade-prepare-all".to_string(),
                "--verifier-only".into(),
                "--upgrade".into(),
                args.upgrade.clone(),
                "--env".into(),
                env_cfg.env.clone(),
                "--l1-rpc-url".into(),
                rpc_url.clone(),
                "--deployer-address".into(),
                format!("{:#x}", args.deployer_address),
                "--out".into(),
                output_dir.join("prepare").display().to_string(),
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
            fork_block_pinned: args.fork_block.is_some(),
            zk_governance_commit,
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
    let execution = match &descriptor {
        UpgradeDescriptor::PrepareAll => None,
        UpgradeDescriptor::VerifierOnly => None,
        UpgradeDescriptor::ForgeScript(upgrade) => upgrade.execution.as_deref().cloned(),
    };
    if !matches!(descriptor, UpgradeDescriptor::PrepareAll) {
        let source = match (env_cfg.governance_kind(), &execution) {
            (GovernanceKind::Legacy, _) => {
                write_governance_operations(&env_cfg, &rpc_url, &paths.ecosystem_toml, &output_dir)
                    .await?
            }
            (GovernanceKind::Puh, Some(execution)) => {
                logger::step("execution runbook");
                upgrade::run_execution_script(execution, &env_cfg.env, &rpc_url)?;
                let source = output_dir.join(&execution.output);
                anyhow::ensure!(
                    source.is_file(),
                    "{} did not write {}",
                    execution.script,
                    source.display()
                );
                Some(source)
            }
            (GovernanceKind::Puh, None) => {
                // A verifier-only upgrade is executed as one emergency proposal per stage, which
                // the release it belongs to writes with a script this branch does not have.
                anyhow::ensure!(
                    !matches!(descriptor, UpgradeDescriptor::VerifierOnly),
                    "{} is a verifier-only upgrade on a ProtocolUpgradeHandler env, whose execution \
                     transactions this branch cannot write: generate it from the branch of the \
                     release it belongs to",
                    args.upgrade
                );
                None
            }
        };
        if matches!(descriptor, UpgradeDescriptor::VerifierOnly) {
            let source = source.as_deref().ok_or_else(|| {
                anyhow::anyhow!(
                    "a verifier-only upgrade on a legacy-Governance env needs [governance_operations] \
                     in its ecosystem toml, which its prepare writes when governance_kind is legacy"
                )
            })?;
            verifier_only_check::check_execution_matches(source, &paths.ecosystem_toml)?;
        }
        if let Some(source) = source {
            write_execution_runbook(
                &args.upgrade,
                &source,
                &env_cfg,
                &rpc_url,
                &output_dir,
                forked_at_block,
            )
            .await?;
        }
    }
    check_upgrade(
        &descriptor,
        &args.upgrade,
        CheckTarget::Fork,
        &env_cfg,
        &rpc_url,
        &paths,
        &args.executor_records,
    )
    .await?;
    drop(anvil);
    logger::success("Done");
    Ok(())
}

/// Replay the transactions of `source` (written by the upgrade's `[execution]` script, or
/// by [`write_governance_operations`]) on the fork, where the deploy bundle was just
/// replayed, each from its sender (the fork is restored afterwards, so the upgrade's own
/// checks still start from the pre-governance state); and write `EXECUTE.md` next to them
/// with what the replay measured.
async fn write_execution_runbook(
    upgrade_name: &str,
    source: &Path,
    env_cfg: &EnvConfig,
    rpc_url: &str,
    output_dir: &Path,
    forked_at_block: u64,
) -> anyhow::Result<()> {
    let path = output_dir.join(execution_runbook::RUNBOOK_FILE);
    let options = execution_runbook::LoadOptions {
        chain_id: env_cfg.l1_chain_id(),
        upgrade: Some(upgrade_name.to_string()),
        env: Some(env_cfg.env.clone()),
        names: execution_runbook::env_names(env_cfg),
        ..Default::default()
    };
    let mut runbook = execution_runbook::load(source, &path, &options)?;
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

/// The `output/<env>/` entries a `rehearse-upgrade` run (and the generate workflow's simulator
/// step after it) writes, and `transaction-simulator.json`, the scenario runs wrote before the
/// dated `simulator/` ones.
const PIPELINE_OUTPUTS: [&str; 10] = [
    "ecosystem.toml",
    "prepare",
    "deploy-bundle",
    "fork-rehearsal",
    EXTRA_VERIFICATION_LOGS,
    "gw-verification-logs.txt",
    execution_runbook::RUNBOOK_FILE,
    EXECUTION_OUTPUT,
    "sim-inputs",
    "transaction-simulator.json",
];

/// One transaction of a transaction-simulator list, the format the runbook loader reads.
#[derive(Serialize)]
struct ExecutionTx {
    description: String,
    network: &'static str,
    from: String,
    to: String,
    data: String,
    value: &'static str,
}

/// On a legacy-`Governance` env, write the `[governance_operations]` of the upgrade's
/// `ecosystem.toml` (`scheduleTransparent` + `execute` per stage, see
/// `ZKsyncOSVerifierOnlyUpgrade`) as the transactions the `Governance` owner sends, to
/// `output/<env>/execution.json`. `None` when the upgrade writes no such section.
async fn write_governance_operations(
    env_cfg: &EnvConfig,
    rpc_url: &str,
    ecosystem_toml: &Path,
    output_dir: &Path,
) -> anyhow::Result<Option<PathBuf>> {
    let content = fs::read_to_string(ecosystem_toml)
        .with_context(|| format!("read {}", ecosystem_toml.display()))?;
    let parsed: toml::Table =
        toml::from_str(&content).with_context(|| format!("parse {}", ecosystem_toml.display()))?;
    let Some(operations) = parsed
        .get("governance_operations")
        .and_then(|v| v.as_table())
    else {
        logger::info("No [governance_operations] in the ecosystem toml, so no execution runbook");
        return Ok(None);
    };
    logger::step("execution runbook ([governance_operations])");
    let field = |key: &str| -> anyhow::Result<&str> {
        operations
            .get(key)
            .and_then(|v| v.as_str())
            .with_context(|| format!("governance_operations.{key} missing"))
    };
    let delay = operations.get("delay").and_then(|v| v.as_integer());
    anyhow::ensure!(
        delay == Some(0),
        "governance_operations.delay is {delay:?}: a Governance delay needs a wait between schedule and execute"
    );
    let network = match env_cfg.l1_chain_id() {
        Some(1) => "mainnet",
        Some(11_155_111) => "sepolia",
        other => anyhow::bail!("no transaction-simulator network for L1 chain id {other:?}"),
    };
    let governance =
        crate::common::l1_contracts::resolve_governance(rpc_url, env_cfg.bridgehub()).await?;
    let owner: Address = field("governance_owner")?
        .parse()
        .context("governance_owner")?;
    let onchain_owner =
        crate::common::l1_contracts::resolve_governance_owner(rpc_url, env_cfg.bridgehub()).await?;
    anyhow::ensure!(
        owner == onchain_owner,
        "governance_operations.governance_owner {owner:#x} is not Governance({governance:#x}).owner() {onchain_owner:#x}"
    );
    let mut txs = Vec::new();
    for stage in 0..3 {
        let operation = field(&format!("stage{stage}_operation_id"))?.to_lowercase();
        for (call, kind) in [
            (format!("scheduleTransparent({operation}, 0)"), "schedule"),
            (format!("execute({operation})"), "execute"),
        ] {
            txs.push(ExecutionTx {
                description: format!("Stage {stage}: Governance.{call}"),
                network,
                from: owner.to_checksum(None),
                to: governance.to_checksum(None),
                data: field(&format!("stage{stage}_{kind}_calldata"))?.to_lowercase(),
                value: "0",
            });
        }
    }
    let path = output_dir.join(EXECUTION_OUTPUT);
    fs::write(&path, serde_json::to_string_pretty(&txs)? + "\n")
        .with_context(|| format!("write {}", path.display()))?;
    Ok(Some(path))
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
    /// Use this chain as-is: with `--key` broadcast the deployer's bundles for real, with `--verify-only` just run the upgrade's checks (`verify-bootstrap` for `prepare-all`).
    #[clap(long, requires = "rpc_mode")]
    pub rpc: Option<String>,
    /// Deployer private key for a real broadcast; only its bundles are sent (`--skip-unkeyed`).
    #[clap(long, group = "rpc_mode", requires = "rpc")]
    pub key: Option<String>,
    /// Only run the upgrade's checks, against a chain the bundle was already broadcast to.
    #[clap(long, group = "rpc_mode", requires = "rpc")]
    pub verify_only: bool,
    /// Accepted so existing callers (the generate workflow passes it when `GW_RPC_URL` is set)
    /// keep working, and ignored: the release's checks have no Gateway side.
    #[clap(long, hide = true)]
    pub gw_rpc_url: Option<String>,
    /// An `[upgrade_executors]` record file for `verify-bootstrap --executor-record`, repeatable
    /// (`prepare-all` only). Needed when the package does not carry the records of the executors
    /// it drives itself, as an ordinary upgrade's package does not.
    #[clap(long = "executor-record")]
    pub executor_records: Vec<PathBuf>,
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
    warn_ignored_gw_rpc_url(args.gw_rpc_url.as_deref());
    let mode = replay_mode(&args)?;
    let bundle_dir = fs::canonicalize(&args.bundle)
        .with_context(|| format!("deploy bundle not found: {}", args.bundle.display()))?;
    let metadata = verify_bundle_integrity(&bundle_dir)?;
    let env_cfg = EnvConfig::load(&metadata.env)?;
    // The bundle names the upgrade it was generated for; its descriptor says how to check it.
    let descriptor = UpgradeDescriptor::load_runnable(&metadata.upgrade)?;
    // `prepare-all` means this release's `upgrade-prepare-all` + `verify-bootstrap`. A bundle
    // another line generated with its own `prepare-all` (e.g. a v31 bundle) would be checked by
    // the wrong verifier — after a real broadcast, at that — so refuse it before anything is sent.
    anyhow::ensure!(
        !matches!(descriptor, UpgradeDescriptor::PrepareAll) || metadata.upgrade == DEFAULT_UPGRADE,
        "the bundle was generated for {}, but `prepare-all` here is the {DEFAULT_UPGRADE} flow and \
         its verifier; replay it with the protocol_ops of the line that generated it",
        metadata.upgrade
    );
    let deployer = metadata
        .deployer_address
        .ok_or_else(|| anyhow::anyhow!("bundle metadata has no deployer_address"))?;
    if let ReplayMode::Broadcast { signer, .. } = &mode {
        anyhow::ensure!(
            *signer == deployer,
            "the supplied private key belongs to {signer:#x}, not the bundle deployer {deployer:#x}"
        );
    }
    // `verify-bootstrap` holds the local build and the deployed code against the checkout's
    // AllContractsHashes.json.
    let local_hashes = sha256_file(&paths::contracts_root().join("AllContractsHashes.json"))?;
    anyhow::ensure!(
        local_hashes == metadata.all_contracts_hashes_sha256,
        "AllContractsHashes.json differs from the bundle's (bundle {}, commit {}; local {}). \
         The verifier will not recognise the deployed bytecode: replay from a checkout of {}, or \
         in the bundle's protocol_ops_image when it names one.",
        metadata.all_contracts_hashes_sha256,
        metadata.contracts_commit,
        local_hashes,
        metadata.contracts_commit
    );
    // A rehearsal checks its plan on the fork it replays on (below).
    if let ReplayMode::Broadcast { rpc_url, .. } = &mode {
        deployer_plan::require_checkout_at(
            &paths::contracts_root(),
            image_contracts_commit().as_deref(),
            &metadata,
        )?;
        deployer_plan::check_bundle(&bundle_dir, &metadata, rpc_url).await?;
    }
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

    // Which chain the bundle is for is recorded in its metadata, never inferred from the
    // env name. Confirm the endpoint agrees BEFORE anything is signed: the deployer address
    // is baked into some init code, so the same key is valid on every chain and a wrong
    // `--rpc` would otherwise receive real, correctly signed transactions. Mirrors the
    // `cast chain-id` preflight the Deploy workflow runs before it exports any secret.
    if let ReplayMode::Broadcast { rpc_url, .. } | ReplayMode::Verify { rpc_url } = &mode {
        let actual = get_provider(rpc_url)?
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
            deployer_plan::check_bundle(&bundle_dir, &metadata, &rpc_url).await?;
            fund_signers(&descriptor, &rpc_url, &env_cfg, deployer, &paths).await?;
            broadcast_impersonated(&rpc_url, &paths).await?;
            check_upgrade(
                &descriptor,
                &metadata.upgrade,
                CheckTarget::Fork,
                &env_cfg,
                &rpc_url,
                &paths,
                &args.executor_records,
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
                &metadata.upgrade,
                CheckTarget::Chain {
                    fork_block_pinned: metadata.l1.fork_block_pinned,
                },
                &env_cfg,
                &rpc_url,
                &paths,
                &args.executor_records,
            )
            .await?;
        }
        ReplayMode::Verify { rpc_url } => {
            check_upgrade(
                &descriptor,
                &metadata.upgrade,
                CheckTarget::Chain {
                    fork_block_pinned: metadata.l1.fork_block_pinned,
                },
                &env_cfg,
                &rpc_url,
                &paths,
                &args.executor_records,
            )
            .await?;
        }
    }
    logger::success("Done");
    Ok(())
}

// ─── a fork with the upgrade applied ──────────────────────────────────────

alloy::sol! {
    /// `GovernanceUpgradeTimer`: stage 0 starts it, stage 1 checks it.
    interface IGovernanceUpgradeTimer {
        function checkDeadline() external view;
        function deadline() external view returns (uint256);
    }
}

/// An anvil fork a deploy bundle's whole upgrade ran on. The fork stops when this is dropped.
pub struct UpgradedFork {
    anvil: alloy::node_bindings::AnvilInstance,
}

impl UpgradedFork {
    pub fn rpc_url(&self) -> String {
        self.anvil.endpoint()
    }
}

/// Fork `fork_url` at the height the deploy bundle in `bundle_dir` records and run its upgrade
/// there: every bundle of its manifest under impersonation, then the governance calls
/// of its `ecosystem.toml`. For preparing what follows an ecosystem upgrade (the chains' own
/// upgrades) before that upgrade has run on L1.
///
/// The bundle must be for `env` and, when given, `upgrade`. Generation checks run with
/// `replay-bundle --fork-url` on the checkout that produced the bundle.
/// `work_dir` receives the replay's `executed.json`.
pub async fn fork_with_upgrade(
    bundle_dir: &Path,
    env: &str,
    upgrade: Option<&str>,
    fork_url: &str,
    work_dir: &Path,
) -> anyhow::Result<UpgradedFork> {
    let bundle_dir = fs::canonicalize(bundle_dir)
        .with_context(|| format!("deploy bundle not found: {}", bundle_dir.display()))?;
    let metadata = verify_bundle_integrity(&bundle_dir)?;
    anyhow::ensure!(
        metadata.env == env,
        "the deploy bundle is for env {}, not {env}",
        metadata.env
    );
    if let Some(upgrade) = upgrade {
        anyhow::ensure!(
            metadata.upgrade == upgrade,
            "the deploy bundle is for upgrade {}, not {upgrade}",
            metadata.upgrade
        );
    }
    let env_cfg = EnvConfig::load(&metadata.env)?;
    let descriptor = UpgradeDescriptor::load_runnable(&metadata.upgrade)?;
    let deployer = metadata
        .deployer_address
        .ok_or_else(|| anyhow::anyhow!("bundle metadata has no deployer_address"))?;
    let paths = BundlePaths {
        manifest: bundle_dir.join(MANIFEST_FILE),
        ecosystem_toml: bundle_dir.join("ecosystem.toml"),
        work_dir: work_dir.to_path_buf(),
    };
    let governance = read_fork_governance(&paths.ecosystem_toml)?;
    logger::step(format!(
        "Replaying the {} upgrade of {} on a fork ({})",
        metadata.upgrade,
        metadata.env,
        bundle_dir.display()
    ));
    if metadata.l1.forked_at_block.is_none() {
        logger::warn("the bundle records no fork height; forking at the chain tip, which reverts if its contracts are deployed");
    }
    let anvil = start_fork(ANY_FREE_PORT, fork_url, metadata.l1.forked_at_block)?;
    let rpc_url = anvil.endpoint();
    let chain_id = get_provider(&rpc_url)?
        .get_chain_id()
        .await
        .context("eth_chainId on the fork")?;
    for warning in ensure_bundle_chain_id(metadata.l1.chain_id, chain_id, false)? {
        logger::warn(&warning);
    }
    fund_signers(&descriptor, &rpc_url, &env_cfg, deployer, &paths).await?;
    pin_base_fee(&rpc_url).await?;
    apply_upgrade_on_fork(
        &rpc_url,
        env_cfg.bridgehub(),
        env_cfg.governance_kind(),
        &paths,
        governance,
    )
    .await?;
    Ok(UpgradedFork { anvil })
}

/// Run a prepared ecosystem upgrade on the anvil fork at `rpc_url`: every bundle of the manifest
/// under impersonation, in order, then the governance calls of the `ecosystem.toml`.
/// The one implementation behind [`fork_with_upgrade`] and `ecosystem apply-upgrade-on-fork`.
/// The governance that sends is resolved first, so a `bridgehub` or governance kind that does
/// not match the fork fails before any bundle lands.
async fn apply_upgrade_on_fork(
    rpc_url: &str,
    bridgehub: Address,
    governance_kind: GovernanceKind,
    paths: &BundlePaths,
    governance: ForkGovernance,
) -> anyhow::Result<()> {
    let plan = match governance {
        ForkGovernance::Staged(stages) => {
            let governance =
                crate::common::l1_contracts::resolve_governance(rpc_url, bridgehub).await?;
            broadcast_manifest_impersonated(rpc_url, paths).await?;
            return execute_governance_stages(rpc_url, governance, &stages).await;
        }
        ForkGovernance::SingleBundle(plan) => plan,
    };
    let mut runner = ForgeRunner::on_existing_fork(&SharedRunArgs {
        l1_rpc_url: rpc_url.to_owned(),
        out: None,
        subdir: None,
        forge_args: Default::default(),
    })?;
    let sender = upgrade::governance_sender(&runner, bridgehub, governance_kind).await?;
    broadcast_manifest_impersonated(rpc_url, paths).await?;
    plan.execute(&mut runner, &sender, bridgehub, governance_kind)
        .await?;
    Ok(())
}

/// The caller's fork needs a zero base fee so a busy block cannot push fees above the fixed
/// replay gas price. [`fork_with_upgrade`] pins its own fork's base fee.
fn ensure_replayable_base_fee(next_base_fee: u128) -> anyhow::Result<()> {
    anyhow::ensure!(
        next_base_fee == 0,
        "the fork's next block has a base fee of {next_base_fee} wei. Start anvil with \
         `--block-base-fee-per-gas 0` so the base fee stays below the replay's fixed gas price"
    );
    Ok(())
}

/// `ecosystem apply-upgrade-on-fork`: the arguments name the fork and the prepared upgrade.
#[derive(Debug, Clone, Parser)]
pub struct ApplyUpgradeOnForkArgs {
    /// The anvil fork to run the upgrade on, started with `--auto-impersonate` and
    /// `--block-base-fee-per-gas 0`: the bundles' transactions are sent at a fixed gas price.
    /// Its fees and clock stay the caller's: only the timer's deadline
    /// moves the clock.
    #[clap(long)]
    pub l1_rpc_url: String,
    /// The ecosystem's Bridgehub, used to resolve governance.
    #[clap(long)]
    pub bridgehub: Address,
    /// Environment preset for the governance kind of a single-bundle package.
    /// Defaults to legacy Governance. Older staged packages are replayed by impersonation.
    #[clap(long)]
    pub env: Option<String>,
    /// `manifest.json` of the prepared upgrade (`upgrade-prepare-all --out <dir>` writes it).
    #[clap(long)]
    pub manifest: PathBuf,
    /// The TOML holding `[governance_calls]`: the prepared upgrade's `ecosystem.toml`.
    #[clap(long)]
    pub governance_toml: PathBuf,
    /// Directory for the replay's `executed.json`. Defaults to `fork-replay/` next to the manifest.
    #[clap(long)]
    pub out: Option<PathBuf>,
}

/// Run a prepared ecosystem upgrade on a fork the caller started, as [`fork_with_upgrade`] does
/// on its own. Start from before governance and use a separate output directory per fork.
pub async fn run_apply_upgrade_on_fork(args: ApplyUpgradeOnForkArgs) -> anyhow::Result<()> {
    let client: String = get_provider(&args.l1_rpc_url)?
        .raw_request("web3_clientVersion".into(), ())
        .await
        .context("web3_clientVersion on --l1-rpc-url")?;
    anyhow::ensure!(
        client.to_ascii_lowercase().starts_with("anvil"),
        "--l1-rpc-url is {client}, not anvil: this command impersonates the upgrade's signers"
    );
    let next_base_fee = get_provider(&args.l1_rpc_url)?
        .get_fee_history(1, alloy::eips::BlockNumberOrTag::Latest, &[])
        .await
        .context("eth_feeHistory on --l1-rpc-url")?
        .next_block_base_fee()
        .ok_or_else(|| anyhow::anyhow!("eth_feeHistory on --l1-rpc-url gave no base fee"))?;
    ensure_replayable_base_fee(next_base_fee)?;
    let governance_kind = args
        .env
        .as_deref()
        .map(EnvConfig::load)
        .transpose()?
        .map(|env| env.governance_kind())
        .unwrap_or_default();
    let manifest = fs::canonicalize(&args.manifest)
        .with_context(|| format!("manifest not found: {}", args.manifest.display()))?;
    let work_dir = match args.out {
        Some(out) => out,
        None => manifest
            .parent()
            .ok_or_else(|| anyhow::anyhow!("{} has no directory", manifest.display()))?
            .join("fork-replay"),
    };
    let paths = BundlePaths {
        manifest,
        ecosystem_toml: args.governance_toml,
        work_dir,
    };
    let governance = read_fork_governance(&paths.ecosystem_toml)?;
    let targets: BTreeSet<Address> = read_manifest(&paths.manifest)?
        .bundles
        .iter()
        .map(|bundle| bundle.target)
        .collect();
    for target in targets {
        set_balance(&args.l1_rpc_url, target).await?;
    }
    apply_upgrade_on_fork(
        &args.l1_rpc_url,
        args.bridgehub,
        governance_kind,
        &paths,
        governance,
    )
    .await
}

#[derive(Debug)]
enum ForkGovernance {
    Staged([Vec<GovernanceCall>; 3]),
    SingleBundle(Box<GovernanceReplay>),
}

fn read_fork_governance(path: &Path) -> anyhow::Result<ForkGovernance> {
    let toml = fs::read_to_string(path).with_context(|| format!("reading {}", path.display()))?;
    fork_governance(&toml, path).with_context(|| format!("parsing {}", path.display()))
}

/// Older deploy bundles carry three stages and nothing else in `[governance_calls]`.
/// Single-bundle packages carry the one `calls` (their loader refuses any other key) and use the
/// registry replay. A staged table with another key, or in a TOML with a registry summary, is
/// refused: either would replay with its package unchecked.
fn fork_governance(toml: &str, path: &Path) -> anyhow::Result<ForkGovernance> {
    const STAGES: [&str; 3] = ["stage0_calls", "stage1_calls", "stage2_calls"];
    let root: toml::Value = toml::from_str(toml).context("reading governance TOML")?;
    let calls = root
        .get("governance_calls")
        .and_then(toml::Value::as_table)
        .context("missing [governance_calls] table")?;
    if calls.contains_key("calls") {
        return Ok(ForkGovernance::SingleBundle(Box::new(
            GovernanceReplay::prepare(path, &root)?,
        )));
    }
    if let Some(key) = calls.keys().find(|key| !STAGES.contains(&key.as_str())) {
        anyhow::bail!(
            "[governance_calls] holds `{key}`: the staged format holds only {}",
            STAGES.join(", ")
        );
    }
    anyhow::ensure!(
        !has_registry_summary(&root),
        "a registry package's governance is its one `[governance_calls] calls`: this TOML carries \
         a registry summary but the staged format, which would replay it unchecked"
    );
    let stage = |key| {
        let encoded = calls
            .get(key)
            .and_then(toml::Value::as_str)
            .with_context(|| format!("missing [governance_calls] {key}"))?;
        decode_calls(encoded).with_context(|| format!("decoding [governance_calls] {key}"))
    };
    Ok(ForkGovernance::Staged([
        stage("stage0_calls")?,
        stage("stage1_calls")?,
        stage("stage2_calls")?,
    ]))
}

/// Send governance stages 0, 1 and 2 on the anvil fork at `rpc_url`, each
/// call from the governance contract itself (the Bridgehub's owner): the state a legacy
/// `Governance`'s `execute` or a ProtocolUpgradeHandler leaves, without the scheduling. Before a
/// `GovernanceUpgradeTimer.checkDeadline()` the fork's clock moves to the timer's deadline.
async fn execute_governance_stages(
    rpc_url: &str,
    governance: Address,
    stages: &[Vec<GovernanceCall>; 3],
) -> anyhow::Result<()> {
    use alloy::network::TransactionBuilder;
    use alloy::rpc::types::TransactionRequest;

    set_balance(rpc_url, governance).await?;
    let provider = get_provider(rpc_url)?;
    for (stage, calls) in stages.iter().enumerate() {
        logger::step(format!(
            "governance stage {stage}: {} call(s) from {governance:#x}",
            calls.len()
        ));
        for (i, call) in calls.iter().enumerate() {
            let what = format!("stage {stage} call {} to {:#x}", i + 1, call.target);
            if call.data == IGovernanceUpgradeTimer::checkDeadlineCall::SELECTOR {
                pass_timer_deadline(rpc_url, call.target).await?;
            }
            let request = TransactionRequest::default()
                .with_from(governance)
                .with_to(call.target)
                .with_value(call.value)
                .with_input(Bytes::from(call.data.clone()))
                .with_gas_limit(GOVERNANCE_CALL_GAS_LIMIT);
            let receipt = provider
                .send_transaction(request)
                .await
                .with_context(|| format!("{what} was rejected"))?
                .get_receipt()
                .await
                .with_context(|| format!("{what}: no receipt"))?;
            anyhow::ensure!(receipt.status(), "{what} reverted on the fork");
        }
    }
    Ok(())
}

/// Advance the fork's clock so that `timer.checkDeadline()` passes in the next block.
async fn pass_timer_deadline(rpc_url: &str, timer: Address) -> anyhow::Result<()> {
    let provider = get_provider(rpc_url)?;
    let deadline_data = provider
        .call(
            alloy::rpc::types::TransactionRequest::default()
                .to(timer)
                .input(IGovernanceUpgradeTimer::deadlineCall {}.abi_encode().into()),
        )
        .await
        .with_context(|| format!("GovernanceUpgradeTimer({timer:#x}).deadline()"))?;
    let deadline = IGovernanceUpgradeTimer::deadlineCall::abi_decode_returns(&deadline_data)
        .context("decoding deadline()")?;
    let now = provider
        .get_block_by_number(alloy::eips::BlockNumberOrTag::Latest)
        .await
        .context("eth_getBlockByNumber(latest)")?
        .ok_or_else(|| anyhow::anyhow!("the fork has no latest block"))?
        .header
        .timestamp;
    let deadline = u64::try_from(deadline).context("timer deadline does not fit u64")?;
    if now < deadline {
        crate::common::anvil::evm_increase_time_and_mine(rpc_url, deadline - now).await?;
    }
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
    fn replay_requires_a_zero_base_fee() {
        ensure_replayable_base_fee(0).unwrap();
        for base_fee in [1, 1_000_000_000, 2_000_000_000] {
            let refused = ensure_replayable_base_fee(base_fee)
                .unwrap_err()
                .to_string();
            assert!(refused.contains(&format!("{base_fee} wei")), "{refused}");
            assert!(refused.contains("--block-base-fee-per-gas 0"), "{refused}");
        }
    }

    #[test]
    fn governance_artifacts_use_their_release_replay_format() {
        use crate::common::governance_calls::{empty_calls_hex, encode_calls};
        let calls = vec![
            GovernanceCall {
                target: Address::repeat_byte(0x11),
                value: U256::ZERO,
                data: IGovernanceUpgradeTimer::checkDeadlineCall::SELECTOR.to_vec(),
            },
            GovernanceCall {
                target: Address::repeat_byte(0x22),
                value: U256::from(7),
                data: vec![0xde, 0xad, 0xbe, 0xef, 0x01],
            },
        ];
        let encoded = alloy::hex::encode_prefixed(encode_calls(&calls));
        let only = |byte| GovernanceCall {
            target: Address::repeat_byte(byte),
            value: U256::ZERO,
            data: vec![byte],
        };
        let (first, last) = (vec![only(0x01)], vec![only(0x03)]);
        let stage0_hex = alloy::hex::encode_prefixed(encode_calls(&first));
        let stage2_hex = alloy::hex::encode_prefixed(encode_calls(&last));
        let toml = format!(
            "[governance_calls]\nstage0_calls = \"{stage0_hex}\"\nstage1_calls = \"{encoded}\"\nstage2_calls = \"{stage2_hex}\""
        );
        let path = Path::new("ecosystem.toml");
        let ForkGovernance::Staged(stages) = fork_governance(&toml, path).unwrap() else {
            panic!("expected three governance stages");
        };
        for (decoded_stage, stage) in stages.iter().zip([&first, &calls, &last]) {
            assert_eq!(decoded_stage.len(), stage.len());
            for (decoded, call) in decoded_stage.iter().zip(stage) {
                assert_eq!(decoded.target, call.target);
                assert_eq!(decoded.value, call.value);
                assert_eq!(decoded.data, call.data);
            }
        }
        let empty = empty_calls_hex();
        let single = format!("[governance_calls]\ncalls = \"{encoded}\"");
        assert!(matches!(
            fork_governance(&single, path).unwrap(),
            ForkGovernance::SingleBundle(_)
        ));
        assert!(fork_governance(&single.replace(&encoded, "0x1234"), path).is_err());
        let missing_stage = format!("[governance_calls]\nstage0_calls = \"{empty}\"");
        assert!(fork_governance(&missing_stage, path)
            .unwrap_err()
            .to_string()
            .contains("stage1_calls"));
        for refused in ["0xzz", "0x1234"] {
            assert!(
                fork_governance(&toml.replace(&encoded, refused), path).is_err(),
                "{refused:?}"
            );
        }
    }

    /// A single-bundle package whose bundle lost its one executor leg is refused before either
    /// fork replay starts, not replayed as a plain bundle with its post-state unchecked.
    #[test]
    fn a_package_without_its_executor_leg_is_refused_before_the_fork_replay() {
        let toml = format!(
            "[core.registry]\ncore_transition_addr = \"{:#x}\"\n[governance_calls]\ncalls = \"{}\"",
            Address::repeat_byte(0xc7),
            crate::common::governance_calls::empty_calls_hex()
        );
        let err = fork_governance(&toml, Path::new("ecosystem.toml")).unwrap_err();
        assert!(
            format!("{err:#}").contains("neither kind of package"),
            "{err:#}"
        );
    }

    /// The two governance formats are disjoint: a registry package rewritten into the staged
    /// format, or a table mixing the two, is refused before either replay starts.
    #[test]
    fn the_fork_replay_takes_only_one_of_the_two_governance_formats() {
        let empty = crate::common::governance_calls::empty_calls_hex();
        let stages = format!(
            "[governance_calls]\nstage0_calls = \"{empty}\"\nstage1_calls = \"{empty}\"\nstage2_calls = \"{empty}\"\n"
        );
        let summary = format!(
            "core_transition_addr = \"{:#x}\"\n",
            Address::repeat_byte(0xc7)
        );
        let refused = [
            (
                format!("[core.registry]\n{summary}{stages}"),
                "registry summary",
            ),
            (
                format!("[ctms.zksync_os.registry]\n{summary}{stages}"),
                "registry summary",
            ),
            (
                format!("{stages}calls = \"{empty}\"\n"),
                "unknown field `stage0_calls`",
            ),
            (format!("{stages}extra = \"{empty}\"\n"), "holds `extra`"),
        ];
        for (toml, why) in refused {
            let err = fork_governance(&toml, Path::new("ecosystem.toml")).unwrap_err();
            assert!(format!("{err:#}").contains(why), "{toml}\n{err:#}");
        }
        assert!(matches!(
            fork_governance(&stages, Path::new("ecosystem.toml")).unwrap(),
            ForkGovernance::Staged(_)
        ));
    }

    /// Either governance format's replay resolves the governance it sends as before the
    /// manifest's bundles land: when it cannot, no bundle is broadcast.
    #[tokio::test]
    async fn a_fork_replay_resolves_its_governance_before_broadcasting() {
        use crate::common::governance_calls::encode_calls;

        let calls = [GovernanceCall {
            target: Address::repeat_byte(0x11),
            value: U256::ZERO,
            data: vec![0x01],
        }];
        let encoded = alloy::hex::encode_prefixed(encode_calls(&calls));
        let single = format!("[governance_calls]\ncalls = \"{encoded}\"");
        let staged = format!(
            "[governance_calls]\nstage0_calls = \"{encoded}\"\nstage1_calls = \"{encoded}\"\nstage2_calls = \"{encoded}\""
        );
        for (toml, unresolved) in [(single, "governance owner"), (staged, "bridgehub.owner()")] {
            let governance = fork_governance(&toml, Path::new("ecosystem.toml")).unwrap();
            let dir = tempfile::tempdir().unwrap();
            let paths = BundlePaths {
                manifest: dir.path().join(MANIFEST_FILE),
                ecosystem_toml: dir.path().join("ecosystem.toml"),
                work_dir: dir.path().join("fork-replay"),
            };
            let error = apply_upgrade_on_fork(
                "http://127.0.0.1:1",
                Address::ZERO,
                GovernanceKind::Legacy,
                &paths,
                governance,
            )
            .await
            .unwrap_err();
            assert!(format!("{error:#}").contains(unresolved), "{error:#}");
            assert!(
                !paths.work_dir.exists(),
                "the manifest was broadcast before the governance was resolved"
            );
        }
    }

    #[test]
    fn replay_preflight_refuses_a_registry_bundle_without_its_ctm() {
        use crate::common::governance_calls::encode_calls;

        let calls = [GovernanceCall {
            target: Address::repeat_byte(0x11),
            value: U256::ZERO,
            data: alloy::primitives::keccak256(b"migrate()")[..4].to_vec(),
        }];
        let encoded = alloy::hex::encode_prefixed(encode_calls(&calls));
        let summary = format!("[governance_calls]\ncalls = \"{encoded}\"");
        let error = fork_governance(&summary, Path::new("ecosystem.toml")).unwrap_err();
        assert!(format!("{error:#}").contains("[ctms] missing"), "{error:#}");
    }

    #[test]
    fn source_provenance_excludes_generated_outputs_but_tracks_inputs() {
        let repo = tempfile::tempdir().unwrap();
        let input = format!("l1-contracts/upgrade-envs/{DEFAULT_UPGRADE}/mainnet.toml");
        let output =
            format!("l1-contracts/upgrade-envs/{DEFAULT_UPGRADE}/output/mainnet/ecosystem.toml");
        let (input, output) = (input.as_str(), output.as_str());
        let source = "l1-contracts/contracts/Example.sol";
        let simulation = "l1-contracts/dev/simulation/UpgradeSimulation.s.sol";
        for path in [input, output, source, simulation] {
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
        assert_eq!(
            contracts_commit(repo.path(), None),
            try_capture("git", &["rev-parse", "HEAD"], repo.path()).unwrap()
        );
        write(&repo.path().join(output), "regenerated\n");
        assert!(
            status().is_empty(),
            "generated TOML must not mark sources dirty"
        );
        for path in [input, source, simulation] {
            write(&repo.path().join(path), "changed\n");
            assert!(
                status().contains(path),
                "modified input must mark sources dirty: {path}"
            );
            write(&repo.path().join(path), "original\n");
            assert!(status().is_empty());
        }

        // In the image, which has no repository: its own commit.
        assert_eq!(contracts_commit(repo.path(), Some("abc")), "abc");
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
            contracts_worktree_dirty: Some(false),
            all_contracts_hashes_sha256: "0".repeat(64),
            l1: L1Provenance {
                chain_id: Some(1),
                forked_at_block: Some(1),
                fork_block_pinned: false,
            },
            deployer_address: Some(TARGET.parse().unwrap()),
            zk_governance_commit: None,
            protocol_ops_image: None,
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

    /// A verifier-only bundle is refused before anything is forked, as the other pipeline
    /// commands refuse it: this branch has no script to prepare or check it with.
    #[tokio::test]
    async fn the_fork_replay_refuses_a_verifier_only_bundle() {
        let Ok(root) = paths::resolve_l1_contracts_path() else {
            return; // no checkout around the test binary
        };
        if root
            .join(
                crate::common::upgrade_descriptor::VERIFIER_ONLY_SCRIPT
                    .split(':')
                    .next()
                    .unwrap(),
            )
            .is_file()
        {
            return;
        }
        let bundle = valid_bundle();
        let metadata_path = bundle.path().join(BUNDLE_METADATA_FILE);
        let mut metadata: DeployBundleMetadata =
            serde_json::from_str(&fs::read_to_string(&metadata_path).unwrap()).unwrap();
        metadata.upgrade = "v0.33.2-verifier".to_string();
        write(
            &metadata_path,
            &serde_json::to_string_pretty(&metadata).unwrap(),
        );
        let work = tempfile::tempdir().unwrap();
        let error = fork_with_upgrade(
            bundle.path(),
            "stage",
            None,
            "http://127.0.0.1:1",
            work.path(),
        )
        .await
        .err()
        .expect("a verifier-only bundle must be refused");
        assert!(
            format!("{error:#}").contains("v0.33.2-verifier is a verifier-only upgrade"),
            "{error:#}"
        );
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
        for env in [
            "stage",
            "testnet",
            "mainnet",
            "adi",
            "testnet3",
            "stage3",
            "zksync-os-mainnet",
        ] {
            let cfg = EnvConfig::load(env).unwrap_or_else(|e| panic!("{env}: {e:#}"));
            assert_ne!(cfg.bridgehub(), Address::ZERO, "{env}: bridgehub is unset");
            assert!(
                !cfg.ctms().is_empty(),
                "{env}: no [[ctm_contracts.ctms]] entries"
            );
            assert!(anvil_port(env).is_ok(), "{env}: no anvil port assigned");
        }
        // Read by a `prepare-all` release only; stage3 and zksync-os-mainnet have run
        // verifier-only upgrades so far.
        for env in ["stage", "testnet", "mainnet", "adi", "testnet3"] {
            let cfg = EnvConfig::load(env).unwrap();
            assert!(
                cfg.zk_token_asset_id().is_some(),
                "{env}: zk_token_asset_id is unset"
            );
            assert!(
                cfg.testnet_verifier().is_some(),
                "{env}: testnet_verifier is unset"
            );
        }
    }

    #[test]
    fn accepts_a_bundle_whose_files_match_their_digests() {
        let dir = valid_bundle();
        let metadata = verify_bundle_integrity(dir.path()).unwrap();
        assert_eq!(metadata.files.len(), 3);
    }

    #[test]
    fn zk_governance_commit_is_the_images() {
        let image = || Some("image".to_string());
        assert_eq!(zk_governance_commit(None, None).unwrap(), None);
        assert_eq!(
            zk_governance_commit(Some("flag"), None).unwrap().as_deref(),
            Some("flag")
        );
        assert_eq!(
            zk_governance_commit(None, image()).unwrap().as_deref(),
            Some("image")
        );
        assert_eq!(
            zk_governance_commit(Some("image"), image())
                .unwrap()
                .as_deref(),
            Some("image")
        );
        assert!(zk_governance_commit(Some("flag"), image()).is_err());
    }

    #[test]
    fn image_fields_are_optional_in_the_metadata() {
        let bundle = tempfile::tempdir().unwrap();
        let mut metadata = write_metadata(bundle.path(), &[]);
        let json = serde_json::to_value(&metadata).unwrap();
        assert!(json.get("protocol_ops_image").is_none());
        let parsed: DeployBundleMetadata = serde_json::from_value(json).unwrap();
        assert_eq!(parsed.protocol_ops_image, None);

        // As generated in the image: no worktree to call dirty.
        metadata.protocol_ops_image = Some(ImageProvenance {
            reference: "ghcr.io/matter-labs/protocol-ops:tag".into(),
            digest: Some(format!(
                "ghcr.io/matter-labs/protocol-ops@sha256:{}",
                "a".repeat(64)
            )),
        });
        metadata.contracts_worktree_dirty = None;
        let json = serde_json::to_value(&metadata).unwrap();
        assert!(json.get("contracts_worktree_dirty").is_none());
        let parsed: DeployBundleMetadata = serde_json::from_value(json).unwrap();
        assert_eq!(parsed.protocol_ops_image, metadata.protocol_ops_image);
        assert_eq!(parsed.contracts_worktree_dirty, None);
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
        assert_eq!(
            metadata.contracts_worktree_dirty,
            Some(true),
            "a non-git directory must count as dirty"
        );
        assert!(bundle.join(BUNDLE_METADATA_FILE).is_file());
        verify_bundle_integrity(&bundle).unwrap();
    }

    // A regeneration after the deployment: the prepare skipped every contract, so the manifest
    // is empty. It packs into a bundle that passes the integrity check and records the pin.
    #[test]
    fn packs_an_empty_manifest_when_everything_is_deployed() {
        let dir = tempfile::tempdir().unwrap();
        let output = dir.path().join("output");
        let repo = dir.path().join("repository");
        write(&repo.join("AllContractsHashes.json"), "[]");
        write(&output.join("ecosystem.toml"), "old_protocol_version = 1\n");
        write(&output.join(MANIFEST_FILE), r#"{"bundles":[]}"#);
        let Ok(env_cfg) = EnvConfig::load("stage") else {
            return; // no checkout around the test binary
        };
        let provenance = BundleProvenance {
            deployer: Some(TARGET.parse().unwrap()),
            forked_at_block: Some(42),
            fork_block_pinned: true,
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
        assert_eq!(files, ["ecosystem.toml", MANIFEST_FILE]);
        assert!(metadata.l1.fork_block_pinned);
        assert!(
            verify_bundle_integrity(&bundle)
                .unwrap()
                .l1
                .fork_block_pinned
        );
    }

    // Bundles packed before `fork_block_pinned` existed were all generated at a recorded height
    // and load as not pinned, which keeps their real-chain check strict.
    #[test]
    fn a_bundle_without_fork_block_pinned_loads_as_not_pinned() {
        let l1: L1Provenance =
            serde_json::from_str(r#"{"chain_id":1,"forked_at_block":7}"#).unwrap();
        assert!(!l1.fork_block_pinned);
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
            executor_records: Vec::new(),
        };
        assert!(replay_mode(&base).is_err(), "--rpc alone must be rejected");
        assert!(replay_mode(&ReplayBundleArgs {
            verify_only: true,
            ..base.clone()
        })
        .is_ok());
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

    // ─── verify-bootstrap inputs ────────────────────────────────────────────

    /// The reviewer inputs a package does not record come from the env config the bundle was
    /// generated from: the governance owner, every declared CREATE2 salt and the env itself.
    #[test]
    fn package_verification_takes_its_reviewer_inputs_from_the_env_config() {
        for env in ["stage", "testnet", "mainnet", "zksync-os-mainnet"] {
            let cfg = match EnvConfig::load(env) {
                Ok(cfg) => cfg,
                // no checkout around the test binary
                Err(_) if crate::common::paths::resolve_l1_contracts_path().is_err() => return,
                Err(e) => panic!("{env}: {e:#}"),
            };
            let record = PathBuf::from("output-deploy-l1.toml");
            let args = package_verification_args(
                &cfg,
                "http://localhost:8545",
                Path::new("ecosystem.toml"),
                std::slice::from_ref(&record),
            )
            .unwrap();
            assert_eq!(
                args.expected_governance_owner,
                cfg.owner_address().unwrap(),
                "{env}"
            );
            let core_salt = cfg.create2_factory_salt_for_upgrade().unwrap();
            assert!(core_salt.is_some(), "{env}: no core salt declared");
            for salt in core_salt.into_iter().chain(
                cfg.create2_factory_salt_for_upgrade_per_ctm()
                    .unwrap()
                    .into_values(),
            ) {
                assert!(args.create2_salts.contains(&salt), "{env}: {salt} missing");
            }
            assert_eq!(args.env.as_deref(), Some(env));
            // The Bridgehub is the env's own.
            assert_eq!(args.expected_bridgehub, None);
            assert_eq!(args.executor_records, vec![record]);
        }
    }
}

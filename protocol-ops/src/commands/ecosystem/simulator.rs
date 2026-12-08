use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use alloy::eips::BlockId;
use alloy::hex;
use alloy::primitives::{Address, U256};
use alloy::sol_types::SolCall;
use anyhow::Context;
use clap::Parser;
use serde::{Deserialize, Serialize};

use crate::common::call_description::{tagged, Describer, Names};
use crate::common::ethereum::get_provider;
use crate::common::execution_runbook;
use crate::common::governance_calls::{decode_calls, GovernanceCall, GovernanceCallsTable};
use crate::common::logger;
use crate::common::tx_origin;
use crate::types::L1Network;
use crate::upgrade_verification::registry::package::ctm_proxy_admin_split_of;

alloy::sol! {
    struct ChainAdminCall {
        address target;
        uint256 value;
        bytes data;
    }

    #[sol(rpc)]
    interface ICtmOwner {
        function owner() external view returns (address);
    }

    interface ChainAdminAbi {
        function multicall(ChainAdminCall[] _calls, bool _requireSuccess) external payable;
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, Parser)]
pub struct GovernanceTomlToSimulatorArgs {
    #[clap(flatten)]
    #[serde(flatten)]
    pub topology: crate::common::EcosystemArgs,

    /// Path to a protocol-ops governance TOML. Defaults to
    /// `<current upgrade-env dir>/output/<env>/ecosystem.toml`
    /// when `--env` is set — that's where `upgrade-prepare-all` writes the
    /// merged TOML (canonical tracked path).
    #[clap(long)]
    pub governance_toml: Option<PathBuf>,

    /// Transaction-simulator network name. Defaults to `mainnet` for an
    /// `--env` on L1 mainnet, otherwise `sepolia`.
    #[clap(long)]
    pub network: Option<String>,

    /// Sender to put into every transaction. Defaults to the `owner()` of the
    /// TOML's `state_transition.chain_type_manager_proxy` when `--l1-rpc-url`
    /// is set (the governance that sends the stages), otherwise to the env's
    /// `owner_address` from `<current upgrade-env dir>/<env>.toml`.
    #[clap(long)]
    pub from: Option<Address>,

    /// L1 RPC URL to read the default `--from` from.
    #[clap(long)]
    pub l1_rpc_url: Option<String>,

    /// Block to read the default `--from` at (default: latest).
    #[clap(long, requires = "l1_rpc_url")]
    pub block: Option<u64>,

    /// Optional output JSON path. When omitted, JSON is printed to stdout.
    #[clap(long)]
    pub out: Option<PathBuf>,

    /// Optional `prepare/manifest.json` path. When set, every **Camp-B**
    /// bundle from the manifest is prepended to the simulator output: one
    /// entry per surviving Safe tx, tagged `bundle_<index>`,
    /// `from = bundle.target` (impersonated by the sim). Camp-B = signer
    /// we don't hold a key for.
    ///
    /// **Camp-A bundles are dropped entirely** — those are signed by an EOA
    /// we hold (passed via `--camp-a-signers`). Phase 2 of the regen pipeline
    /// broadcasts them to real Sepolia; the sim's fork inherits their effects
    /// from chain tip. Re-running them in the sim would revert (legacy-Gov
    /// `OperationMustBePending()`, already-deployed CREATE2 collisions, …).
    /// See `contracts/.claude/skills/regenerate-upgrade-calldata/SKILL.md`
    /// ("Core principle") for the full reasoning.
    ///
    /// Defaults to `<env-out>/prepare/manifest.json` when `--env` is set and
    /// the manifest exists. Pass an explicit path to override.
    #[clap(long)]
    pub include_manifest: Option<PathBuf>,

    /// EOAs we hold private keys for. Bundles whose `target` (Safe signer) is
    /// in this set are classified Camp A and dropped from the sim — phase 2
    /// broadcasts them to real Sepolia. Comma-separated, e.g.
    /// `--camp-a-signers 0xAAA...,0xBBB...`. When omitted, we fall back to
    /// detecting Camp A as "any signer that signs at least one CREATE2-factory
    /// call" (heuristic — fine for v31 stage where our only EOA happens to be
    /// the CREATE2 deployer, but an explicit list is safer).
    #[clap(long, value_delimiter = ',', num_args = 1..)]
    pub camp_a_signers: Vec<Address>,

    /// Acknowledge a checked tag that this artifact deliberately does not carry.
    ///
    /// Unless a transaction already carries the tag, emits an empty-calldata
    /// `alreadyExecuted` placeholder tagged `<tag>`, which the
    /// transaction-simulator records without sending, so its provenance check finds the tag and
    /// the reviewer sees that the work exists elsewhere — for v33 that is the per-chain upgrade,
    /// which `protocol_ops chain upgrade` produces as its own bundle because it needs
    /// preconditions (a recorded priority-op lower bound, an upgrade timestamp) that a single
    /// generated call cannot express.
    ///
    /// Repeatable: `--ack test_upgrade_chain_zkos`.
    #[clap(long = "ack", num_args = 1..)]
    pub acks: Vec<String>,

    /// When set, write a curated, machine-independent **sim-inputs** set to this
    /// directory instead of emitting the sim JSON: a normalized `manifest.json`
    /// (just `bundles[]` — no `metadata[]`, which embeds local paths / the RPC
    /// URL / timestamps) plus the referenced Camp-B `*.safe.json` bundles.
    /// Camp-A (deployer) bundles are dropped, mirroring the sim's own
    /// classification, so the copied set is exactly what the emit consumes.
    ///
    /// This is the handoff artifact: the v31 regen box commits `<dir>` alongside
    /// `ecosystem.toml` (the v33 generate workflow keeps it in its run's artifact),
    /// and a later emit reproduces the sim from that set alone.
    /// See `.claude/skills/fix-calldata-bug`. Short-circuits sim emission.
    #[clap(long)]
    pub emit_sim_inputs: Option<PathBuf>,
}

/// Minimal view of `[ctms.<flavor>.ctm_admin_calls]` used only to derive the bundle tag for the matching manifest entry.
#[derive(Debug, Deserialize)]
struct CtmAdminCallsSection {
    chain_admin: Address,
    server_notifier_handover: String,
}

#[derive(Debug, Default, Deserialize)]
struct CtmFlavorSection {
    #[serde(default)]
    ctm_admin_calls: Option<CtmAdminCallsSection>,
}

#[derive(Debug, Deserialize)]
struct GovernanceCallsToml {
    governance_calls: GovernanceCallsTable,
    #[serde(default)]
    test_upgrade_calls: BTreeMap<String, String>,
    /// Per-CTM flavor sections used to label ChainAdmin manifest bundles.
    #[serde(default)]
    ctms: BTreeMap<String, CtmFlavorSection>,
}

/// Maps CTM flavor names (as they appear in the TOML) to the simulator tag.
const CTM_ADMIN_CALLS_FLAVOR_TAGS: &[(&str, &str)] = &[
    ("era", "ctm_admin_calls_era"),
    ("zksync_os", "ctm_admin_calls_zkos"),
];

type CtmAdminCallsTagKey = (Address, String);
type CtmAdminCallsTags = Vec<(CtmAdminCallsTagKey, String)>;

/// Builds `(chain_admin, multicall_calldata) → simulator tag` entries from the parsed TOML, one
/// per `server_notifier_handover` call: the prepare runs each of them as its own one-call
/// `ChainAdmin.multicall` (`AdminFunctions.executeOwnableCallsWithWraps`). Testnet uses the same
/// ChainAdmin for multiple CTM flavors, so the address alone is not enough to distinguish Era and
/// ZKsync OS admin-call bundles.
fn build_ctm_admin_calls_tags(parsed: &GovernanceCallsToml) -> anyhow::Result<CtmAdminCallsTags> {
    let mut tags = Vec::new();
    for (flavor, tag) in CTM_ADMIN_CALLS_FLAVOR_TAGS {
        if let Some(ctm) = parsed.ctms.get(*flavor) {
            if let Some(ref section) = ctm.ctm_admin_calls {
                let calls = decode_calls(&section.server_notifier_handover).with_context(|| {
                    format!("decoding ctm_admin_calls.server_notifier_handover for flavor {flavor}")
                })?;
                for call in calls {
                    tags.push((
                        (section.chain_admin, encode_chain_admin_multicall(call)),
                        tag.to_string(),
                    ));
                }
            }
        }
    }
    Ok(tags)
}

/// `ChainAdmin.multicall([call], true)`, the shape `AdminFunctions` broadcasts one CTM-admin call in.
fn encode_chain_admin_multicall(call: GovernanceCall) -> String {
    let calldata = ChainAdminAbi::multicallCall {
        _calls: vec![ChainAdminCall {
            target: call.target,
            value: call.value,
            data: call.data.into(),
        }],
        _requireSuccess: true,
    }
    .abi_encode();
    format!("0x{}", hex::encode(calldata))
}

fn ctm_admin_calls_tag<'a>(tags: &'a CtmAdminCallsTags, tx: &SafeBundleTx) -> Option<&'a str> {
    tags.iter()
        .find(|((to, data), _)| *to == tx.to && data == &tx.data)
        .map(|(_, tag)| tag.as_str())
}

#[derive(Debug, Serialize)]
struct SimulatorTransaction {
    description: String,
    network: String,
    from: String,
    to: String,
    data: String,
    value: String,
    #[serde(rename = "valueToMint", skip_serializing_if = "Option::is_none")]
    value_to_mint: Option<String>,
    /// Transaction-simulator-only escape hatch for per-chain upgrade tests.
    /// When set, the simulator mutates the forked chain diamond storage so
    /// `totalBatchesExecuted == totalBatchesVerified == totalBatchesCommitted`
    /// before sending the tx. This must stay limited to `test_upgrade_*`
    /// transactions; it is not a real proposal action and must not be used for
    /// governance/bundle/create-chain calls.
    #[serde(
        rename = "emulateAllBatchesExecuted",
        skip_serializing_if = "Option::is_none"
    )]
    emulate_all_batches_executed: Option<bool>,
    /// DiamondProxy whose batch counters the simulator should override. Needed when the diamond
    /// cut is wrapped — a real per-chain upgrade goes through `ChainAdmin.multicall`, so `to` is
    /// the ChainAdmin and the counters live somewhere else entirely.
    #[serde(
        rename = "emulateAllBatchesExecutedFor",
        skip_serializing_if = "Option::is_none"
    )]
    emulate_all_batches_executed_for: Option<String>,
    tag: String,
    /// Recorded but not sent: the simulator skips the entry. Used for the placeholder that stands
    /// in for a checked tag an artifact deliberately does not carry (`--ack`).
    #[serde(rename = "alreadyExecuted", skip_serializing_if = "Option::is_none")]
    already_executed: Option<bool>,
}

/// Canonical Arachnid CREATE2 factory — same on every chain. A bundle whose
/// signer issues even one call to this address is a deployer ("Camp-A")
/// bundle; its signer is presumed to be an EOA we hold a key for and
/// belongs to phase 2 (real-chain broadcast), not the sim.
const CREATE2_FACTORY: &str = "0x4e59b44847b379578588920ca78fbf26c0b4956c";

/// ETH minted to the governance sender (PUH) with its first call: it
/// creates the impersonated account on the fork and covers the `value` of any
/// call in the bundle, such as a `requestL2TransactionDirect{value: y}` /
/// `...TwoBridges{value: y}` priority request. 10 ETH is well above the
/// aggregate `priority_txs_l2_gas_limit * max_expected_l1_gas_price` budget
/// of the L1→L2 requests a v31-shaped governance bundle carries.
///
/// Denominated in **whole ETH**, like `valueToMint` itself: the simulator
/// reads that field with `ethers.parseEther`.
const GOVERNANCE_SENDER_FUND_ETH: &str = "10";

/// Simulator tag of the governance bundle's transactions.
const GOVERNANCE_TAG: &str = "governance";

/// Simulator tag of the `[ctms.*.ctm_proxy_admin_split]` transactions governance runs before the
/// bundle.
const CTM_PROXY_ADMIN_SPLIT_TAG: &str = "ctm_proxy_admin_split";

/// Subset of `prepare/manifest.json` needed to walk every Safe bundle.
#[derive(Debug, Deserialize)]
struct PrepareManifest {
    bundles: Vec<ManifestBundle>,
}

#[derive(Debug, Deserialize)]
struct ManifestBundle {
    file: String,
    index: u32,
    #[serde(default)]
    steps: Vec<String>,
    target: Address,
}

/// Subset of a per-bundle Safe transaction file (Safe `TransactionBuilder`
/// schema). We only consume `to`, `value`, and `data`.
#[derive(Debug, Deserialize)]
struct SafeBundleFile {
    transactions: Vec<SafeBundleTx>,
}

#[derive(Debug, Deserialize)]
struct SafeBundleTx {
    to: Address,
    #[serde(default)]
    value: Option<String>,
    data: String,
}

pub async fn run(args: GovernanceTomlToSimulatorArgs) -> anyhow::Result<()> {
    let env_cfg = args.topology.env_config()?;

    let governance_toml = match args.governance_toml {
        Some(path) => path,
        None => {
            let cfg = env_cfg.as_ref().ok_or_else(|| {
                anyhow::anyhow!("--governance-toml is required unless --env is set")
            })?;
            cfg.protocol_ops_out_dir().join("ecosystem.toml")
        }
    };

    let network = args.network.unwrap_or_else(|| {
        env_cfg
            .as_ref()
            .filter(|cfg| matches!(cfg.l1_network(), Ok(L1Network::Mainnet)))
            .map(|_| "mainnet".to_string())
            .unwrap_or_else(|| "sepolia".to_string())
    });

    // Resolve manifest path: explicit `--include-manifest` wins; otherwise
    // auto-discover. Normally prefer `<env-out>/sim-inputs/manifest.json` (the
    // machine-independent handoff set) over the per-run `<env-out>/prepare/manifest.json`.
    // BUT when *producing* sim-inputs (`--emit-sim-inputs`), source from `prepare/`
    // first — reading from `sim-inputs/` while `write_sim_inputs` truncates those same
    // files would self-overwrite the source to 0 bytes.
    // Both sit next to the governance TOML, in the output directory of the upgrade it belongs to.
    let manifest_path = match args.include_manifest {
        Some(path) => Some(path),
        None => governance_toml.parent().and_then(|base| {
            let sim_inputs = base.join("sim-inputs").join("manifest.json");
            let prepare = base.join("prepare").join("manifest.json");
            let candidates = if args.emit_sim_inputs.is_some() {
                [prepare, sim_inputs]
            } else {
                [sim_inputs, prepare]
            };
            candidates.into_iter().find(|p| p.is_file())
        }),
    };

    let ecosystem: toml::Table = toml::from_str(
        &fs::read_to_string(&governance_toml)
            .with_context(|| format!("failed to read {}", governance_toml.display()))?,
    )
    .with_context(|| format!("failed to parse {}", governance_toml.display()))?;
    let from = match (args.from, &args.l1_rpc_url) {
        (Some(addr), _) => addr,
        (None, Some(l1_rpc_url)) => ctm_owner(&ecosystem, l1_rpc_url, args.block).await?,
        (None, None) => match env_cfg.as_ref() {
            Some(cfg) => cfg.owner_address()?,
            None => None,
        }
        .ok_or_else(|| {
            anyhow::anyhow!(
                "--from is required unless --l1-rpc-url is set or --env resolves an owner_address"
            )
        })?,
    };
    let mut names = env_cfg.as_ref().map(Names::from_env).unwrap_or_default();
    names.add_ecosystem_toml(&ecosystem);
    let mut describer = Describer::new(
        names,
        env_cfg
            .as_ref()
            .map(|cfg| cfg.permanent.core_contracts.governance_kind),
    )
    .labelling_unknown_functions();

    // `--emit-sim-inputs`: write the curated, machine-independent sim-inputs set
    // and stop. This is the regen's handoff step — it has the prepare manifest
    // right there; a later emit reproduces the sim from the copied set.
    if let Some(sim_inputs_dir) = args.emit_sim_inputs.as_ref() {
        let manifest = manifest_path.as_ref().ok_or_else(|| {
            anyhow::anyhow!(
                "--emit-sim-inputs needs a manifest; none found (pass --include-manifest or run with --env after prepare)"
            )
        })?;
        write_sim_inputs(manifest, &args.camp_a_signers, sim_inputs_dir)?;
        write_sim_inputs_runbook(sim_inputs_dir, env_cfg.as_ref(), &mut describer)?;
        return Ok(());
    }

    // Parse the ecosystem TOML once up-front to identify CTM admin calls by
    // exact ChainAdmin calldata. This keeps shared-ChainAdmin environments
    // distinguishable and lets us emit CTM calls in TOML flavor order.
    let ctm_admin_calls_tags: CtmAdminCallsTags = {
        let content = fs::read_to_string(&governance_toml)
            .with_context(|| format!("failed to read {}", governance_toml.display()))?;
        let parsed: GovernanceCallsToml = toml::from_str(&content)
            .with_context(|| format!("failed to parse {}", governance_toml.display()))?;
        build_ctm_admin_calls_tags(&parsed)?
    };

    // Manifest bundles come FIRST (Camp-B setup the sim impersonates), then
    // the governance bundle. Order matters: setup writes the state
    // (pendingOwner, verifier registry, etc.) that the gov calls then read.
    let mut transactions = Vec::new();
    if let Some(ref manifest) = manifest_path {
        logger::info(format!(
            "Including manifest bundles from {}",
            manifest.display()
        ));
        let extra = manifest_to_simulator_transactions(
            manifest,
            &network,
            &args.camp_a_signers,
            &mut describer,
            &ctm_admin_calls_tags,
        )
        .with_context(|| format!("failed to expand manifest bundles {}", manifest.display()))?;
        transactions.extend(extra);
    }
    let governance =
        governance_toml_to_simulator_transactions(&governance_toml, &network, from, &mut describer)
            .with_context(|| {
                format!(
                    "failed to convert governance TOML {}",
                    governance_toml.display()
                )
            })?;
    transactions.extend(governance);
    for tx in &mut transactions {
        tx.description = tagged(&tx.tag, &tx.description);
    }

    let placeholders = ack_placeholders(&transactions, &args.acks, &network, from);
    transactions.extend(placeholders);

    let body = serde_json::to_string_pretty(&transactions)?;

    if let Some(out) = args.out {
        if let Some(parent) = out.parent() {
            fs::create_dir_all(parent)
                .with_context(|| format!("failed to create output dir {}", parent.display()))?;
        }
        fs::write(&out, format!("{body}\n"))
            .with_context(|| format!("failed to write {}", out.display()))?;
    } else {
        println!("{body}");
    }

    Ok(())
}

/// Acknowledgement placeholders, appended last: an inert `alreadyExecuted` entry for each `acks` tag
/// that `transactions` do not carry, which the simulator records without sending. Empty calldata
/// keeps it from ever standing for a real call; `to` is the governance sender so the entry is
/// well-formed without naming a contract it does not touch.
fn ack_placeholders(
    transactions: &[SimulatorTransaction],
    acks: &[String],
    network: &str,
    from: Address,
) -> Vec<SimulatorTransaction> {
    let mut placeholders = Vec::new();
    for tag in acks {
        let tag = tag.trim_start_matches("ack_");
        if transactions
            .iter()
            .chain(&placeholders)
            .any(|tx| tx.tag == tag)
        {
            logger::info(format!("{tag} is in the artifact: no placeholder"));
            continue;
        }
        logger::info(format!("Acknowledging absent tag {tag}"));
        placeholders.push(SimulatorTransaction {
            description: format!(
                "Placeholder: {tag} is absent from this artifact. The per-chain upgrades are the \
                 separate per-chain scenarios (tags chain_upgrade_<chainId>_schedule and \
                 chain_upgrade_<chainId>_execute)."
            ),
            network: network.to_string(),
            from: format!("{from:#x}"),
            to: format!("{from:#x}"),
            data: "0x".to_string(),
            value: "0".to_string(),
            value_to_mint: None,
            emulate_all_batches_executed: None,
            emulate_all_batches_executed_for: None,
            tag: tag.to_string(),
            already_executed: Some(true),
        });
    }
    placeholders
}

/// Write a curated, machine-independent **sim-inputs** set into `out_dir`:
/// a normalized `manifest.json` (only `bundles[]` — no `metadata[]`, which
/// embeds local paths / the RPC URL / timestamps) plus the referenced Camp-B
/// `*.safe.json` bundles, copied verbatim. Camp-A (deployer) bundles are
/// dropped — same classification as [`manifest_to_simulator_transactions`] —
/// so the copied set is exactly what the emit consumes.
///
/// Bundle `file` fields stay bare filenames resolved relative to the manifest
/// dir, so the copied set is portable: hand `out_dir` off (committed or as a run
/// artifact) and a later emit reproduces the sim from it. See the fix-calldata-bug skill.
fn write_sim_inputs(
    manifest_path: &Path,
    explicit_camp_a: &[Address],
    out_dir: &Path,
) -> anyhow::Result<()> {
    let manifest_dir = manifest_path.parent().ok_or_else(|| {
        anyhow::anyhow!("manifest path has no parent: {}", manifest_path.display())
    })?;
    let manifest: PrepareManifest = serde_json::from_str(
        &fs::read_to_string(manifest_path)
            .with_context(|| format!("failed to read {}", manifest_path.display()))?,
    )
    .with_context(|| format!("failed to parse {}", manifest_path.display()))?;

    // Load every bundle so we can classify Camp-A and copy Camp-B.
    let mut loaded: Vec<(ManifestBundle, SafeBundleFile)> =
        Vec::with_capacity(manifest.bundles.len());
    for bundle in manifest.bundles {
        let bundle_path = manifest_dir.join(&bundle.file);
        let bundle_file: SafeBundleFile = serde_json::from_str(
            &fs::read_to_string(&bundle_path)
                .with_context(|| format!("failed to read bundle {}", bundle_path.display()))?,
        )
        .with_context(|| format!("failed to parse bundle {}", bundle_path.display()))?;
        loaded.push((bundle, bundle_file));
    }

    // Camp-A classification — mirrors `manifest_to_simulator_transactions`:
    // explicit `--camp-a-signers` wins, else auto-detect "signs at least one
    // CREATE2-factory call".
    let camp_a: std::collections::HashSet<Address> = if !explicit_camp_a.is_empty() {
        explicit_camp_a.iter().copied().collect()
    } else {
        loaded
            .iter()
            .filter(|(_, bf)| {
                bf.transactions
                    .iter()
                    .any(|tx| format!("{:#x}", tx.to) == CREATE2_FACTORY)
            })
            .map(|(b, _)| b.target)
            .collect()
    };
    // The CREATE2-presence heuristic silently fails when prepare runs against a
    // fork where the contracts are already deployed (no CREATE2 calls in the
    // deployer's bundle) — the deployer then leaks into sim-inputs as Camp-B.
    // Zero detected Camp-A signers is almost always that bug: fail loudly so the
    // caller passes `--camp-a-signers <deployer>` rather than ship a wrong set.
    if explicit_camp_a.is_empty() && camp_a.is_empty() {
        anyhow::bail!(
            "no Camp-A signers detected (CREATE2-presence heuristic found none) — the \
             deployer would leak into sim-inputs. Re-run with explicit --camp-a-signers <deployer EOA> \
             (e.g. the broadcast signer). This commonly happens when prepare ran against an \
             already-deployed fork tip."
        );
    }

    fs::create_dir_all(out_dir)
        .with_context(|| format!("failed to create sim-inputs dir {}", out_dir.display()))?;

    let mut kept = Vec::new();
    for (bundle, _) in &loaded {
        if camp_a.contains(&bundle.target) {
            continue;
        }
        // Copy the Camp-B safe.json verbatim (bare filename → portable).
        let src = manifest_dir.join(&bundle.file);
        let dst = out_dir.join(&bundle.file);
        fs::copy(&src, &dst)
            .with_context(|| format!("failed to copy {} -> {}", src.display(), dst.display()))?;
        kept.push(serde_json::json!({
            "index": bundle.index,
            "file": bundle.file,
            "target": format!("{:#x}", bundle.target),
            "steps": bundle.steps.clone(),
        }));
    }

    let manifest_out = out_dir.join("manifest.json");
    let normalized = serde_json::to_string_pretty(&serde_json::json!({ "bundles": kept }))?;
    fs::write(&manifest_out, format!("{normalized}\n"))
        .with_context(|| format!("failed to write {}", manifest_out.display()))?;
    logger::info(format!(
        "Wrote {} Camp-B sim-input bundle(s) + normalized manifest to {}",
        kept.len(),
        out_dir.display()
    ));
    Ok(())
}

/// `owner()` of the governance TOML's `state_transition.chain_type_manager_proxy`: the governance
/// that sends the stages, a ProtocolUpgradeHandler or a legacy Governance.
async fn ctm_owner(
    ecosystem: &toml::Table,
    l1_rpc_url: &str,
    block: Option<u64>,
) -> anyhow::Result<Address> {
    let ctm: Address = ecosystem
        .get("state_transition")
        .and_then(|section| section.get("chain_type_manager_proxy"))
        .and_then(|value| value.as_str())
        .context("the governance TOML has no state_transition.chain_type_manager_proxy")?
        .parse()
        .context("state_transition.chain_type_manager_proxy is not an address")?;
    ICtmOwner::new(ctm, get_provider(l1_rpc_url)?)
        .owner()
        .block(block.map_or(BlockId::latest(), BlockId::number))
        .call()
        .await
        .with_context(|| format!("CTM {ctm:#x} owner()"))
}

/// Args for `ecosystem manifest-to-simulator`.
#[derive(Debug, Clone, Serialize, Deserialize, Parser)]
pub struct ManifestToSimulatorArgs {
    /// One or more `manifest.json` files produced by protocol-ops commands that emit Safe
    /// bundles. Repeat to compose a scenario from several steps, in the order given — the
    /// per-chain upgrade is `chain set-upgrade-timestamp` followed by `chain upgrade`, and the
    /// simulator replays them in sequence on one fork.
    #[clap(long, num_args = 1..)]
    pub manifest: Vec<PathBuf>,

    /// Transaction-simulator network name.
    #[clap(long, default_value = "sepolia")]
    pub network: String,

    /// Tag applied to every emitted transaction, e.g. `chain_upgrade_8022833`. A
    /// `chain set-upgrade-timestamp` bundle's txs get `_schedule` appended and a `chain upgrade`
    /// bundle's `_execute`, so the scenario shows the two phases of the rollout apart.
    #[clap(long)]
    pub tag: String,

    /// EOAs we hold keys for. Their bundles are dropped: the fork inherits their effect from
    /// chain tip, and replaying them reverts. See `--camp-a-signers` on
    /// `governance-toml-to-simulator`.
    #[clap(long, value_delimiter = ',', num_args = 1..)]
    pub camp_a_signers: Vec<Address>,

    /// DiamondProxy whose batch counters the simulator should override before each emitted
    /// transaction.
    ///
    /// A per-chain upgrade's diamond cut reverts `NotAllBatchesExecuted()` on a fork of a live
    /// chain, which normally has a few committed-but-unexecuted batches; a real rollout waits for
    /// them. The simulator can paper over that, but its helper overrides storage on the
    /// transaction's `to`, and a real per-chain upgrade is wrapped in `ChainAdmin.multicall` — so
    /// the diamond has to be named here.
    #[clap(long)]
    pub emulate_all_batches_executed_for: Option<Address>,

    /// L1 RPC URL of `--network`. Needed when a bundle ends with `assertTxOrigin()`: it names
    /// who sends that call (`tx_origin::authorized_origin`).
    #[clap(long)]
    pub l1_rpc_url: Option<String>,

    /// Output JSON path. Printed to stdout when omitted.
    #[clap(long)]
    pub out: Option<PathBuf>,
}

/// `1e18`, as the divisor between wei and whole ETH.
const WEI_PER_ETH: u64 = 1_000_000_000_000_000_000;

/// Render a wei amount as the decimal-ETH string the transaction-simulator expects.
///
/// The simulator parses this field with `ethers.parseEther`, i.e. it reads it as whole ETH — the
/// sibling `valueToMint: "1"` means one ETH, not one wei. Everything upstream of here counts in
/// wei: Safe bundles serialise `value` as a decimal wei string and governance `Call.value` is a
/// `U256` of wei. Passing either through unconverted multiplies it by 1e18, so a one-wei call
/// would simulate as a one-ETH call. Every call this tool emits today is value-0, where the bug
/// is invisible; this makes it correct for the ones that are not.
fn wei_to_eth_decimal(wei: U256) -> String {
    let divisor = U256::from(WEI_PER_ETH);
    let whole = wei / divisor;
    let frac = wei % divisor;
    if frac.is_zero() {
        return whole.to_string();
    }
    // 18 fractional digits, zero-padded, then trimmed — exact, no floating point.
    let frac = format!("{frac:018}");
    format!("{whole}.{}", frac.trim_end_matches('0'))
}

/// Same, for a Safe bundle's `value` field: a decimal (or `0x`-prefixed) wei string.
fn safe_bundle_value_to_eth_decimal(raw: Option<&str>) -> anyhow::Result<String> {
    let Some(raw) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok("0".to_string());
    };
    let wei = if let Some(hex) = raw.strip_prefix("0x").or_else(|| raw.strip_prefix("0X")) {
        U256::from_str_radix(hex, 16)
    } else {
        U256::from_str_radix(raw, 10)
    }
    .with_context(|| format!("Safe bundle `value` is not a wei amount: {raw:?}"))?;
    Ok(wei_to_eth_decimal(wei))
}

/// Convert a protocol-ops Safe-bundle manifest straight into a transaction-simulator scenario.
///
/// `governance-toml-to-simulator` builds a scenario out of an ecosystem artifact. A per-chain
/// upgrade has no artifact — it is generated per chain by `chain upgrade`, whose output is a Safe
/// bundle — so this converts that bundle directly. The result is not covered by the era-contracts
/// provenance check (there is no TOML to re-derive it from); the ecosystem scenario acknowledges
/// the gap with an `--ack` placeholder and the reviewer checks this file on its own terms.
pub async fn run_manifest_to_simulator(args: ManifestToSimulatorArgs) -> anyhow::Result<()> {
    let mut names = Names::default();
    for manifest in &args.manifest {
        let raw: serde_json::Value = serde_json::from_str(
            &fs::read_to_string(manifest)
                .with_context(|| format!("failed to read {}", manifest.display()))?,
        )
        .with_context(|| format!("failed to parse {}", manifest.display()))?;
        if let Some(metadata) = raw["metadata"].as_array() {
            names.add_chain_manifest_metadata(metadata);
        }
    }
    let mut describer = Describer::new(names, None);
    let mut transactions = Vec::new();
    for manifest in &args.manifest {
        let phases = bundle_phases(manifest)?;
        let mut batch = manifest_to_simulator_transactions(
            manifest,
            &args.network,
            &args.camp_a_signers,
            &mut describer,
            // A per-chain manifest carries no `ctm_admin_calls` entry to tag.
            &CtmAdminCallsTags::new(),
        )?;
        anyhow::ensure!(
            !batch.is_empty(),
            "no Camp-B bundles in {} — every bundle was classified Camp A, so there is nothing \
             for the simulator to impersonate",
            manifest.display()
        );
        logger::info(format!(
            "{}: {} transaction(s)",
            manifest.display(),
            batch.len()
        ));
        // `manifest_to_simulator_transactions` tags each tx `bundle_<index>`; swap that for the
        // caller's tag plus the bundle's phase, so the scenario reads schedule-then-execute.
        for tx in &mut batch {
            let phase = tx
                .tag
                .strip_prefix("bundle_")
                .and_then(|index| index.parse::<u32>().ok())
                .and_then(|index| phases.get(&index).copied());
            tx.tag = match phase {
                Some(phase) => format!("{}_{phase}", args.tag),
                None => args.tag.clone(),
            };
        }
        transactions.append(&mut batch);
    }
    let mut origins = BTreeMap::new();
    for asserter in transactions.iter().filter_map(assertion_target) {
        if let std::collections::btree_map::Entry::Vacant(entry) = origins.entry(asserter) {
            let rpc_url = args.l1_rpc_url.as_deref().with_context(|| {
                format!("a bundle ends with assertTxOrigin() on {asserter:#x}: pass --l1-rpc-url")
            })?;
            entry.insert(tx_origin::authorized_origin(rpc_url, asserter).await?);
        }
    }
    send_assertions_from(&mut transactions, &origins);
    for tx in &mut transactions {
        tx.description = tagged(&tx.tag, &tx.description);
        if let Some(diamond) = args.emulate_all_batches_executed_for {
            tx.emulate_all_batches_executed = Some(true);
            tx.emulate_all_batches_executed_for = Some(format!("{diamond:#x}"));
        }
    }

    let body = serde_json::to_string_pretty(&transactions)?;
    match args.out {
        Some(out) => {
            if let Some(parent) = out.parent() {
                fs::create_dir_all(parent)?;
            }
            fs::write(&out, format!("{body}\n"))?;
            logger::info(format!(
                "Wrote {} transaction(s) to {}",
                transactions.len(),
                out.display()
            ));
        }
        None => println!("{body}"),
    }
    Ok(())
}

/// The asserter `tx` calls when it is `assertTxOrigin()`.
fn assertion_target(tx: &SimulatorTransaction) -> Option<Address> {
    let data = hex::decode(tx.data.trim_start_matches("0x")).ok()?;
    if !tx_origin::is_assertion(&data) {
        return None;
    }
    tx.to.parse().ok()
}

/// Send each `assertTxOrigin()` from `origins[asserter]` instead of its bundle's sender, from
/// which it reverts. The origin's first transaction mints it gas money.
fn send_assertions_from(
    transactions: &mut [SimulatorTransaction],
    origins: &BTreeMap<Address, Address>,
) {
    let mut funded = std::collections::HashSet::new();
    for tx in transactions {
        let Some(origin) = assertion_target(tx).and_then(|asserter| origins.get(&asserter)) else {
            continue;
        };
        tx.from = format!("{origin:#x}");
        tx.value_to_mint = funded.insert(*origin).then(|| "1".to_string());
    }
}

/// The phase a per-chain bundle plays in the rollout, keyed by its manifest step:
/// `chain set-upgrade-timestamp` schedules the upgrade with the server, `chain upgrade` executes
/// the cut. Other steps have no phase and keep the bare tag.
fn chain_bundle_phase(steps: &[String]) -> Option<&'static str> {
    match steps {
        [step] if step == "chain.set-upgrade-timestamp" => Some("schedule"),
        [step] if step == "chain.upgrade" => Some("execute"),
        _ => None,
    }
}

/// [`chain_bundle_phase`] of every bundle in `manifest_path`, keyed by bundle index.
fn bundle_phases(
    manifest_path: &Path,
) -> anyhow::Result<std::collections::HashMap<u32, &'static str>> {
    let manifest: PrepareManifest = serde_json::from_str(
        &fs::read_to_string(manifest_path)
            .with_context(|| format!("failed to read {}", manifest_path.display()))?,
    )
    .with_context(|| format!("failed to parse {}", manifest_path.display()))?;
    Ok(manifest
        .bundles
        .iter()
        .filter_map(|b| chain_bundle_phase(&b.steps).map(|phase| (b.index, phase)))
        .collect())
}

/// Write `EXECUTE.md` next to the sim-inputs directory: the copy-into-MetaMask runbook of the
/// Camp-B bundles, which their signers send by hand, each labelled with what it does. Nothing is
/// written when no Camp-B bundle is left.
fn write_sim_inputs_runbook(
    sim_inputs_dir: &Path,
    env_cfg: Option<&crate::common::env_config::EnvConfig>,
    describer: &mut Describer,
) -> anyhow::Result<()> {
    let manifest_path = sim_inputs_dir.join("manifest.json");
    let manifest: PrepareManifest = serde_json::from_str(
        &fs::read_to_string(&manifest_path)
            .with_context(|| format!("failed to read {}", manifest_path.display()))?,
    )
    .with_context(|| format!("failed to parse {}", manifest_path.display()))?;
    if manifest.bundles.is_empty() {
        logger::info("No Camp-B bundles, so no execution runbook");
        return Ok(());
    }
    let path = execution_runbook::default_runbook_path(sim_inputs_dir)?;
    let options = execution_runbook::LoadOptions {
        chain_id: env_cfg.and_then(|cfg| cfg.l1_chain_id()),
        env: env_cfg.map(|cfg| cfg.env.clone()),
        names: describer.names().as_map().clone(),
        ..Default::default()
    };
    let mut runbook = execution_runbook::load(sim_inputs_dir, &path, &options)?;
    for tx in &mut runbook.txs {
        tx.label = describer.describe_call(tx.to, &tx.data)?;
    }
    execution_runbook::write(&runbook, &path)?;
    logger::info(format!("Wrote execution runbook {}", path.display()));
    Ok(())
}

/// Walk `manifest.json`, drop every Camp-A bundle entirely, then emit one
/// [`SimulatorTransaction`] per Camp-B tx with `from = bundle.target` (sim
/// impersonates) and `tag = "bundle_<index>"`. Bundle and intra-bundle order
/// are preserved. No per-tx filter — L1→L2 priority calls stay in the JSON
/// for sec-review visibility even if they revert at execution.
///
/// Camp-A classification:
/// - explicit list via `--camp-a-signers` when non-empty, or
/// - fallback heuristic: "any signer that signs at least one CREATE2-factory
///   call". Fine for v31 stage where the only key we hold is the same EOA
///   that signs all CREATE2 deploys; for other envs pass the list explicitly.
fn manifest_to_simulator_transactions(
    manifest_path: &Path,
    network: &str,
    explicit_camp_a: &[Address],
    describer: &mut Describer,
    ctm_admin_calls_tags: &CtmAdminCallsTags,
) -> anyhow::Result<Vec<SimulatorTransaction>> {
    let manifest_dir = manifest_path.parent().ok_or_else(|| {
        anyhow::anyhow!("manifest path has no parent: {}", manifest_path.display())
    })?;
    let manifest_str = fs::read_to_string(manifest_path)
        .with_context(|| format!("failed to read {}", manifest_path.display()))?;
    let manifest: PrepareManifest = serde_json::from_str(&manifest_str)
        .with_context(|| format!("failed to parse {}", manifest_path.display()))?;

    // Pre-load every bundle file once — we may walk twice (signer auto-detect
    // + emission), and second-pass disk reads would be wasted I/O.
    let mut loaded: Vec<(&ManifestBundle, SafeBundleFile)> =
        Vec::with_capacity(manifest.bundles.len());
    for bundle in &manifest.bundles {
        let bundle_path = manifest_dir.join(&bundle.file);
        let bundle_str = fs::read_to_string(&bundle_path)
            .with_context(|| format!("failed to read bundle {}", bundle_path.display()))?;
        let bundle_file: SafeBundleFile = serde_json::from_str(&bundle_str)
            .with_context(|| format!("failed to parse bundle {}", bundle_path.display()))?;
        loaded.push((bundle, bundle_file));
    }

    // Resolve Camp-A signers — explicit list wins. Fallback heuristic:
    // "signs at least one CREATE2-factory call" classifies the address that
    // appears as `target` in any deployer bundle.
    let camp_a_signers: std::collections::HashSet<Address> = if !explicit_camp_a.is_empty() {
        explicit_camp_a.iter().copied().collect()
    } else {
        let mut auto: std::collections::HashSet<Address> = std::collections::HashSet::new();
        for (bundle, bundle_file) in &loaded {
            let touches_create2 = bundle_file
                .transactions
                .iter()
                .any(|tx| format!("{:#x}", tx.to) == CREATE2_FACTORY);
            if touches_create2 {
                auto.insert(bundle.target);
            }
        }
        auto
    };

    if !camp_a_signers.is_empty() {
        let pretty: Vec<String> = camp_a_signers.iter().map(|a| format!("{a:#x}")).collect();
        let source = if explicit_camp_a.is_empty() {
            "auto-detected via CREATE2-presence"
        } else {
            "from --camp-a-signers"
        };
        logger::info(format!(
            "Camp-A signers ({source}, broadcast in phase 2, dropped from sim): {}",
            pretty.join(", ")
        ));
    }

    // Emit Camp-B bundles in full — including any L1→L2 priority requests.
    // Earlier behavior dropped `approve` / `requestL2TransactionDirect` /
    // `...TwoBridges` on the grounds that the impersonated signer can't have
    // ZK base-token balance on a local fork, but that hid governance intent
    // from the sec-review surface. Keep them in the JSON; execution may
    // revert without a `tokenMint`-style primitive, but the record is what
    // reviewers need.
    //
    // Track which signers we've already minted ETH for so the first tx of
    // each impersonated signer carries a small `valueToMint` — without it
    // the fork's account is empty and tx-simulator reverts with
    // `Insufficient funds for gas * price + value`.
    let mut funded_signers: std::collections::HashSet<Address> = std::collections::HashSet::new();
    let mut out = Vec::new();
    for (bundle, bundle_file) in &loaded {
        if camp_a_signers.contains(&bundle.target) {
            continue;
        }
        let kept: Vec<&SafeBundleTx> = bundle_file.transactions.iter().collect();
        if kept.is_empty() {
            continue;
        }
        let kept_total = kept.len();
        let label = if bundle.steps.is_empty() {
            "(no steps)".to_string()
        } else {
            bundle.steps.join(",")
        };
        let ordered_ctm_admin_txs: Vec<&SafeBundleTx> = ctm_admin_calls_tags
            .iter()
            .filter_map(|((expected_to, expected_data), _)| {
                kept.iter()
                    .copied()
                    .find(|tx| tx.to == *expected_to && tx.data == *expected_data)
            })
            .collect();
        let mut ordered_ctm_admin_txs = ordered_ctm_admin_txs.into_iter();
        for tx in kept {
            let tx = if ctm_admin_calls_tag(ctm_admin_calls_tags, tx).is_some() {
                ordered_ctm_admin_txs.next().unwrap_or(tx)
            } else {
                tx
            };
            let value_to_mint = if funded_signers.insert(bundle.target) {
                Some("1".to_string())
            } else {
                None
            };
            let _ = (label.as_str(), kept_total); // kept for `tag` parity; not used in description
            let data = alloy::hex::decode(tx.data.trim_start_matches("0x"))
                .with_context(|| format!("bundle {} tx data is not hex", bundle.index))?;
            let description = describer.describe_call(tx.to, &data)?;
            out.push(SimulatorTransaction {
                description,
                network: network.to_string(),
                from: format!("{:#x}", bundle.target),
                to: format!("{:#x}", tx.to),
                data: tx.data.clone(),
                value: safe_bundle_value_to_eth_decimal(tx.value.as_deref())?,
                value_to_mint,
                emulate_all_batches_executed: None,
                emulate_all_batches_executed_for: None,
                tag: ctm_admin_calls_tag(ctm_admin_calls_tags, tx)
                    .map(str::to_string)
                    .unwrap_or_else(|| format!("bundle_{}", bundle.index)),
                already_executed: None,
            });
        }
    }
    Ok(out)
}

fn governance_toml_to_simulator_transactions(
    path: &PathBuf,
    network: &str,
    from: Address,
    describer: &mut Describer,
) -> anyhow::Result<Vec<SimulatorTransaction>> {
    let content =
        fs::read_to_string(path).with_context(|| format!("failed to read {}", path.display()))?;
    let root: toml::Value =
        toml::from_str(&content).with_context(|| format!("failed to parse {}", path.display()))?;
    let parsed: GovernanceCallsToml = root
        .clone()
        .try_into()
        .with_context(|| format!("failed to parse {}", path.display()))?;
    let bundle = decode_calls(&parsed.governance_calls.calls)
        .context("failed to decode [governance_calls] calls")?;
    let split = ctm_proxy_admin_split_of(&root, &bundle)?;

    let mut out = governance_transactions(
        split,
        CTM_PROXY_ADMIN_SPLIT_TAG,
        false,
        network,
        from,
        describer,
    )?;
    let funded = !out.is_empty();
    out.extend(governance_transactions(
        bundle,
        GOVERNANCE_TAG,
        funded,
        network,
        from,
        describer,
    )?);
    append_test_upgrade_calls(&mut out, &parsed.test_upgrade_calls, network, describer)?;
    Ok(out)
}

/// The tags of the simulator transactions an `ecosystem.toml` becomes, in order.
#[cfg(test)]
pub(super) fn simulator_transaction_tags(path: &PathBuf) -> anyhow::Result<Vec<String>> {
    let txs = governance_toml_to_simulator_transactions(
        path,
        "l1",
        Address::ZERO,
        &mut Describer::new(Names::default(), None).labelling_unknown_functions(),
    )?;
    Ok(txs.into_iter().map(|tx| tx.tag).collect())
}

/// One simulator transaction tagged `tag` per call of a governance execution, sent by `from`.
/// Unless the sender is already `funded`, the first one mints [`GOVERNANCE_SENDER_FUND_ETH`] to
/// it; no other mints.
fn governance_transactions(
    calls: Vec<GovernanceCall>,
    tag: &str,
    funded: bool,
    network: &str,
    from: Address,
    describer: &mut Describer,
) -> anyhow::Result<Vec<SimulatorTransaction>> {
    let mut out = Vec::with_capacity(calls.len());
    for (idx, call) in calls.into_iter().enumerate() {
        let description = describer.describe_call(call.target, &call.data)?;
        out.push(SimulatorTransaction {
            description,
            network: network.to_string(),
            from: format!("{from:#x}"),
            to: format!("{:#x}", call.target),
            data: format!("0x{}", hex::encode(&call.data)),
            value: wei_to_eth_decimal(call.value),
            value_to_mint: (idx == 0 && !funded).then(|| GOVERNANCE_SENDER_FUND_ETH.to_string()),
            emulate_all_batches_executed: None,
            emulate_all_batches_executed_for: None,
            tag: tag.to_string(),
            already_executed: None,
        });
    }
    Ok(out)
}

fn append_test_upgrade_calls(
    out: &mut Vec<SimulatorTransaction>,
    test_upgrade_calls: &BTreeMap<String, String>,
    network: &str,
    describer: &mut Describer,
) -> anyhow::Result<()> {
    for (tag, encoded_calls) in test_upgrade_calls {
        if !tag.starts_with("test_") || tag.ends_with("_caller") {
            continue;
        }

        let caller_key = format!("{tag}_caller");
        let caller = test_upgrade_calls
            .get(&caller_key)
            .with_context(|| format!("missing [test_upgrade_calls].{caller_key}"))?
            .parse::<Address>()
            .with_context(|| format!("invalid [test_upgrade_calls].{caller_key} address"))?;
        let calls = decode_calls(encoded_calls)
            .with_context(|| format!("failed to decode [test_upgrade_calls].{tag}"))?;
        let emulate_all_batches_executed = tag.starts_with("test_upgrade_").then_some(true);

        for call in calls {
            let data_hex = format!("0x{}", hex::encode(&call.data));
            let description = describer.describe_call(call.target, &call.data)?;
            out.push(SimulatorTransaction {
                description,
                network: network.to_string(),
                from: format!("{caller:#x}"),
                to: format!("{:#x}", call.target),
                data: data_hex,
                value: wei_to_eth_decimal(call.value),
                value_to_mint: Some("1".to_string()),
                emulate_all_batches_executed,
                emulate_all_batches_executed_for: None,
                tag: tag.to_string(),
                already_executed: None,
            });
        }
    }

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::common::governance_calls::{encode_calls, GovernanceCall};
    use crate::upgrade_verification::registry::package::MIGRATE_SELECTOR;
    use alloy::primitives::U256;

    /// The one bundle becomes one transaction per call, all tagged `governance` and sent by the
    /// governance sender, with the sender funded once — on the first call — for the bundle's
    /// value-bearing calls. No time warps: nothing in the bundle waits on a deadline.
    #[test]
    fn the_governance_bundle_is_one_tagged_run_funded_once() {
        let from = Address::repeat_byte(0x99);
        let calls = [
            GovernanceCall {
                target: Address::repeat_byte(0x22),
                value: U256::ZERO,
                data: vec![0xde, 0xad, 0xbe, 0xef],
            },
            GovernanceCall {
                target: Address::repeat_byte(0x33),
                value: U256::from(7),
                data: vec![0x01, 0x02, 0x03, 0x04],
            },
        ];
        let txs = governance_transactions(
            calls.to_vec(),
            GOVERNANCE_TAG,
            false,
            "l1",
            from,
            &mut Describer::new(Names::default(), None).labelling_unknown_functions(),
        )
        .unwrap();
        assert_eq!(txs.len(), 2);
        for (tx, call) in txs.iter().zip(&calls) {
            assert_eq!(tx.tag, GOVERNANCE_TAG);
            assert_eq!(tx.from, format!("{from:#x}"));
            assert_eq!(tx.to, format!("{:#x}", call.target));
            assert_eq!(tx.value, wei_to_eth_decimal(call.value));
        }
        assert_eq!(
            txs[0].value_to_mint.as_deref(),
            Some(GOVERNANCE_SENDER_FUND_ETH)
        );
        assert_eq!(txs[1].value_to_mint, None);
        let json = serde_json::to_string(&txs).unwrap();
        assert!(!json.contains("timeIncrease"), "{json}");
    }

    fn split_package(bundle: &[GovernanceCall], split: &[GovernanceCall], from: Address) -> String {
        format!(
            "[governance_calls]\ncalls = \"0x{}\"\n\n\
             [ctms.zksync_os.ctm_proxy_admin_split]\n\
             ecosystem_proxy_admin = \"{}\"\nctm_proxy_admin = \"{}\"\ngovernance = \"{}\"\n\
             calls = \"0x{}\"\n",
            hex::encode(encode_calls(bundle)),
            Address::repeat_byte(0xE0),
            Address::repeat_byte(0xC0),
            from,
            hex::encode(encode_calls(split)),
        )
    }

    fn simulate(toml: String, from: Address) -> anyhow::Result<Vec<SimulatorTransaction>> {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("ecosystem.toml");
        fs::write(&path, toml).unwrap();
        governance_toml_to_simulator_transactions(
            &path,
            "l1",
            from,
            &mut Describer::new(Names::default(), None).labelling_unknown_functions(),
        )
    }

    fn call(target: u8, data: &[u8]) -> GovernanceCall {
        GovernanceCall {
            target: Address::repeat_byte(target),
            value: U256::ZERO,
            data: data.to_vec(),
        }
    }

    /// A pending CTM-domain ProxyAdmin split runs first under its own tag and takes the one mint;
    /// the bundle after it mints nothing.
    #[test]
    fn a_pending_split_runs_first_and_takes_the_one_mint() {
        let from = Address::repeat_byte(0x99);
        let split = [
            call(0xE0, &[0x7e, 0xff, 0x27, 0x5e]),
            call(0xE0, &[0x7e, 0xff, 0x27, 0x5e]),
        ];
        let migrate = call(0x55, &MIGRATE_SELECTOR);
        let txs = simulate(split_package(&[migrate], &split, from), from).unwrap();
        let tags: Vec<&str> = txs.iter().map(|tx| tx.tag.as_str()).collect();
        assert_eq!(
            tags,
            [
                CTM_PROXY_ADMIN_SPLIT_TAG,
                CTM_PROXY_ADMIN_SPLIT_TAG,
                GOVERNANCE_TAG
            ]
        );
        let mints: Vec<Option<&str>> = txs.iter().map(|tx| tx.value_to_mint.as_deref()).collect();
        assert_eq!(mints, [Some(GOVERNANCE_SENDER_FUND_ETH), None, None]);
        assert!(txs.iter().all(|tx| tx.from == format!("{from:#x}")));
        assert!(
            txs[1].description.starts_with("[unlabelled] call to "),
            "{}",
            txs[1].description
        );
    }

    /// Only a bootstrap package's review verifies a split, so the simulator refuses one beside a
    /// bundle that runs no `migrate()`.
    #[test]
    fn a_split_outside_a_bootstrap_package_is_refused() {
        let from = Address::repeat_byte(0x99);
        let split = [call(0xE0, &[0x7e, 0xff, 0x27, 0x5e])];
        let err = simulate(split_package(&[call(0x22, &[0xaa])], &split, from), from).unwrap_err();
        assert!(
            format!("{err:#}").contains("runs no bootstrap edge (`migrate()`)"),
            "{err:#}"
        );
        assert!(simulate(split_package(&[call(0x22, &[0xaa])], &[], from), from).is_ok());
    }

    #[test]
    fn separately_generated_probes_preserve_simulation_actions() {
        let admin = Address::repeat_byte(0x11);
        let target = Address::repeat_byte(0x22);
        let data = vec![0xde, 0xad, 0xbe, 0xef];
        let encoded = format!(
            "0x{}",
            hex::encode(encode_calls(&[GovernanceCall {
                target,
                value: U256::ZERO,
                data: data.clone(),
            }]))
        );
        let mut probes = BTreeMap::new();
        for tag in ["test_create_chain_zkos", "test_upgrade_chain_zkos"] {
            probes.insert(tag.to_owned(), encoded.clone());
            probes.insert(format!("{tag}_caller"), format!("{admin:#x}"));
        }
        let mut txs = Vec::new();
        append_test_upgrade_calls(
            &mut txs,
            &probes,
            "l1",
            &mut Describer::new(Names::default(), None).labelling_unknown_functions(),
        )
        .unwrap();
        assert_eq!(txs.len(), 2);
        for tx in &txs {
            assert_eq!(tx.from, format!("{admin:#x}"));
            assert_eq!(tx.to, format!("{target:#x}"));
            assert_eq!(tx.data, format!("0x{}", hex::encode(&data)));
            assert_eq!(tx.value, "0");
        }
        assert_eq!(txs[0].tag, "test_create_chain_zkos");
        assert_eq!(txs[0].emulate_all_batches_executed, None);
        assert_eq!(txs[1].tag, "test_upgrade_chain_zkos");
        assert_eq!(txs[1].emulate_all_batches_executed, Some(true));
    }
}

#[cfg(test)]
mod value_conversion_tests {
    use super::*;

    /// The case from the PR review: a Safe call carrying one wei must not
    /// simulate as one ETH.
    #[test]
    fn one_wei_is_not_one_eth() {
        assert_eq!(
            safe_bundle_value_to_eth_decimal(Some("1")).unwrap(),
            "0.000000000000000001"
        );
    }

    #[test]
    fn zero_and_absent_both_render_zero() {
        assert_eq!(safe_bundle_value_to_eth_decimal(None).unwrap(), "0");
        assert_eq!(safe_bundle_value_to_eth_decimal(Some("0")).unwrap(), "0");
        assert_eq!(safe_bundle_value_to_eth_decimal(Some("  ")).unwrap(), "0");
        assert_eq!(wei_to_eth_decimal(U256::ZERO), "0");
    }

    #[test]
    fn whole_eth_has_no_fractional_part() {
        assert_eq!(wei_to_eth_decimal(U256::from(WEI_PER_ETH)), "1");
        assert_eq!(
            wei_to_eth_decimal(U256::from(WEI_PER_ETH) * U256::from(42)),
            "42"
        );
    }

    #[test]
    fn fractional_amounts_are_exact_and_trimmed() {
        // 1.5 ETH
        assert_eq!(
            wei_to_eth_decimal(U256::from(1_500_000_000_000_000_000u64)),
            "1.5"
        );
        // 0.1 ETH — the classic binary-float trap; must be exact.
        assert_eq!(
            wei_to_eth_decimal(U256::from(100_000_000_000_000_000u64)),
            "0.1"
        );
    }

    #[test]
    fn hex_values_are_accepted() {
        // Safe bundles are decimal, but tolerate 0x rather than parsing it wrongly.
        assert_eq!(
            safe_bundle_value_to_eth_decimal(Some("0xde0b6b3a7640000")).unwrap(),
            "1"
        );
    }

    #[test]
    fn a_non_numeric_value_is_an_error_not_a_silent_zero() {
        assert!(safe_bundle_value_to_eth_decimal(Some("1 ether")).is_err());
    }

    /// Round-trips through the simulator's own reading of the field: whatever
    /// we emit, `parseEther` must give back the wei we started from.
    #[test]
    fn round_trips_through_parse_ether_semantics() {
        for wei in [
            0u64,
            1,
            999,
            100_000_000_000_000_000,
            WEI_PER_ETH,
            2_500_000_000_000_000_001,
        ] {
            let s = wei_to_eth_decimal(U256::from(wei));
            let (whole, frac) = match s.split_once('.') {
                Some((w, f)) => (w, format!("{f:0<18}")),
                None => (s.as_str(), "0".repeat(18)),
            };
            let back = U256::from_str_radix(whole, 10).unwrap() * U256::from(WEI_PER_ETH)
                + U256::from_str_radix(&frac, 10).unwrap();
            assert_eq!(back, U256::from(wei), "round-trip failed for {wei} -> {s}");
        }
    }
}

#[cfg(test)]
mod chain_phase_tests {
    use super::*;

    const CHAIN_ADMIN: &str = "0x4e48a5152f8d705073b5accccaf234571b2a0621";
    const CHAIN_ADMIN_OWNER: &str = "0x397aa1340b514cb3ef8f474db72b7e62c9159c63";

    alloy::sol! {
        function setUpgradeTimestamp(uint256 chainId, uint256 timestamp);
        struct FacetCut { address facet; uint8 action; bool isFreezable; bytes4[] selectors; }
        struct DiamondCutData { FacetCut[] facetCuts; address initAddress; bytes initCalldata; }
        function upgradeChainFromVersion(address chain, uint256 oldProtocolVersion, DiamondCutData diamondCut);
    }

    /// A chain's bundles as `chain set-upgrade-timestamp` and `chain upgrade` write them into one
    /// directory: the timestamp first, then the cut, each one ChainAdmin call.
    fn write_chain_bundles(dir: &Path) {
        let schedule = setUpgradeTimestampCall {
            chainId: U256::from(42111u32),
            timestamp: U256::from(1u8),
        }
        .abi_encode();
        let cut = upgradeChainFromVersionCall {
            chain: Address::repeat_byte(0xcc),
            oldProtocolVersion: U256::from(0x21_0000_0000u64),
            diamondCut: DiamondCutData {
                facetCuts: vec![],
                initAddress: Address::ZERO,
                initCalldata: Default::default(),
            },
        }
        .abi_encode();
        let mut bundles = Vec::new();
        for (index, step, inner, target) in [
            (
                1,
                "chain.set-upgrade-timestamp",
                schedule,
                Address::repeat_byte(0x5e),
            ),
            (2, "chain.upgrade", cut, CHAIN_ADMIN.parse().unwrap()),
        ] {
            let file = format!("{index:02}_{step}_{CHAIN_ADMIN_OWNER}.safe.json");
            let data = ChainAdminAbi::multicallCall {
                _calls: vec![ChainAdminCall {
                    target,
                    value: U256::ZERO,
                    data: inner.into(),
                }],
                _requireSuccess: true,
            }
            .abi_encode();
            let bundle = serde_json::json!({
                "chainId": "11155111",
                "transactions": [{"to": CHAIN_ADMIN, "data": format!("0x{}", hex::encode(data)), "value": "0"}],
                "version": "1.0",
            });
            fs::write(dir.join(&file), bundle.to_string()).unwrap();
            bundles.push(serde_json::json!({
                "file": file,
                "index": index,
                "steps": [step],
                "target": CHAIN_ADMIN_OWNER,
                "tx_count": 1,
            }));
        }
        let manifest = serde_json::json!({ "bundles": bundles });
        fs::write(dir.join("manifest.json"), manifest.to_string()).unwrap();
    }

    #[test]
    fn chain_bundles_are_tagged_schedule_then_execute() {
        let dir = tempfile::tempdir().unwrap();
        write_chain_bundles(dir.path());
        let out = dir.path().join("scenario.json");
        let args = ManifestToSimulatorArgs {
            manifest: vec![dir.path().join("manifest.json")],
            network: "sepolia".to_string(),
            tag: "chain_upgrade_42111".to_string(),
            camp_a_signers: vec![],
            emulate_all_batches_executed_for: None,
            l1_rpc_url: None,
            out: Some(out.clone()),
        };
        tokio::runtime::Runtime::new()
            .unwrap()
            .block_on(run_manifest_to_simulator(args))
            .unwrap();
        let emitted: Vec<serde_json::Value> =
            serde_json::from_str(&fs::read_to_string(&out).unwrap()).unwrap();
        let tags: Vec<&str> = emitted.iter().map(|t| t["tag"].as_str().unwrap()).collect();
        assert_eq!(
            tags,
            [
                "chain_upgrade_42111_schedule",
                "chain_upgrade_42111_execute"
            ]
        );
    }

    #[test]
    fn an_ack_adds_a_placeholder_only_for_a_tag_the_artifact_lacks() {
        let from = Address::repeat_byte(0x11);
        let carried = ack_placeholders(
            &[],
            &["ack_test_upgrade_chain_zkos".to_string()],
            "sepolia",
            from,
        );
        let acks = [
            "test_upgrade_chain_zkos".to_string(),
            "ack_test_create_chain_zkos".to_string(),
            "test_create_chain_zkos".to_string(),
        ];

        let placeholders = ack_placeholders(&carried, &acks, "sepolia", from);
        assert_eq!(placeholders.len(), 1);
        let placeholder = &placeholders[0];
        assert_eq!(placeholder.tag, "test_create_chain_zkos");
        assert_eq!(placeholder.already_executed, Some(true));
        assert_eq!(placeholder.data, "0x");
        assert_eq!(placeholder.to, format!("{from:#x}"));
        // The artifact carries the first one, here as an earlier placeholder.
        assert_eq!(carried[0].tag, "test_upgrade_chain_zkos");
    }

    fn simulator_tx(from: Address, to: Address, data: &str) -> SimulatorTransaction {
        SimulatorTransaction {
            description: String::new(),
            network: "mainnet".to_string(),
            from: format!("{from:#x}"),
            to: format!("{to:#x}"),
            data: data.to_string(),
            value: "0".to_string(),
            value_to_mint: None,
            emulate_all_batches_executed: None,
            emulate_all_batches_executed_for: None,
            tag: "chain_upgrade_5790_execute".to_string(),
            already_executed: None,
        }
    }

    #[test]
    fn an_assertion_is_sent_from_its_asserters_authorized_origin() {
        let (owner, admin, asserter, origin) = (
            Address::repeat_byte(0x01),
            Address::repeat_byte(0x02),
            Address::repeat_byte(0x03),
            Address::repeat_byte(0x04),
        );
        let mut transactions = vec![
            simulator_tx(owner, admin, "0x1234"),
            simulator_tx(owner, asserter, "0xeafb2ef3"),
            simulator_tx(owner, admin, "0x5678"),
            simulator_tx(owner, asserter, "0xEAFB2EF3"),
            // Another call on the asserter, and the selector on another contract.
            simulator_tx(owner, asserter, "0xeafb2ef300"),
            simulator_tx(owner, admin, "0xeafb2ef3"),
        ];
        assert_eq!(
            transactions
                .iter()
                .filter_map(assertion_target)
                .collect::<Vec<_>>(),
            [asserter, asserter, admin]
        );

        send_assertions_from(&mut transactions, &BTreeMap::from([(asserter, origin)]));
        let senders: Vec<&str> = transactions.iter().map(|tx| tx.from.as_str()).collect();
        let (owner, origin) = (format!("{owner:#x}"), format!("{origin:#x}"));
        assert_eq!(senders, [&owner, &origin, &owner, &origin, &owner, &owner]);
        // Funded once, on its first transaction.
        assert_eq!(transactions[1].value_to_mint.as_deref(), Some("1"));
        assert_eq!(transactions[3].value_to_mint, None);
    }

    /// A chain scenario whose bundle ends with `assertTxOrigin()` needs the L1 to name its sender.
    #[test]
    fn a_bundle_ending_with_the_assertion_needs_the_l1_rpc() {
        let dir = tempfile::tempdir().unwrap();
        write_chain_bundles(dir.path());
        let cut = dir
            .path()
            .join(format!("02_chain.upgrade_{CHAIN_ADMIN_OWNER}.safe.json"));
        let mut bundle: serde_json::Value =
            serde_json::from_str(&fs::read_to_string(&cut).unwrap()).unwrap();
        let asserter = Address::repeat_byte(0xaa);
        bundle["transactions"].as_array_mut().unwrap().push(
            serde_json::json!({"to": format!("{asserter:#x}"), "data": "0xeafb2ef3", "value": "0"}),
        );
        fs::write(&cut, bundle.to_string()).unwrap();

        let error = tokio::runtime::Runtime::new()
            .unwrap()
            .block_on(run_manifest_to_simulator(ManifestToSimulatorArgs {
                manifest: vec![dir.path().join("manifest.json")],
                network: "sepolia".to_string(),
                tag: "chain_upgrade_42111".to_string(),
                camp_a_signers: vec![],
                emulate_all_batches_executed_for: None,
                l1_rpc_url: None,
                out: Some(dir.path().join("scenario.json")),
            }))
            .unwrap_err();
        assert!(
            format!("{error:#}").contains(&format!(
                "assertTxOrigin() on {asserter:#x}: pass --l1-rpc-url"
            )),
            "{error:#}"
        );
        assert!(!dir.path().join("scenario.json").exists());
    }

    #[test]
    fn steps_without_a_phase_keep_the_bare_tag() {
        assert_eq!(chain_bundle_phase(&["ecosystem.deploy".to_string()]), None);
        assert_eq!(chain_bundle_phase(&[]), None);
    }
}

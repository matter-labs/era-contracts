//! `ecosystem upgrade-broadcast` — multi-bundle EOA dispatcher.
//!
//! Reads the `manifest.json` produced by `upgrade-prepare-all` and replays
//! every bundle file in order against any RPC (anvil fork OR real L1), each
//! under the matching signer's key. The bundles are Safe Transaction
//! Builder–compatible JSON, but this command never touches Safe UI: every tx
//! is signed with the supplied EOA key (local or GCP KMS) and submitted via
//! `eth_sendRawTransaction`. That covers both deployer-EOA bundles and any
//! signer that happens to be a single-key EOA (stage's securityCouncil is
//! one such case — see `permanent-values/stage.toml`).
//!
//! Multisig-signer bundles are out of scope here: those need signatures
//! collected through Safe UI (or another off-chain coordination flow) and
//! the resulting `execTransaction` submitted separately.

use std::collections::HashMap;
use std::fs;
use std::path::PathBuf;

use alloy::network::EthereumWallet;
use alloy::primitives::{Address, B256};
use alloy::signers::local::PrivateKeySigner;
use alloy::signers::Signer;
use anyhow::Context;
use clap::Parser;
use serde::{Deserialize, Deserializer};

use crate::commands::dev::execute_safe::{
    execute_one_bundle_unlocked, execute_one_bundle_with_wallet, local_wallet, ResumeJournal,
};
use crate::common::gcp_kms::gcp_kms_signer;
use crate::common::logger;

#[derive(Debug, Clone, Parser)]
pub struct UpgradeBroadcastArgs {
    /// Path to a `manifest.json` produced by `ecosystem upgrade-prepare-all`.
    /// The manifest's `bundles[]` are dispatched in `index` order; each bundle
    /// file is resolved relative to the manifest's directory.
    #[clap(long)]
    pub manifest: PathBuf,

    /// L1 RPC URL. Use a real Sepolia/mainnet endpoint for production
    /// deployment, or an anvil fork URL for a dry run. The RPC is shared
    /// across every bundle in the manifest.
    #[clap(long, default_value = "http://localhost:8545")]
    pub l1_rpc_url: String,

    /// Per-signer private key in `0xADDR=0xHEX` form. Repeat the flag once
    /// per distinct `target` in the manifest. The address must match the
    /// bundle's `target`; the key is only used to sign that bundle's txs.
    /// Example: `--key 0x8f08…7EF=$DEPLOYER_KEY --key 0x5555…643c=$SC_KEY`.
    /// Required unless `--unlocked` is set.
    #[clap(long = "key", value_name = "ADDR=KEY")]
    pub keys: Vec<String>,

    /// Like `--key`, but names the environment variable that holds the key:
    /// `0xADDR=VAR`. The key then stays off the command line, where other
    /// processes on the machine can read it. Repeatable; combines with `--key`.
    #[clap(long = "key-env", value_name = "ADDR=VAR")]
    pub key_envs: Vec<String>,

    /// Like `--key`, but signs with a GCP KMS key:
    /// `0xADDR=projects/{project}/locations/{location}/keyRings/{ring}/cryptoKeys/{key}/cryptoKeyVersions/{version}`.
    /// The key must use `EC_SIGN_SECP256K1_SHA256`. Credentials come from Application Default
    /// Credentials (`GOOGLE_APPLICATION_CREDENTIALS`, workload identity, or `gcloud auth`).
    #[clap(long = "gcp-kms-key", value_name = "ADDR=KEY_VERSION")]
    pub gcp_kms_keys: Vec<String>,

    /// Fork-rehearsal mode: dispatch every bundle via `eth_sendTransaction`
    /// with `from = bundle.target` instead of locally signing. Requires the
    /// RPC to be an anvil started with `--auto-impersonate` (or to have
    /// every bundle's `target` pre-impersonated via `anvil_impersonateAccount`).
    /// `--key` is ignored in this mode. Refuses to run against any chain id
    /// other than mainnet/Sepolia/L1-fork without an explicit override —
    /// safety net to avoid accidental impersonation attempts on real prod.
    #[clap(long)]
    pub unlocked: bool,

    /// Optional path to accumulate executed-tx logs across every bundle in the
    /// manifest. Same shape `dev execute-safe --out` produces. Consumed by
    /// `ecosystem verify-upgrade --executed-bundles <path>` so the verifier
    /// can reconstruct CREATE2 / TUPP deployments from a fork rehearsal.
    #[clap(long)]
    pub out: Option<PathBuf>,

    /// Broadcast only the bundles whose `target` has a `--key` supplied, and
    /// silently skip the rest. Use this for a REAL deploy where you sign only
    /// the deployer's (Camp-A) bundles and leave the governance / legacy-Gov
    /// (Camp-B) bundles for their own multisig ceremony. Without it, a missing
    /// key for any bundle is a hard pre-flight error (the default, safest for
    /// a full replay). Ignored under `--unlocked`.
    #[clap(long)]
    pub skip_unkeyed: bool,

    /// Gas-price ceiling (gwei, decimals allowed: `0.5`) for the stuck-tx bump
    /// loop, forwarded to the per-bundle sender. The cap also applies to the
    /// first broadcast, so a cap below the 1 gwei floor is the price every tx pays.
    #[clap(
        long = "max-gas-price-gwei",
        value_name = "GWEI",
        value_parser = crate::commands::dev::execute_safe::parse_gwei,
        default_value = crate::commands::dev::execute_safe::DEFAULT_MAX_GAS_PRICE_GWEI
    )]
    pub max_gas_price_wei: u128,
}

#[derive(Debug, Deserialize)]
pub(super) struct Manifest {
    pub(super) bundles: Vec<ManifestBundle>,
}

#[derive(Debug, Deserialize)]
pub(super) struct ManifestBundle {
    pub(super) file: String,
    index: u32,
    #[serde(deserialize_with = "deserialize_target")]
    pub(super) target: Address,
}

// The deploy summary compares targets as text. Require the same prefix before
// Address parsing can erase the difference between `0x`, `0X` and no prefix.
fn deserialize_target<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Address, D::Error> {
    let target = String::deserialize(deserializer)?;
    if !target.starts_with("0x") {
        return Err(serde::de::Error::custom("bundle target must start with 0x"));
    }
    target.parse().map_err(serde::de::Error::custom)
}

pub async fn run(args: UpgradeBroadcastArgs) -> anyhow::Result<()> {
    let manifest_path = args
        .manifest
        .canonicalize()
        .with_context(|| format!("manifest not found: {}", args.manifest.display()))?;
    let manifest_dir = manifest_path
        .parent()
        .ok_or_else(|| anyhow::anyhow!("manifest path has no parent dir"))?
        .to_path_buf();

    let raw = fs::read_to_string(&manifest_path)
        .with_context(|| format!("read {}", manifest_path.display()))?;
    let mut manifest: Manifest = serde_json::from_str(&raw).context("parse manifest.json")?;

    // Trust the manifest's index ordering — `prepare-all` writes bundles in
    // execution order, but we sort defensively in case future versions emit
    // them out of order (the index is the source of truth either way).
    manifest.bundles.sort_by_key(|b| b.index);
    // The prepare writes no bundles when every contract already exists, e.g. on a regeneration
    // after the deployment.
    if manifest.bundles.is_empty() {
        logger::info("manifest.bundles is empty: nothing to broadcast");
        return Ok(());
    }

    let key_map = if args.unlocked {
        if !args.keys.is_empty() || !args.key_envs.is_empty() || !args.gcp_kms_keys.is_empty() {
            logger::info(
                "--unlocked is set; ignoring --key / --key-env / --gcp-kms-key flags".to_string(),
            );
        }
        HashMap::new()
    } else {
        let mut wallets = HashMap::new();
        for (address, key) in
            parse_keys(&args.keys, &args.key_envs, |name| std::env::var(name).ok())?
        {
            wallets.insert(address, local_wallet(&key)?);
        }
        for (address, wallet) in gcp_kms_wallets(&args.gcp_kms_keys).await? {
            anyhow::ensure!(
                wallets.insert(address, wallet).is_none(),
                "duplicate key for {address:#x} across --key / --key-env / --gcp-kms-key"
            );
        }
        wallets
    };

    // Pre-flight: in keyed mode every required signer must have a key
    // supplied — unless `--skip-unkeyed`, where unkeyed bundles are skipped
    // (deployer-only real deploy; governance bundles run their own ceremony).
    // Fail before we send any tx — partial broadcast on real L1 is the worst
    // outcome.
    if !args.unlocked && !args.skip_unkeyed {
        let mut missing: Vec<Address> = Vec::new();
        for bundle in &manifest.bundles {
            if !key_map.contains_key(&bundle.target) && !missing.contains(&bundle.target) {
                missing.push(bundle.target);
            }
        }
        if !missing.is_empty() {
            anyhow::bail!(
                "no `--key`, `--key-env` or `--gcp-kms-key` supplied for signer(s): {}. Pass their keys, or `--skip-unkeyed` to broadcast only the keyed (e.g. deployer) bundles.",
                missing
                    .iter()
                    .map(|a| format!("{a:#x}"))
                    .collect::<Vec<_>>()
                    .join(", ")
            );
        }
    }

    logger::step(format!(
        "Broadcasting {} bundle(s) from {} to {} ({})",
        manifest.bundles.len(),
        manifest_path.display(),
        args.l1_rpc_url,
        if args.unlocked {
            "unlocked / anvil-impersonate"
        } else {
            "EOA-signed"
        },
    ));

    // One journal for the whole run: a resume must see every bundle's prior
    // receipts, and a claim made while executing one bundle must hold for the
    // next (see `ResumeJournal`).
    let mut journal = ResumeJournal::load(args.out.as_deref())?;
    let max_gas_price_wei = args.max_gas_price_wei;
    let mut broadcast = 0usize;
    let mut skipped = 0usize;
    for bundle in &manifest.bundles {
        // In keyed mode with --skip-unkeyed, skip bundles we hold no key for.
        if !args.unlocked && args.skip_unkeyed && !key_map.contains_key(&bundle.target) {
            logger::info(format!(
                "Skipping bundle {} (target {:#x}, {}) — no key supplied",
                bundle.index, bundle.target, bundle.file,
            ));
            skipped += 1;
            continue;
        }
        let bundle_path = manifest_dir.join(&bundle.file);
        logger::info(format!(
            "Bundle {} / {} (target {:#x}, file {})",
            bundle.index,
            manifest.bundles.len(),
            bundle.target,
            bundle.file,
        ));
        if args.unlocked {
            execute_one_bundle_unlocked(
                &bundle_path,
                &args.l1_rpc_url,
                bundle.target,
                &mut journal,
            )
            .await
            .with_context(|| format!("bundle #{} ({})", bundle.index, bundle.file))?;
        } else {
            execute_one_bundle_with_wallet(
                &bundle_path,
                &args.l1_rpc_url,
                key_map[&bundle.target].clone(),
                &mut journal,
                max_gas_price_wei,
            )
            .await
            .with_context(|| format!("bundle #{} ({})", bundle.index, bundle.file))?;
        }
        broadcast += 1;
    }

    logger::success(format!(
        "Broadcast {broadcast} bundle(s){}",
        if skipped > 0 {
            format!(", skipped {skipped} unkeyed")
        } else {
            String::new()
        }
    ));
    Ok(())
}

/// Parse `--key 0xADDR=0xHEX` and `--key-env 0xADDR=VAR` args into an
/// `Address → key` map (`env` reads a variable). Validates each key by
/// deriving the address it controls and checking it matches the declared
/// address — catches the common mistake of pasting the wrong signer's key (the
/// broadcast would otherwise produce txs from an unauthorized sender, all of
/// which would silently fail their auth checks on real L1). No error repeats a
/// key.
fn parse_keys(
    raw: &[String],
    from_env: &[String],
    env: impl Fn(&str) -> Option<String>,
) -> anyhow::Result<HashMap<Address, String>> {
    // Errors name an entry by its flag and position, never by its text: an
    // operator who expands the key into the flag (`--key-env "$ADDR=$KEY"`) or
    // swaps its halves would otherwise see the key printed.
    let mut entries: Vec<(String, &str, String)> = Vec::new();
    for (i, entry) in raw.iter().enumerate() {
        let label = format!("--key #{}", i + 1);
        let (addr_str, key_str) = entry
            .split_once('=')
            .ok_or_else(|| anyhow::anyhow!("{label} must be in form `0xADDR=0xHEX`"))?;
        entries.push((label, addr_str, key_str.to_string()));
    }
    for (i, entry) in from_env.iter().enumerate() {
        let label = format!("--key-env #{}", i + 1);
        let (addr_str, var) = entry
            .split_once('=')
            .ok_or_else(|| anyhow::anyhow!("{label} must be in form `0xADDR=VAR`"))?;
        // Checked before `var` appears in any message. A key, with or without
        // `0x`, never passes for a name: it starts with a digit or is all hex.
        let is_name = var
            .chars()
            .next()
            .is_some_and(|c| c.is_ascii_alphabetic() || c == '_')
            && var.chars().all(|c| c.is_ascii_alphanumeric() || c == '_')
            && !var.chars().all(|c| c.is_ascii_hexdigit());
        anyhow::ensure!(
            is_name,
            "{label} takes a variable name after `=`, not a value"
        );
        let key = env(var).filter(|key| !key.is_empty()).ok_or_else(|| {
            anyhow::anyhow!("{label}: environment variable {var} is unset or empty")
        })?;
        entries.push((label, addr_str, key));
    }
    let mut map: HashMap<Address, String> = HashMap::new();
    for (label, addr_str, key_str) in entries {
        let declared: Address = addr_str
            .parse()
            .map_err(|_| anyhow::anyhow!("{label} does not start with a valid address"))?;
        let pk_b256: B256 = key_str.parse().map_err(|_| {
            anyhow::anyhow!("{label}: the key for {declared:#x} is not a valid 32-byte hex")
        })?;
        let wallet = PrivateKeySigner::from_bytes(&pk_b256).map_err(|_| {
            anyhow::anyhow!("{label}: the key for {declared:#x} is not a valid signer")
        })?;
        let derived = wallet.address();
        if derived != declared {
            anyhow::bail!(
                "--key for {declared:#x} actually signs as {derived:#x}; refuse to broadcast under the wrong sender",
            );
        }
        if map.insert(declared, key_str).is_some() {
            anyhow::bail!("duplicate --key for {declared:#x}");
        }
    }
    Ok(map)
}

/// Resolve `--gcp-kms-key 0xADDR=KEY_VERSION` args, each checked to sign as its declared address.
/// Like [`parse_keys`], errors name an entry by its position, never by its text.
async fn gcp_kms_wallets(raw: &[String]) -> anyhow::Result<Vec<(Address, EthereumWallet)>> {
    let mut wallets = Vec::with_capacity(raw.len());
    for (i, entry) in raw.iter().enumerate() {
        let label = format!("--gcp-kms-key #{}", i + 1);
        let (addr_str, key_version) = entry
            .split_once('=')
            .ok_or_else(|| anyhow::anyhow!("{label} must be in form `0xADDR=KEY_VERSION`"))?;
        let declared: Address = addr_str
            .parse()
            .map_err(|_| anyhow::anyhow!("{label} does not start with a valid address"))?;
        let signer = gcp_kms_signer(key_version)
            .await
            .with_context(|| label.clone())?;
        let derived = signer.address();
        anyhow::ensure!(
            derived == declared,
            "{label}: the key for {declared:#x} actually signs as {derived:#x}; refuse to broadcast under the wrong sender",
        );
        wallets.push((declared, signer.into()));
    }
    Ok(wallets)
}

#[cfg(test)]
mod tests {
    use alloy::signers::local::PrivateKeySigner;

    use super::{gcp_kms_wallets, parse_keys};

    /// A fresh signer: its address and its key as `0x` hex.
    fn signer() -> (String, String) {
        let signer = PrivateKeySigner::random();
        (
            format!("{:#x}", signer.address()),
            format!("0x{}", alloy::hex::encode(signer.to_bytes())),
        )
    }

    fn no_env(_: &str) -> Option<String> {
        None
    }

    #[test]
    fn key_env_reads_the_key_from_the_named_variable() {
        let (addr, key) = signer();
        let env = |name: &str| (name == "DEPLOYER_KEY").then(|| key.clone());
        let map = parse_keys(&[], &[format!("{addr}=DEPLOYER_KEY")], env).unwrap();
        let addr: alloy::primitives::Address = addr.parse().unwrap();
        assert_eq!(map[&addr], key);
    }

    #[test]
    fn an_unset_or_empty_key_variable_is_refused() {
        let (addr, _) = signer();
        let entry = [format!("{addr}=DEPLOYER_KEY")];
        let unset = parse_keys(&[], &entry, no_env).unwrap_err().to_string();
        assert!(unset.contains("DEPLOYER_KEY is unset or empty"), "{unset}");
        let empty = parse_keys(&[], &entry, |_| Some(String::new())).unwrap_err();
        assert!(empty.to_string().contains("unset or empty"), "{empty}");
    }

    /// The key must sign as the declared address, from either flag; the error
    /// names both addresses and never the key.
    #[test]
    fn a_key_for_another_address_is_refused_without_repeating_it() {
        let (addr, _) = signer();
        let (_, other_key) = signer();
        let by_value = parse_keys(&[format!("{addr}={other_key}")], &[], no_env).unwrap_err();
        let env = |_: &str| Some(other_key.clone());
        let by_env = parse_keys(&[], &[format!("{addr}=K")], env).unwrap_err();
        for err in [by_value, by_env] {
            let err = format!("{err:#}");
            assert!(err.contains("actually signs as"), "{err}");
            assert!(!err.contains(other_key.trim_start_matches("0x")), "{err}");
        }
    }

    #[test]
    fn a_malformed_key_flag_does_not_repeat_the_key() {
        let (_, key) = signer();
        let err = parse_keys(std::slice::from_ref(&key), &[], no_env).unwrap_err();
        assert!(
            !err.to_string().contains(key.trim_start_matches("0x")),
            "{err}"
        );
    }

    /// The key expanded into `--key-env`, or either flag with its halves
    /// swapped, is refused without printing it.
    #[test]
    fn a_misplaced_key_is_refused_without_repeating_it() {
        let (addr, key) = signer();
        let env = |_: &str| Some(key.clone());
        let bare = key.trim_start_matches("0x");
        let errors = [
            parse_keys(&[], &[format!("{addr}={key}")], env).unwrap_err(),
            parse_keys(&[], &[format!("{addr}={bare}")], env).unwrap_err(),
            parse_keys(&[format!("{key}={addr}")], &[], no_env).unwrap_err(),
            parse_keys(&[], &[format!("{key}=DEPLOYER_KEY")], env).unwrap_err(),
        ];
        for err in errors {
            let err = format!("{err:#}");
            assert!(err.contains("#1"), "{err}");
            assert!(!err.contains(bare), "{err}");
        }
    }

    #[test]
    fn one_signer_given_by_both_flags_is_a_duplicate() {
        let (addr, key) = signer();
        let env = |_: &str| Some(key.clone());
        let err = parse_keys(&[format!("{addr}={key}")], &[format!("{addr}=K")], env).unwrap_err();
        assert!(err.to_string().contains("duplicate --key"), "{err}");
    }

    /// A malformed entry, including a private key passed instead of a KMS key name, is refused
    /// before KMS is called and without printing the key.
    #[tokio::test]
    async fn a_malformed_gcp_kms_key_is_refused_without_repeating_it() {
        let (addr, key) = signer();
        let bare = key.trim_start_matches("0x");
        for entry in [
            format!("{addr}={key}"),
            format!("{addr}=projects/p/keyRings/r"),
            format!("{key}=projects/p/locations/l/keyRings/r/cryptoKeys/k/cryptoKeyVersions/1"),
            key.clone(),
        ] {
            let err = format!("{:#}", gcp_kms_wallets(&[entry]).await.unwrap_err());
            assert!(err.contains("--gcp-kms-key #1"), "{err}");
            assert!(!err.contains(bare), "{err}");
        }
    }
}

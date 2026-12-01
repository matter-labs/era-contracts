use std::fs;
use std::path::{Path, PathBuf};

use anyhow::Context;
use clap::Parser;

use crate::commands::ecosystem::simulator::{run_manifest_to_simulator, ManifestToSimulatorArgs};
use crate::commands::ecosystem::sync_executed::{self, SyncAlreadyExecutedArgs};
use crate::commands::ecosystem::verifier_only_check::committed_chain_ids;
use crate::common::env_config::EnvConfig;
use crate::common::l1_contracts::resolve_zk_chain;
use crate::common::logger;
use crate::common::upgrade_descriptor::validate_upgrade_name;

/// The scenario name part when no upgrade is given.
const DEFAULT_NAME: &str = "chain-upgrade";

/// Write a transaction-simulator scenario for every chain's bundles under `--chain-upgrades`
/// (`<chain id>/manifest.json`), as `<simulator-dir>/<UTC date>-<upgrade>-<env>-2-chain-<id>.json`:
/// the manifest's transactions tagged `chain_upgrade_<id>` (`_schedule` / `_execute` per bundle),
/// the chain's diamond settled first (`--emulate-all-batches-executed-for` of
/// `manifest-to-simulator`), and what already ran on L1 marked (`sync-already-executed`).
#[derive(Debug, Clone, Parser)]
pub struct ChainUpgradeScenariosArgs {
    /// Environment (`upgrade-envs/permanent-values/<env>.toml`): the bridgehub and the L1.
    #[clap(long)]
    pub env: String,

    /// Directory with one `<chain id>/manifest.json` per chain.
    #[clap(long)]
    pub chain_upgrades: PathBuf,

    /// Directory the scenarios are written to.
    #[clap(long)]
    pub simulator_dir: PathBuf,

    /// L1 RPC URL of the env's network.
    #[clap(long)]
    pub l1_rpc_url: String,

    /// Upgrade directory under `l1-contracts/upgrade-envs/` the bundles belong to; names the
    /// scenarios. Default: `chain-upgrade`.
    #[clap(long)]
    pub upgrade: Option<String>,

    /// Keep the scenarios of chains that have one, only marking what ran on L1 since. By default
    /// a chain's earlier scenarios are replaced.
    #[clap(long)]
    pub missing_only: bool,
}

pub async fn run(args: ChainUpgradeScenariosArgs) -> anyhow::Result<()> {
    let name = match &args.upgrade {
        Some(upgrade) => {
            validate_upgrade_name(upgrade)?;
            upgrade.as_str()
        }
        None => DEFAULT_NAME,
    };
    let cfg = EnvConfig::load(&args.env)?;
    let network = cfg.l1_network()?.to_string().to_lowercase();
    let date = chrono::Utc::now().format("%Y-%m-%d");
    fs::create_dir_all(&args.simulator_dir)
        .with_context(|| format!("create {}", args.simulator_dir.display()))?;

    for chain_id in committed_chain_ids(&args.chain_upgrades)? {
        let manifest = args
            .chain_upgrades
            .join(chain_id.to_string())
            .join("manifest.json");
        if !manifest.is_file() {
            continue;
        }
        let suffix = scenario_suffix(name, &args.env, chain_id);
        let scenario = args.simulator_dir.join(format!("{date}{suffix}"));
        let earlier =
            earlier_scenarios(&args.simulator_dir, &suffix, &scenario, args.missing_only)?;
        let replaced = match earlier {
            Earlier::Kept(kept) => {
                logger::info(format!("chain {chain_id}: has a scenario, kept"));
                for scenario in kept {
                    mark_executed(scenario, &args.l1_rpc_url)
                        .await
                        .with_context(|| format!("chain {chain_id}"))?;
                }
                continue;
            }
            Earlier::Replaced(replaced) => replaced,
        };

        let diamond = resolve_zk_chain(&args.l1_rpc_url, cfg.bridgehub(), chain_id).await?;
        run_manifest_to_simulator(ManifestToSimulatorArgs {
            manifest: vec![manifest],
            network: network.clone(),
            tag: format!("chain_upgrade_{chain_id}"),
            camp_a_signers: Vec::new(),
            emulate_all_batches_executed_for: Some(diamond),
            l1_rpc_url: Some(args.l1_rpc_url.clone()),
            out: Some(scenario.clone()),
        })
        .await
        .with_context(|| format!("chain {chain_id}"))?;
        mark_executed(scenario, &args.l1_rpc_url)
            .await
            .with_context(|| format!("chain {chain_id}"))?;
        for old in replaced {
            fs::remove_file(&old).with_context(|| format!("remove {}", old.display()))?;
        }
    }
    Ok(())
}

/// A chain scenario's file name after its date.
fn scenario_suffix(name: &str, env: &str, chain_id: u64) -> String {
    format!("-{name}-{env}-2-chain-{chain_id}.json")
}

/// What becomes of a chain's earlier scenarios.
#[derive(Debug, PartialEq)]
enum Earlier {
    /// `--missing-only` keeps them.
    Kept(Vec<PathBuf>),
    /// Removed once the new scenario is written; one of the same name is overwritten instead.
    Replaced(Vec<PathBuf>),
}

/// The scenarios in `dir` ending with `suffix` other than `new`, the one this run writes.
fn earlier_scenarios(
    dir: &Path,
    suffix: &str,
    new: &Path,
    missing_only: bool,
) -> anyhow::Result<Earlier> {
    let existing = scenarios_ending_with(dir, suffix)?;
    if missing_only && !existing.is_empty() {
        return Ok(Earlier::Kept(existing));
    }
    Ok(Earlier::Replaced(
        existing.into_iter().filter(|old| old != new).collect(),
    ))
}

/// Mark what of `scenario` already ran on L1 (`sync-already-executed`).
async fn mark_executed(scenario: PathBuf, l1_rpc_url: &str) -> anyhow::Result<()> {
    sync_executed::run(SyncAlreadyExecutedArgs {
        scenario,
        execution: None,
        l1_rpc_url: l1_rpc_url.to_string(),
    })
    .await
}

fn scenarios_ending_with(dir: &Path, suffix: &str) -> anyhow::Result<Vec<PathBuf>> {
    let mut found = Vec::new();
    for entry in fs::read_dir(dir).with_context(|| format!("read {}", dir.display()))? {
        let path = entry?.path();
        if path
            .file_name()
            .and_then(|file| file.to_str())
            .is_some_and(|file| file.ends_with(suffix))
        {
            found.push(path);
        }
    }
    Ok(found)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_chain_scenario_is_found_by_its_upgrade_env_and_chain() {
        let dir = tempfile::tempdir().unwrap();
        for file in [
            "2026-11-20-v0.33.2-verifier-testnet-2-chain-1913.json",
            "2026-11-20-v0.33.2-verifier-testnet-1-ecosystem.json",
            "2026-11-20-v0.33.2-verifier-testnet3-2-chain-1913.json",
            "2026-11-20-v0.33.2-verifier-testnet-2-chain-19130.json",
            "2026-11-20-chain-upgrade-testnet-2-chain-1913.json",
        ] {
            fs::write(dir.path().join(file), "[]").unwrap();
        }

        let found = scenarios_ending_with(
            dir.path(),
            &scenario_suffix("v0.33.2-verifier", "testnet", 1913),
        )
        .unwrap();
        assert_eq!(
            found,
            vec![dir
                .path()
                .join("2026-11-20-v0.33.2-verifier-testnet-2-chain-1913.json")]
        );
        assert!(scenarios_ending_with(
            dir.path(),
            &scenario_suffix("v0.33.2-verifier", "stage3", 1913)
        )
        .unwrap()
        .is_empty());
    }

    #[test]
    fn missing_only_keeps_a_chain_that_has_a_scenario() {
        let dir = tempfile::tempdir().unwrap();
        let old = dir
            .path()
            .join("2026-11-20-v0.33.2-verifier-testnet-2-chain-1913.json");
        fs::write(&old, "[]").unwrap();
        let has_one = scenario_suffix("v0.33.2-verifier", "testnet", 1913);
        let has_none = scenario_suffix("v0.33.2-verifier", "testnet", 4221);
        let new = |suffix: &str| dir.path().join(format!("2026-12-01{suffix}"));

        assert_eq!(
            earlier_scenarios(dir.path(), &has_one, &new(&has_one), false).unwrap(),
            Earlier::Replaced(vec![old.clone()])
        );
        assert_eq!(
            earlier_scenarios(dir.path(), &has_one, &new(&has_one), true).unwrap(),
            Earlier::Kept(vec![old.clone()])
        );
        assert_eq!(
            earlier_scenarios(dir.path(), &has_none, &new(&has_none), true).unwrap(),
            Earlier::Replaced(vec![])
        );
        // Regenerated the same day: the new scenario overwrites it, so it is not removed after.
        assert_eq!(
            earlier_scenarios(dir.path(), &has_one, &old, false).unwrap(),
            Earlier::Replaced(vec![])
        );
    }
}

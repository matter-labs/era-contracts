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

    /// Leave chains that already have a scenario alone. By default a chain's earlier scenarios
    /// are replaced.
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
        let existing = scenarios_ending_with(&args.simulator_dir, &suffix)?;
        if args.missing_only && !existing.is_empty() {
            logger::info(format!("chain {chain_id}: has a scenario, skipped"));
            continue;
        }
        for old in existing {
            fs::remove_file(&old).with_context(|| format!("remove {}", old.display()))?;
        }

        let scenario = args.simulator_dir.join(format!("{date}{suffix}"));
        let diamond = resolve_zk_chain(&args.l1_rpc_url, cfg.bridgehub(), chain_id).await?;
        run_manifest_to_simulator(ManifestToSimulatorArgs {
            manifest: vec![manifest],
            network: network.clone(),
            tag: format!("chain_upgrade_{chain_id}"),
            camp_a_signers: Vec::new(),
            emulate_all_batches_executed_for: Some(diamond),
            out: Some(scenario.clone()),
        })
        .await
        .with_context(|| format!("chain {chain_id}"))?;
        sync_executed::run(SyncAlreadyExecutedArgs {
            scenario,
            execution: None,
            l1_rpc_url: args.l1_rpc_url.clone(),
        })
        .await
        .with_context(|| format!("chain {chain_id}"))?;
    }
    Ok(())
}

/// A chain scenario's file name after its date.
fn scenario_suffix(name: &str, env: &str, chain_id: u64) -> String {
    format!("-{name}-{env}-2-chain-{chain_id}.json")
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
}

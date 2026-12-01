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
    let l1 = OnL1 {
        cfg: &cfg,
        network: cfg.l1_network()?.to_string().to_lowercase(),
        l1_rpc_url: &args.l1_rpc_url,
    };
    let date = chrono::Utc::now().format("%Y-%m-%d").to_string();
    write_scenarios(&l1, &args, name, &date).await
}

/// How a chain's scenario is written and brought up to date with L1.
trait ScenarioSource {
    /// Write the scenario of `chain_id`'s `manifest` to `out`.
    async fn write(&self, chain_id: u64, manifest: &Path, out: &Path) -> anyhow::Result<()>;
    /// Mark what of `scenario` already ran on L1 (`sync-already-executed`).
    async fn mark_executed(&self, scenario: &Path) -> anyhow::Result<()>;
}

struct OnL1<'a> {
    cfg: &'a EnvConfig,
    network: String,
    l1_rpc_url: &'a str,
}

impl ScenarioSource for OnL1<'_> {
    async fn write(&self, chain_id: u64, manifest: &Path, out: &Path) -> anyhow::Result<()> {
        let diamond = resolve_zk_chain(self.l1_rpc_url, self.cfg.bridgehub(), chain_id).await?;
        run_manifest_to_simulator(ManifestToSimulatorArgs {
            manifest: vec![manifest.to_path_buf()],
            network: self.network.clone(),
            tag: format!("chain_upgrade_{chain_id}"),
            camp_a_signers: Vec::new(),
            emulate_all_batches_executed_for: Some(diamond),
            l1_rpc_url: Some(self.l1_rpc_url.to_string()),
            out: Some(out.to_path_buf()),
        })
        .await
    }

    async fn mark_executed(&self, scenario: &Path) -> anyhow::Result<()> {
        sync_executed::run(SyncAlreadyExecutedArgs {
            scenario: scenario.to_path_buf(),
            execution: None,
            l1_rpc_url: self.l1_rpc_url.to_string(),
        })
        .await
    }
}

/// The command, scenarios dated `date`. A chain's new scenario is written and marked under another
/// name first and only then replaces its earlier ones, of the same date too, so a failed run leaves
/// them in place.
async fn write_scenarios(
    source: &impl ScenarioSource,
    args: &ChainUpgradeScenariosArgs,
    name: &str,
    date: &str,
) -> anyhow::Result<()> {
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
                    source
                        .mark_executed(&scenario)
                        .await
                        .with_context(|| format!("chain {chain_id}"))?;
                }
                continue;
            }
            Earlier::Replaced(replaced) => replaced,
        };

        let partial = scenario.with_extension("tmp");
        let written = async {
            source.write(chain_id, &manifest, &partial).await?;
            source.mark_executed(&partial).await
        }
        .await;
        if let Err(err) = written {
            let _ = fs::remove_file(&partial);
            return Err(err.context(format!("chain {chain_id}")));
        }
        fs::rename(&partial, &scenario)
            .with_context(|| format!("rename {} to {}", partial.display(), scenario.display()))?;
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
    /// Removed once the new scenario is in place; one of the same name is overwritten instead.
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

    const UPGRADE: &str = "v0.33.2-verifier";

    /// Writes `written` and appends `, marked` when it marks (or fails either, with `fail_writes` /
    /// `fail_marks`), instead of using L1.
    #[derive(Default)]
    struct Offline {
        fail_writes: bool,
        fail_marks: bool,
    }

    impl ScenarioSource for Offline {
        async fn write(&self, _: u64, _: &Path, out: &Path) -> anyhow::Result<()> {
            anyhow::ensure!(!self.fail_writes, "replay failed");
            fs::write(out, "written")?;
            Ok(())
        }

        async fn mark_executed(&self, scenario: &Path) -> anyhow::Result<()> {
            anyhow::ensure!(!self.fail_marks, "L1 unreachable");
            let written = fs::read_to_string(scenario)?;
            fs::write(scenario, format!("{written}, marked"))?;
            Ok(())
        }
    }

    const EARLIER: &str = "2026-11-20";

    /// Chain 1913's bundles, and its scenario of [`EARLIER`] holding `old`.
    fn chain_with_a_scenario(
        dir: &Path,
        missing_only: bool,
    ) -> (ChainUpgradeScenariosArgs, PathBuf) {
        let chain_upgrades = dir.join("chain-upgrades");
        fs::create_dir_all(chain_upgrades.join("1913")).unwrap();
        fs::write(chain_upgrades.join("1913/manifest.json"), "{}").unwrap();
        let simulator_dir = dir.join("simulator");
        fs::create_dir_all(&simulator_dir).unwrap();
        let old = simulator_dir.join(format!(
            "{EARLIER}{}",
            scenario_suffix(UPGRADE, "testnet", 1913)
        ));
        fs::write(&old, "old").unwrap();
        let args = ChainUpgradeScenariosArgs {
            env: "testnet".to_string(),
            chain_upgrades,
            simulator_dir,
            l1_rpc_url: String::new(),
            upgrade: Some(UPGRADE.to_string()),
            missing_only,
        };
        (args, old)
    }

    #[tokio::test]
    async fn missing_only_marks_the_kept_scenario() {
        let dir = tempfile::tempdir().unwrap();
        let (args, old) = chain_with_a_scenario(dir.path(), true);

        write_scenarios(&Offline::default(), &args, UPGRADE, "2026-12-01")
            .await
            .unwrap();

        assert_eq!(fs::read_to_string(&old).unwrap(), "old, marked");
        assert_eq!(fs::read_dir(&args.simulator_dir).unwrap().count(), 1);
    }

    /// Regenerated on a later day, and again on the same day.
    #[tokio::test]
    async fn a_scenario_is_replaced_only_once_its_successor_is_written_and_marked() {
        for date in ["2026-12-01", EARLIER] {
            let dir = tempfile::tempdir().unwrap();
            let (args, old) = chain_with_a_scenario(dir.path(), false);
            let new = args.simulator_dir.join(format!(
                "{date}{}",
                scenario_suffix(UPGRADE, "testnet", 1913)
            ));

            for failing in [
                Offline {
                    fail_writes: true,
                    ..Default::default()
                },
                Offline {
                    fail_marks: true,
                    ..Default::default()
                },
            ] {
                assert!(write_scenarios(&failing, &args, UPGRADE, date)
                    .await
                    .is_err());
                assert_eq!(fs::read_to_string(&old).unwrap(), "old", "{date}");
                assert_eq!(fs::read_dir(&args.simulator_dir).unwrap().count(), 1);
            }

            write_scenarios(&Offline::default(), &args, UPGRADE, date)
                .await
                .unwrap();
            assert_eq!(fs::read_to_string(&new).unwrap(), "written, marked");
            assert_eq!(fs::read_dir(&args.simulator_dir).unwrap().count(), 1);
        }
    }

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

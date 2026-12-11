use std::future::Future;
use std::path::{Path, PathBuf};
use std::str::FromStr;

use alloy::primitives::Address;
use anyhow::Context;
use clap::{ArgAction, Parser};

use crate::commands::chain::eligible_chains::eligible_chain_ids;
use crate::commands::chain::set_upgrade_timestamp::{self, ChainSetUpgradeTimestampArgs};
use crate::commands::chain::upgrade::{self, ChainUpgradeArgs, L1TxFiltering};
use crate::commands::dev::check_tx_origin_assertion::{self, DevCheckTxOriginAssertionArgs};
use crate::commands::ecosystem::bundle::{self, UpgradedFork};
use crate::commands::ecosystem::chain_upgrade_scenarios::{self, ChainUpgradeScenariosArgs};
use crate::common::addresses::ZERO_ADDRESS;
use crate::common::forge::ForgeScriptArgs;
use crate::common::logger;
use crate::common::upgrade_descriptor::upgrade_dir;
use crate::common::{EcosystemArgs, EcosystemChainArgs, SharedRunArgs};

/// Under `--out`: one directory of bundles per chain.
const CHAIN_UPGRADES_DIR: &str = "chain-upgrades";
/// Under `--out`: the chains' simulator scenarios.
const SIMULATOR_DIR: &str = "simulator";
/// Under `--out`: what replaying `--ecosystem-bundle` leaves.
const ECOSYSTEM_REPLAY_DIR: &str = "ecosystem-replay";

/// Prepare the upgrade bundles of several chains and their transaction-simulator scenarios, for
/// `generate-chain-upgrade-calldata.yaml`. Per chain, in `<out>/chain-upgrades/<chain id>/` (one
/// manifest): the `chain set-upgrade-timestamp` bundle when `--upgrade-timestamp` is set, then the
/// `chain upgrade` bundle. Then the `assertTxOrigin()` check (`--assert-tx-origin`), and
/// `ecosystem chain-upgrade-scenarios` writes one scenario per chain to `<out>/simulator/`. A
/// blank value and `true` / `false` stand for an input the workflow leaves empty or a checkbox, so
/// it passes its inputs through as they are.
///
/// A chain can only take an upgrade its CTM has published. With `--ecosystem-bundle`, the bundles
/// of an ecosystem upgrade that has not run on L1 yet are prepared all the same: its deploy bundle
/// and governance calls are replayed on a fork of `--l1-rpc-url` first, and every step above runs
/// against that fork.
#[derive(Debug, Clone, Parser)]
pub struct ChainUpgradeBundlesArgs {
    /// Environment (`upgrade-envs/permanent-values/<env>.toml`).
    #[clap(long)]
    pub env: String,

    /// L1 RPC URL of the env's network.
    #[clap(long)]
    pub l1_rpc_url: String,

    /// Comma-separated chain ids, or `eligible`: the chains `chain eligible-chains` prints. With
    /// `--upgrade`, every id listed must be one of those.
    #[clap(long)]
    pub chains: Chains,

    /// Upgrade directory under `l1-contracts/upgrade-envs/`, e.g. `v0.33.2-verifier`: picks the
    /// eligible chains and names the scenarios. Blank: none.
    #[clap(long, default_value = "")]
    pub upgrade: String,

    /// Deploy bundle of an ecosystem upgrade that has not run on L1 yet: the unpacked
    /// `ecosystem-upgrade-deploy-inputs-<env>` artifact of its generation run, for this `--env`
    /// (and `--upgrade`, when set). Blank: L1 as it is.
    #[clap(long, default_value = "")]
    pub ecosystem_bundle: String,

    /// Write each chain's `ServerNotifier.setUpgradeTimestamp` bundle first, with this timestamp.
    /// Blank: the upgrade bundle only.
    #[clap(long, default_value = "")]
    pub upgrade_timestamp: String,

    /// AccessControlRestriction address; `0x0…0` for an Ownable ChainAdmin.
    #[clap(long, default_value = ZERO_ADDRESS)]
    pub access_control_restriction: Address,

    /// `chain upgrade --acknowledge-unrecommended-noda`.
    #[clap(long, action = ArgAction::Set, default_value_t = false)]
    pub acknowledge_unrecommended_noda: bool,

    /// End every bundle with `assertTxOrigin()` when the env configures an asserter, and fail
    /// unless every bundle under `<out>/chain-upgrades/` does (`dev check-tx-origin-assertion`);
    /// `false` passes `--skip-tx-origin-assertion`.
    #[clap(long, action = ArgAction::Set, default_value_t = true)]
    pub assert_tx_origin: bool,

    /// `chain upgrade --enable-zisk`, for every chain of the run. A flag, as on `chain upgrade`:
    /// the workflow passes it only when its checkbox is ticked.
    #[clap(long, default_value_t = false)]
    pub enable_zisk: bool,

    /// `chain upgrade --l1-tx-filtering`, for every chain of the run; there is no default.
    #[clap(long, value_enum)]
    pub l1_tx_filtering: L1TxFiltering,

    /// Directory for new `chain-upgrades/` and `simulator/` outputs. With an ecosystem bundle,
    /// `ecosystem-replay/` must also be empty.
    #[clap(long)]
    pub out: PathBuf,
}

/// Which chains to upgrade.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Chains {
    /// The chains the upgrade applies to.
    Eligible,
    Ids(Vec<u64>),
}

impl FromStr for Chains {
    type Err = anyhow::Error;

    fn from_str(chains: &str) -> anyhow::Result<Self> {
        if chains == "eligible" {
            return Ok(Self::Eligible);
        }
        let mut ids = Vec::new();
        for id in chains.split(',') {
            anyhow::ensure!(
                !id.is_empty() && id.bytes().all(|b| b.is_ascii_digit()),
                "{id:?} is not a chain id: expected comma-separated chain ids or `eligible`"
            );
            let id: u64 = id.parse().with_context(|| format!("chain id {id}"))?;
            anyhow::ensure!(!ids.contains(&id), "chain {id} is listed twice");
            ids.push(id);
        }
        Ok(Self::Ids(ids))
    }
}

/// A command that writes into a chain's bundle directory.
enum ChainStep {
    SetUpgradeTimestamp(ChainSetUpgradeTimestampArgs),
    Upgrade(ChainUpgradeArgs),
}

pub async fn run(args: ChainUpgradeBundlesArgs) -> anyhow::Result<()> {
    check_upgrade(non_blank(&args.upgrade))?;
    check_fresh_out(&args.out, non_blank(&args.ecosystem_bundle).is_some())?;
    // Held until the scenarios are written: the fork stops when it is dropped.
    let fork = upgraded_fork(&args).await?;
    let args = match &fork {
        Some(fork) => ChainUpgradeBundlesArgs {
            l1_rpc_url: fork.rpc_url(),
            ..args
        },
        None => args,
    };
    let upgrade = non_blank(&args.upgrade);
    let ecosystem = ecosystem(&args);
    let chain_ids = selected_chains(&args.chains, upgrade, || {
        eligible_chain_ids(&ecosystem, &args.l1_rpc_url, upgrade)
    })
    .await?;
    if chain_ids.is_empty() {
        logger::info(format!("No chain to upgrade on {}", args.env));
        return Ok(());
    }
    let listed: Vec<String> = chain_ids.iter().map(u64::to_string).collect();
    logger::info(format!("Chains: {}", listed.join(" ")));

    for &chain_id in &chain_ids {
        for step in chain_steps(&args, chain_id) {
            match step {
                ChainStep::SetUpgradeTimestamp(step) => set_upgrade_timestamp::run(step)
                    .await
                    .with_context(|| format!("chain {chain_id} set-upgrade-timestamp"))?,
                ChainStep::Upgrade(step) => upgrade::run(step).await?,
            }
        }
    }

    finish(&args).await
}

/// The fork `--ecosystem-bundle` asks for: `--l1-rpc-url` with that bundle's upgrade applied.
async fn upgraded_fork(args: &ChainUpgradeBundlesArgs) -> anyhow::Result<Option<UpgradedFork>> {
    let Some(ecosystem_bundle) = non_blank(&args.ecosystem_bundle) else {
        return Ok(None);
    };
    let fork = bundle::fork_with_upgrade(
        Path::new(ecosystem_bundle),
        &args.env,
        non_blank(&args.upgrade),
        &args.l1_rpc_url,
        &args.out.join(ECOSYSTEM_REPLAY_DIR),
    )
    .await
    .context("replaying the ecosystem upgrade on a fork")?;
    logger::info(format!(
        "Preparing the chain bundles against the fork at {}",
        fork.rpc_url()
    ));
    Ok(Some(fork))
}

/// After the bundles: the `assertTxOrigin()` check, then the scenarios.
async fn finish(args: &ChainUpgradeBundlesArgs) -> anyhow::Result<()> {
    check_bundles(args).await?;
    chain_upgrade_scenarios::run(scenario_args(args)).await
}

/// Fail unless every bundle under `<out>/chain-upgrades/` ends with `assertTxOrigin()` when the
/// env configures an asserter, whatever left the call out.
async fn check_bundles(args: &ChainUpgradeBundlesArgs) -> anyhow::Result<()> {
    if !args.assert_tx_origin {
        return Ok(());
    }
    check_tx_origin_assertion::run(DevCheckTxOriginAssertionArgs {
        env: args.env.clone(),
        bundles: args.out.join(CHAIN_UPGRADES_DIR),
    })
    .await
}

fn non_blank(value: &str) -> Option<&str> {
    Some(value).filter(|value| !value.is_empty())
}

/// An upgrade names a directory under `upgrade-envs/`.
fn check_upgrade(upgrade: Option<&str>) -> anyhow::Result<()> {
    let Some(upgrade) = upgrade else {
        return Ok(());
    };
    let dir = upgrade_dir(upgrade)?;
    anyhow::ensure!(
        dir.is_dir(),
        "upgrade {upgrade:?} is not a directory under upgrade-envs/ ({})",
        dir.display()
    );
    Ok(())
}

/// Refuse old bundle and scenario output. A fresh ecosystem fork also needs a fresh replay journal.
fn check_fresh_out(out: &Path, replay_ecosystem: bool) -> anyhow::Result<()> {
    for dir in [CHAIN_UPGRADES_DIR, SIMULATOR_DIR]
        .into_iter()
        .chain(replay_ecosystem.then_some(ECOSYSTEM_REPLAY_DIR))
    {
        let dir = out.join(dir);
        let empty = match std::fs::read_dir(&dir) {
            Ok(mut entries) => entries.next().is_none(),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => true,
            Err(err) => return Err(err).with_context(|| format!("reading {}", dir.display())),
        };
        anyhow::ensure!(
            empty,
            "{} is not empty: pass an --out no earlier run wrote to",
            dir.display()
        );
    }
    Ok(())
}

/// The chains a run prepares: those `chains` lists, or the eligible ones. `eligible` reads the
/// chains `upgrade` applies to, or every eligible chain when it is `None`; a list without a named
/// upgrade is taken as it is.
async fn selected_chains<Eligible, Read>(
    chains: &Chains,
    upgrade: Option<&str>,
    eligible: Eligible,
) -> anyhow::Result<Vec<u64>>
where
    Eligible: FnOnce() -> Read,
    Read: Future<Output = anyhow::Result<Vec<u64>>>,
{
    match (chains, upgrade) {
        (Chains::Eligible, _) => eligible().await,
        (Chains::Ids(ids), Some(upgrade)) => {
            check_listed_are_eligible(ids, &eligible().await?, upgrade)?;
            Ok(ids.clone())
        }
        (Chains::Ids(ids), None) => Ok(ids.clone()),
    }
}

/// Refuse listed chains the named upgrade does not apply to: their scenarios would carry its name.
fn check_listed_are_eligible(ids: &[u64], eligible: &[u64], upgrade: &str) -> anyhow::Result<()> {
    let outside: Vec<String> = ids
        .iter()
        .filter(|id| !eligible.contains(id))
        .map(u64::to_string)
        .collect();
    anyhow::ensure!(
        outside.is_empty(),
        "upgrade {upgrade} does not apply to chain(s) {} (`chain eligible-chains --upgrade \
         {upgrade}` lists those it does); leave --upgrade blank to prepare them unnamed",
        outside.join(", ")
    );
    Ok(())
}

fn ecosystem(args: &ChainUpgradeBundlesArgs) -> EcosystemArgs {
    EcosystemArgs {
        bridgehub: None,
        env: Some(args.env.clone()),
        upgrade_env_dir: None,
    }
}

fn chain_dir(out: &Path, chain_id: u64) -> PathBuf {
    out.join(CHAIN_UPGRADES_DIR).join(chain_id.to_string())
}

/// One chain's steps, in manifest order: the timestamp bundle goes before the upgrade's.
fn chain_steps(args: &ChainUpgradeBundlesArgs, chain_id: u64) -> Vec<ChainStep> {
    let shared = SharedRunArgs {
        l1_rpc_url: args.l1_rpc_url.clone(),
        out: Some(chain_dir(&args.out, chain_id)),
        subdir: None,
        forge_args: ForgeScriptArgs::default(),
    };
    let skip_tx_origin_assertion = !args.assert_tx_origin;
    let mut steps = Vec::new();
    if let Some(timestamp) = non_blank(&args.upgrade_timestamp) {
        steps.push(ChainStep::SetUpgradeTimestamp(
            ChainSetUpgradeTimestampArgs {
                topology: EcosystemChainArgs {
                    ecosystem: ecosystem(args),
                    chain_id,
                },
                access_control_restriction: args.access_control_restriction,
                upgrade_timestamp: timestamp.to_string(),
                skip_tx_origin_assertion,
                shared: shared.clone(),
            },
        ));
    }
    steps.push(ChainStep::Upgrade(ChainUpgradeArgs {
        topology: ecosystem(args),
        chain_id: Some(chain_id),
        access_control_restriction: args.access_control_restriction,
        da_mode: None,
        l1_da_validator: None,
        l2_da_commitment_scheme: None,
        acknowledge_unrecommended_noda: args.acknowledge_unrecommended_noda,
        enable_zisk: args.enable_zisk,
        l1_tx_filtering: args.l1_tx_filtering,
        skip_tx_origin_assertion,
        shared,
    }));
    steps
}

/// The scenarios of every chain directory under `<out>/chain-upgrades/`, named after the upgrade.
fn scenario_args(args: &ChainUpgradeBundlesArgs) -> ChainUpgradeScenariosArgs {
    ChainUpgradeScenariosArgs {
        env: args.env.clone(),
        chain_upgrades: args.out.join(CHAIN_UPGRADES_DIR),
        simulator_dir: args.out.join(SIMULATOR_DIR),
        l1_rpc_url: args.l1_rpc_url.clone(),
        upgrade: non_blank(&args.upgrade).map(str::to_string),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const ACR: &str = "0x00000000000000000000000000000000000000aa";

    /// The arguments as `generate-chain-upgrade-calldata.yaml` passes them, inputs at their
    /// defaults but for `overrides` (`flag`, `value`).
    fn workflow_args(overrides: &[(&str, &str)]) -> ChainUpgradeBundlesArgs {
        let mut inputs = vec![
            ("--env", "testnet"),
            ("--l1-rpc-url", "http://l1"),
            ("--chains", "eligible"),
            ("--upgrade", ""),
            ("--upgrade-timestamp", ""),
            ("--access-control-restriction", ZERO_ADDRESS),
            ("--acknowledge-unrecommended-noda", "false"),
            ("--assert-tx-origin", "true"),
            ("--l1-tx-filtering", "unchanged"),
            ("--out", "/contracts/work"),
        ];
        for (flag, value) in overrides {
            if let Some(input) = inputs.iter_mut().find(|(f, _)| f == flag) {
                input.1 = value;
            } else {
                inputs.push((flag, value));
            }
        }
        let argv = std::iter::once("upgrade-bundles")
            .chain(inputs.iter().flat_map(|(flag, value)| [*flag, *value]));
        ChainUpgradeBundlesArgs::try_parse_from(argv).unwrap()
    }

    #[test]
    fn chains_are_chain_ids_or_eligible() {
        assert_eq!("eligible".parse::<Chains>().unwrap(), Chains::Eligible);
        assert_eq!("5790".parse::<Chains>().unwrap(), Chains::Ids(vec![5790]));
        assert_eq!(
            "61703,5790".parse::<Chains>().unwrap(),
            Chains::Ids(vec![61703, 5790])
        );
        for chains in [
            "",
            "5790,",
            ",5790",
            "5790 61703",
            " 5790",
            "+5790",
            "0x169e",
            "eligible,5790",
            "Eligible",
            "18446744073709551616",
            "5790,5790",
        ] {
            assert!(chains.parse::<Chains>().is_err(), "{chains:?}");
        }
    }

    #[test]
    fn blank_inputs_leave_their_step_out() {
        let args = workflow_args(&[]);
        assert_eq!(args.chains, Chains::Eligible);
        assert_eq!(scenario_args(&args).upgrade, None);
        let steps = chain_steps(&args, 5790);
        let [ChainStep::Upgrade(upgrade)] = steps.as_slice() else {
            panic!("expected the upgrade step alone");
        };
        assert!(!upgrade.acknowledge_unrecommended_noda);
        assert!(!upgrade.skip_tx_origin_assertion);
        assert!(!upgrade.enable_zisk);
        assert_eq!(upgrade.l1_tx_filtering, L1TxFiltering::Unchanged);
    }

    /// The workflow omits `--ecosystem-bundle` unless it downloaded one.
    #[tokio::test]
    async fn a_blank_ecosystem_bundle_leaves_l1_as_it_is() {
        let args = workflow_args(&[]);
        assert_eq!(args.ecosystem_bundle, "");
        assert!(upgraded_fork(&args).await.unwrap().is_none());

        let args = workflow_args(&[("--ecosystem-bundle", "/contracts/work/ecosystem-bundle")]);
        assert_eq!(args.ecosystem_bundle, "/contracts/work/ecosystem-bundle");
        // No such directory here: refused before anything is forked.
        let error = upgraded_fork(&args).await.err().unwrap();
        assert!(
            format!("{error:#}").contains("deploy bundle not found"),
            "{error:#}"
        );
    }

    /// The workflow's dropdown starts on `choose`, so a dispatch that leaves it there is refused.
    #[test]
    fn the_l1_tx_filtering_choice_reaches_every_chain_and_has_no_default() {
        let args = workflow_args(&[("--l1-tx-filtering", "enable")]);
        for chain_id in [5790, 61703] {
            let steps = chain_steps(&args, chain_id);
            let [ChainStep::Upgrade(upgrade)] = steps.as_slice() else {
                panic!("expected the upgrade step alone");
            };
            assert_eq!(upgrade.l1_tx_filtering, L1TxFiltering::Enable);
        }
        let parse = |filtering: Option<&str>| {
            let mut argv = vec![
                "upgrade-bundles",
                "--env",
                "testnet",
                "--l1-rpc-url",
                "http://l1",
                "--chains",
                "eligible",
                "--out",
                "/contracts/work",
            ];
            if let Some(filtering) = filtering {
                argv.extend(["--l1-tx-filtering", filtering]);
            }
            ChainUpgradeBundlesArgs::try_parse_from(argv)
        };
        assert!(parse(Some("unchanged")).is_ok());
        for refused in [None, Some("choose"), Some("")] {
            assert!(parse(refused).is_err(), "{refused:?}");
        }
    }

    /// The workflow appends a bare `--enable-zisk` when its checkbox is ticked, and nothing
    /// otherwise.
    #[test]
    fn the_zisk_opt_in_reaches_every_chain() {
        let argv = |zisk: &[&'static str]| {
            let mut argv = vec![
                "upgrade-bundles",
                "--env",
                "testnet",
                "--l1-rpc-url",
                "http://l1",
                "--chains",
                "5790,61703",
                "--l1-tx-filtering",
                "unchanged",
                "--out",
                "/contracts/work",
            ];
            argv.extend(zisk);
            argv
        };
        for (zisk, enabled) in [(&[][..], false), (&["--enable-zisk"][..], true)] {
            let args = ChainUpgradeBundlesArgs::try_parse_from(argv(zisk)).unwrap();
            for chain_id in [5790, 61703] {
                let steps = chain_steps(&args, chain_id);
                let [ChainStep::Upgrade(upgrade)] = steps.as_slice() else {
                    panic!("expected the upgrade step alone");
                };
                assert_eq!(upgrade.enable_zisk, enabled);
            }
        }
    }

    #[test]
    fn a_chain_gets_its_timestamp_then_its_upgrade_in_its_own_directory() {
        let args = workflow_args(&[
            ("--chains", "5790,61703"),
            ("--upgrade-timestamp", "1767225600"),
            ("--access-control-restriction", ACR),
            ("--acknowledge-unrecommended-noda", "true"),
            ("--assert-tx-origin", "false"),
        ]);
        let acr: Address = ACR.parse().unwrap();
        for chain_id in [5790, 61703] {
            let out = PathBuf::from(format!("/contracts/work/chain-upgrades/{chain_id}"));
            let steps = chain_steps(&args, chain_id);
            let [ChainStep::SetUpgradeTimestamp(timestamp), ChainStep::Upgrade(upgrade)] =
                steps.as_slice()
            else {
                panic!("expected the timestamp step, then the upgrade step");
            };
            assert_eq!(timestamp.topology.ecosystem.env.as_deref(), Some("testnet"));
            assert_eq!(timestamp.topology.chain_id, chain_id);
            assert_eq!(timestamp.upgrade_timestamp, "1767225600");
            assert_eq!(timestamp.access_control_restriction, acr);
            assert!(timestamp.skip_tx_origin_assertion);
            assert_eq!(timestamp.shared.out.as_ref(), Some(&out));
            assert_eq!(timestamp.shared.l1_rpc_url, "http://l1");

            assert_eq!(upgrade.topology.env.as_deref(), Some("testnet"));
            assert_eq!(upgrade.chain_id, Some(chain_id));
            assert_eq!(upgrade.access_control_restriction, acr);
            assert!(upgrade.acknowledge_unrecommended_noda);
            assert!(upgrade.skip_tx_origin_assertion);
            assert!(upgrade.da_mode.is_none());
            assert_eq!(upgrade.shared.out.as_ref(), Some(&out));
            assert_eq!(upgrade.shared.l1_rpc_url, "http://l1");
        }
    }

    #[test]
    fn scenarios_cover_every_chain_directory() {
        let args = workflow_args(&[("--upgrade", "v0.33.2-verifier")]);
        let scenarios = scenario_args(&args);
        assert_eq!(scenarios.env, "testnet");
        assert_eq!(scenarios.l1_rpc_url, "http://l1");
        assert_eq!(scenarios.upgrade.as_deref(), Some("v0.33.2-verifier"));
        assert_eq!(
            scenarios.chain_upgrades,
            PathBuf::from("/contracts/work/chain-upgrades")
        );
        assert_eq!(
            chain_dir(&args.out, 5790).parent(),
            Some(scenarios.chain_upgrades.as_path())
        );
        assert_eq!(
            scenarios.simulator_dir,
            PathBuf::from("/contracts/work/simulator")
        );
    }

    #[test]
    fn an_upgrade_is_a_directory_under_upgrade_envs() {
        check_upgrade(None).unwrap();
        assert!(check_upgrade(Some("../v0.33.2-verifier")).is_err());
        assert!(check_upgrade(Some("../upgrade-envs/v0.33.2-verifier")).is_err());
        if crate::common::paths::resolve_l1_contracts_path().is_err() {
            return; // no checkout around the test binary
        }
        check_upgrade(Some("v0.33.2-verifier")).unwrap();
        assert!(check_upgrade(Some("v0.33.2-missing")).is_err());
    }

    #[tokio::test]
    async fn a_missing_upgrade_is_refused_before_any_rpc() {
        if crate::common::paths::resolve_l1_contracts_path().is_err() {
            return; // no checkout around the test binary
        }
        let out = tempfile::tempdir().unwrap();
        for chains in ["5790", "eligible"] {
            let args = workflow_args(&[
                ("--chains", chains),
                ("--upgrade", "v0.33.2-missing"),
                ("--l1-rpc-url", "http://127.0.0.1:1"),
                ("--out", out.path().to_str().unwrap()),
            ]);
            let err = format!("{:#}", run(args).await.unwrap_err());
            assert!(
                err.contains("is not a directory under upgrade-envs/"),
                "{chains}: {err}"
            );
        }
        assert!(std::fs::read_dir(out.path()).unwrap().next().is_none());
    }

    /// A listed chain is checked against the chains the named upgrade applies to, read from L1
    /// before anything is prepared: the URL does not answer.
    #[tokio::test]
    async fn a_run_reads_which_listed_chains_a_named_upgrade_applies_to() {
        if crate::common::paths::resolve_l1_contracts_path().is_err() {
            return; // no checkout around the test binary
        }
        let out = tempfile::tempdir().unwrap();
        let args = workflow_args(&[
            ("--chains", "5790"),
            ("--upgrade", "v0.33.2-verifier"),
            ("--l1-rpc-url", "http://127.0.0.1:1"),
            ("--out", out.path().to_str().unwrap()),
        ]);
        let err = format!("{:#}", run(args).await.unwrap_err());
        assert!(err.contains("bridgehub.getAllZKChainChainIDs()"), "{err}");
        assert!(std::fs::read_dir(out.path()).unwrap().next().is_none());
    }

    /// `eligible` stands in for the L1 read, which `eligible_chains` tests against a mocked L1.
    #[tokio::test]
    async fn a_named_upgrade_takes_only_listed_chains_it_applies_to() {
        const UPGRADE: Option<&str> = Some("v0.35.0-upgrade-system");
        let eligible = || async { Ok(vec![61703, 5790]) };
        let listed = |ids: &[u64]| Chains::Ids(ids.to_vec());
        assert_eq!(
            selected_chains(&Chains::Eligible, UPGRADE, eligible)
                .await
                .unwrap(),
            [61703, 5790]
        );
        assert_eq!(
            selected_chains(&listed(&[5790]), UPGRADE, eligible)
                .await
                .unwrap(),
            [5790]
        );
        let err = format!(
            "{:#}",
            selected_chains(&listed(&[5790, 270, 300]), UPGRADE, eligible)
                .await
                .unwrap_err()
        );
        assert!(
            err.contains("does not apply to chain(s) 270, 300 "),
            "{err}"
        );
        // Without a named upgrade, the list is taken as it is, and L1 is not read.
        let unread = || async { anyhow::bail!("L1 read") };
        assert_eq!(
            selected_chains(&listed(&[5790, 270]), None, unread)
                .await
                .unwrap(),
            [5790, 270]
        );
    }

    /// A rerun into the same `--out` would append to each chain's manifest and replay the earlier
    /// run's chains in the scenarios.
    #[tokio::test]
    async fn a_run_refuses_an_out_an_earlier_run_wrote_to() {
        let out = tempfile::tempdir().unwrap();
        check_fresh_out(out.path(), true).unwrap();
        for dir in [CHAIN_UPGRADES_DIR, SIMULATOR_DIR, ECOSYSTEM_REPLAY_DIR] {
            std::fs::create_dir(out.path().join(dir)).unwrap();
        }
        check_fresh_out(out.path(), true).unwrap();
        for leftover in ["chain-upgrades/5790", "simulator/5790.yaml"] {
            let leftover = out.path().join(leftover);
            std::fs::write(&leftover, "").unwrap();
            // Before any RPC: the URL does not answer.
            let args = workflow_args(&[
                ("--chains", "5790"),
                ("--l1-rpc-url", "http://127.0.0.1:1"),
                ("--out", out.path().to_str().unwrap()),
            ]);
            let err = format!("{:#}", run(args).await.unwrap_err());
            assert!(err.contains("is not empty"), "{err}");
            std::fs::remove_file(leftover).unwrap();
        }
        std::fs::write(out.path().join("ecosystem-replay/executed.json"), "{}").unwrap();
        check_fresh_out(out.path(), false).unwrap();
        let args = workflow_args(&[
            ("--ecosystem-bundle", "/missing-bundle"),
            ("--out", out.path().to_str().unwrap()),
        ]);
        let err = run(args).await.unwrap_err().to_string();
        assert!(err.contains("ecosystem-replay is not empty"), "{err}");
    }

    #[tokio::test]
    async fn a_bundle_without_the_assertion_fails_unless_it_is_turned_off() {
        if crate::common::paths::resolve_l1_contracts_path().is_err() {
            return; // no checkout around the test binary
        }
        let out = tempfile::tempdir().unwrap();
        let bundle = out
            .path()
            .join(CHAIN_UPGRADES_DIR)
            .join("5790/01_chain.upgrade_0x01.safe.json");
        std::fs::create_dir_all(bundle.parent().unwrap()).unwrap();
        let safe_json = serde_json::json!({"transactions": [
            {"to": ACR, "data": "0x1234", "value": "0"},
        ]});
        std::fs::write(&bundle, safe_json.to_string()).unwrap();

        let args = |assert_tx_origin| {
            workflow_args(&[
                ("--env", "zksync-os-mainnet"),
                ("--assert-tx-origin", assert_tx_origin),
                ("--out", out.path().to_str().unwrap()),
            ])
        };
        let err = format!("{:#}", finish(&args("true")).await.unwrap_err());
        assert!(err.contains("do not end with assertTxOrigin()"), "{err}");
        assert!(!out.path().join(SIMULATOR_DIR).exists());
        check_bundles(&args("false")).await.unwrap();
        // testnet configures no asserter.
        check_bundles(&workflow_args(&[("--out", out.path().to_str().unwrap())]))
            .await
            .unwrap();
    }
}

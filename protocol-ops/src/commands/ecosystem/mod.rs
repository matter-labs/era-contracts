//! Ecosystem-level commands.
//!
//! The upgrade flow runs as Phase 1 (`UpgradePrepareAll`) → Phase 2
//! (`UpgradeGovernance`) → Phase 3 (per-chain `Admin.upgradeChainFromVersion` in
//! [`crate::commands::chain::upgrade`]).
//! Each `EcosystemCommands` variant carries the per-phase doc.

use clap::Subcommand;

use crate::{
    commands::ecosystem::broadcast::UpgradeBroadcastArgs,
    commands::ecosystem::bundle::{
        ApplyUpgradeOnForkArgs, RehearseUpgradeArgs, ReplayBundleArgs, VerifyBundleArgs,
    },
    commands::ecosystem::init::EcosystemInitArgs,
    commands::ecosystem::simulator::GovernanceTomlToSimulatorArgs,
    commands::ecosystem::upgrade::{ListCtmsArgs, UpgradeGovernanceArgs, UpgradePrepareAllArgs},
    commands::ecosystem::verify_upgrade::VerifyUpgradeArgs,
};

pub mod broadcast;
pub mod bundle;
pub mod chain_upgrade_scenarios;
pub mod init;
pub mod simulator;
pub mod upgrade;
pub mod upgrade_full;
pub mod upgrade_inner;
pub mod verifier_only_check;
pub mod verify_upgrade;
pub mod zk_governance;

#[derive(Subcommand, Debug)]
#[allow(clippy::large_enum_variant)]
pub enum EcosystemCommands {
    /// Initialize ecosystem
    Init(EcosystemInitArgs),
    /// Phase 1 of the ecosystem upgrade: deploys all new ecosystem contracts
    /// (core + per-CTM impls + new zk-governance set) on
    /// a single anvil fork, emits operational admin bundles for CTM-owned
    /// surfaces, and writes the merged `<env-out>/ecosystem.toml` for
    /// Phase 2 to replay.
    #[command(name = "upgrade-prepare-all")]
    UpgradePrepareAll(UpgradePrepareAllArgs),
    /// Phase 2 of the ecosystem upgrade: replays governance stages 0+1+2 on
    /// a single anvil fork (governance owner signs). Emits one Safe bundle
    /// containing all three governance calls. Auto-discovers
    /// `<env-out>/ecosystem.toml` when `--env` is set, or pass
    /// `--governance-toml` explicitly.
    #[command(name = "upgrade-governance")]
    UpgradeGovernance(UpgradeGovernanceArgs),
    /// Verify ecosystem upgrade artifacts produced by upgrade-prepare.
    #[command(name = "verify-upgrade")]
    VerifyUpgrade(VerifyUpgradeArgs),
    /// Broadcast the bundles produced by `upgrade-prepare-all` to a real (or
    /// fork) RPC under the supplied EOA keys. Multi-bundle dispatcher around
    /// `dev execute-safe`: reads `manifest.json`, replays each bundle in order
    /// signed by its declared `target`. Direct EOA broadcast — no Safe UI.
    #[command(name = "upgrade-broadcast")]
    UpgradeBroadcast(UpgradeBroadcastArgs),
    /// Fork L1, run the release's `upgrade-prepare-all` (or a `forge-script` upgrade's own
    /// script, per `upgrade-envs/<upgrade>/upgrade.toml`), pack the deploy bundle, replay every
    /// bundle under impersonation and run the upgrade's checks (PUVT for `prepare-all`).
    /// Nothing is signed; the fork is stopped afterwards.
    RehearseUpgrade(RehearseUpgradeArgs),
    /// Consume a deploy bundle: rehearse it on a fresh fork, broadcast the deployer's bundles
    /// for real, or only run PUVT against a chain it was already broadcast to.
    ReplayBundle(ReplayBundleArgs),
    /// Check a deploy bundle's files against the digests in its `bundle-metadata.json`.
    VerifyBundle(VerifyBundleArgs),
    /// Run a prepared ecosystem upgrade on an anvil fork that is already running: every bundle
    /// of its manifest under impersonation, then governance stages 0, 1 and 2 from the
    /// Bridgehub's owner. What `chain upgrade-bundles --ecosystem-bundle` does on its own fork.
    ApplyUpgradeOnFork(ApplyUpgradeOnForkArgs),
    /// Print a starter `--ctm-config` TOML by enumerating every CTM
    /// registered on the supplied bridgehub. Use this on stage / mainnet to
    /// discover the Atlas CTM address without having to look it up by hand.
    #[command(name = "list-ctms")]
    ListCtms(ListCtmsArgs),
    /// Convert a protocol-ops Safe-bundle manifest (e.g. from `chain upgrade`) into a
    /// transaction-simulator scenario.
    #[command(name = "manifest-to-simulator")]
    ManifestToSimulator(simulator::ManifestToSimulatorArgs),

    /// Convert a protocol-ops governance TOML into transaction-simulator JSON.
    #[command(name = "governance-toml-to-simulator")]
    GovernanceTomlToSimulator(GovernanceTomlToSimulatorArgs),

    /// Write a transaction-simulator scenario for every chain's upgrade bundles in a directory.
    #[command(name = "chain-upgrade-scenarios")]
    ChainUpgradeScenarios(chain_upgrade_scenarios::ChainUpgradeScenariosArgs),
}

pub async fn run(args: EcosystemCommands) -> anyhow::Result<()> {
    match args {
        EcosystemCommands::Init(args) => init::run(args).await,
        EcosystemCommands::UpgradePrepareAll(args) => upgrade::run_upgrade_prepare_all(args).await,
        EcosystemCommands::ManifestToSimulator(args) => {
            simulator::run_manifest_to_simulator(args).await
        }
        EcosystemCommands::UpgradeGovernance(args) => upgrade::run_upgrade_governance(args).await,
        EcosystemCommands::VerifyUpgrade(args) => verify_upgrade::run(args).await,
        EcosystemCommands::UpgradeBroadcast(args) => broadcast::run(args).await,
        EcosystemCommands::RehearseUpgrade(args) => bundle::run_rehearse_upgrade(args).await,
        EcosystemCommands::ReplayBundle(args) => bundle::run_replay_bundle(args).await,
        EcosystemCommands::VerifyBundle(args) => bundle::run_verify_bundle(args),
        EcosystemCommands::ApplyUpgradeOnFork(args) => {
            bundle::run_apply_upgrade_on_fork(args).await
        }
        EcosystemCommands::ListCtms(args) => upgrade::run_list_ctms(args).await,
        EcosystemCommands::GovernanceTomlToSimulator(args) => simulator::run(args).await,
        EcosystemCommands::ChainUpgradeScenarios(args) => chain_upgrade_scenarios::run(args).await,
    }
}

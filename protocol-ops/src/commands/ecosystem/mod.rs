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
    commands::ecosystem::deployer_plan::CheckDeployerPlanArgs,
    commands::ecosystem::etherscan::{EtherscanCheckArgs, EtherscanVerifyArgs},
    commands::ecosystem::init::EcosystemInitArgs,
    commands::ecosystem::simulator::GovernanceTomlToSimulatorArgs,
    commands::ecosystem::upgrade::{ListCtmsArgs, UpgradeGovernanceArgs, UpgradePrepareAllArgs},
    commands::ecosystem::verify_bootstrap::VerifyBootstrapArgs,
};

pub mod broadcast;
pub mod bundle;
pub mod chain_upgrade_scenarios;
pub mod deployer_plan;
pub mod etherscan;
pub mod init;
pub mod simulator;
pub mod upgrade;
pub mod upgrade_full;
pub mod upgrade_inner;
pub mod verifier_only_check;
pub mod verify_bootstrap;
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
    /// Phase 2 of the ecosystem upgrade: replays the package's one governance
    /// bundle on an anvil fork (governance owner signs) and emits one Safe
    /// bundle carrying it. Auto-discovers `<env-out>/ecosystem.toml` when
    /// `--env` is set, or pass `--governance-toml` explicitly.
    #[command(name = "upgrade-governance")]
    UpgradeGovernance(UpgradeGovernanceArgs),
    /// Verify a v35 registry-driven upgrade package — an upgrade of 1..3 executor legs, the
    /// one-time bootstrap edge or a transition replacement, decided from its calldata. Checks
    /// object provenance and construction, the authority binding and the owner it lands on, every
    /// proxy row's slot and departing implementation, readiness, and that the governance calldata
    /// invokes the reviewed legs as one contiguous run in canonical order. Read-only.
    #[command(name = "verify-bootstrap", visible_alias = "verify-package")]
    VerifyBootstrap(VerifyBootstrapArgs),
    /// Broadcast the bundles produced by `upgrade-prepare-all` to a real (or
    /// fork) RPC under the supplied EOA keys. Multi-bundle dispatcher around
    /// `dev execute-safe`: reads `manifest.json`, replays each bundle in order
    /// signed by its declared `target`. Direct EOA broadcast — no Safe UI.
    #[command(name = "upgrade-broadcast")]
    UpgradeBroadcast(UpgradeBroadcastArgs),
    /// Fork L1, run the release's `upgrade-prepare-all` (or a `forge-script` upgrade's own
    /// script, per `upgrade-envs/<upgrade>/upgrade.toml`), pack the deploy bundle, replay every
    /// bundle under impersonation and run the upgrade's checks (`verify-bootstrap` for
    /// `prepare-all`).
    /// Nothing is signed; the fork is stopped afterwards.
    RehearseUpgrade(RehearseUpgradeArgs),
    /// Consume a deploy bundle: rehearse it on a fresh fork, broadcast the deployer's bundles
    /// for real, or only run the upgrade's checks against a chain it was already broadcast to.
    ReplayBundle(ReplayBundleArgs),
    /// Check a deploy bundle's files against the digests in its `bundle-metadata.json`.
    VerifyBundle(VerifyBundleArgs),
    /// Hold every call the deployer would sign to this checkout before anything is signed: no
    /// value; CREATE2 deployments only under the env's salts, of reviewed code the package records
    /// or names; every other call only from the reviewed allowlist. `replay-bundle` runs it before
    /// a fork rehearsal or a broadcast.
    #[command(name = "check-deployer-plan")]
    CheckDeployerPlan(CheckDeployerPlanArgs),
    /// Submit every contract the deploy bundle logged to Etherscan. With `--l1-rpc-url` it runs
    /// next to the broadcast and submits each contract as soon as its code is on L1.
    #[command(name = "etherscan-verify")]
    EtherscanVerify(EtherscanVerifyArgs),
    /// Hold what Etherscan shows for every contract the deploy bundle logged to this checkout:
    /// the contract name and every source file, comments included. Read-only.
    #[command(name = "etherscan-check")]
    EtherscanCheck(EtherscanCheckArgs),
    /// Run a prepared ecosystem upgrade on an anvil fork that is already running: every bundle
    /// of its manifest under impersonation, then its governance executions. What
    /// `chain upgrade-bundles --ecosystem-bundle` does on its own fork.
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
        EcosystemCommands::VerifyBootstrap(args) => verify_bootstrap::run(args).await,
        EcosystemCommands::UpgradeBroadcast(args) => broadcast::run(args).await,
        EcosystemCommands::RehearseUpgrade(args) => bundle::run_rehearse_upgrade(args).await,
        EcosystemCommands::ReplayBundle(args) => bundle::run_replay_bundle(args).await,
        EcosystemCommands::VerifyBundle(args) => bundle::run_verify_bundle(args),
        EcosystemCommands::CheckDeployerPlan(args) => deployer_plan::run(args).await,
        EcosystemCommands::EtherscanVerify(args) => etherscan::run_verify(args).await,
        EcosystemCommands::EtherscanCheck(args) => etherscan::run_check(args).await,
        EcosystemCommands::ApplyUpgradeOnFork(args) => {
            bundle::run_apply_upgrade_on_fork(args).await
        }
        EcosystemCommands::ListCtms(args) => upgrade::run_list_ctms(args).await,
        EcosystemCommands::GovernanceTomlToSimulator(args) => simulator::run(args).await,
        EcosystemCommands::ChainUpgradeScenarios(args) => chain_upgrade_scenarios::run(args).await,
    }
}

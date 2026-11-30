use clap::Subcommand;

use crate::commands::dev::{
    check_tx_origin_assertion::DevCheckTxOriginAssertionArgs, execute_safe::DevExecuteSafeArgs,
    execution_runbook::DevExecutionRunbookArgs, l1_network::DevL1NetworkArgs,
    manifest_to_simulator::DevManifestToSimulatorArgs, upgrade_kind::DevUpgradeKindArgs,
};

pub mod check_tx_origin_assertion;
pub mod execute_manifest;
pub mod execute_safe;
pub mod execution_runbook;
pub mod l1_network;
pub mod manifest_to_simulator;
pub mod upgrade_kind;

#[derive(Subcommand, Debug)]
pub enum DevCommands {
    /// Execute one Gnosis Safe Transaction Builder JSON file under one signer
    /// (`--safe-file` + `--private-key`). For multi-bundle manifests, use
    /// `zk-deployer execute-manifest` which matches each bundle to the correct
    /// signer automatically.
    ExecuteSafe(DevExecuteSafeArgs),
    /// Convert a Safe-bundle manifest.json into transaction-simulator JSON
    ManifestToSimulator(DevManifestToSimulatorArgs),
    /// Render EXECUTE.md, the copy-into-MetaMask runbook, from an upgrade's transaction list
    ExecutionRunbook(DevExecutionRunbookArgs),
    /// Print how an upgrade is prepared: `prepare-all`, `verifier-only` or `forge-script`
    UpgradeKind(DevUpgradeKindArgs),
    /// Print the L1 an environment settles on: `mainnet`, `sepolia`, …
    #[command(name = "l1-network")]
    L1Network(DevL1NetworkArgs),
    /// Check that every Safe bundle in a directory ends with the env's `assertTxOrigin()`
    CheckTxOriginAssertion(DevCheckTxOriginAssertionArgs),
}

pub async fn run(args: DevCommands) -> anyhow::Result<()> {
    match args {
        DevCommands::ExecuteSafe(args) => execute_safe::run(args).await,
        DevCommands::ManifestToSimulator(args) => manifest_to_simulator::run(args).await,
        DevCommands::ExecutionRunbook(args) => execution_runbook::run(args).await,
        DevCommands::UpgradeKind(args) => upgrade_kind::run(args).await,
        DevCommands::L1Network(args) => l1_network::run(args).await,
        DevCommands::CheckTxOriginAssertion(args) => check_tx_origin_assertion::run(args).await,
    }
}

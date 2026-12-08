use clap::Subcommand;

use crate::commands::chain::{
    eligible_chains::ChainEligibleChainsArgs, init::ChainInitArgs,
    set_da_validator_pair::ChainSetDaValidatorPairArgs,
    set_upgrade_timestamp::ChainSetUpgradeTimestampArgs, upgrade::ChainUpgradeArgs,
    upgrade_bundles::ChainUpgradeBundlesArgs, validator::ChainValidatorArgs,
};

pub mod eligible_chains;
pub mod init;
pub mod set_da_validator_pair;
pub mod set_upgrade_timestamp;
pub mod upgrade;
pub mod upgrade_bundles;
pub mod validator;

#[derive(Subcommand, Debug)]
#[allow(clippy::large_enum_variant)]
pub enum ChainCommands {
    /// Initialize new chain
    Init(ChainInitArgs),
    /// Upgrade chain to new protocol version
    Upgrade(ChainUpgradeArgs),
    /// Prepare several chains' upgrade bundles and their simulator scenarios, as
    /// generate-chain-upgrade-calldata.yaml does
    UpgradeBundles(ChainUpgradeBundlesArgs),
    /// Print the ids of the chains a chain upgrade applies to
    EligibleChains(ChainEligibleChainsArgs),
    /// Set upgrade timestamp so server can detect pending upgrade
    SetUpgradeTimestamp(ChainSetUpgradeTimestampArgs),
    /// Set the chain's DA validator pair (L1 validator + L2 commitment scheme).
    /// Use post-upgrade, when the upgrade resets the chain's DA validator and
    /// the operator must re-set it before the chain can commit batches.
    SetDaValidatorPair(ChainSetDaValidatorPairArgs),
    /// Add a validator to the chain's ValidatorTimelock (all batch operator roles)
    AddValidator(ChainValidatorArgs),
    /// Remove a validator from the chain's ValidatorTimelock (revokes all batch operator roles)
    RemoveValidator(ChainValidatorArgs),
}

pub async fn run(args: ChainCommands) -> anyhow::Result<()> {
    match args {
        ChainCommands::Init(args) => init::run(args).await,
        ChainCommands::Upgrade(args) => upgrade::run(args).await,
        ChainCommands::UpgradeBundles(args) => upgrade_bundles::run(args).await,
        ChainCommands::EligibleChains(args) => eligible_chains::run(args).await,
        ChainCommands::SetUpgradeTimestamp(args) => set_upgrade_timestamp::run(args).await,
        ChainCommands::SetDaValidatorPair(args) => set_da_validator_pair::run(args).await,
        ChainCommands::AddValidator(args) => validator::run_add(args).await,
        ChainCommands::RemoveValidator(args) => validator::run_remove(args).await,
    }
}

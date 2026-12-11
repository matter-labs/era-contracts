use clap::Parser;

use crate::common::env_config::default_upgrade;
use crate::common::upgrade_descriptor::UpgradeDescriptor;

/// Print `prepare-all` or `forge-script` for a runnable upgrade under `upgrade-envs/`, as
/// `upgrade.toml` declares it. Workflows use this to reject upgrades that need their release branch.
#[derive(Debug, Clone, Parser)]
pub struct DevUpgradeKindArgs {
    /// Upgrade directory under `l1-contracts/upgrade-envs/`.
    #[clap(long, required_unless_present = "current_release")]
    pub upgrade: Option<String>,

    /// Print the current release's upgrade directory name instead of its kind.
    #[clap(long, conflicts_with = "upgrade")]
    pub current_release: bool,
}

pub async fn run(args: DevUpgradeKindArgs) -> anyhow::Result<()> {
    if let Some(upgrade) = args.upgrade.as_deref() {
        println!("{}", UpgradeDescriptor::load_runnable(upgrade)?.kind());
    } else {
        println!("{}", default_upgrade()?);
    }
    Ok(())
}

use clap::Parser;

use crate::common::env_config::default_upgrade;
use crate::common::upgrade_descriptor::UpgradeDescriptor;

/// Print how an upgrade under `upgrade-envs/` is prepared: `prepare-all`, `verifier-only` or
/// `forge-script`, as `upgrade.toml` declares it. The workflows branch on this. Fails for an upgrade
/// this checkout cannot run (`UpgradeDescriptor::load_runnable`), so they stop here.
#[derive(Debug, Clone, Parser)]
pub struct DevUpgradeKindArgs {
    /// Upgrade directory under `l1-contracts/upgrade-envs/`, e.g. `v0.33.2-verifier`.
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

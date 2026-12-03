use clap::Parser;

use crate::common::upgrade_descriptor::UpgradeDescriptor;

/// Print how an upgrade under `upgrade-envs/` is prepared: `prepare-all`, `verifier-only` or
/// `forge-script`, as `upgrade.toml` declares it. The workflows branch on this.
#[derive(Debug, Clone, Parser)]
pub struct DevUpgradeKindArgs {
    /// Upgrade directory under `l1-contracts/upgrade-envs/`, e.g. `v0.33.2-verifier`.
    #[clap(long)]
    pub upgrade: String,
}

pub async fn run(args: DevUpgradeKindArgs) -> anyhow::Result<()> {
    println!("{}", UpgradeDescriptor::load(&args.upgrade)?.kind());
    Ok(())
}

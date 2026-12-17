use clap::Parser;

use crate::common::env_config::EnvConfig;

/// Print the L1 an environment settles on (`mainnet`, `sepolia`, …), from the `l1_chain_id` of
/// its permanent values. The workflows pick the env's RPC secret by it.
#[derive(Debug, Clone, Parser)]
pub struct DevL1NetworkArgs {
    /// Environment (`upgrade-envs/permanent-values/<env>.toml`).
    #[clap(long)]
    pub env: String,
}

pub async fn run(args: DevL1NetworkArgs) -> anyhow::Result<()> {
    let network = EnvConfig::load(&args.env)?.l1_network()?;
    println!("{}", network.to_string().to_lowercase());
    Ok(())
}

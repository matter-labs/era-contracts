use std::path::Path;

use alloy::primitives::{B256, U256};
use anyhow::Context;
use clap::Parser;

use crate::commands::ecosystem::verifier_only_check::{read_toml, uint};
use crate::common::abi::{BridgehubAbi, IChainTypeManagerAbi, ZkChainAbi};
use crate::common::calldata::protocol_version;
use crate::common::ecosystem::EcosystemArgs;
use crate::common::ethereum::get_provider;
use crate::common::logger;
use crate::common::upgrade_descriptor::upgrade_dir;

/// Print the ids of the chains a chain upgrade applies to, space-separated: every chain on the
/// upgrade's `old_protocol_version` (`upgrade-envs/<upgrade>/<env>.toml`), or, when it sets none,
/// every chain behind its CTM whose CTM holds an upgrade cut for the chain's version.
#[derive(Debug, Clone, Parser)]
pub struct ChainEligibleChainsArgs {
    #[clap(flatten)]
    pub topology: EcosystemArgs,

    /// L1 RPC URL.
    #[clap(long)]
    pub l1_rpc_url: String,

    /// Upgrade directory under `l1-contracts/upgrade-envs/`, e.g. `v0.33.2-verifier`. Needs `--env`.
    #[clap(long)]
    pub upgrade: Option<String>,
}

/// What a chain's protocol version must satisfy for the upgrade to apply.
#[derive(Debug, PartialEq, Eq)]
enum Requirement {
    /// Exactly the upgrade's `old_protocol_version`.
    Version(U256),
    /// Behind its CTM, with a cut for it.
    BehindItsCtm,
}

fn requirement(upgrade: Option<&str>, env: Option<&str>) -> anyhow::Result<Requirement> {
    let Some(upgrade) = upgrade else {
        return Ok(Requirement::BehindItsCtm);
    };
    let env = env.context("--upgrade needs --env")?;
    requirement_from(&upgrade_dir(upgrade)?.join(format!("{env}.toml")))
}

fn requirement_from(input: &Path) -> anyhow::Result<Requirement> {
    if !input.is_file() {
        return Ok(Requirement::BehindItsCtm);
    }
    let table = read_toml(input)?;
    if !table.contains_key("old_protocol_version") {
        return Ok(Requirement::BehindItsCtm);
    }
    Ok(Requirement::Version(uint(&table, "old_protocol_version")?))
}

/// Whether a chain on `version` can take its CTM's upgrade: it is behind the CTM's version and the
/// CTM holds a cut for it.
fn can_upgrade(version: U256, ctm_version: U256, cut_hash: B256) -> bool {
    version < ctm_version && cut_hash != B256::ZERO
}

pub async fn run(args: ChainEligibleChainsArgs) -> anyhow::Result<()> {
    let requirement = requirement(args.upgrade.as_deref(), args.topology.env.as_deref())?;
    let provider = get_provider(&args.l1_rpc_url)?;
    let bridgehub = BridgehubAbi::new(args.topology.resolve()?, provider.clone());
    let chain_ids = bridgehub
        .getAllZKChainChainIDs()
        .call()
        .await
        .context("bridgehub.getAllZKChainChainIDs()")?;

    let mut eligible = Vec::new();
    for chain_id in chain_ids {
        let diamond = bridgehub
            .getZKChain(chain_id)
            .call()
            .await
            .with_context(|| format!("bridgehub.getZKChain({chain_id})"))?;
        let version = ZkChainAbi::new(diamond, provider.clone())
            .getProtocolVersion()
            .call()
            .await
            .with_context(|| format!("chain {chain_id} ({diamond:#x}) getProtocolVersion()"))?;
        let applies = match requirement {
            Requirement::Version(old) => version == old,
            Requirement::BehindItsCtm => {
                let ctm_address = bridgehub
                    .chainTypeManager(chain_id)
                    .call()
                    .await
                    .with_context(|| format!("bridgehub.chainTypeManager({chain_id})"))?;
                let ctm = IChainTypeManagerAbi::new(ctm_address, provider.clone());
                let ctm_version = ctm
                    .protocolVersion()
                    .call()
                    .await
                    .with_context(|| format!("CTM {ctm_address:#x} protocolVersion()"))?;
                let cut_hash =
                    ctm.upgradeCutHash(version).call().await.with_context(|| {
                        format!("CTM {ctm_address:#x} upgradeCutHash({version})")
                    })?;
                can_upgrade(version, ctm_version, cut_hash)
            }
        };
        logger::info(format!(
            "chain {chain_id}: {}{}",
            protocol_version(version),
            if applies { ", eligible" } else { "" }
        ));
        if applies {
            eligible.push(chain_id.to_string());
        }
    }
    println!("{}", eligible.join(" "));
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    const V33_0: u64 = 33 << 32;
    const V33_2: u64 = (33 << 32) | 2;

    #[test]
    fn a_chain_needs_to_be_behind_its_ctm_with_a_cut() {
        let cut = B256::repeat_byte(1);
        let (v33_0, v33_2) = (U256::from(V33_0), U256::from(V33_2));
        assert!(can_upgrade(v33_0, v33_2, cut));
        assert!(!can_upgrade(v33_0, v33_2, B256::ZERO));
        assert!(!can_upgrade(v33_2, v33_2, cut));
        assert!(!can_upgrade(v33_2, v33_0, cut));
    }

    #[test]
    fn the_upgrade_input_names_the_version_to_upgrade_from() {
        let dir = tempfile::tempdir().unwrap();
        let input = dir.path().join("testnet.toml");

        assert_eq!(requirement_from(&input).unwrap(), Requirement::BehindItsCtm);
        std::fs::write(&input, "era_chain_id = 270\n").unwrap();
        assert_eq!(requirement_from(&input).unwrap(), Requirement::BehindItsCtm);
        std::fs::write(&input, "old_protocol_version = 0x2100000000\n").unwrap();
        assert_eq!(
            requirement_from(&input).unwrap(),
            Requirement::Version(U256::from(V33_0))
        );
        std::fs::write(&input, "old_protocol_version = \"0x2100000002\"\n").unwrap();
        assert_eq!(
            requirement_from(&input).unwrap(),
            Requirement::Version(U256::from(V33_2))
        );
    }

    #[test]
    fn without_an_upgrade_every_chain_behind_its_ctm_applies() {
        assert_eq!(
            requirement(None, Some("testnet")).unwrap(),
            Requirement::BehindItsCtm
        );
        assert!(requirement(Some("v0.33.2-verifier"), None).is_err());
    }

    #[test]
    fn v0_33_2_upgrades_chains_on_v0_33_0() {
        if crate::common::paths::resolve_l1_contracts_path().is_err() {
            return; // no checkout around the test binary
        }
        for env in ["stage3", "testnet", "zksync-os-mainnet"] {
            assert_eq!(
                requirement(Some("v0.33.2-verifier"), Some(env)).unwrap(),
                Requirement::Version(U256::from(V33_0)),
                "{env}"
            );
        }
    }
}

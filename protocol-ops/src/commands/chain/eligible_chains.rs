use std::path::Path;

use alloy::primitives::{Address, B256, U256};
use anyhow::Context;
use clap::Parser;

use crate::commands::ecosystem::verifier_only_check::{address, read_toml, uint};
use crate::common::abi::{BridgehubAbi, IChainTypeManagerAbi, ZkChainAbi};
use crate::common::calldata::protocol_version;
use crate::common::ecosystem::EcosystemArgs;
use crate::common::env_config::EnvConfig;
use crate::common::ethereum::get_provider;
use crate::common::logger;
use crate::common::upgrade_descriptor::upgrade_dir;

/// Print the ids of the chains a chain upgrade applies to, space-separated: every chain on the
/// upgrade's `old_protocol_version` (`upgrade-envs/<upgrade>/<env>.toml`) whose CTM is the
/// upgrade's `ctm`, or one of the env's `[[ctm_contracts.ctms]]` without it, or, when it sets no
/// version, every chain behind its CTM whose CTM holds an upgrade cut for the chain's version.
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
    /// Exactly the upgrade's `old_protocol_version`, on one of `ctms`.
    Version { old: U256, ctms: Vec<Address> },
    /// Behind its CTM, with a cut for it.
    BehindItsCtm,
}

fn requirement(upgrade: Option<&str>, env: Option<&str>) -> anyhow::Result<Requirement> {
    let Some(upgrade) = upgrade else {
        return Ok(Requirement::BehindItsCtm);
    };
    let env = env.context("--upgrade needs --env")?;
    let env_ctms = EnvConfig::load(env)?
        .ctms()
        .iter()
        .map(|c| c.proxy)
        .collect();
    requirement_from(&upgrade_dir(upgrade)?.join(format!("{env}.toml")), env_ctms)
}

/// `env_ctms` stand in for an input without a `ctm`: an ecosystem upgrade covers every CTM of the
/// env.
fn requirement_from(input: &Path, env_ctms: Vec<Address>) -> anyhow::Result<Requirement> {
    if !input.is_file() {
        return Ok(Requirement::BehindItsCtm);
    }
    let table = read_toml(input)?;
    if !table.contains_key("old_protocol_version") {
        return Ok(Requirement::BehindItsCtm);
    }
    let ctms = if table.contains_key("ctm") {
        vec![address(&table, "ctm")?]
    } else {
        env_ctms
    };
    anyhow::ensure!(
        !ctms.is_empty(),
        "{}: old_protocol_version needs a ctm, or the env's [[ctm_contracts.ctms]]",
        input.display()
    );
    Ok(Requirement::Version {
        old: uint(&table, "old_protocol_version")?,
        ctms,
    })
}

/// Whether a chain of `chain_ctm` on `version` is one an upgrade from `old` on `ctms` applies to.
/// A shared bridgehub can hold another CTM's chains on the same version.
fn is_on(version: U256, chain_ctm: Address, old: U256, ctms: &[Address]) -> bool {
    version == old && ctms.contains(&chain_ctm)
}

/// Whether a chain on `version` can take its CTM's upgrade: it is behind the CTM's version and the
/// CTM holds a cut for it.
fn can_upgrade(version: U256, ctm_version: U256, cut_hash: B256) -> bool {
    version < ctm_version && cut_hash != B256::ZERO
}

pub async fn run(args: ChainEligibleChainsArgs) -> anyhow::Result<()> {
    let eligible =
        eligible_chain_ids(&args.topology, &args.l1_rpc_url, args.upgrade.as_deref()).await?;
    let eligible: Vec<String> = eligible.iter().map(u64::to_string).collect();
    println!("{}", eligible.join(" "));
    Ok(())
}

/// The ids of the chains a chain upgrade applies to, in the bridgehub's order (see
/// [`ChainEligibleChainsArgs`]).
pub async fn eligible_chain_ids(
    topology: &EcosystemArgs,
    l1_rpc_url: &str,
    upgrade: Option<&str>,
) -> anyhow::Result<Vec<u64>> {
    let requirement = requirement(upgrade, topology.env.as_deref())?;
    let provider = get_provider(l1_rpc_url)?;
    let bridgehub = BridgehubAbi::new(topology.resolve()?, provider.clone());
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
        let ctm_address = bridgehub
            .chainTypeManager(chain_id)
            .call()
            .await
            .with_context(|| format!("bridgehub.chainTypeManager({chain_id})"))?;
        let applies = match requirement {
            Requirement::Version { old, ref ctms } => is_on(version, ctm_address, old, ctms),
            Requirement::BehindItsCtm => {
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
            eligible.push(u64::try_from(chain_id).context("chain ID overflow")?);
        }
    }
    Ok(eligible)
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
    fn a_chain_needs_the_upgrades_ctm_and_version() {
        let (ctm, other_ctm) = (Address::repeat_byte(1), Address::repeat_byte(2));
        let (v33_0, v33_2) = (U256::from(V33_0), U256::from(V33_2));
        assert!(is_on(v33_0, ctm, v33_0, &[ctm]));
        assert!(!is_on(v33_0, other_ctm, v33_0, &[ctm]));
        assert!(!is_on(v33_2, ctm, v33_0, &[ctm]));
        assert!(is_on(v33_0, other_ctm, v33_0, &[ctm, other_ctm]));
    }

    #[test]
    fn the_upgrade_input_names_the_version_to_upgrade_from() {
        let dir = tempfile::tempdir().unwrap();
        let input = dir.path().join("testnet.toml");
        let ctm = Address::repeat_byte(1);
        let env_ctms = vec![Address::repeat_byte(2), Address::repeat_byte(3)];
        let requirement_from = |input: &Path| requirement_from(input, env_ctms.clone());

        assert_eq!(requirement_from(&input).unwrap(), Requirement::BehindItsCtm);
        std::fs::write(&input, "era_chain_id = 270\n").unwrap();
        assert_eq!(requirement_from(&input).unwrap(), Requirement::BehindItsCtm);
        // Without a `ctm`, the env's CTMs; an env without any refuses.
        std::fs::write(&input, "old_protocol_version = 0x2100000000\n").unwrap();
        assert_eq!(
            requirement_from(&input).unwrap(),
            Requirement::Version {
                old: U256::from(V33_0),
                ctms: env_ctms.clone()
            }
        );
        let error = super::requirement_from(&input, Vec::new()).unwrap_err();
        assert!(
            format!("{error:#}").contains("old_protocol_version needs a ctm"),
            "{error:#}"
        );
        std::fs::write(
            &input,
            format!("old_protocol_version = 0x2100000000\nctm = \"{ctm}\"\n"),
        )
        .unwrap();
        assert_eq!(
            requirement_from(&input).unwrap(),
            Requirement::Version {
                old: U256::from(V33_0),
                ctms: vec![ctm]
            }
        );
        std::fs::write(
            &input,
            format!("old_protocol_version = \"0x2100000002\"\nctm = \"{ctm}\"\n"),
        )
        .unwrap();
        assert_eq!(
            requirement_from(&input).unwrap(),
            Requirement::Version {
                old: U256::from(V33_2),
                ctms: vec![ctm]
            }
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
        for (env, ctm) in [
            ("stage3", "0x94d8784d719181EA00f58ab4a85333959FFA5a79"),
            ("testnet", "0x54D55e74De9c6003E7a68a1fE70E633f05761eb5"),
            (
                "zksync-os-mainnet",
                "0xF9Fc08eaA6dAD8DDE886F3B174a019c9ac56B2Ef",
            ),
        ] {
            assert_eq!(
                requirement(Some("v0.33.2-verifier"), Some(env)).unwrap(),
                Requirement::Version {
                    old: U256::from(V33_0),
                    ctms: vec![ctm.parse().unwrap()]
                },
                "{env}"
            );
        }
        // v0.33.0-atomic-interop names no `ctm`: stage's Era CTM is among the env's.
        let Requirement::Version { ctms, .. } =
            requirement(Some("v0.33.0-atomic-interop"), Some("stage")).unwrap()
        else {
            panic!("v0.33.0-atomic-interop/stage.toml sets old_protocol_version");
        };
        assert!(ctms.contains(
            &"0x8b448ac7cd0f18F3d8464E2645575772a26A3b6b"
                .parse()
                .unwrap()
        ));
    }
}

use std::path::Path;

use alloy::primitives::{Address, B256, U256};
use alloy::providers::Provider;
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

/// From this version on a chain reads its upgrade cut from the transition its CTM committed
/// (`upgradeTransition`); a chain before it is handed a cut checked against `upgradeCutHash`.
/// `UpgradeChainCall.V35_THRESHOLD` in the deploy scripts.
const V35: u64 = 35 << 32;

/// Print the ids of the chains a chain upgrade applies to, space-separated. With `--upgrade`, only
/// chains whose CTM is the upgrade's `ctm` (`upgrade-envs/<upgrade>/<env>.toml`), or one of the
/// env's `[[ctm_contracts.ctms]]` without it: those on the upgrade's `old_protocol_version`, or,
/// when it sets no version, those behind their CTM whose CTM committed an upgrade from the chain's
/// version. Without `--upgrade`, every chain behind its CTM with such a commitment.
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
    /// Behind its CTM, with an upgrade committed for it. With `ctms`, on one of them only: a named
    /// upgrade stays within its CTMs on a bridgehub that has others.
    BehindItsCtm { ctms: Option<Vec<Address>> },
}

fn requirement(upgrade: Option<&str>, env: Option<&str>) -> anyhow::Result<Requirement> {
    let Some(upgrade) = upgrade else {
        return Ok(Requirement::BehindItsCtm { ctms: None });
    };
    let env = env.context("--upgrade needs --env")?;
    let env_ctms = EnvConfig::load(env)?
        .ctms()
        .iter()
        .map(|c| c.proxy)
        .collect();
    requirement_from(&upgrade_dir(upgrade)?.join(format!("{env}.toml")), env_ctms)
}

/// The requirement of a named upgrade. It always carries the upgrade's CTMs, with or without an
/// `old_protocol_version`. `env_ctms` stand in for an input without a `ctm` (or no input at all):
/// an ecosystem upgrade covers every CTM of the env.
fn requirement_from(input: &Path, env_ctms: Vec<Address>) -> anyhow::Result<Requirement> {
    let table = if input.is_file() {
        read_toml(input)?
    } else {
        Default::default()
    };
    let ctms = if table.contains_key("ctm") {
        vec![address(&table, "ctm")?]
    } else {
        env_ctms
    };
    anyhow::ensure!(
        !ctms.is_empty(),
        "{}: a named upgrade needs a ctm, or the env's [[ctm_contracts.ctms]]",
        input.display()
    );
    if !table.contains_key("old_protocol_version") {
        return Ok(Requirement::BehindItsCtm { ctms: Some(ctms) });
    }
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

/// Whether an upgrade limited to `ctms` covers a chain of `chain_ctm`. Without a limit, any chain.
fn covers(ctms: Option<&[Address]>, chain_ctm: Address) -> bool {
    ctms.is_none_or(|ctms| ctms.contains(&chain_ctm))
}

/// What a CTM commits for chains departing a version.
#[derive(Debug, PartialEq, Eq)]
enum Commitment {
    /// `upgradeCutHash(version)`, nonzero.
    CutHash,
    /// `upgradeTransition(version)`, nonzero. A registry-driven edge leaves the cut hash zero.
    Transition,
}

fn commitment(version: U256) -> Commitment {
    if version < U256::from(V35) {
        Commitment::CutHash
    } else {
        Commitment::Transition
    }
}

/// Whether a chain on `version` can take its CTM's upgrade: it is behind the CTM's version and the
/// CTM committed an upgrade from it.
fn can_upgrade(version: U256, ctm_version: U256, committed: bool) -> bool {
    version < ctm_version && committed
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
    chains_meeting(&provider, topology.resolve()?, &requirement).await
}

/// The ids of the chains on `bridgehub` that meet `requirement`, in the bridgehub's order.
async fn chains_meeting<P: Provider>(
    provider: &P,
    bridgehub: Address,
    requirement: &Requirement,
) -> anyhow::Result<Vec<u64>> {
    let bridgehub = BridgehubAbi::new(bridgehub, provider);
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
        let version = ZkChainAbi::new(diamond, provider)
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
            Requirement::Version { old, ctms } => is_on(version, ctm_address, *old, ctms),
            // Another CTM's chain is out, whatever upgrade that CTM committed.
            Requirement::BehindItsCtm { ctms } if !covers(ctms.as_deref(), ctm_address) => false,
            Requirement::BehindItsCtm { .. } => {
                let ctm = IChainTypeManagerAbi::new(ctm_address, provider);
                let ctm_version = ctm
                    .protocolVersion()
                    .call()
                    .await
                    .with_context(|| format!("CTM {ctm_address:#x} protocolVersion()"))?;
                let committed = match commitment(version) {
                    Commitment::CutHash => {
                        ctm.upgradeCutHash(version).call().await.with_context(|| {
                            format!("CTM {ctm_address:#x} upgradeCutHash({version})")
                        })? != B256::ZERO
                    }
                    Commitment::Transition => {
                        ctm.upgradeTransition(version)
                            .call()
                            .await
                            .with_context(|| {
                                format!("CTM {ctm_address:#x} upgradeTransition({version})")
                            })?
                            != Address::ZERO
                    }
                };
                can_upgrade(version, ctm_version, committed)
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
    use crate::upgrade_verification::registry::keyed_l1::KeyedL1;

    const V33_0: u64 = 33 << 32;
    const V33_2: u64 = (33 << 32) | 2;
    const V34_2: u64 = (34 << 32) | 2;
    const V36: u64 = 36 << 32;

    #[test]
    fn a_chain_needs_to_be_behind_its_ctm_with_an_upgrade_committed() {
        let (v33_0, v33_2) = (U256::from(V33_0), U256::from(V33_2));
        assert!(can_upgrade(v33_0, v33_2, true));
        assert!(!can_upgrade(v33_0, v33_2, false));
        assert!(!can_upgrade(v33_2, v33_2, true));
        assert!(!can_upgrade(v33_2, v33_0, true));
    }

    /// A registry-driven edge (v35 on) commits a transition and leaves the cut hash zero.
    #[test]
    fn a_chain_from_v35_on_departs_through_a_transition() {
        for version in [V33_0, V34_2, V35 - 1] {
            assert_eq!(commitment(U256::from(version)), Commitment::CutHash);
        }
        for version in [V35, V35 | 1, V36] {
            assert_eq!(commitment(U256::from(version)), Commitment::Transition);
        }
    }

    /// Over a mocked L1, so the getter each chain's read goes to is what is checked. Both CTMs are
    /// on v36 and commit for each departure what its edge commits: a transition from v35 on, a cut
    /// hash before it; the other getter reads zero.
    #[tokio::test]
    async fn a_chains_version_picks_the_commitment_read() {
        const BRIDGEHUB: Address = Address::repeat_byte(0xB0);
        const CTM: Address = Address::repeat_byte(0xC0);
        const OTHER_CTM: Address = Address::repeat_byte(0xC1);
        let (cut_hash, transition) = (B256::repeat_byte(0xC7), Address::repeat_byte(0x7A));
        // (chain id, its CTM, version, the CTM's upgradeCutHash, upgradeTransition)
        let chains = [
            (1, CTM, V35, B256::ZERO, transition),
            (2, CTM, V35 | 1, cut_hash, Address::ZERO),
            (3, CTM, V34_2, cut_hash, Address::ZERO),
            (4, CTM, V33_2, B256::ZERO, transition),
            // On its CTM's version: not behind, whatever is committed.
            (5, CTM, V36, B256::ZERO, transition),
            (6, OTHER_CTM, V35, B256::ZERO, transition),
        ];
        let l1 = KeyedL1::default();
        l1.answer(
            BRIDGEHUB,
            BridgehubAbi::getAllZKChainChainIDsCall {},
            chains.map(|(id, ..)| U256::from(id)).to_vec(),
        );
        for ctm in [CTM, OTHER_CTM] {
            l1.answer(
                ctm,
                IChainTypeManagerAbi::protocolVersionCall {},
                U256::from(V36),
            );
        }
        for (id, ctm, version, cut_hash, transition) in chains {
            let (chain_id, version) = (U256::from(id), U256::from(version));
            let diamond = Address::with_last_byte(id);
            l1.answer(
                BRIDGEHUB,
                BridgehubAbi::getZKChainCall { _chainId: chain_id },
                diamond,
            );
            l1.answer(
                BRIDGEHUB,
                BridgehubAbi::chainTypeManagerCall { chainId: chain_id },
                ctm,
            );
            l1.answer(diamond, ZkChainAbi::getProtocolVersionCall {}, version);
            l1.answer(
                ctm,
                IChainTypeManagerAbi::upgradeCutHashCall {
                    _protocolVersion: version,
                },
                cut_hash,
            );
            l1.answer(
                ctm,
                IChainTypeManagerAbi::upgradeTransitionCall {
                    _oldProtocolVersion: version,
                },
                transition,
            );
        }
        let eligible = |requirement| {
            let provider = l1.provider();
            async move {
                chains_meeting(&provider, BRIDGEHUB, &requirement)
                    .await
                    .unwrap()
            }
        };
        assert_eq!(
            eligible(Requirement::BehindItsCtm { ctms: None }).await,
            [1, 3, 6]
        );
        assert_eq!(
            eligible(Requirement::BehindItsCtm {
                ctms: Some(vec![CTM])
            })
            .await,
            [1, 3]
        );
        assert_eq!(
            eligible(Requirement::Version {
                old: U256::from(V35),
                ctms: vec![CTM]
            })
            .await,
            [1]
        );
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
    fn a_named_upgrade_leaves_another_ctms_chain_out_even_with_an_upgrade_committed() {
        let (ctm, other_ctm) = (Address::repeat_byte(1), Address::repeat_byte(2));
        let (v33_0, v33_2) = (U256::from(V33_0), U256::from(V33_2));
        // Both chains are behind their CTM, and both CTMs committed an upgrade.
        let applies = |ctms: Option<&[Address]>, chain_ctm| {
            covers(ctms, chain_ctm) && can_upgrade(v33_0, v33_2, true)
        };
        assert!(applies(Some(&[ctm]), ctm));
        assert!(!applies(Some(&[ctm]), other_ctm));
        assert!(applies(Some(&[ctm, other_ctm]), other_ctm));
        // Only a run that names no upgrade takes every CTM's chains.
        assert!(applies(None, other_ctm));
    }

    #[test]
    fn the_upgrade_input_names_the_version_to_upgrade_from() {
        let dir = tempfile::tempdir().unwrap();
        let input = dir.path().join("testnet.toml");
        let ctm = Address::repeat_byte(1);
        let env_ctms = vec![Address::repeat_byte(2), Address::repeat_byte(3)];
        let requirement_from = |input: &Path| requirement_from(input, env_ctms.clone());

        // No version: behind its CTM, still within the upgrade's CTMs.
        let behind = |ctms: &[Address]| Requirement::BehindItsCtm {
            ctms: Some(ctms.to_vec()),
        };
        assert_eq!(requirement_from(&input).unwrap(), behind(&env_ctms));
        std::fs::write(&input, "era_chain_id = 270\n").unwrap();
        assert_eq!(requirement_from(&input).unwrap(), behind(&env_ctms));
        std::fs::write(&input, format!("ctm = \"{ctm}\"\n")).unwrap();
        assert_eq!(requirement_from(&input).unwrap(), behind(&[ctm]));
        let error = super::requirement_from(&input.with_extension("none"), Vec::new()).unwrap_err();
        assert!(
            format!("{error:#}").contains("a named upgrade needs a ctm"),
            "{error:#}"
        );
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
            format!("{error:#}").contains("a named upgrade needs a ctm"),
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
            Requirement::BehindItsCtm { ctms: None }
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
        // The release's inputs set no `old_protocol_version`: its chains are those behind the
        // env's ZKsync OS CTM, not those of the Era CTM on the same bridgehub.
        for (env, ctm, era_ctm) in [
            (
                "testnet",
                "0x54D55e74De9c6003E7a68a1fE70E633f05761eb5",
                "0x3Cc81628a14C824057a97C1B4Ab17758E5D18864",
            ),
            (
                "stage",
                "0x73bee414c6e006525f3CceeDf6D8004c0370502E",
                "0x8b448ac7cd0f18F3d8464E2645575772a26A3b6b",
            ),
        ] {
            let Requirement::BehindItsCtm { ctms: Some(ctms) } =
                requirement(Some(crate::common::env_config::DEFAULT_UPGRADE), Some(env)).unwrap()
            else {
                panic!("{env}: the release input sets no old_protocol_version");
            };
            assert_eq!(ctms, vec![ctm.parse::<Address>().unwrap()], "{env}");
            assert!(!covers(Some(&ctms), era_ctm.parse().unwrap()), "{env}");
        }
        // v0.33.0-atomic-interop names no `ctm`: the env's CTMs apply.
        let Requirement::Version { ctms, .. } =
            requirement(Some("v0.33.0-atomic-interop"), Some("stage")).unwrap()
        else {
            panic!("v0.33.0-atomic-interop/stage.toml sets old_protocol_version");
        };
        assert!(ctms.contains(
            &"0x73bee414c6e006525f3CceeDf6D8004c0370502E"
                .parse()
                .unwrap()
        ));
    }
}

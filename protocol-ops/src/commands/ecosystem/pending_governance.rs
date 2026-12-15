//! Temporary: `[pending_governance]` in `upgrade.toml`. Lets an upgrade be generated and replayed
//! before the real chain executes an earlier upgrade's governance, by sending that governance on
//! the fork first. Delete with the last table that uses it.

use std::collections::BTreeMap;
use std::fs;

use alloy::primitives::{Address, U256};
use anyhow::Context;
use serde::Deserialize;

use crate::commands::ecosystem::forge_checks::{Fork, GovernanceCalls};
use crate::common::abi::{IChainTypeManagerAbi, IGovernanceUpgradeTimer, IOwnable};
use crate::common::anvil::{evm_increase_time_and_mine, set_balance};
use crate::common::governance_calls::GovernanceCall;
use crate::common::logger;
use crate::common::upgrade_descriptor::{upgrade_dir, PendingGovernance, UpgradeDescriptor};

/// What the stand-in reads from the earlier upgrade's `ecosystem.toml`.
#[derive(Deserialize)]
struct EarlierOutput {
    contracts_config: Versions,
    state_transition: BTreeMap<String, Address>,
    deployed_addresses: BTreeMap<String, Address>,
    governance_calls: GovernanceCalls,
}

#[derive(Deserialize)]
struct Versions {
    old_protocol_version: u64,
    new_protocol_version: u64,
}

impl EarlierOutput {
    fn load(pending: &PendingGovernance, env: &str) -> anyhow::Result<Self> {
        let path = upgrade_dir(&pending.upgrade)?
            .join("output")
            .join(env)
            .join("ecosystem.toml");
        let raw = fs::read_to_string(&path).with_context(|| format!("read {}", path.display()))?;
        toml::from_str(&raw).with_context(|| format!("parse {}", path.display()))
    }

    fn ctm(&self) -> anyhow::Result<Address> {
        self.state_transition
            .get("chain_type_manager_proxy")
            .copied()
            .context("no state_transition.chain_type_manager_proxy")
    }

    fn stage(&self, stage: u8) -> anyhow::Result<&[GovernanceCall]> {
        let calls = &self.governance_calls;
        Ok(match stage {
            0 => &calls.stage0_calls,
            1 => &calls.stage1_calls,
            2 => &calls.stage2_calls,
            _ => anyhow::bail!("no governance stage {stage}"),
        })
    }
}

/// Whether a CTM on `current` still needs the earlier upgrade's stages; any version but its old
/// and new one is an error.
fn needs_stages(current: u64, versions: &Versions) -> anyhow::Result<bool> {
    if current == versions.new_protocol_version {
        return Ok(false);
    }
    anyhow::ensure!(
        current == versions.old_protocol_version,
        "the CTM is on protocol version {current}, neither the earlier upgrade's old ({}) nor \
         its new ({})",
        versions.old_protocol_version,
        versions.new_protocol_version
    );
    Ok(true)
}

/// Sends `descriptor`'s `[pending_governance]` for `env`, if any, on the Anvil fork at `rpc_url`.
pub(crate) async fn apply(
    descriptor: &UpgradeDescriptor,
    env: &str,
    rpc_url: &str,
) -> anyhow::Result<()> {
    let UpgradeDescriptor::ForgeScript(upgrade) = descriptor else {
        return Ok(());
    };
    let Some(pending) = upgrade.pending_governance_for(env) else {
        return Ok(());
    };
    let output = EarlierOutput::load(pending, env)?;
    let ctm_address = output.ctm()?;
    let fork = Fork::new(rpc_url)?;
    let ctm = IChainTypeManagerAbi::new(ctm_address, fork.provider.clone());
    let current = u64::try_from(ctm.protocolVersion().call().await?)?;
    if !needs_stages(current, &output.contracts_config)? {
        logger::warn(format!(
            "[pending_governance]: the CTM is already on {}'s new version; drop the table",
            pending.upgrade
        ));
        return Ok(());
    }
    logger::step(format!(
        "{}'s governance stages {:?}, on the fork only: {env} hasn't executed them",
        pending.upgrade, pending.stages
    ));
    let owner = IOwnable::new(ctm_address, fork.provider.clone())
        .owner()
        .call()
        .await?;
    set_balance(rpc_url, owner).await?;
    let timer = output
        .deployed_addresses
        .get("l1_governance_upgrade_timer")
        .filter(|timer| !timer.is_zero());
    for &stage in &pending.stages {
        // The timer, started by stage 0, gates the later stages.
        if let (Some(timer), true) = (timer, stage > 0) {
            pass_deadline(&fork, *timer).await?;
        }
        let what = format!("{} stage {stage}", pending.upgrade);
        fork.send_calls(owner, output.stage(stage)?, &what).await?;
    }
    let after = ctm.protocolVersion().call().await?;
    anyhow::ensure!(
        after == U256::from(output.contracts_config.new_protocol_version),
        "after {}'s stages the CTM is on {after}, not its new version {}",
        pending.upgrade,
        output.contracts_config.new_protocol_version
    );
    Ok(())
}

async fn pass_deadline(fork: &Fork, timer: Address) -> anyhow::Result<()> {
    let deadline = IGovernanceUpgradeTimer::new(timer, fork.provider.clone())
        .deadline()
        .call()
        .await?;
    let deadline = u64::try_from(deadline)?;
    let now = fork.latest_timestamp().await?;
    if deadline > now {
        evm_increase_time_and_mine(&fork.rpc_url, deadline - now).await?;
        logger::info(format!(
            "advanced the fork's time by {} s to the timer's deadline",
            deadline - now
        ));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::common::paths;
    use crate::common::upgrade_descriptor::UPGRADE_DESCRIPTOR_FILE;

    #[test]
    fn needs_the_stages_only_on_the_old_version() {
        let versions = Versions {
            old_protocol_version: 10,
            new_protocol_version: 11,
        };
        assert!(needs_stages(10, &versions).unwrap());
        assert!(!needs_stages(11, &versions).unwrap());
        assert!(needs_stages(9, &versions).is_err());
        assert!(needs_stages(12, &versions).is_err());
    }

    /// Each committed `[pending_governance]` names stages its earlier output has, per env.
    #[test]
    fn every_committed_pending_governance_loads() {
        let Ok(root) = paths::resolve_l1_contracts_path() else {
            return; // no checkout around the test binary
        };
        for entry in fs::read_dir(root.join("upgrade-envs")).unwrap() {
            let dir = entry.unwrap().path();
            if !dir.join(UPGRADE_DESCRIPTOR_FILE).is_file() {
                continue;
            }
            let name = dir.file_name().unwrap().to_str().unwrap();
            let UpgradeDescriptor::ForgeScript(upgrade) = UpgradeDescriptor::load(name).unwrap()
            else {
                continue;
            };
            let Some(pending) = &upgrade.pending_governance else {
                continue;
            };
            for env in &pending.envs {
                let output = EarlierOutput::load(pending, env)
                    .unwrap_or_else(|error| panic!("{name} ({env}): {error:#}"));
                output.ctm().unwrap();
                for &stage in &pending.stages {
                    assert!(
                        !output.stage(stage).unwrap().is_empty(),
                        "{name} ({env}): stage {stage} has no calls"
                    );
                }
            }
        }
    }
}

//! `ecosystem sync-already-executed`: mark the transactions of a transaction-simulator scenario
//! that already ran on L1, so the simulator records them instead of replaying them.
//!
//! - A governance stage (`stage0`/`stage1`/`stage2`) is executed when the governance record of the
//!   proposal or operation that carries exactly its calls says so: `ProtocolUpgradeHandler.upgradeStatus`
//!   for an emergency proposal or a handler proposal, `Governance.isOperationDone` for a legacy
//!   Governance operation. The proposals and operations are read from the env's `execution.json`.
//!   When that record is not done, the stages count as executed if the CTM is on the version they
//!   register and chain migrations are unpaused again: a regenerated artifact can carry the
//!   executed calls under another salt.
//! - A per-chain upgrade (`chain_upgrade_<id>_execute`) is executed when the chain's protocol
//!   version is past the version the cut upgrades from; its schedule (`chain_upgrade_<id>_schedule`)
//!   when the ServerNotifier holds an upgrade timestamp for that version.
//!
//! Every other transaction keeps its flag. The simulator skips a marked transaction before
//! minting its `valueToMint`, so its sender's next transaction left to send mints it on top of its
//! own amount. The top-ups a scenario carries are worked out from its flags alone, so it is expected
//! as generated or as this command left it: in one flagged otherwise, a transaction that mints its
//! own amount after a flagged one of the same sender is taken to carry that one's top-up already,
//! as far as its amount covers it.

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use alloy::primitives::utils::parse_ether;
use alloy::primitives::{keccak256, Address, Bytes, B256, U256};
use alloy::sol_types::{SolCall, SolValue};
use anyhow::Context;
use clap::Parser;
use serde::{Deserialize, Serialize};

use crate::common::calldata::{self, InnerCall};
use crate::common::ethereum::{get_provider, AlloyProvider};
use crate::common::logger;

use super::simulator::{wei_to_eth_decimal, SimulatorTransaction};

alloy::sol! {
    struct Call {
        address target;
        uint256 value;
        bytes data;
    }

    /// zk-governance `IProtocolUpgradeHandler.UpgradeProposal`.
    struct UpgradeProposal {
        Call[] calls;
        address executor;
        bytes32 salt;
    }

    /// Legacy `IGovernance.Operation`.
    struct Operation {
        Call[] calls;
        bytes32 predecessor;
        bytes32 salt;
    }

    #[sol(rpc)]
    interface IEmergencyUpgradeBoard {
        function executeEmergencyUpgrade(
            Call[] _calls,
            bytes32 _salt,
            bytes _guardiansSignatures,
            bytes _securityCouncilSignatures,
            bytes _zkFoundationSignatures
        );
    }

    #[sol(rpc)]
    interface IProtocolUpgradeHandler {
        function execute(UpgradeProposal _proposal);
        function upgradeStatus(bytes32 _id) external view returns (
            uint48 creationTimestamp,
            uint48 securityCouncilApprovalTimestamp,
            bool guardiansApproval,
            bool guardiansExtendedLegalVeto,
            bool executed
        );
    }

    #[sol(rpc)]
    interface ILegacyGovernance {
        function execute(Operation _operation);
        function executeInstant(Operation _operation);
        function isOperationDone(bytes32 _id) external view returns (bool);
    }

    #[sol(rpc)]
    interface ISyncCtm {
        function protocolVersion() external view returns (uint256);
    }

    #[sol(rpc)]
    interface ISyncChainAssetHandler {
        function migrationPaused() external view returns (bool);
    }

    #[sol(rpc)]
    interface ISyncZkChain {
        function getProtocolVersion() external view returns (uint256);
    }

    #[sol(rpc)]
    interface ISyncServerNotifier {
        function protocolVersionToUpgradeTimestamp(uint256 _chainId, uint256 _protocolVersion)
            external view returns (uint256);
    }
}

/// Tag prefix of a governance stage's transactions, followed by the stage number.
const STAGE_TAG_PREFIX: &str = "stage";
/// Tag prefix of a per-chain upgrade's transactions, followed by `<chain id>_<phase>`.
const CHAIN_TAG_PREFIX: &str = "chain_upgrade_";
const SCHEDULE_PHASE: &str = "schedule";
const EXECUTE_PHASE: &str = "execute";
/// `execution.json` next to the scenario's `simulator/` directory.
const EXECUTION_FILE: &str = "execution.json";

#[derive(Debug, Clone, Serialize, Deserialize, Parser)]
pub struct SyncAlreadyExecutedArgs {
    /// Transaction-simulator scenario to update in place.
    #[clap(long)]
    pub scenario: PathBuf,

    /// The env's `execution.json`, which holds the governance proposals or operations of the
    /// stages. Defaults to the one next to the scenario's `simulator/` directory.
    #[clap(long)]
    pub execution: Option<PathBuf>,

    /// L1 RPC URL of the scenario's network.
    #[clap(long)]
    pub l1_rpc_url: String,
}

/// The parts of `execution.json` this command reads.
#[derive(Debug, Deserialize)]
struct Execution {
    #[serde(default)]
    protocol_upgrade_handler: Option<Address>,
    transactions: Vec<ExecutionTx>,
}

/// `execution.json` as either kind of upgrade writes it: an object with the handler and the
/// transactions under a ProtocolUpgradeHandler, the bare transaction list under a legacy Governance.
#[derive(Debug, Deserialize)]
#[serde(untagged)]
enum ExecutionFile {
    Runbook(Execution),
    Transactions(Vec<ExecutionTx>),
}

impl From<ExecutionFile> for Execution {
    fn from(file: ExecutionFile) -> Self {
        match file {
            ExecutionFile::Runbook(execution) => execution,
            ExecutionFile::Transactions(transactions) => Execution {
                protocol_upgrade_handler: None,
                transactions,
            },
        }
    }
}

#[derive(Debug, Deserialize)]
struct ExecutionTx {
    to: Address,
    data: Bytes,
}

/// A governance proposal or operation of `execution.json` and where its record lives.
enum GovernanceRecord {
    /// `ProtocolUpgradeHandler.upgradeStatus(id).executed`.
    Handler { handler: Address, id: B256 },
    /// `Governance.isOperationDone(id)`.
    Governance { governance: Address, id: B256 },
}

pub async fn run(args: SyncAlreadyExecutedArgs) -> anyhow::Result<()> {
    let mut transactions: Vec<SimulatorTransaction> = serde_json::from_str(
        &fs::read_to_string(&args.scenario)
            .with_context(|| format!("failed to read {}", args.scenario.display()))?,
    )
    .with_context(|| format!("failed to parse {}", args.scenario.display()))?;

    let mut executed: BTreeMap<String, bool> = BTreeMap::new();
    for (stage, done) in stage_status(&args, &transactions).await? {
        executed.insert(format!("{STAGE_TAG_PREFIX}{stage}"), done);
    }
    executed.extend(chain_status(&args.l1_rpc_url, &transactions).await?);

    mark_executed(&mut transactions, &executed)?;
    for (tag, done) in &executed {
        logger::info(format!(
            "{tag}: {}",
            if *done {
                "already executed"
            } else {
                "not executed"
            }
        ));
    }

    let body = serde_json::to_string_pretty(&transactions)?;
    fs::write(&args.scenario, format!("{body}\n"))
        .with_context(|| format!("failed to write {}", args.scenario.display()))?;
    Ok(())
}

/// Flag each transaction whose tag `executed` marks done, carrying the top-ups of the flagged ones
/// (see [`carry_top_ups`]). The top-ups the flags already in the file carried are taken back first,
/// so a flag that clears gives them back as well.
fn mark_executed(
    transactions: &mut [SimulatorTransaction],
    executed: &BTreeMap<String, bool>,
) -> anyhow::Result<()> {
    carry_top_ups(transactions, false)?;
    for tx in transactions.iter_mut() {
        if let Some(done) = executed.get(&tx.tag) {
            tx.already_executed = done.then_some(true);
        }
    }
    carry_top_ups(transactions, true)
}

/// Add to each sender's next unflagged transaction what its flagged ones before it mint, or, unless
/// `add`, take it back.
fn carry_top_ups(transactions: &mut [SimulatorTransaction], add: bool) -> anyhow::Result<()> {
    let mut owed: BTreeMap<String, U256> = BTreeMap::new();
    for tx in transactions.iter_mut() {
        let sender = tx.from.to_lowercase();
        let mint = match &tx.value_to_mint {
            Some(eth) => parse_ether(eth)
                .with_context(|| format!("{}: valueToMint {eth:?} is not an ETH amount", tx.tag))?,
            None => U256::ZERO,
        };
        if tx.already_executed == Some(true) {
            *owed.entry(sender).or_default() += mint;
        } else if let Some(top_up) = owed.remove(&sender) {
            // Saturating: in a scenario flagged before top-ups were carried, a transaction that
            // mints nothing of its own has none to take back.
            let total = if add {
                mint + top_up
            } else {
                mint.saturating_sub(top_up)
            };
            tx.value_to_mint = (!total.is_zero()).then(|| wei_to_eth_decimal(total));
        }
    }
    Ok(())
}

/// Whether each governance stage of the scenario has executed: by the governance record of the
/// proposal or operation in `execution.json` that carries exactly its calls, or, when that record
/// is not done, by the state the ceremony leaves (see [`ceremony_completed`]). An artifact
/// regenerated after execution can carry the same calls under another salt, so another id.
async fn stage_status(
    args: &SyncAlreadyExecutedArgs,
    transactions: &[SimulatorTransaction],
) -> anyhow::Result<Vec<(u32, bool)>> {
    let stages = stage_calls(transactions)?;
    if stages.is_empty() {
        return Ok(Vec::new());
    }
    let provider = get_provider(&args.l1_rpc_url)?;
    let records = match &args.execution {
        Some(path) => Some(path.clone()),
        None => default_execution_path(&args.scenario).ok(),
    }
    .filter(|path| path.is_file())
    .map(|path| -> anyhow::Result<_> {
        let execution: Execution = serde_json::from_str::<ExecutionFile>(
            &fs::read_to_string(&path)
                .with_context(|| format!("failed to read {}", path.display()))?,
        )
        .with_context(|| format!("failed to parse {}", path.display()))?
        .into();
        governance_records(&execution)
    })
    .transpose()?
    .unwrap_or_default();
    let completed = ceremony_completed(&provider, &stages).await?;

    let mut out = Vec::new();
    for (stage, calls) in &stages {
        let recorded = match records
            .iter()
            .find(|(record_calls, _)| record_calls == calls)
        {
            Some((_, record)) => Some(record_done(&provider, record).await?),
            None => None,
        };
        if let Some(done) = stage_done(*stage, recorded, completed) {
            out.push((*stage, done));
        }
    }
    Ok(out)
}

/// Whether a stage has executed, from whether its governance record is done and whether the whole
/// ceremony has completed, either of them `None` when unknown. `None` when neither is known.
fn stage_done(stage: u32, recorded: Option<bool>, completed: Option<bool>) -> Option<bool> {
    match (recorded, completed) {
        (Some(true), _) => Some(true),
        (_, Some(true)) => {
            if recorded == Some(false) {
                logger::warn(format!(
                    "stage {stage}: its governance record is not done, but the L1 state shows \
                     the ceremony completed: the calls ran under another proposal or operation id"
                ));
            }
            Some(true)
        }
        (Some(false), _) | (None, Some(false)) => Some(false),
        (None, None) => {
            logger::warn(format!(
                "stage {stage}: no governance record carries exactly its calls and the ceremony \
                 state cannot be read from them; its flags are left as they are"
            ));
            None
        }
    }
}

async fn record_done(provider: &AlloyProvider, record: &GovernanceRecord) -> anyhow::Result<bool> {
    Ok(match record {
        GovernanceRecord::Handler { handler, id } => {
            IProtocolUpgradeHandler::new(*handler, provider.clone())
                .upgradeStatus(*id)
                .call()
                .await
                .with_context(|| format!("upgradeStatus({id}) on {handler}"))?
                .executed
        }
        GovernanceRecord::Governance { governance, id } => {
            ILegacyGovernance::new(*governance, provider.clone())
                .isOperationDone(*id)
                .call()
                .await
                .with_context(|| format!("isOperationDone({id}) on {governance}"))?
        }
    })
}

/// Whether the whole ceremony has run on L1 (see [`ceremony_done`]). `None` when the stages carry no
/// version registration or no `unpauseMigration` to read that from.
async fn ceremony_completed(
    provider: &AlloyProvider,
    stages: &BTreeMap<u32, Vec<InnerCall>>,
) -> anyhow::Result<Option<bool>> {
    let Some((ctm, new_version, chain_asset_handler)) = ceremony_targets(stages) else {
        return Ok(None);
    };
    let version = ISyncCtm::new(ctm, provider.clone())
        .protocolVersion()
        .call()
        .await
        .with_context(|| format!("protocolVersion on {ctm}"))?;
    let paused = ISyncChainAssetHandler::new(chain_asset_handler, provider.clone())
        .migrationPaused()
        .call()
        .await
        .with_context(|| format!("migrationPaused on {chain_asset_handler}"))?;
    Ok(Some(ceremony_done(version, new_version, paused)))
}

/// The CTM the stages register a version on, that version, and the ChainAssetHandler they unpause
/// chain migrations on.
fn ceremony_targets(stages: &BTreeMap<u32, Vec<InnerCall>>) -> Option<(Address, U256, Address)> {
    let mut registration = None;
    let mut chain_asset_handler = None;
    for call in stages.values().flatten() {
        let Some((known, args)) = calldata::decode(&call.data) else {
            continue;
        };
        match known.function.name.as_str() {
            "createNewVerifierOnlyUpgrade" => {
                registration = args
                    .get(2)
                    .and_then(calldata::as_uint)
                    .map(|v| (call.target, v));
            }
            "setNewVersionUpgrade" => {
                registration = args
                    .get(3)
                    .and_then(calldata::as_uint)
                    .map(|v| (call.target, v));
            }
            "unpauseMigration" => chain_asset_handler = Some(call.target),
            _ => {}
        }
    }
    let (ctm, new_version) = registration?;
    Some((ctm, new_version, chain_asset_handler?))
}

/// The ceremony has completed when the CTM is on the version the stages register and chain
/// migrations are unpaused again, which the last stage does.
fn ceremony_done(version: U256, new_version: U256, paused: bool) -> bool {
    version >= new_version && !paused
}

/// `<env out>/execution.json` for a scenario at `<env out>/simulator/<file>`.
fn default_execution_path(scenario: &Path) -> anyhow::Result<PathBuf> {
    scenario
        .parent()
        .and_then(Path::parent)
        .map(|out| out.join(EXECUTION_FILE))
        .ok_or_else(|| {
            anyhow::anyhow!(
                "{} has no env output directory above it; pass --execution",
                scenario.display()
            )
        })
}

/// The calls of each `stage<N>` tag, in scenario order.
fn stage_calls(
    transactions: &[SimulatorTransaction],
) -> anyhow::Result<BTreeMap<u32, Vec<InnerCall>>> {
    let mut stages: BTreeMap<u32, Vec<InnerCall>> = BTreeMap::new();
    for tx in transactions {
        let Some(stage) = tx
            .tag
            .strip_prefix(STAGE_TAG_PREFIX)
            .and_then(|n| n.parse::<u32>().ok())
        else {
            continue;
        };
        stages.entry(stage).or_default().push(InnerCall {
            target: tx
                .to
                .parse()
                .with_context(|| format!("stage {stage} target {}", tx.to))?,
            value: U256::ZERO,
            data: alloy::hex::decode(tx.data.trim_start_matches("0x"))
                .with_context(|| format!("stage {stage} calldata"))?,
        });
    }
    Ok(stages)
}

/// Every governance proposal or operation `execution.json` executes, with its calls.
fn governance_records(
    execution: &Execution,
) -> anyhow::Result<Vec<(Vec<InnerCall>, GovernanceRecord)>> {
    let mut records = Vec::new();
    for tx in &execution.transactions {
        let data = tx.data.as_ref();
        if let Ok(call) = IEmergencyUpgradeBoard::executeEmergencyUpgradeCall::abi_decode(data) {
            let handler = execution.protocol_upgrade_handler.ok_or_else(|| {
                anyhow::anyhow!(
                    "execution.json has an emergency upgrade but no protocol_upgrade_handler"
                )
            })?;
            let proposal = UpgradeProposal {
                calls: call._calls,
                executor: tx.to,
                salt: call._salt,
            };
            let calls = inner_calls(&proposal.calls);
            records.push((
                calls,
                GovernanceRecord::Handler {
                    handler,
                    id: keccak256(proposal.abi_encode()),
                },
            ));
        } else if let Ok(call) = IProtocolUpgradeHandler::executeCall::abi_decode(data) {
            let calls = inner_calls(&call._proposal.calls);
            records.push((
                calls,
                GovernanceRecord::Handler {
                    handler: tx.to,
                    id: keccak256(call._proposal.abi_encode()),
                },
            ));
        } else if let Ok(operation) = ILegacyGovernance::executeCall::abi_decode(data)
            .map(|call| call._operation)
            .or_else(|_| {
                ILegacyGovernance::executeInstantCall::abi_decode(data).map(|call| call._operation)
            })
        {
            let calls = inner_calls(&operation.calls);
            records.push((
                calls,
                GovernanceRecord::Governance {
                    governance: tx.to,
                    id: keccak256(operation.abi_encode()),
                },
            ));
        }
    }
    Ok(records)
}

/// Calls as the scenario carries them: target and calldata (values are not compared).
fn inner_calls(calls: &[Call]) -> Vec<InnerCall> {
    calls
        .iter()
        .map(|call| InnerCall {
            target: call.target,
            value: U256::ZERO,
            data: call.data.to_vec(),
        })
        .collect()
}

/// Whether each `chain_upgrade_<id>_<phase>` tag of the scenario has executed.
async fn chain_status(
    l1_rpc_url: &str,
    transactions: &[SimulatorTransaction],
) -> anyhow::Result<BTreeMap<String, bool>> {
    // Per chain: the diamond and the version its cut upgrades from (from the `execute` tx), and
    // the ServerNotifier its schedule writes to (from the `schedule` tx).
    #[derive(Default)]
    struct ChainTxs {
        upgrade: Option<(Address, U256)>,
        server_notifier: Option<Address>,
    }
    let mut chains: BTreeMap<u64, ChainTxs> = BTreeMap::new();
    for tx in transactions {
        let Some((chain_id, phase)) = chain_tag(&tx.tag) else {
            continue;
        };
        let data = alloy::hex::decode(tx.data.trim_start_matches("0x"))
            .with_context(|| format!("{} calldata", tx.tag))?;
        let inner = calldata::wrapped(&data)
            .map(|wrapped| wrapped.calls)
            .unwrap_or_default();
        let entry = chains.entry(chain_id).or_default();
        for call in inner {
            let Some((known, args)) = calldata::decode(&call.data) else {
                continue;
            };
            match (phase, known.function.name.as_str()) {
                (EXECUTE_PHASE, "upgradeChainFromVersion") => {
                    let (chain, old) = if args.len() == 3 {
                        (calldata::as_address(&args[0]), calldata::as_uint(&args[1]))
                    } else {
                        (Some(call.target), calldata::as_uint(&args[0]))
                    };
                    if let (Some(chain), Some(old)) = (chain, old) {
                        entry.upgrade = Some((chain, old));
                    }
                }
                (SCHEDULE_PHASE, "setUpgradeTimestamp") => {
                    entry.server_notifier = Some(call.target)
                }
                _ => {}
            }
        }
    }

    let provider = get_provider(l1_rpc_url)?;
    let mut out = BTreeMap::new();
    for (chain_id, txs) in chains {
        let Some((chain, old)) = txs.upgrade else {
            logger::warn(format!(
                "chain {chain_id}: no upgradeChainFromVersion call to read the old version from; \
                 its flags are left as they are"
            ));
            continue;
        };
        let current = ISyncZkChain::new(chain, provider.clone())
            .getProtocolVersion()
            .call()
            .await
            .with_context(|| format!("chain {chain_id} getProtocolVersion"))?;
        let upgraded = chain_upgraded(current, old);
        out.insert(chain_phase_tag(chain_id, EXECUTE_PHASE), upgraded);
        if let Some(notifier) = txs.server_notifier {
            let scheduled = upgraded
                || ISyncServerNotifier::new(notifier, provider.clone())
                    .protocolVersionToUpgradeTimestamp(U256::from(chain_id), old)
                    .call()
                    .await
                    .with_context(|| format!("chain {chain_id} upgrade timestamp"))?
                    != U256::ZERO;
            out.insert(chain_phase_tag(chain_id, SCHEDULE_PHASE), scheduled);
        }
    }
    Ok(out)
}

/// Whether a chain has taken a cut that upgrades it from `old`: one still on `old` has not.
fn chain_upgraded(current: U256, old: U256) -> bool {
    current > old
}

/// `(chain id, phase)` of a `chain_upgrade_<id>_<phase>` tag.
fn chain_tag(tag: &str) -> Option<(u64, &str)> {
    let (chain_id, phase) = tag.strip_prefix(CHAIN_TAG_PREFIX)?.split_once('_')?;
    let phase = match phase {
        SCHEDULE_PHASE => SCHEDULE_PHASE,
        EXECUTE_PHASE => EXECUTE_PHASE,
        _ => return None,
    };
    Some((chain_id.parse().ok()?, phase))
}

fn chain_phase_tag(chain_id: u64, phase: &str) -> String {
    format!("{CHAIN_TAG_PREFIX}{chain_id}_{phase}")
}

#[cfg(test)]
mod tests {
    use super::*;

    const SAFE: &str = "0x9279A36c6c25cB64236209a1cdc018342a3Df603";
    const ORIGIN: &str = "0x75042e3e33350835cede5f35a866b1717d462b22";

    fn tx(from: &str, tag: &str, mint: Option<&str>) -> SimulatorTransaction {
        serde_json::from_value(serde_json::json!({
            "description": tag, "network": "mainnet", "from": from,
            "to": "0x00000000000000000000000000000000000000bb", "data": "0x", "value": "0",
            "valueToMint": mint, "tag": tag,
        }))
        .unwrap()
    }

    /// Marks `executed` on the scenario as saved, and saves it again.
    fn sync(scenario: &str, executed: &[(&str, bool)]) -> String {
        let mut transactions: Vec<SimulatorTransaction> = serde_json::from_str(scenario).unwrap();
        let executed = executed
            .iter()
            .map(|(tag, done)| (tag.to_string(), *done))
            .collect();
        mark_executed(&mut transactions, &executed).unwrap();
        serde_json::to_string(&transactions).unwrap()
    }

    fn mints(scenario: &str) -> Vec<Option<String>> {
        let transactions: Vec<SimulatorTransaction> = serde_json::from_str(scenario).unwrap();
        transactions
            .into_iter()
            .map(|tx| tx.value_to_mint)
            .collect()
    }

    fn eth(amounts: &[Option<&str>]) -> Vec<Option<String>> {
        amounts.iter().map(|eth| eth.map(str::to_string)).collect()
    }

    /// Chain 5790's scenario: the Safe and the asserter's origin mint their gas money on the
    /// schedule entries, which the simulator skips once the timestamp is set.
    #[test]
    fn a_skipped_top_up_moves_to_the_senders_next_pending_transaction() {
        let fresh = serde_json::to_string(&vec![
            tx(SAFE, "chain_upgrade_5790_schedule", Some("1")),
            tx(ORIGIN, "chain_upgrade_5790_schedule", Some("1")),
            tx(&SAFE.to_lowercase(), "chain_upgrade_5790_execute", None),
            tx(ORIGIN, "chain_upgrade_5790_execute", None),
            tx(SAFE, "test_upgrade_5790", None),
        ])
        .unwrap();
        let fresh_mints = eth(&[Some("1"), Some("1"), None, None, None]);
        let schedule = "chain_upgrade_5790_schedule";
        let execute = "chain_upgrade_5790_execute";

        let nothing_ran = sync(&fresh, &[(schedule, false), (execute, false)]);
        assert_eq!(mints(&nothing_ran), fresh_mints);

        // Only each sender's next pending transaction mints, whatever the address's case.
        let scheduled_mints = eth(&[Some("1"), Some("1"), Some("1"), Some("1"), None]);
        let scheduled = sync(&nothing_ran, &[(schedule, true), (execute, false)]);
        assert_eq!(mints(&scheduled), scheduled_mints);
        // A second sync finds the same state and mints nothing more.
        let resynced = sync(&scheduled, &[(schedule, true), (execute, false)]);
        assert_eq!(mints(&resynced), scheduled_mints);

        // The timestamp is cleared again: the schedule entries mint for themselves.
        let unscheduled = sync(&resynced, &[(schedule, false), (execute, false)]);
        assert_eq!(unscheduled, nothing_ran);

        // A scenario flagged before top-ups were carried gets them once.
        let flagged_without_top_ups = scheduled.replace(
            r#""valueToMint":"1","tag":"chain_upgrade_5790_execute""#,
            r#""tag":"chain_upgrade_5790_execute""#,
        );
        assert_ne!(flagged_without_top_ups, scheduled);
        let synced = sync(
            &flagged_without_top_ups,
            &[(schedule, true), (execute, false)],
        );
        assert_eq!(mints(&synced), scheduled_mints);
    }

    /// A carried top-up adds to what the pending transaction mints itself: stage 2's first call
    /// tops the handler up with more than stage 0's seed.
    #[test]
    fn a_carried_top_up_adds_to_the_pending_transactions_own() {
        let fresh = serde_json::to_string(&vec![
            tx(SAFE, "stage0", Some("1")),
            tx(SAFE, "stage1", Some("2")),
            tx(SAFE, "stage2", Some("10")),
        ])
        .unwrap();
        let stage2_pending = [("stage0", true), ("stage1", true), ("stage2", false)];

        let synced = sync(&fresh, &stage2_pending);
        assert_eq!(mints(&synced), eth(&[Some("1"), Some("2"), Some("13")]));
        assert_eq!(sync(&synced, &stage2_pending), synced);

        let stage1_pending = sync(&synced, &[("stage0", true), ("stage1", false)]);
        assert_eq!(
            mints(&stage1_pending),
            eth(&[Some("1"), Some("3"), Some("10")])
        );
        assert_eq!(sync(&stage1_pending, &[("stage0", false)]), fresh);
    }

    #[test]
    fn a_stage_is_done_on_either_sign_and_unknown_without_both() {
        let cases = [
            (Some(true), None, Some(true)),
            (Some(true), Some(false), Some(true)),
            (Some(true), Some(true), Some(true)),
            (None, Some(true), Some(true)),
            // Executed under another proposal or operation id.
            (Some(false), Some(true), Some(true)),
            (Some(false), None, Some(false)),
            (Some(false), Some(false), Some(false)),
            (None, Some(false), Some(false)),
            (None, None, None),
        ];
        for (recorded, completed, done) in cases {
            assert_eq!(
                stage_done(0, recorded, completed),
                done,
                "recorded {recorded:?}, completed {completed:?}"
            );
        }
    }

    #[test]
    fn the_ceremony_is_read_from_the_registered_version_and_the_unpause() {
        alloy::sol! {
            function createNewVerifierOnlyUpgrade(uint256, uint256, uint256, address);
            function setNewVersionUpgrade(
                ((address, uint8, bool, bytes4[])[], address, bytes),
                uint256,
                uint256,
                uint256,
                address
            );
            function unpauseMigration();
        }
        let (ctm, handler, verifier) = (
            Address::repeat_byte(1),
            Address::repeat_byte(2),
            Address::repeat_byte(3),
        );
        let call = |target, data: Vec<u8>| InnerCall {
            target,
            value: U256::ZERO,
            data,
        };
        let registration = call(
            ctm,
            createNewVerifierOnlyUpgradeCall {
                _0: U256::from(10),
                _1: U256::from(20),
                _2: U256::from(30),
                _3: verifier,
            }
            .abi_encode(),
        );
        let unpause = call(handler, unpauseMigrationCall {}.abi_encode());

        let stages = BTreeMap::from([(1, vec![registration.clone()]), (2, vec![unpause.clone()])]);
        assert_eq!(
            ceremony_targets(&stages),
            Some((ctm, U256::from(30), handler))
        );
        assert_eq!(
            ceremony_targets(&BTreeMap::from([(1, vec![registration])])),
            None
        );
        assert_eq!(
            ceremony_targets(&BTreeMap::from([(2, vec![unpause.clone()])])),
            None
        );
        let new_version_upgrade = call(
            ctm,
            setNewVersionUpgradeCall {
                _0: (vec![], Address::ZERO, Default::default()),
                _1: U256::from(10),
                _2: U256::from(20),
                _3: U256::from(40),
                _4: verifier,
            }
            .abi_encode(),
        );
        assert_eq!(
            ceremony_targets(&BTreeMap::from([(1, vec![new_version_upgrade, unpause])])),
            Some((ctm, U256::from(40), handler))
        );

        let new = U256::from(30);
        assert!(ceremony_done(new, new, false));
        assert!(ceremony_done(new + U256::from(1), new, false));
        assert!(!ceremony_done(new - U256::from(1), new, false));
        assert!(!ceremony_done(new, new, true));
    }

    #[test]
    fn a_chain_on_the_cuts_old_version_has_not_taken_it() {
        let old = U256::from(33u64 << 32);
        assert!(!chain_upgraded(old, old));
        assert!(!chain_upgraded(old - U256::from(1), old));
        assert!(chain_upgraded(old + U256::from(1), old));
    }

    #[test]
    fn chain_tags_parse_only_known_phases() {
        assert_eq!(
            chain_tag("chain_upgrade_4221_schedule"),
            Some((4221, SCHEDULE_PHASE))
        );
        assert_eq!(
            chain_tag("chain_upgrade_4221_execute"),
            Some((4221, EXECUTE_PHASE))
        );
        assert_eq!(chain_tag("chain_upgrade_4221"), None);
        assert_eq!(chain_tag("chain_upgrade_4221_cancel"), None);
        assert_eq!(chain_tag("stage1"), None);
    }

    /// A legacy Governance env's execution.json is the bare list of its scheduleTransparent /
    /// execute transactions: each execute is one operation record.
    #[test]
    fn a_legacy_governance_execution_list_yields_its_operations() {
        let governance = Address::repeat_byte(1);
        let operation = Operation {
            calls: vec![Call {
                target: Address::repeat_byte(2),
                value: U256::ZERO,
                data: Bytes::from_static(&[0xac, 0x70, 0x0e, 0x63]),
            }],
            predecessor: B256::ZERO,
            salt: B256::repeat_byte(3),
        };
        let execute = ILegacyGovernance::executeCall {
            _operation: operation.clone(),
        }
        .abi_encode();
        let file = serde_json::json!([
            { "description": "execute", "to": format!("{governance:#x}"), "data": format!("0x{}", alloy::hex::encode(&execute)) }
        ]);
        let execution: Execution = serde_json::from_value::<ExecutionFile>(file)
            .unwrap()
            .into();
        let records = governance_records(&execution).unwrap();
        assert_eq!(records.len(), 1);
        let (calls, record) = &records[0];
        assert_eq!(calls.len(), 1);
        match record {
            GovernanceRecord::Governance {
                governance: target,
                id,
            } => {
                assert_eq!(*target, governance);
                assert_eq!(*id, keccak256(operation.abi_encode()));
            }
            GovernanceRecord::Handler { .. } => {
                panic!("a Governance operation read as a handler proposal")
            }
        }
    }

    /// The testnet v0.33.2 emergency proposals executed on Sepolia at blocks 11947773, 11947835
    /// and 11947839: each stage of the committed scenario matches exactly one of them.
    #[test]
    fn every_testnet_stage_has_its_emergency_proposal() {
        let out = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../l1-contracts/upgrade-envs/v0.33.2-verifier/output/testnet");
        let execution: Execution = serde_json::from_str::<ExecutionFile>(
            &fs::read_to_string(out.join(EXECUTION_FILE)).unwrap(),
        )
        .unwrap()
        .into();
        let records = governance_records(&execution).unwrap();
        let ids: Vec<B256> = records
            .iter()
            .map(|(_, record)| match record {
                GovernanceRecord::Handler { id, .. } => *id,
                GovernanceRecord::Governance { .. } => panic!("not an emergency proposal"),
            })
            .collect();
        // The ids the handler emitted in `EmergencyUpgradeExecuted`. The board, as the executor,
        // is part of each.
        assert_eq!(
            ids,
            [
                alloy::primitives::b256!(
                    "629ce488bbbce9eff054658340712502016304e2fce1fc83bc2eae234df624a7"
                ),
                alloy::primitives::b256!(
                    "fefa8d54a84fc1ae0f290e5bdec6830ed265ab4770c4d1d0c069b283936c1189"
                ),
                alloy::primitives::b256!(
                    "71b94f072340e0310eff9be0fc507bfbd2bca42942319f37139006960259f69e"
                ),
            ]
        );

        let scenario = fs::read_dir(out.join("simulator"))
            .unwrap()
            .map(|entry| entry.unwrap().path())
            .find(|path| path.to_string_lossy().ends_with("-1-ecosystem.json"))
            .unwrap();
        let transactions: Vec<SimulatorTransaction> =
            serde_json::from_str(&fs::read_to_string(scenario).unwrap()).unwrap();
        let stages = stage_calls(&transactions).unwrap();
        assert_eq!(stages.len(), 3);
        for (stage, calls) in stages {
            assert_eq!(
                records
                    .iter()
                    .filter(|(record_calls, _)| *record_calls == calls)
                    .count(),
                1,
                "stage {stage}"
            );
        }
    }
}

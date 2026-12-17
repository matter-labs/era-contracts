//! Replaying a runbook's txs on an anvil fork, each from its sender, to record facts the page
//! can state: the fork block and its date, each sender's nonce, which senders are EOAs, and
//! that every tx succeeds in order.

use std::collections::BTreeSet;

use alloy::eips::BlockNumberOrTag;
use alloy::network::TransactionBuilder;
use alloy::primitives::Address;
use alloy::providers::Provider;
use alloy::rpc::types::TransactionRequest;
use alloy::sol_types::SolCall;
use anyhow::Context;

use super::{CheckFacts, Runbook, RunbookTx};
use crate::common::anvil::{evm_increase_time_and_mine, evm_revert, evm_snapshot, set_balance};
use crate::common::calldata::{self as decode, WrapperKind};
use crate::common::ethereum::get_provider;
use crate::common::tx_origin;

alloy::sol! {
    #[sol(rpc)]
    interface IGovernanceUpgradeTimer {
        function checkDeadline() external view;
        function INITIAL_DELAY() external view returns (uint256);
    }
}

/// Replay every tx of `runbook` on the anvil fork at `rpc_url` (with `--auto-impersonate`),
/// in order, each from its sender, and fail on the first revert. An `assertTxOrigin()` call is
/// sent from `tx_origin::authorized_origin` instead. A tx's `time_increase`
/// advances the fork's clock before it is sent, as the page says (a stage timer's
/// `checkDeadline()` reverts otherwise). The fork's state is restored afterwards.
/// `fork_block` is the L1 block the fork was taken at; `replayed_after` says what the caller
/// already replayed on it (e.g. the deploy bundle), for the page.
pub async fn check_on_fork(
    rpc_url: &str,
    runbook: &Runbook,
    fork_block: u64,
    replayed_after: Option<&str>,
) -> anyhow::Result<CheckFacts> {
    let mut facts = check_parts_on_fork(
        rpc_url,
        std::slice::from_ref(runbook),
        fork_block,
        replayed_after,
    )
    .await?;
    Ok(facts.remove(0))
}

/// [`check_on_fork`] for the parts of one page, sent one after the other: each part is replayed
/// on the state the parts before it leave, and its nonces are measured there.
pub async fn check_parts_on_fork(
    rpc_url: &str,
    parts: &[Runbook],
    fork_block: u64,
    replayed_after: Option<&str>,
) -> anyhow::Result<Vec<CheckFacts>> {
    let provider = get_provider(rpc_url)?;
    let block = provider
        .get_block_by_number(BlockNumberOrTag::Number(fork_block))
        .await
        .with_context(|| format!("eth_getBlockByNumber({fork_block})"))?
        .ok_or_else(|| anyhow::anyhow!("fork block {fork_block} not found"))?;
    let timestamp = i64::try_from(block.header.timestamp).context("block timestamp")?;
    let date = chrono::DateTime::from_timestamp(timestamp, 0)
        .ok_or_else(|| anyhow::anyhow!("block timestamp {timestamp} out of range"))?
        .format("%Y-%m-%d")
        .to_string();

    let snapshot = evm_snapshot(rpc_url).await?;
    let mut facts = Vec::new();
    let mut replayed = Ok(());
    for (i, part) in parts.iter().enumerate() {
        replayed = check_part(rpc_url, part)
            .await
            .map(|(nonces, eoa_senders)| {
                facts.push(CheckFacts {
                    fork_block,
                    date: date.clone(),
                    nonces,
                    eoa_senders,
                    replayed_after: replayed_after_part(replayed_after, i),
                });
            });
        if replayed.is_err() {
            break;
        }
    }
    evm_revert(rpc_url, &snapshot).await?;
    replayed?;
    Ok(facts)
}

/// What was replayed before part `index` (0-based): the caller's `replayed_after`, then the
/// parts before it.
pub(super) fn replayed_after_part(replayed_after: Option<&str>, index: usize) -> Option<String> {
    let parts = match index {
        0 => None,
        1 => Some("part 1".to_string()),
        n => Some(format!("parts 1 to {n}")),
    };
    match (replayed_after, parts) {
        (Some(before), Some(parts)) => Some(format!("{before} and {parts}")),
        (before, parts) => before.map(str::to_string).or(parts),
    }
}

/// Each sender's nonce before its first tx and the senders without code, then the replay.
async fn check_part(
    rpc_url: &str,
    runbook: &Runbook,
) -> anyhow::Result<(Vec<(Address, u64)>, BTreeSet<Address>)> {
    let provider = get_provider(rpc_url)?;
    let mut nonces = Vec::new();
    let mut eoa_senders = BTreeSet::new();
    for tx in &runbook.txs {
        if nonces.iter().any(|(sender, _)| *sender == tx.from) {
            continue;
        }
        let nonce = provider
            .get_transaction_count(tx.from)
            .await
            .with_context(|| format!("eth_getTransactionCount({:#x})", tx.from))?;
        let code = provider
            .get_code_at(tx.from)
            .await
            .with_context(|| format!("eth_getCode({:#x})", tx.from))?;
        if code.is_empty() {
            eoa_senders.insert(tx.from);
        }
        nonces.push((tx.from, nonce));
    }
    replay(rpc_url, runbook).await?;
    Ok((nonces, eoa_senders))
}

/// Make each tx that runs a stage timer's `checkDeadline()` wait at least that timer's
/// `INITIAL_DELAY()` at `rpc_url`: the least time between the stage that starts the timer and
/// the tx. A longer wait the tx already has (its operation's delay) stays.
pub async fn set_deadline_waits(rpc_url: &str, runbook: &mut Runbook) -> anyhow::Result<()> {
    let provider = get_provider(rpc_url)?;
    let mut waits = Vec::new();
    for (index, timer) in deadline_timers(runbook) {
        let delay = IGovernanceUpgradeTimer::new(timer, provider.clone())
            .INITIAL_DELAY()
            .call()
            .await
            .with_context(|| format!("GovernanceUpgradeTimer({timer:#x}).INITIAL_DELAY()"))?;
        let delay = u64::try_from(delay).context("INITIAL_DELAY does not fit in u64")?;
        waits.push((index, delay));
    }
    wait_at_least(&mut runbook.txs, &waits);
    Ok(())
}

/// Make tx `index` of `txs` wait at least `seconds` for each `(index, seconds)` of `waits`; a
/// longer wait it already has stays, and no wait is set when both are zero.
pub(super) fn wait_at_least(txs: &mut [RunbookTx], waits: &[(usize, u64)]) {
    for &(index, seconds) in waits {
        let tx = &mut txs[index];
        tx.time_increase = Some(tx.time_increase.unwrap_or(0).max(seconds)).filter(|&s| s > 0);
    }
}

/// The index of each tx that executes (not schedules) wrapped calls with a `checkDeadline()`, and
/// the timer that call checks.
pub(super) fn deadline_timers(runbook: &Runbook) -> Vec<(usize, Address)> {
    runbook
        .txs
        .iter()
        .enumerate()
        .filter_map(|(index, tx)| {
            let wrapped = decode::wrapped(&tx.data)?;
            if wrapped.kind == WrapperKind::Schedule {
                return None;
            }
            let call = wrapped.calls.iter().find(|call| {
                call.data
                    .starts_with(&IGovernanceUpgradeTimer::checkDeadlineCall::SELECTOR)
            })?;
            Some((index, call.target))
        })
        .collect()
}

async fn replay(rpc_url: &str, runbook: &Runbook) -> anyhow::Result<()> {
    let provider = get_provider(rpc_url)?;
    let senders: BTreeSet<_> = runbook.txs.iter().map(|tx| tx.from).collect();
    for sender in senders {
        set_balance(rpc_url, sender).await?;
    }
    for (i, tx) in runbook.txs.iter().enumerate() {
        let what = format!("runbook tx {} ({}) from {:#x}", i + 1, tx.label, tx.from);
        if let Some(seconds) = tx.time_increase {
            evm_increase_time_and_mine(rpc_url, seconds).await?;
        }
        let from = if tx_origin::is_assertion(&tx.data) {
            let origin = tx_origin::authorized_origin(rpc_url, tx.to).await?;
            set_balance(rpc_url, origin).await?;
            origin
        } else {
            tx.from
        };
        let request = TransactionRequest::default()
            .with_from(from)
            .with_to(tx.to)
            .with_value(tx.value)
            .with_input(tx.data.clone());
        let receipt = provider
            .send_transaction(request)
            .await
            .with_context(|| format!("{what} was rejected"))?
            .get_receipt()
            .await
            .with_context(|| format!("{what}: no receipt"))?;
        anyhow::ensure!(receipt.status(), "{what} reverted on the fork");
    }
    Ok(())
}

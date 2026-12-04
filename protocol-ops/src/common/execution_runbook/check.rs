//! Replaying a runbook's txs on an anvil fork, each from its sender, to record facts the page
//! can state: the fork block and its date, each sender's nonce, which senders are EOAs, the
//! delay of each upgrade timer a tx waits for, and that every tx succeeds in order.

use std::collections::{BTreeMap, BTreeSet};

use alloy::eips::BlockNumberOrTag;
use alloy::network::TransactionBuilder;
use alloy::providers::Provider;
use alloy::rpc::types::TransactionRequest;
use anyhow::Context;

use super::{timer, CheckFacts, Runbook, RunbookTx};
use crate::common::anvil::{evm_increase_time_and_mine, evm_revert, evm_snapshot, set_balance};
use crate::common::calldata::{is_governance_execute, wrapped};
use crate::common::ethereum::get_provider;
use crate::common::tx_origin;

/// Replay every tx of `runbook` on the anvil fork at `rpc_url` (with `--auto-impersonate`),
/// in order, each from its sender, and fail on the first revert. An `assertTxOrigin()` call is
/// sent from `tx_origin::authorized_origin` instead. Before a tx, the fork's clock advances by
/// its `time_increase` or, when longer, the delay of the upgrade timers whose deadline it checks
/// or of the Governance operation it runs with `execute`. The fork's state is restored afterwards.
/// `fork_block` is the L1 block the fork was taken at; `replayed_after` says what the caller
/// already replayed on it (e.g. the deploy bundle), for the page.
pub async fn check_on_fork(
    rpc_url: &str,
    runbook: &Runbook,
    fork_block: u64,
    replayed_after: Option<&str>,
) -> anyhow::Result<CheckFacts> {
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

    let snapshot = evm_snapshot(rpc_url).await?;
    let replay = replay(rpc_url, runbook).await;
    evm_revert(rpc_url, &snapshot).await?;
    let waits = replay?;

    Ok(CheckFacts {
        fork_block,
        date,
        nonces,
        eoa_senders,
        timer_delays: waits.timer_delays,
        warps: waits.warps,
        replayed_after: replayed_after.map(str::to_string),
    })
}

/// Replay `runbooks` on the anvil fork at `rpc_url` one after the other, each as
/// [`check_on_fork`] replays one, and fail on the first revert. The fork's state is restored
/// afterwards.
pub async fn check_all_on_fork(rpc_url: &str, runbooks: &[Runbook]) -> anyhow::Result<()> {
    let snapshot = evm_snapshot(rpc_url).await?;
    let replayed = replay_all(rpc_url, runbooks).await;
    evm_revert(rpc_url, &snapshot).await?;
    replayed
}

async fn replay_all(rpc_url: &str, runbooks: &[Runbook]) -> anyhow::Result<()> {
    for runbook in runbooks {
        replay(rpc_url, runbook)
            .await
            .with_context(|| format!("replay {}", runbook.source_link))?;
    }
    Ok(())
}

/// What [`replay`] waited for, by tx index.
#[derive(Default)]
struct Waits {
    /// The delay of the timers each tx checks the deadline of.
    timer_delays: BTreeMap<usize, u64>,
    /// The seconds the fork's clock advanced before each tx it advanced before.
    warps: BTreeMap<usize, u64>,
}

/// Send `runbook`'s txs, advancing the fork's clock before each as [`check_on_fork`] says, and
/// return what it waited for.
async fn replay(rpc_url: &str, runbook: &Runbook) -> anyhow::Result<Waits> {
    let provider = get_provider(rpc_url)?;
    let mut waits = Waits::default();
    let senders: BTreeSet<_> = runbook.txs.iter().map(|tx| tx.from).collect();
    for sender in senders {
        set_balance(rpc_url, sender).await?;
    }
    for (i, tx) in runbook.txs.iter().enumerate() {
        let what = format!("runbook tx {} ({}) from {:#x}", i + 1, tx.label, tx.from);
        let timers = timer::deadline_checks(tx);
        let timer_delay = if timers.is_empty() {
            None
        } else {
            let delay = timer::longest_delay(rpc_url, &timers)
                .await
                .with_context(|| what.clone())?;
            waits.timer_delays.insert(i, delay);
            Some(delay)
        };
        let seconds = wait(&runbook.txs, i, timer_delay).with_context(|| what.clone())?;
        if seconds > 0 {
            evm_increase_time_and_mine(rpc_url, seconds).await?;
            waits.warps.insert(i, seconds);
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
    Ok(waits)
}

/// How far the fork's clock advances before `txs[i]`: the longest of its `time_increase`, the
/// delay of the Governance operation it runs with `execute` and `timer_delay`, that of the timers
/// it checks.
fn wait(txs: &[RunbookTx], i: usize, timer_delay: Option<u64>) -> anyhow::Result<u64> {
    Ok(txs[i]
        .time_increase
        .unwrap_or_default()
        .max(schedule_delay(txs, i)?)
        .max(timer_delay.unwrap_or_default()))
}

/// The delay of the `scheduleTransparent` before `txs[i]` that scheduled the Governance operation
/// `txs[i]` executes with `execute`, if any: the `execute` reverts until it has passed.
fn schedule_delay(txs: &[RunbookTx], i: usize) -> anyhow::Result<u64> {
    if !is_governance_execute(&txs[i].data) {
        return Ok(0);
    }
    let Some(operation) = wrapped(&txs[i].data).and_then(|execute| execute.operation) else {
        return Ok(0);
    };
    let delay = txs[..i].iter().rev().find_map(|tx| {
        wrapped(&tx.data)
            .filter(|schedule| {
                tx.to == txs[i].to && schedule.operation.as_ref() == Some(&operation)
            })
            .and_then(|schedule| schedule.delay)
    });
    delay.map_or(Ok(0), |delay| {
        u64::try_from(delay).with_context(|| format!("schedule delay {delay}"))
    })
}

#[cfg(test)]
mod tests {
    use super::{schedule_delay, wait};
    use crate::common::execution_runbook::RunbookTx;
    use alloy::primitives::{Address, Bytes, B256, U256};
    use alloy::sol_types::SolCall;

    alloy::sol! {
        struct Call {
            address target;
            uint256 value;
            bytes data;
        }
        struct Operation {
            Call[] calls;
            bytes32 predecessor;
            bytes32 salt;
        }
        function scheduleTransparent(Operation calldata _operation, uint256 _delay) external;
        function execute(Operation calldata _operation) external payable;
        function executeInstant(Operation calldata _operation) external payable;
    }

    #[test]
    fn an_execute_waits_for_the_delay_its_operation_was_scheduled_with() {
        let governance = Address::repeat_byte(0x44);
        let operation = |salt: u8| Operation {
            calls: vec![Call {
                target: Address::repeat_byte(2),
                value: U256::ZERO,
                data: Bytes::from_static(&[0xab]),
            }],
            predecessor: B256::ZERO,
            salt: B256::repeat_byte(salt),
        };
        let tx = |to: Address, data: Vec<u8>| RunbookTx {
            label: String::new(),
            from: Address::repeat_byte(0x55),
            to,
            value: U256::ZERO,
            data: data.into(),
            safe_file: None,
            time_increase: None,
        };
        let schedule = |salt: u8, delay: u64| {
            tx(
                governance,
                scheduleTransparentCall {
                    _operation: operation(salt),
                    _delay: U256::from(delay),
                }
                .abi_encode(),
            )
        };
        let execute = |to: Address, salt: u8| {
            tx(
                to,
                executeCall {
                    _operation: operation(salt),
                }
                .abi_encode(),
            )
        };
        let txs = [
            schedule(1, 259_200),
            schedule(2, 0),
            execute(governance, 1),
            execute(governance, 2),
            // Another Governance, or an operation nothing scheduled, waits for nothing.
            execute(Address::repeat_byte(0x45), 1),
            execute(governance, 3),
            // `executeInstant` runs a scheduled operation without waiting for its delay.
            tx(
                governance,
                executeInstantCall {
                    _operation: operation(1),
                }
                .abi_encode(),
            ),
        ];
        let delays: Vec<u64> = (0..txs.len())
            .map(|i| schedule_delay(&txs, i).unwrap())
            .collect();
        assert_eq!(delays, [0, 0, 259_200, 0, 0, 0, 0]);

        // The clock advances by the longest wait: the schedule's, the timers' or the tx's own.
        assert_eq!(wait(&txs, 2, Some(1200)).unwrap(), 259_200);
        assert_eq!(wait(&txs, 3, Some(1200)).unwrap(), 1200);
        assert_eq!(wait(&txs, 4, None).unwrap(), 0);
        let mut late = txs[2].clone();
        late.time_increase = Some(300_000);
        assert_eq!(
            wait(&[txs[0].clone(), late], 1, Some(1200)).unwrap(),
            300_000
        );
    }
}

use alloy::node_bindings::AnvilInstance;
use alloy::primitives::{Address, B256, U256};
use alloy::providers::Provider;
use anyhow::Context;
use serde_json::json;

use crate::common::abi::ZkChainAbi;
use crate::common::ethereum::get_provider;
use crate::common::logger;

/// `ZKChainStorage` slots of a chain diamond's batch counters.
const TOTAL_BATCHES_EXECUTED_SLOT: u64 = 11;
const TOTAL_BATCHES_VERIFIED_SLOT: u64 = 12;
const TOTAL_BATCHES_COMMITTED_SLOT: u64 = 13;

/// Block gas limit of the anvil forks this tool starts. The forked block's own limit (60M on
/// Sepolia) is too low: scripts like bridgehub multicalls exceed it and would spuriously run out
/// of gas.
///
/// Not `--disable-block-gas-limit`, which sets the limit to `u64::MAX`. Anvil gives a call that
/// names no gas the block gas limit, and since v1.10 a fork of a chain past Glamsterdam (EIP-8037;
/// Sepolia) refuses a gas limit above `u32::MAX`, so every such `eth_call` failed there with
/// "Transaction gas limit is greater than the block gas limit".
pub const FORK_BLOCK_GAS_LIMIT: u64 = u32::MAX as u64;

/// Opts protocol-ops into Glamsterdam's EIP-7954 contract code size limit (64 KiB), which the
/// Airbender v3 `GkrWhirVerifier` needs: when set to `1`, forge scripts skip their EIP-170 check
/// and L1 forks take the 64 KiB limit. Otherwise both keep the target network's own rules, so a
/// rehearsal against a network still on EIP-170 fails the way its broadcast would. The
/// anvil-interop upgrade harness, whose L1 already runs EIP-7954, sets it.
pub const EIP7954_CODE_SIZE_LIMIT_ENV: &str = "PROTOCOL_OPS_EIP7954_CODE_SIZE_LIMIT";

/// Whether [`EIP7954_CODE_SIZE_LIMIT_ENV`] opts this run in.
pub fn eip7954_code_size_limit() -> bool {
    opts_in(std::env::var(EIP7954_CODE_SIZE_LIMIT_ENV).ok().as_deref())
}

fn opts_in(value: Option<&str>) -> bool {
    value == Some("1")
}

/// The anvil arguments that set an L1 fork's code size limit: EIP-7954's when the run opts in,
/// none — the forked network's own — otherwise.
fn code_size_args(eip7954: bool) -> Vec<&'static str> {
    if eip7954 {
        vec!["--code-size-limit", "65536"]
    } else {
        Vec::new()
    }
}

/// Start anvil forking the given RPC URL with auto-impersonation enabled.
///
/// Auto-impersonation is on because simulate-mode forge runs always use
/// `--sender X --unlocked` — the fork must sign for arbitrary addresses.
///
/// The fork intentionally inherits the parent chain ID. Several deployment
/// scripts read `block.chainid` while generating calldata, so overriding it
/// would produce bundles for the wrong source chain.
pub fn start_anvil_fork(fork_url: &str) -> anyhow::Result<AnvilInstance> {
    alloy::node_bindings::Anvil::new()
        .fork(fork_url)
        .arg("--auto-impersonate")
        .arg("--gas-limit")
        .arg(FORK_BLOCK_GAS_LIMIT.to_string())
        .args(code_size_args(eip7954_code_size_limit()))
        .try_spawn()
        .context("failed to spawn anvil — is it installed?")
}

/// Give `address` a fat ETH balance on an anvil fork via `anvil_setBalance`.
///
/// Used to unblock auto-resolved senders that are contracts (e.g. Governance,
/// the bridgehub admin Safe) or EOAs with insufficient ETH on the forked
/// chain. Only safe against anvil — real L1 rejects the call.
pub async fn set_balance(rpc_url: &str, address: Address) -> anyhow::Result<()> {
    let provider = get_provider(rpc_url)?;
    // 10 000 ETH is plenty for any deployment / multicall the Solidity
    // scripts do. Raw hex-encoded u256 to match anvil's expected format.
    const FUNDING_WEI_HEX: &str = "0x21e19e0c9bab2400000"; // 10_000 * 1e18
    provider
        .raw_request::<_, serde_json::Value>(
            "anvil_setBalance".into(),
            json!([format!("{address:#x}"), FUNDING_WEI_HEX]),
        )
        .await
        .with_context(|| format!("anvil_setBalance({address:#x}) failed against {rpc_url}"))?;
    Ok(())
}

/// Count every batch `chain` has committed as verified and executed on an anvil fork, so a
/// simulated diamond cut gets past `NotAllBatchesExecuted`. The slots are checked against the
/// diamond's getters before anything is written. Only safe against anvil — real L1 rejects the call.
pub async fn emulate_all_batches_executed(rpc_url: &str, chain: Address) -> anyhow::Result<()> {
    let provider = get_provider(rpc_url)?;
    let zk_chain = ZkChainAbi::new(chain, provider.clone());
    let executed = zk_chain.getTotalBatchesExecuted().call().await?;
    let verified = zk_chain.getTotalBatchesVerified().call().await?;
    let committed = zk_chain.getTotalBatchesCommitted().call().await?;
    for (slot, expected, name) in [
        (
            TOTAL_BATCHES_EXECUTED_SLOT,
            executed,
            "totalBatchesExecuted",
        ),
        (
            TOTAL_BATCHES_VERIFIED_SLOT,
            verified,
            "totalBatchesVerified",
        ),
        (
            TOTAL_BATCHES_COMMITTED_SLOT,
            committed,
            "totalBatchesCommitted",
        ),
    ] {
        let stored = provider
            .get_storage_at(chain, U256::from(slot))
            .await
            .with_context(|| format!("reading slot {slot} of {chain:#x}"))?;
        anyhow::ensure!(
            stored == expected,
            "slot {slot} of {chain:#x} holds {stored}, not {name} = {expected}: the diamond's storage \
             layout moved, update the batch counter slots"
        );
    }
    if executed == committed && verified == committed {
        return Ok(());
    }

    logger::warn(format!(
        "[SIMULATION] {chain:#x} has executed {executed} of {committed} committed batches: counting \
         all of them as executed on the fork. On L1 the cut still needs them executed."
    ));
    let value = format!("{:#x}", B256::from(committed));
    for slot in [TOTAL_BATCHES_EXECUTED_SLOT, TOTAL_BATCHES_VERIFIED_SLOT] {
        provider
            .raw_request::<_, serde_json::Value>(
                "anvil_setStorageAt".into(),
                json!([
                    format!("{chain:#x}"),
                    format!("{:#x}", U256::from(slot)),
                    value
                ]),
            )
            .await
            .with_context(|| {
                format!("anvil_setStorageAt({chain:#x}, {slot}) failed against {rpc_url}")
            })?;
    }
    provider
        .raw_request::<_, serde_json::Value>("evm_mine".into(), json!([]))
        .await
        .with_context(|| format!("evm_mine failed against {rpc_url}"))?;
    Ok(())
}

/// Bump anvil's L1 timestamp by `seconds` and mine a new block so the
/// increase is reflected in subsequent calls' `block.timestamp`. Used to
/// step over `GovernanceUpgradeTimer` deadlines between v31 stage 0 and
/// stage 1 governance replays — stage 1's `checkDeadline()` requires
/// `block.timestamp >= deadline` set by stage 0.
pub async fn evm_increase_time_and_mine(rpc_url: &str, seconds: u64) -> anyhow::Result<()> {
    let provider = get_provider(rpc_url)?;
    provider
        .raw_request::<_, serde_json::Value>("evm_increaseTime".into(), json!([seconds]))
        .await
        .with_context(|| format!("evm_increaseTime({seconds}) failed against {rpc_url}"))?;
    provider
        .raw_request::<_, serde_json::Value>("evm_mine".into(), json!([]))
        .await
        .with_context(|| format!("evm_mine failed against {rpc_url}"))?;
    Ok(())
}

/// Take an EVM state snapshot via `evm_snapshot`. Returns the snapshot id
/// (hex-encoded uint256) to pass back to [`evm_revert`].
///
/// Anvil supports both `evm_snapshot` (geth-style) and `anvil_snapshot`; we
/// use the geth-style name since reth/hardhat-node accept it too.
pub async fn evm_snapshot(rpc_url: &str) -> anyhow::Result<String> {
    let provider = get_provider(rpc_url)?;
    let id: serde_json::Value = provider
        .raw_request("evm_snapshot".into(), json!([]))
        .await
        .with_context(|| format!("evm_snapshot failed against {rpc_url}"))?;
    let id_str = id
        .as_str()
        .ok_or_else(|| anyhow::anyhow!("evm_snapshot returned non-string: {id}"))?
        .to_string();
    Ok(id_str)
}

/// Revert the EVM state to a prior snapshot. Note: anvil discards the
/// snapshot after revert, so each snapshot id is single-use.
pub async fn evm_revert(rpc_url: &str, snapshot_id: &str) -> anyhow::Result<()> {
    let provider = get_provider(rpc_url)?;
    let ok: bool = provider
        .raw_request("evm_revert".into(), json!([snapshot_id]))
        .await
        .with_context(|| format!("evm_revert({snapshot_id}) failed against {rpc_url}"))?;
    anyhow::ensure!(
        ok,
        "evm_revert({snapshot_id}) returned false — snapshot not found / already consumed"
    );
    Ok(())
}

/// Send a transaction via `eth_sendTransaction` from `sender` against an
/// anvil fork with auto-impersonate enabled. Bypasses forge entirely so the
/// tx does NOT land in any forge broadcast log (and therefore not in any
/// downstream Safe-bundle JSON), while still mutating the fork state.
///
/// Use this to apply governance-style calls on the prepare fork to bring
/// it into a "post-stage-N" state without polluting the deployer's bundle.
///
/// Reverts on the wire are surfaced as `anyhow::Error` (receipt status != 1).
pub async fn send_impersonated_tx(
    rpc_url: &str,
    sender: Address,
    to: Address,
    data: alloy::primitives::Bytes,
    gas_limit: u64,
) -> anyhow::Result<alloy::primitives::B256> {
    use alloy::network::TransactionBuilder;
    use alloy::rpc::types::TransactionRequest;

    let provider = get_provider(rpc_url)?;

    // Explicit `from` keys impersonation on anvil's `--auto-impersonate` path.
    let req = TransactionRequest::default()
        .with_from(sender)
        .with_to(to)
        .with_input(data)
        .with_value(alloy::primitives::U256::ZERO)
        .with_gas_limit(gas_limit);

    let pending = provider.send_transaction(req).await.with_context(|| {
        format!("eth_sendTransaction (impersonated {sender:#x} → {to:#x}) failed")
    })?;
    let tx_hash = *pending.tx_hash();
    let receipt = pending
        .get_receipt()
        .await
        .with_context(|| format!("await receipt for impersonated tx {tx_hash:#x}"))?;
    anyhow::ensure!(
        receipt.status(),
        "impersonated tx {tx_hash:#x} reverted ({sender:#x} → {to:#x})",
    );
    Ok(tx_hash)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A fork keeps the forked network's code size limit unless the run opts in with exactly `1`.
    #[test]
    fn forks_keep_the_network_code_size_limit_by_default() {
        for unset in [None, Some(""), Some("0"), Some("true")] {
            assert!(!opts_in(unset), "{unset:?}");
            assert!(code_size_args(opts_in(unset)).is_empty(), "{unset:?}");
        }
        assert_eq!(
            code_size_args(opts_in(Some("1"))),
            ["--code-size-limit", "65536"]
        );
    }

    #[test]
    fn start_anvil_fork_does_not_override_parent_chain_id() {
        let source = include_str!("anvil.rs");
        let forbidden_builder = [".chain", "_id("].concat();

        assert!(
            !source.contains(&forbidden_builder),
            "forked Anvil must inherit the parent chain id because scripts use block.chainid in generated calldata"
        );
    }
}

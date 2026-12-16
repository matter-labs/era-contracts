use alloy::primitives::{Address, U256};
use anyhow::Context;
use clap::Parser;
use serde::{Deserialize, Serialize};

use crate::common::abi::AdminFunctionsAbi;
use crate::common::forge::ForgeRunner;
use crate::common::logger;
use crate::common::tx_origin;
use crate::common::SharedRunArgs;

#[derive(Serialize)]
struct SetUpgradeTimestampOutput {
    admin_address: Address,
    /// The ChainAdmin's owner, who sends the bundle.
    chain_admin_owner: Address,
    bridgehub: Address,
    chain_id: u64,
    upgrade_timestamp: String,
    /// The `TxOriginAsserter` whose `assertTxOrigin()` ends the bundle, if any.
    #[serde(skip_serializing_if = "Option::is_none")]
    tx_origin_asserter: Option<Address>,
}

/// Set chain-upgrade timestamp, prepare-only.
///
/// Drives `AdminFunctions.s.sol::adminScheduleUpgrade(admin, bridgehub, chainId, ts)`
/// against a forked anvil, emits a Gnosis Safe Transaction Builder JSON bundle
/// via `--out`, and never broadcasts. Apply the bundle via
/// `protocol-ops dev execute-safe` (or any Safe-bundle-aware executor).
///
/// Scheduling is the point of no return for the chain's node, so from v36 on a chain with interop
/// enabled is refused while the `RollupDAManager` of the Admin facet its cut installs does not
/// allow its DA validator pair: its cut would revert (move it with `chain set-da-validator-pair`
/// first).
#[derive(Debug, Clone, Serialize, Deserialize, Parser)]
pub struct ChainSetUpgradeTimestampArgs {
    #[clap(flatten)]
    #[serde(flatten)]
    pub topology: crate::common::EcosystemChainArgs,

    /// Upgrade timestamp (unix seconds)
    #[clap(long)]
    pub upgrade_timestamp: String,

    /// Leave `TxOriginAsserter.assertTxOrigin()` out of the bundle on an env that configures an
    /// asserter (`[permanent_contracts] tx_origin_asserter_addr`), where every bundle ends with
    /// it by default. For a chain whose own multisig executes the bundle through an executor
    /// the asserter does not authorize.
    #[clap(long, default_value_t = false)]
    #[serde(default)]
    pub skip_tx_origin_assertion: bool,

    #[clap(flatten)]
    #[serde(flatten)]
    pub shared: SharedRunArgs,
}

pub async fn run(args: ChainSetUpgradeTimestampArgs) -> anyhow::Result<()> {
    let (bridgehub, chain_id) = args.topology.resolve()?;
    let tx_origin_asserter = tx_origin::batch_asserter(
        args.topology.ecosystem.env_config()?.as_ref(),
        args.skip_tx_origin_assertion,
    );
    let mut runner = ForgeRunner::new(&args.shared)?;
    let upgrade_timestamp = args
        .upgrade_timestamp
        .parse::<U256>()
        .context("invalid upgrade_timestamp: expected decimal or hex uint256")?;

    let admin_address =
        crate::common::l1_contracts::resolve_chain_admin(&runner.rpc_url, bridgehub, chain_id)
            .await
            .context("resolving chain admin from L1")?;
    ensure_cut_takes_da_pair(&runner.rpc_url, bridgehub, chain_id)
        .await
        .context("checking the chain's DA pair against the upgrade")?;
    // The Solidity helper executes through ChainAdmin, but broadcasts from
    // ChainAdmin.owner() inside adminExecuteCalls.
    let sender = runner
        .prepare_chain_admin_owner(bridgehub, chain_id)
        .await?;
    let sender_address = sender.address;

    let forge = runner
        .script_call(AdminFunctionsAbi::adminScheduleUpgradeCall {
            _adminAddr: admin_address,
            _bridgehub: bridgehub,
            _chainId: U256::from(chain_id),
            _timestamp: upgrade_timestamp,
        })
        // `--broadcast` against the anvil fork. In this mode the
        // target RPC is the anvil fork, so "broadcast" produces no real-chain
        // effect — it just records the tx in forge's run file so protocol-ops can
        // extract it into the Safe bundle.
        .with_wallet(&sender);

    logger::step(
        "Preparing set-upgrade-timestamp Safe bundle via AdminFunctions.s.sol (simulation)",
    );
    logger::info(format!("Admin address: {:#x}", admin_address));
    logger::info(format!("Bridgehub: {:#x}", bridgehub));
    logger::info(format!("Chain ID: {}", chain_id));
    logger::info(format!("Upgrade timestamp: {}", args.upgrade_timestamp));
    logger::info(format!("RPC URL: {}", args.shared.l1_rpc_url));
    if let Some(asserter) = tx_origin_asserter {
        logger::info(format!("Ends with assertTxOrigin() on: {asserter:#x}"));
    }

    runner
        .run(forge)
        .context("Failed to prepare set-upgrade-timestamp")?;

    crate::common::output::write_chain_output_if_requested(
        "chain.set-upgrade-timestamp",
        &args.shared,
        &runner,
        &serde_json::json!({}),
        &SetUpgradeTimestampOutput {
            admin_address,
            chain_admin_owner: sender_address,
            bridgehub,
            chain_id,
            upgrade_timestamp: args.upgrade_timestamp.clone(),
            tx_origin_asserter,
        },
        tx_origin_asserter,
    )
    .await?;

    logger::success("Set upgrade timestamp prepared");
    Ok(())
}

/// Refuse to schedule an upgrade whose cut reverts on the chain's DA pair, for the version its CTM
/// upgrades chains to.
async fn ensure_cut_takes_da_pair(
    l1_rpc_url: &str,
    bridgehub: Address,
    chain_id: u64,
) -> anyhow::Result<()> {
    use crate::common::l1_contracts as l1;

    let ctm = l1::resolve_ctm_proxy(l1_rpc_url, bridgehub, chain_id)
        .await
        .context("resolving CTM from L1")?;
    let new_minor = l1::resolve_ctm_minor_protocol_version(l1_rpc_url, ctm).await?;
    let chain_address = l1::resolve_zk_chain(l1_rpc_url, bridgehub, chain_id)
        .await
        .context("resolving chain diamond proxy from L1")?;
    super::upgrade::ensure_interop_da_pairs_allowed(
        &crate::common::ethereum::get_provider(l1_rpc_url)?,
        bridgehub,
        ctm,
        chain_id,
        chain_address,
        new_minor,
        None,
    )
    .await
}

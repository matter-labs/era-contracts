use alloy::primitives::Address;
use anyhow::Context;
use clap::Parser;
use serde::{Deserialize, Serialize};

use crate::common::abi::admin_functions::IAdminFunctions::ChainUpgradeParams;
use crate::common::abi::AdminFunctionsAbi;
use crate::common::addresses::ZERO_ADDRESS;
use crate::common::forge::ForgeRunner;
use crate::common::logger;
use crate::common::tx_origin;
use crate::common::SharedRunArgs;
use crate::types::{DAValidatorType, L2DACommitmentScheme, PubdataContent};

/// `PubdataPricingMode.Validium` — `getPubdataPricingMode()` on the chain's diamond.
const PRICING_MODE_VALIDIUM: u8 = 1;

/// First minor protocol version at which a validium-priced chain may publish its pubdata through
/// blobs or calldata. Below it, such a chain can only commit the empty no-DA scheme.
const MIN_MINOR_VERSION_WITH_VALIDIUM_DA: u64 = 33;

#[derive(Serialize)]
struct ChainUpgradeOutput {
    chain_id: u64,
    chain_address: Address,
    admin_address: Address,
    /// The ChainAdmin's owner, who sends the bundle; absent when an AccessControlRestriction
    /// admin sends it instead. Read by the execution runbook (`EXECUTE.md`).
    #[serde(skip_serializing_if = "Option::is_none")]
    chain_admin_owner: Option<Address>,
    access_control_restriction: Address,
    /// What the upgrade changes about the chain's DA setup, if anything.
    da_move: DaMove,
    /// What the bundle does about L1 transaction filtering after the cut.
    l1_tx_filtering: L1TxFiltering,
    /// The `TxOriginAsserter` whose `assertTxOrigin()` ends the bundle, if any.
    #[serde(skip_serializing_if = "Option::is_none")]
    tx_origin_asserter: Option<Address>,
}

/// What a chain upgrade does about ZKsync OS L1 transaction filtering.
///
/// Whether a chain's operator may filter priority transactions is that chain's decision, so
/// `chain upgrade` has no default for it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize, clap::ValueEnum)]
#[serde(rename_all = "kebab-case")]
pub enum L1TxFiltering {
    /// Enable filtering in the same transaction as the cut.
    Enable,
    /// Leave the chain's setting as it is: disabled unless the chain enabled it earlier.
    Unchanged,
}

/// The DA half of a chain upgrade: what the same `ChainAdmin.multicall` sets after the cut. The
/// two axes are independent here too — an upgrade may move where the pubdata goes, how much of it
/// there is, or both.
#[derive(Clone, Copy, Debug, Default, Serialize)]
struct DaMove {
    /// `None` leaves the chain's DA validator pair as it is.
    pair: Option<DaPair>,
    /// `None` leaves the chain's pubdata content as the upgrade leaves it.
    pubdata_content: Option<PubdataContent>,
}

/// The DA validator pair a chain commits through.
#[derive(Clone, Copy, Debug, Serialize)]
struct DaPair {
    l1_da_validator: Address,
    l2_da_commitment_scheme: L2DACommitmentScheme,
}

/// Chain-level CTM upgrade, prepare-only.
///
/// Drives `AdminFunctions.s.sol::upgradeChainFromCTM(params)` against a forked
/// anvil (auto-impersonation), emits a Gnosis Safe Transaction Builder JSON
/// bundle via `--out`, and never broadcasts. Replay the bundle via
/// `protocol-ops dev execute-safe` (or any Safe-bundle-aware executor) to apply
/// it. The fork counts every committed batch as executed, so a chain with
/// batches in flight still gets its bundle; on L1 the cut waits for them.
///
/// The bundle is a single `ChainAdmin.multicall`: the diamond cut, and — with
/// `--da-mode` — the DA validator pair and the pubdata content that mode implies. Keeping them in one transaction matters for a validium going to v33:
/// between the cut and a separate DA transaction the chain would commit batches
/// under a DA setup its new version no longer settles.
///
/// A chain entering v34 also gets ZiSK disabled in the same multicall, unless
/// `--enable-zisk`: it starts with ZiSK enabled, and a chain on a multi-proof
/// verifier would otherwise need a ZiSK proof for its first v34 batch.
///
/// `--l1-tx-filtering` is always given: `enable` makes the same multicall also
/// enable L1 transaction filtering, `unchanged` leaves the chain's setting alone.
/// With `enable`, the chain's node must produce the new version's blocks with
/// the same value (`general.chain_config_upgrades` in its config), or it holds
/// that version's batches.
///
/// Pass `--chain-id` to target a single chain. Omit it to loop over every
/// chain registered on the bridgehub (not with `--da-mode`, which describes one
/// chain) — each chain's bundle lands under
/// `<--out>/<chain-id>/` so the bundles don't collide. With `--env`, the
/// per-chain `<--out>` defaults to
/// `upgrade-envs/.../<env>/chain-upgrades/<chain-id>/`.
#[derive(Debug, Clone, Serialize, Deserialize, Parser)]
pub struct ChainUpgradeArgs {
    #[clap(flatten)]
    #[serde(flatten)]
    pub topology: crate::common::EcosystemArgs,

    /// Target a single chain. Omit to loop over every registered chain on
    /// the bridgehub.
    #[clap(long)]
    pub chain_id: Option<u64>,

    /// AccessControlRestriction contract address. Defaults to `0x0…0` for
    /// Ownable ChainAdmin deployments; pass explicitly when the chain uses
    /// an ACR.
    #[clap(long, default_value = ZERO_ADDRESS)]
    pub access_control_restriction: Address,

    /// What kind of chain this should be after the upgrade, as far as its pubdata is concerned.
    /// The delivery scheme and the pubdata content default from it, and either
    /// can be named explicitly with the two flags below. Requires `--l1-da-validator`.
    #[clap(long, value_enum, requires = "l1_da_validator", help_heading = "DA")]
    pub da_mode: Option<DAValidatorType>,

    /// L1 DA validator to run after the upgrade — the one the ecosystem upgrade deployed for
    /// `--da-mode`. Only meaningful together with it.
    #[clap(long, requires = "da_mode", help_heading = "DA")]
    pub l1_da_validator: Option<Address>,

    /// How the chain's committed pubdata reaches L1 after the upgrade, when it is not the blobs
    /// `--da-mode` defaults to on ZKsync OS.
    #[clap(long, value_enum, help_heading = "DA")]
    pub l2_da_commitment_scheme: Option<L2DACommitmentScheme>,

    /// Take a validium-priced chain to v33 or beyond in a state that is not the recommended one:
    /// logs-only pubdata that the chain actually delivers. Without this, such an upgrade is
    /// refused rather than prepared. For a chain already at or past v33 whose upgrade sets no DA,
    /// this accepts the setup it runs today, whatever it is.
    #[clap(long, default_value_t = false, help_heading = "DA")]
    pub acknowledge_unrecommended_noda: bool,

    /// Keep ZiSK enabled when the upgrade takes the chain into v34. Without it the bundle disables
    /// ZiSK in the same transaction as the cut. Upgrades that start at v34 or later never touch it.
    #[clap(long, default_value_t = false)]
    pub enable_zisk: bool,

    /// What to do about L1 transaction filtering; there is no default. `enable` needs an upgrade
    /// that lands on a version with the setter (v34 or later), or the bundle is refused. With
    /// several chains (no `--chain-id`) the choice applies to each of them.
    #[clap(long, value_enum)]
    pub l1_tx_filtering: L1TxFiltering,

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

pub async fn run(args: ChainUpgradeArgs) -> anyhow::Result<()> {
    let bridgehub = args.topology.resolve()?;
    let env_cfg = args.topology.env_config()?;

    // The DA setup is chain-specific — which validator, which scheme and whether the chain
    // publishes its pubdata at all — so one `--da-mode` cannot describe every chain of a
    // multi-chain loop.
    anyhow::ensure!(
        args.da_mode.is_none() || args.chain_id.is_some(),
        "--da-mode / --l1-da-validator require a single --chain-id (the DA setup is \
         chain-specific and cannot be applied across all chains)"
    );

    // Resolve the chain-id list up front: explicit `--chain-id` wins,
    // otherwise enumerate the bridgehub.
    let chain_ids: Vec<u64> = if let Some(id) = args.chain_id {
        vec![id]
    } else {
        let ids =
            crate::common::l1_contracts::resolve_all_chain_ids(&args.shared.l1_rpc_url, bridgehub)
                .await
                .context("listing chains for chain-upgrade loop")?;
        if ids.is_empty() {
            anyhow::bail!("no registered chains found on bridgehub {bridgehub:#x}");
        }
        logger::info(format!(
            "chain upgrade: targeting {} chain(s) on bridgehub {:#x}",
            ids.len(),
            bridgehub
        ));
        ids
    };

    let tx_origin_asserter =
        tx_origin::batch_asserter(env_cfg.as_ref(), args.skip_tx_origin_assertion);

    for cid in chain_ids {
        // When looping, scope each chain's bundle under `<--out>/<cid>/` so
        // they don't collide. Single-chain mode honors `--out` unchanged.
        let mut shared = args.shared.clone();
        if shared.out.is_none() {
            if let Some(ref cfg) = env_cfg {
                shared.out = Some(
                    cfg.protocol_ops_out_dir()
                        .join("chain-upgrades")
                        .join(cid.to_string()),
                );
            }
        } else if args.chain_id.is_none() {
            // User passed --out for a multi-chain loop — append <cid>/ so
            // each chain's bundle gets its own subdir.
            let base = shared.out.as_ref().unwrap().clone();
            shared.out = Some(base.join(cid.to_string()));
        }

        run_one(bridgehub, cid, &args, &shared, tx_origin_asserter)
            .await
            .with_context(|| format!("chain {cid} upgrade"))?;
    }

    Ok(())
}

async fn run_one(
    bridgehub: Address,
    chain_id: u64,
    args: &ChainUpgradeArgs,
    shared: &SharedRunArgs,
    tx_origin_asserter: Option<Address>,
) -> anyhow::Result<()> {
    let access_control_restriction = args.access_control_restriction;
    let mut runner = ForgeRunner::new(shared)?;

    let chain_address =
        crate::common::l1_contracts::resolve_zk_chain(&runner.rpc_url, bridgehub, chain_id)
            .await
            .context("resolving chain diamond proxy from L1")?;
    let admin_address =
        crate::common::l1_contracts::resolve_chain_admin(&runner.rpc_url, bridgehub, chain_id)
            .await
            .context("resolving chain admin from L1")?;
    let da_move = resolve_da_move(&runner.rpc_url, bridgehub, chain_id, chain_address, args)
        .await
        .context("resolving the DA setup for the upgrade")?;
    crate::common::anvil::emulate_all_batches_executed(&runner.rpc_url, chain_address)
        .await
        .context("settling the chain's batches on the fork")?;

    // The Solidity helper executes through ChainAdmin, but broadcasts from
    // ChainAdmin.owner() or the AccessControlRestriction default admin inside adminExecuteCalls.
    let sender = runner
        .prepare_chain_admin_broadcaster(bridgehub, chain_id, access_control_restriction)
        .await?;

    logger::step(format!(
        "chain {chain_id}: upgradeChainFromCTM Safe bundle (simulation)"
    ));
    logger::info(format!("Chain address: {:#x}", chain_address));
    logger::info(format!("Admin address: {:#x}", admin_address));
    logger::info(format!(
        "Access control restriction: {:#x}",
        access_control_restriction
    ));
    logger::info(format!("RPC URL: {}", shared.l1_rpc_url));
    if let Some(asserter) = tx_origin_asserter {
        logger::info(format!("Ends with assertTxOrigin() on: {asserter:#x}"));
    }
    logger::info(format!(
        "DA after the upgrade: pair {}, pubdata content {}",
        da_move
            .pair
            .map(|p| format!(
                "validator {:#x} + scheme {}",
                p.l1_da_validator, p.l2_da_commitment_scheme
            ))
            .unwrap_or_else(|| "unchanged".to_string()),
        da_move
            .pubdata_content
            .map(|c| c.to_string())
            .unwrap_or_else(|| "unchanged".to_string())
    ));
    let enable_l1_tx_filtering = args.l1_tx_filtering == L1TxFiltering::Enable;
    logger::info(format!(
        "L1 tx filtering after the upgrade: {}",
        if enable_l1_tx_filtering {
            "enabled"
        } else {
            "unchanged"
        }
    ));
    if enable_l1_tx_filtering {
        logger::warn(
            "The bundle enables L1 tx filtering: the chain's node must list              `l1_tx_filtering_enabled: true` for the new version under              `general.chain_config_upgrades` before the upgrade timestamp",
        );
    }

    // `--broadcast` against the anvil fork (applied inside the helper). In this
    // mode the target RPC is the anvil fork, so "broadcast" produces no
    // real-chain effect — it just records the tx in forge's run file so
    // protocol-ops can extract it into the Safe bundle. Without this the Safe
    // output would be empty.
    let script = runner
        .script_call(AdminFunctionsAbi::upgradeChainFromCTMCall {
            _params: ChainUpgradeParams {
                chainAddress: chain_address,
                adminAddr: admin_address,
                accessControlRestriction: access_control_restriction,
                l1DaValidator: da_move
                    .pair
                    .map(|p| p.l1_da_validator)
                    .unwrap_or(Address::ZERO),
                l2DaCommitmentScheme: da_move
                    .pair
                    .map(|p| p.l2_da_commitment_scheme)
                    .unwrap_or(L2DACommitmentScheme::None)
                    as u8,
                pubdataContent: da_move.pubdata_content.unwrap_or_default() as u8,
                shouldSetDaValidatorPair: da_move.pair.is_some(),
                shouldSetPubdataContent: da_move.pubdata_content.is_some(),
                enableZisk: args.enable_zisk,
                enableL1TxFiltering: enable_l1_tx_filtering,
            },
        })
        .with_gas_limit(crate::common::forge::DEFAULT_SCRIPT_GAS_LIMIT)
        .with_wallet(&sender);
    runner
        .run(script)
        .context("Failed to execute forge script for chain upgrade")?;

    crate::common::output::write_chain_output_if_requested(
        "chain.upgrade",
        shared,
        &runner,
        &serde_json::json!({}),
        &ChainUpgradeOutput {
            chain_id,
            chain_address,
            admin_address,
            chain_admin_owner: (access_control_restriction == Address::ZERO)
                .then_some(sender.address),
            access_control_restriction,
            da_move,
            l1_tx_filtering: args.l1_tx_filtering,
            tx_origin_asserter,
        },
        tx_origin_asserter,
    )
    .await?;

    logger::success(format!("Chain {chain_id} upgrade prepared"));
    Ok(())
}

/// Work out what the upgrade should do to the chain's DA setup.
///
/// `--da-mode` names the target and everything else follows from it, so the
/// pair and the content cannot end up disagreeing. Without it the upgrade leaves the DA setup
/// alone — except for a validium-priced chain crossing into a version that requires it to publish,
/// which is refused rather than upgraded into a state where its batches stop proving.
async fn resolve_da_move(
    l1_rpc_url: &str,
    bridgehub: Address,
    chain_id: u64,
    chain_address: Address,
    args: &ChainUpgradeArgs,
) -> anyhow::Result<DaMove> {
    let ctm = crate::common::l1_contracts::resolve_ctm_proxy(l1_rpc_url, bridgehub, chain_id)
        .await
        .context("resolving CTM from L1")?;
    crate::common::l1_contracts::ensure_supported_os_ctm(l1_rpc_url, ctm).await?;

    let pair = match args.da_mode {
        Some(da_mode) => Some(DaPair {
            l1_da_validator: args
                .l1_da_validator
                .context("--da-mode requires --l1-da-validator")?,
            l2_da_commitment_scheme: args
                .l2_da_commitment_scheme
                .unwrap_or_else(|| L2DACommitmentScheme::from_da_type(da_mode)),
        }),
        None => None,
    };
    // Follows from the kind of chain `--da-mode` says it now is; it has no knob of its own.
    let pubdata_content = args.da_mode.map(PubdataContent::from_da_type);

    let da_move = DaMove {
        pair,
        pubdata_content,
    };
    guard_unrecommended_validium_state(l1_rpc_url, ctm, chain_id, chain_address, &da_move, args)
        .await?;
    Ok(da_move)
}

/// Refuse to prepare an upgrade that leaves a validium-priced chain in an unrecommended state
/// from [`MIN_MINOR_VERSION_WITH_VALIDIUM_DA`] on.
///
/// The recommended state is the one such a chain can operate in: it commits only the log region
/// ([`PubdataContent::LogsOnly`]) and actually delivers it, through blobs or a keccak256 scheme.
/// The two ways to miss it differ in how badly:
///
/// - committing full pubdata while delivering nothing is not merely unrecommended, it does not
///   prove — the content and the scheme are both in the batch's chain-config hash;
/// - committing the log region while delivering nothing does prove, but nothing the chain
///   committed can be read back from L1, its interop commitment tree leaves included.
///
/// Full pubdata is refused whatever the scheme; the log region delivering nothing is refused unless
/// the caller acknowledges it with `--acknowledge-unrecommended-noda`. A chain already at or past
/// that version whose upgrade sets no DA keeps the setup it runs today; the same flag acknowledges
/// that setup, whatever it is.
async fn guard_unrecommended_validium_state(
    l1_rpc_url: &str,
    ctm: Address,
    chain_id: u64,
    chain_address: Address,
    da_move: &DaMove,
    args: &ChainUpgradeArgs,
) -> anyhow::Result<()> {
    let pricing_mode =
        crate::common::l1_contracts::resolve_pubdata_pricing_mode(l1_rpc_url, chain_address)
            .await?;
    if pricing_mode != PRICING_MODE_VALIDIUM {
        return Ok(());
    }
    let new_minor =
        crate::common::l1_contracts::resolve_ctm_minor_protocol_version(l1_rpc_url, ctm).await?;
    if new_minor < MIN_MINOR_VERSION_WITH_VALIDIUM_DA {
        return Ok(());
    }

    // What the chain runs once this upgrade lands: what the bundle sets, or what it already has
    // where the bundle sets nothing. A chain arriving at the version that introduces the pubdata
    // content gets that version's default, `FULL_PUBDATA`; one already at or past it keeps its own.
    let scheme = match da_move.pair {
        Some(pair) => pair.l2_da_commitment_scheme,
        None => {
            crate::common::l1_contracts::resolve_l2_da_commitment_scheme(l1_rpc_url, chain_address)
                .await?
        }
    };
    let already_past = crate::common::l1_contracts::resolve_chain_minor_protocol_version(
        l1_rpc_url,
        chain_address,
    )
    .await?
        >= MIN_MINOR_VERSION_WITH_VALIDIUM_DA;
    let content = match da_move.pubdata_content {
        Some(content) => content,
        None if already_past => {
            crate::common::l1_contracts::resolve_pubdata_content(l1_rpc_url, chain_address).await?
        }
        None => PubdataContent::FullPubdata,
    };
    check_validium_da(
        chain_id,
        new_minor,
        already_past,
        da_move,
        scheme,
        content,
        args.acknowledge_unrecommended_noda,
    )
}

/// The decision of [`guard_unrecommended_validium_state`] on the DA a validium chain runs once the
/// upgrade to `new_minor` lands: `scheme` and `content`. `already_past`: the chain already runs the
/// version that introduces the pubdata content, or a later one.
fn check_validium_da(
    chain_id: u64,
    new_minor: u64,
    already_past: bool,
    da_move: &DaMove,
    scheme: L2DACommitmentScheme,
    content: PubdataContent,
    acknowledged: bool,
) -> anyhow::Result<()> {
    // A chain already at or past the version that introduces the pubdata content runs whatever DA
    // setup it has; an upgrade that sets none of it leaves that setup exactly as it found it.
    let leaves_da_unchanged =
        already_past && da_move.pair.is_none() && da_move.pubdata_content.is_none();
    let delivers = !matches!(
        scheme,
        L2DACommitmentScheme::EmptyNoDA | L2DACommitmentScheme::None
    );

    if content == PubdataContent::LogsOnly && delivers {
        return Ok(());
    }
    if leaves_da_unchanged {
        anyhow::ensure!(
            acknowledged,
            "chain {chain_id} already commits {content} with DA scheme {scheme}, which is not the \
             recommended state, and this upgrade leaves it so. Pass `--da-mode logs-only-validium \
             --l1-da-validator <address>` to move it, or `--acknowledge-unrecommended-noda` to \
             prepare the upgrade without touching its DA"
        );
        logger::warn(format!(
            "Chain {chain_id} keeps its DA setup ({content}, {scheme}): acknowledged as not the \
             recommended state"
        ));
        return Ok(());
    }
    anyhow::ensure!(
        content == PubdataContent::LogsOnly,
        "this upgrade would take chain {chain_id} to v{new_minor} committing {content} while its \
         DA scheme is {scheme} — batches in that state do not prove. Pass \
         `--da-mode logs-only-validium --l1-da-validator <address>` so it commits the log region \
         and delivers it"
    );
    anyhow::ensure!(
        acknowledged,
        "this upgrade would take chain {chain_id} to v{new_minor} committing {content} but \
         delivering nothing ({scheme}), so nothing it commits can be read back from L1 — its \
         interop commitment tree leaves included. Give it a delivering scheme (blobs is what \
         `--da-mode logs-only-validium` derives), or pass \
         `--acknowledge-unrecommended-noda` to prepare it anyway"
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    const BRIDGEHUB: &str = "0x00000000000000000000000000000000000000b1";

    fn parse(extra: &[&str]) -> Result<ChainUpgradeArgs, clap::Error> {
        let mut argv = vec!["upgrade", "--bridgehub", BRIDGEHUB, "--chain-id", "270"];
        argv.extend_from_slice(extra);
        ChainUpgradeArgs::try_parse_from(argv)
    }

    /// Filtering is each chain's decision, so the command has no default for it.
    #[test]
    fn l1_tx_filtering_must_be_given() {
        let error = parse(&[]).unwrap_err();
        assert_eq!(
            error.kind(),
            clap::error::ErrorKind::MissingRequiredArgument
        );
        assert!(error.to_string().contains("--l1-tx-filtering"), "{error}");
    }

    #[test]
    fn l1_tx_filtering_is_enable_or_unchanged() {
        assert_eq!(
            parse(&["--l1-tx-filtering", "enable"])
                .unwrap()
                .l1_tx_filtering,
            L1TxFiltering::Enable
        );
        assert_eq!(
            parse(&["--l1-tx-filtering", "unchanged"])
                .unwrap()
                .l1_tx_filtering,
            L1TxFiltering::Unchanged
        );
        // `choose` is what the workflow's dropdown starts on.
        for bad in ["choose", "true", "false", "disable", ""] {
            assert!(parse(&["--l1-tx-filtering", bad]).is_err(), "{bad:?}");
        }
    }

    const LEFT_AS_IS: DaMove = DaMove {
        pair: None,
        pubdata_content: None,
    };

    fn logs_only_via(scheme: L2DACommitmentScheme) -> DaMove {
        DaMove {
            pair: Some(DaPair {
                l1_da_validator: Address::repeat_byte(1),
                l2_da_commitment_scheme: scheme,
            }),
            pubdata_content: Some(PubdataContent::LogsOnly),
        }
    }

    #[test]
    fn a_validium_is_refused_a_da_state_that_does_not_prove_or_delivers_nothing() {
        use L2DACommitmentScheme::{BlobsZKSyncOS, EmptyNoDA};
        use PubdataContent::{FullPubdata, LogsOnly};
        let full_pubdata = DaMove {
            pair: None,
            pubdata_content: Some(FullPubdata),
        };
        // An EraVM chain given `--da-mode` gets the pair but no pubdata content.
        let pair_only = DaMove {
            pubdata_content: None,
            ..logs_only_via(EmptyNoDA)
        };
        // (already past, the upgrade's DA, the scheme and content it leaves, acknowledged, accepted)
        let cases = [
            // Arriving at the version gives it full pubdata, which does not prove on a validium.
            (false, LEFT_AS_IS, EmptyNoDA, FullPubdata, true, false),
            (false, LEFT_AS_IS, BlobsZKSyncOS, FullPubdata, true, false),
            (
                false,
                logs_only_via(BlobsZKSyncOS),
                BlobsZKSyncOS,
                LogsOnly,
                false,
                true,
            ),
            (
                false,
                logs_only_via(EmptyNoDA),
                EmptyNoDA,
                LogsOnly,
                false,
                false,
            ),
            (
                false,
                logs_only_via(EmptyNoDA),
                EmptyNoDA,
                LogsOnly,
                true,
                true,
            ),
            // Already past and left as it is: only the recommended state needs no acknowledgement.
            (true, LEFT_AS_IS, EmptyNoDA, FullPubdata, false, false),
            (true, LEFT_AS_IS, EmptyNoDA, FullPubdata, true, true),
            (true, LEFT_AS_IS, BlobsZKSyncOS, LogsOnly, false, true),
            (
                true,
                LEFT_AS_IS,
                L2DACommitmentScheme::None,
                LogsOnly,
                false,
                false,
            ),
            // Already past, but the upgrade sets its DA: judged as for an arriving chain.
            (true, full_pubdata, EmptyNoDA, FullPubdata, true, false),
            (true, pair_only, EmptyNoDA, FullPubdata, true, false),
            (
                true,
                logs_only_via(EmptyNoDA),
                EmptyNoDA,
                LogsOnly,
                false,
                false,
            ),
        ];
        for (i, (already_past, da_move, scheme, content, acknowledged, accepted)) in
            cases.into_iter().enumerate()
        {
            assert_eq!(
                check_validium_da(
                    1,
                    MIN_MINOR_VERSION_WITH_VALIDIUM_DA,
                    already_past,
                    &da_move,
                    scheme,
                    content,
                    acknowledged
                )
                .is_ok(),
                accepted,
                "case {i}"
            );
        }
    }
}

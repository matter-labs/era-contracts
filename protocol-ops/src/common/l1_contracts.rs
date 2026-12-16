//! Helpers for resolving contract addresses from L1 on-chain state.
//!
//! These mirror the resolution logic used by `zksync-os-server`: given a
//! bridgehub address, derive secondary addresses (CTM proxy, bytecodes
//! supplier, CTM deployment tracker, …) directly from L1 rather than
//! requiring callers to pass them explicitly.

use alloy::network::Ethereum;
use alloy::primitives::{Address, U256};
use alloy::providers::{Provider, ProviderBuilder, RootProvider};
use anyhow::Context;

use crate::common::abi::{BridgehubAbi, IChainTypeManagerAbi, ZkChainAbi};

type AlloyProvider = RootProvider<Ethereum>;

fn provider(rpc_url: &str) -> anyhow::Result<AlloyProvider> {
    Ok(ProviderBuilder::default().connect_http(rpc_url.parse()?))
}

fn ensure_nonzero(addr: Address, what: &str) -> anyhow::Result<Address> {
    anyhow::ensure!(addr != Address::ZERO, "{what} returned zero address");
    Ok(addr)
}

/// Resolve `bridgehub.chainTypeManager(chainId)` → CTM proxy address.
pub async fn resolve_ctm_proxy(
    l1_rpc_url: &str,
    bridgehub: Address,
    chain_id: u64,
) -> anyhow::Result<Address> {
    let bh = BridgehubAbi::new(bridgehub, provider(l1_rpc_url)?);
    let ctm = bh
        .chainTypeManager(U256::from(chain_id))
        .call()
        .await
        .context("bridgehub.chainTypeManager() call failed")?;
    ensure_nonzero(ctm, &format!("bridgehub.chainTypeManager({chain_id})"))
}

/// Discover the ZKsync OS CTM from L1, without requiring an existing chain ID: the one CTM the
/// bridgehub still registers whose `isZKsyncOS()` is true, among the CTMs of its chains and those
/// its `ChainTypeManagerAdded` events name, scanned from block 0 (an OS CTM need not have a chain
/// yet). Fails when there is no such CTM or more than one.
pub async fn discover_ctm_proxy(l1_rpc_url: &str, bridgehub: Address) -> anyhow::Result<Address> {
    use alloy::primitives::keccak256;
    use alloy::providers::Provider;
    use alloy::rpc::types::Filter;

    let p = provider(l1_rpc_url)?;
    let mut ctms: Vec<Address> = discover_all_ctms(l1_rpc_url, bridgehub)
        .await?
        .into_iter()
        .map(|(ctm, _)| ctm)
        .collect();
    // event ChainTypeManagerAdded(address indexed chainTypeManager)
    let filter = Filter::new()
        .address(bridgehub)
        .event_signature(keccak256(b"ChainTypeManagerAdded(address)"))
        .from_block(0u64);
    let logs = p.get_logs(&filter).await.context(
        "scan ChainTypeManagerAdded events on bridgehub from block 0 \
         (where the RPC caps the eth_getLogs range, pass the CTM proxy explicitly)",
    )?;
    for log in logs {
        // The CTM address is indexed (topic1).
        let ctm = Address::from_slice(&log.topics()[1][12..]);
        if !ctms.contains(&ctm) {
            ctms.push(ctm);
        }
    }
    select_zksync_os_ctm(l1_rpc_url, bridgehub, ctms).await
}

/// The ZKsync OS CTM among `ctms` (an `--env` preset's): the one the bridgehub still registers
/// whose `isZKsyncOS()` is true. Unlike `discover_ctm_proxy`, it takes `eth_call`s alone.
pub async fn select_zksync_os_ctm(
    l1_rpc_url: &str,
    bridgehub: Address,
    ctms: Vec<Address>,
) -> anyhow::Result<Address> {
    let p = provider(l1_rpc_url)?;
    single_zksync_os_ctm(bridgehub, &zksync_os_ctms(&p, bridgehub, ctms).await?)
}

fn single_zksync_os_ctm(bridgehub: Address, os_ctms: &[Address]) -> anyhow::Result<Address> {
    match os_ctms {
        [ctm] => Ok(*ctm),
        [] => anyhow::bail!("no ZKsync OS CTM found on bridgehub {bridgehub:#x}"),
        ctms => anyhow::bail!(
            "{} ZKsync OS CTMs on bridgehub {bridgehub:#x} ({}): pass the CTM proxy explicitly",
            ctms.len(),
            ctms.iter()
                .map(|ctm| format!("{ctm:#x}"))
                .collect::<Vec<_>>()
                .join(", ")
        ),
    }
}

/// The `ctms` the bridgehub still registers whose `isZKsyncOS()` is true: a removed CTM keeps its
/// chains and its `ChainTypeManagerAdded` event. Pre-v31 CTMs (the EraVM ones among them) lack the
/// getter, so a revert or an empty return counts as not ZKsync OS; any other error is returned.
async fn zksync_os_ctms(
    p: &AlloyProvider,
    bridgehub: Address,
    ctms: Vec<Address>,
) -> anyhow::Result<Vec<Address>> {
    let bh = BridgehubAbi::new(bridgehub, p);
    let mut out = Vec::new();
    for ctm in ctms {
        let registered = bh
            .chainTypeManagerIsRegistered(ctm)
            .call()
            .await
            .with_context(|| format!("bridgehub.chainTypeManagerIsRegistered({ctm:#x})"))?;
        if !registered {
            continue;
        }
        match IChainTypeManagerAbi::new(ctm, p).isZKsyncOS().call().await {
            Ok(true) => out.push(ctm),
            Ok(false) | Err(alloy::contract::Error::ZeroData(..)) => {}
            // A node may report a revert without data with no `data` field at all.
            Err(e) if e.as_revert_data().is_some() || e.to_string().contains("revert") => {}
            Err(e) => return Err(e).with_context(|| format!("{ctm:#x}.isZKsyncOS()")),
        }
    }
    Ok(out)
}

/// Resolve `bridgehub.l1CtmDeployer()` → CTM deployment tracker (STM tracker).
pub async fn resolve_stm_tracker(l1_rpc_url: &str, bridgehub: Address) -> anyhow::Result<Address> {
    let bh = BridgehubAbi::new(bridgehub, provider(l1_rpc_url)?);
    let tracker = bh
        .l1CtmDeployer()
        .call()
        .await
        .context("bridgehub.l1CtmDeployer() call failed")?;
    ensure_nonzero(tracker, "bridgehub.l1CtmDeployer()")
}

/// Resolve `bridgehub.getAllZKChainChainIDs()` → list of registered chain IDs.
pub async fn resolve_all_chain_ids(
    l1_rpc_url: &str,
    bridgehub: Address,
) -> anyhow::Result<Vec<u64>> {
    let bh = BridgehubAbi::new(bridgehub, provider(l1_rpc_url)?);
    let ids = bh
        .getAllZKChainChainIDs()
        .call()
        .await
        .context("bridgehub.getAllZKChainChainIDs() call failed")?;
    ids.iter()
        .map(|id| u64::try_from(*id).context("chain ID overflow"))
        .collect()
}

/// Enumerate every CTM proxy currently registered under `bridgehub` by
/// iterating its `getAllZKChainChainIDs()` and looking up each chain's
/// `chainTypeManager`. Returns deduped addresses in first-seen order, with
/// the first chain that uses each as a witness (handy for downstream
/// auto-resolution of rollup-DA-manager).
pub async fn discover_all_ctms(
    l1_rpc_url: &str,
    bridgehub: Address,
) -> anyhow::Result<Vec<(Address, u64)>> {
    let chain_ids = resolve_all_chain_ids(l1_rpc_url, bridgehub).await?;
    let mut out: Vec<(Address, u64)> = Vec::new();
    for cid in chain_ids {
        let ctm = resolve_ctm_proxy(l1_rpc_url, bridgehub, cid)
            .await
            .with_context(|| format!("resolving CTM for chain {cid}"))?;
        if !out.iter().any(|(a, _)| *a == ctm) {
            out.push((ctm, cid));
        }
    }
    Ok(out)
}

/// Resolve `ctm.L1_BYTECODES_SUPPLIER()` → bytecodes supplier address.
///
/// This getter is on the concrete `ChainTypeManager` but not in the
/// `IChainTypeManager` interface; we use a minimal inline sol! binding.
pub async fn resolve_bytecodes_supplier(
    l1_rpc_url: &str,
    ctm_proxy: Address,
) -> anyhow::Result<Address> {
    use crate::common::abi::IChainTypeManagerExt;
    let ctm = IChainTypeManagerExt::new(ctm_proxy, provider(l1_rpc_url)?);
    let addr = ctm
        .L1_BYTECODES_SUPPLIER()
        .call()
        .await
        .context("ctm.L1_BYTECODES_SUPPLIER() call failed")?;
    ensure_nonzero(addr, "ctm.L1_BYTECODES_SUPPLIER()")
}

/// Resolve `bridgehub.owner()` → governance contract address.
///
/// The bridgehub's owner is the Governance contract (set during ecosystem
/// deployment via `transferOwnership`).
pub async fn resolve_governance(l1_rpc_url: &str, bridgehub: Address) -> anyhow::Result<Address> {
    let bh = BridgehubAbi::new(bridgehub, provider(l1_rpc_url)?);
    let gov = bh
        .owner()
        .call()
        .await
        .context("bridgehub.owner() call failed")?;
    ensure_nonzero(gov, "bridgehub.owner()")
}

/// Resolve `ChainAdmin(chain.admin).owner()` → EOA that controls the chain's
/// ChainAdmin contract.
///
/// For forge `--sender` / Safe-bundle `from` we need an EOA, not the
/// ChainAdmin contract itself (which has no private key and doesn't hold
/// the deployer's resources like ZK tokens).
pub async fn resolve_chain_admin_owner(
    l1_rpc_url: &str,
    bridgehub: Address,
    chain_id: u64,
) -> anyhow::Result<Address> {
    let admin = resolve_chain_admin(l1_rpc_url, bridgehub, chain_id).await?;
    // Reuse `BridgehubAbi.owner()` — selector 0x8da5cb5b is OZ Ownable
    // standard, shared by every Ownable including ChainAdmin.
    let ownable = BridgehubAbi::new(admin, provider(l1_rpc_url)?);
    let eoa = ownable
        .owner()
        .call()
        .await
        .with_context(|| format!("ChainAdmin({admin:#x}).owner() call failed"))?;
    ensure_nonzero(eoa, "ChainAdmin.owner()")
}

/// Resolve `Ownable(target).owner()` for any OZ `Ownable` (`BridgehubAbi` carries the shared `owner()` selector).
pub async fn resolve_ownable_owner(l1_rpc_url: &str, target: Address) -> anyhow::Result<Address> {
    let owner = BridgehubAbi::new(target, provider(l1_rpc_url)?)
        .owner()
        .call()
        .await
        .with_context(|| format!("Ownable({target:#x}).owner() call failed"))?;
    ensure_nonzero(owner, "Ownable.owner()")
}

/// Resolve `Governance(bridgehub.owner()).owner()` → EOA that controls the
/// Governance contract.
///
/// For forge `--sender` / Safe-bundle `from` we need an EOA, not the Governance
/// contract itself (which has no private key). One Ownable hop past
/// `resolve_governance` gets us there.
pub async fn resolve_governance_owner(
    l1_rpc_url: &str,
    bridgehub: Address,
) -> anyhow::Result<Address> {
    let gov = resolve_governance(l1_rpc_url, bridgehub).await?;
    // Reuse `BridgehubAbi.owner()` — the selector (0x8da5cb5b) is the OZ
    // Ownable standard, shared by every Ownable contract including Governance.
    let ownable = BridgehubAbi::new(gov, provider(l1_rpc_url)?);
    let eoa = ownable
        .owner()
        .call()
        .await
        .with_context(|| format!("Governance({gov:#x}).owner() call failed"))?;
    ensure_nonzero(eoa, "Governance.owner()")
}

/// Resolve `bridgehub.admin()` → bridgehub admin EOA / Safe address.
///
/// The Bridgehub's admin is a separate role from its owner: `onlyAdmin`
/// gates chain-registration-scoped operations (e.g. `addChainTypeManager`,
/// `registerChain`) while `onlyOwner` gates deeper governance changes. Most
/// bootstrap flows need this address because their bundle includes at
/// least one `onlyAdmin`-gated tx (e.g. `register_ctm`).
pub async fn resolve_bridgehub_admin(
    l1_rpc_url: &str,
    bridgehub: Address,
) -> anyhow::Result<Address> {
    let bh = BridgehubAbi::new(bridgehub, provider(l1_rpc_url)?);
    let admin = bh
        .admin()
        .call()
        .await
        .context("bridgehub.admin() call failed")?;
    ensure_nonzero(admin, "bridgehub.admin()")
}

/// Resolve `bridgehub.getZKChain(chainId)` → diamond proxy address.
pub async fn resolve_zk_chain(
    l1_rpc_url: &str,
    bridgehub: Address,
    chain_id: u64,
) -> anyhow::Result<Address> {
    let bh = BridgehubAbi::new(bridgehub, provider(l1_rpc_url)?);
    let diamond = bh
        .getZKChain(U256::from(chain_id))
        .call()
        .await
        .context("bridgehub.getZKChain() call failed")?;
    ensure_nonzero(diamond, &format!("bridgehub.getZKChain({chain_id})"))
}

/// Resolve the post-v29 `ValidatorTimelock` address for a given chain.
///
/// bridgehub → CTM (via `chainTypeManager(chainId)`) →
/// `validatorTimelockPostV29()`. The v29+ timelock is the one with per-chain
/// role granularity (`addValidatorForChainId`, `hasRoleForChainId`, …) —
/// all admin-action paths in this tool target that contract.
pub async fn resolve_validator_timelock(
    l1_rpc_url: &str,
    bridgehub: Address,
    chain_id: u64,
) -> anyhow::Result<Address> {
    let ctm = resolve_ctm_proxy(l1_rpc_url, bridgehub, chain_id).await?;
    let ctm_ifc = IChainTypeManagerAbi::new(ctm, provider(l1_rpc_url)?);
    let vt = ctm_ifc
        .validatorTimelockPostV29()
        .call()
        .await
        .context("ctm.validatorTimelockPostV29() call failed")?;
    ensure_nonzero(vt, "ctm.validatorTimelockPostV29()")
}

/// Resolve a chain's admin: `IZKChain(bridgehub.getZKChain(chainId)).getAdmin()`.
///
/// The result is the `ChainAdminOwnable` contract that gates every admin-only facet
/// call on that chain (e.g. `scheduleUpgrade`, `updateValidator`). Every
/// prepare-shape admin action therefore lets the caller omit it and auto-
/// discovers it from the bridgehub + chain id pair.
pub async fn resolve_chain_admin(
    l1_rpc_url: &str,
    bridgehub: Address,
    chain_id: u64,
) -> anyhow::Result<Address> {
    let diamond = resolve_zk_chain(l1_rpc_url, bridgehub, chain_id).await?;
    let zk_chain = ZkChainAbi::new(diamond, provider(l1_rpc_url)?);
    let admin = zk_chain
        .getAdmin()
        .call()
        .await
        .with_context(|| format!("zkChain({:#x}).getAdmin() call failed", diamond))?;
    ensure_nonzero(admin, &format!("zkChain({:#x}).getAdmin()", diamond))
}

/// Resolve `zkChain.getRollupDAManager()` → RollupDAManager address.
pub async fn resolve_rollup_da_manager<P: Provider>(
    provider: &P,
    zk_chain: Address,
) -> anyhow::Result<Address> {
    let chain = ZkChainAbi::new(zk_chain, provider);
    let manager = chain
        .getRollupDAManager()
        .call()
        .await
        .context("zkChain.getRollupDAManager() call failed")?;
    ensure_nonzero(manager, "zkChain.getRollupDAManager()")
}

/// Assert that the CTM at `ctm_proxy` is a supported ZKsync OS CTM.
///
/// This is the single gate that keeps non-OS CTMs out of every protocol-ops command. Pre-v31
/// CTMs (the EraVM ones among them) do not expose `isZKsyncOS()` at all, so the call reverts
/// with empty data; report that as "unsupported CTM" instead of a bare RPC failure.
pub async fn ensure_supported_os_ctm(l1_rpc_url: &str, ctm_proxy: Address) -> anyhow::Result<()> {
    let ctm = IChainTypeManagerAbi::new(ctm_proxy, provider(l1_rpc_url)?);
    match ctm.isZKsyncOS().call().await {
        Ok(true) => Ok(()),
        Ok(false) => anyhow::bail!("CTM {ctm_proxy:#x} is not a ZKsync OS CTM"),
        Err(err) => anyhow::bail!(
            "CTM {ctm_proxy:#x} is not a supported ZKsync OS CTM: `isZKsyncOS()` reverted or is \
             not exposed (pre-v31 CTMs, including EraVM ones, lack it). Underlying error: {err}"
        ),
    }
}

/// Resolve `chain.getPubdataPricingMode()` — `Rollup` (0) or `Validium` (1). Available on every
/// version of the diamond, unlike the pubdata-content getter.
pub async fn resolve_pubdata_pricing_mode(
    l1_rpc_url: &str,
    chain_address: Address,
) -> anyhow::Result<u8> {
    use crate::common::abi::ZkChainAbi;

    ZkChainAbi::new(chain_address, provider(l1_rpc_url)?)
        .getPubdataPricingMode()
        .call()
        .await
        .context("chain.getPubdataPricingMode() call failed")
}

/// Resolve `chain.getDAValidatorPair()`: the L1 DA validator and the L2 DA commitment scheme the
/// chain currently commits with.
pub async fn resolve_da_validator_pair<P: Provider>(
    provider: &P,
    chain_address: Address,
) -> anyhow::Result<(Address, crate::types::L2DACommitmentScheme)> {
    let pair = ZkChainAbi::new(chain_address, provider)
        .getDAValidatorPair()
        .call()
        .await
        .context("chain.getDAValidatorPair() call failed")?;
    let scheme = crate::types::L2DACommitmentScheme::try_from(pair._1)
        .map_err(|e| anyhow::anyhow!("chain reports an unknown L2 DA commitment scheme: {e}"))?;
    Ok((pair._0, scheme))
}

/// Resolve `RollupDAManager(rollup_da_manager).isPairAllowed(l1_da_validator, scheme)`.
pub async fn is_rollup_da_pair_allowed<P: Provider>(
    provider: &P,
    rollup_da_manager: Address,
    l1_da_validator: Address,
    scheme: crate::types::L2DACommitmentScheme,
) -> anyhow::Result<bool> {
    use crate::common::abi::RollupDAManagerAbi;

    RollupDAManagerAbi::new(rollup_da_manager, provider)
        .isPairAllowed(l1_da_validator, scheme as u8)
        .call()
        .await
        .with_context(|| {
            format!("RollupDAManager({rollup_da_manager:#x}).isPairAllowed() call failed")
        })
}

/// Resolve whether governance enabled interop for `chain_id`: `isChainFeatureEnabled(chainId,
/// INTEROP_FEATURE)` on `bridgehub.chainRegistrationSender()`. Only senders from v0.36.0 on have the
/// getter; against an older one the call fails.
pub async fn resolve_interop_enabled<P: Provider>(
    provider: &P,
    bridgehub: Address,
    chain_id: u64,
) -> anyhow::Result<bool> {
    use crate::upgrade_verification::constants::INTEROP_FEATURE;
    use crate::upgrade_verification::registry::views::ChainRegistrationSenderView;

    let sender = BridgehubAbi::new(bridgehub, provider)
        .chainRegistrationSender()
        .call()
        .await
        .context("bridgehub.chainRegistrationSender() call failed")?;
    let sender = ensure_nonzero(sender, "bridgehub.chainRegistrationSender()")?;
    ChainRegistrationSenderView::new(sender, provider)
        .isChainFeatureEnabled(U256::from(chain_id), INTEROP_FEATURE)
        .call()
        .await
        .with_context(|| {
            format!("ChainRegistrationSender({sender:#x}).isChainFeatureEnabled() call failed")
        })
}

/// Resolve the minor component of `chain.getSemverProtocolVersion()` — the version the chain runs
/// now, which can lag its CTM's.
pub async fn resolve_chain_minor_protocol_version(
    l1_rpc_url: &str,
    chain_address: Address,
) -> anyhow::Result<u64> {
    let version = ZkChainAbi::new(chain_address, provider(l1_rpc_url)?)
        .getSemverProtocolVersion()
        .call()
        .await
        .context("chain.getSemverProtocolVersion() call failed")?;
    Ok(u64::from(version._1))
}

/// Resolve `chain.getPubdataContent()`. Only diamonds from the version that introduced the pubdata
/// content expose the getter, so the caller checks the chain's version first.
pub async fn resolve_pubdata_content(
    l1_rpc_url: &str,
    chain_address: Address,
) -> anyhow::Result<crate::types::PubdataContent> {
    use crate::types::PubdataContent;
    use clap::ValueEnum;

    let content = ZkChainAbi::new(chain_address, provider(l1_rpc_url)?)
        .getPubdataContent()
        .call()
        .await
        .context("chain.getPubdataContent() call failed")?;
    PubdataContent::value_variants()
        .iter()
        .copied()
        .find(|known| known.to_u8() == content)
        .with_context(|| format!("chain reports an unknown pubdata content: {content}"))
}

/// Resolve the minor component of `ctm.protocolVersion()` — the version chains upgrading from this
/// CTM land on. The version is packed as `major << 64 | minor << 32 | patch`.
pub async fn resolve_ctm_minor_protocol_version(
    l1_rpc_url: &str,
    ctm_proxy: Address,
) -> anyhow::Result<u64> {
    let version = IChainTypeManagerAbi::new(ctm_proxy, provider(l1_rpc_url)?)
        .protocolVersion()
        .call()
        .await
        .context("ctm.protocolVersion() call failed")?;
    let minor: alloy::primitives::U256 = (version >> 32) & alloy::primitives::U256::from(u32::MAX);
    Ok(minor.to::<u64>())
}

/// Resolve whether the current verifier is a testnet verifier by querying
/// `isTestnetVerifier()` (v34+) or the legacy `IS_TESTNET_VERIFIER()` constant
/// (pre-v34 testnet verifiers) on the verifier contract.
///
/// Returns `false` if the verifier exposes neither (a pre-v34 production
/// verifier).
pub async fn resolve_is_testnet_verifier(
    l1_rpc_url: &str,
    ctm_proxy: Address,
) -> anyhow::Result<bool> {
    use crate::common::abi::ITestnetVerifier;

    let p = provider(l1_rpc_url)?;
    let ctm = IChainTypeManagerAbi::new(ctm_proxy, p.clone());

    // The verifier is part of the installed chain state and is pinned by the release the CTM
    // points at, not keyed by protocol version on the CTM.
    let release = ctm
        .currentRelease()
        .call()
        .await
        .context("ctm.currentRelease() call failed")?;
    ensure_nonzero(release, "ctm.currentRelease()")?;
    let verifier = crate::common::abi::ICTMReleaseAbi::new(release, p.clone())
        .verifier()
        .call()
        .await
        .context("release.verifier() call failed")?;
    ensure_nonzero(verifier, "release.verifier()")?;

    let code = p
        .get_code_at(verifier)
        .await
        .context("get_code(verifier) failed")?;
    anyhow::ensure!(!code.is_empty(), "verifier {verifier} has no code");

    let verifier_contract = ITestnetVerifier::new(verifier, p);
    match verifier_contract.isTestnetVerifier().call().await {
        Ok(is_testnet) => Ok(is_testnet),
        // Pre-v34 verifiers don't have the camelCase getter; testnet ones exported the flag as
        // the legacy IS_TESTNET_VERIFIER constant instead.
        Err(_) => match verifier_contract.IS_TESTNET_VERIFIER().call().await {
            Ok(is_testnet) => Ok(is_testnet),
            // Neither name answers — a pre-v34 production verifier.
            Err(_) => Ok(false),
        },
    }
}

#[cfg(test)]
mod tests {
    // Verify these symbols compile and resolve — actual calls require a live RPC.
    #[allow(unused_imports)]
    use super::{resolve_bytecodes_supplier, resolve_is_testnet_verifier};

    use super::single_zksync_os_ctm;
    use alloy::primitives::Address;

    #[test]
    fn discovery_takes_only_a_sole_zksync_os_ctm() {
        let bridgehub = Address::repeat_byte(0xb0);
        let (a, b) = (Address::repeat_byte(0x0a), Address::repeat_byte(0x0b));
        assert_eq!(single_zksync_os_ctm(bridgehub, &[a]).unwrap(), a);
        let none = single_zksync_os_ctm(bridgehub, &[])
            .unwrap_err()
            .to_string();
        assert!(none.starts_with("no ZKsync OS CTM"), "{none}");
        let two = single_zksync_os_ctm(bridgehub, &[a, b])
            .unwrap_err()
            .to_string();
        assert!(
            two.contains(&format!("{a:#x}, {b:#x}"))
                && two.contains("pass the CTM proxy explicitly"),
            "{two}"
        );
    }
}

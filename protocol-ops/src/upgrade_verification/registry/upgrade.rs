//! Verification of a registry-driven UPGRADE — the ordinary case: governance calls the domain
//! executors directly, one contiguous run of 1..3 legs in canonical order (`docs/ecosystem-upgrade-coordination.md`):
//!
//! 1. `CoreUpgradeExecutor.applyL1Upgrade(coreTransition)` — a Core-domain
//!    `ProxyUpgradeTransition`;
//! 2. `CTMUpgradeExecutor.applyInfrastructureUpgrade(infrastructureTransition)` — a CTM-domain
//!    `ProxyUpgradeTransition`;
//! 3. `CTMUpgradeExecutor.applyCTMUpgrade(transition)` — a `CTMTransition`.
//!
//! # The two questions, kept apart
//!
//! **What does this upgrade do?** is answered by REVIEWING THE OBJECTS, not by reconstructing
//! them from calldata. A `ProxyUpgradeTransition` pins one domain's proxy inventory; a
//! `CTMTransition` pins the release pair and derives the facet cuts and the L2 plan from it. This
//! module reads those objects live and holds each against [`construction`](super::construction)
//! — the reviewed creation code, run on the manifest the object itself serves, must land at the
//! object's address. That covers the object's WHOLE state, so it keeps covering it when someone
//! adds a derived field. Each inventory's domain is held against the domain its leg's executor
//! applies — an expectation fixed by the leg, never read from the object — and each row against
//! the live proxy of its slot ([`super::rows`]).
//!
//! **Does the signed transaction invoke the reviewed upgrade at the intended addresses, in the
//! intended order?** is answered by [`verify_upgrade_calls`]: each leg is re-encoded from the
//! reviewed executor and object and the run must appear EXACTLY ONCE, CONTIGUOUS, in canonical
//! order; every other call must reach none of the upgrade's authorities and is held to the
//! declared-calls rule ([`super::declared_calls`]). With no coordinator on
//! chain, this ordered bundle check is what keeps the core rows ahead of the CTM infrastructure
//! and the infrastructure ahead of the transition commit; the one governance execution keeps them
//! atomic. The legs' INTERNAL calls are NOT re-derived — the executors derive them on chain from
//! the same pinned objects, from audited code.
//!
//! Everything else this module does is the part the objects cannot answer for themselves: that
//! the executors the legs run through are the reviewed ones (their construction,
//! [`super::lifecycle`]; they set immutables, so no codehash identifies them) and bound to the
//! reviewed ecosystem — the CTM registered on the reviewed Bridgehub, the ProxyAdmins the ones
//! administering its proxies ([`super::ecosystem_binding`]) — that governance owns them with no
//! nomination outstanding and still holds the CTM's ValidatorTimelock, that the live state the
//! upgrade departs from is the state it claims, and that the ecosystem is READY for it (the L2
//! bytecodes published).

use std::collections::BTreeMap;

use alloy::primitives::{Address, B256, U256};
use alloy::providers::Provider;
use alloy::sol_types::{SolCall, SolValue};

use crate::common::external_actions::{ExternalAction, GOVERNANCE_PHASE};
use crate::common::governance_calls::GovernanceCall;
use crate::upgrade_verification::constants::{INTEROP_FEATURE, L1_ECOSYSTEM_CONTRACTS};
use crate::upgrade_verification::report::VerificationResult;

use super::construction::{expect_canonical_construction, ReviewedBuild};
use super::declared_calls::{judge_declared_calls, DerivedRun};
use super::ecosystem_binding::{bind_to_reviewed_ecosystem, EcosystemClaims};
use super::genesis::{judge_release_genesis, ReviewedGenesis};
use super::lifecycle::{
    verify_executor_owners, verify_lifecycle_construction, CoreExecutorReview, CtmExecutorReview,
    LifecycleBindings, LifecycleReview,
};
use super::member_construction::{MemberReview, ReviewedEnv};
use super::members::{
    verify_engine_and_l2_plan, verify_proxy_upgrade_engine, verify_release_members,
    DepartingMembers, DEFAULT_PROXY_UPGRADE_ENGINE, INTEROP_DA_EDGE_ENGINE,
};
use super::package::{LegKind, UpgradePackage};
use super::provenance::{expect_code_identity, expect_code_present, tolerate};
use super::rows::{
    classify_row, participating, verify_inventory, verify_inventory_construction, Inventory,
    InventoryReview, RowVerdict,
};
use super::shell::verify_shell_kept;
use super::views::{
    BridgehubView, BytecodesSupplierView, CTMReleaseView, CTMTransitionView,
    ChainRegistrationSenderView, CommittedUpgradeView, CtmView, L1MessageRootView,
    Ownable2StepView, ProxyAdminView, ProxyUpgradeRow, ProxyUpgradeTransitionView,
    VerifierProofModeView,
};
use super::{format_semver, render_derived_payloads};

/// Verify a registry-driven upgrade against the live L1 it targets.
///
/// Reads, in order: each leg's object (core, infrastructure, transition — the transition preceded
/// by the live genesis expectations); the executors' construction
/// ([`verify_lifecycle_construction`]), their binding to the reviewed ecosystem
/// ([`bind_to_reviewed_ecosystem`]) and their owners ([`verify_executor_owners`]); the CTM's and
/// the CTM-domain ProxyAdmin's owners, the CTM's pending owner and the ValidatorTimelock's owners
/// ([`verify_validator_timelock_owner`]) (CTM legs), the ecosystem ProxyAdmin's owner (core leg);
/// the CTM's version and release (transition leg); the inventories' slots and departures; the
/// transition's readiness and its system-proxy shell. The members' construction reads the sources
/// their recorded arguments are held against as it needs them ([`super::member_construction`]).
#[allow(clippy::too_many_arguments)]
pub(crate) async fn verify<P: Provider>(
    provider: &P,
    build: &ReviewedBuild,
    genesis: &ReviewedGenesis,
    package: &UpgradePackage,
    expected_governance_owner: Option<Address>,
    salts: &[B256],
    env: &ReviewedEnv,
    result: &mut VerificationResult,
) -> anyhow::Result<()> {
    // The set of addresses this run establishes as reviewed, for the calldata check below.
    let mut reviewed: BTreeMap<Address, String> = BTreeMap::new();
    // The CTM is the package's, held against the CTM executor's binding below.
    let members = MemberReview::new(
        &package.member_records,
        env,
        package.reported_ctm,
        package.reported_singletons.bridgehub,
    );

    result.print_info("== Package ==");
    if package.legs.is_empty() {
        result.report_error(
            "the package carries no executor leg: it upgrades nothing, and governance would sign a \
             bundle that applies no reviewed object",
        );
        return Ok(());
    }
    result.report_ok(&format!(
        "a registry-driven upgrade ({}) with {} executor leg(s), recovered from the calldata and \
         reconciled with the prepare summaries:",
        match &package.ctm_key {
            Some(key) => format!("CTM section [{key}]"),
            None => "no CTM section".to_string(),
        },
        package.legs.len()
    ));
    for leg in &package.legs {
        result.print_info(&format!(
            "    · call {}: {}({}) on {}",
            leg.index,
            leg.kind.entrypoint(),
            leg.object,
            leg.executor
        ));
    }

    // ── 1. The objects the legs apply, and the manifests their addresses commit to ──
    result.print_info("\n== Object provenance and construction ==");
    let core_rows = match package.leg(LegKind::Core) {
        Some(leg) => {
            verify_proxy_upgrade_transition(
                provider,
                build,
                result,
                &members,
                "the core transition",
                leg.object,
                Inventory::Ecosystem,
                salts,
                &mut reviewed,
            )
            .await?
        }
        None => {
            result.report_ok("no core leg: this upgrade upgrades no shared singletons");
            None
        }
    };
    let infrastructure_rows = match package.leg(LegKind::Infrastructure) {
        Some(leg) => {
            verify_proxy_upgrade_transition(
                provider,
                build,
                result,
                &members,
                "the CTM infrastructure transition",
                leg.object,
                Inventory::CtmDomain,
                salts,
                &mut reviewed,
            )
            .await?
        }
        None => {
            result.report_ok(
                "no CTM infrastructure leg: this upgrade swaps no CTM-domain implementation",
            );
            None
        }
    };
    let transition_edge = match package.leg(LegKind::Transition) {
        Some(leg) => {
            let mut genesis = genesis.clone();
            genesis
                .force_deployments
                .read_live(
                    provider,
                    env.bridgehub().map(|bridgehub| bridgehub.address),
                    expected_governance_owner,
                    "--expected-governance-owner",
                )
                .await;
            verify_transition(
                provider,
                build,
                ArrivingRelease::Installed(&genesis),
                result,
                &members,
                "the CTM transition",
                leg.object,
                salts,
                &mut reviewed,
            )
            .await?
        }
        None => {
            result.report_ok("no transition leg: this upgrade moves no chain version");
            None
        }
    };

    // ── 2. Authority: the executors the legs run through, and the owner they answer to ──
    result.print_info("\n== Bound authority ==");
    let core_executor = package.leg(LegKind::Core).map(|leg| leg.executor);
    let ctm_executor = package
        .legs
        .iter()
        .find(|leg| leg.kind.is_ctm())
        .map(|leg| leg.executor);
    if ctm_executor.is_some() {
        for (field, reported, what) in [
            (
                "chain_type_manager_proxy",
                package.reported_ctm,
                "the CTM this upgrade lands on",
            ),
            (
                "transparent_proxy_admin",
                package.reported_ctm_proxy_admin,
                "the CTM-domain ProxyAdmin every infrastructure row applies through",
            ),
        ] {
            if reported.is_none() {
                result.report_error(&format!(
                    "the package does not name `{field}`, so {what} cannot be held against \
                     anything the review fixes, nor can the CTM executor's binding to it"
                ));
            }
        }
    }
    let bindings = verify_lifecycle_construction(
        provider,
        build,
        result,
        &LifecycleReview {
            owner: expected_governance_owner,
            core_executor: core_executor.map(|address| CoreExecutorReview {
                address,
                proxy_admin: package.lifecycle.core_proxy_admin,
            }),
            ctm_executor: ctm_executor.map(|address| CtmExecutorReview {
                address,
                ctm: package.reported_ctm,
                ctm_proxy_admin: package.reported_ctm_proxy_admin,
            }),
            records: package.executor_records.clone(),
        },
        &mut reviewed,
    )
    .await?;
    bind_to_reviewed_ecosystem(
        provider,
        result,
        env.bridgehub(),
        &EcosystemClaims {
            reported_bridgehub: package.reported_singletons.bridgehub,
            ctms: bindings
                .ctm
                .into_iter()
                .chain(package.reported_ctm)
                .collect(),
            core_proxy_admin: bindings.core_proxy_admin,
            ctm_proxy_admin: bindings.ctm.zip(bindings.ctm_proxy_admin),
        },
    )
    .await;
    let executors: Vec<(&str, Address)> = core_executor
        .map(|address| ("the core executor", address))
        .into_iter()
        .chain(ctm_executor.map(|address| ("the CTM executor", address)))
        .collect();
    verify_executor_owners(
        provider,
        result,
        expected_governance_owner,
        "the reviewed governance",
        &executors,
    )
    .await;

    // The authority each domain must already HOLD. An upgrade hands nothing over — it executes on authority the previous edge established, so authority that has since
    // drifted is a finding now rather than a revert mid-bundle.
    if let Some(ctm_executor) = ctm_executor {
        if let (Some(ctm), Some(ctm_admin)) = (bindings.ctm, bindings.ctm_proxy_admin) {
            // An executor names its CTM only as an immutable, so the reviewer is told which CTM
            // the CTM legs land on rather than left to infer it.
            result.report_ok(&format!(
                "the CTM legs land on CTM {ctm}, under ProxyAdmin {ctm_admin}"
            ));
            expect_owned_by(
                provider,
                result,
                "the CTM",
                ctm,
                ctm_executor,
                "the CTM executor",
            )
            .await;
            expect_owned_by(
                provider,
                result,
                "the CTM-domain ProxyAdmin",
                ctm_admin,
                ctm_executor,
                "the CTM executor",
            )
            .await;
            match tolerate(
                CtmView::new(ctm, provider).pendingOwner().call().await,
                result,
                "the CTM's pending owner",
            ) {
                Some(pending) if pending.is_zero() => {
                    result.report_ok("the CTM has no pending owner")
                }
                Some(pending) => result.report_error(&format!(
                    "the CTM has a pending owner {pending}: a nomination is outstanding that \
                     could take the CTM out from under the executor this upgrade runs through"
                )),
                None => {}
            }
            if let Some(governance) = expected_governance_owner {
                verify_validator_timelock_owner(
                    provider,
                    result,
                    ctm,
                    (governance, "the reviewed governance"),
                    (&package.calls, &package.external_actions),
                )
                .await;
            }
        }
    }
    if let (Some(core_executor), Some(core_admin)) = (core_executor, bindings.core_proxy_admin) {
        expect_owned_by(
            provider,
            result,
            "the ecosystem ProxyAdmin",
            core_admin,
            core_executor,
            "the core executor",
        )
        .await;
    }

    // ── 3. The state the upgrade departs from ──
    result.print_info("\n== Departing state ==");
    let ctm = bindings.ctm.map(|ctm| CtmView::new(ctm, provider));
    if let Some(ctm) = &ctm {
        if let Some(edge) = &transition_edge {
            verify_transition_departure(result, ctm, edge).await;
        }
        if lands_the_v36_ctm(
            result,
            ctm,
            transition_edge.as_ref(),
            infrastructure_rows.as_deref(),
        )
        .await
        {
            let bridgehub = env.bridgehub().map(|bridgehub| bridgehub.address);
            if let Some(chains) = read_chain_versions(provider, result, bridgehub, ctm).await {
                judge_chains_below_v35(result, &chains);
            }
        }
    }
    if let Some(rows) = &infrastructure_rows {
        match bindings.ctm_proxy_admin {
            Some(domain_admin) => {
                let outcome = verify_inventory(
                    provider,
                    build,
                    result,
                    &InventoryReview {
                        inventory: Inventory::CtmDomain,
                        rows,
                        domain_admin,
                        anchor: bindings.ctm,
                        reported: package.reported_singletons,
                        reviewed_bridgehub: env.bridgehub(),
                    },
                )
                .await?;
                verify_inventory_construction(provider, build, result, &members, &outcome).await?;
            }
            None => result.report_error(
                "the CTM-domain ProxyAdmin is unknown (the CTM executor's CTM_PROXY_ADMIN could \
                 not be read), so the infrastructure rows cannot be held against live",
            ),
        }
    }
    if let Some(rows) = core_rows.as_ref().filter(|rows| participating(rows) > 0) {
        match bindings.core_proxy_admin {
            Some(domain_admin) => {
                let outcome = verify_inventory(
                    provider,
                    build,
                    result,
                    &InventoryReview {
                        inventory: Inventory::Ecosystem,
                        rows,
                        domain_admin,
                        anchor: env.bridgehub().map(|bridgehub| bridgehub.address),
                        reported: Default::default(),
                        reviewed_bridgehub: env.bridgehub(),
                    },
                )
                .await?;
                verify_inventory_construction(provider, build, result, &members, &outcome).await?;
            }
            None => result.report_error(
                "the ecosystem ProxyAdmin is unknown (the core executor's PROXY_ADMIN could not \
                 be read), so the ecosystem rows cannot be held against live",
            ),
        }
    }

    // The vault and asset router read the sender after the bundle. A sender row already at implNew
    // is a no-op: applyRows skips its initializer, so it cannot stand in for a completed flag migration.
    let core_rows = core_rows.as_deref();
    let swaps_root = swaps_member(core_rows, &L1_ECOSYSTEM_CONTRACTS, "L1MessageRoot");
    let swaps_reader = swaps_member(core_rows, &L1_ECOSYSTEM_CONTRACTS, "L1NativeTokenVault")
        || swaps_member(core_rows, &L1_ECOSYSTEM_CONTRACTS, "L1AssetRouter");
    let sender_row = member_row(
        core_rows,
        &L1_ECOSYSTEM_CONTRACTS,
        "ChainRegistrationSender",
    );
    let sender_migrates = match (sender_row, bindings.core_proxy_admin) {
        (Some(row), Some(admin)) => tolerate(
            ProxyAdminView::new(admin, provider)
                .getProxyImplementation(row.proxy)
                .call()
                .await,
            result,
            "the sender row's live implementation",
        )
        .is_some_and(|live_impl| classify_row(live_impl, row) == RowVerdict::Departs),
        _ => false,
    };
    let needs_live_sender = (swaps_reader || sender_row.is_some()) && !sender_migrates;
    if (sender_migrates && !swaps_root) || needs_live_sender {
        let reviewed_bridgehub = env.bridgehub().map(|bridgehub| bridgehub.address);
        if let Some(live_root) =
            verify_live_message_root(provider, result, reviewed_bridgehub).await
        {
            if needs_live_sender {
                verify_live_chain_feature_sender(provider, result, reviewed_bridgehub, live_root)
                    .await;
            }
        }
    }
    if let Some(root_row) = member_row(core_rows, &L1_ECOSYSTEM_CONTRACTS, "L1MessageRoot") {
        verify_root_leaves_no_v35_reader(provider, result, core_rows, root_row.proxy).await;
    }

    // ── 4. Readiness: what the CTM's commit requires that no object can assert ──
    result.print_info("\n== Readiness ==");
    match (package.leg(LegKind::Transition), &ctm) {
        (Some(leg), Some(ctm)) => {
            verify_bytecodes_published(
                provider,
                result,
                ctm,
                Publication {
                    object: leg.object,
                    label: "the transition",
                    required_by: "`ChainTypeManager.setNewVersionUpgradeFromTransition`",
                },
            )
            .await?
        }
        (Some(_), None) => result.report_error(
            "the CTM the transition leg lands on is unknown (the CTM executor's \
             CHAIN_TYPE_MANAGER could not be read), so the transition's L2 bytecodes cannot be \
             checked for publication",
        ),
        (None, _) => result.report_ok("no transition: no L2 bytecodes need to be published"),
    }

    // ── 5. The L2 proxy logic chains crossing the edge keep ──
    if let Some(edge) = &transition_edge {
        result.print_info("\n== L2 system-proxy shell ==");
        verify_shell_kept(provider, build.identity(), result, &edge.manifest).await;
    }

    // ── 6. The calldata governance will actually sign ──
    result.print_info("\n== Governance calldata ==");
    let authorities = upgrade_authorities(package, &bindings, &reviewed);
    let rollup_da_manager = match package.ctm_ownership_acceptance() {
        Some(_) => Some(members.ctm_rollup_da_manager(provider).await),
        None => None,
    };
    verify_upgrade_calls(package, &authorities, rollup_da_manager.as_ref(), result);

    members.report_unconsulted(result);

    // ── 7. The calls no leg describes ──
    if package.external_actions.is_empty() {
        result.report_ok(
            "the prepare declared no external actions: this upgrade is entirely described by its \
             legs",
        );
    } else {
        result.print_info(&format!(
            "  {} declared external action(s) — the calls no leg describes, for review:",
            package.external_actions.len()
        ));
        for action in &package.external_actions {
            result.print_info(&format!("    · {}", action.describe()));
        }
    }

    Ok(())
}

/// The CTM must be at the transition's departing version and on its departing release, or the
/// edge is refused on chain.
async fn verify_transition_departure<P: Provider>(
    result: &mut VerificationResult,
    ctm: &CtmView::CtmViewInstance<&P>,
    edge: &TransitionEdge,
) {
    let Some(live_version) = tolerate(
        ctm.protocolVersion().call().await,
        result,
        "the CTM's live protocol version",
    ) else {
        return;
    };
    if live_version == edge.old_version {
        result.report_ok(&format!(
            "the CTM is at the transition's departing version {}",
            format_semver(live_version)
        ));
    } else {
        result.report_error(&format!(
            "the CTM is at version {} but the transition departs from {}: the version edge is \
             refused on chain",
            format_semver(live_version),
            format_semver(edge.old_version)
        ));
    }
    result.report_ok(&format!(
        "the transition moves chains to {}",
        format_semver(edge.new_version)
    ));

    let Some(live_release) = tolerate(
        ctm.currentRelease().call().await,
        result,
        "the CTM's live currentRelease()",
    ) else {
        return;
    };
    if live_release == edge.manifest.fromRelease {
        result.report_ok(&format!(
            "the transition departs from the release the CTM is actually on ({live_release})"
        ));
    } else {
        result.report_error(&format!(
            "the transition departs from release {} but the CTM is on {live_release}: the \
             release edge is refused on chain, and the two describe different starting points",
            edge.manifest.fromRelease
        ));
    }
}

/// v0.35.0 and v0.36.0 in the packed encoding.
const V35: U256 = U256::from_limbs([35 << 32, 0, 0, 0]);
const V36: U256 = U256::from_limbs([36 << 32, 0, 0, 0]);

fn swaps_member(rows: Option<&[ProxyUpgradeRow]>, inventory: &[&str], member: &str) -> bool {
    member_row(rows, inventory, member).is_some()
}

fn member_row<'a>(
    rows: Option<&'a [ProxyUpgradeRow]>,
    inventory: &[&str],
    member: &str,
) -> Option<&'a ProxyUpgradeRow> {
    inventory
        .iter()
        .position(|name| *name == member)
        .and_then(|slot| rows?.get(slot))
        .filter(|row| !row.implNew.is_zero())
}

/// A sender row's initializer reads this getter, and a live sender can only have copied legacy
/// flags from a root that exposes it. The reviewed Bridgehub identifies that root.
async fn verify_live_message_root<P: Provider>(
    provider: &P,
    result: &mut VerificationResult,
    reviewed_bridgehub: Option<Address>,
) -> Option<Address> {
    let Some(bridgehub) = reviewed_bridgehub else {
        result.report_error(
            "the sender migration needs a reviewed Bridgehub to locate the message root",
        );
        return None;
    };
    let root = match BridgehubView::new(bridgehub, provider)
        .messageRoot()
        .call()
        .await
    {
        Ok(root) if !root.is_zero() => root,
        Ok(_) => {
            result.report_error(
                "the reviewed Bridgehub has no message root for the sender migration",
            );
            return None;
        }
        Err(error) => {
            result.report_error(&format!(
                "the reviewed Bridgehub's messageRoot() could not be read ({error})"
            ));
            return None;
        }
    };
    if let Err(error) = L1MessageRootView::new(root, provider)
        .__DEPRECATED_interopEnabled(U256::ZERO)
        .call()
        .await
    {
        result.report_error(&format!(
            "the live message root {root} does not answer __DEPRECATED_interopEnabled \
             required by the sender migration ({error}); upgrade it in the core leg first"
        ));
        return None;
    }
    Some(root)
}

/// The v0.35.0 vault, asset router and sender call the root's `isInteropEnabled`, which the
/// v0.36.0 root drops, so a leg that moves a v0.35.0 root must carry all three. A root that
/// answers the v0.36.0 getter is past that edge; one that can't be read counts as v0.35.0.
async fn verify_root_leaves_no_v35_reader<P: Provider>(
    provider: &P,
    result: &mut VerificationResult,
    core_rows: Option<&[ProxyUpgradeRow]>,
    root: Address,
) {
    let stranded: Vec<&str> = [
        "L1NativeTokenVault",
        "L1AssetRouter",
        "ChainRegistrationSender",
    ]
    .into_iter()
    .filter(|member| !swaps_member(core_rows, &L1_ECOSYSTEM_CONTRACTS, member))
    .collect();
    if stranded.is_empty() {
        return;
    }
    let live_root_is_v36 = L1MessageRootView::new(root, provider)
        .__DEPRECATED_interopEnabled(U256::ZERO)
        .call()
        .await
        .is_ok();
    if !live_root_is_v36 {
        result.report_error(&format!(
            "the core leg moves the v0.35.0 message root {root} without {}: their v0.35.0 \
             implementations call the root's isInteropEnabled, which the v0.36.0 root removes; \
             add their rows to the same leg",
            stranded.join(", ")
        ));
    }
}

/// Read the sender the reviewed Bridgehub actually points to, and show that its legacy interop
/// flags were carried over. The pre-v0.36.0 sender lacks the required getter and root binding.
async fn verify_live_chain_feature_sender<P: Provider>(
    provider: &P,
    result: &mut VerificationResult,
    reviewed_bridgehub: Option<Address>,
    live_root: Address,
) {
    let Some(bridgehub) = reviewed_bridgehub else {
        result.report_error(
            "the chain feature readers need a reviewed Bridgehub to locate their sender",
        );
        return;
    };
    let bridgehub_view = BridgehubView::new(bridgehub, provider);
    let sender = match bridgehub_view.chainRegistrationSender().call().await {
        Ok(sender) if !sender.is_zero() => sender,
        Ok(_) => {
            result.report_error(
                "the reviewed Bridgehub has no ChainRegistrationSender for the new readers",
            );
            return;
        }
        Err(error) => {
            result.report_error(&format!(
                "the reviewed Bridgehub's ChainRegistrationSender could not be read ({error})"
            ));
            return;
        }
    };
    let sender_view = ChainRegistrationSenderView::new(sender, provider);
    if let Err(error) = sender_view
        .isChainFeatureEnabled(U256::ZERO, INTEROP_FEATURE)
        .call()
        .await
    {
        result.report_error(&format!(
            "the reviewed Bridgehub's sender {sender} does not answer isChainFeatureEnabled \
             required by the new readers ({error}); migrate it in the core leg first"
        ));
        return;
    }
    let bound_bridgehub = match sender_view.BRIDGE_HUB().call().await {
        Ok(bound) => bound,
        Err(error) => {
            result.report_error(&format!(
                "the sender {sender} does not answer BRIDGE_HUB() ({error})"
            ));
            return;
        }
    };
    if bound_bridgehub != bridgehub {
        result.report_error(&format!(
            "the sender {sender} is bound to Bridgehub {bound_bridgehub}, not the reviewed {bridgehub}"
        ));
        return;
    }
    match sender_view.MESSAGE_ROOT().call().await {
        Ok(bound) if bound == live_root => {}
        Ok(bound) => {
            result.report_error(&format!(
                "the sender {sender} is bound to MessageRoot {bound}, not the reviewed Bridgehub's {live_root}"
            ));
            return;
        }
        Err(error) => {
            result.report_error(&format!(
                "the sender {sender} does not answer MESSAGE_ROOT() ({error}); migrate it in the core leg first"
            ));
            return;
        }
    }
    let chain_ids = match bridgehub_view.getAllZKChainChainIDs().call().await {
        Ok(ids) => ids,
        Err(error) => {
            result.report_error(&format!(
                "the reviewed Bridgehub's chains cannot be enumerated for the sender migration ({error})"
            ));
            return;
        }
    };
    let mut valid = true;
    for chain_id in chain_ids {
        let legacy = match L1MessageRootView::new(live_root, provider)
            .__DEPRECATED_interopEnabled(chain_id)
            .call()
            .await
        {
            Ok(enabled) => enabled,
            Err(error) => {
                result.report_error(&format!(
                    "chain {chain_id}: the live message root's old interop flag could not be read ({error})"
                ));
                valid = false;
                continue;
            }
        };
        if legacy {
            match sender_view
                .isChainFeatureEnabled(chain_id, INTEROP_FEATURE)
                .call()
                .await
            {
                Ok(true) => {}
                Ok(false) => {
                    result.report_error(&format!(
                        "chain {chain_id}: the old interop flag was not copied into sender {sender}"
                    ));
                    valid = false;
                }
                Err(error) => {
                    result.report_error(&format!(
                        "chain {chain_id}: the sender's interop feature could not be read ({error})"
                    ));
                    valid = false;
                }
            }
        }
    }
    if valid {
        result.report_ok(&format!(
            "the reviewed Bridgehub's sender {sender} answers the feature getter, is bound to its message root, and preserves old interop flags"
        ));
    }
}

/// Whether the package installs a v0.36.0 CTM implementation on a CTM still below v0.36.0: through
/// the transition onto v0.36.0, or through an infrastructure row swapping the CTM proxy, which a
/// package can carry without a transition. Past v0.36.0 there is nothing left to prevent. An
/// unreadable CTM version (reported) counts as below it.
async fn lands_the_v36_ctm<P: Provider>(
    result: &mut VerificationResult,
    ctm: &CtmView::CtmViewInstance<&P>,
    transition_edge: Option<&TransitionEdge>,
    infrastructure_rows: Option<&[ProxyUpgradeRow]>,
) -> bool {
    if transition_edge.is_some_and(|edge| edge.old_version < V36 && edge.new_version >= V36) {
        return true;
    }
    let swaps_the_ctm = infrastructure_rows.is_some_and(|rows| {
        rows.iter()
            .any(|row| row.proxy == *ctm.address() && !row.implNew.is_zero())
    });
    if !swaps_the_ctm {
        return false;
    }
    tolerate(
        ctm.protocolVersion().call().await,
        result,
        "the CTM's live protocol version",
    )
    .is_none_or(|version| version < V36)
}

/// One chain the Bridgehub registers on the CTM.
#[derive(Debug)]
struct ChainVersion {
    chain_id: U256,
    /// `None` when its CTM or its version could not be read (already reported).
    protocol_version: Option<U256>,
}

/// Every chain the reviewed Bridgehub registers on `ctm`, with the protocol version the CTM
/// reports for it. `None` (reported) when the chains cannot be enumerated. A chain whose CTM or
/// version cannot be read is an error, because it cannot be shown to be at v0.35.0 or later.
async fn read_chain_versions<P: Provider>(
    provider: &P,
    result: &mut VerificationResult,
    bridgehub: Option<Address>,
    ctm: &CtmView::CtmViewInstance<&P>,
) -> Option<Vec<ChainVersion>> {
    let not_enumerable = |result: &mut VerificationResult, e: &dyn std::fmt::Display| {
        result.report_error(&format!(
            "the chains on the CTM cannot be enumerated ({e}), so none of them can be shown to be \
             at v0.35.0 or later"
        ));
    };
    let Some(bridgehub) = bridgehub.map(|bridgehub| BridgehubView::new(bridgehub, provider)) else {
        not_enumerable(result, &"there is no reviewed Bridgehub");
        return None;
    };
    let chain_ids = match bridgehub.getAllZKChainChainIDs().call().await {
        Ok(ids) => ids,
        Err(e) => {
            not_enumerable(result, &e);
            return None;
        }
    };
    let mut chains = Vec::new();
    for chain_id in chain_ids {
        let protocol_version = match bridgehub.chainTypeManager(chain_id).call().await {
            Ok(chain_ctm) if chain_ctm != *ctm.address() => continue,
            Ok(_) => match ctm.getProtocolVersion(chain_id).call().await {
                Ok(version) => Some(version),
                Err(e) => {
                    result.report_error(&format!(
                        "chain {chain_id}: the CTM could not read its protocol version ({e}), so \
                         it cannot be shown to be at v0.35.0 or later"
                    ));
                    None
                }
            },
            Err(e) => {
                result.report_error(&format!(
                    "chain {chain_id}: its CTM could not be read ({e}), so it cannot be shown to \
                     be at v0.35.0 or later"
                ));
                None
            }
        };
        chains.push(ChainVersion {
            chain_id,
            protocol_version,
        });
    }
    Some(chains)
}

/// Reports an error for every chain below v0.35.0. The v0.36.0 CTM no longer serves the
/// `upgradeCutHash` and `protocolVersionVerifier` views such a chain's upgrade reads, so once
/// it lands the chain has no upgrade path. Each one has to be moved to v0.35.0 before the edge
/// executes.
fn judge_chains_below_v35(result: &mut VerificationResult, chains: &[ChainVersion]) {
    let mut cleared = 0usize;
    for chain in chains {
        match chain.protocol_version {
            Some(version) if version < V35 => result.report_error(&format!(
                "chain {} is at {}: once the v0.36.0 CTM lands it has no upgrade path, so move it \
                 to v0.35.0 before this upgrade executes",
                chain.chain_id,
                format_semver(version)
            )),
            Some(_) => cleared += 1,
            None => {}
        }
    }
    if cleared == chains.len() {
        result.report_ok(&format!(
            "all {} chain(s) on the CTM are at v0.35.0 or later",
            chains.len()
        ));
    }
}

/// Every address the upgrade's calls may legitimately reach only through its legs, each with the
/// role a reviewer reads it under: the objects this run established, the executors, the objects
/// the legs apply, the CTM and both domains' ProxyAdmins (bound and reported).
///
/// The run of legs is the complete list of what the upgrade needs from these; a call to any of
/// them outside it is authority the review never saw, so [`verify_upgrade_calls`] refuses it
/// whether the package declares it or not.
fn upgrade_authorities(
    package: &UpgradePackage,
    bindings: &LifecycleBindings,
    reviewed: &BTreeMap<Address, String>,
) -> BTreeMap<Address, String> {
    let mut authorities = reviewed.clone();
    let mut note = |addr: Option<Address>, what: &str| {
        if let Some(addr) = addr.filter(|a| !a.is_zero()) {
            authorities.entry(addr).or_insert_with(|| what.to_string());
        }
    };
    for leg in &package.legs {
        note(
            Some(leg.executor),
            if leg.kind.is_ctm() {
                "the CTM executor"
            } else {
                "the core executor"
            },
        );
        note(Some(leg.object), "an object a leg applies");
    }
    note(package.lifecycle.core_executor, "the core executor");
    note(package.reported_ctm_executor, "the CTM executor");
    note(bindings.ctm, "the CTM the CTM executor is bound to");
    note(package.reported_ctm, "the CTM the package names");
    note(
        bindings.ctm_proxy_admin,
        "the CTM-domain ProxyAdmin the CTM executor is bound to",
    );
    note(
        package.reported_ctm_proxy_admin,
        "the CTM-domain ProxyAdmin the package names",
    );
    note(
        bindings.core_proxy_admin,
        "the ecosystem ProxyAdmin the core executor is bound to",
    );
    note(
        package.lifecycle.core_proxy_admin,
        "the ecosystem ProxyAdmin the package names",
    );
    authorities
}

/// THE question about the signed transaction.
///
/// Governance signs the legs: each is re-ENCODED here from the reviewed executor and object (the
/// prepare summaries, which the loader reconciled with the calldata) and the expected run —
/// core, then CTM infrastructure, then CTM transition, each only when present — must appear in
/// the bundle EXACTLY ONCE as ONE CONTIGUOUS run. A run out of canonical order, interrupted by
/// another call, or naming another executor or object is an ERROR: with no coordinator, the order
/// the bundle states IS the order the domains apply in.
///
/// Every other call is held to two rules. A call reaching any of `authorities` — the executors,
/// the objects, the CTM, either ProxyAdmin — is an ERROR whether declared or not: the run is the
/// complete list of what the upgrade needs from them. The one exception is the CTM executor's
/// `forward([acceptOwnership()])` of the CTM's RollupDAManager, `rollup_da_manager` (with where
/// it was established), which is then judged as a declared call. Every remaining call is held to
/// the declared-calls rule ([`judge_declared_calls`]).
pub(super) fn verify_upgrade_calls(
    package: &UpgradePackage,
    authorities: &BTreeMap<Address, String>,
    rollup_da_manager: Option<&Result<(Address, String), String>>,
    result: &mut VerificationResult,
) {
    let calls = &package.calls;
    let expected: Vec<(LegKind, GovernanceCall)> = LegKind::CANONICAL_ORDER
        .into_iter()
        .filter_map(|kind| {
            let object = package.reported_object(kind)?;
            let executor = package.reported_executor(kind)?;
            Some((
                kind,
                GovernanceCall {
                    target: executor,
                    value: U256::ZERO,
                    data: kind.encode(object),
                },
            ))
        })
        .collect();

    if expected.len() != package.legs.len() {
        result.report_error(&format!(
            "the bundle carries {} executor leg(s) but the package reports the object and executor \
             of {}: a leg the summaries do not account for cannot be re-encoded from reviewed \
             values",
            package.legs.len(),
            expected.len()
        ));
    }

    // ── the run of legs ──
    let matches = |call: &GovernanceCall, expected: &GovernanceCall| {
        call.target == expected.target && call.value == expected.value && call.data == expected.data
    };
    let runs: Vec<usize> = if expected.is_empty() {
        Vec::new()
    } else {
        calls
            .windows(expected.len())
            .enumerate()
            .filter(|(_, window)| {
                window
                    .iter()
                    .zip(&expected)
                    .all(|(call, (_, expected))| matches(call, expected))
            })
            .map(|(at, _)| at)
            .collect()
    };
    match runs.as_slice() {
        [at] => {
            result.report_ok(&format!(
                "the bundle carries the {} reviewed leg(s) as one contiguous run in canonical \
                 order (core -> CTM infrastructure -> CTM transition), at calls {at}..{} of {}",
                expected.len(),
                at + expected.len(),
                calls.len()
            ));
            for (kind, call) in &expected {
                result.print_info(&format!(
                    "    · {} on {} (authority: the executor's owner, governance)",
                    kind.entrypoint(),
                    call.target
                ));
            }
        }
        [] => report_broken_run(package, expected.len(), result),
        many => result.report_error(&format!(
            "the bundle carries the reviewed run of legs {} times (at calls {many:?}): the second \
             application is not a bundle the merge produces",
            many.len()
        )),
    }

    // ── every other call ──
    let leg_indices: Vec<usize> = package.legs.iter().map(|leg| leg.index).collect();
    let run_start = package.legs.iter().map(|leg| leg.index).min();
    let mut others: Vec<(usize, &GovernanceCall)> = Vec::new();
    let acceptance = package.ctm_ownership_acceptance();
    for (index, call) in calls.iter().enumerate() {
        if leg_indices.contains(&index) {
            continue;
        }
        if let Some(accept) = acceptance.filter(|accept| accept.index == index) {
            match rollup_da_manager {
                Some(Ok((manager, _))) if *manager == accept.target => {
                    result.report_ok(&format!(
                        "call {index} has the CTM executor ({}) accept the CTM's RollupDAManager \
                         {manager}",
                        accept.executor
                    ));
                    others.push((index, call));
                }
                Some(Ok((manager, source))) => result.report_error(&format!(
                    "call {index} has the CTM executor ({}) accept ownership of {}, which is not \
                     the CTM's RollupDAManager {manager} ({source}): the RollupDAManager is the \
                     one contract the executor may take outside the run of legs",
                    accept.executor, accept.target
                )),
                Some(Err(why)) => result.report_error(&format!(
                    "call {index} has the CTM executor ({}) accept ownership of {}, but the CTM's \
                     RollupDAManager is unknown ({why}), so it cannot be held against it",
                    accept.executor, accept.target
                )),
                None => result.report_error(&format!(
                    "call {index} has the CTM executor ({}) accept ownership of {}, but no \
                     RollupDAManager was established to hold it against",
                    accept.executor, accept.target
                )),
            }
            continue;
        }
        match authorities.get(&call.target) {
            Some(what) => result.report_error(&format!(
                "call {index} reaches {what} ({}) with selector 0x{} outside the run of legs: the \
                 upgrade's authorities take exactly its legs, so an extra call to one — a \
                 nomination, a `forward`, a second application — is authority the review never \
                 saw, whether or not the package declares it",
                call.target,
                alloy::hex::encode(call.data.get(..4).unwrap_or_default())
            )),
            None => others.push((index, call)),
        }
    }
    let run_end = package.legs.iter().map(|leg| leg.index + 1).max();
    judge_declared_calls(
        &others,
        &package.external_actions,
        &DerivedRun {
            at: run_start.zip(run_end).map(|(start, end)| start..end),
            name: "the legs",
            member: "a leg of this upgrade",
            declared: false,
        },
        result,
    );
}

/// Names why the expected run is not in the bundle: the legs out of canonical order, the legs
/// not contiguous, or a leg whose re-encoding the bundle does not carry.
fn report_broken_run(package: &UpgradePackage, expected: usize, result: &mut VerificationResult) {
    let legs = &package.legs;
    if expected == 0 {
        result.report_error(
            "the package reports no leg object, so there is no reviewed run to hold the bundle \
             against",
        );
        return;
    }
    if legs.windows(2).any(|pair| pair[0].kind > pair[1].kind) {
        let order: Vec<&str> = legs.iter().map(|leg| leg.kind.entrypoint()).collect();
        result.report_error(&format!(
            "swapped order: the bundle runs its legs as {} — the canonical order is core -> CTM \
             infrastructure -> CTM transition, so a domain would apply before the one it depends \
             on",
            order.join(" -> ")
        ));
        return;
    }
    if let Some(pair) = legs
        .windows(2)
        .find(|pair| pair[1].index != pair[0].index + 1)
    {
        result.report_error(&format!(
            "the legs are not one contiguous run: call(s) {}..{} sit between {} (call {}) and {} \
             (call {}), so another instruction would execute between two domains' legs",
            pair[0].index + 1,
            pair[1].index,
            pair[0].kind.entrypoint(),
            pair[0].index,
            pair[1].kind.entrypoint(),
            pair[1].index
        ));
        return;
    }
    result.report_error(&format!(
        "the bundle's {} call(s) do not contain the {expected} reviewed leg(s), re-encoded from \
         the reviewed executors and objects, as one run: governance would sign a bundle the \
         reviewed upgrade does not describe",
        package.calls.len()
    ));
}

/// The transition as the departing-state check reads it: the manifest its address commits to, and
/// the version edge it serves — read off its two releases at construction, so no manifest field.
pub(super) struct TransitionEdge {
    pub(super) manifest: super::views::TransitionManifest,
    pub(super) old_version: U256,
    pub(super) new_version: U256,
}

/// How [`verify_transition`] treats the releases a transition names.
#[derive(Clone, Copy)]
pub(super) enum ArrivingRelease<'a> {
    /// The package deployed the arriving release: its construction and its genesis (against the
    /// reviewed one) are verified, and the departing release is identified against the commit.
    Installed(&'a ReviewedGenesis),
    /// Both releases already exist — possibly built by an earlier commit — and the caller judges
    /// them by identity with live objects (a replacement's continuation release), so they are only
    /// required to hold code.
    Existing,
}

/// The transition's provenance, construction and derived payload; `label` names it in the
/// report.
#[allow(clippy::too_many_arguments)]
pub(super) async fn verify_transition<P: Provider>(
    provider: &P,
    build: &ReviewedBuild,
    arriving: ArrivingRelease<'_>,
    result: &mut VerificationResult,
    members: &MemberReview<'_>,
    label: &str,
    transition: Address,
    salts: &[B256],
    reviewed: &mut BTreeMap<Address, String>,
) -> anyhow::Result<Option<TransitionEdge>> {
    expect_code_identity(
        provider,
        build,
        result,
        label,
        transition,
        &["CTMTransition"],
    )
    .await?;
    let view = CTMTransitionView::new(transition, provider);
    let manifest = match view.getManifest().call().await {
        Ok(m) => m,
        Err(e) => {
            result.report_error(&format!(
                "{label} at {transition} does not answer `getManifest()` ({e}): its construction \
                 cannot be verified"
            ));
            return Ok(None);
        }
    };
    if expect_canonical_construction(
        build,
        result,
        label,
        transition,
        "CTMTransition",
        &manifest.abi_encode(),
        salts,
    ) {
        reviewed.insert(transition, label.to_string());
    }

    match arriving {
        ArrivingRelease::Installed(genesis) => {
            // The arriving release is a member the transition NAMES, so its own construction is
            // verified separately — the transition's address commits to the release's ADDRESS,
            // not to its state.
            let departing =
                DepartingMembers::of_release(provider, result, manifest.fromRelease).await;
            verify_release(
                provider,
                build,
                genesis,
                result,
                members,
                "the release the transition installs",
                manifest.newRelease,
                salts,
                &departing,
                reviewed,
            )
            .await?;
            expect_code_identity(
                provider,
                build,
                result,
                "the release the transition departs from",
                manifest.fromRelease,
                &["CTMRelease"],
            )
            .await?;
        }
        ArrivingRelease::Existing => {
            for (what, release) in [
                ("the release the transition lands on", manifest.newRelease),
                (
                    "the release the transition departs from",
                    manifest.fromRelease,
                ),
            ] {
                if expect_code_present(provider, result, what, release).await? {
                    result.print_info(&format!("  {what}: the existing release {release}"));
                }
            }
        }
    }
    judge_proof_mode_kept(
        result,
        release_proof_mode(provider, manifest.fromRelease).await,
        release_proof_mode(provider, manifest.newRelease).await,
    );
    let engine = verify_engine_and_l2_plan(
        provider,
        build,
        result,
        members,
        label,
        manifest.chainUpgradeEngine,
        &manifest.l2Plan,
    )
    .await?;

    render_facet_cuts(&view, result, transition).await;
    render_derived_payloads(provider, result, transition).await;
    let Some(old_version) = tolerate(
        view.oldProtocolVersion().call().await,
        result,
        "the transition's oldProtocolVersion()",
    ) else {
        return Ok(None);
    };
    let Some(new_version) = tolerate(
        view.newProtocolVersion().call().await,
        result,
        "the transition's newProtocolVersion()",
    ) else {
        return Ok(None);
    };
    if let Some(engine) = engine {
        judge_edge_engine(result, old_version, new_version, engine);
    }
    Ok(Some(TransitionEdge {
        manifest,
        old_version,
        new_version,
    }))
}

/// `ProtocolVersionFeatures.ADMIN_CHECKS_INTEROP_DA_AFTER_CUTS`: the first minor version whose
/// AdminFacet checks an interop chain's DA validator pair after every cut.
const ADMIN_CHECKS_INTEROP_DA_AFTER_CUTS: u64 = 36;

/// The minor component of a packed protocol version (`major << 64 | minor << 32 | patch`).
fn minor_of(packed: U256) -> u64 {
    let minor: U256 = (packed >> 32) & U256::from(u32::MAX);
    minor.to::<u64>()
}

/// An edge from below [`ADMIN_CHECKS_INTEROP_DA_AFTER_CUTS`] to it or past it must pin
/// [`INTEROP_DA_EDGE_ENGINE`], which runs the check the departing AdminFacet does not, and no
/// other edge may pin it ({docs/interop-gating.md#publishing-da-requirement}). A replacement of
/// the edge's transition is held to the same engine.
pub(super) fn judge_edge_engine(
    result: &mut VerificationResult,
    old_version: U256,
    new_version: U256,
    engine: &str,
) {
    let enters = minor_of(old_version) < ADMIN_CHECKS_INTEROP_DA_AFTER_CUTS
        && minor_of(new_version) >= ADMIN_CHECKS_INTEROP_DA_AFTER_CUTS;
    match (enters, engine == INTEROP_DA_EDGE_ENGINE) {
        (true, true) => result.report_ok(&format!(
            "the transition pins {INTEROP_DA_EDGE_ENGINE}, which checks an interop chain's DA \
             pair after the cut, as the departing AdminFacet does not"
        )),
        (true, false) => result.report_error(&format!(
            "the transition pins {engine}, but an edge into v0.{ADMIN_CHECKS_INTEROP_DA_AFTER_CUTS} \
             must pin {INTEROP_DA_EDGE_ENGINE} (`CTMUpgrade_v36` and `TransitionReplacement_v36` \
             deploy it): the \
             departing AdminFacet does not check an interop chain's DA pair after the cut, so a \
             chain could cross onto a pair its RollupDAManager does not allow"
        )),
        (false, true) => result.report_error(&format!(
            "the transition pins {INTEROP_DA_EDGE_ENGINE}, which only an edge into \
             v0.{ADMIN_CHECKS_INTEROP_DA_AFTER_CUTS} runs: this edge's departing AdminFacet checks \
             an interop chain's DA pair after the cut itself"
        )),
        (false, false) => {}
    }
}

/// `ZKSYNC_OS_MULTI_PROOF_VERIFICATION_TYPE` (`Config.sol`): what a multi-proof verifier with no
/// proof system disabled reports from `getProofMode(0)`.
const MULTI_PROOF_VERIFICATION_TYPE: u64 = 5;

/// The proof mode the verifier `release` names reports from `getProofMode(0)`, the read
/// `BaseZkSyncUpgrade._setVerifier` makes on a chain that holds the second-proof requirement.
async fn release_proof_mode<P: Provider>(provider: &P, release: Address) -> Result<U256, String> {
    let verifier = CTMReleaseView::new(release, provider)
        .verifier()
        .call()
        .await
        .map_err(|e| format!("release {release} does not answer `verifier()` ({e})"))?;
    VerifierProofModeView::new(verifier, provider)
        .getProofMode(0)
        .call()
        .await
        .map_err(|e| format!("verifier {verifier} does not answer `getProofMode(0)` ({e})"))
}

/// An edge must not take a multi-proof chain to a verifier without the second proof system.
/// A chain admin can lock a chain to multi-proof (`permanentlyRequireSecondProofSystem`, which
/// governance requires before enabling interop), only while its verifier is multi-proof, and from
/// then on the chain refuses any other verifier on upgrade (`NotMultiProofMode`). Nothing on L1
/// stops a release from shipping a single-proof verifier, so every chain locked on the departing
/// release would be unable to cross the edge. The rule needs no chain scan: a chain can only
/// hold the lock on a multi-proof verifier, so keeping the proof mode across every edge keeps it
/// for every locked chain.
pub(super) fn judge_proof_mode_kept(
    result: &mut VerificationResult,
    departing: Result<U256, String>,
    arriving: Result<U256, String>,
) {
    let multi = U256::from(MULTI_PROOF_VERIFICATION_TYPE);
    match (departing, arriving) {
        (Ok(from), Ok(to)) if from == multi && to != multi => result.report_error(&format!(
            "the transition moves from a multi-proof verifier to one reporting proof mode {to}: a \
             chain that holds the second-proof requirement refuses that verifier on upgrade \
             (`NotMultiProofMode`), so no such chain could cross this edge"
        )),
        (Ok(from), Ok(_)) if from == multi => result.report_ok(
            "the transition keeps the multi-proof verification its departing release runs",
        ),
        (Ok(from), Ok(_)) => result.print_info(&format!(
            "  the departing release's verifier reports proof mode {from}: no chain on it can hold \
             the second-proof requirement"
        )),
        (Ok(from), Err(e)) if from == multi => result.report_error(&format!(
            "the departing release runs multi-proof verification, but the arriving release's proof \
             mode cannot be read: {e}. A chain that holds the second-proof requirement makes this \
             read on upgrade, so it could not cross this edge"
        )),
        (Ok(_), Err(e)) => result.report_warn(&format!(
            "the arriving release's proof mode cannot be read: {e}"
        )),
        (Err(e), _) => result.report_warn(&format!(
            "the departing release's proof mode cannot be read: {e}. Whether chains that hold the \
             second-proof requirement can cross this edge is not checked"
        )),
    }
}

/// A release's provenance and construction, re-derived from the manifest it serves, the members it
/// names, its genesis against the reviewed one, and its own `validate()`.
#[allow(clippy::too_many_arguments)]
pub(super) async fn verify_release<P: Provider>(
    provider: &P,
    build: &ReviewedBuild,
    genesis: &ReviewedGenesis,
    result: &mut VerificationResult,
    members: &MemberReview<'_>,
    label: &str,
    release: Address,
    salts: &[B256],
    departing: &DepartingMembers,
    reviewed: &mut BTreeMap<Address, String>,
) -> anyhow::Result<()> {
    expect_code_identity(provider, build, result, label, release, &["CTMRelease"]).await?;
    let view = CTMReleaseView::new(release, provider);
    let manifest = match view.getManifest().call().await {
        Ok(m) => m,
        Err(e) => {
            result.report_error(&format!(
                "{label} at {release} does not answer `getManifest()` ({e}): its construction \
                 cannot be verified"
            ));
            return Ok(());
        }
    };
    if expect_canonical_construction(
        build,
        result,
        label,
        release,
        "CTMRelease",
        &manifest.abi_encode(),
        salts,
    ) {
        reviewed.insert(release, label.to_string());
    }
    result.print_info(&format!(
        "  release manifest: protocolVersion {}, diamondInit {}, verifier {}, genesisUpgrade {}, \
         {} facet row(s), {} L2 bytecode slot(s)",
        format_semver(manifest.protocolVersion),
        manifest.diamondInit,
        manifest.verifier,
        manifest.genesisUpgrade,
        manifest.genesisFacets.len(),
        manifest.l2BytecodeInfos.len()
    ));
    for (i, row) in manifest.genesisFacets.iter().enumerate() {
        result.print_info(&format!(
            "    facet {i}: {} (freezable: {})",
            row.facet, row.isFreezable
        ));
    }
    verify_release_members(
        provider, build, result, members, label, &manifest, departing,
    )
    .await?;
    judge_release_genesis(result, label, &manifest, genesis);
    judge_release_validity(
        result,
        label,
        release,
        view.validate().call().await.map(|_| ()),
    );
    Ok(())
}

/// The release's own `validate()`, called before the vote. It is state-independent and runs on
/// chain when a transition is built over the release and when the CTM installs it, so a revert here is the release failing every one of them.
fn judge_release_validity(
    result: &mut VerificationResult,
    label: &str,
    release: Address,
    outcome: Result<(), alloy::contract::Error>,
) {
    use super::views::CTMReleaseView::CTMReleaseViewErrors;
    let Err(error) = outcome else {
        result.report_ok(&format!(
            "{label}: `validate()` passes — its members hold code, every facet describes \
             selectors and no selector is routed twice"
        ));
        return;
    };
    // A node may report a revert without data with no `data` field at all.
    let revert = error.as_revert_data().or_else(|| {
        error
            .to_string()
            .contains("revert")
            .then(alloy::primitives::Bytes::new)
    });
    let why = match revert {
        Some(data) if data.is_empty() => {
            "it reverts without data: a facet does not answer `selectors()`".to_string()
        }
        Some(data) => match error.as_decoded_interface_error::<CTMReleaseViewErrors>() {
            Some(CTMReleaseViewErrors::RegistryTargetHasNoCode(e)) => format!(
                "`RegistryTargetHasNoCode({})`: its diamondInit, genesisUpgrade, verifier or a \
                 facet has no code",
                e.target
            ),
            Some(CTMReleaseViewErrors::RegistryEmptySelectors(e)) => format!(
                "`RegistryEmptySelectors({})`: that facet describes no selectors, an empty cut \
                 every chain's diamond rejects",
                e.facet
            ),
            Some(CTMReleaseViewErrors::RegistryDuplicateSelector(e)) => format!(
                "`RegistryDuplicateSelector({})`: two facets route the same selector",
                e.selector
            ),
            None => format!("it reverts with 0x{}", alloy::hex::encode(&data)),
        },
        None => format!("it could not be called ({error})"),
    };
    result.report_error(&format!(
        "{label} at {release} fails its own `validate()` — {why}. The CTM runs it when it installs \
         the release, so governance's execution would revert"
    ));
}

/// A `ProxyUpgradeTransition`'s provenance and construction (the manifest its address commits to,
/// `proxyUpgradeEngine` included), the engine it pins held to its role
/// ([`verify_proxy_upgrade_engine`]), and its domain held against `expected` — the domain of the
/// leg that applies it (the core leg's executor applies only Core, the infrastructure leg's only
/// CTM), fixed by the caller and never read from the object.
///
/// Reads, in order: the object's code, its `getManifest()`, then the engine's code (and whatever
/// its construction check reads; nothing for the default engine, which takes no arguments).
/// Returns the whole enum-indexed inventory it pins, for [`verify_inventory`], or `None` when it
/// cannot be read or belongs to another domain (both reported).
#[allow(clippy::too_many_arguments)]
pub(super) async fn verify_proxy_upgrade_transition<P: Provider>(
    provider: &P,
    build: &ReviewedBuild,
    result: &mut VerificationResult,
    members: &MemberReview<'_>,
    label: &str,
    transition: Address,
    expected: Inventory,
    salts: &[B256],
    reviewed: &mut BTreeMap<Address, String>,
) -> anyhow::Result<Option<Vec<ProxyUpgradeRow>>> {
    expect_code_identity(
        provider,
        build,
        result,
        label,
        transition,
        &["ProxyUpgradeTransition"],
    )
    .await?;
    let view = ProxyUpgradeTransitionView::new(transition, provider);
    let manifest = match view.getManifest().call().await {
        Ok(m) => m,
        Err(e) => {
            result.report_error(&format!(
                "{label} at {transition} does not answer `getManifest()` ({e}): its construction \
                 cannot be verified"
            ));
            return Ok(None);
        }
    };
    if expect_canonical_construction(
        build,
        result,
        label,
        transition,
        "ProxyUpgradeTransition",
        &manifest.abi_encode(),
        salts,
    ) {
        reviewed.insert(transition, label.to_string());
    }
    // The engine the executor delegatecalls to apply the rows runs with the executor's whole
    // authority, so it is held to its role like a transition's engine.
    let engine = verify_proxy_upgrade_engine(
        provider,
        build,
        result,
        members,
        label,
        manifest.proxyUpgradeEngine,
    )
    .await?;
    if manifest.domain != expected.domain_tag() {
        result.report_error(&format!(
            "{label} at {transition} is a {}-domain object, but its leg applies {}-domain rows: \
             the executor refuses it (`ProxyUpgradeDomainMismatch`), and its inventory is not \
             indexed by the enum this leg's rows are",
            Inventory::domain_name(manifest.domain),
            Inventory::domain_name(expected.domain_tag())
        ));
        return Ok(None);
    }
    // With no rows, only an engine with hooks of its own does anything.
    if participating(&manifest.proxyUpgrades) == 0
        && engine.is_none_or(|name| name == DEFAULT_PROXY_UPGRADE_ENGINE)
    {
        result.report_error(&format!(
            "{label} at {transition} upgrades nothing: no slot of its inventory has a nonzero \
             `implNew` and its engine is not a reviewed engine with hooks of its own; omit the leg \
             instead"
        ));
    }
    result.print_info(&format!(
        "  {label}: a {}-domain inventory of {} slot(s), {} participating",
        Inventory::domain_name(manifest.domain),
        manifest.proxyUpgrades.len(),
        participating(&manifest.proxyUpgrades)
    ));
    Ok(Some(manifest.proxyUpgrades))
}

/// An object serving `l2Plan()` whose factory dependencies must be published before the call that
/// commits it.
pub(super) struct Publication<'a> {
    pub(super) object: Address,
    /// The object, as the report names it.
    pub(super) label: &'a str,
    /// The call that refuses an unpublished dependency.
    pub(super) required_by: &'a str,
}

/// Every bytecode the object's L2 transaction depends on must ALREADY be published on the CTM's
/// supplier: `required_by` refuses it otherwise, and an unpublished dependency would fail the
/// committed edge on every chain's L2 leg rather than on L1.
///
/// This is a READINESS check and nothing more — it says the upgrade can execute, never that any
/// value is safe.
pub(super) async fn verify_bytecodes_published<P: Provider>(
    provider: &P,
    result: &mut VerificationResult,
    ctm: &super::views::CtmView::CtmViewInstance<&P>,
    publication: Publication<'_>,
) -> anyhow::Result<()> {
    let Publication {
        object,
        label,
        required_by,
    } = publication;
    let Some(supplier_addr) = tolerate(
        ctm.L1_BYTECODES_SUPPLIER().call().await,
        result,
        "the CTM's L1_BYTECODES_SUPPLIER",
    ) else {
        return Ok(());
    };
    let Ok(plan) = CommittedUpgradeView::new(object, provider)
        .l2Plan()
        .call()
        .await
    else {
        result.report_error(&format!(
            "{label} at {object} does not answer `l2Plan()`, so its factory dependencies cannot \
             be checked for publication"
        ));
        return Ok(());
    };
    if plan.factoryDepHashes.is_empty() {
        result.report_ok(&format!(
            "{label}'s L2 plan depends on no factory bytecodes"
        ));
        return Ok(());
    }

    let supplier = BytecodesSupplierView::new(supplier_addr, provider);
    let mut blocks = Vec::with_capacity(plan.factoryDepHashes.len());
    for hash in &plan.factoryDepHashes {
        let hash: B256 = (*hash).into();
        let block = tolerate(
            supplier.evmPublishingBlock(hash).call().await,
            result,
            &format!("the supplier's publication block for {hash}"),
        );
        blocks.push((hash, block));
    }
    judge_bytecode_publication(result, supplier_addr, &blocks, required_by);
    Ok(())
}

/// The publication verdict over `(hash, publishing block)` pairs; an unreadable block (`None`) was
/// already reported when read. `required_by` names the call that refuses an unpublished one.
pub(super) fn judge_bytecode_publication(
    result: &mut VerificationResult,
    supplier: Address,
    publication: &[(B256, Option<U256>)],
    required_by: &str,
) {
    let mut unpublished = 0usize;
    for (hash, block) in publication {
        if block.is_some_and(|block| block.is_zero()) {
            unpublished += 1;
            result.report_error(&format!(
                "the L2 bytecode {hash} is NOT published on supplier {supplier}: {required_by} \
                 refuses it (`L2BytecodeNotPublished`)"
            ));
        }
    }
    if unpublished == 0 {
        result.report_ok(&format!(
            "all {} L2 factory dependencies are published on supplier {supplier}",
            publication.len()
        ));
    }
}

/// An `Ownable` whose owner the review fixes.
pub(super) async fn expect_owned_by<P: Provider>(
    provider: &P,
    result: &mut VerificationResult,
    label: &str,
    subject: Address,
    expected: Address,
    expected_label: &str,
) {
    // `ProxyAdminView` is used for its `owner()` getter alone; the subject is an Ownable, not
    // necessarily a ProxyAdmin.
    let Some(owner) = tolerate(
        ProxyAdminView::new(subject, provider).owner().call().await,
        result,
        &format!("{label}'s owner"),
    ) else {
        return;
    };
    if owner == expected {
        result.report_ok(&format!(
            "{label} is owned by {expected_label} ({expected})"
        ));
    } else {
        result.report_error(&format!(
            "{label} is owned by {owner}, not by {expected_label} ({expected}): this upgrade \
             executes on authority that has drifted since the last edge"
        ));
    }
}

/// The CTM's ValidatorTimelock (`validatorTimelockPostV29()`, a `MultisigCommitter` on a fresh CTM)
/// stays with governance across every edge: its owner decides who commits, proves and executes
/// the CTM's chains' batches, and no edge hands it to an executor. It must be owned by the
/// reviewed governance with no nomination outstanding — or have nominated it, with the bundle
/// carrying governance's declared `acceptOwnership()` on it (the merge's normalization when the
/// prepare's ownership pre-step nominated governance). A timelock held by the account that owns a
/// legacy `Governance.sol` governance is a WARN, as at the merge-base: the same principals control
/// it, without governance's timelock in front of them (an `ecosystem init` deployment hands it to
/// `owner_address`, which owns its `Governance`). A nomination of the owner itself moves nothing.
///
/// Of what the bundle does to the timelock this checks only the `acceptOwnership()`, which reverts
/// the whole bundle unless governance is nominated; the state the bundle leaves is checked after a
/// replay ([`super::applied`]).
///
/// `governance` is the reviewed governance and how the report names it; `bundle` the calls
/// governance signs and the package's declared external actions.
///
/// Reads, in order: the CTM's `validatorTimelockPostV29()`, the timelock's `owner()` and
/// `pendingOwner()`, then — only for a timelock neither governance holds nor accepts — governance's
/// `owner()` ([`governance_controller`]).
pub(super) async fn verify_validator_timelock_owner<P: Provider>(
    provider: &P,
    result: &mut VerificationResult,
    ctm: Address,
    (governance, governance_label): (Address, &str),
    (calls, declared): (&[GovernanceCall], &[ExternalAction]),
) {
    let Some(timelock) = tolerate(
        CtmView::new(ctm, provider)
            .validatorTimelockPostV29()
            .call()
            .await,
        result,
        "the CTM's validatorTimelockPostV29()",
    ) else {
        return;
    };
    if timelock.is_zero() {
        result.report_error(
            "the CTM names no ValidatorTimelock (validatorTimelockPostV29() is the zero address): \
             who commits its chains' batches cannot be held against governance",
        );
        return;
    }
    let view = Ownable2StepView::new(timelock, provider);
    let owner = tolerate(
        view.owner().call().await,
        result,
        "the ValidatorTimelock's owner",
    );
    let pending = tolerate(
        view.pendingOwner().call().await,
        result,
        "the ValidatorTimelock's pending owner",
    );
    let (Some(owner), Some(pending)) = (owner, pending) else {
        return;
    };
    let accept = GovernanceCall {
        target: timelock,
        value: U256::ZERO,
        data: Ownable2StepView::acceptOwnershipCall {}.abi_encode(),
    };
    let carried = calls.iter().any(|call| {
        call.target == accept.target && call.value == accept.value && call.data == accept.data
    });
    let accepted = carried
        && declared
            .iter()
            .any(|action| action.phase == GOVERNANCE_PHASE && action.is_call(&accept));
    let label = format!("the ValidatorTimelock {timelock}");
    if carried && pending != governance {
        result.report_error(&format!(
            "the bundle carries `acceptOwnership()` on {label}, but its pending owner is \
             {pending}, not {governance_label} ({governance}): the call reverts, and with it the \
             whole bundle"
        ));
    }
    let outstanding = !pending.is_zero() && pending != owner && pending != governance;
    if owner == governance {
        if outstanding {
            result.report_error(&format!(
                "{label} is owned by {governance_label} but has a pending owner {pending}: a \
                 nomination is outstanding that could take the timelock, and with it who commits \
                 the CTM's chains' batches, from governance"
            ));
        } else {
            result.report_ok(&format!(
                "{label} is owned by {governance_label} ({governance}) with no nomination \
                 outstanding"
            ));
        }
    } else if pending == governance && accepted {
        result.report_ok(&format!(
            "{label} is owned by {owner} and has nominated {governance_label} ({governance}); the \
             bundle carries governance's declared `acceptOwnership()` on it"
        ));
    } else if governance_controller(provider, governance).await == Some(owner) {
        if outstanding {
            result.report_error(&format!(
                "{label} is owned by {owner}, the owner of {governance_label} ({governance}), but \
                 has a pending owner {pending}: a nomination is outstanding that could take the \
                 timelock, and with it who commits the CTM's chains' batches, from both"
            ));
        } else {
            result.report_warn(&format!(
                "{label} is owned by {owner}, which owns {governance_label} ({governance}) rather \
                 than being it: the same principals control who commits the CTM's chains' \
                 batches, but without governance's timelock in front of them. Expected on a \
                 legacy `Governance.sol` ecosystem (`ecosystem init` hands the timelock to \
                 `owner_address`)"
            ));
        }
    } else if pending == governance {
        result.report_error(&format!(
            "{label} is owned by {owner} and has nominated {governance_label} ({governance}), but \
             the bundle carries no declared `acceptOwnership()` on it: the timelock would stay \
             with {owner}"
        ));
    } else {
        result.report_error(&format!(
            "{label} is owned by {owner} (pending owner {pending}), not by {governance_label} \
             ({governance}): who commits the CTM's chains' batches would answer to someone other \
             than the governance this package is reviewed for"
        ));
    }
}

/// The account that owns `governance`: a legacy `Governance.sol`'s `owner()`. `None` where
/// governance answers no owner — a ProtocolUpgradeHandler is not `Ownable` — or the zero address;
/// neither is a finding, so nothing is reported.
pub(super) async fn governance_controller<P: Provider>(
    provider: &P,
    governance: Address,
) -> Option<Address> {
    match Ownable2StepView::new(governance, provider)
        .owner()
        .call()
        .await
    {
        Ok(owner) if !owner.is_zero() => Some(owner),
        _ => None,
    }
}

/// Renders the facet cuts the transition DERIVED at construction, so a reviewer can read the
/// routing every chain will apply rather than trust a count.
async fn render_facet_cuts<P: Provider>(
    view: &CTMTransitionView::CTMTransitionViewInstance<&P>,
    result: &mut VerificationResult,
    transition: Address,
) {
    let Ok(cuts) = view.facetCuts().call().await else {
        result.report_error(&format!(
            "the transition at {transition} does not answer `facetCuts()`: the routing every \
             chain applies cannot be shown, so a reviewer cannot check it"
        ));
        return;
    };
    result.print_info(&format!("  derived facet cuts: {} row(s)", cuts.len()));
    for cut in cuts.iter() {
        result.print_info(&format!(
            "    {} facet {} (freezable: {}, {} selector(s))",
            match cut.action {
                0 => "Add",
                1 => "Replace",
                2 => "Remove",
                _ => "UNKNOWN action on",
            },
            cut.facet,
            cut.isFreezable,
            cut.selectors.len()
        ));
    }
}

/// Holds a value the package REPORTS against the one that actually executes.
///
/// An ERROR rather than a note: the reported field is what a human reads out of the package, and
/// the object or calldata is what executes. A disagreement means the reviewer reviewed a different
/// object from the one governance would drive.
pub(super) fn cross_check(
    result: &mut VerificationResult,
    field: &str,
    reported: Option<Address>,
    actual: Option<Address>,
    what: &str,
) {
    match (reported, actual) {
        (Some(reported), Some(actual)) if reported == actual => result.report_ok(&format!(
            "the package's reported {field} is {what} that executes"
        )),
        (Some(reported), Some(actual)) => result.report_error(&format!(
            "the package reports {field} {reported} but what executes names {actual} as {what}: \
             the summary a reviewer reads describes a different object from the executing one"
        )),
        (Some(reported), None) => result.report_error(&format!(
            "the package reports {field} {reported} but what executes carries no {what} at all"
        )),
        (None, Some(actual)) => result.report_warn(&format!(
            "the package does not report {field}, so {what} ({actual}) is known only from what \
             executes"
        )),
        (None, None) => {}
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloy::primitives::Bytes;
    use alloy::providers::ProviderBuilder;
    use alloy::transports::mock::Asserter;

    use super::super::construction::canonical_create2_address;
    use super::super::package::{recover_legs, LifecycleInputs};
    use super::super::provenance::CodeIdentity;
    use super::super::views::{
        CTMUpgradeExecutorView, L1AssetRouterView, ProxyUpgradeTransitionManifest,
    };
    use crate::upgrade_verification::constants::{
        CTM_CONTRACTS, L1_ECOSYSTEM_CONTRACTS, PROXY_UPGRADE_DOMAIN_CORE, PROXY_UPGRADE_DOMAIN_CTM,
    };

    const CORE_EXECUTOR: Address = Address::repeat_byte(0xE0);
    const CTM_EXECUTOR: Address = Address::repeat_byte(0xE7);
    const CORE_TRANSITION: Address = Address::repeat_byte(0xEE);
    const INFRASTRUCTURE: Address = Address::repeat_byte(0x1F);
    const TRANSITION: Address = Address::repeat_byte(0xCC);
    const CTM: Address = Address::repeat_byte(0xC7);
    const CTM_ADMIN: Address = Address::repeat_byte(0xA7);
    const ECO_ADMIN: Address = Address::repeat_byte(0xA0);
    const PUH: Address = Address::repeat_byte(0x07);
    const STRANGER: Address = Address::repeat_byte(0x99);

    fn judge_modes(
        departing: Result<u64, &str>,
        arriving: Result<u64, &str>,
    ) -> VerificationResult {
        let mut result = VerificationResult::default();
        judge_proof_mode_kept(
            &mut result,
            departing.map(U256::from).map_err(str::to_string),
            arriving.map(U256::from).map_err(str::to_string),
        );
        result
    }

    /// OZ L-05: a chain locked to multi-proof refuses any other verifier on upgrade, so an edge
    /// that drops the proof mode would strand it.
    #[test]
    fn an_edge_from_multi_proof_to_single_proof_fails() {
        let single = 2; // ZKSYNC_OS_PLONK_VERIFICATION_TYPE
        let result = judge_modes(Ok(MULTI_PROOF_VERIFICATION_TYPE), Ok(single));
        assert_eq!(result.errors, 1);
        assert!(result.has_error("NotMultiProofMode"));
    }

    #[test]
    fn an_edge_keeping_multi_proof_passes() {
        let result = judge_modes(
            Ok(MULTI_PROOF_VERIFICATION_TYPE),
            Ok(MULTI_PROOF_VERIFICATION_TYPE),
        );
        assert_eq!((result.errors, result.warnings), (0, 0));
    }

    /// No chain on a single-proof release can hold the lock, so its successor is unconstrained.
    #[test]
    fn an_edge_from_single_proof_is_unconstrained() {
        assert_eq!(judge_modes(Ok(2), Ok(2)).errors, 0);
        assert_eq!(
            judge_modes(Ok(2), Ok(MULTI_PROOF_VERIFICATION_TYPE)).errors,
            0
        );
    }

    /// A locked chain reads the arriving verifier's proof mode on upgrade, so an unreadable one
    /// after a multi-proof departure fails; elsewhere it is only a warning.
    #[test]
    fn an_unreadable_proof_mode_fails_only_after_multi_proof() {
        let after_multi = judge_modes(Ok(MULTI_PROOF_VERIFICATION_TYPE), Err("no getProofMode"));
        assert_eq!(after_multi.errors, 1);
        let after_single = judge_modes(Ok(2), Err("no getProofMode"));
        assert_eq!((after_single.errors, after_single.warnings), (0, 1));
        let unknown_departure = judge_modes(Err("no getProofMode"), Ok(2));
        assert_eq!(
            (unknown_departure.errors, unknown_departure.warnings),
            (0, 1)
        );
    }

    fn version(minor: u64, patch: u64) -> U256 {
        U256::from((minor << 32) | patch)
    }

    fn judge_engine(old: U256, new: U256, engine: &str) -> VerificationResult {
        let mut result = VerificationResult::default();
        judge_edge_engine(&mut result, old, new, engine);
        result
    }

    /// The departing AdminFacet does not check an interop chain's DA pair after the cut, so only
    /// the edge's engine can refuse a chain on a pair its RollupDAManager does not allow.
    #[test]
    fn an_edge_into_the_admin_check_needs_its_engine() {
        let (old, new) = (version(35, 2), version(36, 0));
        let result = judge_engine(old, new, "DefaultUpgrade");
        assert_eq!(result.errors, 1);
        assert!(result.has_error(INTEROP_DA_EDGE_ENGINE));
        assert_eq!(judge_engine(old, new, INTEROP_DA_EDGE_ENGINE).errors, 0);
        // An edge skipping the version enters it too.
        assert_eq!(
            judge_engine(old, version(37, 0), "DefaultUpgrade").errors,
            1
        );
    }

    #[test]
    fn edges_past_the_admin_check_run_the_default_engine() {
        for (old, new) in [
            (version(36, 0), version(36, 1)),
            (version(36, 1), version(37, 0)),
            (version(35, 1), version(35, 2)),
        ] {
            assert_eq!(judge_engine(old, new, "DefaultUpgrade").errors, 0);
            let result = judge_engine(old, new, INTEROP_DA_EDGE_ENGINE);
            assert_eq!(result.errors, 1);
            assert!(result.has_error("only an edge into"));
        }
    }

    /// The edge the rule names is where the version scripts switch engines.
    #[test]
    fn the_edge_engine_rule_starts_where_the_scripts_do() {
        const FEATURES: &str = include_str!(
            "../../../../l1-contracts/deploy-scripts/utils/ProtocolVersionFeatures.sol"
        );
        assert!(FEATURES.contains(&format!(
            "uint32 internal constant ADMIN_CHECKS_INTEROP_DA_AFTER_CUTS = \
             {ADMIN_CHECKS_INTEROP_DA_AFTER_CUTS};"
        )));
        assert_eq!(minor_of(U256::from((1u128 << 64) | (36 << 32) | 5)), 36);
    }

    fn leg_call(kind: LegKind, executor: Address, object: Address) -> GovernanceCall {
        GovernanceCall {
            target: executor,
            value: U256::ZERO,
            data: kind.encode(object),
        }
    }

    fn core() -> GovernanceCall {
        leg_call(LegKind::Core, CORE_EXECUTOR, CORE_TRANSITION)
    }

    fn infrastructure() -> GovernanceCall {
        leg_call(LegKind::Infrastructure, CTM_EXECUTOR, INFRASTRUCTURE)
    }

    fn transition() -> GovernanceCall {
        leg_call(LegKind::Transition, CTM_EXECUTOR, TRANSITION)
    }

    fn wiring(byte: u8) -> GovernanceCall {
        GovernanceCall {
            target: PUH,
            value: U256::ZERO,
            data: vec![0x99, 0x88, 0x77, byte],
        }
    }

    fn declared(calls: &[GovernanceCall]) -> Vec<ExternalAction> {
        calls
            .iter()
            .map(|call| ExternalAction::governance("an external action", "governance", call))
            .collect()
    }

    /// A package as the loader would hand it over for `calls`, with every summary field naming
    /// exactly the legs `calls` carries. Built directly rather than loaded, so the order and
    /// contiguity rules the LOADER does not judge can be driven here.
    fn package(
        calls: Vec<GovernanceCall>,
        external_actions: Vec<ExternalAction>,
    ) -> UpgradePackage {
        let legs = recover_legs(&calls).expect("well-formed legs");
        let reported = |kind: LegKind| {
            legs.iter()
                .find(|leg| leg.kind == kind)
                .map(|leg| leg.object)
        };
        UpgradePackage {
            ctm_key: Some("zksync_os".to_string()),
            reported_core_transition: reported(LegKind::Core),
            reported_infrastructure_transition: reported(LegKind::Infrastructure),
            reported_ctm_transition: reported(LegKind::Transition),
            reported_ctm_executor: Some(CTM_EXECUTOR),
            reported_ctm: Some(CTM),
            reported_ctm_proxy_admin: Some(CTM_ADMIN),
            reported_singletons: Default::default(),
            external_actions,
            create2_salts: Vec::new(),
            lifecycle: LifecycleInputs {
                core_executor: Some(CORE_EXECUTOR),
                core_proxy_admin: Some(ECO_ADMIN),
            },
            force_deployments_data: None,
            executor_records: Default::default(),
            member_records: Default::default(),
            legs,
            calls,
        }
    }

    /// The authorities as `upgrade_authorities` collects them for these synthetic addresses.
    fn authorities(package: &UpgradePackage) -> BTreeMap<Address, String> {
        upgrade_authorities(
            package,
            &LifecycleBindings {
                core_proxy_admin: Some(ECO_ADMIN),
                ctm: Some(CTM),
                ctm_proxy_admin: Some(CTM_ADMIN),
            },
            &BTreeMap::new(),
        )
    }

    fn judge(package: &UpgradePackage) -> VerificationResult {
        let mut result = VerificationResult::default();
        verify_upgrade_calls(package, &authorities(package), None, &mut result);
        result
    }

    /// The canonical run — every non-empty subsequence of core -> infrastructure -> transition —
    /// passes, alone in the bundle.
    #[test]
    fn every_canonical_run_passes() {
        let all = [core(), infrastructure(), transition()];
        for mask in 1u8..8 {
            let calls: Vec<GovernanceCall> = all
                .iter()
                .enumerate()
                .filter(|(i, _)| mask & (1 << i) != 0)
                .map(|(_, call)| call.clone())
                .collect();
            let result = judge(&package(calls, Vec::new()));
            assert_eq!(
                (result.errors, result.warnings),
                (0, 0),
                "subsequence {mask:03b}"
            );
        }
    }

    /// Q5 swapped order: the transition committed before the infrastructure it may need.
    #[test]
    fn a_swapped_order_fails() {
        for calls in [
            vec![transition(), infrastructure()],
            vec![infrastructure(), core()],
            vec![core(), transition(), infrastructure()],
        ] {
            let result = judge(&package(calls, Vec::new()));
            assert!(
                result.has_error("swapped order"),
                "{:?}",
                result.error_messages
            );
            assert_eq!(result.errors, 1);
        }
    }

    /// Q5 a leg not contiguous: another instruction between two domains' legs fails even when it
    /// is a declared external action outside the authorities.
    #[test]
    fn a_run_interrupted_by_another_call_fails() {
        let extra = wiring(0x01);
        let result = judge(&package(
            vec![core(), extra.clone(), transition()],
            declared(std::slice::from_ref(&extra)),
        ));
        assert!(
            result.has_error("not one contiguous run"),
            "{:?}",
            result.error_messages
        );
        assert_eq!(result.errors, 1);
    }

    /// The merger's extras precede the run and a CTM prepare's declared actions follow it; each,
    /// declared in emission order, rides along.
    #[test]
    fn declared_external_actions_around_the_run_ride_along() {
        let before = wiring(0x01);
        let after = wiring(0x02);
        let result = judge(&package(
            vec![before.clone(), core(), transition(), after.clone()],
            declared(&[before, after]),
        ));
        assert_eq!((result.errors, result.warnings), (0, 0));
    }

    /// A call nobody declared rides along with a perfectly good run: it fails the run.
    #[test]
    fn an_undeclared_call_fails() {
        let result = judge(&package(vec![core(), wiring(0x01)], Vec::new()));
        assert!(
            result.has_error("neither a leg of this upgrade nor a declared"),
            "{:?}",
            result.error_messages
        );
        assert_eq!(result.errors, 1);
    }

    /// Multiplicity: a declaration accounts for exactly one call.
    #[test]
    fn a_declared_action_carried_twice_fails() {
        let extra = wiring(0x01);
        let result = judge(&package(
            vec![extra.clone(), extra.clone(), core()],
            declared(std::slice::from_ref(&extra)),
        ));
        assert!(
            result.has_error("more often than it is declared"),
            "{:?}",
            result.error_messages
        );
        assert_eq!(result.errors, 1);
    }

    /// A declaration the bundle never carries describes a call governance would not sign.
    #[test]
    fn a_declared_action_missing_from_the_bundle_fails() {
        let result = judge(&package(vec![core()], declared(&[wiring(0x01)])));
        assert!(
            result.has_error("never carries"),
            "{:?}",
            result.error_messages
        );
        assert_eq!(result.errors, 1);
    }

    /// Position: the declared actions in another order than declared are not the bundle the
    /// prepares emitted.
    #[test]
    fn declared_actions_out_of_their_declared_order_fail() {
        let (first, second) = (wiring(0x01), wiring(0x02));
        let result = judge(&package(
            vec![second.clone(), first.clone(), core()],
            declared(&[first, second]),
        ));
        assert!(
            result.has_error("out of their declared order"),
            "{:?}",
            result.error_messages
        );
        assert_eq!(result.errors, 1);
    }

    /// An `admin` declaration rides no governance bundle, so it does not account for a call in it.
    #[test]
    fn an_admin_declaration_does_not_account_for_a_bundle_call() {
        let extra = wiring(0x01);
        let mut admin = ExternalAction::governance("an admin hop", "governance", &extra);
        admin.phase = "admin".to_string();
        let result = judge(&package(vec![core(), extra], vec![admin]));
        assert!(result.has_error("neither a leg of this upgrade nor a declared"));
        assert_eq!(result.errors, 1);
    }

    /// Declaring a call does not launder it when it reaches one of the upgrade's authorities —
    /// a nomination on the CTM, a call into either ProxyAdmin or into an object.
    #[test]
    fn a_declared_call_to_an_authority_outside_the_run_fails() {
        let nominate = |target: Address| GovernanceCall {
            target,
            value: U256::ZERO,
            data: [vec![0xf2, 0xfd, 0xe3, 0x8b], STRANGER.into_word().to_vec()].concat(),
        };
        for target in [CTM, CTM_ADMIN, ECO_ADMIN, TRANSITION] {
            let extra = nominate(target);
            let result = judge(&package(
                vec![extra.clone(), transition()],
                declared(std::slice::from_ref(&extra)),
            ));
            assert!(
                result.has_error("outside the run of legs"),
                "{target}: {:?}",
                result.error_messages
            );
            // The authority call, and its now-unmatched declaration.
            assert_eq!(result.errors, 2, "{target}");
        }
    }

    /// The CTM executor's acceptance of the CTM's RollupDAManager passes as a declared call; of
    /// any other contract, or with the manager unknown, it fails.
    #[test]
    fn the_ctm_executor_accepts_only_the_rollup_da_manager() {
        use super::super::views::{CTMUpgradeExecutorView, ForwardedCall, Ownable2StepView};
        const MANAGER: Address = Address::repeat_byte(0xDA);
        let accept = |target: Address| GovernanceCall {
            target: CTM_EXECUTOR,
            value: U256::ZERO,
            data: CTMUpgradeExecutorView::forwardCall {
                _calls: vec![ForwardedCall {
                    target,
                    value: U256::ZERO,
                    data: Ownable2StepView::acceptOwnershipCall {}.abi_encode().into(),
                }],
            }
            .abi_encode(),
        };
        let judge_with =
            |call: GovernanceCall, manager: Option<Result<(Address, String), String>>| {
                let package = package(
                    vec![transition(), call.clone()],
                    declared(std::slice::from_ref(&call)),
                );
                let mut result = VerificationResult::default();
                verify_upgrade_calls(
                    &package,
                    &authorities(&package),
                    manager.as_ref(),
                    &mut result,
                );
                result
            };
        let known = || Some(Ok((MANAGER, "the env's rollup_da_manager".to_string())));

        let result = judge_with(accept(MANAGER), known());
        assert_eq!(
            (result.errors, result.warnings),
            (0, 0),
            "{:?}",
            result.error_messages
        );

        let result = judge_with(accept(STRANGER), known());
        assert!(
            result.has_error("which is not the CTM's RollupDAManager"),
            "{:?}",
            result.error_messages
        );

        let result = judge_with(
            accept(MANAGER),
            Some(Err("no chain on the CTM".to_string())),
        );
        assert!(
            result.has_error("RollupDAManager is unknown"),
            "{:?}",
            result.error_messages
        );

        // Undeclared, the acceptance is a call no declaration accounts for.
        let call = accept(MANAGER);
        let package = package(vec![transition(), call], Vec::new());
        let mut result = VerificationResult::default();
        verify_upgrade_calls(
            &package,
            &authorities(&package),
            known().as_ref(),
            &mut result,
        );
        assert!(
            result.has_error("neither a leg of this upgrade nor a declared"),
            "{:?}",
            result.error_messages
        );
    }

    /// The bundle applies another object than the reviewed one the summary names: the re-encoded
    /// run is not in the bundle. (The loader refuses this first; the verifier holds independently.)
    #[test]
    fn a_substituted_object_is_not_the_reviewed_run() {
        let mut pkg = package(vec![transition()], Vec::new());
        pkg.reported_ctm_transition = Some(STRANGER);
        let result = judge(&pkg);
        assert!(
            result.has_error("do not contain the 1 reviewed leg(s)"),
            "{:?}",
            result.error_messages
        );
    }

    /// A leg carrying value is not the call the merge derives, and the entrypoints are not
    /// payable. (The loader refuses this first; the verifier holds independently.)
    #[test]
    fn a_leg_carrying_value_is_not_the_reviewed_run() {
        let mut pkg = package(vec![core()], Vec::new());
        pkg.calls[0].value = U256::from(1);
        let result = judge(&pkg);
        assert!(
            result.has_error("do not contain the 1 reviewed leg(s)"),
            "{:?}",
            result.error_messages
        );
    }

    /// A leg whose executor the summaries do not name cannot be re-encoded from reviewed values:
    /// it is not silently left out of the expected run. (The loader refuses this first.)
    #[test]
    fn a_leg_the_summaries_do_not_account_for_fails() {
        let mut pkg = package(vec![core()], Vec::new());
        pkg.lifecycle.core_executor = None;
        let result = judge(&pkg);
        assert!(
            result.has_error("the summaries do not account for"),
            "{:?}",
            result.error_messages
        );
    }

    /// The re-encoding the verifier compares against is the executors' real ABI, transcribed
    /// independently of the `sol!` mirror both sides use.
    #[test]
    fn the_reencoded_legs_are_the_executors_calls() {
        let call = core();
        assert_eq!(&call.data[..4], &[0x60, 0x93, 0xa2, 0x59]);
        assert_eq!(&call.data[16..], CORE_TRANSITION.as_slice());
        assert_eq!(
            CTMUpgradeExecutorView::applyInfrastructureUpgradeCall::SELECTOR,
            [0x68, 0xe9, 0x89, 0x78]
        );
        assert_eq!(
            CTMUpgradeExecutorView::applyCTMUpgradeCall::SELECTOR,
            [0x7b, 0x1b, 0x71, 0x6a]
        );
    }

    #[test]
    fn a_reported_field_disagreeing_with_what_executes_is_an_error() {
        let mut result = VerificationResult::default();
        cross_check(
            &mut result,
            "ctm_transition_addr",
            Some(Address::repeat_byte(0x11)),
            Some(Address::repeat_byte(0x22)),
            "the transition",
        );
        assert!(result.has_error("describes a different object"));
        assert_eq!(result.errors, 1);
    }

    #[test]
    fn an_agreeing_report_passes_and_an_absent_one_warns() {
        let mut result = VerificationResult::default();
        let same = Address::repeat_byte(0x11);
        cross_check(&mut result, "f", Some(same), Some(same), "the transition");
        assert_eq!((result.errors, result.warnings), (0, 0));
        cross_check(&mut result, "f", None, Some(same), "the transition");
        assert_eq!(result.warnings, 1);
        cross_check(&mut result, "f", None, None, "the transition");
        assert_eq!(result.warnings, 1);
    }

    // ───────────────────────── the domain-tagged inventory object ─────────────────────────

    const SALT: B256 = B256::repeat_byte(0x5A);
    const TRANSITION_RUNTIME: &[u8] = b"the reviewed ProxyUpgradeTransition runtime";
    const ENGINE_RUNTIME: &[u8] = b"the reviewed DefaultProxyUpgradeEngine runtime";

    fn transition_code() -> Vec<u8> {
        b"reviewed creation code of ProxyUpgradeTransition".to_vec()
    }

    fn engine_code() -> Vec<u8> {
        b"reviewed creation code of DefaultProxyUpgradeEngine".to_vec()
    }

    /// Where the prepare deploys the default engine (no constructor arguments) under [`SALT`].
    fn engine() -> Address {
        canonical_create2_address(SALT, &engine_code(), &[])
    }

    /// The prepare's `[member_deployments]` record of [`engine`].
    fn engine_records() -> MemberDeployments {
        [(
            engine(),
            MemberDeploymentRecord {
                contract: "DefaultProxyUpgradeEngine".to_string(),
                create2_factory: DETERMINISTIC_CREATE2_FACTORY,
                create2_salt: SALT,
                constructor_args: Bytes::new(),
            },
        )]
        .into_iter()
        .collect()
    }

    /// The build artifacts of the transition object and the default engine.
    fn object_artifacts() -> Vec<super::super::construction::TestArtifact> {
        vec![
            (
                "ProxyUpgradeTransition.sol",
                "ProxyUpgradeTransition",
                transition_code(),
                TRANSITION_RUNTIME.to_vec(),
                Vec::new(),
            ),
            (
                "DefaultProxyUpgradeEngine.sol",
                "DefaultProxyUpgradeEngine",
                engine_code(),
                ENGINE_RUNTIME.to_vec(),
                Vec::new(),
            ),
        ]
    }

    fn reviewed_build() -> ReviewedBuild {
        ReviewedBuild::from_artifacts(
            CodeIdentity::empty()
                .with_contract("l1-contracts/ProxyUpgradeTransition", TRANSITION_RUNTIME),
            object_artifacts(),
        )
    }

    fn inert() -> ProxyUpgradeRow {
        ProxyUpgradeRow {
            proxy: Address::ZERO,
            expectedOldImpl: Address::ZERO,
            implNew: Address::ZERO,
            callInitializeUpgrade: false,
        }
    }

    /// A manifest of `domain` over an inventory of `slots` slots, the first one participating.
    fn manifest(domain: u8, slots: usize) -> ProxyUpgradeTransitionManifest {
        let mut rows = vec![inert(); slots];
        rows[0] = ProxyUpgradeRow {
            proxy: Address::repeat_byte(0x01),
            expectedOldImpl: Address::repeat_byte(0x02),
            implNew: Address::repeat_byte(0x03),
            callInitializeUpgrade: false,
        };
        ProxyUpgradeTransitionManifest {
            domain,
            proxyUpgrades: rows,
            proxyUpgradeEngine: engine(),
        }
    }

    /// Serves `manifest` from a genuinely constructed object, its engine running `engine_runtime`,
    /// and verifies it as `expected` with `records` as the package's member records.
    async fn verify_object_with(
        manifest: &ProxyUpgradeTransitionManifest,
        expected: Inventory,
        engine_runtime: &'static [u8],
        records: &MemberDeployments,
    ) -> (
        Option<Vec<ProxyUpgradeRow>>,
        VerificationResult,
        BTreeMap<Address, String>,
        Address,
    ) {
        let address = canonical_create2_address(SALT, &transition_code(), &manifest.abi_encode());
        let asserter = Asserter::new();
        asserter.push_success(&Bytes::from_static(TRANSITION_RUNTIME));
        asserter.push_success(&Bytes::from(manifest.abi_encode()));
        if !manifest.proxyUpgradeEngine.is_zero() {
            asserter.push_success(&Bytes::from_static(engine_runtime));
        }
        let provider = ProviderBuilder::new().connect_mocked_client(asserter.clone());
        let mut result = VerificationResult::default();
        let mut reviewed = BTreeMap::new();
        let env = ReviewedEnv::default();
        let rows = verify_proxy_upgrade_transition(
            &provider,
            &reviewed_build(),
            &mut result,
            &MemberReview::new(records, &env, None, None),
            "the object",
            address,
            expected,
            &[SALT],
            &mut reviewed,
        )
        .await
        .unwrap();
        assert!(asserter.read_q().is_empty());
        (rows, result, reviewed, address)
    }

    /// Serves `manifest` from a genuinely constructed object, its engine the reviewed default
    /// one, and verifies it as `expected` with the engine's record.
    async fn verify_object(
        manifest: &ProxyUpgradeTransitionManifest,
        expected: Inventory,
    ) -> (
        Option<Vec<ProxyUpgradeRow>>,
        VerificationResult,
        BTreeMap<Address, String>,
        Address,
    ) {
        verify_object_with(manifest, expected, ENGINE_RUNTIME, &engine_records()).await
    }

    /// A genuine object of the leg's domain: its construction re-derives (the constructor argument
    /// is `abi.encode(ProxyUpgradeTransitionManifest)`, domain included) and its whole inventory is
    /// handed to the slot checks.
    #[tokio::test]
    async fn an_object_of_the_legs_domain_verifies_and_yields_its_inventory() {
        for (domain, slots, expected) in [
            (
                PROXY_UPGRADE_DOMAIN_CORE,
                L1_ECOSYSTEM_CONTRACTS.len(),
                Inventory::Ecosystem,
            ),
            (
                PROXY_UPGRADE_DOMAIN_CTM,
                CTM_CONTRACTS.len(),
                Inventory::CtmDomain,
            ),
        ] {
            let manifest = manifest(domain, slots);
            let (rows, result, reviewed, address) = verify_object(&manifest, expected).await;
            assert_eq!((result.errors, result.warnings), (0, 0));
            assert_eq!(rows.map(|rows| rows.len()), Some(slots));
            assert!(reviewed.contains_key(&address));
        }
    }

    /// Q5 wrong domain: a CTM-domain object on the core leg (and the reverse) is refused against
    /// the domain the LEG fixes — never the one the object claims — and yields no inventory.
    #[tokio::test]
    async fn an_object_of_another_domain_fails() {
        for (domain, slots, expected) in [
            (
                PROXY_UPGRADE_DOMAIN_CTM,
                CTM_CONTRACTS.len(),
                Inventory::Ecosystem,
            ),
            (
                PROXY_UPGRADE_DOMAIN_CORE,
                L1_ECOSYSTEM_CONTRACTS.len(),
                Inventory::CtmDomain,
            ),
        ] {
            let (rows, result, _, _) = verify_object(&manifest(domain, slots), expected).await;
            assert!(
                result.has_error("ProxyUpgradeDomainMismatch"),
                "{:?}",
                result.error_messages
            );
            assert_eq!(result.errors, 1);
            assert!(rows.is_none());
        }
    }

    /// The constructor argument the address derivation feeds in is Solidity's
    /// `abi.encode(manifest)`: a dynamic struct, so an offset word, then the domain word.
    #[test]
    fn a_proxy_upgrade_manifest_encodes_as_solidity_abi_encode() {
        let encoded = manifest(PROXY_UPGRADE_DOMAIN_CTM, CTM_CONTRACTS.len()).abi_encode();
        assert_eq!(U256::from_be_slice(&encoded[..32]), U256::from(0x20));
        assert_eq!(
            U256::from_be_slice(&encoded[32..64]),
            U256::from(PROXY_UPGRADE_DOMAIN_CTM)
        );
    }

    /// objlib-24: a transition with no participating row that pins the default engine upgrades
    /// nothing. The review refuses it on either domain — which still hands the (inert) inventory on,
    /// which no row check reads.
    #[tokio::test]
    async fn an_empty_proxy_upgrade_transition_upgrades_nothing() {
        for (domain, slots, expected) in [
            (
                PROXY_UPGRADE_DOMAIN_CORE,
                L1_ECOSYSTEM_CONTRACTS.len(),
                Inventory::Ecosystem,
            ),
            (
                PROXY_UPGRADE_DOMAIN_CTM,
                CTM_CONTRACTS.len(),
                Inventory::CtmDomain,
            ),
        ] {
            let empty = ProxyUpgradeTransitionManifest {
                domain,
                proxyUpgrades: vec![inert(); slots],
                proxyUpgradeEngine: engine(),
            };
            let (rows, result, reviewed, address) = verify_object(&empty, expected).await;
            assert_eq!(result.errors, 1, "{:?}", result.error_messages);
            assert!(result.has_error("upgrades nothing"));
            assert_eq!(rows.map(|rows| rows.len()), Some(slots));
            assert!(
                reviewed.contains_key(&address),
                "its construction still verifies"
            );
        }
    }

    /// The mirror decodes a manifest as Solidity encodes it, POSITIONALLY: `(domain,
    /// proxyUpgrades, proxyUpgradeEngine)`, the engine the third head word of the struct.
    #[test]
    fn a_proxy_upgrade_manifest_decodes_with_its_engine() {
        use alloy::dyn_abi::DynSolValue;
        let row = |byte: u8| {
            DynSolValue::Tuple(vec![
                DynSolValue::Address(Address::repeat_byte(byte)),
                DynSolValue::Address(Address::repeat_byte(byte + 1)),
                DynSolValue::Address(Address::repeat_byte(byte + 2)),
                DynSolValue::Bool(true),
            ])
        };
        let solidity = DynSolValue::Tuple(vec![
            DynSolValue::Uint(U256::from(PROXY_UPGRADE_DOMAIN_CTM), 8),
            DynSolValue::Array(vec![row(0x10), row(0x20)]),
            DynSolValue::Address(engine()),
        ])
        .abi_encode();
        // offset, then the struct's heads: domain, the rows' offset, the engine.
        assert_eq!(&solidity[64 + 32 + 12..64 + 64], engine().as_slice());

        let decoded = ProxyUpgradeTransitionManifest::abi_decode(&solidity).unwrap();
        assert_eq!(decoded.domain, PROXY_UPGRADE_DOMAIN_CTM);
        assert_eq!(decoded.proxyUpgrades.len(), 2);
        assert_eq!(decoded.proxyUpgrades[1].implNew, Address::repeat_byte(0x22));
        assert_eq!(decoded.proxyUpgradeEngine, engine());
        assert_eq!(
            decoded.abi_encode(),
            solidity,
            "re-encodes as the address commits to"
        );
        let returned =
            ProxyUpgradeTransitionView::getManifestCall::abi_decode_returns(&solidity).unwrap();
        assert_eq!(returned.proxyUpgradeEngine, engine());
    }

    /// The engine is part of what the object's address commits to: the same rows under another
    /// engine are another object.
    #[test]
    fn the_engine_is_part_of_the_construction() {
        let mut other = manifest(PROXY_UPGRADE_DOMAIN_CORE, L1_ECOSYSTEM_CONTRACTS.len());
        let genuine = canonical_create2_address(SALT, &transition_code(), &other.abi_encode());
        other.proxyUpgradeEngine = STRANGER;
        assert_ne!(
            canonical_create2_address(SALT, &transition_code(), &other.abi_encode()),
            genuine
        );
    }

    /// An engine running code no reviewed engine is — it would run by delegatecall with the
    /// executor's whole authority — is a finding, as is a zero or an unrecorded one.
    #[tokio::test]
    async fn an_unknown_zero_or_unrecorded_engine_fails() {
        let manifest = manifest(PROXY_UPGRADE_DOMAIN_CTM, CTM_CONTRACTS.len());
        let (rows, result, reviewed, address) = verify_object_with(
            &manifest,
            Inventory::CtmDomain,
            b"an engine no reviewed artifact is",
            &engine_records(),
        )
        .await;
        assert_eq!(result.errors, 1, "{:?}", result.error_messages);
        assert!(
            result.has_error("proxyUpgradeEngine"),
            "{:?}",
            result.error_messages
        );
        assert!(rows.is_some(), "the rows are still handed on");
        assert!(
            reviewed.contains_key(&address),
            "the object's own construction holds"
        );

        let mut zero = manifest.clone();
        zero.proxyUpgradeEngine = Address::ZERO;
        let (_, result, _, _) = verify_object_with(
            &zero,
            Inventory::CtmDomain,
            ENGINE_RUNTIME,
            &engine_records(),
        )
        .await;
        assert_eq!(result.errors, 1, "{:?}", result.error_messages);
        assert!(result.has_error("proxyUpgradeEngine is the zero address"));

        let (_, result, _, _) = verify_object_with(
            &manifest,
            Inventory::CtmDomain,
            ENGINE_RUNTIME,
            &MemberDeployments::new(),
        )
        .await;
        assert_eq!(result.errors, 1, "{:?}", result.error_messages);
        assert!(
            result.has_error("proxyUpgradeEngine at"),
            "{:?}",
            result.error_messages
        );
    }

    // ───────────────────────── the release's own validate() ─────────────────────────

    const RELEASE: Address = Address::repeat_byte(0x4E);

    /// `validate()` as the mocked node answers it: success, or a revert carrying `revert` (a
    /// response with no `data` field for an empty one, as some nodes send it).
    async fn validate_outcome(revert: Option<Bytes>) -> Result<(), alloy::contract::Error> {
        let asserter = Asserter::new();
        match revert {
            None => asserter.push_success(&Bytes::new()),
            Some(data) if data.is_empty() => asserter.push_failure(
                serde_json::from_value(serde_json::json!({
                    "code": 3,
                    "message": "execution reverted",
                }))
                .unwrap(),
            ),
            Some(data) => asserter.push_failure(
                serde_json::from_value(serde_json::json!({
                    "code": 3,
                    "message": "execution reverted",
                    "data": data,
                }))
                .unwrap(),
            ),
        }
        let provider = ProviderBuilder::new().connect_mocked_client(asserter);
        CTMReleaseView::new(RELEASE, &provider)
            .validate()
            .call()
            .await
            .map(|_| ())
    }

    async fn judge_validate(revert: Option<Bytes>) -> VerificationResult {
        let mut result = VerificationResult::default();
        judge_release_validity(
            &mut result,
            "the release",
            RELEASE,
            validate_outcome(revert).await,
        );
        result
    }

    /// objlib-16/13: the arriving release's `validate()` is called before the vote. A passing one
    /// is clean; each revert it can raise is an error naming what it found.
    #[tokio::test]
    async fn the_arriving_releases_validate_is_called_before_the_vote() {
        use super::super::views::CTMReleaseView::{
            RegistryDuplicateSelector, RegistryEmptySelectors, RegistryTargetHasNoCode,
        };
        use alloy::sol_types::SolError;

        let result = judge_validate(None).await;
        assert_eq!((result.errors, result.warnings), (0, 0));

        let facet = Address::repeat_byte(0xFA);
        for (revert, needle) in [
            (
                RegistryTargetHasNoCode { target: facet }.abi_encode(),
                "RegistryTargetHasNoCode",
            ),
            (
                RegistryEmptySelectors { facet }.abi_encode(),
                "RegistryEmptySelectors",
            ),
            (
                RegistryDuplicateSelector {
                    selector: [0x12, 0x34, 0x56, 0x78].into(),
                }
                .abi_encode(),
                "RegistryDuplicateSelector(0x12345678)",
            ),
            (Vec::new(), "a facet does not answer `selectors()`"),
            (vec![0xde, 0xad, 0xbe, 0xef], "reverts with 0xdeadbeef"),
        ] {
            let result = judge_validate(Some(Bytes::from(revert))).await;
            assert_eq!(result.errors, 1, "{needle}");
            assert!(result.has_error(needle), "{:?}", result.error_messages);
            assert!(result.has_error("fails its own `validate()`"));
        }

        // The same empty revert, sent as `data: "0x"`.
        let asserter = Asserter::new();
        asserter.push_failure(
            serde_json::from_value(serde_json::json!({
                "code": 3,
                "message": "execution reverted",
                "data": "0x",
            }))
            .unwrap(),
        );
        let provider = ProviderBuilder::new().connect_mocked_client(asserter);
        let outcome = CTMReleaseView::new(RELEASE, &provider)
            .validate()
            .call()
            .await
            .map(|_| ());
        let mut result = VerificationResult::default();
        judge_release_validity(&mut result, "the release", RELEASE, outcome);
        assert!(result.has_error("does not answer `selectors()`"));
    }

    // ───────────────────────── readiness ─────────────────────────

    /// The publication check reads the object's `l2Plan()` against the CTM's supplier and names
    /// the call that would refuse an unpublished dependency — for a replacement,
    /// `replaceUpgradeTransition` rather than a transition commit.
    #[tokio::test]
    async fn an_unpublished_dependency_names_the_call_that_refuses_it() {
        use super::super::views::{L2UpgradePlan, UniversalContractUpgradeInfo};
        const SUPPLIER: Address = Address::repeat_byte(0x5B);
        const REPLACEMENT: Address = Address::repeat_byte(0x3B);
        let plan = L2UpgradePlan {
            deployments: Vec::<UniversalContractUpgradeInfo>::new(),
            delegateTo: Address::ZERO,
            delegateComposer: Address::ZERO,
            factoryDepHashes: vec![U256::from(1), U256::from(2)],
        };
        let asserter = Asserter::new();
        asserter.push_success(&Bytes::from(SUPPLIER.abi_encode()));
        asserter.push_success(&Bytes::from(plan.abi_encode()));
        asserter.push_success(&Bytes::from(U256::from(17).abi_encode()));
        asserter.push_success(&Bytes::from(U256::ZERO.abi_encode()));
        let provider = ProviderBuilder::new().connect_mocked_client(asserter.clone());
        let mut result = VerificationResult::default();
        verify_bytecodes_published(
            &provider,
            &mut result,
            &CtmView::new(CTM, &provider),
            Publication {
                object: REPLACEMENT,
                label: "the replacement",
                required_by: "`ChainTypeManager.replaceUpgradeTransition`",
            },
        )
        .await
        .unwrap();
        assert!(asserter.read_q().is_empty());
        assert_eq!(result.errors, 1, "{:?}", result.error_messages);
        assert!(result.has_error("`ChainTypeManager.replaceUpgradeTransition` refuses it"));
    }

    // ───────────────────────── chains below v0.35.0 ─────────────────────────

    /// v0.29.1 in the packed encoding: a chain the v0.36.0 CTM would strand.
    const V29_1: u64 = (29 << 32) | 1;

    fn chain(chain_id: u64, protocol_version: Option<u64>) -> ChainVersion {
        ChainVersion {
            chain_id: U256::from(chain_id),
            protocol_version: protocol_version.map(U256::from),
        }
    }

    #[test]
    fn chains_at_v35_or_later_pass_the_gate() {
        let mut result = VerificationResult::default();
        judge_chains_below_v35(
            &mut result,
            &[chain(270, Some(35 << 32)), chain(271, Some(36 << 32))],
        );
        assert_eq!((result.errors, result.warnings), (0, 0));
        assert!(result.ensure_success().is_ok());
    }

    /// Each chain below v0.35.0 is an error of its own, naming the chain and its version.
    #[test]
    fn each_chain_below_v35_fails_the_gate() {
        let mut result = VerificationResult::default();
        judge_chains_below_v35(
            &mut result,
            &[
                chain(270, Some(35 << 32)),
                chain(8022832, Some(V29_1)),
                chain(36900, Some(V29_1)),
            ],
        );
        assert_eq!(result.errors, 2, "{:?}", result.error_messages);
        assert!(result.has_error("chain 8022832 is at v0.29.1"));
        assert!(result.has_error("chain 36900 is at v0.29.1"));
    }

    /// An unreadable version was reported as an error when it was read, so the verdict adds no
    /// second error for it.
    #[test]
    fn an_unreadable_chain_adds_no_second_error() {
        let mut result = VerificationResult::default();
        judge_chains_below_v35(&mut result, &[chain(270, None)]);
        assert_eq!((result.errors, result.warnings), (0, 0));
    }

    /// The live read path, in the order it queries: the reviewed Bridgehub's chain ids, then per
    /// chain its CTM and, for this CTM's chains only, the version the CTM reports.
    #[tokio::test]
    async fn the_chains_are_enumerated_through_the_bridgehub_and_filtered_by_ctm() {
        const BRIDGEHUB: Address = Address::repeat_byte(0xB0);
        const OTHER_CTM: Address = Address::repeat_byte(0xC1);
        let asserter = Asserter::new();
        let ids = vec![U256::from(270u64), U256::from(271u64), U256::from(272u64)];
        asserter.push_success(&Bytes::from(ids.abi_encode()));
        asserter.push_success(&Bytes::from(CTM.abi_encode()));
        asserter.push_success(&Bytes::from(U256::from(35u64 << 32).abi_encode()));
        asserter.push_success(&Bytes::from(OTHER_CTM.abi_encode()));
        asserter.push_success(&Bytes::from(CTM.abi_encode()));
        asserter.push_success(&Bytes::from(U256::from(V29_1).abi_encode()));
        let provider = ProviderBuilder::new().connect_mocked_client(asserter.clone());
        let mut result = VerificationResult::default();
        let chains = read_chain_versions(
            &provider,
            &mut result,
            Some(BRIDGEHUB),
            &CtmView::new(CTM, &provider),
        )
        .await
        .expect("the chains are enumerable");
        assert!(asserter.read_q().is_empty(), "every answer was read");
        assert_eq!(result.errors, 0, "{:?}", result.error_messages);
        let read: Vec<_> = chains
            .iter()
            .map(|c| (c.chain_id, c.protocol_version))
            .collect();
        assert_eq!(
            read,
            vec![
                (U256::from(270u64), Some(U256::from(35u64 << 32))),
                (U256::from(272u64), Some(U256::from(V29_1))),
            ]
        );
    }

    /// A chain whose CTM or version cannot be read is an error of its own, and stays in the list
    /// so the verdict does not count the CTM's chains as all cleared without it.
    #[tokio::test]
    async fn a_chain_that_cannot_be_read_fails_the_gate() {
        const BRIDGEHUB: Address = Address::repeat_byte(0xB0);
        let asserter = Asserter::new();
        let ids = vec![U256::from(270u64), U256::from(271u64)];
        asserter.push_success(&Bytes::from(ids.abi_encode()));
        asserter.push_failure_msg("no CTM for 270");
        asserter.push_success(&Bytes::from(CTM.abi_encode()));
        asserter.push_failure_msg("no version for 271");
        let provider = ProviderBuilder::new().connect_mocked_client(asserter.clone());
        let mut result = VerificationResult::default();
        let chains = read_chain_versions(
            &provider,
            &mut result,
            Some(BRIDGEHUB),
            &CtmView::new(CTM, &provider),
        )
        .await
        .expect("the chains are enumerable");
        assert!(asserter.read_q().is_empty(), "every answer was read");
        assert_eq!(result.errors, 2, "{:?}", result.error_messages);
        assert!(result.has_error("chain 270: its CTM could not be read"));
        assert!(result.has_error("chain 271: the CTM could not read its protocol version"));
        let read: Vec<_> = chains
            .iter()
            .map(|c| (c.chain_id, c.protocol_version))
            .collect();
        assert_eq!(
            read,
            vec![(U256::from(270u64), None), (U256::from(271u64), None)]
        );
    }

    /// The gate cannot pass on chains it never saw: no reviewed Bridgehub, or one whose chains
    /// cannot be read, is an error.
    #[tokio::test]
    async fn chains_that_cannot_be_enumerated_fail_the_gate() {
        const BRIDGEHUB: Address = Address::repeat_byte(0xB0);
        let asserter = Asserter::new();
        asserter.push_failure_msg("no chain ids");
        let provider = ProviderBuilder::new().connect_mocked_client(asserter.clone());
        for bridgehub in [None, Some(BRIDGEHUB)] {
            let mut result = VerificationResult::default();
            let chains = read_chain_versions(
                &provider,
                &mut result,
                bridgehub,
                &CtmView::new(CTM, &provider),
            )
            .await;
            assert!(chains.is_none());
            assert_eq!(result.errors, 1, "{:?}", result.error_messages);
            assert!(result.has_error("cannot be enumerated"));
        }
        assert!(asserter.read_q().is_empty(), "every answer was read");
    }

    fn swap(proxy: Address) -> ProxyUpgradeRow {
        ProxyUpgradeRow {
            proxy,
            expectedOldImpl: Address::repeat_byte(0x01),
            implNew: Address::repeat_byte(0x02),
            callInitializeUpgrade: false,
        }
    }

    /// Whether the gate runs for an infrastructure-only package, given its rows and the CTM's
    /// live version (`None`: the rows give the CTM's version no say, so nothing is read).
    async fn gates_infrastructure(
        rows: &[ProxyUpgradeRow],
        live_version: Option<Result<u64, &'static str>>,
    ) -> (bool, VerificationResult) {
        let asserter = Asserter::new();
        match live_version {
            Some(Ok(version)) => {
                asserter.push_success(&Bytes::from(U256::from(version).abi_encode()))
            }
            Some(Err(message)) => asserter.push_failure_msg(message),
            None => {}
        }
        let provider = ProviderBuilder::new().connect_mocked_client(asserter.clone());
        let mut result = VerificationResult::default();
        let gated =
            lands_the_v36_ctm(&mut result, &CtmView::new(CTM, &provider), None, Some(rows)).await;
        assert!(asserter.read_q().is_empty(), "every answer was read");
        (gated, result)
    }

    /// An infrastructure-only package swapping the CTM proxy on a CTM below v0.36.0 installs the
    /// v0.36.0 CTM without a transition, so the gate runs for it.
    #[tokio::test]
    async fn an_infrastructure_only_ctm_swap_below_v36_is_gated() {
        let (gated, result) = gates_infrastructure(&[swap(CTM)], Some(Ok(35 << 32))).await;
        assert!(gated);
        assert_eq!(result.errors, 0, "{:?}", result.error_messages);
    }

    /// A CTM already on v0.36.0 runs the trimmed implementation, so swapping it strands nothing new.
    #[tokio::test]
    async fn a_ctm_swap_from_v36_is_not_gated() {
        let (gated, _) = gates_infrastructure(&[swap(CTM)], Some(Ok(36 << 32))).await;
        assert!(!gated);
    }

    /// Rows that leave the CTM proxy alone, or name it inertly, install no CTM implementation.
    #[tokio::test]
    async fn rows_not_swapping_the_ctm_are_not_gated() {
        let inert_ctm = ProxyUpgradeRow {
            proxy: CTM,
            ..inert()
        };
        let (gated, _) = gates_infrastructure(&[swap(CTM_ADMIN), inert_ctm], None).await;
        assert!(!gated);
    }

    /// A CTM whose version cannot be read cannot be shown to be past v0.36.0, so the gate runs.
    #[tokio::test]
    async fn a_ctm_swap_on_an_unreadable_ctm_is_gated() {
        let (gated, result) = gates_infrastructure(&[swap(CTM)], Some(Err("no version"))).await;
        assert!(gated);
        assert!(result.has_error("the CTM's live protocol version could not be read"));
    }

    // ───────────────────────── the whole path ─────────────────────────

    /// objlib-25: `verify` itself refuses a package with no leg, before reading anything.
    #[tokio::test]
    async fn an_upgrade_with_no_leg_fails() {
        let asserter = Asserter::new();
        let provider = ProviderBuilder::new().connect_mocked_client(asserter);
        let mut result = VerificationResult::default();
        verify(
            &provider,
            &reviewed_build(),
            &unread_genesis(),
            &package(Vec::new(), Vec::new()),
            Some(GOVERNANCE),
            &[SALT],
            &ReviewedEnv::default(),
            &mut result,
        )
        .await
        .unwrap();
        assert_eq!(result.errors, 1);
        assert!(result.has_error("carries no executor leg"));
    }

    fn unread_genesis() -> ReviewedGenesis {
        use super::super::genesis::ExpectedForceDeployments;
        ReviewedGenesis {
            genesis_root: Ok(B256::ZERO),
            image: Err("not read".to_string()),
            force_deployments_data: None,
            force_deployments: ExpectedForceDeployments::unread(B256::ZERO),
        }
    }

    const GOVERNANCE: Address = Address::repeat_byte(0x60);

    /// objlib-25: a package whose every leg applies an empty object is a no-op bundle. Each leg
    /// is reported on the real path; the executors are left without records, which is reported
    /// too but is not what this drives.
    #[tokio::test]
    async fn a_package_whose_every_leg_is_empty_fails() {
        let core = ProxyUpgradeTransitionManifest {
            domain: PROXY_UPGRADE_DOMAIN_CORE,
            proxyUpgrades: vec![inert(); L1_ECOSYSTEM_CONTRACTS.len()],
            proxyUpgradeEngine: engine(),
        };
        let infrastructure = ProxyUpgradeTransitionManifest {
            domain: PROXY_UPGRADE_DOMAIN_CTM,
            proxyUpgrades: vec![inert(); CTM_CONTRACTS.len()],
            proxyUpgradeEngine: engine(),
        };
        let at = |manifest: &ProxyUpgradeTransitionManifest| {
            canonical_create2_address(SALT, &transition_code(), &manifest.abi_encode())
        };
        let package = package(
            vec![
                leg_call(LegKind::Core, CORE_EXECUTOR, at(&core)),
                leg_call(LegKind::Infrastructure, CTM_EXECUTOR, at(&infrastructure)),
            ],
            Vec::new(),
        );

        let asserter = Asserter::new();
        let address = |a: Address| Bytes::from(a.abi_encode());
        for manifest in [&core, &infrastructure] {
            asserter.push_success(&Bytes::from_static(TRANSITION_RUNTIME));
            asserter.push_success(&Bytes::from(manifest.abi_encode()));
            asserter.push_success(&Bytes::from_static(ENGINE_RUNTIME));
        }
        for answer in [
            Bytes::from_static(&[0x60]), // the core executor's code
            address(ECO_ADMIN),          // its PROXY_ADMIN
            Bytes::from_static(&[0x60]), // the CTM executor's code
            address(CTM),                // its CHAIN_TYPE_MANAGER
            address(CTM_ADMIN),          // its CTM_PROXY_ADMIN
            address(GOVERNANCE),         // the core executor's owner
            address(Address::ZERO),      // its pending owner
            address(GOVERNANCE),         // the CTM executor's owner
            address(Address::ZERO),      // its pending owner
            address(CTM_EXECUTOR),       // the CTM's owner
            address(CTM_EXECUTOR),       // the CTM-domain ProxyAdmin's owner
            address(Address::ZERO),      // the CTM's pending owner
            address(CORE_EXECUTOR),      // the ecosystem ProxyAdmin's owner
        ] {
            asserter.push_success(&answer);
        }
        let provider = ProviderBuilder::new().connect_mocked_client(asserter.clone());
        let mut result = VerificationResult::default();
        verify(
            &provider,
            &reviewed_build(),
            &unread_genesis(),
            &package,
            Some(GOVERNANCE),
            &[SALT],
            &ReviewedEnv::default(),
            &mut result,
        )
        .await
        .unwrap();
        assert!(asserter.read_q().is_empty(), "every answer was read");
        let empty_legs = result
            .error_messages
            .iter()
            .filter(|e| e.contains("upgrades nothing"))
            .count();
        assert_eq!(empty_legs, 2, "{:?}", result.error_messages);
        assert!(result.ensure_success().is_err());
    }

    /// Exercise the real upgrade verifier, not `verify_shell_kept` directly: removing its shell
    /// call must lose the extra error for a logic change. RPC mocks isolate this wiring from
    /// unrelated provenance/genesis checks; those findings are identical in both runs.
    #[tokio::test]
    async fn upgrade_verification_rejects_an_incompatible_system_proxy_shell() {
        use super::super::shell_path_tests::{
            ShellPathFixture, CTM_EXECUTOR as FIXTURE_CTM_EXECUTOR, GOVERNANCE,
            TRANSITION as FIXTURE_TRANSITION,
        };

        let mut outcomes = Vec::new();
        for change_logic in [false, true] {
            let fixture = ShellPathFixture::new(change_logic);
            fixture.upgrade_reads();
            let provider = ProviderBuilder::new().connect_mocked_client(fixture.asserter.clone());
            let mut package = package(
                vec![leg_call(
                    LegKind::Transition,
                    FIXTURE_CTM_EXECUTOR,
                    FIXTURE_TRANSITION,
                )],
                Vec::new(),
            );
            package.reported_ctm_executor = Some(FIXTURE_CTM_EXECUTOR);
            package.reported_ctm = None;
            package.reported_ctm_proxy_admin = None;
            let mut result = VerificationResult::default();
            verify(
                &provider,
                &fixture.build,
                &fixture.genesis,
                &package,
                Some(GOVERNANCE),
                &[],
                &ReviewedEnv::default(),
                &mut result,
            )
            .await
            .unwrap();
            outcomes.push((result, fixture.asserter.read_q().is_empty()));
        }
        assert_eq!(
            outcomes[1].0.errors,
            outcomes[0].0.errors + 1,
            "the real upgrade path must report the shell logic change as one additional error"
        );
        assert_eq!(outcomes[1].0.warnings, outcomes[0].0.warnings);
        assert!(outcomes[1].0.ensure_success().is_err());
        assert!(
            outcomes.iter().all(|(_, consumed)| *consumed),
            "both controls must reach the shell check"
        );
    }

    // ─────────────────── the rows' construction, through the whole path ───────────────────
    //
    // `verify` must hold each implementation a row installs to its construction record, with the
    // members' arguments against the reviewed Bridgehub that the package's CTM and
    // `bridgehub_proxy_addr` must agree with. The transport is mocked to isolate that wiring: the
    // executors carry no records and are unverifiable in every run alike, so each run differs from
    // its control by exactly the finding it drives.

    use super::super::construction::DETERMINISTIC_CREATE2_FACTORY;
    use crate::common::forge::scripts::member_deployments::{
        MemberDeploymentRecord, MemberDeployments,
    };

    const BRIDGEHUB: Address = Address::repeat_byte(0xB0);
    const ROW_PROXY: Address = Address::repeat_byte(0x9C);
    const MESSAGE_ROOT: Address = Address::repeat_byte(0x3A);
    const OLD_IMPL: Address = Address::repeat_byte(0x01);
    const ROW_RUNTIME: &[u8] = b"the reviewed runtime of the row's contract";

    /// A participating row of `contract`, built over its address `arguments`, in `slot` of a
    /// `domain` inventory of `slots` slots; with the package calling it through `executor` as
    /// `kind`, and the build holding `contract` and the transition object.
    struct RowFixture {
        package: UpgradePackage,
        build: ReviewedBuild,
        records: MemberDeployments,
        manifest: ProxyUpgradeTransitionManifest,
    }

    impl RowFixture {
        fn new(
            kind: LegKind,
            executor: Address,
            inventory: (u8, usize, usize),
            constructor: (&'static str, &'static [(&'static str, Address)]),
        ) -> Self {
            Self::naming(kind, executor, inventory, constructor, ROW_PROXY)
        }

        /// [`Self::new`] with the row naming `proxy`.
        fn naming(
            kind: LegKind,
            executor: Address,
            (domain, slots, slot): (u8, usize, usize),
            (contract, arguments): (&'static str, &'static [(&'static str, Address)]),
            proxy: Address,
        ) -> Self {
            let creation = format!("the creation code of {contract}").into_bytes();
            // Static arguments: their encoding is their words, in order.
            let args: Vec<u8> = arguments
                .iter()
                .flat_map(|(_, value)| value.abi_encode())
                .collect();
            let implementation = canonical_create2_address(SALT, &creation, &args);
            let mut rows = vec![inert(); slots];
            rows[slot] = ProxyUpgradeRow {
                proxy,
                expectedOldImpl: OLD_IMPL,
                implNew: implementation,
                // The reviewed v0.36.0 sender row reinitializes.
                callInitializeUpgrade: domain == PROXY_UPGRADE_DOMAIN_CORE
                    && contract == "ChainRegistrationSender",
            };
            let manifest = ProxyUpgradeTransitionManifest {
                domain,
                proxyUpgrades: rows,
                proxyUpgradeEngine: engine(),
            };
            let object =
                canonical_create2_address(SALT, &transition_code(), &manifest.abi_encode());
            let mut artifacts = object_artifacts();
            artifacts.push((
                "Row.sol",
                contract,
                creation.clone(),
                ROW_RUNTIME.to_vec(),
                Vec::new(),
            ));
            let build = ReviewedBuild::from_artifacts(
                CodeIdentity::empty()
                    .with_contract("l1-contracts/ProxyUpgradeTransition", TRANSITION_RUNTIME),
                artifacts,
            )
            .with_constructor(
                contract,
                &arguments
                    .iter()
                    .map(|(parameter, _)| (*parameter, "address"))
                    .collect::<Vec<_>>(),
            );
            let records = [(
                implementation,
                MemberDeploymentRecord {
                    contract: contract.to_string(),
                    create2_factory: DETERMINISTIC_CREATE2_FACTORY,
                    create2_salt: SALT,
                    constructor_args: Bytes::from(args),
                },
            )]
            .into_iter()
            .collect();
            Self {
                package: package(vec![leg_call(kind, executor, object)], Vec::new()),
                build,
                records,
                manifest,
            }
        }

        /// Runs `verify` over `answers` with or without the row's record, every answer read.
        async fn verify(&mut self, recorded: bool, answers: &[Bytes]) -> VerificationResult {
            let asserter = Asserter::new();
            asserter.push_success(&Bytes::from_static(TRANSITION_RUNTIME));
            asserter.push_success(&Bytes::from(self.manifest.abi_encode()));
            asserter.push_success(&Bytes::from_static(ENGINE_RUNTIME));
            for answer in answers {
                asserter.push_success(answer);
            }
            let provider = ProviderBuilder::new().connect_mocked_client(asserter.clone());
            // The engine is always recorded: only the row's record is what a run drives.
            let mut records = engine_records();
            if recorded {
                records.extend(self.records.clone());
            }
            self.package.member_records = records;
            let mut result = VerificationResult::default();
            verify(
                &provider,
                &self.build,
                &unread_genesis(),
                &self.package,
                Some(GOVERNANCE),
                &[SALT],
                &ReviewedEnv::for_test(None, Some(BRIDGEHUB)),
                &mut result,
            )
            .await
            .unwrap();
            assert!(asserter.read_q().is_empty(), "every answer was read");
            result
        }
    }

    fn word(address: Address) -> Bytes {
        Bytes::from(address.abi_encode())
    }

    /// A CTM-domain row: its `ValidatorTimelock` implementation is held to its record, and its
    /// `_bridgehubAddr` to the reviewed Bridgehub, which the package's CTM must answer too.
    #[tokio::test]
    async fn a_ctm_domain_rows_implementation_is_held_to_its_record_on_the_upgrade_path() {
        let mut fixture = RowFixture::new(
            LegKind::Infrastructure,
            CTM_EXECUTOR,
            (PROXY_UPGRADE_DOMAIN_CTM, CTM_CONTRACTS.len(), 6),
            ("ValidatorTimelock", &[("_bridgehubAddr", BRIDGEHUB)]),
        );
        assert_eq!(CTM_CONTRACTS[6], "ValidatorTimelock");
        let answers = |ctm_bridgehub: Address, recorded: bool| {
            let mut answers = vec![
                Bytes::from_static(&[0x60]),    // the CTM executor's code
                word(CTM),                      // its CHAIN_TYPE_MANAGER
                word(CTM_ADMIN),                // its CTM_PROXY_ADMIN
                Bytes::from(true.abi_encode()), // the reviewed Bridgehub registers the CTM
                word(ctm_bridgehub),            // the CTM's BRIDGE_HUB()
                word(CTM_ADMIN),                // the CTM proxy's EIP-1967 admin slot
                word(GOVERNANCE),               // the CTM executor's owner
                word(Address::ZERO),            // its pending owner
                word(CTM_EXECUTOR),             // the CTM's owner
                word(CTM_EXECUTOR),             // the CTM-domain ProxyAdmin's owner
                word(Address::ZERO),            // the CTM's pending owner
                word(ROW_PROXY),                // the CTM's validatorTimelockPostV29()
                word(GOVERNANCE),               // the ValidatorTimelock's owner
                word(Address::ZERO),            // its pending owner
                word(ROW_PROXY), // the CTM's validatorTimelockPostV29(), the row's slot
                word(OLD_IMPL),  // the row's live implementation
                Bytes::from_static(ROW_RUNTIME),
            ];
            // The package's CTM's BRIDGE_HUB(), read once the record is.
            if recorded {
                answers.push(word(ctm_bridgehub));
            }
            answers
        };
        let control = fixture.verify(true, &answers(BRIDGEHUB, true)).await;
        assert!(
            !control.has_error("ValidatorTimelock"),
            "{:?}",
            control.error_messages
        );

        let unrecorded = fixture.verify(false, &answers(BRIDGEHUB, false)).await;
        assert_eq!(unrecorded.errors, control.errors + 1);
        assert!(unrecorded.has_error("a row installs only an implementation its prepare deployed"));

        // A CTM over another Bridgehub fails its binding, and every argument held against the
        // reviewed Bridgehub then fails too.
        let elsewhere = fixture.verify(true, &answers(STRANGER, true)).await;
        assert_eq!(elsewhere.errors, control.errors + 2);
        assert!(elsewhere.has_error(&format!(
            "the CTM {CTM} is built over Bridgehub {STRANGER}, not the reviewed {BRIDGEHUB}"
        )));
        assert!(elsewhere.has_error(&format!(
            "the package's CTM {CTM} answers BRIDGE_HUB() {STRANGER}, not env test's \
             bridgehub_proxy_addr {BRIDGEHUB}"
        )));
    }

    /// An ecosystem row of a core-only package: its `ChainRegistrationSender` implementation is
    /// held to its record, its `_bridgehub` to the reviewed Bridgehub, which the package's
    /// `bridgehub_proxy_addr` must name too, and its `_messageRoot` to the Bridgehub's.
    #[tokio::test]
    async fn an_ecosystem_rows_implementation_is_held_to_its_record_on_the_upgrade_path() {
        let slot = L1_ECOSYSTEM_CONTRACTS.len() - 1;
        assert_eq!(L1_ECOSYSTEM_CONTRACTS[slot], "ChainRegistrationSender");
        let mut fixture = RowFixture::new(
            LegKind::Core,
            CORE_EXECUTOR,
            (
                PROXY_UPGRADE_DOMAIN_CORE,
                L1_ECOSYSTEM_CONTRACTS.len(),
                slot,
            ),
            (
                "ChainRegistrationSender",
                &[("_bridgehub", BRIDGEHUB), ("_messageRoot", MESSAGE_ROOT)],
            ),
        );
        fixture.package.reported_ctm_executor = None;
        fixture.package.reported_ctm = None;
        fixture.package.reported_ctm_proxy_admin = None;
        fixture.package.reported_singletons.bridgehub = Some(BRIDGEHUB);
        let answers = [
            Bytes::from_static(&[0x60]), // the core executor's code
            word(ECO_ADMIN),             // its PROXY_ADMIN
            word(ECO_ADMIN),             // the reviewed Bridgehub's EIP-1967 admin slot
            word(GOVERNANCE),            // the core executor's owner
            word(Address::ZERO),         // its pending owner
            word(CORE_EXECUTOR),         // the ecosystem ProxyAdmin's owner
            word(ROW_PROXY),             // the reviewed Bridgehub's chainRegistrationSender()
            word(OLD_IMPL),              // the row's live implementation
            Bytes::from_static(ROW_RUNTIME),
            word(MESSAGE_ROOT), // the reviewed Bridgehub's messageRoot()
        ];
        let control = fixture.verify(true, &answers).await;
        assert!(
            !control.has_error("ChainRegistrationSender"),
            "{:?}",
            control.error_messages
        );

        // Without a record, no argument is held, so the message root is not read.
        let unread_message_root = &answers[..answers.len() - 1];
        let unrecorded = fixture.verify(false, unread_message_root).await;
        assert_eq!(unrecorded.errors, control.errors + 1);
        assert!(unrecorded.has_error("a row installs only an implementation its prepare deployed"));

        // A sender built over another message root than the Bridgehub's fails its `_messageRoot`.
        let mut moved = answers.clone();
        moved[answers.len() - 1] = word(STRANGER);
        let other_root = fixture.verify(true, &moved).await;
        assert_eq!(other_root.errors, control.errors + 1);
        assert!(other_root.has_error("ChainRegistrationSender._messageRoot"));

        // A package prepared against another Bridgehub fails its binding, and every argument held
        // against the reviewed Bridgehub then fails too.
        fixture.package.reported_singletons.bridgehub = Some(STRANGER);
        let elsewhere = fixture.verify(true, unread_message_root).await;
        assert_eq!(elsewhere.errors, control.errors + 3);
        assert!(elsewhere.has_error(&format!(
            "the core prepare's bridgehub_proxy_addr {STRANGER} is not the reviewed Bridgehub \
             {BRIDGEHUB}"
        )));
        for argument in ["_bridgehub", "_messageRoot"] {
            assert!(elsewhere.has_error(&format!("ChainRegistrationSender.{argument} is")));
        }
        assert!(elsewhere.has_error(&format!(
            "the package's bridgehub_proxy_addr {STRANGER} is not env test's bridgehub_proxy_addr \
             {BRIDGEHUB}"
        )));
    }

    // ───────────────────────── the ValidatorTimelock's owner (OZ L-21) ─────────────────────────

    const TIMELOCK: Address = Address::repeat_byte(0x7C);

    /// Governance's acceptance of the timelock's nomination, as the merge prepends it.
    fn timelock_accept() -> GovernanceCall {
        GovernanceCall {
            target: TIMELOCK,
            value: U256::ZERO,
            data: Ownable2StepView::acceptOwnershipCall {}.abi_encode(),
        }
    }

    /// The account that owns a legacy `Governance.sol` [`GOVERNANCE`].
    const CONTROLLER: Address = Address::repeat_byte(0x6C);

    /// Runs the check over a timelock owned by `owner` with `pending` nominated, against a bundle
    /// of `calls` declaring `declared`; every answer read. `governance_owner` is what governance's
    /// `owner()` answers when the check reads it (`Some(None)`: it reverts, as a
    /// ProtocolUpgradeHandler's does), and `None` when the check must not read it.
    async fn judge_timelock(
        timelock: Address,
        (owner, pending): (Address, Address),
        (calls, declared): (&[GovernanceCall], &[ExternalAction]),
        governance_owner: Option<Option<Address>>,
    ) -> VerificationResult {
        let asserter = Asserter::new();
        asserter.push_success(&word(timelock));
        if !timelock.is_zero() {
            asserter.push_success(&word(owner));
            asserter.push_success(&word(pending));
        }
        match governance_owner {
            Some(Some(controller)) => asserter.push_success(&word(controller)),
            Some(None) => asserter.push_failure_msg("execution reverted"),
            None => {}
        }
        let provider = ProviderBuilder::new().connect_mocked_client(asserter.clone());
        let mut result = VerificationResult::default();
        verify_validator_timelock_owner(
            &provider,
            &mut result,
            CTM,
            (GOVERNANCE, "the reviewed governance"),
            (calls, declared),
        )
        .await;
        assert!(asserter.read_q().is_empty(), "every answer was read");
        result
    }

    /// OZ L-21: the timelock stays governance's — owned outright with no nomination, or nominated
    /// with governance's acceptance declared and carried; an acceptance with nobody nominating
    /// governance reverts the bundle.
    #[tokio::test]
    async fn the_validator_timelock_must_stay_with_governance() {
        let accept = timelock_accept();
        let carried = [accept.clone(), core()];
        let declares = declared(std::slice::from_ref(&accept));
        let accepting = (&carried[..], &declares[..]);
        let plain = (&[core()][..], &[][..]);

        let result = judge_timelock(TIMELOCK, (GOVERNANCE, Address::ZERO), plain, None).await;
        assert_eq!((result.errors, result.warnings), (0, 0));

        let result = judge_timelock(TIMELOCK, (STRANGER, GOVERNANCE), accepting, None).await;
        assert_eq!(
            (result.errors, result.warnings),
            (0, 0),
            "{:?}",
            result.error_messages
        );

        for (case, owners, bundle, governance_owner, needle) in [
            (
                "a nomination beside governance's ownership",
                (GOVERNANCE, STRANGER),
                plain,
                None,
                "but has a pending owner",
            ),
            (
                "governance nominated, no acceptance",
                (STRANGER, GOVERNANCE),
                plain,
                Some(Some(CONTROLLER)),
                "carries no declared `acceptOwnership()`",
            ),
            (
                "an acceptance the package does not declare",
                (STRANGER, GOVERNANCE),
                (&carried[..], &[][..]),
                Some(Some(CONTROLLER)),
                "carries no declared `acceptOwnership()`",
            ),
            (
                "a declared acceptance the bundle does not carry",
                (STRANGER, GOVERNANCE),
                (&[core()][..], &declares[..]),
                Some(Some(CONTROLLER)),
                "carries no declared `acceptOwnership()`",
            ),
            (
                "another owner, nobody nominated",
                (STRANGER, Address::ZERO),
                plain,
                Some(Some(CONTROLLER)),
                "not by the reviewed governance",
            ),
            (
                "another owner, under a governance that is not Ownable",
                (STRANGER, Address::ZERO),
                plain,
                Some(None),
                "not by the reviewed governance",
            ),
            (
                "an acceptance of a timelock governance already holds",
                (GOVERNANCE, Address::ZERO),
                accepting,
                None,
                "the call reverts, and with it the whole bundle",
            ),
            (
                "the owner of legacy governance with a stranger nominated",
                (CONTROLLER, STRANGER),
                plain,
                Some(Some(CONTROLLER)),
                "a nomination is outstanding",
            ),
        ] {
            let result = judge_timelock(TIMELOCK, owners, bundle, governance_owner).await;
            assert_eq!(result.errors, 1, "{case}: {:?}", result.error_messages);
            assert!(
                result.has_error(needle),
                "{case}: {:?}",
                result.error_messages
            );
        }

        let result = judge_timelock(Address::ZERO, (GOVERNANCE, Address::ZERO), plain, None).await;
        assert_eq!(result.errors, 1);
        assert!(result.has_error("names no ValidatorTimelock"));
    }

    /// The fresh-ecosystem shape: `ecosystem init` hands the timelock to `owner_address`, which
    /// owns the legacy `Governance.sol` the Bridgehub answers to (and, deployed by that same
    /// account, nominated to itself). A WARN, as at the merge-base — not with governance
    /// nominated and accepted, which is the normalization.
    #[tokio::test]
    async fn a_timelock_held_by_the_owner_of_legacy_governance_is_a_warning() {
        let plain = (&[core()][..], &[][..]);
        for pending in [Address::ZERO, CONTROLLER, GOVERNANCE] {
            let result = judge_timelock(
                TIMELOCK,
                (CONTROLLER, pending),
                plain,
                Some(Some(CONTROLLER)),
            )
            .await;
            assert_eq!(
                (result.errors, result.warnings),
                (0, 1),
                "pending {pending}: {:?}",
                result.error_messages
            );
        }
    }

    /// F1 (inverts the external review's forged-anchor repro): a core-only package naming its own
    /// Bridgehub F was anchored on F, unchecked, so a row in the `L1Bridgehub` slot naming F
    /// verified clean. The anchor is now the reviewed Bridgehub: the package's F fails its binding
    /// and the row fails its slot. The executors carry no records and the row's implementation
    /// none, alike in both runs.
    #[tokio::test]
    async fn a_core_only_package_is_anchored_on_the_reviewed_bridgehub() {
        const FORGED: Address = Address::repeat_byte(0xF0);
        let run = |bridgehub: Address| async move {
            let mut fixture = RowFixture::naming(
                LegKind::Core,
                CORE_EXECUTOR,
                (PROXY_UPGRADE_DOMAIN_CORE, L1_ECOSYSTEM_CONTRACTS.len(), 0),
                ("L1Bridgehub", &[("_bridgehub", BRIDGEHUB)]),
                bridgehub,
            );
            fixture.package.reported_ctm_executor = None;
            fixture.package.reported_ctm = None;
            fixture.package.reported_ctm_proxy_admin = None;
            fixture.package.reported_singletons.bridgehub = Some(bridgehub);
            let answers = [
                Bytes::from_static(&[0x60]), // the core executor's code
                word(ECO_ADMIN),             // its PROXY_ADMIN
                word(ECO_ADMIN),             // the reviewed Bridgehub's EIP-1967 admin slot
                word(GOVERNANCE),            // the core executor's owner
                word(Address::ZERO),         // its pending owner
                word(CORE_EXECUTOR),         // the ecosystem ProxyAdmin's owner
                word(OLD_IMPL),              // the row's live implementation (no slot read)
                Bytes::from_static(ROW_RUNTIME),
            ];
            fixture.verify(false, &answers).await
        };
        assert_eq!(L1_ECOSYSTEM_CONTRACTS[0], "L1Bridgehub");
        let control = run(BRIDGEHUB).await;
        assert!(
            !control.has_error("is not the reviewed Bridgehub")
                && !control.has_error("names proxy"),
            "{:?}",
            control.error_messages
        );

        let forged = run(FORGED).await;
        assert_eq!(
            forged.errors,
            control.errors + 2,
            "{:?}",
            forged.error_messages
        );
        assert!(forged.has_error(&format!(
            "the core prepare's bridgehub_proxy_addr {FORGED} is not the reviewed Bridgehub \
             {BRIDGEHUB}"
        )));
        assert!(forged.has_error(&format!(
            "names proxy {FORGED}, but the live L1Bridgehub is {BRIDGEHUB}"
        )));
    }

    // ───────────────────── the reviewed Bridgehub, through the whole path ─────────────────────

    use super::super::keyed_l1::KeyedL1;

    /// A Bridgehub the CTM may be built over instead of [`BRIDGEHUB`].
    const CTMS_BRIDGEHUB: Address = Address::repeat_byte(0xF0);
    const ROOT_PROXY: Address = Address::repeat_byte(0x7A);
    const OTHER_PROXY: Address = Address::repeat_byte(0x7B);
    const READER_PROXY: Address = Address::repeat_byte(0x7C);
    const SENDER_PROXY: Address = Address::repeat_byte(0x7D);
    const ROUTER_PROXY: Address = Address::repeat_byte(0x7E);
    const NEW_IMPL: Address = Address::repeat_byte(0x02);
    const FROM_RELEASE: Address = Address::repeat_byte(0x35);
    const NEW_RELEASE: Address = Address::repeat_byte(0x36);
    /// The CTM's one chain.
    const CHAIN_ID: u64 = 270;

    /// The live state a v0.35.0 -> v0.36.0 package runs against: its core leg upgrades the
    /// ecosystem's `L1MessageRoot` at [`ROOT_PROXY`], its infrastructure leg the CTM's
    /// ValidatorTimelock at [`TIMELOCK`], and its transition lands the v0.36.0 CTM.
    /// [`CTMS_BRIDGEHUB`] answers `messageRoot()` and the chain list with other values. The
    /// objects, releases, engines, executor records and bytecodes supplier are left unanswered, so
    /// they are unverified the same way in every run.
    #[derive(Clone, Copy)]
    struct ReviewedEcosystemRun {
        registered: bool,
        /// What the CTM answers as `BRIDGE_HUB()`.
        built_over: Address,
        /// What the reviewed Bridgehub, and [`CTMS_BRIDGEHUB`], answer as `messageRoot()`.
        message_root: (Address, Address),
        timelock_owner: Address,
        /// The protocol version the CTM reports for [`CHAIN_ID`].
        chain_version: U256,
        sender_compatible: bool,
        sender_has_message_root: bool,
        sender_interop_enabled: bool,
        migrating_sender: bool,
        sender_row_already_applied: bool,
        core_swaps_root: bool,
        core_reader_member: Option<&'static str>,
        live_root_has_deprecated_getter: bool,
        legacy_interop_enabled: bool,
        infrastructure_swaps_ctm: bool,
        core: bool,
        infrastructure: bool,
        transition: bool,
        /// The reviewed engine whose runtime the transition's `chainUpgradeEngine` runs, if it
        /// has code at all.
        engine: Option<&'static str>,
    }

    impl ReviewedEcosystemRun {
        /// Everything as the review expects it.
        fn control() -> Self {
            Self {
                registered: true,
                built_over: BRIDGEHUB,
                message_root: (ROOT_PROXY, OTHER_PROXY),
                timelock_owner: GOVERNANCE,
                chain_version: V35,
                sender_compatible: true,
                sender_has_message_root: true,
                sender_interop_enabled: false,
                migrating_sender: false,
                sender_row_already_applied: false,
                core_swaps_root: true,
                core_reader_member: None,
                live_root_has_deprecated_getter: true,
                legacy_interop_enabled: false,
                infrastructure_swaps_ctm: false,
                core: true,
                infrastructure: true,
                transition: true,
                engine: None,
            }
        }

        async fn verify(self) -> (VerificationResult, KeyedL1) {
            use super::super::views::{
                AuthoredL2Plan, CoreUpgradeExecutorView, TransitionManifest,
            };
            use crate::upgrade_verification::constants::EIP1967_PROXY_ADMIN_SLOT;

            let l1 = KeyedL1::default();
            // The executors, bound to the CTM and the domains' ProxyAdmins and owned by
            // governance. Only the presence of their code is read.
            l1.code(CORE_EXECUTOR, b"\x60");
            l1.answer(
                CORE_EXECUTOR,
                CoreUpgradeExecutorView::PROXY_ADMINCall {},
                ECO_ADMIN,
            );
            l1.code(CTM_EXECUTOR, b"\x60");
            l1.answer(
                CTM_EXECUTOR,
                CTMUpgradeExecutorView::CHAIN_TYPE_MANAGERCall {},
                CTM,
            );
            l1.answer(
                CTM_EXECUTOR,
                CTMUpgradeExecutorView::CTM_PROXY_ADMINCall {},
                CTM_ADMIN,
            );
            for executor in [CORE_EXECUTOR, CTM_EXECUTOR] {
                l1.answer(executor, Ownable2StepView::ownerCall {}, GOVERNANCE);
                l1.answer(
                    executor,
                    Ownable2StepView::pendingOwnerCall {},
                    Address::ZERO,
                );
            }

            // Each leg's row, in its member's slot, departing from the implementation its
            // domain's ProxyAdmin reports. Each ProxyAdmin administers its domain's anchor and is
            // owned by its executor.
            let infrastructure_member = if self.infrastructure_swaps_ctm {
                ("ChainTypeManager", CTM)
            } else {
                ("ValidatorTimelock", TIMELOCK)
            };
            for (object, domain, inventory, member, proxy, admin, anchor, executor) in [
                (
                    CORE_TRANSITION,
                    PROXY_UPGRADE_DOMAIN_CORE,
                    &L1_ECOSYSTEM_CONTRACTS[..],
                    "L1MessageRoot",
                    ROOT_PROXY,
                    ECO_ADMIN,
                    BRIDGEHUB,
                    CORE_EXECUTOR,
                ),
                (
                    INFRASTRUCTURE,
                    PROXY_UPGRADE_DOMAIN_CTM,
                    &CTM_CONTRACTS[..],
                    infrastructure_member.0,
                    infrastructure_member.1,
                    CTM_ADMIN,
                    CTM,
                    CTM_EXECUTOR,
                ),
            ] {
                let mut rows = vec![inert(); inventory.len()];
                let slot = inventory.iter().position(|m| *m == member).unwrap();
                rows[slot] = ProxyUpgradeRow {
                    proxy,
                    expectedOldImpl: OLD_IMPL,
                    implNew: NEW_IMPL,
                    callInitializeUpgrade: false,
                };
                if member == "L1MessageRoot" && !self.core_swaps_root {
                    rows[slot] = inert();
                }
                if member == "L1MessageRoot" {
                    if let Some(reader) = self.core_reader_member {
                        let reader_slot = L1_ECOSYSTEM_CONTRACTS
                            .iter()
                            .position(|member| *member == reader)
                            .unwrap();
                        rows[reader_slot] = ProxyUpgradeRow {
                            proxy: READER_PROXY,
                            expectedOldImpl: OLD_IMPL,
                            implNew: NEW_IMPL,
                            // The reviewed v0.36.0 vault row reinitializes.
                            callInitializeUpgrade: reader == "L1NativeTokenVault",
                        };
                        l1.answer(
                            ECO_ADMIN,
                            ProxyAdminView::getProxyImplementationCall {
                                proxy: READER_PROXY,
                            },
                            OLD_IMPL,
                        );
                    }
                }
                if member == "L1MessageRoot" && self.migrating_sender {
                    let sender_slot = L1_ECOSYSTEM_CONTRACTS
                        .iter()
                        .position(|member| *member == "ChainRegistrationSender")
                        .unwrap();
                    rows[sender_slot] = ProxyUpgradeRow {
                        proxy: SENDER_PROXY,
                        expectedOldImpl: OLD_IMPL,
                        implNew: NEW_IMPL,
                        callInitializeUpgrade: true,
                    };
                    l1.answer(
                        ECO_ADMIN,
                        ProxyAdminView::getProxyImplementationCall {
                            proxy: SENDER_PROXY,
                        },
                        if self.sender_row_already_applied {
                            NEW_IMPL
                        } else {
                            OLD_IMPL
                        },
                    );
                }
                l1.answer(
                    object,
                    ProxyUpgradeTransitionView::getManifestCall {},
                    ProxyUpgradeTransitionManifest {
                        domain,
                        proxyUpgrades: rows,
                        proxyUpgradeEngine: engine(),
                    },
                );
                l1.answer(
                    admin,
                    ProxyAdminView::getProxyImplementationCall { proxy },
                    OLD_IMPL,
                );
                l1.storage(anchor, EIP1967_PROXY_ADMIN_SLOT, admin.into_word());
                l1.answer(admin, ProxyAdminView::ownerCall {}, executor);
            }

            // The transition: from v0.35.0 and the release the CTM is on, to v0.36.0.
            l1.answer(
                TRANSITION,
                CTMTransitionView::getManifestCall {},
                TransitionManifest {
                    fromRelease: FROM_RELEASE,
                    newRelease: NEW_RELEASE,
                    chainUpgradeEngine: engine(),
                    oldProtocolVersionDeadline: U256::ZERO,
                    upgradeTimestamp: U256::ZERO,
                    l2Plan: AuthoredL2Plan {
                        delegateBytecodeInfo: Bytes::new(),
                        extraBytecodeInfos: Vec::new(),
                        delegateComposer: Address::ZERO,
                    },
                },
            );
            l1.answer(
                TRANSITION,
                CTMTransitionView::oldProtocolVersionCall {},
                V35,
            );
            l1.answer(
                TRANSITION,
                CTMTransitionView::newProtocolVersionCall {},
                V36,
            );
            if let Some(name) = self.engine {
                l1.code(engine(), &chain_engine_runtime(name));
            }

            // The CTM: registered on the reviewed Bridgehub or not, built over `built_over`,
            // owned by its executor with nobody nominated, at the transition's departure, and
            // naming `TIMELOCK`.
            l1.answer(
                BRIDGEHUB,
                BridgehubView::chainTypeManagerIsRegisteredCall {
                    _chainTypeManager: CTM,
                },
                self.registered,
            );
            l1.answer(CTM, CtmView::BRIDGE_HUBCall {}, self.built_over);
            l1.answer(CTM, CtmView::ownerCall {}, CTM_EXECUTOR);
            l1.answer(CTM, CtmView::pendingOwnerCall {}, Address::ZERO);
            l1.answer(CTM, CtmView::protocolVersionCall {}, V35);
            l1.answer(CTM, CtmView::currentReleaseCall {}, FROM_RELEASE);
            l1.answer(CTM, CtmView::validatorTimelockPostV29Call {}, TIMELOCK);
            l1.answer(
                TIMELOCK,
                Ownable2StepView::ownerCall {},
                self.timelock_owner,
            );
            l1.answer(
                TIMELOCK,
                Ownable2StepView::pendingOwnerCall {},
                Address::ZERO,
            );

            // The ecosystem as each Bridgehub tells it: the reviewed one enumerates the CTM's
            // chain, the CTM's own enumerates none. The live force-deployment values are left
            // unanswered: the release they are held to is unread, so only where they are read
            // from matters.
            let (reviewed_root, ctms_root) = self.message_root;
            l1.answer(BRIDGEHUB, BridgehubView::messageRootCall {}, reviewed_root);
            l1.answer(CTMS_BRIDGEHUB, BridgehubView::messageRootCall {}, ctms_root);
            if let Some(reader) = self.core_reader_member {
                let router = if reader == "L1AssetRouter" {
                    READER_PROXY
                } else {
                    ROUTER_PROXY
                };
                l1.answer(BRIDGEHUB, BridgehubView::assetRouterCall {}, router);
                if reader == "L1NativeTokenVault" {
                    l1.answer(
                        router,
                        L1AssetRouterView::nativeTokenVaultCall {},
                        READER_PROXY,
                    );
                }
            }
            // The root row's proxy answers too, as the root a misplaced row names.
            if self.live_root_has_deprecated_getter {
                for (root, chain_id) in [reviewed_root, ROOT_PROXY]
                    .into_iter()
                    .flat_map(|root| [(root, U256::ZERO), (root, U256::from(CHAIN_ID))])
                {
                    l1.answer(
                        root,
                        L1MessageRootView::__DEPRECATED_interopEnabledCall { _chainId: chain_id },
                        self.legacy_interop_enabled,
                    );
                }
            }
            l1.answer(
                BRIDGEHUB,
                BridgehubView::chainRegistrationSenderCall {},
                SENDER_PROXY,
            );
            if self.sender_compatible {
                l1.answer(
                    SENDER_PROXY,
                    ChainRegistrationSenderView::isChainFeatureEnabledCall {
                        _chainId: U256::ZERO,
                        _feature: INTEROP_FEATURE,
                    },
                    false,
                );
                l1.answer(
                    SENDER_PROXY,
                    ChainRegistrationSenderView::isChainFeatureEnabledCall {
                        _chainId: U256::from(CHAIN_ID),
                        _feature: INTEROP_FEATURE,
                    },
                    self.sender_interop_enabled,
                );
                l1.answer(
                    SENDER_PROXY,
                    ChainRegistrationSenderView::BRIDGE_HUBCall {},
                    BRIDGEHUB,
                );
                if self.sender_has_message_root {
                    l1.answer(
                        SENDER_PROXY,
                        ChainRegistrationSenderView::MESSAGE_ROOTCall {},
                        reviewed_root,
                    );
                }
            }
            let chain_id = U256::from(CHAIN_ID);
            l1.answer(
                BRIDGEHUB,
                BridgehubView::getAllZKChainChainIDsCall {},
                vec![chain_id],
            );
            l1.answer(
                CTMS_BRIDGEHUB,
                BridgehubView::getAllZKChainChainIDsCall {},
                Vec::<U256>::new(),
            );
            l1.answer(
                BRIDGEHUB,
                BridgehubView::chainTypeManagerCall { _chainId: chain_id },
                CTM,
            );
            l1.answer(
                CTM,
                CtmView::getProtocolVersionCall { _chainId: chain_id },
                self.chain_version,
            );

            let mut result = VerificationResult::default();
            let calls = [
                (self.core, core()),
                (self.infrastructure, infrastructure()),
                (self.transition, transition()),
            ]
            .into_iter()
            .filter_map(|(included, call)| included.then_some(call))
            .collect();
            verify(
                &l1.provider(),
                &ReviewedBuild::from_artifacts(
                    CodeIdentity::empty(),
                    [
                        ("DefaultUpgrade.sol", "DefaultUpgrade"),
                        ("V36Upgrade.sol", INTEROP_DA_EDGE_ENGINE),
                    ]
                    .into_iter()
                    .map(|(file, name)| {
                        (
                            file,
                            name,
                            Vec::new(),
                            chain_engine_runtime(name),
                            Vec::new(),
                        )
                    })
                    .collect(),
                ),
                &unread_genesis(),
                &package(calls, Vec::new()),
                Some(GOVERNANCE),
                &[SALT],
                &ReviewedEnv::for_test(None, Some(BRIDGEHUB)),
                &mut result,
            )
            .await
            .unwrap();
            (result, l1)
        }
    }

    /// The runtime the reviewed build holds for the chain upgrade engine `name`.
    fn chain_engine_runtime(name: &str) -> Vec<u8> {
        format!("the reviewed {name} runtime").into_bytes()
    }

    /// The v0.35.0 -> v0.36.0 edge through `verify` itself: a transition pinning `DefaultUpgrade`
    /// fails, one pinning `V36Upgrade` passes.
    #[tokio::test]
    async fn an_edge_into_v36_must_pin_the_interop_da_engine() {
        let run = |engine: &'static str| {
            ReviewedEcosystemRun {
                engine: Some(engine),
                ..ReviewedEcosystemRun::control()
            }
            .verify()
        };
        let (control, _) = run(INTEROP_DA_EDGE_ENGINE).await;
        // Only an identified engine has its construction held to a record.
        let identified = format!("chainUpgradeEngine at {} is new", engine());
        assert!(
            control.has_error(&identified) && !control.has_error("must pin"),
            "{:?}",
            control.error_messages
        );

        let (default, _) = run("DefaultUpgrade").await;
        assert_eq!(
            default.errors,
            control.errors + 1,
            "{:?}",
            default.error_messages
        );
        assert!(
            default.has_error(&format!(
                "the transition pins DefaultUpgrade, but an edge into v0.36 must pin \
                 {INTEROP_DA_EDGE_ENGINE}"
            )),
            "{:?}",
            default.error_messages
        );
    }

    /// Either new reader can be installed without the sender's row, but a v0.35.0 sender does
    /// not answer the feature getter.
    #[tokio::test]
    async fn a_reader_requires_a_compatible_live_sender_without_a_sender_row() {
        let all = ReviewedEcosystemRun::control();
        for reader in ["L1NativeTokenVault", "L1AssetRouter"] {
            let run = ReviewedEcosystemRun {
                core_reader_member: Some(reader),
                infrastructure: false,
                transition: false,
                ..all
            };
            let (compatible, l1) = run.verify().await;
            assert!(!compatible.has_error("does not answer isChainFeatureEnabled"));
            assert!(!compatible.has_error("cannot be discovered"), "{reader}");
            assert!(!compatible.has_error("initializeUpgrade"), "{reader}");
            assert!(l1.called::<BridgehubView::chainRegistrationSenderCall>(BRIDGEHUB));
            assert!(
                l1.called::<ChainRegistrationSenderView::isChainFeatureEnabledCall>(SENDER_PROXY)
            );

            let (old_sender, _) = ReviewedEcosystemRun {
                sender_compatible: false,
                ..run
            }
            .verify()
            .await;
            assert_eq!(old_sender.errors, compatible.errors + 1, "{reader}");
            assert!(old_sender.has_error("does not answer isChainFeatureEnabled"));

            let (old_sender_with_feature_getter, _) = ReviewedEcosystemRun {
                sender_has_message_root: false,
                ..run
            }
            .verify()
            .await;
            assert_eq!(
                old_sender_with_feature_getter.errors,
                compatible.errors + 1,
                "{reader}"
            );
            assert!(old_sender_with_feature_getter.has_error("does not answer MESSAGE_ROOT()"));

            let (migrating, l1) = ReviewedEcosystemRun {
                sender_compatible: false,
                migrating_sender: true,
                ..run
            }
            .verify()
            .await;
            assert!(!migrating.has_error("does not answer isChainFeatureEnabled"));
            assert!(
                !l1.called::<ChainRegistrationSenderView::isChainFeatureEnabledCall>(SENDER_PROXY)
            );
        }

        let (root_only, l1) = ReviewedEcosystemRun {
            sender_compatible: false,
            infrastructure: false,
            transition: false,
            ..all
        }
        .verify()
        .await;
        assert!(!root_only.has_error("does not answer isChainFeatureEnabled"));
        assert!(!l1.called::<ChainRegistrationSenderView::isChainFeatureEnabledCall>(SENDER_PROXY));
    }

    /// The v0.35.0 vault, router and sender call the root's `isInteropEnabled`, which the v0.36.0
    /// root drops: a leg that moves a v0.35.0 root carries all three, while a v0.36.x patch may
    /// move its root alone.
    #[tokio::test]
    async fn a_v35_message_root_moves_only_with_the_vault_router_and_sender() {
        let v35_root = ReviewedEcosystemRun {
            live_root_has_deprecated_getter: false,
            infrastructure: false,
            transition: false,
            ..ReviewedEcosystemRun::control()
        };
        let with_sender = ReviewedEcosystemRun {
            migrating_sender: true,
            ..v35_root
        };
        for (case, run, stranded) in [
            (
                "root only",
                v35_root,
                "L1NativeTokenVault, L1AssetRouter, ChainRegistrationSender",
            ),
            (
                "root and sender",
                with_sender,
                "L1NativeTokenVault, L1AssetRouter",
            ),
            (
                "root, sender and vault",
                ReviewedEcosystemRun {
                    core_reader_member: Some("L1NativeTokenVault"),
                    ..with_sender
                },
                "L1AssetRouter",
            ),
            (
                "root, sender and router",
                ReviewedEcosystemRun {
                    core_reader_member: Some("L1AssetRouter"),
                    ..with_sender
                },
                "L1NativeTokenVault",
            ),
        ] {
            let (stranding, l1) = run.verify().await;
            assert!(
                stranding.has_error(&format!(
                    "moves the v0.35.0 message root {ROOT_PROXY} without {stranded}:"
                )),
                "{case}: {:?}",
                stranding.error_messages
            );
            assert!(l1.called::<L1MessageRootView::__DEPRECATED_interopEnabledCall>(ROOT_PROXY));

            let (patch, _) = ReviewedEcosystemRun {
                live_root_has_deprecated_getter: true,
                ..run
            }
            .verify()
            .await;
            assert_eq!(
                stranding.errors,
                patch.errors + 1,
                "{case}: {:?}",
                stranding.error_messages
            );
            assert!(!patch.has_error("v0.35.0 message root"), "{case}");
        }
    }

    /// The v0.36.0 release leg: a v0.35.0 root moving with all three readers. The fixture's
    /// `core_reader_member` holds one reader, so this calls the check directly.
    #[tokio::test]
    async fn a_v35_message_root_moving_with_the_vault_router_and_sender_passes() {
        let l1 = KeyedL1::default();
        let mut rows = vec![inert(); L1_ECOSYSTEM_CONTRACTS.len()];
        for (member, proxy) in [
            ("L1MessageRoot", ROOT_PROXY),
            ("L1NativeTokenVault", READER_PROXY),
            ("L1AssetRouter", ROUTER_PROXY),
            ("ChainRegistrationSender", SENDER_PROXY),
        ] {
            let slot = L1_ECOSYSTEM_CONTRACTS
                .iter()
                .position(|m| *m == member)
                .unwrap();
            rows[slot] = ProxyUpgradeRow {
                proxy,
                expectedOldImpl: OLD_IMPL,
                implNew: NEW_IMPL,
                callInitializeUpgrade: false,
            };
        }
        let mut result = VerificationResult::default();
        verify_root_leaves_no_v35_reader(&l1.provider(), &mut result, Some(&rows), ROOT_PROXY)
            .await;
        assert!(
            !result.has_error("v0.35.0 message root"),
            "{:?}",
            result.error_messages
        );
    }

    /// A CTM-only v0.36.0 package installs no sender reader, so its verification must not depend
    /// on the old root's migration getter or a migrated sender.
    #[tokio::test]
    async fn a_ctm_only_upgrade_does_not_require_sender_migration() {
        let all = ReviewedEcosystemRun::control();
        for (case, run) in [
            (
                "CTM transition only",
                ReviewedEcosystemRun {
                    core: false,
                    infrastructure: false,
                    ..all
                },
            ),
            (
                "CTM implementation only",
                ReviewedEcosystemRun {
                    core: false,
                    transition: false,
                    infrastructure_swaps_ctm: true,
                    ..all
                },
            ),
        ] {
            let (result, l1) = ReviewedEcosystemRun {
                sender_compatible: false,
                live_root_has_deprecated_getter: false,
                ..run
            }
            .verify()
            .await;
            assert!(
                !result.has_error("does not answer __DEPRECATED_interopEnabled")
                    && !result.has_error("does not answer isChainFeatureEnabled"),
                "{case}: {:?}",
                result.error_messages
            );
            assert!(!l1.called::<L1MessageRootView::__DEPRECATED_interopEnabledCall>(ROOT_PROXY));
            assert!(
                !l1.called::<ChainRegistrationSenderView::isChainFeatureEnabledCall>(SENDER_PROXY)
            );
        }
    }

    /// The sender's required reinitializer reads the new root's deprecated getter. A sender-only
    /// core row on the v0.35.0 root cannot complete, even if no reader row is installed.
    #[tokio::test]
    async fn a_sender_only_row_requires_an_already_upgraded_message_root() {
        let run = ReviewedEcosystemRun {
            migrating_sender: true,
            core_swaps_root: false,
            infrastructure: false,
            transition: false,
            ..ReviewedEcosystemRun::control()
        };
        let (compatible, l1) = run.verify().await;
        assert!(!compatible.has_error("does not answer __DEPRECATED_interopEnabled"));
        assert!(l1.called::<L1MessageRootView::__DEPRECATED_interopEnabledCall>(ROOT_PROXY));

        let (old_root, _) = ReviewedEcosystemRun {
            live_root_has_deprecated_getter: false,
            ..run
        }
        .verify()
        .await;
        assert_eq!(old_root.errors, compatible.errors + 1);
        assert!(old_root.has_error("does not answer __DEPRECATED_interopEnabled"));
    }

    /// A v0.36.0 sender with the new ABI but without copied flags cannot safely serve readers.
    #[tokio::test]
    async fn a_live_sender_must_preserve_existing_interop_flags() {
        let run = ReviewedEcosystemRun {
            core_reader_member: Some("L1NativeTokenVault"),
            legacy_interop_enabled: true,
            sender_interop_enabled: true,
            infrastructure: false,
            transition: false,
            ..ReviewedEcosystemRun::control()
        };
        let (copied, _) = run.verify().await;
        assert!(!copied.has_error("old interop flag was not copied"));

        let (missing, _) = ReviewedEcosystemRun {
            sender_interop_enabled: false,
            ..run
        }
        .verify()
        .await;
        assert_eq!(missing.errors, copied.errors + 1);
        assert!(missing.has_error("old interop flag was not copied"));
    }

    /// applyRows skips a sender row already at implNew, including its initializer. The live
    /// sender must therefore have copied the old flags even when the package carries both rows.
    #[tokio::test]
    async fn an_already_applied_sender_row_must_have_copied_flags() {
        let run = ReviewedEcosystemRun {
            migrating_sender: true,
            sender_row_already_applied: true,
            legacy_interop_enabled: true,
            sender_interop_enabled: true,
            infrastructure: false,
            transition: false,
            ..ReviewedEcosystemRun::control()
        };
        let (copied, l1) = run.verify().await;
        assert!(!copied.has_error("old interop flag was not copied"));
        assert!(l1.called::<ChainRegistrationSenderView::isChainFeatureEnabledCall>(SENDER_PROXY));

        let (missing, _) = ReviewedEcosystemRun {
            sender_interop_enabled: false,
            ..run
        }
        .verify()
        .await;
        assert_eq!(missing.errors, copied.errors + 1);
        assert!(missing.has_error("old interop flag was not copied"));
    }

    /// Asserts that the ecosystem reads of `run` went to the reviewed Bridgehub, and none to
    /// [`CTMS_BRIDGEHUB`].
    fn assert_read_through_the_reviewed_bridgehub(run: &str, l1: &KeyedL1) {
        for (read, through_reviewed) in [
            (
                "the live force-deployment values",
                l1.called::<BridgehubView::MAX_NUMBER_OF_ZK_CHAINSCall>(BRIDGEHUB),
            ),
            (
                "the chain enumeration",
                l1.called::<BridgehubView::getAllZKChainChainIDsCall>(BRIDGEHUB),
            ),
            (
                "the ecosystem leg's slots",
                l1.called::<BridgehubView::messageRootCall>(BRIDGEHUB),
            ),
        ] {
            assert!(
                through_reviewed,
                "{run}: {read} must be read through the reviewed Bridgehub"
            );
        }
        assert_eq!(
            l1.selectors_called_on(CTMS_BRIDGEHUB),
            Vec::<[u8; 4]>::new(),
            "{run}: no read follows the CTM's BRIDGE_HUB()"
        );
    }

    /// F1 and OZ L-21, through `verify` itself: the CTM is held to the reviewed Bridgehub's
    /// registry, the ecosystem reads go through the reviewed Bridgehub even when the CTM names
    /// another, and a chain below v0.35.0 or a ValidatorTimelock outside governance fails. Each
    /// of these checks, removed or re-anchored on the CTM's `BRIDGE_HUB()`, fails an assertion.
    #[tokio::test]
    async fn the_upgrade_is_bound_to_the_reviewed_bridgehub() {
        let control_run = ReviewedEcosystemRun::control();
        let (control, l1) = control_run.verify().await;
        for finding in [
            "is not registered on the reviewed Bridgehub",
            "is built over Bridgehub",
            "names proxy",
            "the ValidatorTimelock",
            "has no upgrade path",
            "cannot be enumerated",
        ] {
            assert!(
                !control.has_error(finding),
                "control: {finding}: {:?}",
                control.error_messages
            );
        }
        assert_read_through_the_reviewed_bridgehub("control", &l1);

        let (built_over, l1) = ReviewedEcosystemRun {
            built_over: CTMS_BRIDGEHUB,
            ..control_run
        }
        .verify()
        .await;
        assert!(
            built_over.has_error(&format!(
                "the CTM {CTM} is built over Bridgehub {CTMS_BRIDGEHUB}, not the reviewed \
                 {BRIDGEHUB}"
            )),
            "{:?}",
            built_over.error_messages
        );
        assert_read_through_the_reviewed_bridgehub("built over another Bridgehub", &l1);
        assert_eq!(
            built_over.errors,
            control.errors + 1,
            "built over another Bridgehub: {:?}",
            built_over.error_messages
        );

        for (variant, run, finding) in [
            (
                "a CTM the reviewed Bridgehub does not register",
                ReviewedEcosystemRun {
                    registered: false,
                    ..control_run
                },
                format!("the CTM {CTM} is not registered on the reviewed Bridgehub {BRIDGEHUB}"),
            ),
            (
                "a message root the row does not name",
                ReviewedEcosystemRun {
                    message_root: (OTHER_PROXY, ROOT_PROXY),
                    ..control_run
                },
                format!("names proxy {ROOT_PROXY}, but the live L1MessageRoot is {OTHER_PROXY}"),
            ),
            (
                "a ValidatorTimelock governance does not hold",
                ReviewedEcosystemRun {
                    timelock_owner: STRANGER,
                    ..control_run
                },
                format!("the ValidatorTimelock {TIMELOCK} is owned by {STRANGER}"),
            ),
            (
                "a chain below v0.35.0",
                ReviewedEcosystemRun {
                    chain_version: U256::from(V29_1),
                    ..control_run
                },
                format!(
                    "chain {CHAIN_ID} is at v0.29.1: once the v0.36.0 CTM lands it has no upgrade \
                     path"
                ),
            ),
        ] {
            let (found, _) = run.verify().await;
            assert_eq!(
                found.errors,
                control.errors + 1,
                "{variant}: {:?}",
                found.error_messages
            );
            assert!(
                found.has_error(&finding),
                "{variant}: {:?}",
                found.error_messages
            );
        }
    }
}

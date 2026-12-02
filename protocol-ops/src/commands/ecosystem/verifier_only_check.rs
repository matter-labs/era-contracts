//! Built-in checks of a verifier-only upgrade (`prepare = "prepare-all"`, `verifier_only = true`,
//! see `common::upgrade_descriptor`), run by the generate / replay / deploy pipeline in place of
//! the `verify_fork` / `verify_chain` commands a forge-script upgrade declares.
//!
//! - [`check_chain`], read-only against the chain the deploy bundle was broadcast to: the four
//!   CREATE2 contracts of `ecosystem.toml` exist, the verifier carries the new VK in the env's
//!   flavour, and the stage validator and the governance timer are wired to this CTM and its
//!   owner. Before the governance stages ran the CTM must still be on the old version, after
//!   them on the new one with the new verifier.
//! - [`check_fork`], on a fork the deploy bundle was replayed on: the same, then governance
//!   stages 0/1/2 of `[governance_calls]` sent from the CTM's owner (the `Governance` contract or
//!   the ProtocolUpgradeHandler, impersonated), the committed per-chain bundles of
//!   `output/<env>/chain-upgrades/` when there are any, and the test chain creation, asserting
//!   the resulting L1 state.
//!
//! [`check_execution_matches`] ties the transactions whoever executes sends by hand
//! (`output/<env>/execution.json`) to those same `[governance_calls]`.

use std::fmt::Debug;
use std::fs;
use std::path::{Path, PathBuf};

use alloy::network::TransactionBuilder;
use alloy::primitives::{Address, Bytes, B256, U256};
use alloy::providers::Provider;
use alloy::rpc::types::TransactionRequest;
use alloy::sol_types::{SolCall, SolValue};
use anyhow::Context;

use crate::common::anvil::set_balance;
use crate::common::env_config::{EnvConfig, GovernanceKind};
use crate::common::ethereum::get_provider;
use crate::common::execution_runbook;
use crate::common::governance_calls::{
    decode_calls, GovernanceCall, ILegacyGovernance, GOVERNANCE_STAGES,
};
use crate::common::l1_contracts;
use crate::common::logger;
use crate::common::tx_origin;

/// The manifest steps of a chain's two bundles, which name their files.
const SCHEDULE_STEP: &str = "chain.set-upgrade-timestamp";
const CUT_STEP: &str = "chain.upgrade";

alloy::sol! {
    #[sol(rpc)]
    interface IVerifierOnlyCtm {
        function owner() external view returns (address);
        function BRIDGE_HUB() external view returns (address);
        function protocolVersion() external view returns (uint256);
        function protocolVersionVerifier(uint256 _protocolVersion) external view returns (address);
        function protocolVersionIsActive(uint256 _protocolVersion) external view returns (bool);
        function upgradeCutHash(uint256 _protocolVersion) external view returns (bytes32);
        function initialCutHash() external view returns (bytes32);
        function initialForceDeploymentHash() external view returns (bytes32);
        function newChainCreationParamsBlock(uint256 _protocolVersion) external view returns (uint256);
        function defaultUpgrade() external view returns (address);
    }

    #[sol(rpc)]
    interface IVerifierOnlyVerifier {
        function verificationKeyHash() external view returns (bytes32);
        function PLONK_VERIFIER() external view returns (address);
        function IS_TESTNET_VERIFIER() external view returns (bool);
    }

    #[sol(rpc)]
    interface IVerifierOnlyStageValidator {
        function CHAIN_TYPE_MANAGER() external view returns (address);
        function NEW_PROTOCOL_VERSION() external view returns (uint256);
    }

    #[sol(rpc)]
    interface IVerifierOnlyTimer {
        function TIMER_GOVERNANCE() external view returns (address);
        function INITIAL_DELAY() external view returns (uint256);
        function deadline() external view returns (uint256);
    }

    #[sol(rpc)]
    interface IVerifierOnlyBridgehub {
        function chainAssetHandler() external view returns (address);
        function getZKChain(uint256 _chainId) external view returns (address);
    }

    #[sol(rpc)]
    interface IVerifierOnlyChainAssetHandler {
        function migrationPaused() external view returns (bool);
    }

    #[sol(rpc)]
    interface IVerifierOnlyChain {
        function getProtocolVersion() external view returns (uint256);
        function getVerifier() external view returns (address);
        function facetAddresses() external view returns (address[] memory);
        function getTotalBatchesCommitted() external view returns (uint256);
        function getTotalBatchesExecuted() external view returns (uint256);
    }

    #[sol(rpc)]
    interface IVerifierOnlyUpgradeHandler {
        function emergencyUpgradeBoard() external view returns (address);
    }

    /// How a ProtocolUpgradeHandler env executes the governance stages by hand; a legacy
    /// `Governance` env sends `ILegacyGovernance.execute`.
    #[sol(rpc)]
    interface IEmergencyUpgradeBoard {
        struct Call {
            address target;
            uint256 value;
            bytes data;
        }
        /// Once per stage. The guardians' and the security council's signatures are each
        /// `abi.encode(address[] signers, bytes[] signatures)`.
        function executeEmergencyUpgrade(
            Call[] calldata _calls,
            bytes32 _salt,
            bytes calldata _guardiansSignatures,
            bytes calldata _securityCouncilSignatures,
            bytes calldata _zkFoundationSignatures
        ) external;
        function ZK_FOUNDATION_SAFE() external view returns (address);
    }

    /// A member Safe of the Emergency Upgrade Board, approved on by its owner.
    interface IVerifierOnlySafe {
        function approveHash(bytes32 _hashToApprove) external;
    }
}

/// `NotAllBatchesExecuted()`: a chain with committed but unexecuted batches refuses the cut.
const NOT_ALL_BATCHES_EXECUTED: &str = "f9ba09d6";

/// What the checks read from the prepare's `ecosystem.toml` and the upgrade's `<env>.toml` input.
struct Expected {
    ctm: Address,
    verifier: Address,
    verifier_plonk: Address,
    stage_validator: Address,
    timer: Address,
    old_version: U256,
    new_version: U256,
    vk_hash: B256,
    default_upgrade: Address,
    testnet_verifier: bool,
    timer_initial_delay: U256,
    ecosystem: toml::Table,
}

impl Expected {
    fn load(ecosystem_toml: &Path, upgrade_input: &Path) -> anyhow::Result<Self> {
        let ecosystem = read_toml(ecosystem_toml)?;
        let input = read_toml(upgrade_input)?;
        Ok(Self {
            ctm: address(&ecosystem, "state_transition.chain_type_manager_proxy")?,
            verifier: address(&ecosystem, "state_transition.verifier_addr")?,
            verifier_plonk: address(&ecosystem, "state_transition.verifier_plonk_addr")?,
            stage_validator: address(&ecosystem, "deployed_addresses.upgrade_stage_validator")?,
            timer: address(&ecosystem, "deployed_addresses.l1_governance_upgrade_timer")?,
            old_version: uint(&ecosystem, "contracts_config.old_protocol_version")?,
            new_version: uint(&ecosystem, "contracts_config.new_protocol_version")?,
            vk_hash: string(&ecosystem, "verification_key.new_vk_hash")?
                .parse()
                .context("verification_key.new_vk_hash")?,
            default_upgrade: address(
                &ecosystem,
                "state_transition.ctm_stored_default_upgrade_addr",
            )?,
            testnet_verifier: lookup(&input, "testnet_verifier")?
                .as_bool()
                .with_context(|| {
                    format!(
                        "{}: testnet_verifier is not a bool",
                        upgrade_input.display()
                    )
                })?,
            timer_initial_delay: uint(&input, "governance_upgrade_timer_initial_delay")?,
            ecosystem,
        })
    }
}

/// Collects every failed assertion, so one run reports them all.
#[derive(Default)]
struct Report {
    failures: Vec<String>,
}

impl Report {
    fn check<T: PartialEq + Debug>(&mut self, what: &str, actual: T, expected: T) {
        if actual == expected {
            logger::info(format!("  OK   {what}"));
        } else {
            self.fail(format!("{what}: expected {expected:?}, got {actual:?}"));
        }
    }

    fn fail(&mut self, message: String) {
        logger::warn(format!("FAIL: {message}"));
        self.failures.push(message);
    }

    fn finish(self, what: &str) -> anyhow::Result<()> {
        anyhow::ensure!(
            self.failures.is_empty(),
            "{what} failed:\n  {}",
            self.failures.join("\n  ")
        );
        logger::success(format!("{what} passed"));
        Ok(())
    }
}

/// Read-only check of the deployments on the chain the bundle was broadcast to.
///
/// `fork_block_pinned`: the bundle was generated at a pinned L1 height, as a rehearsal on an
/// environment that has since taken the upgrade with other contracts. The CTM then points at
/// those, so a different verifier for the new version is only reported. A bundle generated at
/// the tip cannot get there: its prepare requires the CTM on the old version.
pub async fn check_chain(
    rpc_url: &str,
    ecosystem_toml: &Path,
    upgrade_input: &Path,
    fork_block_pinned: bool,
) -> anyhow::Result<()> {
    logger::step("verifier-only deployment check (read-only)");
    let expected = Expected::load(ecosystem_toml, upgrade_input)?;
    let mut report = Report::default();
    check_deployments(rpc_url, &expected, &mut report).await?;
    let ctm = IVerifierOnlyCtm::new(expected.ctm, get_provider(rpc_url)?);
    // The governance stages may or may not have run; either is a valid state for the deployment.
    let version = ctm.protocolVersion().call().await?;
    if version == expected.new_version {
        logger::info("CTM is on the new version: the governance stages have run");
        let verifier = ctm
            .protocolVersionVerifier(expected.new_version)
            .call()
            .await?;
        check_new_version_verifier(&mut report, verifier, expected.verifier, fork_block_pinned);
    } else {
        report.check(
            "CTM still on the old version (governance not run yet)",
            version,
            expected.old_version,
        );
    }
    report.finish("verifier-only deployment check")
}

/// The CTM's verifier for the new version is this deployment's; with `fork_block_pinned` (see
/// [`check_chain`]) another one is only reported.
fn check_new_version_verifier(
    report: &mut Report,
    verifier: Address,
    expected: Address,
    fork_block_pinned: bool,
) {
    if fork_block_pinned && verifier != expected {
        logger::warn(format!(
            "CTM verifier for the new version is {verifier:#x}, not this deployment's {expected:#x}: \
             the bundle was generated at a pinned fork block, and the environment took the \
             upgrade with other contracts"
        ));
    } else {
        report.check("CTM verifier for the new version", verifier, expected);
    }
}

/// The upgrade rehearsed on a fork on which the deploy bundle was replayed. Sends impersonated
/// transactions, so it leaves the fork upgraded.
pub async fn check_fork(
    rpc_url: &str,
    env: &str,
    ecosystem_toml: &Path,
    upgrade_input: &Path,
    chain_bundles: &Path,
) -> anyhow::Result<()> {
    logger::step("verifier-only upgrade rehearsal");
    let expected = Expected::load(ecosystem_toml, upgrade_input)?;
    let provider = get_provider(rpc_url)?;
    let ctm = IVerifierOnlyCtm::new(expected.ctm, provider.clone());
    let mut report = Report::default();

    // ── 1. deployments, before governance
    check_deployments(rpc_url, &expected, &mut report).await?;
    report.check(
        "CTM on the old version before governance",
        ctm.protocolVersion().call().await?,
        expected.old_version,
    );
    report.check(
        "CTM stored default upgrade unchanged",
        ctm.defaultUpgrade().call().await?,
        expected.default_upgrade,
    );
    let initial_cut_hash = ctm.initialCutHash().call().await?;
    let force_deployment_hash = ctm.initialForceDeploymentHash().call().await?;

    // ── 2. governance stages 0/1/2, from the CTM's owner
    let owner = ctm.owner().call().await?;
    for stage in 0..GOVERNANCE_STAGES {
        let calls = decode_calls(string(
            &expected.ecosystem,
            &format!("governance_calls.stage{stage}_calls"),
        )?)
        .with_context(|| format!("governance_calls.stage{stage}_calls"))?;
        for (i, call) in calls.iter().enumerate() {
            let what = format!("stage {stage} call {} to {:#x}", i + 1, call.target);
            match send(rpc_url, owner, call.target, call.value, call.data.clone()).await {
                Ok(()) => logger::info(format!("  OK   {what} (as the CTM owner {owner:#x})")),
                Err(error) => report.fail(format!("{what}: {error:#}")),
            }
        }
    }
    let timer = IVerifierOnlyTimer::new(expected.timer, provider.clone());
    report.check(
        "upgrade timer started",
        timer.deadline().call().await? != U256::ZERO,
        true,
    );
    report.check(
        "CTM protocolVersion",
        ctm.protocolVersion().call().await?,
        expected.new_version,
    );
    report.check(
        "CTM verifier for the new version",
        ctm.protocolVersionVerifier(expected.new_version)
            .call()
            .await?,
        expected.verifier,
    );
    let cut = hex_bytes(string(&expected.ecosystem, "chain_upgrade_diamond_cut")?)
        .context("chain_upgrade_diamond_cut")?;
    report.check(
        "CTM stored cut = chain_upgrade_diamond_cut",
        ctm.upgradeCutHash(expected.old_version).call().await?,
        alloy::primitives::keccak256(&cut),
    );
    report.check(
        "old version still active",
        ctm.protocolVersionIsActive(expected.old_version)
            .call()
            .await?,
        true,
    );
    report.check(
        "creation cut unchanged",
        ctm.initialCutHash().call().await?,
        initial_cut_hash,
    );
    report.check(
        "force deployments unchanged",
        ctm.initialForceDeploymentHash().call().await?,
        force_deployment_hash,
    );
    report.check(
        "creation params carried to the new version",
        ctm.newChainCreationParamsBlock(expected.new_version)
            .call()
            .await?,
        ctm.newChainCreationParamsBlock(expected.old_version)
            .call()
            .await?,
    );
    let bridgehub = IVerifierOnlyBridgehub::new(ctm.BRIDGE_HUB().call().await?, provider.clone());
    let chain_asset_handler = IVerifierOnlyChainAssetHandler::new(
        bridgehub.chainAssetHandler().call().await?,
        provider.clone(),
    );
    report.check(
        "migrations unpaused again",
        chain_asset_handler.migrationPaused().call().await?,
        false,
    );

    // ── 3. the committed per-chain bundles
    let asserter = EnvConfig::load(env)?.tx_origin_asserter();
    check_chain_bundles(rpc_url, &expected, asserter, chain_bundles, &mut report).await?;

    // ── 4. a chain created after the upgrade
    let caller = address(
        &expected.ecosystem,
        "test_upgrade_calls.test_create_chain_zkos_caller",
    )?;
    let calls = decode_calls(string(
        &expected.ecosystem,
        "test_upgrade_calls.test_create_chain_zkos",
    )?)
    .context("test_upgrade_calls.test_create_chain_zkos")?;
    anyhow::ensure!(
        calls.len() == 1 && calls[0].data.len() >= 36,
        "test_create_chain_zkos must be one createNewChain call"
    );
    let chain_id = U256::from_be_slice(&calls[0].data[4..36]);
    match send(
        rpc_url,
        caller,
        calls[0].target,
        calls[0].value,
        calls[0].data.clone(),
    )
    .await
    {
        Ok(()) => {
            logger::info(format!("  OK   test createNewChain({chain_id})"));
            let chain = IVerifierOnlyChain::new(
                bridgehub.getZKChain(chain_id).call().await?,
                provider.clone(),
            );
            report.check(
                "new chain protocolVersion",
                chain.getProtocolVersion().call().await?,
                expected.new_version,
            );
            report.check(
                "new chain verifier",
                chain.getVerifier().call().await?,
                expected.verifier,
            );
        }
        Err(error) => report.fail(format!("test chain creation: {error:#}")),
    }

    report.finish("verifier-only upgrade rehearsal")
}

/// The four contracts exist and are wired as the upgrade expects.
async fn check_deployments(
    rpc_url: &str,
    expected: &Expected,
    report: &mut Report,
) -> anyhow::Result<()> {
    let provider = get_provider(rpc_url)?;
    for (name, address) in [
        ("ZKsyncOSVerifierPlonk", expected.verifier_plonk),
        ("verifier", expected.verifier),
        ("UpgradeStageValidator", expected.stage_validator),
        ("GovernanceUpgradeTimer", expected.timer),
    ] {
        let code = provider
            .get_code_at(address)
            .await
            .with_context(|| format!("eth_getCode({address:#x})"))?;
        report.check(
            &format!("{name} deployed at {address:#x}"),
            !code.is_empty(),
            true,
        );
    }
    let verifier = IVerifierOnlyVerifier::new(expected.verifier, provider.clone());
    report.check(
        "verifier VK",
        verifier.verificationKeyHash().call().await?,
        expected.vk_hash,
    );
    report.check(
        "verifier wraps verifier_plonk",
        verifier.PLONK_VERIFIER().call().await?,
        expected.verifier_plonk,
    );
    // Only the testnet verifier declares `IS_TESTNET_VERIFIER`, and the production one reverts on
    // it: look for the selector in the dispatcher before calling.
    let verifier_code = provider
        .get_code_at(expected.verifier)
        .await
        .with_context(|| format!("eth_getCode({:#x})", expected.verifier))?;
    let selector = IVerifierOnlyVerifier::IS_TESTNET_VERIFIERCall::SELECTOR;
    let is_testnet_verifier = verifier_code.windows(selector.len()).any(|w| w == selector)
        && verifier.IS_TESTNET_VERIFIER().call().await?;
    report.check(
        "verifier flavour (testnet_verifier)",
        is_testnet_verifier,
        expected.testnet_verifier,
    );
    let validator = IVerifierOnlyStageValidator::new(expected.stage_validator, provider.clone());
    report.check(
        "stage validator CTM",
        validator.CHAIN_TYPE_MANAGER().call().await?,
        expected.ctm,
    );
    report.check(
        "stage validator version",
        validator.NEW_PROTOCOL_VERSION().call().await?,
        expected.new_version,
    );
    let timer = IVerifierOnlyTimer::new(expected.timer, provider.clone());
    let ctm = IVerifierOnlyCtm::new(expected.ctm, provider);
    report.check(
        "timer governance = CTM owner",
        timer.TIMER_GOVERNANCE().call().await?,
        ctm.owner().call().await?,
    );
    report.check(
        "timer initial delay",
        timer.INITIAL_DELAY().call().await?,
        expected.timer_initial_delay,
    );
    Ok(())
}

/// Per chain with bundles under `chain_bundles/<chain id>/`: its `chain.set-upgrade-timestamp`
/// bundle then its `chain.upgrade` one, both through the chain's ChainAdmin from its owner
/// ([`chain_bundle_txs`] for their `assertTxOrigin()`). A chain with committed but unexecuted
/// batches must refuse the cut (`NotAllBatchesExecuted`); every other chain must upgrade.
async fn check_chain_bundles(
    rpc_url: &str,
    expected: &Expected,
    asserter: Option<Address>,
    chain_bundles: &Path,
    report: &mut Report,
) -> anyhow::Result<()> {
    let chain_ids = committed_chain_ids(chain_bundles)?;
    if chain_ids.is_empty() {
        logger::info(format!(
            "No per-chain bundles in {} yet (generate-chain-upgrade-calldata.yaml writes them): chain step skipped",
            chain_bundles.display()
        ));
        return Ok(());
    }
    let provider = get_provider(rpc_url)?;
    for chain_id in chain_ids {
        let entry = |key: &str| format!("chain_upgrades.{chain_id}.{key}");
        let (Ok(chain), Ok(admin), Ok(owner)) = (
            address(&expected.ecosystem, &entry("chain")),
            address(&expected.ecosystem, &entry("chain_admin")),
            address(&expected.ecosystem, &entry("chain_admin_owner")),
        ) else {
            report.fail(format!(
                "chain {chain_id} has bundles but no [chain_upgrades.{chain_id}] in the ecosystem toml"
            ));
            continue;
        };
        let dir = chain_bundles.join(chain_id.to_string());
        let Some(
            [(timestamp_to, timestamp_data, timestamp_asserter), (cut_to, cut_data, cut_asserter)],
        ) = chain_bundle_txs(&dir, chain_id, asserter, report)
        else {
            continue;
        };
        if let Some(asserter) = timestamp_asserter.or(cut_asserter) {
            if let Err(error) = send_assertion(rpc_url, asserter).await {
                report.fail(format!(
                    "chain {chain_id} assertTxOrigin() on {asserter:#x} from an authorized origin: {error:#}"
                ));
            }
        }
        report.check(
            &format!("chain {chain_id} bundles go to its ChainAdmin"),
            (timestamp_to, cut_to),
            (admin, admin),
        );
        if let Ok(calldata) = string(&expected.ecosystem, &entry("chain_admin_calldata")) {
            report.check(
                &format!("chain {chain_id} cut bundle = chain_admin_calldata"),
                cut_data.clone(),
                hex_bytes(calldata)?,
            );
        }
        let zk_chain = IVerifierOnlyChain::new(chain, provider.clone());
        let facets_before = zk_chain.facetAddresses().call().await?;
        let committed = zk_chain.getTotalBatchesCommitted().call().await?;
        let executed = zk_chain.getTotalBatchesExecuted().call().await?;
        if let Err(error) = send(rpc_url, owner, admin, U256::ZERO, timestamp_data).await {
            report.fail(format!("chain {chain_id} setUpgradeTimestamp: {error:#}"));
            continue;
        }
        if committed == executed {
            match send(rpc_url, owner, admin, U256::ZERO, cut_data).await {
                Ok(()) => {
                    logger::info(format!(
                        "  OK   chain {chain_id} upgraded (batches {executed}/{committed} executed)"
                    ));
                    report.check(
                        &format!("chain {chain_id} protocolVersion"),
                        zk_chain.getProtocolVersion().call().await?,
                        expected.new_version,
                    );
                    report.check(
                        &format!("chain {chain_id} verifier"),
                        zk_chain.getVerifier().call().await?,
                        expected.verifier,
                    );
                    report.check(
                        &format!("chain {chain_id} facets unchanged"),
                        zk_chain.facetAddresses().call().await?,
                        facets_before,
                    );
                }
                Err(error) => report.fail(format!("chain {chain_id} upgrade: {error:#}")),
            }
        } else {
            let request = TransactionRequest::default()
                .with_from(owner)
                .with_to(admin)
                .with_input(cut_data);
            match provider.call(request).await {
                Err(error) if format!("{error:?}").contains(NOT_ALL_BATCHES_EXECUTED) => {
                    logger::info(format!(
                        "  OK   chain {chain_id} (batches {executed}/{committed} executed) refuses the cut with NotAllBatchesExecuted"
                    ));
                }
                other => report.fail(format!(
                    "chain {chain_id} (batches {executed}/{committed} executed): expected NotAllBatchesExecuted, got {other:?}"
                )),
            }
            report.check(
                &format!("chain {chain_id} still on the old version"),
                zk_chain.getProtocolVersion().call().await?,
                expected.old_version,
            );
        }
    }
    Ok(())
}

/// The `chain.set-upgrade-timestamp` and `chain.upgrade` bundles in `dir` ([`bundle_tx`]). Both or
/// neither end with `assertTxOrigin()`, and on `asserter`, the env's: the same owner sends both. A
/// pair without it passes: a chain whose own multisig executes is generated with
/// `--skip-tx-origin-assertion`, and so were bundles from before the step; `dev
/// check-tx-origin-assertion` gates generation instead. `None` when one cannot be read, which
/// `report` then holds.
fn chain_bundle_txs(
    dir: &Path,
    chain_id: u64,
    asserter: Option<Address>,
    report: &mut Report,
) -> Option<[(Address, Bytes, Option<Address>); 2]> {
    let bundles = match (bundle_tx(dir, SCHEDULE_STEP), bundle_tx(dir, CUT_STEP)) {
        (Ok(schedule), Ok(cut)) => [schedule, cut],
        (Err(error), _) | (_, Err(error)) => {
            report.fail(format!("chain {chain_id}: {error:#}"));
            return None;
        }
    };
    for (step, (_, _, bundle_asserter)) in [SCHEDULE_STEP, CUT_STEP].iter().zip(&bundles) {
        if bundle_asserter.is_some() {
            report.check(
                &format!("chain {chain_id} {step} bundle's assertTxOrigin() asserter"),
                *bundle_asserter,
                asserter,
            );
        }
    }
    let [(_, _, schedule_asserter), (_, _, cut_asserter)] = &bundles;
    if schedule_asserter.is_some() != cut_asserter.is_some() {
        report.fail(format!(
            "chain {chain_id}: only one of its bundles ends with assertTxOrigin()"
        ));
    }
    Some(bundles)
}

/// The numeric subdirectories of `chain_bundles`, sorted.
pub(crate) fn committed_chain_ids(chain_bundles: &Path) -> anyhow::Result<Vec<u64>> {
    if !chain_bundles.is_dir() {
        return Ok(Vec::new());
    }
    let mut ids = Vec::new();
    for entry in
        fs::read_dir(chain_bundles).with_context(|| format!("read {}", chain_bundles.display()))?
    {
        let entry = entry?;
        if entry.path().is_dir() {
            if let Some(id) = entry.file_name().to_str().and_then(|n| n.parse().ok()) {
                ids.push(id);
            }
        }
    }
    ids.sort_unstable();
    Ok(ids)
}

/// `assertTxOrigin()` on `asserter`, sent as the replays send it (`tx_origin::authorized_origin`).
async fn send_assertion(rpc_url: &str, asserter: Address) -> anyhow::Result<()> {
    let origin = tx_origin::authorized_origin(rpc_url, asserter).await?;
    send(
        rpc_url,
        origin,
        asserter,
        U256::ZERO,
        tx_origin::assertion_calldata(),
    )
    .await
}

/// The transaction of the one bundle in `dir` whose first step is `step` (named
/// `<index>_<step>_<sender>.safe.json`), and the `TxOriginAsserter` whose `assertTxOrigin()` follows
/// it when the bundle ends with one.
fn bundle_tx(dir: &Path, step: &str) -> anyhow::Result<(Address, Bytes, Option<Address>)> {
    let mut paths: Vec<PathBuf> = fs::read_dir(dir)
        .with_context(|| format!("read {}", dir.display()))?
        .filter_map(|entry| entry.ok().map(|e| e.path()))
        .filter(|path| {
            path.file_name()
                .and_then(|n| n.to_str())
                .and_then(|n| n.split_once('_'))
                .is_some_and(|(_, rest)| {
                    rest.starts_with(&format!("{step}_")) && rest.ends_with(".safe.json")
                })
        })
        .collect();
    let path = match paths.len() {
        1 => paths.remove(0),
        0 => anyhow::bail!("no {step} bundle in {}", dir.display()),
        _ => anyhow::bail!("several {step} bundles in {}", dir.display()),
    };
    let bundle: serde_json::Value = serde_json::from_str(
        &fs::read_to_string(&path).with_context(|| format!("read {}", path.display()))?,
    )
    .with_context(|| format!("parse {}", path.display()))?;
    let txs = bundle["transactions"]
        .as_array()
        .with_context(|| format!("{}: no transactions", path.display()))?;
    let tx = |index: usize| -> anyhow::Result<(Address, Bytes)> {
        let to = txs[index]["to"]
            .as_str()
            .with_context(|| format!("{}: no `to`", path.display()))?
            .parse()
            .with_context(|| format!("{}: `to`", path.display()))?;
        let data = hex_bytes(
            txs[index]["data"]
                .as_str()
                .with_context(|| format!("{}: no `data`", path.display()))?,
        )?;
        Ok((to, data))
    };
    let asserter = match txs.len() {
        1 => None,
        2 => {
            let (asserter, data) = tx(1)?;
            anyhow::ensure!(
                tx_origin::is_assertion(&data),
                "{}: the second transaction is not assertTxOrigin()",
                path.display()
            );
            Some(asserter)
        }
        _ => anyhow::bail!(
            "{}: expected one transaction, or one followed by assertTxOrigin()",
            path.display()
        ),
    };
    let (to, data) = tx(0)?;
    Ok((to, data, asserter))
}

/// Where the governance stages' transactions go, read from L1 by [`stages_executor`].
#[derive(Clone, Copy, Debug)]
pub enum StagesExecutor {
    /// The legacy `Governance`, sent `scheduleTransparent` then `execute` per stage by its owner.
    Governance { governance: Address, owner: Address },
    /// The ProtocolUpgradeHandler's Emergency Upgrade Board, sent `executeEmergencyUpgrade` per
    /// stage after the member Safes' `approveHash` txs.
    EmergencyBoard {
        board: Address,
        zk_foundation_safe: Address,
    },
}

/// The [`StagesExecutor`] of the ecosystem whose Bridgehub is `bridgehub`, by its owner.
pub async fn stages_executor(
    rpc_url: &str,
    bridgehub: Address,
    kind: GovernanceKind,
) -> anyhow::Result<StagesExecutor> {
    let owner = l1_contracts::resolve_governance(rpc_url, bridgehub).await?;
    Ok(match kind {
        GovernanceKind::Legacy => StagesExecutor::Governance {
            governance: owner,
            owner: l1_contracts::resolve_governance_owner(rpc_url, bridgehub).await?,
        },
        GovernanceKind::Puh => {
            let provider = get_provider(rpc_url)?;
            let board = IVerifierOnlyUpgradeHandler::new(owner, provider.clone())
                .emergencyUpgradeBoard()
                .call()
                .await
                .with_context(|| format!("emergencyUpgradeBoard() on {owner}"))?;
            let zk_foundation_safe = IEmergencyUpgradeBoard::new(board, provider)
                .ZK_FOUNDATION_SAFE()
                .call()
                .await
                .with_context(|| format!("ZK_FOUNDATION_SAFE() on {board}"))?;
            StagesExecutor::EmergencyBoard {
                board,
                zk_foundation_safe,
            }
        }
    })
}

/// The transactions whoever executes sends by hand (`source`, as `execution_runbook::load_txs`
/// reads it) do exactly stages 0-2 of `[governance_calls]` through `executor`, and nothing else:
/// one `Governance` operation (scheduled, then executed) or one emergency proposal (after one
/// `approveHash` on each Safe that signs it) per stage, in order, sending no value.
pub fn check_execution_matches(
    source: &Path,
    ecosystem_toml: &Path,
    executor: StagesExecutor,
) -> anyhow::Result<()> {
    let ecosystem = read_toml(ecosystem_toml)?;
    let mut expected = Vec::new();
    for stage in 0..GOVERNANCE_STAGES {
        expected.push(
            decode_calls(string(
                &ecosystem,
                &format!("governance_calls.stage{stage}_calls"),
            )?)
            .with_context(|| format!("governance_calls.stage{stage}_calls"))?,
        );
    }
    let mut executed: Vec<Vec<GovernanceCall>> = Vec::new();
    // Legacy: the operation scheduled and not yet executed. Board: the Safes approved on since
    // the last proposal.
    let mut scheduled = None;
    let mut approved = Vec::new();
    for (i, tx) in execution_runbook::load_txs(source)?.into_iter().enumerate() {
        let what = format!("{} tx {}", source.display(), i + 1);
        let (from, to, data) = (tx.from, tx.to, tx.data);
        anyhow::ensure!(tx.value.is_zero(), "{what} sends value {}", tx.value);
        match executor {
            StagesExecutor::Governance { governance, owner } => {
                anyhow::ensure!(
                    from == owner && to == governance,
                    "{what} goes from {from} to {to}, not from the owner {owner} to the Governance {governance}"
                );
                if let Ok(call) = ILegacyGovernance::scheduleTransparentCall::abi_decode(&data) {
                    anyhow::ensure!(
                        scheduled.is_none(),
                        "{what} schedules an operation before the one scheduled last is executed"
                    );
                    scheduled = Some(call._operation.abi_encode());
                } else if let Ok(call) = ILegacyGovernance::executeCall::abi_decode(&data) {
                    anyhow::ensure!(
                        scheduled.take() == Some(call._operation.abi_encode()),
                        "{what} executes an operation other than the one scheduled before it"
                    );
                    executed.push(call._operation.calls.into_iter().map(Into::into).collect());
                } else {
                    anyhow::bail!("{what} is neither Governance.scheduleTransparent nor execute");
                }
            }
            StagesExecutor::EmergencyBoard {
                board,
                zk_foundation_safe,
            } => {
                if let Ok(call) =
                    IEmergencyUpgradeBoard::executeEmergencyUpgradeCall::abi_decode(&data)
                {
                    anyhow::ensure!(
                        to == board,
                        "{what} executes on {to}, not the board {board}"
                    );
                    let mut signers = vec![zk_foundation_safe];
                    for signatures in [&call._guardiansSignatures, &call._securityCouncilSignatures]
                    {
                        let (members, _) =
                            <(Vec<Address>, Vec<Bytes>)>::abi_decode_params(signatures)
                                .with_context(|| format!("{what}: the signatures"))?;
                        signers.extend(members);
                    }
                    // One approval per signature, so the replay proves each approved hash.
                    signers.sort();
                    approved.sort();
                    anyhow::ensure!(
                        approved == signers,
                        "{what}: the approveHash txs before it go to {approved:?}, not once to each of its signers {signers:?}"
                    );
                    approved.clear();
                    executed.push(
                        call._calls
                            .into_iter()
                            .map(|c| GovernanceCall {
                                target: c.target,
                                value: c.value,
                                data: c.data.to_vec(),
                            })
                            .collect(),
                    );
                } else if IVerifierOnlySafe::approveHashCall::abi_decode(&data).is_ok() {
                    approved.push(to);
                } else {
                    anyhow::bail!("{what} is neither approveHash nor executeEmergencyUpgrade");
                }
            }
        }
    }
    anyhow::ensure!(
        scheduled.is_none() && approved.is_empty(),
        "{} ends before its last stage is executed",
        source.display()
    );
    anyhow::ensure!(
        executed.len() == expected.len(),
        "{} executes {} stage(s), not {}",
        source.display(),
        executed.len(),
        expected.len()
    );
    let key = |calls: &[GovernanceCall]| -> Vec<(Address, U256, Vec<u8>)> {
        calls
            .iter()
            .map(|c| (c.target, c.value, c.data.clone()))
            .collect()
    };
    for (stage, (executed, expected)) in executed.iter().zip(&expected).enumerate() {
        anyhow::ensure!(
            key(executed) == key(expected),
            "{} executes {} call(s) in stage {stage}, not the {} of [governance_calls] stage{stage}_calls",
            source.display(),
            executed.len(),
            expected.len()
        );
    }
    logger::success(format!(
        "{} executes exactly [governance_calls] stages 0-2 ({} calls) through {executor:?}",
        source.display(),
        expected.iter().map(Vec::len).sum::<usize>()
    ));
    Ok(())
}

/// Send `data` from `from` (impersonated, funded) and fail on a revert.
async fn send(
    rpc_url: &str,
    from: Address,
    to: Address,
    value: U256,
    data: impl Into<Bytes>,
) -> anyhow::Result<()> {
    set_balance(rpc_url, from).await?;
    let request = TransactionRequest::default()
        .with_from(from)
        .with_to(to)
        .with_value(value)
        .with_input(data.into());
    let receipt = get_provider(rpc_url)?
        .send_transaction(request)
        .await
        .context("rejected")?
        .get_receipt()
        .await
        .context("no receipt")?;
    anyhow::ensure!(receipt.status(), "reverted");
    Ok(())
}

pub(crate) fn read_toml(path: &Path) -> anyhow::Result<toml::Table> {
    let raw = fs::read_to_string(path).with_context(|| format!("read {}", path.display()))?;
    toml::from_str(&raw).with_context(|| format!("parse {}", path.display()))
}

fn lookup<'a>(table: &'a toml::Table, path: &str) -> anyhow::Result<&'a toml::Value> {
    let mut keys = path.split('.');
    let first = keys.next().unwrap_or_default();
    let mut value = table
        .get(first)
        .with_context(|| format!("{path} missing"))?;
    for key in keys {
        value = value.get(key).with_context(|| format!("{path} missing"))?;
    }
    Ok(value)
}

fn string<'a>(table: &'a toml::Table, path: &str) -> anyhow::Result<&'a str> {
    lookup(table, path)?
        .as_str()
        .with_context(|| format!("{path} is not a string"))
}

pub(crate) fn address(table: &toml::Table, path: &str) -> anyhow::Result<Address> {
    string(table, path)?
        .parse()
        .with_context(|| format!("{path} is not an address"))
}

pub(crate) fn uint(table: &toml::Table, path: &str) -> anyhow::Result<U256> {
    match lookup(table, path)? {
        toml::Value::Integer(n) => Ok(U256::from(
            u64::try_from(*n).with_context(|| format!("{path} is negative"))?,
        )),
        toml::Value::String(s) => s.parse().with_context(|| format!("{path} is not a number")),
        _ => anyhow::bail!("{path} is not a number"),
    }
}

fn hex_bytes(hex_str: &str) -> anyhow::Result<Bytes> {
    hex_str
        .parse()
        .with_context(|| format!("not hex: {hex_str:.20}…"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::common::governance_calls::{encode_calls, stage_operation};

    fn call(target: u8, data: &[u8]) -> GovernanceCall {
        GovernanceCall {
            target: Address::with_last_byte(target),
            value: U256::ZERO,
            data: data.to_vec(),
        }
    }

    fn sol(calls: &[GovernanceCall]) -> Vec<IEmergencyUpgradeBoard::Call> {
        calls
            .iter()
            .map(|c| IEmergencyUpgradeBoard::Call {
                target: c.target,
                value: c.value,
                data: c.data.clone().into(),
            })
            .collect()
    }

    #[test]
    fn only_a_pinned_fork_block_tolerates_another_verifier() {
        let (ours, other) = (Address::repeat_byte(1), Address::repeat_byte(2));
        for (verifier, pinned, fails) in [
            (ours, false, false),
            (ours, true, false),
            (other, false, true),
            (other, true, false),
        ] {
            let mut report = Report::default();
            check_new_version_verifier(&mut report, verifier, ours, pinned);
            assert_eq!(
                !report.failures.is_empty(),
                fails,
                "verifier {verifier}, pinned {pinned}"
            );
        }
    }

    /// An ecosystem toml with three stages, and the files that execute them.
    fn fixture(dir: &Path, stages: &[Vec<GovernanceCall>; 3]) -> PathBuf {
        let mut toml = String::from("[governance_calls]\n");
        for (i, calls) in stages.iter().enumerate() {
            toml += &format!(
                "stage{i}_calls = \"0x{}\"\n",
                alloy::hex::encode(encode_calls(calls))
            );
        }
        let path = dir.join("ecosystem.toml");
        fs::write(&path, toml).unwrap();
        path
    }

    fn write_json(dir: &Path, name: &str, value: serde_json::Value) -> PathBuf {
        let path = dir.join(name);
        fs::write(&path, value.to_string()).unwrap();
        path
    }

    fn hex(data: impl AsRef<[u8]>) -> String {
        format!("0x{}", alloy::hex::encode(data))
    }

    fn tx(from: Address, to: Address, data: impl AsRef<[u8]>) -> serde_json::Value {
        serde_json::json!({"from": from.to_string(), "to": to.to_string(), "data": hex(data)})
    }

    #[test]
    fn execution_must_do_exactly_the_governance_stages() {
        let dir = tempfile::tempdir().unwrap();
        let stages = [
            vec![call(1, b"a")],
            vec![call(2, b"b"), call(3, b"c")],
            vec![],
        ];
        let ecosystem = fixture(dir.path(), &stages);
        let all: Vec<_> = stages.iter().flatten().cloned().collect();
        let check = |name: &str, json: serde_json::Value, executor| {
            check_execution_matches(&write_json(dir.path(), name, json), &ecosystem, executor)
        };
        let simulator = |transactions: &[serde_json::Value]| -> serde_json::Value {
            transactions
                .iter()
                .map(|tx| {
                    let mut tx = tx.clone();
                    tx["description"] = "tx".into();
                    tx["network"] = "mainnet".into();
                    tx
                })
                .collect()
        };

        // A ProtocolUpgradeHandler env: per stage, approveHash on each Safe that signs the
        // emergency proposal, then the proposal.
        let (owner, board, zk_foundation_safe, guardian, council, handler) = (
            Address::repeat_byte(1),
            Address::repeat_byte(2),
            Address::repeat_byte(3),
            Address::repeat_byte(4),
            Address::repeat_byte(5),
            Address::repeat_byte(7),
        );
        let executor = StagesExecutor::EmergencyBoard {
            board,
            zk_foundation_safe,
        };
        let signed_by = |signer: Address| (vec![signer], vec![Bytes::new()]).abi_encode_params();
        let emergency = |calls: &[GovernanceCall]| {
            IEmergencyUpgradeBoard::executeEmergencyUpgradeCall {
                _calls: sol(calls),
                _salt: B256::ZERO,
                _guardiansSignatures: signed_by(guardian).into(),
                _securityCouncilSignatures: signed_by(council).into(),
                _zkFoundationSignatures: Bytes::new(),
            }
            .abi_encode()
        };
        let approve = |safe: Address| {
            tx(
                owner,
                safe,
                IVerifierOnlySafe::approveHashCall {
                    _hashToApprove: B256::ZERO,
                }
                .abi_encode(),
            )
        };
        let proposals = |proposals: &[&[GovernanceCall]]| -> Vec<serde_json::Value> {
            proposals
                .iter()
                .flat_map(|calls| {
                    [guardian, council, zk_foundation_safe]
                        .map(approve)
                        .into_iter()
                        .chain([tx(owner, board, emergency(calls))])
                })
                .collect()
        };
        let good = proposals(&[&stages[0], &stages[1], &stages[2]]);
        let file = |transactions: &[serde_json::Value]| {
            let transactions: Vec<_> = transactions
                .iter()
                .enumerate()
                .map(|(i, tx)| {
                    let mut tx = tx.clone();
                    tx["step"] = (i + 1).into();
                    tx["label"] = "tx".into();
                    tx
                })
                .collect();
            serde_json::json!({
                "emergency_upgrade_board": board.to_string(),
                "protocol_upgrade_handler": handler.to_string(),
                "owner": owner.to_string(),
                "transactions": transactions,
            })
        };
        check("board.json", file(&good), executor).unwrap();
        let altered = [call(1, b"x")];
        for (case, transactions) in [
            ("all stages in one proposal", proposals(&[&all, &[], &[]])),
            ("a stage missing", proposals(&[&stages[0], &stages[1]])),
            (
                "an altered call",
                proposals(&[&altered, &stages[1], &stages[2]]),
            ),
            (
                "a payment",
                [good.clone(), vec![tx(owner, guardian, [])]].concat(),
            ),
            (
                "a Safe approved twice",
                [vec![approve(zk_foundation_safe)], good.clone()].concat(),
            ),
            ("an approval missing", good[1..].to_vec()),
        ] {
            assert!(
                check("board.json", file(&transactions), executor).is_err(),
                "{case}"
            );
        }
        let mut bad = good.clone();
        bad[0]["to"] = owner.to_string().into();
        assert!(
            check("board.json", file(&bad), executor).is_err(),
            "approved on a non-signer"
        );
        let mut bad = good.clone();
        bad[0]["value"] = "1".into();
        assert!(check("board.json", file(&bad), executor).is_err(), "value");
        let mut bad = good.clone();
        bad[3]["to"] = owner.to_string().into();
        assert!(
            check("board.json", file(&bad), executor).is_err(),
            "executed elsewhere"
        );
        let mut bad = file(&good);
        bad["emergency_upgrade_board"] = owner.to_string().into();
        assert!(check("board.json", bad, executor).is_err(), "another board");
        let mut bad = file(&good);
        bad["bundles"] = serde_json::json!(["bundle.json"]);
        assert!(check("board.json", bad, executor).is_err(), "bundles too");
        assert!(
            check(
                "board.json",
                serde_json::json!({"transactions": simulator(&good), "bundles": ["bundle.json"]}),
                executor
            )
            .is_err(),
            "a manifest"
        );
        check("board-list.json", simulator(&good), executor).unwrap();
        assert!(
            check(
                "board-list.json",
                simulator(&[good.clone(), vec![approve(guardian)]].concat()),
                executor
            )
            .is_err(),
            "an approval left over"
        );

        // A Governance env: per stage, the operation scheduled, then executed, by the owner.
        let governance = Address::repeat_byte(6);
        let executor = StagesExecutor::Governance { governance, owner };
        let operation = |calls: &[GovernanceCall], salt: B256, stage: usize| {
            stage_operation(&hex(encode_calls(calls)), salt, stage as u64, U256::ZERO).unwrap()
        };
        let operations = |stages: &[&[GovernanceCall]]| -> Vec<serde_json::Value> {
            stages
                .iter()
                .enumerate()
                .flat_map(|(stage, calls)| {
                    let operation = operation(calls, B256::ZERO, stage);
                    [
                        tx(owner, governance, operation.schedule),
                        tx(owner, governance, operation.execute),
                    ]
                })
                .collect()
        };
        let good = operations(&[&stages[0], &stages[1], &stages[2]]);
        check("gov.json", simulator(&good), executor).unwrap();
        let stray = tx(
            owner,
            governance,
            operation(&altered, B256::ZERO, 0).schedule,
        );
        let resalted = tx(
            owner,
            governance,
            operation(&stages[0], B256::repeat_byte(1), 0).execute,
        );
        for (case, transactions) in [
            (
                "another call",
                [good.clone(), vec![tx(owner, governance, b"other")]].concat(),
            ),
            ("not scheduled", good[1..].to_vec()),
            (
                "a schedule overwritten",
                [vec![stray.clone()], good.clone()].concat(),
            ),
            ("a schedule left over", [good.clone(), vec![stray]].concat()),
            (
                "another operation executed",
                [vec![good[0].clone(), resalted], good[2..].to_vec()].concat(),
            ),
        ] {
            assert!(
                check("gov.json", simulator(&transactions), executor).is_err(),
                "{case}"
            );
        }
        let mut bad = good.clone();
        bad.swap(1, 2);
        assert!(
            check("gov.json", simulator(&bad), executor).is_err(),
            "out of order"
        );
        let mut bad = good.clone();
        bad[1]["from"] = governance.to_string().into();
        assert!(
            check("gov.json", simulator(&bad), executor).is_err(),
            "another sender"
        );
        let mut bad = good.clone();
        bad[1]["to"] = owner.to_string().into();
        assert!(
            check("gov.json", simulator(&bad), executor).is_err(),
            "executed elsewhere"
        );
        let mut bad = good.clone();
        bad[0]["value"] = "1".into();
        assert!(
            check("gov.json", simulator(&bad), executor).is_err(),
            "value"
        );
        let bad = operations(&[&all, &[], &[]]);
        assert!(
            check("gov.json", simulator(&bad), executor).is_err(),
            "one operation"
        );
        assert!(
            check(
                "board.json",
                file(&proposals(&[&stages[0], &stages[1], &stages[2]])),
                executor
            )
            .is_err(),
            "a board file"
        );
    }

    /// The committed runbooks of v0.33.2: testnet's emergency proposals, zksync-os-mainnet's
    /// Governance operations, each checked against its own executor and broken as a reviewer did.
    #[test]
    fn committed_executions_do_exactly_their_stages() {
        let output = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../l1-contracts/upgrade-envs/v0.33.2-verifier/output");
        let dir = tempfile::tempdir().unwrap();
        let read = |env: &str| -> serde_json::Value {
            serde_json::from_str(
                &fs::read_to_string(output.join(env).join("execution.json")).unwrap(),
            )
            .unwrap()
        };
        let check = |env: &str, json: serde_json::Value, executor| {
            check_execution_matches(
                &write_json(dir.path(), "execution.json", json),
                &output.join(env).join("ecosystem.toml"),
                executor,
            )
        };
        let eoa = Address::repeat_byte(1).to_string();

        let testnet = read("testnet");
        let txs = testnet["transactions"].as_array().unwrap();
        let address = |value: &serde_json::Value| value.as_str().unwrap().parse().unwrap();
        let executor = StagesExecutor::EmergencyBoard {
            board: address(&testnet["emergency_upgrade_board"]),
            zk_foundation_safe: address(
                &txs.iter()
                    .find(|tx| tx["label"] == "STAGE 0 ZK_FOUNDATION")
                    .unwrap()["to"],
            ),
        };
        check("testnet", testnet.clone(), executor).unwrap();
        let mut paid = testnet.clone();
        let mut payment = txs[0].clone();
        payment["to"] = eoa.clone().into();
        payment["data"] = "0x".into();
        payment["value"] = "1".into();
        paid["transactions"].as_array_mut().unwrap().push(payment);
        assert!(check("testnet", paid, executor).is_err(), "a payment");
        let mut redirected = testnet.clone();
        redirected["emergency_upgrade_board"] = eoa.clone().into();
        for tx in redirected["transactions"].as_array_mut().unwrap() {
            if tx["label"].as_str().unwrap().ends_with("EXECUTE") {
                tx["to"] = eoa.clone().into();
            }
        }
        assert!(
            check("testnet", redirected, executor).is_err(),
            "executed elsewhere"
        );

        let mainnet = read("zksync-os-mainnet");
        let executor = StagesExecutor::Governance {
            governance: address(&mainnet[0]["to"]),
            owner: address(&mainnet[0]["from"]),
        };
        check("zksync-os-mainnet", mainnet.clone(), executor).unwrap();
        let mut paid = mainnet.clone();
        let mut payment = mainnet[0].clone();
        payment["to"] = eoa.into();
        payment["data"] = "0x".into();
        payment["value"] = "1".into();
        paid.as_array_mut().unwrap().push(payment);
        assert!(
            check("zksync-os-mainnet", paid, executor).is_err(),
            "a payment"
        );
    }

    #[test]
    fn reads_chain_bundles() {
        let dir = tempfile::tempdir().unwrap();
        assert!(committed_chain_ids(&dir.path().join("missing"))
            .unwrap()
            .is_empty());
        for id in ["27271", "2727", "README.md"] {
            fs::create_dir_all(dir.path().join(id)).unwrap();
        }
        assert_eq!(committed_chain_ids(dir.path()).unwrap(), vec![2727, 27271]);
        let target = Address::with_last_byte(7);
        write_json(
            &dir.path().join("2727"),
            "02_chain.upgrade_0x1.safe.json",
            serde_json::json!({"transactions": [{"to": format!("{target:#x}"), "data": "0xbeef"}]}),
        );
        let (to, data, asserter) = bundle_tx(&dir.path().join("2727"), CUT_STEP).unwrap();
        assert_eq!((to, data.to_vec()), (target, vec![0xbe, 0xef]));
        assert_eq!(asserter, None);
        assert!(bundle_tx(&dir.path().join("2727"), SCHEDULE_STEP).is_err());
    }

    /// A bundle is found by its step, not its index: without `upgrade_timestamp` the chain workflow
    /// writes the cut as `01_`.
    #[test]
    fn a_chain_bundle_is_found_by_its_step() {
        let dir = tempfile::tempdir().unwrap();
        let tx = |byte: u8| {
            serde_json::json!({"transactions": [
                {"to": format!("{:#x}", Address::with_last_byte(7)), "data": format!("0x{byte:02x}")}
            ]})
        };
        write_json(dir.path(), "01_chain.upgrade_0x1.safe.json", tx(1));
        write_json(dir.path(), "manifest.json", serde_json::json!({}));
        // A step whose name extends this one is another step.
        write_json(dir.path(), "04_chain.upgrade-other_0x1.safe.json", tx(4));

        assert_eq!(bundle_tx(dir.path(), CUT_STEP).unwrap().1.to_vec(), [1]);
        let error = bundle_tx(dir.path(), SCHEDULE_STEP).unwrap_err();
        assert!(format!("{error}").starts_with("no chain.set-upgrade-timestamp bundle in"));

        write_json(
            dir.path(),
            "02_chain.set-upgrade-timestamp_0x1.safe.json",
            tx(2),
        );
        assert_eq!(
            bundle_tx(dir.path(), SCHEDULE_STEP).unwrap().1.to_vec(),
            [2]
        );
        assert_eq!(bundle_tx(dir.path(), CUT_STEP).unwrap().1.to_vec(), [1]);

        // A second run into the same directory appends to it: which cut is meant is unclear.
        write_json(dir.path(), "03_chain.upgrade_0x1.safe.json", tx(3));
        let error = bundle_tx(dir.path(), CUT_STEP).unwrap_err();
        assert!(format!("{error}").starts_with("several chain.upgrade bundles in"));
    }

    #[test]
    fn a_chain_bundles_assertion_must_be_on_the_envs_asserter() {
        let dir = tempfile::tempdir().unwrap();
        let admin_tx = serde_json::json!({"to": format!("{:#x}", Address::with_last_byte(7)), "data": "0xbeef"});
        let asserter = Address::with_last_byte(9);
        let other = Address::with_last_byte(8);
        let assertion =
            |on: Address| serde_json::json!({"to": format!("{on:#x}"), "data": "0xeafb2ef3"});
        let write = |schedule: Option<Address>, cut: Option<Address>| {
            for (name, on) in [
                ("01_chain.set-upgrade-timestamp_0x1.safe.json", schedule),
                ("02_chain.upgrade_0x1.safe.json", cut),
            ] {
                let mut transactions = vec![admin_tx.clone()];
                transactions.extend(on.map(assertion));
                write_json(
                    dir.path(),
                    name,
                    serde_json::json!({ "transactions": transactions }),
                );
            }
        };
        let failures = |asserter: Option<Address>| {
            let mut report = Report::default();
            assert!(chain_bundle_txs(dir.path(), 5790, asserter, &mut report).is_some());
            report.failures
        };

        // Neither bundle carries it (`--skip-tx-origin-assertion`, or from before the step).
        write(None, None);
        assert!(failures(Some(asserter)).is_empty());
        assert!(failures(None).is_empty());

        write(Some(asserter), Some(asserter));
        assert!(failures(Some(asserter)).is_empty());
        // Another asserter, or none in the env: both bundles name one they should not.
        for env_asserter in [Some(other), None] {
            let wrong = failures(env_asserter);
            assert_eq!(wrong.len(), 2);
            assert!(wrong[0].starts_with("chain 5790 chain.set-upgrade-timestamp bundle's"));
            assert!(wrong[1].starts_with("chain 5790 chain.upgrade bundle's"));
        }

        write(Some(other), Some(asserter));
        let schedule = failures(Some(asserter));
        assert_eq!(schedule.len(), 1);
        assert!(schedule[0].starts_with("chain 5790 chain.set-upgrade-timestamp bundle's"));

        // The same owner sends both, so one without the call is a generation mistake.
        write(None, Some(asserter));
        let mixed = failures(Some(asserter));
        assert_eq!(mixed.len(), 1);
        assert!(mixed[0].starts_with("chain 5790: only one of its bundles"));

        // A missing bundle fails the chain instead of the whole rehearsal.
        fs::remove_file(
            dir.path()
                .join("01_chain.set-upgrade-timestamp_0x1.safe.json"),
        )
        .unwrap();
        let mut report = Report::default();
        assert!(chain_bundle_txs(dir.path(), 5790, Some(asserter), &mut report).is_none());
        assert_eq!(report.failures.len(), 1);
    }

    #[test]
    fn a_chain_bundle_may_end_with_the_tx_origin_assertion() {
        let dir = tempfile::tempdir().unwrap();
        let target = Address::with_last_byte(7);
        let asserter = Address::with_last_byte(9);
        let admin_tx = serde_json::json!({"to": format!("{target:#x}"), "data": "0xbeef"});
        let assertion = serde_json::json!({"to": format!("{asserter:#x}"), "data": "0xeafb2ef3"});
        write_json(
            dir.path(),
            "02_chain.upgrade_0x1.safe.json",
            serde_json::json!({"transactions": [admin_tx, assertion]}),
        );
        let (to, data, read_asserter) = bundle_tx(dir.path(), CUT_STEP).unwrap();
        assert_eq!((to, data.to_vec()), (target, vec![0xbe, 0xef]));
        assert_eq!(read_asserter, Some(asserter));

        // Any other second transaction, or a third one, is refused.
        write_json(
            dir.path(),
            "01_chain.set-upgrade-timestamp_0x1.safe.json",
            serde_json::json!({"transactions": [admin_tx, admin_tx]}),
        );
        assert!(bundle_tx(dir.path(), SCHEDULE_STEP).is_err());
        write_json(
            dir.path(),
            "02_chain.upgrade_0x1.safe.json",
            serde_json::json!({"transactions": [admin_tx, assertion, assertion]}),
        );
        assert!(bundle_tx(dir.path(), CUT_STEP).is_err());
    }
}

use alloy::{
    hex::{self, FromHex},
    primitives::{Address, Bytes, FixedBytes},
    sol,
    sol_types::SolCall,
};
use console::style;
use serde::Deserialize;
use std::fmt::{self, Display};
use std::fs;
use std::panic::Location;

use crate::{
    commands::ecosystem::verify_upgrade::VerifyUpgradeEnv,
    upgrade_verification::{
        artifacts::{CtmFlavor, EcosystemUpgradeArtifact},
        versions::v33::utils::{
            address_verifier::AddressVerifier,
            apply_l2_to_l1_alias,
            bytecode_verifier::BytecodeVerifier,
            get_contents_from_github,
            network_verifier::{Bridgehub as BridgehubContract, NetworkVerifier},
            repo_relative_path,
        },
    },
};

sol! {
    function transparentProxyConstructor(address impl, address initialAdmin, bytes memory initCalldata);
}

/// Holds various verifiers and configuration parameters.
pub(crate) struct Verifiers {
    pub env: VerifyUpgradeEnv,
    pub bridgehub_address: Address,
    pub bridgehub_owner: Address,
    pub address_verifier: AddressVerifier,
    pub bytecode_verifier: BytecodeVerifier,
    pub network_verifier: NetworkVerifier,
    pub zksync_os_genesis_config: GenesisConfig,
    /// Era chain id from the env's upgrade input TOML. Consumed only by the
    /// PUH/Guardians checks (`ERA_CHAIN_ID` constructor arg and getter — the
    /// real ABI of the external zk-governance contracts). The L1AssetRouter no
    /// longer exposes an Era chain id, so no router wiring check reads this.
    pub era_chain_id: u64,
    pub expected_l1_chain_id: u64,
    pub zk_token_asset_id: FixedBytes<32>,
}

#[derive(Debug, Clone, Copy)]
pub(crate) enum GenesisConfigKind {
    ZksyncOs,
}

impl GenesisConfigKind {
    fn local_path(self) -> &'static str {
        match self {
            Self::ZksyncOs => "configs/genesis/zksync-os/latest.json",
        }
    }
}

impl Verifiers {
    #[cfg(test)]
    pub(crate) fn offline_v34() -> Self {
        Self {
            env: VerifyUpgradeEnv::Testnet,
            bridgehub_address: Address::ZERO,
            bridgehub_owner: Address::ZERO,
            address_verifier: AddressVerifier {
                address_to_name: Default::default(),
                name_to_address: Default::default(),
            },
            bytecode_verifier: BytecodeVerifier::init_from_local().unwrap(),
            network_verifier: NetworkVerifier {
                l1_provider: alloy::providers::RootProvider::new_http(
                    "http://127.0.0.1:1".parse().unwrap(),
                ),
                l1_chain_id: 1,
                create2_known_bytecodes: Default::default(),
                create2_constructor_params: Default::default(),
            },
            zksync_os_genesis_config: GenesisConfig::init_v33_from_local(
                GenesisConfigKind::ZksyncOs,
            )
            .unwrap(),
            era_chain_id: 0,
            expected_l1_chain_id: 1,
            zk_token_asset_id: FixedBytes::ZERO,
        }
    }

    /// Creates a v33 verifier context from the single ecosystem TOML.
    #[allow(clippy::too_many_arguments)]
    pub async fn new_v33(
        env: VerifyUpgradeEnv,
        artifact: &EcosystemUpgradeArtifact,
        l1_rpc: impl Into<String>,
        contracts_commit: Option<&str>,
        zk_governance_commit: &str,
        era_chain_id: u64,
        expected_l1_chain_id: u64,
        zk_token_asset_id: FixedBytes<32>,
    ) -> anyhow::Result<Self> {
        // Artifact `is_testnet` per CTM must agree with the selected env.
        // Otherwise a mainnet run could accept testnet-flagged
        // artifacts whose Mailbox/Migrator constructor args and VT delay
        // would later mismatch live state in confusing, downstream ways.
        let expected_is_testnet = !env.is_mainnet();
        for ctm in &artifact.ctms {
            anyhow::ensure!(
                ctm.contracts_config.is_testnet == expected_is_testnet,
                "[ctms.{}.contracts_config].is_testnet = {} disagrees with --env {} (expected {expected_is_testnet})",
                ctm.flavor.label(),
                ctm.contracts_config.is_testnet,
                env.as_str(),
            );
        }

        let bridgehub_address = AddressVerifier::address_from_artifact(
            artifact,
            &["upgrade_addresses", "bridgehub", "bridgehub_proxy_addr"],
        )?;
        let bytecode_verifier =
            BytecodeVerifier::init_v33(contracts_commit, zk_governance_commit).await?;
        let network_verifier = NetworkVerifier::new_v33(l1_rpc.into()).await?;

        // `Bridgehub.owner()` is the L1 governance executor (the PUH proxy on
        // PUH-governed envs). It is the authoritative source for the
        // `aliased_protocol_upgrade_handler_proxy` value consumed by the
        // FixedForceDeploymentsData and L2ChainAssetHandler input checks; the
        // artifact does not carry it directly. We register both the raw owner
        // and its L1->L2 alias in the address book so downstream call sites
        // can do plain `get_by_name` lookups without warn-on-miss fallbacks.
        let bridgehub_owner = BridgehubContract::new(
            bridgehub_address,
            network_verifier.get_l1_provider().clone(),
        )
        .owner()
        .call()
        .await
        .map_err(|e| {
            anyhow::anyhow!(
                "failed to fetch Bridgehub.owner() at {bridgehub_address}; required for governance derivation: {e}"
            )
        })?;
        let aliased_bridgehub_owner = apply_l2_to_l1_alias(bridgehub_owner);

        let mut address_verifier = AddressVerifier::new_v33_from_artifact(artifact)?;
        address_verifier.add_address(bridgehub_owner, "protocol_upgrade_handler_proxy");
        address_verifier.add_address(
            aliased_bridgehub_owner,
            "aliased_protocol_upgrade_handler_proxy",
        );

        let zksync_os_genesis_config =
            GenesisConfig::init_v33(GenesisConfigKind::ZksyncOs, contracts_commit).await?;

        Ok(Self {
            env,
            bridgehub_address,
            bridgehub_owner,
            address_verifier,
            bytecode_verifier,
            network_verifier,
            zksync_os_genesis_config,
            era_chain_id,
            expected_l1_chain_id,
            zk_token_asset_id,
        })
    }

    pub(crate) fn genesis_config_for_ctm(&self, flavor: CtmFlavor) -> &GenesisConfig {
        match flavor {
            CtmFlavor::ZksyncOs => &self.zksync_os_genesis_config,
        }
    }
}

#[derive(Debug, Clone, Deserialize)]
pub struct GenesisConfig {
    pub genesis_root: String,
    pub protocol_semantic_version:
        crate::upgrade_verification::versions::v33::elements::protocol_version::ProtocolVersion,
}

impl GenesisConfig {
    pub async fn init_v33(
        kind: GenesisConfigKind,
        contracts_commit: Option<&str>,
    ) -> anyhow::Result<Self> {
        if let Some(contracts_commit) = contracts_commit {
            return Self::init_v33_from_github(kind, contracts_commit).await;
        }

        Self::init_v33_from_local(kind)
    }

    fn init_v33_from_local(kind: GenesisConfigKind) -> anyhow::Result<Self> {
        let path = repo_relative_path(kind.local_path());
        let data = fs::read_to_string(&path)
            .map_err(|e| anyhow::anyhow!("failed to read {}: {e}", path.display()))?;
        serde_json::from_str(&data)
            .map_err(|e| anyhow::anyhow!("failed to parse {}: {e}", path.display()))
    }

    async fn init_v33_from_github(kind: GenesisConfigKind, commit: &str) -> anyhow::Result<Self> {
        let path = kind.local_path();
        let data = get_contents_from_github(commit, "matter-labs/era-contracts", path).await;
        serde_json::from_str(&data).map_err(|e| {
            anyhow::anyhow!("failed to parse {path} from matter-labs/era-contracts@{commit}: {e}")
        })
    }
}

#[derive(Default)]
pub(crate) struct VerificationResult {
    pub(crate) result: String,
    pub(crate) warnings: u64,
    pub(crate) errors: u64,
    /// CREATE2 deployments whose *init code* was verified, i.e. whose constructor params were
    /// compared against an independently declared expectation. Deliberately not populated by
    /// runtime-bytecode checks: runtime code cannot see a constructor suffix, so counting those
    /// as coverage would reproduce the gap that let a phantom argument reach mainnet.
    pub(crate) verified_create2: std::collections::HashSet<Address>,
}

impl VerificationResult {
    pub(crate) fn print_info(&self, info: &str) {
        println!("{}", info);
    }

    pub(crate) fn report_ok(&self, info: &str) {
        println!("{} {}", style("[OK]: ").green(), info);
    }

    pub(crate) fn report_warn(&mut self, warn: &str) {
        self.warnings += 1;
        println!("{} {}", style("[WARN]:").yellow(), warn);
    }

    pub(crate) fn report_error(&mut self, error: &str) {
        self.errors += 1;
        println!("{} {}", style("[ERROR]:").red(), error);
    }

    pub(crate) fn ensure_success(&self) -> anyhow::Result<()> {
        if self.errors > 0 {
            anyhow::bail!(
                "verify-upgrade failed with {} error(s) and {} warning(s)",
                self.errors,
                self.warnings
            );
        }

        Ok(())
    }

    #[track_caller]
    pub(crate) fn expect_address(
        &mut self,
        verifiers: &Verifiers,
        address: &Address,
        expected: &str,
    ) -> bool {
        let expected_address = verifiers.address_verifier.name_to_address.get(expected);
        match expected_address {
            Some(expected_address) => {
                if expected_address == address {
                    true
                } else {
                    self.report_error(&format!(
                        "Expected {} to be {} address - but got address {} at {}",
                        expected,
                        expected_address,
                        address,
                        Location::caller()
                    ));
                    false
                }
            }
            None => {
                self.report_error(&format!(
                    "Expected contract {} doesn't have any address set at {}",
                    expected,
                    Location::caller()
                ));
                false
            }
        }
    }

    /// Verifies the deployed bytecode of a contract.
    pub(crate) async fn expect_deployed_bytecode(
        &mut self,
        verifiers: &Verifiers,
        address: &Address,
        expected_file: &str,
    ) {
        let deployed_bytecode = verifiers
            .network_verifier
            .get_bytecode_hash_at(address)
            .await;
        let deployed_file = verifiers
            .bytecode_verifier
            .evm_deployed_bytecode_hash_to_file(&deployed_bytecode);

        if let Some(deployed_file) = deployed_file {
            if deployed_file != expected_file {
                self.report_error(&format!(
                    "Bytecode from wrong file: Expected {} got {} at {}",
                    expected_file,
                    deployed_file,
                    Location::caller()
                ));
                return;
            }
            self.report_ok(&format!("{} at {}", expected_file, address));
        } else if deployed_bytecode == FixedBytes::<32>::ZERO {
            self.report_error(&format!(
                "No bytecode at address {}: Expected {} at {}",
                address,
                expected_file,
                Location::caller()
            ));
        } else {
            // The address has bytecode but its keccak doesn't match any known
            // hash from `AllContractsHashes.json`. The most common cause is
            // Solidity `immutable` constructor args being substituted into
            // the deployed code, so the runtime hash differs from the
            // compile-time hash.
            self.report_error(&format!(
                "Bytecode hash mismatch at address {}: Expected {} at {}",
                address,
                expected_file,
                Location::caller()
            ));
        }
    }

    pub(crate) fn expect_create2_params(
        &mut self,
        verifiers: &Verifiers,
        address: &Address,
        expected_constructor_params: impl AsRef<[u8]>,
        expected_file: &str,
    ) {
        self.expect_create2_params_internal(
            verifiers,
            address,
            expected_constructor_params.as_ref(),
            expected_file,
            true,
        );
    }

    /// Requires `address` to be a CREATE2 deployment of `expected_file` and returns its recorded
    /// constructor arguments, for a caller that checks them itself. Counts the deployment as
    /// verified for the init-code coverage.
    pub(crate) fn expect_create2_file(
        &mut self,
        verifiers: &Verifiers,
        address: &Address,
        expected_file: &str,
    ) -> Option<Vec<u8>> {
        self.verified_create2.insert(*address);
        let network = &verifiers.network_verifier;
        let Some(deployed_file) = network.create2_known_bytecodes.get(address) else {
            self.report_error(&format!(
                "Address {address:#?} {expected_file} is not present in the create2 deployments"
            ));
            return None;
        };
        if deployed_file != expected_file {
            self.report_error(&format!(
                "Bytecode from wrong file: Expected {expected_file} got {deployed_file} at {address}"
            ));
            return None;
        }
        network.create2_constructor_params.get(address).cloned()
    }

    pub(crate) fn expect_create2_params_internal(
        &mut self,
        verifiers: &Verifiers,
        address: &Address,
        expected_constructor_params: &[u8],
        expected_file: &str,
        report_ok: bool,
    ) -> bool {
        self.verified_create2.insert(*address);
        let deployed_file = match verifiers
            .network_verifier
            .create2_known_bytecodes
            .get(address)
        {
            Some(file) => file,
            None => {
                self.report_error(&format!(
                    "Address {:#?} {} is not present in the create2 deployments",
                    address, expected_file
                ));
                return false;
            }
        };

        if deployed_file != expected_file {
            self.report_error(&format!(
                "Bytecode from wrong file: Expected {} got {} at {}",
                expected_file,
                deployed_file,
                Location::caller()
            ));
            return false;
        }

        // Safe unwrap because deployed file and constructor params are added at the same time.
        let constructor_params = verifiers
            .network_verifier
            .create2_constructor_params
            .get(address)
            .expect("Constructor params must exist if create2 deployment exists");

        if constructor_params.as_slice() != expected_constructor_params {
            self.report_error(&format!(
                "Invalid constructor params for address {} ({}): Expected {} got {} at {}",
                address,
                expected_file,
                hex::encode(expected_constructor_params),
                hex::encode(constructor_params),
                Location::caller()
            ));
            return false;
        }

        if report_ok {
            self.report_ok(&format!("{} at {}", expected_file, address));
        }
        true
    }

    /// Verifies a proxy this upgrade did **not** deploy.
    ///
    /// Some proxies are kept across releases and only have their
    /// implementation swapped, so they carry no CREATE2 provenance in this
    /// upgrade's transaction log. What is checkable is that the address is a
    /// live proxy under the expected `ProxyAdmin`, and that the implementation
    /// the governance calls point it at was deployed here — the latter is
    /// verified by the stage-1 payload pass, which reads the call rather than
    /// the pre-upgrade storage slot.
    pub(crate) async fn expect_preexisting_proxy(
        &mut self,
        verifiers: &Verifiers,
        address: &Address,
        expected_admin: Address,
        label: &str,
    ) {
        if verifiers
            .network_verifier
            .get_bytecode_hash_at(address)
            .await
            == FixedBytes::ZERO
        {
            self.report_error(&format!(
                "{label} proxy {address} is expected to pre-exist, but has no code on L1"
            ));
            return;
        }

        let admin = verifiers.network_verifier.get_proxy_admin(*address).await;
        if admin != expected_admin {
            self.report_error(&format!(
                "{label} proxy {address} is administered by {admin}, expected {expected_admin}"
            ));
            return;
        }

        self.report_ok(&format!(
            "{label} proxy {address} pre-exists under the expected ProxyAdmin"
        ));
    }

    /// Verifies create2 parameters for a proxy contract that uses a separate implementation.
    pub(crate) async fn expect_create2_params_proxy_with_bytecode(
        &mut self,
        verifiers: &Verifiers,
        address: &Address,
        expected_init_params: impl AsRef<[u8]>,
        expected_initial_admin: Address,
        expected_impl_constructor_params: impl AsRef<[u8]>,
        expected_file: &str,
    ) {
        let transparent_proxy_key = FixedBytes::from_hex(
            crate::upgrade_verification::constants::EIP1967_IMPLEMENTATION_SLOT,
        )
        .expect("Invalid transparent proxy key hex literal");

        let storage = verifiers
            .network_verifier
            .storage_at(address, &transparent_proxy_key)
            .await;
        // Skip the first 12 bytes to extract the address.
        let implementation_address = Address::from_slice(&storage[12..]);

        let call = transparentProxyConstructorCall::new((
            implementation_address,
            expected_initial_admin,
            Bytes::copy_from_slice(expected_init_params.as_ref()),
        ));
        let mut constructor_params = Vec::new();
        call.abi_encode_raw(&mut constructor_params);

        let is_proxy = self.expect_create2_params_internal(
            verifiers,
            address,
            &constructor_params,
            "l1-contracts/TransparentUpgradeableProxy",
            false,
        );

        if !is_proxy {
            // Error has already been reported.
            return;
        }

        self.expect_create2_params(
            verifiers,
            &implementation_address,
            expected_impl_constructor_params,
            expected_file,
        );
    }
}

impl VerificationResult {
    /// Every CREATE2 deployment of this upgrade should have had its constructor params checked by
    /// some element above. Anything left over was deployed and never verified — the state
    /// RollupL1DAValidator was in, which is why its 32 phantom bytes went unnoticed.
    ///
    /// The transactions logs also hold earlier broadcasts (a reference log, superseded bundles)
    /// whose contracts this upgrade does not use. `historical` lists them for envs where a real
    /// run enumerated the set: there every other unverified deployment is an error. Envs without
    /// a list keep the warning until a real run enumerates theirs.
    pub(crate) fn report_unverified_create2_deployments(
        &mut self,
        verifiers: &Verifiers,
        historical: Option<&[Address]>,
    ) {
        let unverified: Vec<(Address, String)> = verifiers
            .network_verifier
            .create2_known_bytecodes
            .iter()
            .filter(|(address, _)| !self.verified_create2.contains(*address))
            .map(|(address, file)| (*address, file.clone()))
            .collect();
        let (level, message) =
            init_code_coverage(self.verified_create2.len(), unverified, historical);
        match level {
            CoverageLevel::Ok => self.report_ok(&message),
            CoverageLevel::Warn => self.report_warn(&message),
            CoverageLevel::Error => self.report_error(&message),
        }
    }
}

#[derive(Debug, PartialEq, Eq)]
enum CoverageLevel {
    Ok,
    Warn,
    Error,
}

/// Pure part of `report_unverified_create2_deployments`: the finding for `verified` checked
/// deployments and the `unverified` ones (address, contract file), given the env's list of
/// `historical` deployments, if it has one.
fn init_code_coverage(
    verified: usize,
    mut unverified: Vec<(Address, String)>,
    historical: Option<&[Address]>,
) -> (CoverageLevel, String) {
    unverified.sort();
    let describe = |list: &[(Address, String)]| {
        list.iter()
            .map(|(address, file)| format!("{address} ({file})"))
            .collect::<Vec<_>>()
            .join(", ")
    };
    let (listed, unexpected): (Vec<_>, Vec<_>) = match historical {
        Some(historical) => unverified
            .into_iter()
            .partition(|(address, _)| historical.contains(address)),
        None => (Vec::new(), unverified),
    };
    if !unexpected.is_empty() {
        let level = if historical.is_some() {
            CoverageLevel::Error
        } else {
            CoverageLevel::Warn
        };
        return (
            level,
            format!(
                "Init-code coverage: {} CREATE2 deployment(s) were never checked against a declared constructor expectation, so their addresses are unverified: {}",
                unexpected.len(),
                describe(&unexpected)
            ),
        );
    }
    let historical_note = if listed.is_empty() {
        String::new()
    } else {
        format!(
            "; {} historical deployment(s) from earlier broadcasts are not part of this upgrade",
            listed.len()
        )
    };
    (
        CoverageLevel::Ok,
        format!(
            "Init-code coverage: all {verified} CREATE2 deployments had their constructor params verified{historical_note}"
        ),
    )
}

impl Display for VerificationResult {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.errors > 0 {
            write!(
                f,
                "{} errors: {}, warnings: {} - result: {}",
                style("ERROR").red(),
                self.errors,
                self.warnings,
                self.result
            )
        } else if self.warnings > 0 {
            write!(
                f,
                "{} warnings: {} - result: {}",
                style("WARN").yellow(),
                self.warnings,
                self.result
            )
        } else {
            write!(f, "{} - result: {}", style("OK").green(), self.result)
        }
    }
}

#[cfg(test)]
mod tests {
    use alloy::primitives::Address;

    use super::{init_code_coverage, CoverageLevel};

    /// Without a historical list, unverified deployments stay a warning. With one, listed
    /// deployments are noted as history and anything else is an error naming only itself.
    #[test]
    fn coverage_is_strict_only_for_envs_with_a_historical_list() {
        let old = Address::repeat_byte(0xaa);
        let new = Address::repeat_byte(0xbb);
        let unverified = vec![
            (new, "l1-contracts/New".to_string()),
            (old, "l1-contracts/Old".to_string()),
        ];

        let (level, message) = init_code_coverage(5, unverified.clone(), None);
        assert_eq!(level, CoverageLevel::Warn);
        assert!(message.contains(&old.to_string()) && message.contains(&new.to_string()));

        let (level, message) = init_code_coverage(5, unverified.clone(), Some(&[old, new]));
        assert_eq!(level, CoverageLevel::Ok);
        assert!(message.contains("all 5 CREATE2 deployments"), "{message}");
        assert!(message.contains("2 historical deployment(s)"), "{message}");

        let (level, message) = init_code_coverage(5, unverified, Some(&[old]));
        assert_eq!(level, CoverageLevel::Error);
        assert!(message.contains(&new.to_string()), "{message}");
        assert!(!message.contains(&old.to_string()), "{message}");

        let (level, _) = init_code_coverage(5, Vec::new(), None);
        assert_eq!(level, CoverageLevel::Ok);
    }
}

//! Airbender v3 chain-hash constants generation.
//!
//! Generates `ZKsyncOSAirbenderV3ChainHashes.sol` from a JSON file that holds
//! the six recursion chain hashes `ZKsyncOSAirbenderV3Verifier` accepts and
//! where they come from, using a text template.
//!
//! The generated file holds file-level constants only. The adapter's
//! `public constant` getters (`SINGLE_BATCH_CHAIN_HASH_0`, ...) take their
//! values from them, so its ABI, its registry and its `verify` stay
//! hand-written. zksync-airbender's `cli l1-chain-hashes` computes the hashes
//! from a ZKsync OS release's `multiblock_batch` and aggregator programs; see
//! `docs/airbender-v3-verifier.md`.
//!
//! The generator checks the data file's format only: CI holds the committed
//! contract to the data file, not the hashes to the programs.

use serde::Deserialize;
use std::error::Error;
use std::fs;

/// The soundness mode the L1 integrates, as `cli l1-chain-hashes --soundness-mode`
/// spells it.
const SOUNDNESS_MODE: &str = "ethproofs-soundcalc";

/// Prefixed to the generated constants, so they do not shadow the adapter's
/// getters of the same name.
const CONSTANT_PREFIX: &str = "AIRBENDER_V3_";

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ChainHashesFile {
    provenance: Provenance,
    chain_hashes: ChainHashes,
}

/// Where the chain hashes come from. Every field is `null` until a release
/// fills the hashes.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Provenance {
    /// The ZKsync OS release tag whose programs the hashes commit to.
    zksync_os_tag: Option<String>,
    /// sha256 of that release's `multiblock_batch` program binary.
    multiblock_batch_sha256: Option<String>,
    /// sha256 of that release's aggregator program binary.
    aggregator_sha256: Option<String>,
    /// The zksync-airbender commit whose `cli l1-chain-hashes` computed them.
    zksync_airbender_commit: Option<String>,
    /// The soundness mode they were computed for.
    soundness_mode: Option<String>,
}

/// The six chain hashes, named as the adapter's getters, as 0x-prefixed
/// lowercase bytes32 (`cli l1-chain-hashes`' output).
#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "SCREAMING_SNAKE_CASE")]
struct ChainHashes {
    single_batch_chain_hash_0: String,
    single_batch_chain_hash_1: String,
    single_batch_chain_hash_2: String,
    aggregated_chain_hash_0: String,
    aggregated_chain_hash_1: String,
    aggregated_chain_hash_2: String,
}

impl ChainHashes {
    /// The hashes by name, in the adapter's order.
    fn named(&self) -> [(&'static str, &str); 6] {
        [
            ("SINGLE_BATCH_CHAIN_HASH_0", &self.single_batch_chain_hash_0),
            ("SINGLE_BATCH_CHAIN_HASH_1", &self.single_batch_chain_hash_1),
            ("SINGLE_BATCH_CHAIN_HASH_2", &self.single_batch_chain_hash_2),
            ("AGGREGATED_CHAIN_HASH_0", &self.aggregated_chain_hash_0),
            ("AGGREGATED_CHAIN_HASH_1", &self.aggregated_chain_hash_1),
            ("AGGREGATED_CHAIN_HASH_2", &self.aggregated_chain_hash_2),
        ]
    }
}

/// Whether `value` is exactly `digits` lowercase hex digits.
fn is_lower_hex(value: &str, digits: usize) -> bool {
    value.len() == digits
        && value
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

/// Check that a chain hash is a 0x-prefixed lowercase bytes32.
fn check_chain_hash(name: &str, value: &str) -> Result<(), String> {
    match value.strip_prefix("0x") {
        Some(digits) if is_lower_hex(digits, 64) => Ok(()),
        _ => Err(format!(
            "chain_hashes.{name} must be a 0x-prefixed 32-byte lowercase hex value, got {value:?}"
        )),
    }
}

impl Provenance {
    /// The fields by name, as the generated header prints them.
    fn named(&self) -> [(&'static str, &Option<String>); 5] {
        [
            ("zksync_os_tag", &self.zksync_os_tag),
            ("multiblock_batch_sha256", &self.multiblock_batch_sha256),
            ("aggregator_sha256", &self.aggregator_sha256),
            ("zksync_airbender_commit", &self.zksync_airbender_commit),
            ("soundness_mode", &self.soundness_mode),
        ]
    }

    /// Check the format of every field that is set.
    fn check(&self) -> Result<(), String> {
        if let Some(tag) = &self.zksync_os_tag {
            // It goes into a comment line: no whitespace, no line breaks.
            if tag.is_empty() || !tag.bytes().all(|byte| byte.is_ascii_graphic()) {
                return Err(format!(
                    "provenance.zksync_os_tag must be a non-empty tag of printable ASCII without whitespace, got {tag:?}"
                ));
            }
        }
        for (name, value) in [
            ("multiblock_batch_sha256", &self.multiblock_batch_sha256),
            ("aggregator_sha256", &self.aggregator_sha256),
        ] {
            if let Some(value) = value {
                if !is_lower_hex(value, 64) {
                    return Err(format!(
                        "provenance.{name} must be 64 lowercase hex digits, as sha256sum prints them, got {value:?}"
                    ));
                }
            }
        }
        if let Some(commit) = &self.zksync_airbender_commit {
            if !is_lower_hex(commit, 40) {
                return Err(format!(
                    "provenance.zksync_airbender_commit must be a full 40-digit lowercase commit hash, got {commit:?}"
                ));
            }
        }
        if let Some(mode) = &self.soundness_mode {
            if mode != SOUNDNESS_MODE {
                return Err(format!(
                    "provenance.soundness_mode must be {SOUNDNESS_MODE:?}, the only mode the L1 integrates, got {mode:?}"
                ));
            }
        }
        Ok(())
    }
}

/// One generated constant, in the form prettier gives it.
fn chain_hash_constant(name: &str, value: &str) -> String {
    format!(
        "/// @dev `ZKsyncOSAirbenderV3Verifier.{name}`.\nbytes32 constant {CONSTANT_PREFIX}{name} = {value};"
    )
}

/// Generate ZKsyncOSAirbenderV3ChainHashes.sol from the chain-hash JSON and template.
pub fn generate_airbender_v3_chain_hashes(
    data_path: &str,
    output_path: &str,
) -> Result<(), Box<dyn Error>> {
    let data_json = fs::read_to_string(data_path)?;
    let data: ChainHashesFile = serde_json::from_str(&data_json)?;

    let chain_hashes = data.chain_hashes.named();
    for (name, value) in chain_hashes {
        check_chain_hash(name, value)?;
    }
    data.provenance.check()?;

    // A hash that accepts proofs must say where it comes from.
    let zero = format!("0x{}", "0".repeat(64));
    let any_set = chain_hashes.iter().any(|(_, value)| *value != zero);
    if any_set {
        if let Some((name, _)) = data
            .provenance
            .named()
            .into_iter()
            .find(|(_, value)| value.is_none())
        {
            return Err(
                format!("provenance.{name} must be set once any chain hash is non-zero").into(),
            );
        }
    }

    let template = fs::read_to_string("data/airbender_v3_chain_hashes_template.txt")?;

    let chain_hash_constants = chain_hashes
        .iter()
        .map(|(name, value)| chain_hash_constant(name, value))
        .collect::<Vec<_>>()
        .join("\n");

    let mut contract = template.replace("{{chain_hash_constants}}", &chain_hash_constants);
    for (name, value) in data.provenance.named() {
        contract = contract.replace(
            &format!("{{{{{name}}}}}"),
            value.as_deref().unwrap_or("unset"),
        );
    }

    fs::write(output_path, &contract)?;
    println!(
        "Generated the Airbender v3 chain hashes at: {}",
        output_path
    );
    for (name, value) in data.provenance.named() {
        println!("  {name}: {}", value.as_deref().unwrap_or("unset"));
    }
    for (name, value) in chain_hashes {
        println!("  {name}: {value}");
    }
    if !any_set {
        println!("  WARNING: every chain hash is zero, so the adapter accepts no proof");
    }

    Ok(())
}

//! Generates `EraAirbenderV3ChainHashes.sol`, the recursion chain hashes
//! `EraAirbenderV3Verifier` accepts, from a JSON data file and a template.
//! Only the data file's format is checked, not that the hashes match the
//! programs; see `docs/era-airbender-v3-verifier.md`.

use serde::Deserialize;
use std::error::Error;
use std::fs;

const SOUNDNESS_MODE: &str = "ethproofs-soundcalc";

/// Keeps the generated constants from shadowing the adapter's getters.
const CONSTANT_PREFIX: &str = "ERA_AIRBENDER_V3_";

/// Prefixes the aggregated set's provenance placeholders in the template.
const AGGREGATED_PLACEHOLDER_PREFIX: &str = "aggregated_";

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ChainHashesFile {
    /// The EraVM program's, for single-batch proofs.
    provenance: Provenance,
    chain_hashes: ChainHashes,
    /// The aggregator program's, for aggregated proofs.
    aggregated_provenance: Provenance,
    aggregated_chain_hashes: AggregatedChainHashes,
}

/// Every field is `null` until a release fills the hashes.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Provenance {
    eravm_airbender_verifier_tag: Option<String>,
    program_sha256: Option<String>,
    zksync_airbender_commit: Option<String>,
    soundness_mode: Option<String>,
    zk_compression_exit: Option<bool>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "SCREAMING_SNAKE_CASE")]
struct ChainHashes {
    chain_hash_0: String,
    chain_hash_1: String,
    chain_hash_2: String,
}

impl ChainHashes {
    fn named(&self) -> [(&'static str, &str); 3] {
        [
            ("CHAIN_HASH_0", &self.chain_hash_0),
            ("CHAIN_HASH_1", &self.chain_hash_1),
            ("CHAIN_HASH_2", &self.chain_hash_2),
        ]
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "SCREAMING_SNAKE_CASE")]
struct AggregatedChainHashes {
    aggregated_chain_hash_0: String,
    aggregated_chain_hash_1: String,
    aggregated_chain_hash_2: String,
}

impl AggregatedChainHashes {
    fn named(&self) -> [(&'static str, &str); 3] {
        [
            ("AGGREGATED_CHAIN_HASH_0", &self.aggregated_chain_hash_0),
            ("AGGREGATED_CHAIN_HASH_1", &self.aggregated_chain_hash_1),
            ("AGGREGATED_CHAIN_HASH_2", &self.aggregated_chain_hash_2),
        ]
    }
}

fn is_lower_hex(value: &str, digits: usize) -> bool {
    value.len() == digits
        && value
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

/// For a value `check_chain_hash` accepted.
fn is_zero(value: &str) -> bool {
    value.bytes().skip(2).all(|byte| byte == b'0')
}

fn check_chain_hash(section: &str, name: &str, value: &str) -> Result<(), String> {
    match value.strip_prefix("0x") {
        Some(digits) if is_lower_hex(digits, 64) => Ok(()),
        _ => Err(format!(
            "{section}.{name} must be a 0x-prefixed 32-byte lowercase hex value, got {value:?}"
        )),
    }
}

impl Provenance {
    /// The fields as the generated header prints them; `None` when unset.
    fn named(&self) -> [(&'static str, Option<String>); 5] {
        [
            (
                "eravm_airbender_verifier_tag",
                self.eravm_airbender_verifier_tag.clone(),
            ),
            ("program_sha256", self.program_sha256.clone()),
            (
                "zksync_airbender_commit",
                self.zksync_airbender_commit.clone(),
            ),
            ("soundness_mode", self.soundness_mode.clone()),
            (
                "zk_compression_exit",
                self.zk_compression_exit.map(|value| value.to_string()),
            ),
        ]
    }

    fn check(&self, section: &str) -> Result<(), String> {
        if let Some(tag) = &self.eravm_airbender_verifier_tag {
            // Printed into a single comment line.
            if tag.is_empty() || !tag.bytes().all(|byte| byte.is_ascii_graphic()) {
                return Err(format!(
                    "{section}.eravm_airbender_verifier_tag must be a non-empty tag of printable ASCII without whitespace, got {tag:?}"
                ));
            }
        }
        if let Some(value) = &self.program_sha256 {
            if !is_lower_hex(value, 64) {
                return Err(format!(
                    "{section}.program_sha256 must be 64 lowercase hex digits, got {value:?}"
                ));
            }
        }
        if let Some(commit) = &self.zksync_airbender_commit {
            if !is_lower_hex(commit, 40) {
                return Err(format!(
                    "{section}.zksync_airbender_commit must be a full 40-digit lowercase commit hash, got {commit:?}"
                ));
            }
        }
        if let Some(mode) = &self.soundness_mode {
            if mode != SOUNDNESS_MODE {
                return Err(format!(
                    "{section}.soundness_mode must be {SOUNDNESS_MODE:?}, got {mode:?}"
                ));
            }
        }
        Ok(())
    }
}

/// Checks one set of chain hashes and its provenance, which must be complete once any hash of
/// the set is non-zero. Returns whether any hash of the set is non-zero.
fn check_set(
    provenance_section: &str,
    provenance: &Provenance,
    hashes_section: &str,
    hashes: &[(&'static str, &str); 3],
) -> Result<bool, String> {
    for (name, value) in hashes {
        check_chain_hash(hashes_section, name, value)?;
    }
    provenance.check(provenance_section)?;
    let any_set = hashes.iter().any(|(_, value)| !is_zero(value));
    if any_set {
        if let Some((name, _)) = provenance
            .named()
            .into_iter()
            .find(|(_, value)| value.is_none())
        {
            return Err(format!(
                "{provenance_section}.{name} must be set once any {hashes_section} hash is non-zero"
            ));
        }
    }
    Ok(any_set)
}

/// A hash in both sets would let one program's proof be recorded as the other's statement.
fn check_disjoint(
    chain_hashes: &[(&'static str, &str); 3],
    aggregated_chain_hashes: &[(&'static str, &str); 3],
) -> Result<(), String> {
    for (aggregated_name, aggregated) in aggregated_chain_hashes {
        if is_zero(aggregated) {
            continue;
        }
        if let Some((name, _)) = chain_hashes.iter().find(|(_, value)| value == aggregated) {
            return Err(format!(
                "aggregated_chain_hashes.{aggregated_name} equals chain_hashes.{name}: the two sets must be disjoint"
            ));
        }
    }
    Ok(())
}

fn chain_hash_constant(name: &str, value: &str) -> String {
    format!("/// @dev `EraAirbenderV3Verifier.{name}`.\nbytes32 constant {CONSTANT_PREFIX}{name} = {value};")
}

fn chain_hash_constants(hashes: &[(&'static str, &str); 3]) -> String {
    hashes
        .iter()
        .map(|(name, value)| chain_hash_constant(name, value))
        .collect::<Vec<_>>()
        .join("\n")
}

fn fill_provenance(template: String, placeholder_prefix: &str, provenance: &Provenance) -> String {
    provenance
        .named()
        .into_iter()
        .fold(template, |contract, (name, value)| {
            contract.replace(
                &format!("{{{{{placeholder_prefix}{name}}}}}"),
                value.as_deref().unwrap_or("unset"),
            )
        })
}

fn print_set(title: &str, provenance: &Provenance, hashes: &[(&'static str, &str); 3]) {
    println!("  {title}:");
    for (name, value) in provenance.named() {
        println!("    {name}: {}", value.as_deref().unwrap_or("unset"));
    }
    for (name, value) in hashes {
        println!("    {name}: {value}");
    }
}

pub fn generate_era_airbender_v3_chain_hashes(
    data_path: &str,
    output_path: &str,
) -> Result<(), Box<dyn Error>> {
    let data: ChainHashesFile = serde_json::from_str(&fs::read_to_string(data_path)?)?;

    let chain_hashes = data.chain_hashes.named();
    let aggregated_chain_hashes = data.aggregated_chain_hashes.named();
    let any_set = check_set(
        "provenance",
        &data.provenance,
        "chain_hashes",
        &chain_hashes,
    )?;
    let any_aggregated_set = check_set(
        "aggregated_provenance",
        &data.aggregated_provenance,
        "aggregated_chain_hashes",
        &aggregated_chain_hashes,
    )?;
    check_disjoint(&chain_hashes, &aggregated_chain_hashes)?;

    let template = fs::read_to_string("data/era_airbender_v3_chain_hashes_template.txt")?;
    let contract = template
        .replace(
            "{{chain_hash_constants}}",
            &chain_hash_constants(&chain_hashes),
        )
        .replace(
            "{{aggregated_chain_hash_constants}}",
            &chain_hash_constants(&aggregated_chain_hashes),
        );
    let contract = fill_provenance(contract, "", &data.provenance);
    let contract = fill_provenance(
        contract,
        AGGREGATED_PLACEHOLDER_PREFIX,
        &data.aggregated_provenance,
    );

    fs::write(output_path, &contract)?;
    println!("Generated the Era Airbender v3 chain hashes at: {output_path}");
    print_set(
        "EraVM program (single-batch proofs)",
        &data.provenance,
        &chain_hashes,
    );
    print_set(
        "aggregator program (aggregated proofs)",
        &data.aggregated_provenance,
        &aggregated_chain_hashes,
    );
    if !any_set {
        println!("  WARNING: every chain hash is zero, so no single-batch proof is accepted");
    }
    if !any_aggregated_set {
        println!(
            "  WARNING: every aggregated chain hash is zero, so no aggregated proof is accepted"
        );
    }
    Ok(())
}

//! Generates `EraAirbenderV3ChainHashes.sol`, the recursion chain hashes
//! `EraAirbenderV3Verifier` accepts, from a JSON data file and a template.
//! Only the data file's format is checked, not that the hashes match the
//! program; see `docs/era-airbender-v3-verifier.md`.

use serde::Deserialize;
use std::error::Error;
use std::fs;

const SOUNDNESS_MODE: &str = "ethproofs-soundcalc";

/// Keeps the generated constants from shadowing the adapter's getters.
const CONSTANT_PREFIX: &str = "ERA_AIRBENDER_V3_";

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ChainHashesFile {
    provenance: Provenance,
    chain_hashes: ChainHashes,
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

fn is_lower_hex(value: &str, digits: usize) -> bool {
    value.len() == digits
        && value
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

fn check_chain_hash(name: &str, value: &str) -> Result<(), String> {
    match value.strip_prefix("0x") {
        Some(digits) if is_lower_hex(digits, 64) => Ok(()),
        _ => Err(format!(
            "chain_hashes.{name} must be a 0x-prefixed 32-byte lowercase hex value, got {value:?}"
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

    fn check(&self) -> Result<(), String> {
        if let Some(tag) = &self.eravm_airbender_verifier_tag {
            // Printed into a single comment line.
            if tag.is_empty() || !tag.bytes().all(|byte| byte.is_ascii_graphic()) {
                return Err(format!(
                    "provenance.eravm_airbender_verifier_tag must be a non-empty tag of printable ASCII without whitespace, got {tag:?}"
                ));
            }
        }
        if let Some(value) = &self.program_sha256 {
            if !is_lower_hex(value, 64) {
                return Err(format!(
                    "provenance.program_sha256 must be 64 lowercase hex digits, got {value:?}"
                ));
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
                    "provenance.soundness_mode must be {SOUNDNESS_MODE:?}, got {mode:?}"
                ));
            }
        }
        Ok(())
    }
}

fn chain_hash_constant(name: &str, value: &str) -> String {
    format!("/// @dev `EraAirbenderV3Verifier.{name}`.\nbytes32 constant {CONSTANT_PREFIX}{name} = {value};")
}

pub fn generate_era_airbender_v3_chain_hashes(
    data_path: &str,
    output_path: &str,
) -> Result<(), Box<dyn Error>> {
    let data: ChainHashesFile = serde_json::from_str(&fs::read_to_string(data_path)?)?;

    let chain_hashes = data.chain_hashes.named();
    for (name, value) in chain_hashes {
        check_chain_hash(name, value)?;
    }
    data.provenance.check()?;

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

    let template = fs::read_to_string("data/era_airbender_v3_chain_hashes_template.txt")?;
    let constants = chain_hashes
        .iter()
        .map(|(name, value)| chain_hash_constant(name, value))
        .collect::<Vec<_>>()
        .join("\n");
    let mut contract = template.replace("{{chain_hash_constants}}", &constants);
    for (name, value) in data.provenance.named() {
        contract = contract.replace(
            &format!("{{{{{name}}}}}"),
            value.as_deref().unwrap_or("unset"),
        );
    }

    fs::write(output_path, &contract)?;
    println!("Generated the Era Airbender v3 chain hashes at: {output_path}");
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

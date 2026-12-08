//! Is the code a verifier delegates to, but which this repository does not build, the pinned one?
//!
//! `ZiskVerifier` checks the ZiSK SNARK through a standalone snarkJS Plonk backend
//! (`ZiskVerifier.PLONK_VERIFIER()`), rendered from the committed verification key outside this
//! repository (`l1-contracts/contracts/state-transition/verifiers/README.md`). No reviewed build
//! describes it, so it is pinned instead: [`ZISK_PLONK_BACKEND_PIN_PATH`] records the keccak256 of
//! the runtime that key and the recorded recipe produce, with the provenance to recompute it.
//! The backend has no constructor and no immutables, so its runtime is a pure function of the key
//! and the recipe: one pin serves every L1, and any address running the pinned code is as good as
//! another, so the address is not pinned.
//!
//! An entry may restrict itself to some upgrade envs (`envs`); without one it applies to every
//! env, which is the normal case.

use std::path::PathBuf;

use alloy::primitives::{keccak256, Address, B256};
use alloy::providers::Provider;
use serde::Deserialize;

use crate::upgrade_verification::constants::{
    AIRBENDER_V3_VERIFIER_PIN_PATH, ZISK_PLONK_BACKEND_PIN_PATH,
};
use crate::upgrade_verification::paths::repo_relative_path;
use crate::upgrade_verification::report::VerificationResult;

use super::construction::{ReviewedBuild, GKR_WHIR_VERIFIER};
use super::provenance::{classify_code, CodeVerdict};

/// One pinned backend and how it was built.
#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub(crate) struct ZiskBackendPin {
    pub(crate) runtime_keccak256: B256,
    /// Bytes; informational.
    pub(crate) runtime_length: u64,
    /// The verification key it renders, under `tools/verifier-gen/data/`.
    pub(crate) verification_key: String,
    pub(crate) verification_key_sha256: String,
    pub(crate) template: String,
    pub(crate) compiler: String,
    pub(crate) builder: String,
    /// The upgrade envs it applies to; every env when absent.
    #[serde(default)]
    pub(crate) envs: Option<Vec<String>>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct PinFile {
    #[serde(default)]
    backend: Vec<ZiskBackendPin>,
}

/// The pins that apply to one review.
#[derive(Debug)]
pub(crate) struct ZiskBackendPins {
    path: PathBuf,
    env: Option<String>,
    pins: Vec<ZiskBackendPin>,
}

impl ZiskBackendPins {
    /// The committed pins that apply to `env` (every env-unrestricted pin, plus those naming
    /// `env`), or why the file cannot be read.
    pub(crate) fn load(env: Option<&str>) -> Result<Self, String> {
        let path = repo_relative_path(ZISK_PLONK_BACKEND_PIN_PATH);
        let raw = std::fs::read_to_string(&path)
            .map_err(|e| format!("cannot read {} ({e})", path.display()))?;
        Self::parse(path, &raw, env)
    }

    fn parse(path: PathBuf, raw: &str, env: Option<&str>) -> Result<Self, String> {
        let file: PinFile =
            toml::from_str(raw).map_err(|e| format!("{} does not parse ({e})", path.display()))?;
        let pins = file
            .backend
            .into_iter()
            .filter(|pin| match (&pin.envs, env) {
                (None, _) => true,
                (Some(envs), Some(env)) => envs.iter().any(|e| e == env),
                (Some(_), None) => false,
            })
            .collect();
        Ok(Self {
            path,
            env: env.map(str::to_string),
            pins,
        })
    }

    /// Pins over the given runtimes, for tests.
    #[cfg(test)]
    pub(crate) fn of(runtimes: &[&[u8]]) -> Self {
        Self {
            path: PathBuf::from(ZISK_PLONK_BACKEND_PIN_PATH),
            env: None,
            pins: runtimes
                .iter()
                .map(|runtime| ZiskBackendPin {
                    runtime_keccak256: keccak256(runtime),
                    runtime_length: runtime.len() as u64,
                    verification_key: "ZiSK_plonk_verification_key.json".to_string(),
                    verification_key_sha256: "test".to_string(),
                    template: "test".to_string(),
                    compiler: "test".to_string(),
                    builder: "test".to_string(),
                    envs: None,
                })
                .collect(),
        }
    }

    fn pinned(&self, runtime_keccak256: B256) -> Option<&ZiskBackendPin> {
        self.pins
            .iter()
            .find(|pin| pin.runtime_keccak256 == runtime_keccak256)
    }
}

/// Reports whether the code at `address` — `label`, the backend a `ZiskVerifier` names — is a
/// pinned ZiSK Plonk backend. No code, unreadable pins, no applicable pin and code no pin
/// describes are each an error.
pub(super) async fn judge_zisk_backend<P: Provider>(
    provider: &P,
    build: &ReviewedBuild,
    result: &mut VerificationResult,
    label: &str,
    address: Address,
) -> anyhow::Result<()> {
    let code = provider.get_code_at(address).await?;
    if code.is_empty() {
        result.report_error(&format!(
            "{label} at {address} has NO code: ZiskVerifier would revert on every ZiSK proof"
        ));
        return Ok(());
    }
    let pins = match build.zisk_backends() {
        Ok(pins) => pins,
        Err(why) => {
            result.report_error(&format!(
                "{label} at {address}: the ZiSK backend pins cannot be read ({why}), so the \
                 backend is unverified"
            ));
            return Ok(());
        }
    };
    if pins.pins.is_empty() {
        result.report_error(&format!(
            "{label} at {address} is ZiskVerifier's snarkJS Plonk backend, built outside this \
             repository, and {} pins none{}: the proofs this verifier accepts rest on code this \
             review cannot identify",
            pins.path.display(),
            match &pins.env {
                Some(env) => format!(" for env {env}"),
                None => String::new(),
            }
        ));
        return Ok(());
    }
    let hash = keccak256(&code);
    match pins.pinned(hash) {
        Some(pin) => result.report_ok(&format!(
            "{label} at {address} runs the pinned ZiSK Plonk backend (keccak256 {hash}; {} \
             sha256 {}; {})",
            pin.verification_key, pin.verification_key_sha256, pin.builder
        )),
        None => result.report_error(&format!(
            "{label} at {address} runs code with keccak256 {hash} ({} bytes), which is not the \
             pinned ZiSK Plonk backend ({}): a different verification key, compiler setup or \
             contract would check every ZiSK proof",
            code.len(),
            pins.pins
                .iter()
                .map(|pin| pin.runtime_keccak256.to_string())
                .collect::<Vec<_>>()
                .join(", ")
        )),
    }
    Ok(())
}

/// One pinned Airbender v3 `GkrWhirVerifier` and the setup data contract it reads its setup from,
/// and how both are built. The verifier's constructor writes four immutables (the registry, the
/// setup data contract, that contract's runtime hash and the wrap program's final PC), so its
/// runtime is pinned with them zeroed and [`judge_gkr_whir_verifier`] holds each to the pin. The
/// setup data contract has no constructor and no immutables, so its runtime hash serves every L1.
#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub(crate) struct GkrWhirVerifierPin {
    /// The keccak256 of the deployed runtime with its immutables zeroed: the artifact's
    /// `deployedBytecode`.
    pub(crate) runtime_keccak256: B256,
    /// The keccak256 of the creation code the vendored source compiles to: what a deployer plan
    /// may sign for `GkrWhirVerifier`, followed by its constructor arguments.
    pub(crate) creation_code_keccak256: B256,
    /// Bytes; informational.
    pub(crate) runtime_length: u64,
    /// The keccak256 of the setup data contract's runtime: the verifier's `setupHash` argument.
    pub(crate) setup_runtime_keccak256: B256,
    /// The keccak256 of the setup data contract's init code (`contract.initcode` of
    /// `setup_source`): what a deployer plan may sign for it.
    pub(crate) setup_initcode_keccak256: B256,
    /// The wrap program's final PC: the verifier's `finalPc` argument.
    pub(crate) final_pc: u32,
    /// The vendored source, from the repository root.
    pub(crate) source: String,
    pub(crate) source_sha256: String,
    /// The vendored setup manifest, from the repository root.
    pub(crate) setup_source: String,
    pub(crate) setup_source_sha256: String,
    pub(crate) upstream: String,
    pub(crate) compiler: String,
    /// The upgrade envs it applies to; every env when absent.
    #[serde(default)]
    pub(crate) envs: Option<Vec<String>>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct GkrWhirPinFile {
    #[serde(default)]
    verifier: Vec<GkrWhirVerifierPin>,
}

/// The Airbender v3 verifier pins that apply to one review.
#[derive(Debug)]
pub(crate) struct GkrWhirVerifierPins {
    path: PathBuf,
    env: Option<String>,
    pins: Vec<GkrWhirVerifierPin>,
}

impl GkrWhirVerifierPins {
    /// The committed pins that apply to `env`, or why the file cannot be read.
    pub(crate) fn load(env: Option<&str>) -> Result<Self, String> {
        let path = repo_relative_path(AIRBENDER_V3_VERIFIER_PIN_PATH);
        let raw = std::fs::read_to_string(&path)
            .map_err(|e| format!("cannot read {} ({e})", path.display()))?;
        Self::parse(path, &raw, env)
    }

    fn parse(path: PathBuf, raw: &str, env: Option<&str>) -> Result<Self, String> {
        let file: GkrWhirPinFile =
            toml::from_str(raw).map_err(|e| format!("{} does not parse ({e})", path.display()))?;
        let pins = file
            .verifier
            .into_iter()
            .filter(|pin| match (&pin.envs, env) {
                (None, _) => true,
                (Some(envs), Some(env)) => envs.iter().any(|e| e == env),
                (Some(_), None) => false,
            })
            .collect();
        Ok(Self {
            path,
            env: env.map(str::to_string),
            pins,
        })
    }

    /// Pins over the given zeroed runtimes, with setup runtime `setup` and final PC `final_pc`,
    /// for tests.
    #[cfg(test)]
    pub(crate) fn of(runtimes: &[&[u8]], setup: &[u8], final_pc: u32) -> Self {
        Self {
            path: PathBuf::from(AIRBENDER_V3_VERIFIER_PIN_PATH),
            env: None,
            pins: runtimes
                .iter()
                .map(|runtime| GkrWhirVerifierPin {
                    runtime_keccak256: keccak256(runtime),
                    creation_code_keccak256: B256::ZERO,
                    runtime_length: runtime.len() as u64,
                    setup_runtime_keccak256: keccak256(setup),
                    setup_initcode_keccak256: B256::ZERO,
                    final_pc,
                    source: "test".to_string(),
                    source_sha256: "test".to_string(),
                    setup_source: "test".to_string(),
                    setup_source_sha256: "test".to_string(),
                    upstream: "test".to_string(),
                    compiler: "test".to_string(),
                    envs: None,
                })
                .collect(),
        }
    }

    /// One pin recording `creation_code` and the setup init code `setup_initcode`, for tests.
    #[cfg(test)]
    pub(crate) fn of_creation_code(creation_code: &[u8], setup_initcode: &[u8]) -> Self {
        let mut pins = Self::of(&[b"runtime"], b"setup", 0);
        pins.pins[0].creation_code_keccak256 = keccak256(creation_code);
        pins.pins[0].setup_initcode_keccak256 = keccak256(setup_initcode);
        pins
    }

    fn pinned(&self, runtime_keccak256: B256) -> Option<&GkrWhirVerifierPin> {
        self.pins
            .iter()
            .find(|pin| pin.runtime_keccak256 == runtime_keccak256)
    }

    /// Whether a pin that applies records `creation_code` as the verifier's creation code.
    pub(crate) fn pins_creation_code(&self, creation_code: &[u8]) -> bool {
        let hash = keccak256(creation_code);
        self.pins
            .iter()
            .any(|pin| pin.creation_code_keccak256 == hash)
    }

    /// Whether a pin that applies records `init_code` as the setup data contract's init code.
    pub(crate) fn pins_setup_initcode(&self, init_code: &[u8]) -> bool {
        let hash = keccak256(init_code);
        self.pins
            .iter()
            .any(|pin| pin.setup_initcode_keccak256 == hash)
    }

    /// The pin file these pins were read from.
    pub(crate) fn path(&self) -> &std::path::Path {
        &self.path
    }
}

/// The registry a `GkrWhirVerifier` reports to must run the reviewed build of this contract.
pub(crate) const GKR_WHIR_REGISTRY: &str = "ZKsyncOSAirbenderV3Registry";

/// `GkrWhirVerifier`'s immutables, in declaration order.
const GKR_WHIR_IMMUTABLES: [&str; 4] = [
    "registry",
    "setup data contract",
    "setup runtime hash",
    "final PC",
];

/// The word `GkrWhirVerifier`'s constructor stores for the final PC `final_pc`: its little-endian
/// u32, left-aligned.
fn final_pc_word(final_pc: u32) -> B256 {
    let mut word = B256::ZERO;
    word[..4].copy_from_slice(&final_pc.to_le_bytes());
    word
}

/// The address an immutable word holds, if its upper 12 bytes are zero.
fn word_address(word: B256) -> Option<Address> {
    word[..12]
        .iter()
        .all(|byte| *byte == 0)
        .then(|| Address::from_slice(&word[12..]))
}

/// Reports whether the code at `address` — `label`, the verifier a `ZKsyncOSAirbenderV3Verifier`
/// names — is a pinned Airbender v3 `GkrWhirVerifier`: its runtime with the immutables zeroed is
/// pinned, and its immutables name a reviewed `ZKsyncOSAirbenderV3Registry`, a setup data contract
/// running the pinned setup runtime, that runtime's hash and the pinned final PC. No code,
/// unreadable pins or build, no applicable pin, code no pin describes and each immutable that
/// does not hold are each an error.
pub(super) async fn judge_gkr_whir_verifier<P: Provider>(
    provider: &P,
    build: &ReviewedBuild,
    result: &mut VerificationResult,
    label: &str,
    address: Address,
) -> anyhow::Result<()> {
    let code = provider.get_code_at(address).await?;
    if code.is_empty() {
        result.report_error(&format!(
            "{label} at {address} has NO code: ZKsyncOSAirbenderV3Verifier would revert on every proof"
        ));
        return Ok(());
    }
    let pins = match build.gkr_whir_verifiers() {
        Ok(pins) => pins,
        Err(why) => {
            result.report_error(&format!(
                "{label} at {address}: the Airbender v3 verifier pins cannot be read ({why}), so the \
                 verifier is unverified"
            ));
            return Ok(());
        }
    };
    if pins.pins.is_empty() {
        result.report_error(&format!(
            "{label} at {address} is the vendored Airbender v3 GkrWhirVerifier, and {} pins \
             none{}: the proofs this verifier accepts rest on code this review cannot identify",
            pins.path.display(),
            match &pins.env {
                Some(env) => format!(" for env {env}"),
                None => String::new(),
            }
        ));
        return Ok(());
    }
    let declared = match build.get(GKR_WHIR_VERIFIER.1) {
        Ok(artifact) => artifact.declared_immutables(),
        Err(why) => {
            result.report_error(&format!(
                "{label} at {address}: the vendored GkrWhirVerifier build is unavailable ({why}), so \
                 its immutables cannot be located and the verifier is unverified"
            ));
            return Ok(());
        }
    };
    if declared.len() != GKR_WHIR_IMMUTABLES.len()
        || declared
            .iter()
            .flatten()
            .any(|range| range.end > code.len() || range.len() != 32)
    {
        result.report_error(&format!(
            "{label} at {address} runs {} bytes of code that the vendored GkrWhirVerifier's {} \
             immutables ({}) do not fit: it is not the pinned Airbender v3 GkrWhirVerifier",
            code.len(),
            declared.len(),
            GKR_WHIR_IMMUTABLES.join(", ")
        ));
        return Ok(());
    }
    let mut masked = code.to_vec();
    for range in declared.iter().flatten() {
        masked[range.clone()].fill(0);
    }
    let hash = keccak256(&masked);
    let Some(pin) = pins.pinned(hash) else {
        result.report_error(&format!(
            "{label} at {address} runs code whose keccak256 with the immutables zeroed is {hash} \
             ({} bytes), which is not the pinned Airbender v3 GkrWhirVerifier ({}): a different \
             source or compiler setup would check every proof",
            code.len(),
            pins.pins
                .iter()
                .map(|pin| pin.runtime_keccak256.to_string())
                .collect::<Vec<_>>()
                .join(", ")
        ));
        return Ok(());
    };

    let mut values = Vec::with_capacity(declared.len());
    for (name, ranges) in GKR_WHIR_IMMUTABLES.iter().zip(declared) {
        let mut words = ranges
            .iter()
            .map(|range| B256::from_slice(&code[range.clone()]));
        let first = words.next().unwrap_or_default();
        if words.any(|word| word != first) {
            result.report_error(&format!(
                "{label} at {address} holds different values in the slots of its {name} immutable"
            ));
            return Ok(());
        }
        values.push(first);
    }
    let [registry, setup, setup_hash, final_pc] = [values[0], values[1], values[2], values[3]];
    let errors = result.errors;

    match word_address(registry) {
        None => result.report_error(&format!(
            "{label} at {address} reports to {registry}, which is not an address"
        )),
        Some(registry) => {
            let registry_code = provider.get_code_at(registry).await?;
            match classify_code(build, &registry_code, &[GKR_WHIR_REGISTRY]) {
                CodeVerdict::Reviewed { .. } => {}
                verdict => result.report_error(&format!(
                    "{label} at {address} reports to {registry}, which does not run the reviewed \
                     {GKR_WHIR_REGISTRY} ({}): every proof's report reaches it under STATICCALL, so \
                     a registry that writes state or reverts fails every proof",
                    describe(verdict)
                )),
            }
        }
    }
    if setup_hash != pin.setup_runtime_keccak256 {
        result.report_error(&format!(
            "{label} at {address} expects setup runtime hash {setup_hash}, not the pinned {}: it \
             checks proofs against another setup",
            pin.setup_runtime_keccak256
        ));
    }
    match word_address(setup) {
        None => result.report_error(&format!(
            "{label} at {address} reads its setup from {setup}, which is not an address"
        )),
        Some(setup) => {
            let setup_code = provider.get_code_at(setup).await?;
            let setup_code_hash = keccak256(&setup_code);
            if setup_code.is_empty() || setup_code_hash != pin.setup_runtime_keccak256 {
                result.report_error(&format!(
                    "{label} at {address} reads its setup from {setup}, whose code ({} bytes, \
                     keccak256 {setup_code_hash}) is not the pinned setup data contract ({}): the \
                     verifier rejects every proof",
                    setup_code.len(),
                    pin.setup_runtime_keccak256
                ));
            }
        }
    }
    if final_pc != final_pc_word(pin.final_pc) {
        result.report_error(&format!(
            "{label} at {address} expects final PC word {final_pc}, not the pinned final PC {}: it \
             checks proofs of another program",
            pin.final_pc
        ));
    }
    if result.errors == errors {
        result.report_ok(&format!(
            "{label} at {address} runs the pinned Airbender v3 GkrWhirVerifier (keccak256 {hash} with \
             the immutables zeroed; {} sha256 {}; {}), reporting to a reviewed {GKR_WHIR_REGISTRY} \
             and reading the pinned setup (runtime keccak256 {}, final PC {})",
            pin.source,
            pin.source_sha256,
            pin.upstream,
            pin.setup_runtime_keccak256,
            pin.final_pc
        ));
    }
    Ok(())
}

/// A non-reviewed [`CodeVerdict`], for a report.
fn describe(verdict: CodeVerdict<'_>) -> String {
    match verdict {
        CodeVerdict::Reviewed { name, .. } => format!("it runs {name}"),
        CodeVerdict::OtherContract(name) => format!("it runs {name}"),
        CodeVerdict::Unknown => "it runs code the build cannot name".to_string(),
        CodeVerdict::Unverifiable(why) => format!("its build is unavailable: {why}"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::upgrade_verification::constants::AIRBENDER_V3_SETUP_MANIFEST_PATH;
    use crate::upgrade_verification::registry::provenance::CodeIdentity;
    use alloy::primitives::Bytes;
    use alloy::providers::ProviderBuilder;
    use alloy::transports::mock::Asserter;
    use sha2::{Digest, Sha256};

    const DATA_DIR: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../tools/verifier-gen/data");

    fn committed() -> ZiskBackendPins {
        let path = PathBuf::from(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../tools/verifier-gen/data/ZiSK_plonk_backend.toml"
        ));
        let raw = std::fs::read_to_string(&path).unwrap();
        ZiskBackendPins::parse(path, &raw, None).unwrap()
    }

    /// The constant names the committed file.
    #[test]
    fn the_pin_path_is_the_committed_file() {
        assert!(PathBuf::from(concat!(env!("CARGO_MANIFEST_DIR"), "/.."))
            .join(ZISK_PLONK_BACKEND_PIN_PATH)
            .is_file());
    }

    /// The committed pin describes the backend of the committed verification key: a key rotation
    /// that does not re-pin fails here, in the same change.
    #[test]
    fn the_committed_pin_matches_the_committed_verification_key() {
        let pins = committed();
        assert!(!pins.pins.is_empty(), "no backend is pinned");
        for pin in &pins.pins {
            assert!(pin.envs.is_none(), "the committed pin applies to every env");
            assert_ne!(pin.runtime_keccak256, B256::ZERO);
            let key = std::fs::read(format!("{DATA_DIR}/{}", pin.verification_key)).unwrap();
            assert_eq!(
                pin.verification_key_sha256,
                alloy::hex::encode(Sha256::digest(&key)),
                "{} changed: rebuild the backend and re-pin it",
                pin.verification_key
            );
        }
    }

    /// An env a pin restricts itself to must be one the review can be run for.
    #[test]
    fn every_pin_env_is_a_known_env() {
        let known: Vec<String> = std::fs::read_dir(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../l1-contracts/upgrade-envs/permanent-values"
        ))
        .unwrap()
        .filter_map(|entry| {
            let name = entry.unwrap().file_name().into_string().unwrap();
            name.strip_suffix(".toml").map(str::to_string)
        })
        .collect();
        for pin in committed().pins {
            for env in pin.envs.unwrap_or_default() {
                assert!(known.contains(&env), "unknown env {env}");
            }
        }
    }

    /// An env-restricted pin applies to its envs only; an unrestricted one to every review.
    #[test]
    fn a_pin_for_another_env_does_not_apply() {
        let raw = |envs: &str| {
            format!(
                "[[backend]]\n\
                 runtime_keccak256 = \"{}\"\n\
                 runtime_length = 1\n\
                 verification_key = \"k\"\n\
                 verification_key_sha256 = \"s\"\n\
                 template = \"t\"\n\
                 compiler = \"c\"\n\
                 builder = \"b\"\n\
                 {envs}",
                B256::repeat_byte(0x01)
            )
        };
        let parse = |envs: &str, env: Option<&str>| {
            ZiskBackendPins::parse(PathBuf::from("pins.toml"), &raw(envs), env)
                .unwrap()
                .pins
                .len()
        };
        assert_eq!(parse("envs = [\"stage\"]\n", Some("stage")), 1);
        assert_eq!(parse("envs = [\"stage\"]\n", Some("mainnet")), 0);
        assert_eq!(parse("envs = [\"stage\"]\n", None), 0);
        assert_eq!(parse("", Some("mainnet")), 1);
        // A field the format does not know is refused rather than ignored.
        assert!(ZiskBackendPins::parse(
            PathBuf::from("pins.toml"),
            &raw("address = \"0x01\"\n"),
            None
        )
        .is_err());
    }

    const BACKEND: Address = Address::repeat_byte(0xBE);
    const PINNED: &[u8] = b"the pinned snarkJS Plonk backend runtime";

    async fn judge(code: &[u8], pins: Result<ZiskBackendPins, String>) -> VerificationResult {
        let asserter = Asserter::new();
        asserter.push_success(&Bytes::copy_from_slice(code));
        let provider = ProviderBuilder::new().connect_mocked_client(asserter.clone());
        let build = ReviewedBuild::from_artifacts(CodeIdentity::empty(), Vec::new())
            .with_zisk_backends(pins);
        let mut result = VerificationResult::default();
        judge_zisk_backend(&provider, &build, &mut result, "the backend", BACKEND)
            .await
            .unwrap();
        assert!(asserter.read_q().is_empty());
        result
    }

    #[tokio::test]
    async fn the_pinned_backend_passes() {
        let result = judge(PINNED, Ok(ZiskBackendPins::of(&[PINNED]))).await;
        assert_eq!((result.errors, result.warnings), (0, 0));
    }

    #[tokio::test]
    async fn wrong_backend_code_fails() {
        let result = judge(
            b"a Plonk verifier that accepts anything",
            Ok(ZiskBackendPins::of(&[PINNED])),
        )
        .await;
        assert_eq!(result.errors, 1);
        assert!(result.has_error("which is not the pinned ZiSK Plonk backend"));
    }

    #[tokio::test]
    async fn an_unpinned_backend_fails() {
        let result = judge(PINNED, Ok(ZiskBackendPins::of(&[]))).await;
        assert_eq!(result.errors, 1);
        assert!(result.has_error("pins none"));
    }

    #[tokio::test]
    async fn a_backend_without_code_fails() {
        let result = judge(&[], Ok(ZiskBackendPins::of(&[PINNED]))).await;
        assert_eq!(result.errors, 1);
        assert!(result.has_error("has NO code"));
    }

    #[tokio::test]
    async fn unreadable_pins_fail() {
        let result = judge(PINNED, Err("cannot read the pins".to_string())).await;
        assert_eq!(result.errors, 1);
        assert!(result.has_error("cannot be read"));
    }

    /// The committed Airbender v3 verifier pin names the vendored sources as they are committed,
    /// and the setup values the vendored manifest records: a re-vendoring that does not re-pin
    /// fails here, in the same change.
    #[test]
    fn the_committed_gkr_whir_pin_matches_the_vendored_source() {
        let root = PathBuf::from(concat!(env!("CARGO_MANIFEST_DIR"), "/.."));
        let path = root.join(AIRBENDER_V3_VERIFIER_PIN_PATH);
        let raw = std::fs::read_to_string(&path).unwrap();
        let pins = GkrWhirVerifierPins::parse(path, &raw, None).unwrap();
        assert!(!pins.pins.is_empty(), "no Airbender v3 verifier is pinned");
        for pin in &pins.pins {
            assert!(pin.envs.is_none(), "the committed pin applies to every env");
            assert_ne!(pin.runtime_keccak256, B256::ZERO);
            assert_ne!(pin.creation_code_keccak256, B256::ZERO);
            for (source, sha256) in [
                (&pin.source, &pin.source_sha256),
                (&pin.setup_source, &pin.setup_source_sha256),
            ] {
                let bytes = std::fs::read(root.join(source)).unwrap();
                assert_eq!(
                    *sha256,
                    alloy::hex::encode(Sha256::digest(&bytes)),
                    "{source} changed: rebuild the verifier and re-pin it"
                );
            }
            assert_eq!(pin.setup_source, AIRBENDER_V3_SETUP_MANIFEST_PATH);
            let manifest: serde_json::Value =
                serde_json::from_slice(&std::fs::read(root.join(&pin.setup_source)).unwrap())
                    .unwrap();
            let init: alloy::primitives::Bytes = manifest["contract"]["initcode"]
                .as_str()
                .unwrap()
                .parse()
                .unwrap();
            assert_eq!(pin.setup_initcode_keccak256, keccak256(&init));
            assert_eq!(
                pin.setup_runtime_keccak256.to_string(),
                manifest["contract"]["runtime_hash"].as_str().unwrap()
            );
            assert_eq!(
                u64::from(pin.final_pc),
                manifest["final_pc"].as_u64().unwrap()
            );
        }
    }

    /// The constructor's encoding: `bytes32(bytes4(byteswap(finalPc)))`.
    #[test]
    fn the_final_pc_word_is_its_little_endian_u32_left_aligned() {
        let word = final_pc_word(0x0004_3274);
        assert_eq!(&word[..4], &[0x74, 0x32, 0x04, 0x00]);
        assert!(word[4..].iter().all(|byte| *byte == 0));
    }

    const REGISTRY: Address = Address::repeat_byte(0x7E);
    const SETUP: Address = Address::repeat_byte(0x5E);
    const REGISTRY_RUNTIME: &[u8] = b"the reviewed ZKsyncOSAirbenderV3Registry runtime";
    const SETUP_RUNTIME: &[u8] = b"the pinned setup data contract runtime";
    const FINAL_PC: u32 = 275_060;

    /// A zeroed `GkrWhirVerifier` runtime of five words whose immutables, in declaration order,
    /// are words 3, 0, 1 and 2.
    fn gkr_whir_layout() -> (Vec<u8>, Vec<Vec<std::ops::Range<usize>>>) {
        let declared = [96..128, 0..32, 32..64, 64..96].map(|range| Vec::from([range]));
        let mut runtime = vec![0xC0; 5 * 32];
        for range in declared.iter().flatten() {
            runtime[range.clone()].fill(0);
        }
        (runtime, declared.to_vec())
    }

    /// The layout's runtime with `words` written into its immutables, in declaration order.
    fn gkr_whir_code(words: [B256; 4]) -> Vec<u8> {
        let (mut code, declared) = gkr_whir_layout();
        for (ranges, word) in declared.iter().zip(words) {
            for range in ranges {
                code[range.clone()].copy_from_slice(word.as_slice());
            }
        }
        code
    }

    /// The immutables a correct deployment writes.
    fn good_words() -> [B256; 4] {
        [
            REGISTRY.into_word(),
            SETUP.into_word(),
            keccak256(SETUP_RUNTIME),
            final_pc_word(FINAL_PC),
        ]
    }

    fn gkr_whir_pins() -> GkrWhirVerifierPins {
        GkrWhirVerifierPins::of(&[&gkr_whir_layout().0], SETUP_RUNTIME, FINAL_PC)
    }

    /// Judges a verifier at `BACKEND`, the provider answering the code reads with `codes` in
    /// order: the verifier, then its registry and its setup data contract.
    async fn judge_gkr_whir(
        codes: &[&[u8]],
        pins: Result<GkrWhirVerifierPins, String>,
    ) -> VerificationResult {
        let asserter = Asserter::new();
        for code in codes {
            asserter.push_success(&Bytes::copy_from_slice(code));
        }
        let provider = ProviderBuilder::new().connect_mocked_client(asserter.clone());
        let (runtime, declared) = gkr_whir_layout();
        let build = ReviewedBuild::from_artifacts(
            CodeIdentity::empty(),
            vec![(
                "ZKsyncOSAirbenderV3Registry.sol",
                GKR_WHIR_REGISTRY,
                Vec::new(),
                REGISTRY_RUNTIME.to_vec(),
                Vec::new(),
            )],
        )
        .with_gkr_whir_artifact(pins, runtime, declared);
        let mut result = VerificationResult::default();
        judge_gkr_whir_verifier(&provider, &build, &mut result, "the verifier", BACKEND)
            .await
            .unwrap();
        assert!(asserter.read_q().is_empty());
        result
    }

    #[tokio::test]
    async fn the_pinned_gkr_whir_verifier_passes() {
        let code = gkr_whir_code(good_words());
        let result = judge_gkr_whir(
            &[&code, REGISTRY_RUNTIME, SETUP_RUNTIME],
            Ok(gkr_whir_pins()),
        )
        .await;
        assert_eq!((result.errors, result.warnings), (0, 0));
    }

    #[tokio::test]
    async fn other_gkr_whir_verifier_code_fails() {
        let mut code = gkr_whir_code(good_words());
        *code.last_mut().unwrap() ^= 1;
        let result = judge_gkr_whir(&[&code], Ok(gkr_whir_pins())).await;
        assert_eq!(result.errors, 1);
        assert!(result.has_error("which is not the pinned Airbender v3 GkrWhirVerifier"));
        let short = judge_gkr_whir(&[&code[..100]], Ok(gkr_whir_pins())).await;
        assert!(short.has_error("do not fit"));
    }

    /// Each immutable is held to the pin: a registry that is not the reviewed one, a setup data
    /// contract running other code, another setup hash and another final PC each fail.
    #[tokio::test]
    async fn each_wrong_gkr_whir_immutable_fails() {
        let other_registry = judge_gkr_whir(
            &[
                &gkr_whir_code(good_words()),
                b"a registry that writes state",
                SETUP_RUNTIME,
            ],
            Ok(gkr_whir_pins()),
        )
        .await;
        assert_eq!(other_registry.errors, 1);
        assert!(other_registry.has_error("does not run the reviewed ZKsyncOSAirbenderV3Registry"));

        let other_setup = judge_gkr_whir(
            &[
                &gkr_whir_code(good_words()),
                REGISTRY_RUNTIME,
                b"another setup",
            ],
            Ok(gkr_whir_pins()),
        )
        .await;
        assert_eq!(other_setup.errors, 1);
        assert!(other_setup.has_error("is not the pinned setup data contract"));

        let mut words = good_words();
        words[2] = keccak256(b"another setup");
        let other_hash = judge_gkr_whir(
            &[&gkr_whir_code(words), REGISTRY_RUNTIME, SETUP_RUNTIME],
            Ok(gkr_whir_pins()),
        )
        .await;
        assert_eq!(other_hash.errors, 1);
        assert!(other_hash.has_error("expects setup runtime hash"));

        let mut words = good_words();
        words[3] = final_pc_word(FINAL_PC + 4);
        let other_pc = judge_gkr_whir(
            &[&gkr_whir_code(words), REGISTRY_RUNTIME, SETUP_RUNTIME],
            Ok(gkr_whir_pins()),
        )
        .await;
        assert_eq!(other_pc.errors, 1);
        assert!(other_pc.has_error("expects final PC word"));

        let mut words = good_words();
        words[0] = B256::repeat_byte(0xFF);
        let not_an_address =
            judge_gkr_whir(&[&gkr_whir_code(words), SETUP_RUNTIME], Ok(gkr_whir_pins())).await;
        assert_eq!(not_an_address.errors, 1);
        assert!(not_an_address.has_error("which is not an address"));
    }

    #[tokio::test]
    async fn an_unpinned_or_missing_gkr_whir_verifier_fails() {
        let code = gkr_whir_code(good_words());
        let unpinned = judge_gkr_whir(
            &[&code],
            Ok(GkrWhirVerifierPins::of(&[], SETUP_RUNTIME, FINAL_PC)),
        )
        .await;
        assert!(unpinned.has_error("pins none"));
        let missing = judge_gkr_whir(&[&[]], Ok(gkr_whir_pins())).await;
        assert!(missing.has_error("has NO code"));
        let unreadable = judge_gkr_whir(&[&code], Err("cannot read".to_string())).await;
        assert!(unreadable.has_error("cannot be read"));
    }
}

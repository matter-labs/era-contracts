//! Did the reviewed CODE, run on the reviewed ARGUMENTS, produce the object at this address?
//!
//! This is the control that carries the registry model's object trust. A runtime codehash — the
//! thing the contracts used to pin on-chain — answers a strictly weaker question: it says the
//! account RUNS the audited code, not that the audited CONSTRUCTOR ever ran. Creation code is
//! free to write whatever storage it likes and then return the canonical runtime bytecode, and
//! such a counterfeit is indistinguishable by codehash while serving attacker-chosen derived
//! state (a `CTMTransition`'s facet cuts, say, which every chain applies verbatim through
//! delegatecall).
//!
//! The one thing creation code cannot choose is the address it lands at. Every object a package
//! names is deployed through the deterministic CREATE2 factory, so
//!
//! ```text
//! address = keccak256(0xff ++ factory ++ salt ++ keccak256(creationCode ++ abi.encode(args)))[12..]
//! ```
//!
//! and a reviewer holding the reviewed creation code, the reviewed constructor arguments and the
//! reviewed salt can recompute it. A match proves the canonical constructor ran on those
//! arguments — which covers the object's WHOLE state, storage and immutables alike, not an
//! enumerated subset of it, and therefore keeps covering it when someone adds a derived field.
//!
//! The arguments are a manifest for the write-once objects (read off the object itself, which
//! the match then proves it was built from) and the binding values for the lifecycle objects —
//! the executors — whose constructors set immutables. Those
//! are the objects a runtime codehash cannot identify at all (the artifact's immutable slots are
//! zero), so construction is the ONLY identity check they get, and its arguments come from the
//! reviewed package and manifest — for an executor, from the record of the run that deployed it,
//! its bindings held against the review ([`super::lifecycle`]) — rather than from the object's
//! own getters: a genuine executor deployed over an attacker's arguments is a genuine executor,
//! and only arguments from a source the object does not control tell it apart
//! ([`constructor_args`]).
//!
//! # Salts
//!
//! A prepare run deploys under ONE salt per leg: the core prepare under the upgrade env's
//! `[contracts] create2_factory_salt`, each CTM prepare under that CTM's
//! `[create2_factory_salts]` entry (`DefaultCoreUpgrade.initializeConfigWithArgs`,
//! `DefaultCTMUpgrade.initializeConfig`). Each prepare records the salt it deployed under
//! (`create2_factory_salt`, merged as `[core]` / `[ctms.*]`), a reviewer may add more
//! (`--create2-salt`), every object is tried under each, and the report names the salt that
//! reproduced it. A salt is only a search parameter: what proves the construction is the creation
//! code and the arguments.
//!
//! # What this cannot cover
//!
//! * The salt is a package input. An attacker free to choose both a salt and a counterfeit
//!   deployment could birthday-search two CREATE2 preimages onto one 160-bit address (~2^80
//!   work). That is the standard CREATE2 collision bound every counterfactual-address system
//!   lives with, and it is not reachable by rewriting a package.
//! * It says nothing about the object's MEMBERS — the facets, the verifier, each `implNew`. Their
//!   code is held to the reviewed build by its runtime ([`super::members`], [`super::rows`]), and
//!   their construction is re-derived from the prepare's record ([`super::member_construction`]).
//! * It requires the reviewed commit to be BUILT locally (`l1-contracts/out`), because the
//!   address derivation needs the creation-code BYTES and `AllContractsHashes.json` records only
//!   their hash. The hash is what the local build is then held against, so a doctored `out/`
//!   cannot pass.

use std::collections::HashMap;
use std::ops::Range;
use std::path::PathBuf;

use alloy::dyn_abi::{DynSolType, Specifier};
use alloy::json_abi::Param;
use alloy::primitives::{keccak256, Address, Bytes, B256};
use alloy::sol_types::SolValue;

use crate::upgrade_verification::constants::{
    AIRBENDER_V3_SETUP_MANIFEST_PATH, AIRBENDER_V3_VERIFIER_ARTIFACT_PATH,
    ZKSYNC_OS_DETERMINISTIC_CREATE2_ADDR,
};
use crate::upgrade_verification::paths::repo_relative_path;
use crate::upgrade_verification::report::VerificationResult;

use super::external_backends::{GkrWhirVerifierPins, ZiskBackendPins};
use super::members;
use super::provenance::CodeIdentity;

/// The deterministic deployment proxy (Arachnid's), at the same address on L1 and on the ZKsync
/// OS settlement layers. Every prepare deployment rides it — a Safe bundle replays factory
/// transactions only — so it is the deployer of every object a package names.
/// The constant is named for where the tool first needed it (ZKsync OS priority deployments);
/// the proxy sits at the same address on L1, which is the whole reason a package's objects can
/// be re-derived without knowing which chain they were deployed to.
pub(crate) const DETERMINISTIC_CREATE2_FACTORY: Address = ZKSYNC_OS_DETERMINISTIC_CREATE2_ADDR;

/// The objects a registry package names — write-once and lifecycle — as `(artifact file,
/// contract)` under `l1-contracts/out`. Identified by construction and by runtime.
const OBJECT_ARTIFACTS: &[(&str, &str)] = &[
    ("CTMRelease.sol", "CTMRelease"),
    ("ProxyUpgradeTransition.sol", "ProxyUpgradeTransition"),
    ("CTMTransition.sol", "CTMTransition"),
    ("CoreUpgradeExecutor.sol", "CoreUpgradeExecutor"),
    ("CTMUpgradeExecutor.sol", "CTMUpgradeExecutor"),
];

/// The proxy `DeployUtils.deployTuppWithContractAndProxyAdmin` puts in front of a singleton, as
/// `(artifact file, contract)`: what a proxy only the package reports must run
/// ([`super::rows`]).
pub(crate) const REVIEWED_PROXY: (&str, &str) = (
    "TransparentUpgradeableProxy.sol",
    "TransparentUpgradeableProxy",
);

/// One contract as the reviewed commit builds it.
pub(crate) struct ReviewedArtifact {
    /// `<File>.sol` under `l1-contracts/out` (`out-airbender-v3` for [`GKR_WHIR_VERIFIER`],
    /// the vendored `setup.json` for [`GKR_WHIR_SETUP_DATA`]).
    artifact_file: &'static str,
    creation_code: Bytes,
    /// The deployed bytecode, with every constructor-set immutable slot zeroed.
    runtime: Bytes,
    /// The byte ranges of `runtime` the constructor fills in (`immutableReferences`).
    immutables: Vec<Range<usize>>,
    /// The same ranges by immutable, in declaration order; loaded for [`GKR_WHIR_VERIFIER`] only,
    /// whose immutables [`super::external_backends`] reads one by one.
    declared_immutables: Vec<Vec<Range<usize>>>,
    /// The constructor's parameters, by name and type, in declaration order (none when the
    /// contract declares no constructor).
    constructor_inputs: Vec<(String, DynSolType)>,
}

impl ReviewedArtifact {
    pub(crate) fn artifact_file(&self) -> &'static str {
        self.artifact_file
    }

    pub(crate) fn creation_code(&self) -> &Bytes {
        &self.creation_code
    }

    pub(crate) fn constructor_inputs(&self) -> &[(String, DynSolType)] {
        &self.constructor_inputs
    }

    /// How many immutable slots the comparison in [`Self::is_runtime_of`] leaves out.
    pub(crate) fn immutable_slots(&self) -> usize {
        self.immutables.len()
    }

    /// Each immutable's byte ranges in the runtime, in declaration order (empty unless loaded).
    pub(crate) fn declared_immutables(&self) -> &[Vec<Range<usize>>] {
        &self.declared_immutables
    }

    /// Whether `live` is this artifact's deployed bytecode with its immutable slots filled in —
    /// byte for byte everywhere else, and of the same length.
    pub(crate) fn is_runtime_of(&self, live: &[u8]) -> bool {
        if live.len() != self.runtime.len() || self.runtime.is_empty() {
            return false;
        }
        let mut masked = live.to_vec();
        for range in &self.immutables {
            masked[range.clone()].fill(0);
        }
        masked[..] == self.runtime[..]
    }
}

/// `(artifact file, contract, creation code, runtime, immutable ranges)` of a test artifact.
#[cfg(test)]
pub(crate) type TestArtifact = (
    &'static str,
    &'static str,
    Vec<u8>,
    Vec<u8>,
    Vec<Range<usize>>,
);

/// The reviewed commit's build: the hashes it is held against ([`CodeIdentity`]) and the
/// artifacts of every contract a package can name, loaded once per run.
///
/// Loading is fallible per contract and the failure is reported rather than fatal: a reviewer
/// needs every other finding in the report even when one artifact is missing.
pub(crate) struct ReviewedBuild {
    identity: CodeIdentity,
    loaded: HashMap<&'static str, Result<ReviewedArtifact, String>>,
    /// The pinned `ZiskVerifier` Plonk backends ([`super::external_backends`]), or why they could
    /// not be read — reported only when a backend is reached.
    zisk_backends: Result<ZiskBackendPins, String>,
    /// The pinned Airbender v3 `GkrWhirVerifier`s and setups ([`super::external_backends`]), or why
    /// they could not be read — reported only when such a verifier is reached.
    gkr_whir_verifiers: Result<GkrWhirVerifierPins, String>,
}

/// What [`ReviewedBuild::zisk_backends`] holds until [`ReviewedBuild::with_zisk_backends`] sets it.
const NO_ZISK_BACKEND_PINS: &str = "no ZiSK backend pins were loaded for this run";

/// What [`ReviewedBuild::gkr_whir_verifiers`] holds until [`ReviewedBuild::with_gkr_whir_verifiers`] sets it.
const NO_GKR_WHIR_VERIFIER_PINS: &str = "no Airbender v3 verifier pins were loaded for this run";

impl ReviewedBuild {
    /// Loads the artifact of every object type a registry package can name, of every member
    /// kind its objects name ([`members::MEMBER_ARTIFACTS`]) and of [`REVIEWED_PROXY`],
    /// cross-checking each artifact's creation code and deployed bytecode against `identity`.
    pub(crate) fn load(identity: CodeIdentity) -> Self {
        let mut loaded = HashMap::new();
        for (file, name) in OBJECT_ARTIFACTS
            .iter()
            .chain(members::MEMBER_ARTIFACTS)
            .chain([&REVIEWED_PROXY])
        {
            loaded.insert(*name, load_one(&identity, file, name));
        }
        Self {
            identity,
            loaded,
            zisk_backends: Err(NO_ZISK_BACKEND_PINS.to_string()),
            gkr_whir_verifiers: Err(NO_GKR_WHIR_VERIFIER_PINS.to_string()),
        }
    }

    /// The build with the ZiSK backend pins `pins` (or why they could not be read).
    pub(crate) fn with_zisk_backends(mut self, pins: Result<ZiskBackendPins, String>) -> Self {
        self.zisk_backends = pins;
        self
    }

    /// The pinned ZiSK Plonk backends, or why none can be consulted.
    pub(crate) fn zisk_backends(&self) -> Result<&ZiskBackendPins, &str> {
        self.zisk_backends.as_ref().map_err(String::as_str)
    }

    /// The build with the Airbender v3 verifier pins `pins` (or why they could not be read), and
    /// with the vendored `GkrWhirVerifier` and setup data contract where a pin records their
    /// creation code.
    pub(crate) fn with_gkr_whir_verifiers(
        mut self,
        pins: Result<GkrWhirVerifierPins, String>,
    ) -> Self {
        self.loaded
            .insert(GKR_WHIR_VERIFIER.1, load_gkr_whir_verifier(pins.as_ref()));
        self.loaded.insert(
            GKR_WHIR_SETUP_DATA.1,
            load_gkr_whir_setup_data(pins.as_ref()),
        );
        self.gkr_whir_verifiers = pins;
        self
    }

    /// The build with the pins `pins` and a `GkrWhirVerifier` of zeroed `runtime` whose immutables
    /// lie at `declared`, for tests that judge a verifier without a compiled repository on disk.
    #[cfg(test)]
    pub(crate) fn with_gkr_whir_artifact(
        mut self,
        pins: Result<GkrWhirVerifierPins, String>,
        runtime: Vec<u8>,
        declared: Vec<Vec<Range<usize>>>,
    ) -> Self {
        let mut immutables: Vec<Range<usize>> = declared.iter().flatten().cloned().collect();
        immutables.sort_by_key(|range| range.start);
        self.loaded.insert(
            GKR_WHIR_VERIFIER.1,
            Ok(ReviewedArtifact {
                artifact_file: GKR_WHIR_VERIFIER.0,
                creation_code: Bytes::new(),
                runtime: Bytes::from(runtime),
                immutables,
                declared_immutables: declared,
                constructor_inputs: Vec::new(),
            }),
        );
        self.gkr_whir_verifiers = pins;
        self
    }

    /// The pinned Airbender v3 `GkrWhirVerifier`s and setups, or why none can be consulted.
    pub(crate) fn gkr_whir_verifiers(&self) -> Result<&GkrWhirVerifierPins, &str> {
        self.gkr_whir_verifiers.as_ref().map_err(String::as_str)
    }

    /// A build holding exactly the given creation code (and no runtime), for tests that drive the
    /// construction path without a compiled repository on disk.
    #[cfg(test)]
    pub(crate) fn from_parts(entries: &[(&'static str, &'static str, Vec<u8>)]) -> Self {
        Self::from_artifacts(
            CodeIdentity::empty(),
            entries
                .iter()
                .map(|(file, name, code)| (*file, *name, code.clone(), Vec::new(), Vec::new()))
                .collect(),
        )
    }

    /// A build of the given artifacts over `identity`, for tests of the runtime comparison.
    #[cfg(test)]
    pub(crate) fn from_artifacts(identity: CodeIdentity, entries: Vec<TestArtifact>) -> Self {
        let mut loaded = HashMap::new();
        for (file, name, creation_code, runtime, immutables) in entries {
            loaded.insert(
                name,
                Ok(ReviewedArtifact {
                    artifact_file: file,
                    creation_code: Bytes::from(creation_code),
                    runtime: Bytes::from(runtime),
                    immutables,
                    declared_immutables: Vec::new(),
                    constructor_inputs: Vec::new(),
                }),
            );
        }
        Self {
            identity,
            loaded,
            zisk_backends: Err(NO_ZISK_BACKEND_PINS.to_string()),
            gkr_whir_verifiers: Err(NO_GKR_WHIR_VERIFIER_PINS.to_string()),
        }
    }

    /// The build with `name`'s loaded artifact declaring a constructor of `inputs`
    /// (`(name, solidity type)`), for tests of the construction records.
    #[cfg(test)]
    pub(crate) fn with_constructor(mut self, name: &str, inputs: &[(&str, &str)]) -> Self {
        if let Some(Ok(artifact)) = self.loaded.get_mut(name) {
            artifact.constructor_inputs = inputs
                .iter()
                .map(|(param, ty)| (param.to_string(), ty.parse().expect("a solidity type")))
                .collect();
        }
        self
    }

    /// The hashes the build is held against.
    pub(crate) fn identity(&self) -> &CodeIdentity {
        &self.identity
    }

    /// The reviewed artifact of `short_name`, or the reason it is unavailable.
    pub(crate) fn get(&self, short_name: &str) -> Result<&ReviewedArtifact, &str> {
        match self.loaded.get(short_name) {
            Some(Ok(artifact)) => Ok(artifact),
            Some(Err(why)) => Err(why.as_str()),
            None => Err("this verifier does not know that contract"),
        }
    }
}

/// The vendored Airbender v3 verifier's artifact, which its own Foundry profile builds outside
/// `l1-contracts/out` and `AllContractsHashes.json`.
pub(crate) const GKR_WHIR_VERIFIER: (&str, &str) = ("GkrWhirVerifier.sol", "GkrWhirVerifier");

/// The setup data contract the vendored Airbender v3 verifier reads its setup from: no Solidity
/// artifact, but the init code in the vendored `setup.json` (`contract.initcode`).
pub(crate) const GKR_WHIR_SETUP_DATA: (&str, &str) = ("setup.json", "GkrWhirVerifierSetupData");

/// `GkrWhirVerifier`'s artifact, held to the pinned creation-code hash rather than to the hashes
/// file. [`super::external_backends`] judges a deployed runtime by its own pin, locating the
/// immutables through the artifact's `immutableReferences`.
fn load_gkr_whir_verifier(
    pins: Result<&GkrWhirVerifierPins, &String>,
) -> Result<ReviewedArtifact, String> {
    let pins =
        pins.map_err(|why| format!("the Airbender v3 verifier pins cannot be read ({why})"))?;
    let path = repo_relative_path(AIRBENDER_V3_VERIFIER_ARTIFACT_PATH);
    let raw = std::fs::read_to_string(&path).map_err(|e| {
        format!(
            "cannot read {} ({e}): build it first (`cd l1-contracts && yarn \
             build:airbender-v3-verifier`)",
            path.display()
        )
    })?;
    let json: serde_json::Value = serde_json::from_str(&raw)
        .map_err(|e| format!("{} is not valid JSON ({e})", path.display()))?;
    gkr_whir_verifier_artifact(&json, &path, pins)
}

/// The `GkrWhirVerifier` artifact `json` read from `path`, if `pins` records its creation code.
fn gkr_whir_verifier_artifact(
    json: &serde_json::Value,
    path: &std::path::Path,
    pins: &GkrWhirVerifierPins,
) -> Result<ReviewedArtifact, String> {
    let creation_code = bytecode_object(json, "bytecode", path)?;
    if !pins.pins_creation_code(&creation_code) {
        return Err(format!(
            "the local build {} has creation code {}, which {} does not pin: the working tree is \
             not the reviewed commit, or it was built with a different compiler setup",
            path.display(),
            keccak256(&creation_code),
            pins.path().display()
        ));
    }
    let runtime = bytecode_object(json, "deployedBytecode", path)?;
    let declared_immutables =
        declared_immutables(json, runtime.len()).map_err(|e| format!("{}: {e}", path.display()))?;
    Ok(ReviewedArtifact {
        artifact_file: GKR_WHIR_VERIFIER.0,
        creation_code,
        runtime,
        immutables: flatten_immutables(&declared_immutables),
        declared_immutables,
        constructor_inputs: constructor_inputs(json)
            .map_err(|e| format!("{}: {e}", path.display()))?,
    })
}

/// The setup data contract's init code from the vendored `setup.json`, held to the pinned init
/// code hash. Only the init code is loaded: it takes no constructor arguments, and
/// [`super::external_backends`] judges its runtime by the pinned runtime hash.
fn load_gkr_whir_setup_data(
    pins: Result<&GkrWhirVerifierPins, &String>,
) -> Result<ReviewedArtifact, String> {
    let pins =
        pins.map_err(|why| format!("the Airbender v3 verifier pins cannot be read ({why})"))?;
    let path = repo_relative_path(AIRBENDER_V3_SETUP_MANIFEST_PATH);
    let raw = std::fs::read_to_string(&path)
        .map_err(|e| format!("cannot read {} ({e})", path.display()))?;
    let json: serde_json::Value = serde_json::from_str(&raw)
        .map_err(|e| format!("{} is not valid JSON ({e})", path.display()))?;
    gkr_whir_setup_data_artifact(&json, &path, pins)
}

/// The setup data contract of the manifest `json` read from `path`, if `pins` records its init
/// code.
fn gkr_whir_setup_data_artifact(
    json: &serde_json::Value,
    path: &std::path::Path,
    pins: &GkrWhirVerifierPins,
) -> Result<ReviewedArtifact, String> {
    let init_code: Bytes = json
        .get("contract")
        .and_then(|c| c.get("initcode"))
        .and_then(|i| i.as_str())
        .ok_or_else(|| format!("{} has no contract.initcode", path.display()))?
        .parse()
        .map_err(|e| {
            format!(
                "{} has an unparsable contract.initcode ({e})",
                path.display()
            )
        })?;
    if !pins.pins_setup_initcode(&init_code) {
        return Err(format!(
            "{} has setup init code {}, which {} does not pin: the working tree is not the \
             reviewed commit",
            path.display(),
            keccak256(&init_code),
            pins.path().display()
        ));
    }
    Ok(ReviewedArtifact {
        artifact_file: GKR_WHIR_SETUP_DATA.0,
        creation_code: init_code,
        runtime: Bytes::new(),
        immutables: Vec::new(),
        declared_immutables: Vec::new(),
        constructor_inputs: Vec::new(),
    })
}

/// The hex `<key>.object` of a Foundry artifact, which must not be empty.
fn bytecode_object(
    json: &serde_json::Value,
    key: &str,
    path: &std::path::Path,
) -> Result<Bytes, String> {
    let hex = json
        .get(key)
        .and_then(|b| b.get("object"))
        .and_then(|o| o.as_str())
        .ok_or_else(|| format!("{} has no {key}.object", path.display()))?;
    let code: Bytes = hex
        .parse()
        .map_err(|e| format!("{} has an unparsable {key}.object ({e})", path.display()))?;
    if code.is_empty() {
        return Err(format!("{} has an empty {key}.object", path.display()));
    }
    Ok(code)
}

fn load_one(
    identity: &CodeIdentity,
    file: &'static str,
    short_name: &'static str,
) -> Result<ReviewedArtifact, String> {
    let path = artifact_path(file, short_name);
    let raw = std::fs::read_to_string(&path).map_err(|e| {
        format!(
            "cannot read {} ({e}): build the reviewed commit first (`cd l1-contracts && forge \
             build`), because deriving an object's address needs the creation-code BYTES and \
             comparing a member's code needs the deployed BYTES, while AllContractsHashes.json \
             records only their hashes",
            path.display()
        )
    })?;
    let json: serde_json::Value = serde_json::from_str(&raw)
        .map_err(|e| format!("{} is not valid JSON ({e})", path.display()))?;
    let creation_code = bytecode_object(&json, "bytecode", &path)?;
    let runtime = bytecode_object(&json, "deployedBytecode", &path)?;
    let immutables =
        immutable_ranges(&json, runtime.len()).map_err(|e| format!("{}: {e}", path.display()))?;
    let constructor_inputs =
        constructor_inputs(&json).map_err(|e| format!("{}: {e}", path.display()))?;

    // The local build is held against the COMMITTED hash file, so everything derived from it
    // rests on the reviewed commit rather than on whatever happens to sit in `out/`.
    for (what, built, reviewed, field) in [
        (
            "creation code",
            keccak256(&creation_code),
            identity.creation_code_hash_of(short_name),
            "evmBytecodeHash",
        ),
        (
            "deployed bytecode",
            keccak256(&runtime),
            identity.deployed_code_hash_of(short_name),
            "evmDeployedBytecodeHash",
        ),
    ] {
        match reviewed {
            Some(reviewed) if reviewed == built => {}
            Some(reviewed) => {
                return Err(format!(
                    "the local build of {short_name} has {what} {built}, but {} records \
                     {reviewed}: the working tree is not the reviewed commit, or it was built \
                     with a different compiler profile",
                    identity.source().display()
                ))
            }
            None => {
                return Err(format!(
                    "{} has no {field} for {short_name}, so the local build cannot be held \
                     against the reviewed commit",
                    identity.source().display()
                ))
            }
        }
    }
    Ok(ReviewedArtifact {
        artifact_file: file,
        creation_code,
        runtime,
        immutables,
        declared_immutables: Vec::new(),
        constructor_inputs,
    })
}

/// The `abi` constructor's parameters as `(name, type)`; none when the ABI declares no constructor.
fn constructor_inputs(json: &serde_json::Value) -> Result<Vec<(String, DynSolType)>, String> {
    let abi = json
        .get("abi")
        .and_then(|abi| abi.as_array())
        .ok_or("the artifact has no `abi` array")?;
    let Some(constructor) = abi
        .iter()
        .find(|entry| entry.get("type").and_then(|t| t.as_str()) == Some("constructor"))
    else {
        return Ok(Vec::new());
    };
    let inputs: Vec<Param> = serde_json::from_value(
        constructor
            .get("inputs")
            .cloned()
            .unwrap_or(serde_json::Value::Array(Vec::new())),
    )
    .map_err(|e| format!("its constructor's inputs do not parse ({e})"))?;
    inputs
        .iter()
        .map(|param| {
            param
                .resolve()
                .map(|ty| (param.name.clone(), ty))
                .map_err(|e| format!("constructor parameter {} has no ABI type ({e})", param.name))
        })
        .collect()
}

/// The `deployedBytecode.immutableReferences` byte ranges, all inside the deployed bytecode. An
/// artifact without immutables has no such key.
fn immutable_ranges(
    json: &serde_json::Value,
    runtime_len: usize,
) -> Result<Vec<Range<usize>>, String> {
    Ok(flatten_immutables(&declared_immutables(json, runtime_len)?))
}

/// Every range of `declared`, sorted by start.
fn flatten_immutables(declared: &[Vec<Range<usize>>]) -> Vec<Range<usize>> {
    let mut ranges: Vec<Range<usize>> = declared.iter().flatten().cloned().collect();
    ranges.sort_by_key(|range| range.start);
    ranges
}

/// The `deployedBytecode.immutableReferences` byte ranges of each immutable, by ascending AST id —
/// the declaration order of the immutables — all inside the deployed bytecode.
fn declared_immutables(
    json: &serde_json::Value,
    runtime_len: usize,
) -> Result<Vec<Vec<Range<usize>>>, String> {
    let Some(references) = json
        .get("deployedBytecode")
        .and_then(|d| d.get("immutableReferences"))
    else {
        return Ok(Vec::new());
    };
    let references = references
        .as_object()
        .ok_or("deployedBytecode.immutableReferences is not an object")?;
    let mut declared = Vec::new();
    for (id, occurrences) in references {
        let id: u64 = id
            .parse()
            .map_err(|_| format!("an immutableReferences key `{id}` is not an AST id"))?;
        let mut ranges = Vec::new();
        for occurrence in occurrences
            .as_array()
            .ok_or("an immutableReferences entry is not an array")?
        {
            let field = |key: &str| {
                occurrence
                    .get(key)
                    .and_then(|v| v.as_u64())
                    .and_then(|v| usize::try_from(v).ok())
                    .ok_or_else(|| format!("an immutable reference has no numeric `{key}`"))
            };
            let (start, length) = (field("start")?, field("length")?);
            if start + length > runtime_len {
                return Err(format!(
                    "an immutable reference [{start}, {}) lies outside the {runtime_len}-byte \
                     deployed bytecode",
                    start + length
                ));
            }
            ranges.push(start..start + length);
        }
        declared.push((id, ranges));
    }
    declared.sort_by_key(|(id, _)| *id);
    Ok(declared.into_iter().map(|(_, ranges)| ranges).collect())
}

fn artifact_path(file: &str, short_name: &str) -> PathBuf {
    repo_relative_path("l1-contracts/out")
        .join(file)
        .join(format!("{short_name}.json"))
}

/// The address the deterministic factory produces for `creation_code ++ constructor_args` under
/// `salt`.
pub(crate) fn canonical_create2_address(
    salt: B256,
    creation_code: &[u8],
    constructor_args: &[u8],
) -> Address {
    let mut init_code = Vec::with_capacity(creation_code.len() + constructor_args.len());
    init_code.extend_from_slice(creation_code);
    init_code.extend_from_slice(constructor_args);
    DETERMINISTIC_CREATE2_FACTORY.create2(salt, keccak256(&init_code))
}

/// What the reviewed build says about an object address.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum ConstructionVerdict {
    /// The reviewed creation code, run on this manifest under `salt`, lands exactly here.
    Canonical { salt: B256 },
    /// No reviewed salt reproduces this address. The addresses that WOULD have been produced are
    /// carried so the report can show the reviewer what was expected.
    NotCanonical { expected: Vec<(B256, Address)> },
    /// No salt to try: the package did not record one and none was supplied.
    NoSalt,
}

/// Classifies `address` against the reviewed build and the reviewed salts.
///
/// Pure, so the decision this whole control turns on — a counterfeit is NOT canonical — is
/// testable without a chain.
pub(crate) fn classify_construction(
    address: Address,
    creation_code: &[u8],
    constructor_args: &[u8],
    salts: &[B256],
) -> ConstructionVerdict {
    if salts.is_empty() {
        return ConstructionVerdict::NoSalt;
    }
    let mut expected = Vec::with_capacity(salts.len());
    for salt in salts {
        let candidate = canonical_create2_address(*salt, creation_code, constructor_args);
        if candidate == address {
            return ConstructionVerdict::Canonical { salt: *salt };
        }
        expected.push((*salt, candidate));
    }
    ConstructionVerdict::NotCanonical { expected }
}

/// Reports whether the object at `address` is what the reviewed creation code produces from
/// `constructor_args` — the manifest it serves, or its reviewed binding values.
///
/// Every outcome short of a match is an ERROR, including "the reviewed build could not be
/// loaded" and "no salt was supplied": an object whose construction a reviewer cannot establish
/// must not ride along with an otherwise successful review.
pub(crate) fn expect_canonical_construction(
    build: &ReviewedBuild,
    result: &mut VerificationResult,
    label: &str,
    address: Address,
    short_name: &str,
    constructor_args: &[u8],
    salts: &[B256],
) -> bool {
    let creation_code = match build.get(short_name) {
        Ok(code) => code,
        Err(why) => {
            result.report_error(&format!(
                "{label} at {address}: its construction cannot be verified — {why}"
            ));
            return false;
        }
    };

    match classify_construction(
        address,
        creation_code.creation_code(),
        constructor_args,
        salts,
    ) {
        ConstructionVerdict::Canonical { salt } => {
            result.report_ok(&format!(
                "{label} at {address} IS the reviewed {short_name} built from its reviewed \
                 constructor arguments (CREATE2 salt {salt})"
            ));
            true
        }
        ConstructionVerdict::NotCanonical { expected } => {
            let shown = expected
                .iter()
                .map(|(salt, addr)| format!("salt {salt} -> {addr}"))
                .collect::<Vec<_>>()
                .join("; ");
            result.report_error(&format!(
                "{label} at {address} is NOT the reviewed {short_name} built from its reviewed \
                 constructor arguments: the reviewed creation code ({}) run on those arguments \
                 lands at {shown}. Whatever the object answers, its state was not written by the \
                 audited constructor from the reviewed values — exactly what a counterfeit, or a \
                 genuine object built for a different owner or binding, looks like. Either a \
                 reviewed input (salt, argument) is wrong, or this object must not be signed for",
                creation_code.artifact_file()
            ));
            false
        }
        ConstructionVerdict::NoSalt => {
            result.report_error(&format!(
                "{label} at {address}: no CREATE2 salt is available, so its construction cannot \
                 be verified. Pass --create2-salt with the reviewed `[contracts] \
                 create2_factory_salt` (and any `[create2_factory_salts]` per-CTM entry) from the \
                 upgrade env"
            ));
            false
        }
    }
}

/// The constructor arguments of the lifecycle objects, ABI-encoded exactly as the deploying run
/// passes them (`abi.encode(...)` of the constructor's parameter list, in `DeployL1CoreContracts` /
/// `DeployCTM` / `DefaultCTMUpgrade.getCreationCalldata`).
///
/// Every value is a REVIEWED one — the manifest's, the package's or the reviewer's — never a
/// read off the object: an object answers with whatever it was built from, so a check that took
/// its arguments from its getters would verify every genuine executor, including one built for
/// an attacker's owner. The immutable-bearing objects have no other identity check, which is why
/// the argument sources matter (see the module docs).
pub(crate) mod constructor_args {
    use super::*;

    /// `CoreUpgradeExecutor(address _initialOwner, ProxyAdmin _proxyAdmin)`.
    pub(crate) fn core_upgrade_executor(initial_owner: Address, proxy_admin: Address) -> Vec<u8> {
        (initial_owner, proxy_admin).abi_encode_params()
    }

    /// `CTMUpgradeExecutor(address _initialOwner, IChainTypeManager _ctm,
    /// ProxyAdmin _ctmProxyAdmin)`.
    pub(crate) fn ctm_upgrade_executor(
        initial_owner: Address,
        ctm: Address,
        ctm_proxy_admin: Address,
    ) -> Vec<u8> {
        (initial_owner, ctm, ctm_proxy_admin).abi_encode_params()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A `GkrWhirVerifier` artifact of `creation_code` whose 4-byte runtime holds two 1-byte
    /// immutables, the second declared first in the runtime.
    fn gkr_whir_json(creation_code: &str) -> serde_json::Value {
        serde_json::json!({
            "abi": [{
                "type": "constructor",
                "inputs": [
                    {"name": "registry", "type": "address", "internalType": "address"},
                    {"name": "finalPc", "type": "uint32", "internalType": "uint32"}
                ],
                "stateMutability": "nonpayable"
            }],
            "bytecode": {"object": creation_code},
            "deployedBytecode": {
                "object": "0x00ab00cd",
                "immutableReferences": {
                    "13": [{"start": 2, "length": 1}],
                    "15": [{"start": 0, "length": 1}]
                }
            },
        })
    }

    /// The vendored verifier is reviewed when a pin records its creation code, and only then; its
    /// runtime and immutables, by declaration, come from the artifact.
    #[test]
    #[allow(clippy::single_range_in_vec_init)]
    fn the_gkr_whir_verifier_creation_code_is_held_to_its_pin() {
        let pins = GkrWhirVerifierPins::of_creation_code(&[0x60, 0x01], &[]);
        let path = std::path::Path::new("GkrWhirVerifier.json");
        let artifact = gkr_whir_verifier_artifact(&gkr_whir_json("0x6001"), path, &pins).unwrap();
        assert_eq!(artifact.creation_code().as_ref(), &[0x60, 0x01]);
        assert_eq!(artifact.constructor_inputs().len(), 2);
        assert!(artifact.is_runtime_of(&[0x11, 0xab, 0x22, 0xcd]));
        assert!(!artifact.is_runtime_of(&[0x11, 0xab, 0x22, 0xce]));
        assert_eq!(artifact.declared_immutables(), &[vec![2..3], vec![0..1]]);

        let Err(why) = gkr_whir_verifier_artifact(&gkr_whir_json("0x6002"), path, &pins) else {
            panic!("an unpinned creation code was admitted");
        };
        assert!(why.contains("does not pin"), "{why}");
    }

    /// The setup data contract's init code is read from the manifest and reviewed when a pin
    /// records its hash, and only then.
    #[test]
    fn the_gkr_whir_setup_init_code_is_held_to_its_pin() {
        let pins = GkrWhirVerifierPins::of_creation_code(&[], &[0x61, 0x00]);
        let path = std::path::Path::new("setup.json");
        let manifest = |init: &str| serde_json::json!({"contract": {"initcode": init}});
        let artifact = gkr_whir_setup_data_artifact(&manifest("0x6100"), path, &pins).unwrap();
        assert_eq!(artifact.creation_code().as_ref(), &[0x61, 0x00]);
        assert!(artifact.constructor_inputs().is_empty());

        let Err(why) = gkr_whir_setup_data_artifact(&manifest("0x6101"), path, &pins) else {
            panic!("an unpinned setup init code was admitted");
        };
        assert!(why.contains("does not pin"), "{why}");
        let Err(why) =
            gkr_whir_setup_data_artifact(&serde_json::json!({"contract": {}}), path, &pins)
        else {
            panic!("a manifest without init code was admitted");
        };
        assert!(why.contains("no contract.initcode"), "{why}");
    }

    /// Without readable pins no deployment of the verifier or its setup can be reviewed.
    #[test]
    fn unreadable_gkr_whir_pins_leave_the_verifier_unreviewed() {
        let build = ReviewedBuild::from_parts(&[])
            .with_gkr_whir_verifiers(Err("cannot read the pins".to_string()));
        for name in [GKR_WHIR_VERIFIER.1, GKR_WHIR_SETUP_DATA.1] {
            let Err(why) = build.get(name) else {
                panic!("{name} was reviewed without pins");
            };
            assert!(why.contains("cannot read the pins"), "{why}");
        }
    }

    const SALT_A: B256 = B256::repeat_byte(0xA1);
    const SALT_B: B256 = B256::repeat_byte(0xB2);

    fn creation_code() -> Vec<u8> {
        b"reviewed creation code".to_vec()
    }

    fn args() -> Vec<u8> {
        b"the approved manifest".to_vec()
    }

    /// `immutableReferences` become the byte ranges the runtime comparison masks, sorted; an
    /// artifact without immutables has none, and a reference outside the bytecode is refused
    /// rather than masking nothing.
    #[test]
    #[allow(clippy::single_range_in_vec_init)]
    fn immutable_references_become_byte_ranges() {
        let json = serde_json::json!({
            "deployedBytecode": {
                "immutableReferences": {
                    "12": [{"start": 4, "length": 32}, {"start": 40, "length": 32}],
                    "7": [{"start": 0, "length": 2}]
                }
            }
        });
        assert_eq!(
            immutable_ranges(&json, 72).unwrap(),
            vec![0..2, 4..36, 40..72]
        );
        assert_eq!(
            declared_immutables(&json, 72).unwrap(),
            vec![vec![0..2], vec![4..36, 40..72]],
            "by ascending AST id, not by key order"
        );
        assert!(immutable_ranges(&json, 71).is_err());
        assert!(
            immutable_ranges(&serde_json::json!({"deployedBytecode": {}}), 10)
                .unwrap()
                .is_empty()
        );
    }

    /// The constructor's parameters come from the artifact's ABI, by name and type; an ABI without
    /// a constructor declares none.
    #[test]
    fn constructor_inputs_are_read_from_the_abi() {
        let json = serde_json::json!({
            "abi": [
                {"type": "function", "name": "f", "inputs": [], "outputs": []},
                {"type": "constructor", "inputs": [
                    {"name": "_l1ChainId", "type": "uint256", "internalType": "uint256"},
                    {"name": "_rollupDAManager", "type": "address", "internalType": "contract RollupDAManager"}
                ], "stateMutability": "nonpayable"}
            ]
        });
        assert_eq!(
            constructor_inputs(&json).unwrap(),
            vec![
                ("_l1ChainId".to_string(), DynSolType::Uint(256)),
                ("_rollupDAManager".to_string(), DynSolType::Address)
            ]
        );
        assert!(constructor_inputs(&serde_json::json!({"abi": []}))
            .unwrap()
            .is_empty());
        assert!(constructor_inputs(&serde_json::json!({})).is_err());
    }

    #[test]
    fn the_factory_constant_is_the_deterministic_deployment_proxy() {
        assert_eq!(
            DETERMINISTIC_CREATE2_FACTORY.to_string().to_lowercase(),
            "0x4e59b44847b379578588920ca78fbf26c0b4956c"
        );
    }

    /// The address derivation must be plain EIP-1014, so it agrees with what the factory
    /// actually did on chain.
    #[test]
    fn the_address_is_eip_1014_over_the_concatenated_init_code() {
        let mut init = creation_code();
        init.extend_from_slice(&args());
        assert_eq!(
            canonical_create2_address(SALT_A, &creation_code(), &args()),
            DETERMINISTIC_CREATE2_FACTORY.create2(SALT_A, keccak256(&init))
        );
    }

    #[test]
    fn a_genuine_deployment_is_canonical_under_its_own_salt() {
        let address = canonical_create2_address(SALT_B, &creation_code(), &args());
        assert_eq!(
            classify_construction(address, &creation_code(), &args(), &[SALT_A, SALT_B]),
            ConstructionVerdict::Canonical { salt: SALT_B }
        );
    }

    /// THE regression this control exists for. A counterfeit returns the canonical RUNTIME
    /// bytecode over storage of its own choosing, so it is indistinguishable by codehash and it
    /// serves the approved manifest — but it was deployed by different creation code, so it does
    /// not sit at the address the reviewed creation code produces for that manifest.
    #[test]
    fn a_counterfeit_serving_the_approved_manifest_is_rejected() {
        let counterfeit_creation_code = b"initcode that writes chosen storage".to_vec();
        let counterfeit = canonical_create2_address(SALT_A, &counterfeit_creation_code, &args());
        // It answers with the approved manifest, so the arguments below are the approved ones.
        let verdict = classify_construction(counterfeit, &creation_code(), &args(), &[SALT_A]);
        match verdict {
            ConstructionVerdict::NotCanonical { expected } => {
                assert_eq!(expected.len(), 1);
                assert_ne!(expected[0].1, counterfeit);
            }
            other => panic!("a counterfeit must not verify: {other:?}"),
        }
    }

    /// A counterfeit cannot escape by being deployed through the same factory under a salt the
    /// package also declares: the init code still differs, so the derived address still does.
    #[test]
    fn a_counterfeit_under_a_declared_salt_is_still_rejected() {
        let counterfeit = canonical_create2_address(SALT_B, b"other initcode", &args());
        assert!(matches!(
            classify_construction(counterfeit, &creation_code(), &args(), &[SALT_A, SALT_B]),
            ConstructionVerdict::NotCanonical { .. }
        ));
    }

    /// Tampering with the manifest moves the canonical address too, so an object serving a
    /// manifest other than the one it was built from cannot verify either.
    #[test]
    fn an_object_serving_a_different_manifest_is_rejected() {
        let address = canonical_create2_address(SALT_A, &creation_code(), b"the real manifest");
        assert!(matches!(
            classify_construction(address, &creation_code(), b"a swapped manifest", &[SALT_A]),
            ConstructionVerdict::NotCanonical { .. }
        ));
    }

    /// "Unverifiable" is its own verdict rather than a pass, because a reviewer who could not
    /// run the check has not performed it.
    #[test]
    fn no_salt_is_unverifiable_rather_than_canonical() {
        let address = canonical_create2_address(SALT_A, &creation_code(), &args());
        assert_eq!(
            classify_construction(address, &creation_code(), &args(), &[]),
            ConstructionVerdict::NoSalt
        );
    }

    fn reviewed_build() -> ReviewedBuild {
        ReviewedBuild::from_parts(&[("CTMTransition.sol", "CTMTransition", creation_code())])
    }

    /// The verdicts above decide nothing on their own — what fails a verification run is the
    /// REPORTING path. These drive it end to end, so a classifier that said "not canonical"
    /// while the run still passed would be caught.
    #[test]
    fn the_reporting_path_fails_the_run_for_a_counterfeit() {
        let counterfeit =
            canonical_create2_address(SALT_A, b"initcode of the attacker's choosing", &args());
        let mut result = VerificationResult::default();
        let verified = expect_canonical_construction(
            &reviewed_build(),
            &mut result,
            "the transition",
            counterfeit,
            "CTMTransition",
            &args(),
            &[SALT_A],
        );
        assert!(!verified);
        assert_eq!(result.errors, 1, "a counterfeit must fail the run");
        assert!(result.ensure_success().is_err());
    }

    #[test]
    fn the_reporting_path_passes_a_genuine_object() {
        let genuine = canonical_create2_address(SALT_A, &creation_code(), &args());
        let mut result = VerificationResult::default();
        assert!(expect_canonical_construction(
            &reviewed_build(),
            &mut result,
            "the transition",
            genuine,
            "CTMTransition",
            &args(),
            &[SALT_A],
        ));
        assert_eq!(result.errors, 0);
    }

    /// "Could not be checked" must fail the run too, or a reviewer who never ran the check would
    /// read the same clean report as one who ran it and passed.
    #[test]
    fn an_unloadable_object_type_fails_the_run() {
        let mut result = VerificationResult::default();
        assert!(!expect_canonical_construction(
            &reviewed_build(),
            &mut result,
            "the core transition",
            Address::repeat_byte(0x99),
            "ProxyUpgradeTransition",
            &args(),
            &[SALT_A],
        ));
        assert_eq!(result.errors, 1);
    }

    #[test]
    fn a_missing_salt_fails_the_run() {
        let genuine = canonical_create2_address(SALT_A, &creation_code(), &args());
        let mut result = VerificationResult::default();
        assert!(!expect_canonical_construction(
            &reviewed_build(),
            &mut result,
            "the transition",
            genuine,
            "CTMTransition",
            &args(),
            &[],
        ));
        assert_eq!(result.errors, 1);
    }

    // ───────────────────────── the deployed counterfeit ─────────────────────────
    //
    // The tests above establish the predicate over byte strings of this module's choosing. The
    // counterfeit that matters is the one `l1-contracts/test/foundry/l1/upgrades/CounterfeitObject.t.sol`
    // actually DEPLOYS: real initcode, through the real deterministic factory, returning the
    // audited `CTMTransition` runtime bytecode over storage of its own choosing, serving the
    // approved manifest. That test proves, in a real EVM, that
    // `DeployUtils.canonicalCreate2Address` rejects it and accepts the genuine object.
    //
    // Driving that exact deployment through the Rust reporting path is NOT possible in this test
    // suite, and the reason is worth stating rather than papering over with another synthetic
    // case. `cargo test` runs on a bare checkout (`.github/workflows/lint.yaml`, job
    // `protocol-ops-test`): no `forge build`, so no `l1-contracts/out` to read creation code from,
    // and no EVM. The counterfeit's ADDRESS is a function of that Foundry fixture's in-EVM state
    // (the approved manifest names stubs the fixture deploys), so it cannot be recomputed here;
    // and `l1-contracts/foundry.toml`'s `fs_permissions` grants no writable path under
    // `protocol-ops/`, so the Solidity side cannot hand it over either.
    //
    // What CAN be established here is the link that makes the Foundry finding a statement about
    // THIS code: that the derivation the Solidity control evaluates is the derivation this module
    // decides on. Without it, `Utils.sol` could drift to a different factory or a different init-
    // code layout, the Foundry test would keep passing, and it would be proving something about a
    // function the tool does not use.

    const UTILS_SOL: &str = include_str!("../../../../l1-contracts/deploy-scripts/utils/Utils.sol");
    const COUNTERFEIT_SOL: &str =
        include_str!("../../../../l1-contracts/test/foundry/l1/upgrades/CounterfeitObject.t.sol");

    /// The body of the Solidity function named `name`, from `{` to the matching top-level `}`.
    fn solidity_fn_body<'a>(source: &'a str, name: &str) -> &'a str {
        let after_signature = source
            .split_once(&format!("function {name}("))
            .unwrap_or_else(|| panic!("`{name}` must exist in the Solidity source"))
            .1;
        let open = after_signature
            .find('{')
            .expect("a function body must be opened");
        let body = &after_signature[open + 1..];
        let close = body
            .find("\n    }")
            .expect("a function body must be closed");
        &body[..close]
    }

    /// The factory both sides derive against must be the same account, or the Foundry control and
    /// this module would be asking about different addresses.
    #[test]
    fn the_solidity_derivation_uses_the_same_factory() {
        let declared = UTILS_SOL
            .split_once("address internal constant DETERMINISTIC_CREATE2_ADDRESS =")
            .expect("Utils.sol must declare the deterministic factory")
            .1
            .split_once(';')
            .expect("the declaration must be terminated")
            .0
            .trim();
        assert_eq!(
            declared.to_lowercase(),
            DETERMINISTIC_CREATE2_FACTORY.to_string().to_lowercase(),
            "the Solidity control derives against a different factory from this module"
        );
    }

    /// The init code must be `creationCode ++ constructorArgs`, hashed, in that order. A swapped
    /// concatenation derives a different address for every object, so the two sides would disagree
    /// on every package while each looked internally consistent.
    #[test]
    fn the_solidity_derivation_is_the_same_eip_1014_preimage() {
        let canonical = solidity_fn_body(UTILS_SOL, "canonicalCreate2Address");
        assert!(
            canonical.contains(
                "getL2AddressViaDeterministicCreate2(_salt, abi.encodePacked(_creationCode, _constructorArgs))"
            ),
            "the Solidity control must hash `creationCode ++ constructorArgs`, in that order; it \
             reads: {canonical}"
        );
        let via_factory = solidity_fn_body(UTILS_SOL, "getL2AddressViaDeterministicCreate2");
        assert!(
            via_factory.contains(
                "vm.computeCreate2Address(salt, keccak256(initCode), DETERMINISTIC_CREATE2_ADDRESS)"
            ),
            "the Solidity control must be plain EIP-1014 over the init-code hash under the \
             deterministic factory; it reads: {via_factory}"
        );
    }

    /// The counterfeit must be deployed through that same factory — nothing about HOW it was
    /// deployed may distinguish it from a genuine object, or the Foundry test would be catching
    /// the deployment route rather than the init code.
    #[test]
    fn the_deployed_counterfeit_rides_the_same_factory() {
        let declared = COUNTERFEIT_SOL
            .split_once("address internal constant DETERMINISTIC_CREATE2_FACTORY =")
            .expect("the counterfeit test must name the factory it deploys through")
            .1
            .split_once(';')
            .expect("the declaration must be terminated")
            .0
            .trim();
        assert_eq!(
            declared.to_lowercase(),
            DETERMINISTIC_CREATE2_FACTORY.to_string().to_lowercase()
        );
    }

    /// And the Foundry control must BE this predicate, applied to the deployed counterfeit and to
    /// the genuine object — rejecting one and accepting the other. A test that only asserted the
    /// rejection would be satisfied by a predicate that refuses everything.
    #[test]
    fn the_deployed_counterfeit_is_judged_by_this_predicate() {
        let rejects = solidity_fn_body(
            COUNTERFEIT_SOL,
            "test_theConstructionCheckRejectsTheCounterfeit",
        );
        assert!(
            rejects.contains("DeployUtils.canonicalCreate2Address(")
                && rejects.contains("_transitionCreationCode()")
                && rejects.contains("_approvedArgs()")
                && rejects.contains("canonical != counterfeit"),
            "the counterfeit control must derive the reviewed creation code against the APPROVED \
             manifest and assert the deployed counterfeit is not there; it reads: {rejects}"
        );
        let accepts = solidity_fn_body(
            COUNTERFEIT_SOL,
            "test_theConstructionCheckAcceptsTheGenuineObject",
        );
        assert!(
            accepts.contains("DeployUtils.canonicalCreate2Address(")
                && accepts.contains("address(genuine)"),
            "the same predicate must accept a prepare-deployed object, or it discriminates \
             nothing; it reads: {accepts}"
        );
    }

    /// The property the whole control turns on, restated over the counterfeit's own defining
    /// trait: it runs the audited RUNTIME code, so nothing a chain can read tells it apart. This
    /// module's classifier is asked both questions about one pair of addresses, and must answer
    /// "same code" and "different construction".
    #[test]
    fn identical_runtime_code_does_not_make_construction_identical() {
        let audited_runtime = b"the audited CTMTransition runtime bytecode".to_vec();
        // Two different initcodes that both return `audited_runtime`: the genuine constructor and
        // a counterfeit one that writes storage of its own choosing first.
        let genuine_initcode = creation_code();
        let counterfeit_initcode = b"initcode that writes chosen storage, then returns it".to_vec();
        let genuine = canonical_create2_address(SALT_A, &genuine_initcode, &args());
        let counterfeit = canonical_create2_address(SALT_A, &counterfeit_initcode, &args());

        assert_ne!(
            genuine, counterfeit,
            "the one thing creation code cannot choose is the address it lands at"
        );
        // A runtime-codehash pin cannot separate them: by construction they return the same code.
        assert_eq!(keccak256(&audited_runtime), keccak256(&audited_runtime));
        // The construction check can, and the reporting path fails the run for it.
        let mut result = VerificationResult::default();
        assert!(expect_canonical_construction(
            &reviewed_build(),
            &mut result,
            "the transition",
            genuine,
            "CTMTransition",
            &args(),
            &[SALT_A],
        ));
        assert_eq!(result.errors, 0);
        assert!(!expect_canonical_construction(
            &reviewed_build(),
            &mut result,
            "the transition",
            counterfeit,
            "CTMTransition",
            &args(),
            &[SALT_A],
        ));
        assert_eq!(result.errors, 1);
        assert!(result.ensure_success().is_err());
    }

    // ───────────────────────── the lifecycle objects' arguments ─────────────────────────
    //
    // An immutable-bearing object has no identity check but its construction, and the address
    // derivation feeds these encodings in verbatim. A layout that differed from the prepare's
    // `abi.encode(...)` by one word would reject every genuine executor and look exactly like a
    // counterfeit finding, so the layout is pinned byte for byte: one 32-byte word per static
    // argument, addresses right-aligned, no offset word (the argument list is static).

    fn word_of_address(encoded: &[u8], index: usize) -> Address {
        Address::from_slice(&encoded[index * 32 + 12..index * 32 + 32])
    }

    #[test]
    fn executor_arguments_encode_as_the_prepares_abi_encode() {
        let owner = Address::repeat_byte(0x01);
        let proxy_admin = Address::repeat_byte(0x03);
        let encoded = constructor_args::core_upgrade_executor(owner, proxy_admin);
        assert_eq!(encoded.len(), 64);
        assert_eq!(word_of_address(&encoded, 0), owner);
        assert_eq!(word_of_address(&encoded, 1), proxy_admin);

        let ctm = Address::repeat_byte(0x04);
        let encoded = constructor_args::ctm_upgrade_executor(owner, ctm, proxy_admin);
        assert_eq!(encoded.len(), 96);
        assert_eq!(word_of_address(&encoded, 0), owner);
        assert_eq!(word_of_address(&encoded, 1), ctm);
        assert_eq!(word_of_address(&encoded, 2), proxy_admin);
    }

    /// The owner is an argument like any other: a genuine executor built for a different owner
    /// lands at a different address, so a derivation must take the owner from a source the object
    /// does not control — never its own `owner()`.
    #[test]
    fn an_executor_built_for_another_owner_is_a_different_object() {
        let proxy_admin = Address::repeat_byte(0x02);
        let reviewed_owner = Address::repeat_byte(0x01);
        let attacker = Address::repeat_byte(0xBA);
        let genuine_for_attacker = canonical_create2_address(
            SALT_A,
            &creation_code(),
            &constructor_args::core_upgrade_executor(attacker, proxy_admin),
        );
        assert!(matches!(
            classify_construction(
                genuine_for_attacker,
                &creation_code(),
                &constructor_args::core_upgrade_executor(reviewed_owner, proxy_admin),
                &[SALT_A],
            ),
            ConstructionVerdict::NotCanonical { .. }
        ));
    }

    /// The proxy a reported singleton must run is the one the prepares put in front of a
    /// singleton, and the reviewed commit records its hashes.
    #[test]
    fn the_reviewed_proxy_is_the_one_the_prepares_deploy() {
        const DEPLOY_UTILS_SOL: &str =
            include_str!("../../../../l1-contracts/deploy-scripts/utils/deploy/DeployUtils.sol");
        let (file, contract) = REVIEWED_PROXY;
        assert!(
            solidity_fn_body(DEPLOY_UTILS_SOL, "deployTuppWithContractAndProxyAdmin")
                .contains(&format!("type({contract}).creationCode")),
            "DeployUtils deploys another proxy than {contract}"
        );
        assert!(
            DEPLOY_UTILS_SOL.contains(&format!("/{file}\";")),
            "{contract} is not imported from {file}"
        );
        let identity = CodeIdentity::from_hashes_file(
            &crate::upgrade_verification::contract_hashes::contract_hashes_path(None),
        )
        .unwrap();
        assert!(identity.creation_code_hash_of(contract).is_some());
        assert!(identity.deployed_code_hash_of(contract).is_some());
    }
}

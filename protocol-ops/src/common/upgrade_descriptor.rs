//! `l1-contracts/upgrade-envs/<upgrade>/upgrade.toml`: how the generate / replay / deploy
//! pipeline produces and checks one protocol upgrade.
//!
//! Three kinds exist:
//! - `prepare = "prepare-all"`: the release's flow, `upgrade-prepare-all` plus PUVT. Only the
//!   release's own upgrade directory (`env_config::DEFAULT_UPGRADE`) can use it, since that is
//!   where those commands read their inputs.
//! - `prepare = "prepare-all"` with `verifier_only = true`: `upgrade-prepare-all --verifier-only`,
//!   an upgrade that only replaces the ZKsync OS verifier (new VK, same facets). Any upgrade
//!   directory can use it: the directory needs nothing but this file and one `<env>.toml` input
//!   per environment ([`VERIFIER_ONLY_SCRIPT`]'s). Its checks and its execution transactions are
//!   built in (`commands::ecosystem::verifier_only_check`, [`verifier_only_execution`]).
//! - `prepare = "forge-script"`: one forge script, run on a fork as the deployer. Its
//!   broadcasts become the deployer's bundle, packed exactly like `upgrade-prepare-all`'s.
//!   The upgrade supplies its own checks, since PUVT only knows the release's upgrade. An optional
//!   `[execution]` script writes the transactions whoever executes sends by hand on a
//!   ProtocolUpgradeHandler env; on a legacy-`Governance` env the pipeline takes them from the
//!   `[governance_operations]` of the prepare's `ecosystem.toml` instead. Either way it replays
//!   them on the fork and renders `EXECUTE.md` from them.

use std::path::{Path, PathBuf};

use alloy::dyn_abi::{DynSolType, DynSolValue, JsonAbiExt};
use alloy::json_abi::Function;
use anyhow::Context;
use serde::Deserialize;

use crate::common::paths;

pub const UPGRADE_DESCRIPTOR_FILE: &str = "upgrade.toml";

/// Placeholder in `args` for the environment name.
const ENV_PLACEHOLDER: &str = "{env}";
/// The `output/<env>/` file execution transactions are written to, by an `[execution]` script or for a
/// legacy-`Governance` env. `.gitignore` keeps only this name out of the repository.
pub const EXECUTION_OUTPUT: &str = "execution.json";

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UpgradeDescriptor {
    /// `upgrade-prepare-all` and PUVT.
    PrepareAll,
    /// `upgrade-prepare-all --verifier-only` and the built-in verifier-only checks.
    VerifierOnly,
    /// One forge script whose broadcasts are the deployer's bundle.
    ForgeScript(ForgeScriptUpgrade),
}

/// `upgrade.toml` as written.
#[derive(Deserialize)]
#[serde(tag = "prepare", rename_all = "kebab-case", deny_unknown_fields)]
enum RawDescriptor {
    /// A struct variant so unknown keys are rejected.
    PrepareAll {
        #[serde(default)]
        verifier_only: bool,
    },
    ForgeScript(ForgeScriptUpgrade),
}

/// The prepare script of a verifier-only upgrade, relative to `l1-contracts/`.
pub const VERIFIER_ONLY_SCRIPT: &str =
    "deploy-scripts/upgrade/default-upgrade/ZKsyncOSVerifierOnlyUpgrade.s.sol:ZKsyncOSVerifierOnlyUpgrade";

/// Refuse a verifier-only upgrade on a checkout without [`VERIFIER_ONLY_SCRIPT`]. This branch does
/// not have it: the script is written against the contracts of the release it shipped with, so the
/// upgrade is generated from that release's branch.
pub fn ensure_verifier_only_script(upgrade: &str) -> anyhow::Result<()> {
    ensure_verifier_only_script_in(&paths::resolve_l1_contracts_path()?, upgrade)
}

fn ensure_verifier_only_script_in(l1_contracts: &Path, upgrade: &str) -> anyhow::Result<()> {
    let file = VERIFIER_ONLY_SCRIPT
        .split(':')
        .next()
        .unwrap_or(VERIFIER_ONLY_SCRIPT);
    anyhow::ensure!(
        l1_contracts.join(file).is_file(),
        "{upgrade} is a verifier-only upgrade, which this branch cannot prepare or check: \
         {file} is not in this checkout. Run it from the branch of the release it belongs to \
         (`main` for v0.33.2-verifier)"
    );
    Ok(())
}

/// `upgrade-envs/<upgrade>/<env>.toml`, the verifier-only prepare's input.
pub fn verifier_only_input(upgrade: &str, env: &str) -> anyhow::Result<PathBuf> {
    Ok(upgrade_dir(upgrade)?.join(format!("{env}.toml")))
}

/// The verifier-only prepare as a forge-script run: [`VERIFIER_ONLY_SCRIPT`]'s
/// `prepare(permanent_values, input, output)` with `upgrade-envs/permanent-values/<env>.toml`
/// (for its `governance_kind`) and `upgrade-envs/<upgrade>/<env>.toml` in and
/// `output/<env>/ecosystem.toml` out. Its checks are built in, so it declares none.
pub fn verifier_only_prepare(upgrade: &str) -> anyhow::Result<ForgeScriptUpgrade> {
    validate_upgrade_name(upgrade)?;
    Ok(ForgeScriptUpgrade {
        script: VERIFIER_ONLY_SCRIPT.to_string(),
        signature: "prepare(string,string,string)".to_string(),
        args: vec![
            format!("/upgrade-envs/permanent-values/{ENV_PLACEHOLDER}.toml"),
            format!("/upgrade-envs/{upgrade}/{ENV_PLACEHOLDER}.toml"),
            format!("/upgrade-envs/{upgrade}/output/{ENV_PLACEHOLDER}/ecosystem.toml"),
        ],
        verify_fork: Vec::new(),
        verify_chain: Vec::new(),
        execution: None,
    })
}

/// How a verifier-only upgrade is executed on a ProtocolUpgradeHandler env: one emergency proposal
/// of its Emergency Upgrade Board per stage, written to `output/<env>/execution.json`, so each
/// stage can be executed on its own. (A legacy-`Governance` env takes its transactions from the
/// prepare's `[governance_operations]` instead.)
pub fn verifier_only_execution(upgrade: &str) -> anyhow::Result<ExecutionScript> {
    validate_upgrade_name(upgrade)?;
    Ok(ExecutionScript {
        script: "deploy-scripts/upgrade/EmergencyUpgradeCalldata.s.sol:EmergencyUpgradeCalldata"
            .to_string(),
        signature: "emergencyUpgradeEachStage(string,string,string)".to_string(),
        args: vec![
            format!("/upgrade-envs/permanent-values/{ENV_PLACEHOLDER}.toml"),
            format!("/upgrade-envs/{upgrade}/output/{ENV_PLACEHOLDER}/ecosystem.toml"),
            format!("/upgrade-envs/{upgrade}/output/{ENV_PLACEHOLDER}/{EXECUTION_OUTPUT}"),
        ],
        output: EXECUTION_OUTPUT.to_string(),
    })
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ForgeScriptUpgrade {
    /// `path/To.s.sol:Contract`, relative to `l1-contracts/`.
    pub script: String,
    /// Solidity signature of the entry point, e.g. `prepare(string,string)`.
    pub signature: String,
    /// Entry-point arguments, coerced to the signature's types. `{env}` becomes the
    /// environment name. The script must write `output/<env>/ecosystem.toml` of its upgrade
    /// directory.
    pub args: Vec<String>,
    /// Checks a fork on which the bundle was replayed; may send impersonated transactions.
    /// Run from `l1-contracts/` with `L1_RPC_URL`, `ECOSYSTEM_TOML` and `UPGRADE_ENV` set.
    pub verify_fork: Vec<String>,
    /// Read-only checks against a real chain the bundle was broadcast to. Same environment
    /// as `verify_fork`; must never send a transaction.
    pub verify_chain: Vec<String>,
    /// How the upgrade is executed by hand, if the pipeline should write its runbook. Boxed:
    /// the variant carrying it would otherwise dwarf `PrepareAll`.
    #[serde(default)]
    pub execution: Option<Box<ExecutionScript>>,
}

/// A read-only forge script that writes the transactions whoever executes the upgrade sends
/// (a format `common::execution_runbook` reads), run on the generation fork after the deploy
/// bundle was replayed there. Only run on envs whose `governance_kind` is `puh`.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ExecutionScript {
    /// `path/To.s.sol:Contract`, relative to `l1-contracts/`.
    pub script: String,
    /// Solidity signature of the entry point.
    pub signature: String,
    /// Entry-point arguments, coerced to the signature's types; `{env}` becomes the env name.
    pub args: Vec<String>,
    /// The file the script writes under `output/<env>/`; must be [`EXECUTION_OUTPUT`].
    pub output: String,
}

/// An upgrade name is a directory under `upgrade-envs/`; it arrives from workflow inputs
/// and bundle metadata, so it must not be able to point anywhere else.
pub fn validate_upgrade_name(upgrade: &str) -> anyhow::Result<()> {
    let valid = !upgrade.is_empty()
        && upgrade != "."
        && upgrade != ".."
        && upgrade
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_'));
    anyhow::ensure!(
        valid,
        "invalid upgrade name {upgrade:?}: expected a directory name under upgrade-envs/"
    );
    Ok(())
}

/// `l1-contracts/upgrade-envs/<upgrade>/`.
pub fn upgrade_dir(upgrade: &str) -> anyhow::Result<PathBuf> {
    validate_upgrade_name(upgrade)?;
    Ok(paths::resolve_l1_contracts_path()?
        .join("upgrade-envs")
        .join(upgrade))
}

impl UpgradeDescriptor {
    pub fn load(upgrade: &str) -> anyhow::Result<Self> {
        let path = upgrade_dir(upgrade)?.join(UPGRADE_DESCRIPTOR_FILE);
        let raw = std::fs::read_to_string(&path)
            .with_context(|| format!("read upgrade descriptor {}", path.display()))?;
        Self::parse(&raw).with_context(|| format!("parse {}", path.display()))
    }

    /// [`Self::load`] for a command about to run the upgrade: also refuses one this checkout
    /// cannot run ([`ensure_verifier_only_script`]), before anything is forked or sent.
    pub fn load_runnable(upgrade: &str) -> anyhow::Result<Self> {
        let descriptor = Self::load(upgrade)?;
        if matches!(descriptor, Self::VerifierOnly) {
            ensure_verifier_only_script(upgrade)?;
        }
        Ok(descriptor)
    }

    /// The kind the workflows branch on: `prepare-all`, `verifier-only` or `forge-script`.
    pub fn kind(&self) -> &'static str {
        match self {
            Self::PrepareAll => "prepare-all",
            Self::VerifierOnly => "verifier-only",
            Self::ForgeScript(_) => "forge-script",
        }
    }

    fn parse(raw: &str) -> anyhow::Result<Self> {
        let descriptor = match toml::from_str(raw)? {
            RawDescriptor::PrepareAll {
                verifier_only: false,
            } => Self::PrepareAll,
            RawDescriptor::PrepareAll {
                verifier_only: true,
            } => Self::VerifierOnly,
            RawDescriptor::ForgeScript(upgrade) => Self::ForgeScript(upgrade),
        };
        if let Self::ForgeScript(upgrade) = &descriptor {
            anyhow::ensure!(
                !upgrade.verify_fork.is_empty() && !upgrade.verify_chain.is_empty(),
                "a forge-script upgrade must declare verify_fork and verify_chain"
            );
            // Fail on a malformed signature or argument list when loading, not mid-run.
            upgrade.calldata("env")?;
            if let Some(execution) = &upgrade.execution {
                execution.calldata("env")?;
                anyhow::ensure!(
                    execution.output == EXECUTION_OUTPUT,
                    "execution.output {:?} must be {EXECUTION_OUTPUT:?}",
                    execution.output
                );
            }
        }
        Ok(descriptor)
    }
}

/// `args` with `{env}` substituted.
fn substitute_env(args: &[String], env: &str) -> Vec<String> {
    args.iter()
        .map(|arg| arg.replace(ENV_PLACEHOLDER, env))
        .collect()
}

/// ABI-encoded call of `signature` with `args`, each coerced to its parameter type.
fn encode_entry_point(signature: &str, args: &[String]) -> anyhow::Result<Vec<u8>> {
    let function =
        Function::parse(signature).with_context(|| format!("parse signature {signature:?}"))?;
    anyhow::ensure!(
        args.len() == function.inputs.len(),
        "{} takes {} argument(s), the descriptor gives {}",
        signature,
        function.inputs.len(),
        args.len()
    );
    let values = function
        .inputs
        .iter()
        .zip(args)
        .map(|(param, arg)| {
            let ty: DynSolType = param
                .ty
                .parse()
                .with_context(|| format!("type {}", param.ty))?;
            ty.coerce_str(arg)
                .with_context(|| format!("argument {arg:?} as {}", param.ty))
        })
        .collect::<anyhow::Result<Vec<DynSolValue>>>()?;
    Ok(function.abi_encode_input(&values)?)
}

impl ExecutionScript {
    /// `args` with `{env}` substituted.
    pub fn args_for(&self, env: &str) -> Vec<String> {
        substitute_env(&self.args, env)
    }

    /// ABI-encoded call of the entry point for `env`.
    pub fn calldata(&self, env: &str) -> anyhow::Result<Vec<u8>> {
        encode_entry_point(&self.signature, &self.args_for(env))
    }

    /// The script path forge takes, relative to `l1-contracts/`.
    pub fn script_path(&self) -> &Path {
        Path::new(&self.script)
    }
}

impl ForgeScriptUpgrade {
    /// `args` with `{env}` substituted.
    pub fn args_for(&self, env: &str) -> Vec<String> {
        substitute_env(&self.args, env)
    }

    /// ABI-encoded call of the entry point for `env`.
    pub fn calldata(&self, env: &str) -> anyhow::Result<Vec<u8>> {
        encode_entry_point(&self.signature, &self.args_for(env))
    }

    /// The script path forge takes, relative to `l1-contracts/`.
    pub fn script_path(&self) -> &Path {
        Path::new(&self.script)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const FORGE_SCRIPT: &str = r#"
prepare = "forge-script"
script = "deploy-scripts/upgrade/v33/CTMUpgrade_v33.s.sol:CTMUpgrade_v33"
signature = "prepare(string,string)"
args = ["/upgrade-envs/example-upgrade/{env}.toml", "/upgrade-envs/example-upgrade/output/{env}/ecosystem.toml"]
verify_fork = ["bash", "upgrade-envs/example-upgrade/check.sh"]
verify_chain = ["bash", "upgrade-envs/example-upgrade/check.sh", "--published-only"]
"#;

    #[test]
    fn parses_prepare_all() {
        assert_eq!(
            UpgradeDescriptor::parse("prepare = \"prepare-all\"\n").unwrap(),
            UpgradeDescriptor::PrepareAll
        );
        assert_eq!(
            UpgradeDescriptor::parse("prepare = \"prepare-all\"\nverifier_only = false\n").unwrap(),
            UpgradeDescriptor::PrepareAll
        );
    }

    #[test]
    fn names_each_kind() {
        let kind = |raw: &str| UpgradeDescriptor::parse(raw).unwrap().kind();
        assert_eq!(kind("prepare = \"prepare-all\"\n"), "prepare-all");
        // A comment or another spacing does not change the kind.
        assert_eq!(
            kind("prepare = \"prepare-all\"\nverifier_only   =  true  # the ZKsync OS verifier\n"),
            "verifier-only"
        );
        assert_eq!(kind(FORGE_SCRIPT), "forge-script");
    }

    #[test]
    fn parses_verifier_only_and_builds_its_scripts() {
        assert_eq!(
            UpgradeDescriptor::parse("prepare = \"prepare-all\"\nverifier_only = true\n").unwrap(),
            UpgradeDescriptor::VerifierOnly
        );
        let prepare = verifier_only_prepare("v0.33.2-verifier").unwrap();
        assert_eq!(
            prepare.args_for("testnet"),
            vec![
                "/upgrade-envs/permanent-values/testnet.toml".to_string(),
                "/upgrade-envs/v0.33.2-verifier/testnet.toml".to_string(),
                "/upgrade-envs/v0.33.2-verifier/output/testnet/ecosystem.toml".to_string(),
            ]
        );
        prepare.calldata("testnet").unwrap();
        let execution = verifier_only_execution("v0.33.2-verifier").unwrap();
        assert_eq!(
            execution.args_for("testnet")[2],
            "/upgrade-envs/v0.33.2-verifier/output/testnet/execution.json"
        );
        execution.calldata("testnet").unwrap();
        // The emergency proposal script still declares the function the pipeline calls.
        let (script, _) = execution.script.split_once(':').unwrap();
        let (function, _) = execution.signature.split_once('(').unwrap();
        let source =
            std::fs::read_to_string(crate::common::paths::path_to_foundry_scripts().join(script))
                .unwrap();
        assert!(
            source.contains(&format!("function {function}(")),
            "{script}: no {function}"
        );
        assert!(verifier_only_prepare("../x").is_err());
        // `verifier_only` belongs to prepare-all only.
        assert!(
            UpgradeDescriptor::parse(&format!("{FORGE_SCRIPT}verifier_only = true\n")).is_err()
        );
    }

    #[test]
    fn parses_forge_script_and_encodes_the_call() {
        let UpgradeDescriptor::ForgeScript(upgrade) =
            UpgradeDescriptor::parse(FORGE_SCRIPT).unwrap()
        else {
            panic!("expected a forge-script upgrade");
        };
        assert_eq!(
            upgrade.args_for("stage"),
            vec![
                "/upgrade-envs/example-upgrade/stage.toml".to_string(),
                "/upgrade-envs/example-upgrade/output/stage/ecosystem.toml".to_string(),
            ]
        );
        let calldata = upgrade.calldata("stage").unwrap();
        let selector = &alloy::primitives::keccak256("prepare(string,string)")[..4];
        assert_eq!(&calldata[..4], selector);
        let decoded = Function::parse("prepare(string,string)")
            .unwrap()
            .abi_decode_input(&calldata[4..])
            .unwrap();
        assert_eq!(
            decoded[1].as_str(),
            Some("/upgrade-envs/example-upgrade/output/stage/ecosystem.toml")
        );
    }

    const EXECUTION: &str = r#"
[execution]
script = "deploy-scripts/upgrade/EmergencyUpgradeCalldata.s.sol:EmergencyUpgradeCalldata"
signature = "emergencyUpgradeEachStage(string,string,string)"
args = ["/upgrade-envs/permanent-values/{env}.toml", "/upgrade-envs/example-upgrade/output/{env}/ecosystem.toml", "/upgrade-envs/example-upgrade/output/{env}/execution.json"]
output = "execution.json"
"#;

    #[test]
    fn parses_an_execution_script() {
        let UpgradeDescriptor::ForgeScript(upgrade) =
            UpgradeDescriptor::parse(&format!("{FORGE_SCRIPT}{EXECUTION}")).unwrap()
        else {
            panic!("expected a forge-script upgrade");
        };
        let execution = upgrade.execution.expect("execution parsed");
        assert_eq!(execution.output, "execution.json");
        assert_eq!(
            execution.args_for("testnet")[0],
            "/upgrade-envs/permanent-values/testnet.toml"
        );
        let calldata = execution.calldata("testnet").unwrap();
        let selector =
            &alloy::primitives::keccak256("emergencyUpgradeEachStage(string,string,string)")[..4];
        assert_eq!(&calldata[..4], selector);
        // Without the table the upgrade has no runbook.
        let UpgradeDescriptor::ForgeScript(plain) = UpgradeDescriptor::parse(FORGE_SCRIPT).unwrap()
        else {
            panic!("expected a forge-script upgrade");
        };
        assert_eq!(plain.execution, None);
    }

    #[test]
    fn rejects_an_execution_output_other_than_execution_json_and_unknown_keys() {
        for bad in ["../execution.json", "out/execution.json", "x.json"] {
            let raw = format!("{FORGE_SCRIPT}{EXECUTION}")
                .replace("output = \"execution.json\"", &format!("output = {bad:?}"));
            assert!(UpgradeDescriptor::parse(&raw).is_err(), "{bad:?} accepted");
        }
        let raw = format!("{FORGE_SCRIPT}{EXECUTION}extra = 1\n");
        assert!(UpgradeDescriptor::parse(&raw).is_err());
    }

    #[test]
    fn rejects_a_wrong_argument_count() {
        let raw = FORGE_SCRIPT.replace(
            "signature = \"prepare(string,string)\"",
            "signature = \"prepare(string)\"",
        );
        assert!(UpgradeDescriptor::parse(&raw).is_err());
    }

    #[test]
    fn rejects_missing_checks_and_unknown_fields() {
        assert!(
            UpgradeDescriptor::parse(&FORGE_SCRIPT.replace("verify_chain", "# verify_chain"))
                .is_err()
        );
        assert!(UpgradeDescriptor::parse("prepare = \"prepare-all\"\nextra = 1\n").is_err());
    }

    #[test]
    fn a_verifier_only_upgrade_needs_its_script_in_the_checkout() {
        let l1_contracts = tempfile::tempdir().unwrap();
        let error = ensure_verifier_only_script_in(l1_contracts.path(), "v0.33.2-verifier")
            .unwrap_err()
            .to_string();
        assert!(
            error.contains("v0.33.2-verifier is a verifier-only upgrade"),
            "{error}"
        );
        assert!(
            error.contains("ZKsyncOSVerifierOnlyUpgrade.s.sol is not in this checkout"),
            "{error}"
        );
        assert!(error.contains("`main`"), "{error}");

        let script = l1_contracts
            .path()
            .join(VERIFIER_ONLY_SCRIPT.split(':').next().unwrap());
        std::fs::create_dir_all(script.parent().unwrap()).unwrap();
        std::fs::write(&script, "").unwrap();
        ensure_verifier_only_script_in(l1_contracts.path(), "v0.33.2-verifier").unwrap();
    }

    /// A command that runs an upgrade refuses the committed verifier-only one exactly when this
    /// checkout lacks its script; the release's own upgrade always loads.
    #[test]
    fn a_runnable_descriptor_has_its_script() {
        let Ok(root) = paths::resolve_l1_contracts_path() else {
            return; // no checkout around the test binary
        };
        let has_script = root
            .join(VERIFIER_ONLY_SCRIPT.split(':').next().unwrap())
            .is_file();
        assert_eq!(
            UpgradeDescriptor::load_runnable("v0.33.2-verifier").is_ok(),
            has_script
        );
        assert_eq!(
            UpgradeDescriptor::load_runnable(crate::common::env_config::DEFAULT_UPGRADE).unwrap(),
            UpgradeDescriptor::PrepareAll
        );
    }

    /// Every committed `upgrade-envs/<upgrade>/upgrade.toml` parses.
    #[test]
    fn every_committed_descriptor_loads() {
        let Ok(root) = paths::resolve_l1_contracts_path() else {
            return; // no checkout around the test binary
        };
        let mut loaded = 0;
        for entry in std::fs::read_dir(root.join("upgrade-envs")).unwrap() {
            let dir = entry.unwrap().path();
            if dir.join(UPGRADE_DESCRIPTOR_FILE).is_file() {
                let upgrade = dir.file_name().unwrap().to_str().unwrap().to_string();
                UpgradeDescriptor::load(&upgrade)
                    .unwrap_or_else(|error| panic!("{upgrade}: {error:#}"));
                loaded += 1;
            }
        }
        assert!(loaded > 0, "no upgrade.toml found");
    }

    #[test]
    fn rejects_upgrade_names_that_leave_upgrade_envs() {
        for bad in [
            "",
            ".",
            "..",
            "../permanent-values",
            "a/b",
            "v0.33.0 compiler",
        ] {
            assert!(validate_upgrade_name(bad).is_err(), "{bad:?} accepted");
        }
        for good in ["v0.31.0-interopB", "v0.33.0-compiler", "v34_force_fail"] {
            validate_upgrade_name(good).unwrap();
        }
    }
}

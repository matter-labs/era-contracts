use std::fs;
use std::path::{Path, PathBuf};

use alloy::primitives::Address;
use anyhow::Context;
use clap::Parser;

use crate::common::env_config::EnvConfig;
use crate::common::logger;
use crate::common::tx_origin;

/// Check that every Safe bundle (`*.safe.json`) under `--bundles` ends with
/// `TxOriginAsserter.assertTxOrigin()` when the environment configures an asserter. Bundles
/// prepared by a protocol-ops build that predates the step leave the call out without saying so.
#[derive(Debug, Clone, Parser)]
pub struct DevCheckTxOriginAssertionArgs {
    /// Environment (`upgrade-envs/permanent-values/<env>.toml`), for `tx_origin_asserter_addr`.
    #[clap(long)]
    pub env: String,
    /// Directory searched recursively for `*.safe.json`.
    #[clap(long)]
    pub bundles: PathBuf,
}

pub async fn run(args: DevCheckTxOriginAssertionArgs) -> anyhow::Result<()> {
    let Some(asserter) = EnvConfig::load(&args.env)?.tx_origin_asserter() else {
        logger::info(format!(
            "{} configures no TxOriginAsserter: nothing to check",
            args.env
        ));
        return Ok(());
    };
    let (bundles, missing) = bundles_missing_assertion(&args.bundles, asserter)?;
    anyhow::ensure!(
        missing.is_empty(),
        "{} of {} bundles do not end with assertTxOrigin() on {asserter:#x}:\n  {}",
        missing.len(),
        bundles,
        missing
            .iter()
            .map(|bundle| bundle.display().to_string())
            .collect::<Vec<_>>()
            .join("\n  ")
    );
    logger::success(format!(
        "all {bundles} bundles end with assertTxOrigin() on {asserter:#x}"
    ));
    Ok(())
}

/// The number of `*.safe.json` under `dir`, and those that do not end with `assertTxOrigin()` on
/// `asserter`.
fn bundles_missing_assertion(
    dir: &Path,
    asserter: Address,
) -> anyhow::Result<(usize, Vec<PathBuf>)> {
    let mut bundles = Vec::new();
    collect_safe_jsons(dir, &mut bundles)?;
    anyhow::ensure!(
        !bundles.is_empty(),
        "no *.safe.json under {}",
        dir.display()
    );
    bundles.sort();

    let mut missing = Vec::new();
    for bundle in &bundles {
        let raw =
            fs::read_to_string(bundle).with_context(|| format!("read {}", bundle.display()))?;
        let safe_json: serde_json::Value =
            serde_json::from_str(&raw).with_context(|| format!("parse {}", bundle.display()))?;
        if !tx_origin::safe_json_ends_with_assertion(&safe_json, asserter) {
            missing.push(bundle.clone());
        }
    }
    Ok((bundles.len(), missing))
}

fn collect_safe_jsons(dir: &Path, out: &mut Vec<PathBuf>) -> anyhow::Result<()> {
    for entry in fs::read_dir(dir).with_context(|| format!("read {}", dir.display()))? {
        let path = entry?.path();
        if path.is_dir() {
            collect_safe_jsons(&path, out)?;
        } else if path
            .file_name()
            .and_then(|name| name.to_str())
            .is_some_and(|name| name.ends_with(".safe.json"))
        {
            out.push(path);
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    const ASSERTER: Address = Address::repeat_byte(0xaa);

    fn write_bundle(path: &Path, last_to: Address, last_data: &str) {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        let safe_json = serde_json::json!({"transactions": [
            {"to": format!("{:#x}", Address::repeat_byte(0xbb)), "data": "0x1234", "value": "0"},
            {"to": last_to.to_checksum(None), "data": last_data, "value": "0"},
        ]});
        fs::write(path, safe_json.to_string()).unwrap();
    }

    #[test]
    fn every_bundle_under_the_dir_is_checked() {
        let dir = tempfile::tempdir().unwrap();
        let good = dir
            .path()
            .join("5790/01_chain.set-upgrade-timestamp_0x01.safe.json");
        let no_call = dir.path().join("5790/02_chain.upgrade_0x01.safe.json");
        let other_contract = dir.path().join("61703/02_chain.upgrade_0x02.safe.json");
        write_bundle(&good, ASSERTER, "0xeafb2ef3");
        write_bundle(&no_call, Address::repeat_byte(0xbb), "0x1234");
        write_bundle(&other_contract, Address::repeat_byte(0xbb), "0xeafb2ef3");
        // Not a bundle: the manifest next to them.
        fs::write(dir.path().join("5790/manifest.json"), "{}").unwrap();

        let (bundles, missing) = bundles_missing_assertion(dir.path(), ASSERTER).unwrap();
        assert_eq!(bundles, 3);
        assert_eq!(missing, vec![no_call, other_contract]);
    }

    #[test]
    fn a_dir_without_bundles_fails() {
        let dir = tempfile::tempdir().unwrap();
        fs::write(dir.path().join("manifest.json"), "{}").unwrap();
        assert!(bundles_missing_assertion(dir.path(), ASSERTER).is_err());
    }
}

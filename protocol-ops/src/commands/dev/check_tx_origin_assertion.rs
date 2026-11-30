use std::fs;
use std::path::{Path, PathBuf};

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
    let mut bundles = Vec::new();
    collect_safe_jsons(&args.bundles, &mut bundles)?;
    anyhow::ensure!(
        !bundles.is_empty(),
        "no *.safe.json under {}",
        args.bundles.display()
    );
    bundles.sort();

    let mut missing = Vec::new();
    for bundle in &bundles {
        let raw =
            fs::read_to_string(bundle).with_context(|| format!("read {}", bundle.display()))?;
        let safe_json: serde_json::Value =
            serde_json::from_str(&raw).with_context(|| format!("parse {}", bundle.display()))?;
        if !tx_origin::safe_json_ends_with_assertion(&safe_json, asserter) {
            missing.push(bundle.display().to_string());
        }
    }
    anyhow::ensure!(
        missing.is_empty(),
        "{} of {} bundles do not end with assertTxOrigin() on {asserter:#x}:\n  {}",
        missing.len(),
        bundles.len(),
        missing.join("\n  ")
    );
    logger::success(format!(
        "all {} bundles end with assertTxOrigin() on {asserter:#x}",
        bundles.len()
    ));
    Ok(())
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

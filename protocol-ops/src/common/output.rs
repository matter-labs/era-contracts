//! Output writer for prepare-shape commands.
//!
//! Each invocation that passed `--out <dir>` produces:
//!
//!   `<dir>/NN_<step>_<target>.safe.json` — one Safe Transaction Builder file
//!                                          per consecutive same-signer group
//!   `<dir>/manifest.json`                — append-only index with per-bundle
//!                                          info plus per-command debug metadata
//!
//! `manifest.json` shape:
//!
//! ```json
//! {
//!   "bundles": [
//!     { "index": 1, "file": "01_…safe.json", "target": "0x…", "steps": […],
//!       "tx_count": 3 }
//!   ],
//!   "metadata": [
//!     { "command": "ecosystem.upgrade-prepare", "input": {…}, "output": {…} }
//!   ]
//! }
//! ```
//!
//! Multiple invocations writing into the same `--out` dir append to both
//! arrays — `manifest.json` is read-modify-write.
//!
//! Chain commands (`chain.*`) also write `<dir>/EXECUTE.md`, the copy-into-MetaMask
//! runbook of every bundle in the manifest (see `common::execution_runbook`): their
//! bundles are sent by hand by a ChainAdmin owner.
//!
//! Bundles are dispatched externally — see `dev execute-safe --safe-file
//! --private-key`. Callers that need to apply every bundle in a manifest
//! iterate `bundles[]` and pick the matching signer per `bundles[].target`
//! themselves.

use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

use alloy::primitives::Address;
use serde::Serialize;
use serde_json::{json, Value};

use crate::common::execution_runbook::{self, LoadOptions, RUNBOOK_FILE};
use crate::common::files::save_json_file;
use crate::common::forge::{split_into_bundles, ForgeRunner, SafeBundle};
use crate::common::logger;
use crate::common::tx_origin;

/// Commands whose bundles get `EXECUTE.md` next to them: chain operations, sent by hand by a
/// ChainAdmin owner. Ecosystem prepares are left out: their manifests are mostly the
/// deployer's contract deployments, which the deploy workflow broadcasts.
const RUNBOOK_COMMAND_PREFIX: &str = "chain.";

/// Write Safe bundles + append metadata into `manifest.json` if the user
/// passed `--out`. No-op otherwise (used by simulation / dry-run callers).
pub async fn write_output_if_requested<I, O>(
    command: &str,
    shared: &crate::common::SharedRunArgs,
    runner: &ForgeRunner,
    input: &I,
    output: &O,
) -> anyhow::Result<()>
where
    I: Serialize,
    O: Serialize,
{
    write_chain_output_if_requested(command, shared, runner, input, output, None).await
}

/// [`write_output_if_requested`] for a chain batch: with `tx_origin_asserter`, every bundle ends
/// with `assertTxOrigin()` on it (`common::tx_origin`).
pub async fn write_chain_output_if_requested<I, O>(
    command: &str,
    shared: &crate::common::SharedRunArgs,
    runner: &ForgeRunner,
    input: &I,
    output: &O,
    tx_origin_asserter: Option<Address>,
) -> anyhow::Result<()>
where
    I: Serialize,
    O: Serialize,
{
    let Some(bundle_dir) = shared.out.as_ref() else {
        return Ok(());
    };

    let bundles = split_into_bundles(runner, command)?;
    let l1_chain_id = fetch_l1_chain_id(&shared.l1_rpc_url).await?;
    let metadata = json!({
        "command": command,
        "input": serde_json::to_value(input)?,
        "output": serde_json::to_value(output)?,
    });
    write_bundles(
        command,
        bundles,
        tx_origin_asserter,
        l1_chain_id,
        bundle_dir,
        metadata,
    )
}

/// The writing half of [`write_chain_output_if_requested`].
fn write_bundles(
    command: &str,
    mut bundles: Vec<SafeBundle>,
    tx_origin_asserter: Option<Address>,
    l1_chain_id: u64,
    bundle_dir: &Path,
    metadata: Value,
) -> anyhow::Result<()> {
    if let Some(asserter) = tx_origin_asserter {
        tx_origin::append_assertion(&mut bundles, asserter, command);
    }
    write_safe_bundles_dir(command, &bundles, l1_chain_id, bundle_dir, metadata)?;
    logger::info(format!(
        "Safe bundles ({} file(s)) + metadata written to: {}",
        bundles.len(),
        bundle_dir.display()
    ));
    if command.starts_with(RUNBOOK_COMMAND_PREFIX) && !bundles.is_empty() {
        write_runbook(bundle_dir, l1_chain_id)?;
    }
    Ok(())
}

/// `EXECUTE.md` for every bundle in `bundle_dir/manifest.json`. The bundles are the command's
/// deliverable and are already written, so a manifest the runbook cannot describe (e.g. a
/// directory shared by commands against different chains) only costs the runbook: a warning,
/// and no stale `EXECUTE.md` left behind.
fn write_runbook(bundle_dir: &Path, l1_chain_id: u64) -> anyhow::Result<()> {
    let path = bundle_dir.join(RUNBOOK_FILE);
    let options = LoadOptions {
        chain_id: Some(l1_chain_id),
        ..Default::default()
    };
    match execution_runbook::load(bundle_dir, &path, &options) {
        Ok(runbook) => {
            execution_runbook::write(&runbook, &path)?;
            logger::info(format!("Execution runbook written to: {}", path.display()));
        }
        Err(error) => {
            logger::warn(format!(
                "No execution runbook for {}: {error:#}",
                bundle_dir.display()
            ));
            if path.is_file() {
                std::fs::remove_file(&path)
                    .map_err(|e| anyhow::anyhow!("remove stale {}: {e}", path.display()))?;
            }
        }
    }
    Ok(())
}

/// Fetch the L1 chain ID from the given RPC URL.
async fn fetch_l1_chain_id(l1_rpc_url: &str) -> anyhow::Result<u64> {
    use crate::common::ethereum::get_provider;
    use alloy::providers::Provider;
    let provider = get_provider(l1_rpc_url)?;
    let chain_id = provider.get_chain_id().await?;
    Ok(chain_id)
}

/// Write one Safe Transaction Builder JSON file per bundle under `dir`, plus
/// append (or create) `manifest.json` with the per-bundle index entries and
/// the per-command metadata block.
///
/// Filename: `NN_<first-step>_<target-address>.safe.json`, where `NN` is a
/// zero-padded index (continuing past any existing files in the same dir) and
/// `target-address` is the 20-byte signer lowercased — so ops can eyeball the
/// directory and see which multisig is expected to execute each file.
///
/// **Appending.** `manifest.json` is read-modify-write: both `bundles` and
/// `metadata` arrays are appended to. This lets phase commands share an
/// `--out` dir cleanly even when invoked across multiple protocol-ops calls.
fn write_safe_bundles_dir(
    command: &str,
    bundles: &[SafeBundle],
    l1_chain_id: u64,
    dir: &Path,
    metadata_entry: Value,
) -> anyhow::Result<()> {
    std::fs::create_dir_all(dir)
        .map_err(|e| anyhow::anyhow!("Failed to create out dir '{}': {e}", dir.display()))?;

    let manifest_path = dir.join("manifest.json");
    let (mut bundle_entries, mut metadata_entries) = read_existing_manifest(&manifest_path)?;
    let next_index = bundle_entries
        .iter()
        .filter_map(|b| b.get("index").and_then(|v| v.as_u64()))
        .max()
        .unwrap_or(0)
        + 1;

    let created_at_ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis();

    for (i, bundle) in bundles.iter().enumerate() {
        let idx = next_index + i as u64;
        let first_step = bundle
            .steps
            .first()
            .cloned()
            .unwrap_or_else(|| command.to_string());
        let target_lower = bundle.target.to_ascii_lowercase();
        let filename = format!("{:02}_{}_{}.safe.json", idx, first_step, target_lower);
        let filepath = dir.join(&filename);

        let safe_txs = safe_txs_from_bundle(bundle)?;
        let description = if bundle.steps.is_empty() {
            format!("Transactions generated by protocol_ops: {command}")
        } else {
            format!(
                "Transactions generated by protocol_ops: {}",
                bundle.steps.join(" + ")
            )
        };
        let envelope = json!({
            "version": "1.0",
            "chainId": l1_chain_id.to_string(),
            "createdAt": created_at_ms,
            "meta": {
                "name": first_step,
                "description": description,
            },
            "transactions": safe_txs,
        });

        save_json_file(&filepath, &envelope)?;

        let entry = json!({
            "index": idx,
            "file": filename,
            "target": target_lower,
            "steps": bundle.steps,
            "tx_count": bundle.txs.len(),
        });
        bundle_entries.push(entry);
    }

    metadata_entries.push(metadata_entry);

    let manifest = json!({
        "bundles": bundle_entries,
        "metadata": metadata_entries,
    });
    save_json_file(&manifest_path, &manifest)?;

    Ok(())
}

/// Read `manifest.json` if present and return its `(bundles, metadata)` arrays;
/// missing file → empty arrays. Missing `metadata` array on an existing manifest
/// is also tolerated (older manifests didn't have it).
fn read_existing_manifest(path: &Path) -> anyhow::Result<(Vec<Value>, Vec<Value>)> {
    if !path.exists() {
        return Ok((Vec::new(), Vec::new()));
    }
    let body = std::fs::read_to_string(path).map_err(|e| {
        anyhow::anyhow!("Failed to read existing manifest '{}': {e}", path.display())
    })?;
    let parsed: Value = serde_json::from_str(&body).map_err(|e| {
        anyhow::anyhow!(
            "Failed to parse existing manifest '{}': {e}",
            path.display()
        )
    })?;
    let bundles = parsed
        .get("bundles")
        .and_then(|b| b.as_array())
        .ok_or_else(|| {
            anyhow::anyhow!(
                "Existing manifest '{}' is missing a `bundles` array",
                path.display()
            )
        })?
        .clone();
    let metadata = parsed
        .get("metadata")
        .and_then(|m| m.as_array())
        .cloned()
        .unwrap_or_default();
    Ok((bundles, metadata))
}

fn safe_txs_from_bundle(bundle: &SafeBundle) -> anyhow::Result<Vec<Value>> {
    let mut out = Vec::with_capacity(bundle.txs.len());
    for (idx, tx) in bundle.txs.iter().enumerate() {
        let to = tx
            .get("to")
            .and_then(|v| v.as_str())
            .ok_or_else(|| anyhow::anyhow!("Safe-bound tx #{idx} missing required `to` field"))?;
        let value = tx.get("value").and_then(|v| v.as_str()).ok_or_else(|| {
            anyhow::anyhow!("Safe-bound tx #{idx} missing required `value` field")
        })?;
        let data = tx
            .get("data")
            .and_then(|v| v.as_str())
            .ok_or_else(|| anyhow::anyhow!("Safe-bound tx #{idx} missing required `data` field"))?;
        out.push(json!({
            "to": to,
            "value": value,
            "data": data,
            "contractMethod": null,
            "contractInputsValues": null,
        }));
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn bundle() -> SafeBundle {
        SafeBundle {
            target: "0x1111111111111111111111111111111111111111".to_string(),
            steps: vec!["chain.upgrade".to_string()],
            txs: vec![json!({
                "step": "chain.upgrade",
                "from": "0x1111111111111111111111111111111111111111",
                "to": "0x2222222222222222222222222222222222222222",
                "data": "0x",
                "value": "0",
            })],
        }
    }

    fn written_safe_json(asserter: Option<Address>) -> Value {
        let dir = tempfile::tempdir().unwrap();
        write_bundles(
            "chain.upgrade",
            vec![bundle()],
            asserter,
            1,
            dir.path(),
            json!({}),
        )
        .unwrap();
        let file = dir
            .path()
            .join("01_chain.upgrade_0x1111111111111111111111111111111111111111.safe.json");
        serde_json::from_str(&std::fs::read_to_string(file).unwrap()).unwrap()
    }

    #[test]
    fn a_chain_batch_ends_with_the_assertion_only_with_an_asserter() {
        let asserter = Address::repeat_byte(0xaa);
        let with = written_safe_json(Some(asserter));
        assert_eq!(with["transactions"].as_array().unwrap().len(), 2);
        assert!(tx_origin::safe_json_ends_with_assertion(&with, asserter));

        let without = written_safe_json(None);
        assert_eq!(without["transactions"].as_array().unwrap().len(), 1);
        assert!(!tx_origin::safe_json_ends_with_assertion(
            &without, asserter
        ));
    }
}

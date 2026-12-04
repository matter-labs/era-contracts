//! `output/<env>/execution.json` on a legacy-`Governance` env: each governance stage as
//! `Governance.scheduleTransparent(op, delay)` then `execute(op)`, sent by the `Governance` owner,
//! in the transaction-simulator format the runbook loader reads.
//!
//! A verifier-only upgrade's prepare writes the operations into its `ecosystem.toml`
//! (`[governance_operations]`, see `ZKsyncOSVerifierOnlyUpgrade`); a prepare-all upgrade's are
//! built here from its `[governance_calls]`, with the same salts.

use std::fs;
use std::path::{Path, PathBuf};

use alloy::primitives::{keccak256, Address, Bytes, B256, U256};
use alloy::sol;
use alloy::sol_types::{SolCall, SolValue};
use anyhow::Context;
use serde::Serialize;

use crate::commands::ecosystem::verifier_only_check::read_toml;
use crate::common::env_config::EnvConfig;
use crate::common::ethereum::get_provider;
use crate::common::governance_calls::{decode_calls, GovernanceCall};
use crate::common::l1_contracts::{resolve_governance, resolve_governance_owner};
use crate::common::logger;
use crate::common::upgrade_descriptor::EXECUTION_OUTPUT;

sol! {
    #[sol(rpc)]
    interface ILegacyGovernance {
        struct Call {
            address target;
            uint256 value;
            bytes data;
        }
        struct Operation {
            Call[] calls;
            bytes32 predecessor;
            bytes32 salt;
        }
        function scheduleTransparent(Operation calldata _operation, uint256 _delay) external;
        function execute(Operation calldata _operation) external payable;
        function minDelay() external view returns (uint256);
    }
}

use ILegacyGovernance::{executeCall, scheduleTransparentCall, Operation};

/// Governance stages 0, 1 and 2.
const STAGE_COUNT: usize = 3;

/// One transaction of a transaction-simulator list.
#[derive(Debug, Serialize)]
struct ExecutionTx {
    description: String,
    network: &'static str,
    from: String,
    to: String,
    data: String,
    /// Wei, in decimal.
    value: String,
}

/// The env's `Governance`, its owner, and the L1's transaction-simulator network.
struct Target {
    governance: Address,
    owner: Address,
    network: &'static str,
}

impl Target {
    async fn resolve(env_cfg: &EnvConfig, rpc_url: &str) -> anyhow::Result<Self> {
        let network = match env_cfg.l1_chain_id() {
            Some(1) => "mainnet",
            Some(11_155_111) => "sepolia",
            other => anyhow::bail!("no transaction-simulator network for L1 chain id {other:?}"),
        };
        Ok(Self {
            governance: resolve_governance(rpc_url, env_cfg.bridgehub()).await?,
            owner: resolve_governance_owner(rpc_url, env_cfg.bridgehub()).await?,
            network,
        })
    }
}

/// Salt of stage `stage`'s operation: `keccak256(abi.encode(salt, "governance stage", stage))`.
fn stage_salt(salt: B256, stage: usize) -> B256 {
    keccak256((salt, "governance stage".to_string(), U256::from(stage)).abi_encode_params())
}

fn stage_operation(calls: &[GovernanceCall], salt: B256, stage: usize) -> Operation {
    Operation {
        calls: calls
            .iter()
            .map(|call| ILegacyGovernance::Call {
                target: call.target,
                value: call.value,
                data: call.data.clone().into(),
            })
            .collect(),
        predecessor: B256::ZERO,
        salt: stage_salt(salt, stage),
    }
}

/// `Governance.hashOperation(op)`.
fn operation_id(operation: &Operation) -> B256 {
    keccak256(operation.abi_encode())
}

/// `scheduleTransparent(op, delay)` then `execute(op)`, carrying the value the operation's calls
/// send.
fn stage_txs(
    target: &Target,
    stage: usize,
    operation: &Operation,
    delay: U256,
) -> [ExecutionTx; 2] {
    let id = operation_id(operation);
    let value: U256 = operation.calls.iter().map(|call| call.value).sum();
    let tx = |call: String, data: Vec<u8>, value: U256| ExecutionTx {
        description: format!("Stage {stage}: Governance.{call}"),
        network: target.network,
        from: target.owner.to_checksum(None),
        to: target.governance.to_checksum(None),
        data: Bytes::from(data).to_string(),
        value: value.to_string(),
    };
    [
        tx(
            format!("scheduleTransparent({id}, {delay})"),
            scheduleTransparentCall {
                _operation: operation.clone(),
                _delay: delay,
            }
            .abi_encode(),
            U256::ZERO,
        ),
        tx(
            format!("execute({id})"),
            executeCall {
                _operation: operation.clone(),
            }
            .abi_encode(),
            value,
        ),
    ]
}

fn write_execution(txs: &[ExecutionTx], output_dir: &Path) -> anyhow::Result<PathBuf> {
    let path = output_dir.join(EXECUTION_OUTPUT);
    fs::write(&path, serde_json::to_string_pretty(txs)? + "\n")
        .with_context(|| format!("write {}", path.display()))?;
    Ok(path)
}

/// A verifier-only upgrade: the `[governance_operations]` of its `ecosystem.toml`, written to
/// `output_dir/execution.json`. `None` when the upgrade writes no such section.
pub async fn write_governance_operations(
    env_cfg: &EnvConfig,
    rpc_url: &str,
    ecosystem_toml: &Path,
    output_dir: &Path,
) -> anyhow::Result<Option<PathBuf>> {
    let parsed = read_toml(ecosystem_toml)?;
    let Some(operations) = parsed
        .get("governance_operations")
        .and_then(|v| v.as_table())
    else {
        logger::info("No [governance_operations] in the ecosystem toml, so no execution runbook");
        return Ok(None);
    };
    logger::step("execution runbook ([governance_operations])");
    let field = |key: &str| -> anyhow::Result<&str> {
        operations
            .get(key)
            .and_then(|v| v.as_str())
            .with_context(|| format!("governance_operations.{key} missing"))
    };
    let delay = operations
        .get("delay")
        .and_then(|v| v.as_integer())
        .and_then(|delay| u64::try_from(delay).ok())
        .context("governance_operations.delay missing or negative")?;
    let delay = U256::from(delay);
    let target = Target::resolve(env_cfg, rpc_url).await?;
    let owner: Address = field("governance_owner")?
        .parse()
        .context("governance_owner")?;
    anyhow::ensure!(
        owner == target.owner,
        "governance_operations.governance_owner {owner:#x} is not Governance({:#x}).owner() {:#x}",
        target.governance,
        target.owner
    );
    let mut txs = Vec::new();
    for stage in 0..STAGE_COUNT {
        let key = |kind: &str| format!("stage{stage}_{kind}");
        let operation = operation_from_toml(
            field(&key("schedule_calldata"))?,
            field(&key("execute_calldata"))?,
            field(&key("operation_id"))?,
            delay,
        )
        .with_context(|| format!("governance_operations stage {stage}"))?;
        txs.extend(stage_txs(&target, stage, &operation, delay));
    }
    write_execution(&txs, output_dir).map(Some)
}

/// The operation `execute` runs, once the schedule calldata is shown to be its
/// `scheduleTransparent(op, delay)` and `operation_id` its id.
fn operation_from_toml(
    schedule_calldata: &str,
    execute_calldata: &str,
    id: &str,
    delay: U256,
) -> anyhow::Result<Operation> {
    let hex = |value: &str, what: &str| -> anyhow::Result<Bytes> {
        value.parse().with_context(|| format!("{what} is not hex"))
    };
    let operation = executeCall::abi_decode(&hex(execute_calldata, "execute calldata")?)
        .context("execute calldata is not Governance.execute(op)")?
        ._operation;
    let schedule = scheduleTransparentCall {
        _operation: operation.clone(),
        _delay: delay,
    };
    anyhow::ensure!(
        hex(schedule_calldata, "schedule calldata")?.as_ref() == schedule.abi_encode().as_slice(),
        "schedule calldata is not scheduleTransparent(op, {delay}) of the operation execute runs"
    );
    let id: B256 = id.parse().context("operation id")?;
    anyhow::ensure!(
        id == operation_id(&operation),
        "operation id {id} is not the hash of the operation execute runs"
    );
    Ok(operation)
}

/// A prepare-all upgrade: `[governance_calls]` stages 0-2 of `ecosystem_toml`, one `Governance`
/// operation per stage scheduled with the `Governance`'s `minDelay()`, written to
/// `output_dir/execution.json`. The operations' salts derive from the upgrade's CREATE2 salt, as
/// a verifier-only upgrade's do.
pub async fn write_governance_stages(
    env_cfg: &EnvConfig,
    rpc_url: &str,
    ecosystem_toml: &Path,
    output_dir: &Path,
) -> anyhow::Result<PathBuf> {
    logger::step("execution runbook (Governance stages)");
    let salt = env_cfg.create2_factory_salt_for_upgrade()?.with_context(|| {
        format!(
            "env {} has no create2_factory_salt for the upgrade, which the stage operations' salts derive from",
            env_cfg.env
        )
    })?;
    let target = Target::resolve(env_cfg, rpc_url).await?;
    let delay = ILegacyGovernance::new(target.governance, get_provider(rpc_url)?)
        .minDelay()
        .call()
        .await
        .with_context(|| format!("Governance({:#x}).minDelay()", target.governance))?;
    let txs = governance_stages(&target, salt, delay, &read_toml(ecosystem_toml)?)?;
    write_execution(&txs, output_dir)
}

/// Each `[governance_calls]` stage of `ecosystem` as one operation, scheduled with `delay`.
fn governance_stages(
    target: &Target,
    salt: B256,
    delay: U256,
    ecosystem: &toml::Table,
) -> anyhow::Result<Vec<ExecutionTx>> {
    let mut txs = Vec::new();
    for stage in 0..STAGE_COUNT {
        let key = format!("stage{stage}_calls");
        let calls = ecosystem
            .get("governance_calls")
            .and_then(|v| v.get(&key))
            .and_then(|v| v.as_str())
            .with_context(|| format!("governance_calls.{key} missing"))?;
        let calls = decode_calls(calls).with_context(|| format!("governance_calls.{key}"))?;
        txs.extend(stage_txs(
            target,
            stage,
            &stage_operation(&calls, salt, stage),
            delay,
        ));
    }
    Ok(txs)
}

#[cfg(test)]
mod tests {
    use super::*;

    const SALT: B256 = B256::repeat_byte(0x11);

    fn calls() -> Vec<GovernanceCall> {
        vec![
            GovernanceCall {
                target: Address::with_last_byte(2),
                value: U256::from(5),
                data: vec![0xab, 0xcd],
            },
            GovernanceCall {
                target: Address::with_last_byte(3),
                value: U256::ZERO,
                data: Vec::new(),
            },
        ]
    }

    fn target() -> Target {
        Target {
            governance: Address::repeat_byte(0x44),
            owner: Address::repeat_byte(0x55),
            network: "sepolia",
        }
    }

    // Expected values from `cast`, e.g. the salt of stage 1:
    // cast keccak $(cast abi-encode "f(bytes32,string,uint256)" 0x11…11 "governance stage" 1)
    #[test]
    fn stage_salts_match_the_verifier_only_upgrade() {
        let expected = [
            "0x4052b40da3b1e79e585f01352ce063b21d790fc11638ccd49cf9272fc1cd79d7",
            "0xf0489fc74ba57ca413de9909b24722b94c55e2181b628e3d56149cce7e6ab67c",
            "0x3616116e73fcf1300a6c770bda2590ba367a1fc18e6ee2f5c0d4195a7a5f9f0e",
        ];
        for (stage, expected) in expected.iter().enumerate() {
            assert_eq!(stage_salt(SALT, stage).to_string(), *expected);
        }
    }

    // The operation's id is `cast keccak $(cast abi-encode "f(((address,uint256,bytes)[],bytes32,bytes32))" <op>)`,
    // and the calldata hashes are of `cast calldata "scheduleTransparent(…,uint256)" <op> 259200`
    // and `cast calldata "execute(…)" <op>`.
    #[test]
    fn a_stage_is_scheduled_then_executed_by_the_owner() {
        let operation = stage_operation(&calls(), SALT, 1);
        assert_eq!(
            operation_id(&operation).to_string(),
            "0x4fa1782bc0d1c0270b1467ac1f479ace358fe8f115ab9ef65a249263b20ba6ba"
        );
        let [schedule, execute] = stage_txs(&target(), 1, &operation, U256::from(259_200));
        let data_hash = |tx: &ExecutionTx| keccak256(tx.data.parse::<Bytes>().unwrap()).to_string();
        assert_eq!(
            data_hash(&schedule),
            "0xc66d24806d61ffc3286d703563da44c44b83e7fa7eee406a1fbcb0f2405b7ab5"
        );
        assert_eq!(
            data_hash(&execute),
            "0xbdf974dc33b3561ae816d6d358970692ec82efc38892e5c732868f44980d9735"
        );
        // `execute` forwards each call's value, so it must carry their sum.
        assert_eq!(
            (schedule.value.as_str(), execute.value.as_str()),
            ("0", "5")
        );
        for tx in [&schedule, &execute] {
            assert_eq!(tx.from, Address::repeat_byte(0x55).to_checksum(None));
            assert_eq!(tx.to, Address::repeat_byte(0x44).to_checksum(None));
        }
        assert_eq!(
            execute.description,
            "Stage 1: Governance.execute(0x4fa1782bc0d1c0270b1467ac1f479ace358fe8f115ab9ef65a249263b20ba6ba)"
        );
    }

    #[test]
    fn verifier_only_operations_must_be_one_consistent_operation() {
        let operation = stage_operation(&calls(), SALT, 0);
        let delay = U256::from(60);
        let [schedule, execute] = stage_txs(&target(), 0, &operation, delay);
        let id = operation_id(&operation).to_string();
        let read = operation_from_toml(&schedule.data, &execute.data, &id, delay).unwrap();
        assert_eq!(read.abi_encode(), operation.abi_encode());

        let other = stage_operation(&calls(), SALT, 2);
        let [other_schedule, _] = stage_txs(&target(), 2, &other, delay);
        // A schedule of another operation than execute runs.
        assert!(operation_from_toml(&other_schedule.data, &execute.data, &id, delay).is_err());
        // A schedule with another delay than the toml's.
        assert!(operation_from_toml(&schedule.data, &execute.data, &id, U256::ZERO).is_err());
        // An id of another operation.
        let other_id = operation_id(&other).to_string();
        assert!(operation_from_toml(&schedule.data, &execute.data, &other_id, delay).is_err());
        // Not an execute.
        assert!(operation_from_toml(&schedule.data, &schedule.data, &id, delay).is_err());
    }

    #[test]
    fn the_written_stages_pass_the_execution_check() {
        let dir = tempfile::tempdir().unwrap();
        let stages = [calls(), Vec::new(), calls()[..1].to_vec()];
        let mut toml = String::from("[governance_calls]\n");
        for (stage, calls) in stages.iter().enumerate() {
            toml += &format!(
                "stage{stage}_calls = \"0x{}\"\n",
                alloy::hex::encode(crate::common::governance_calls::encode_calls(calls))
            );
        }
        let ecosystem = dir.path().join("ecosystem.toml");
        fs::write(&ecosystem, toml).unwrap();
        let delay = U256::from(60);
        let txs =
            governance_stages(&target(), SALT, delay, &read_toml(&ecosystem).unwrap()).unwrap();
        // Stage s is txs 2s and 2s + 1, scheduled with the Governance's delay and this salt.
        assert_eq!(txs.len(), 2 * stages.len());
        for (stage, calls) in stages.iter().enumerate() {
            let expected = stage_txs(
                &target(),
                stage,
                &stage_operation(calls, SALT, stage),
                delay,
            );
            assert_eq!(txs[2 * stage].data, expected[0].data);
            assert_eq!(txs[2 * stage + 1].data, expected[1].data);
        }
        let execution = write_execution(&txs, dir.path()).unwrap();
        crate::commands::ecosystem::verifier_only_check::check_execution_matches(
            &execution, &ecosystem,
        )
        .unwrap();
    }
}

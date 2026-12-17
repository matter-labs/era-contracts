//! ABI helpers for the `Call[]` payloads embedded in our governance TOMLs.
//!
//! Every prepare command writes a TOML of the form:
//!
//! ```toml
//! [governance_calls]
//! stage0_calls = "0x…"   # abi.encode(Call[])
//! stage1_calls = "0x…"
//! stage2_calls = "0x…"
//! ```
//!
//! `Call` matches the Solidity struct in `contracts/governance/Common.sol`:
//! `struct Call { address target; uint256 value; bytes data; }`. This module
//! gives us encode / decode / merge for `Call[]` so protocol-ops can fold
//! multiple per-script governance TOMLs into a single merged TOML before
//! handing them off to `upgrade-governance`.

use alloy::hex;
use alloy::primitives::{keccak256, Address, B256, U256};
use alloy::sol;
use alloy::sol_types::{SolCall, SolValue};
use anyhow::Context;

sol! {
    /// Mirror of `struct Call { address target; uint256 value; bytes data; }`
    /// in `contracts/governance/Common.sol`.
    struct Call {
        address target;
        uint256 value;
        bytes data;
    }

    /// `IGovernance.Operation` of the legacy `contracts/governance/Governance.sol`.
    struct Operation {
        Call[] calls;
        bytes32 predecessor;
        bytes32 salt;
    }

    #[sol(rpc)]
    interface ILegacyGovernance {
        function minDelay() external view returns (uint256);
        function scheduleTransparent(Operation _operation, uint256 _delay);
        function execute(Operation _operation);
    }
}

/// Governance stages 0, 1 and 2 of an upgrade.
pub const GOVERNANCE_STAGES: u64 = 3;

#[derive(Clone, Debug)]
pub struct GovernanceCall {
    pub target: Address,
    pub value: U256,
    pub data: Vec<u8>,
}

impl From<Call> for GovernanceCall {
    fn from(call: Call) -> Self {
        Self {
            target: call.target,
            value: call.value,
            data: call.data.to_vec(),
        }
    }
}

/// `abi.encode(Call[])`.
pub fn encode_calls(calls: &[GovernanceCall]) -> Vec<u8> {
    let sol_calls: Vec<Call> = calls
        .iter()
        .map(|c| Call {
            target: c.target,
            value: c.value,
            data: c.data.clone().into(),
        })
        .collect();
    sol_calls.abi_encode()
}

/// `abi.decode(Call[])` from a `0x`-prefixed hex string.
pub fn decode_calls(hex_str: &str) -> anyhow::Result<Vec<GovernanceCall>> {
    let trimmed = hex_str.trim_start_matches("0x");
    if trimmed.is_empty() {
        return Ok(Vec::new());
    }
    let raw = hex::decode(trimmed).context("invalid governance calls hex")?;
    let sol_calls = <Vec<Call>>::abi_decode(&raw).context("Call[] ABI decode")?;
    Ok(sol_calls.into_iter().map(GovernanceCall::from).collect())
}

/// Concatenated re-encoding of multiple `Call[]` hex strings, in the order
/// supplied. Used to merge per-script (core + per-CTM + gov-upgrade) TOMLs
/// into one merged `<out>/prepare/governance.toml`.
pub fn merge_call_array_hex(stages: &[&str]) -> anyhow::Result<String> {
    let mut merged: Vec<GovernanceCall> = Vec::new();
    for stage in stages {
        merged.extend(decode_calls(stage)?);
    }
    Ok(format!("0x{}", hex::encode(encode_calls(&merged))))
}

/// Empty `Call[]` encoded as `0x…`.
pub fn empty_calls_hex() -> String {
    format!("0x{}", hex::encode(encode_calls(&[])))
}

/// One governance stage as a legacy `Governance` operation, sent by its owner.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GovernanceOperation {
    /// `Governance.hashOperation(op)`.
    pub id: B256,
    /// `scheduleTransparent(op, delay)`.
    pub schedule: Vec<u8>,
    /// `execute(op)`.
    pub execute: Vec<u8>,
}

/// Stage `stage`'s calls (`abi.encode(Call[])` hex) as the operation
/// `ZKsyncOSVerifierOnlyUpgrade._serializeGovernanceOperations` builds: no predecessor, and a salt
/// derived from the upgrade's CREATE2 salt and the stage, so no two stages share an id. It is
/// scheduled with `delay`, at least the `Governance`'s `minDelay()`.
pub fn stage_operation(
    calls_hex: &str,
    create2_salt: B256,
    stage: u64,
    delay: U256,
) -> anyhow::Result<GovernanceOperation> {
    let calls = decode_calls(calls_hex)?
        .into_iter()
        .map(|c| Call {
            target: c.target,
            value: c.value,
            data: c.data.into(),
        })
        .collect();
    let salt = keccak256(
        (
            create2_salt,
            "governance stage".to_string(),
            U256::from(stage),
        )
            .abi_encode_params(),
    );
    let operation = Operation {
        calls,
        predecessor: B256::ZERO,
        salt,
    };
    Ok(GovernanceOperation {
        id: keccak256(operation.abi_encode()),
        schedule: ILegacyGovernance::scheduleTransparentCall {
            _operation: operation.clone(),
            _delay: delay,
        }
        .abi_encode(),
        execute: ILegacyGovernance::executeCall {
            _operation: operation,
        }
        .abi_encode(),
    })
}

#[cfg(test)]
mod tests {
    use std::path::Path;

    use super::*;

    /// The committed zksync-os-mainnet verifier-only output was written by the Solidity this
    /// mirrors: its `[governance_operations]` follow from its `[governance_calls]` and the input's
    /// CREATE2 salt.
    #[test]
    fn stage_operations_match_the_solidity_ones() {
        let dir = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../l1-contracts/upgrade-envs/v0.33.2-verifier");
        let read = |path: &Path| -> toml::Table {
            toml::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
        };
        let output = read(&dir.join("output/zksync-os-mainnet/ecosystem.toml"));
        let input = read(&dir.join("zksync-os-mainnet.toml"));
        let create2_salt: B256 = input["create2_factory_salt"]
            .as_str()
            .unwrap()
            .parse()
            .unwrap();
        let expected = |key: String| -> Vec<u8> {
            hex::decode(output["governance_operations"][&key].as_str().unwrap()).unwrap()
        };
        for stage in 0..3 {
            let calls = output["governance_calls"][&format!("stage{stage}_calls")]
                .as_str()
                .unwrap();
            let operation = stage_operation(calls, create2_salt, stage, U256::ZERO).unwrap();
            assert_eq!(
                operation,
                GovernanceOperation {
                    id: B256::from_slice(&expected(format!("stage{stage}_operation_id"))),
                    schedule: expected(format!("stage{stage}_schedule_calldata")),
                    execute: expected(format!("stage{stage}_execute_calldata")),
                },
                "stage {stage}"
            );
        }
    }

    /// The delay goes into `scheduleTransparent` only: the operation, and so its id, stay the same.
    #[test]
    fn a_stage_operation_is_scheduled_with_its_delay() {
        let calls = empty_calls_hex();
        let delay = U256::from(259_200);
        let delayed = stage_operation(&calls, B256::ZERO, 1, delay).unwrap();
        let immediate = stage_operation(&calls, B256::ZERO, 1, U256::ZERO).unwrap();
        let schedule =
            ILegacyGovernance::scheduleTransparentCall::abi_decode(&delayed.schedule).unwrap();
        assert_eq!(schedule._delay, delay);
        assert_eq!(delayed.id, immediate.id);
        assert_eq!(delayed.execute, immediate.execute);
    }
}

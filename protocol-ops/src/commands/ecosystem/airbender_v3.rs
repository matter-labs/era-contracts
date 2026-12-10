//! The Era Airbender v3 deployments a `forge-script` upgrade may make, see
//! `docs/era-airbender-v3-verifier.md`: the setup data contract, whose init code is vendored
//! rather than built here, and `EraAirbenderV3Verifier`, which deploys `GkrWhirVerifier` itself.

use std::collections::BTreeMap;

use alloy::primitives::{b256, keccak256, Address, B256, U256};
use alloy::sol_types::{sol_data, SolType, SolValue};

/// How the provenance check names a setup data contract deployment.
pub(crate) const SETUP_DATA_CONTRACT: &str = "l1-contracts/vendor/airbender-v3/setup.json";
pub(crate) const ADAPTER_FILE: &str = "l1-contracts/EraAirbenderV3Verifier";
const SETUP_DATA_KEY: &str = "state_transition.gkr_whir_verifier_setup_data_addr";
const GKR_WHIR_VERIFIER_KEY: &str = "state_transition.gkr_whir_verifier_addr";
const VALIDATOR_TIMELOCK_KEY: &str = "state_transition.validator_timelock_addr";
const PERMISSIONLESS_VALIDATOR_KEY: &str = "state_transition.permissionless_validator_addr";

/// The vendored zksync-airbender v0.7.0-rc.1 artifacts in `l1-contracts/contracts/vendor/airbender-v3/`.
#[derive(Debug, Clone)]
pub(crate) struct AirbenderV3Pins {
    /// keccak256 of `verifier.json`'s `creation_code`.
    pub creation_code_keccak256: B256,
    /// keccak256 of `setup.json`'s `contract.initcode`.
    pub setup_init_code_keccak256: B256,
    /// `setup.json`'s `contract.runtime_hash`.
    pub setup_runtime_hash: B256,
    /// `setup.json`'s `final_pc`.
    pub final_pc: u32,
}

impl AirbenderV3Pins {
    pub(crate) const VENDORED: Self = Self {
        creation_code_keccak256: b256!(
            "c5c184d1ff651cb9947f96ea465f65fa97dbea9c9a816428b98cf482db0b5d62"
        ),
        setup_init_code_keccak256: b256!(
            "afe46a6af4f5bd5cdce039cac01ae401793e8a385f9e28edc2a32fd7129a968a"
        ),
        setup_runtime_hash: b256!(
            "0e6b2c3178d3cbbefec96074e4ad3a4092c58dde7baa8e3ded4cc29b04012bf6"
        ),
        final_pc: 278_032,
    };

    pub(crate) fn is_setup_data_init_code(&self, init_code: &[u8]) -> bool {
        keccak256(init_code) == self.setup_init_code_keccak256
    }
}

/// Holds an `EraAirbenderV3Verifier` deployment's constructor arguments
/// `(creationCode, setupData, setupRuntimeHash, finalPc)` to the pins and to the output's
/// `gkr_whir_verifier_setup_data_addr`, its submitters to the output's validator timelock and
/// permissionless validator, and returns the `GkrWhirVerifier` address its
/// constructor CREATE2s, which must be the output's `gkr_whir_verifier_addr`.
pub(crate) fn check_adapter(
    adapter: Address,
    constructor_args: &[u8],
    output: &BTreeMap<Address, String>,
    pins: &AirbenderV3Pins,
) -> Result<Address, String> {
    type Args = (
        sol_data::Bytes,
        sol_data::Address,
        sol_data::FixedBytes<32>,
        sol_data::Uint<32>,
        sol_data::Address,
        sol_data::Address,
    );
    let (
        creation_code,
        setup_data,
        setup_runtime_hash,
        final_pc,
        validator_timelock,
        permissionless_validator,
    ) = <Args as SolType>::abi_decode_params(constructor_args)
        .map_err(|error| format!("undecodable constructor arguments: {error}"))?;
    if keccak256(&creation_code) != pins.creation_code_keccak256 {
        return Err(format!(
            "GkrWhirVerifier creation code hashes to {}, not the pinned {}",
            keccak256(&creation_code),
            pins.creation_code_keccak256
        ));
    }
    if setup_runtime_hash != pins.setup_runtime_hash || final_pc != pins.final_pc {
        return Err(format!(
            "setup runtime hash {setup_runtime_hash} and final PC {final_pc} are not the pinned {} and {}",
            pins.setup_runtime_hash, pins.final_pc
        ));
    }
    let expected_setup_data = output_address(output, SETUP_DATA_KEY)?;
    if setup_data != expected_setup_data {
        return Err(format!(
            "setup data contract is {setup_data:#x}, not {SETUP_DATA_KEY} {expected_setup_data:#x}"
        ));
    }
    for (key, submitter) in [
        (VALIDATOR_TIMELOCK_KEY, validator_timelock),
        (PERMISSIONLESS_VALIDATOR_KEY, permissionless_validator),
    ] {
        let expected = output_address(output, key)?;
        if submitter != expected {
            return Err(format!(
                "submitter is {submitter:#x}, not {key} {expected:#x}"
            ));
        }
    }
    let mut init_code = creation_code.to_vec();
    init_code.extend(
        (
            adapter,
            setup_data,
            setup_runtime_hash,
            U256::from(final_pc),
        )
            .abi_encode_params(),
    );
    let gkr_whir_verifier = adapter.create2(B256::ZERO, keccak256(&init_code));
    let expected = output_address(output, GKR_WHIR_VERIFIER_KEY)?;
    if gkr_whir_verifier != expected {
        return Err(format!(
            "deploys GkrWhirVerifier at {gkr_whir_verifier:#x}, not {GKR_WHIR_VERIFIER_KEY} {expected:#x}"
        ));
    }
    Ok(gkr_whir_verifier)
}

fn output_address(output: &BTreeMap<Address, String>, key: &str) -> Result<Address, String> {
    output
        .iter()
        .find(|(_, names)| names.split(" / ").any(|name| name == key))
        .map(|(address, _)| *address)
        .ok_or_else(|| format!("the output has no {key}"))
}

/// A hex field of a vendored artifact.
#[cfg(test)]
pub(crate) fn vendored_hex(file: &str, pointer: &str) -> Vec<u8> {
    let path = crate::common::paths::path_from_root("l1-contracts/contracts/vendor/airbender-v3")
        .join(file);
    let json: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
    alloy::hex::decode(json.pointer(pointer).unwrap().as_str().unwrap()).unwrap()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::common::paths;

    const ADAPTER: Address = Address::repeat_byte(0x0a);
    const SETUP_DATA: Address = Address::repeat_byte(0x08);

    #[test]
    fn pins_are_the_vendored_artifacts() {
        let pins = AirbenderV3Pins::VENDORED;
        assert_eq!(
            keccak256(vendored_hex("verifier.json", "/creation_code")),
            pins.creation_code_keccak256
        );
        assert!(pins.is_setup_data_init_code(&vendored_hex("setup.json", "/contract/initcode")));
        assert_eq!(
            B256::from_slice(&vendored_hex("setup.json", "/contract/runtime_hash")),
            pins.setup_runtime_hash
        );
        let setup_path =
            paths::path_from_root("l1-contracts/contracts/vendor/airbender-v3/setup.json");
        let setup: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(setup_path).unwrap()).unwrap();
        assert_eq!(setup["final_pc"].as_u64(), Some(u64::from(pins.final_pc)));
    }

    fn pins(creation_code: &[u8]) -> AirbenderV3Pins {
        AirbenderV3Pins {
            creation_code_keccak256: keccak256(creation_code),
            ..AirbenderV3Pins::VENDORED
        }
    }

    const VALIDATOR_TIMELOCK: Address = Address::repeat_byte(0x0b);
    const PERMISSIONLESS_VALIDATOR: Address = Address::repeat_byte(0x0c);

    fn args(creation_code: &[u8], setup_data: Address, final_pc: u32) -> Vec<u8> {
        args_with_submitters(creation_code, setup_data, final_pc, VALIDATOR_TIMELOCK)
    }

    fn args_with_submitters(
        creation_code: &[u8],
        setup_data: Address,
        final_pc: u32,
        validator_timelock: Address,
    ) -> Vec<u8> {
        (
            creation_code.to_vec(),
            setup_data,
            AirbenderV3Pins::VENDORED.setup_runtime_hash,
            U256::from(final_pc),
            validator_timelock,
            PERMISSIONLESS_VALIDATOR,
        )
            .abi_encode_params()
    }

    /// The output listing the setup data contract and the verifier `creation_code` deploys.
    fn output(creation_code: &[u8]) -> (BTreeMap<Address, String>, Address) {
        let mut init_code = creation_code.to_vec();
        init_code.extend(
            (
                ADAPTER,
                SETUP_DATA,
                AirbenderV3Pins::VENDORED.setup_runtime_hash,
                U256::from(AirbenderV3Pins::VENDORED.final_pc),
            )
                .abi_encode_params(),
        );
        let gkr = ADAPTER.create2(B256::ZERO, keccak256(&init_code));
        let output = BTreeMap::from([
            (SETUP_DATA, SETUP_DATA_KEY.to_string()),
            (gkr, GKR_WHIR_VERIFIER_KEY.to_string()),
            (VALIDATOR_TIMELOCK, VALIDATOR_TIMELOCK_KEY.to_string()),
            (
                PERMISSIONLESS_VALIDATOR,
                PERMISSIONLESS_VALIDATOR_KEY.to_string(),
            ),
        ]);
        (output, gkr)
    }

    #[test]
    fn accepts_the_pinned_verifier() {
        let code = [0xc0u8; 40];
        let (output, gkr) = output(&code);
        let final_pc = AirbenderV3Pins::VENDORED.final_pc;
        assert_eq!(
            check_adapter(
                ADAPTER,
                &args(&code, SETUP_DATA, final_pc),
                &output,
                &pins(&code)
            ),
            Ok(gkr)
        );
    }

    #[test]
    fn rejects_another_verifier_setup_or_final_pc() {
        let code = [0xc0u8; 40];
        let (output, _) = output(&code);
        let final_pc = AirbenderV3Pins::VENDORED.final_pc;
        let pins = pins(&code);
        let error = |args: Vec<u8>| check_adapter(ADAPTER, &args, &output, &pins).unwrap_err();

        assert!(error(args(&[0xc1; 40], SETUP_DATA, final_pc)).contains("creation code"));
        assert!(error(args(&code, SETUP_DATA, final_pc + 1)).contains("final PC"));
        assert!(error(args(&code, Address::repeat_byte(0x01), final_pc)).contains(SETUP_DATA_KEY));
        assert!(error(args_with_submitters(
            &code,
            SETUP_DATA,
            final_pc,
            Address::repeat_byte(0x01)
        ))
        .contains(VALIDATOR_TIMELOCK_KEY));
        assert!(error(vec![0; 31]).contains("undecodable"));
    }

    #[test]
    fn rejects_an_output_without_the_verifier_address() {
        let code = [0xc0u8; 40];
        let (mut output, gkr) = output(&code);
        output.insert(gkr, "state_transition.other".to_string());
        let args = args(&code, SETUP_DATA, AirbenderV3Pins::VENDORED.final_pc);
        assert!(check_adapter(ADAPTER, &args, &output, &pins(&code))
            .unwrap_err()
            .contains(GKR_WHIR_VERIFIER_KEY));
    }
}

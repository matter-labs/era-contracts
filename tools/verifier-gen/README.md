# Tool for generating verifier contracts using JSON verification keys

## Usage

The tool supports these variants (the `zisk` variant, which generates
`ZiskVerifier`, is described in
`l1-contracts/contracts/state-transition/verifiers/README.md`):

### 1. ZKsyncOS Variant

Generates the PLONK verifier used by ZKsync OS:

```shell
cargo run --bin zksync_verifier_contract_generator --release -- --variant zksync-os
```

This will:

- Use input file: `data/ZKsyncOS_plonk_scheduler_key.json`
- Generate output: `data/ZKsyncOSVerifierPlonk.sol`

### 2. Airbender v3 Variant

Generates the recursion chain hashes the Airbender v3 adapter
(`ZKsyncOSAirbenderV3Verifier`) accepts, as file-level Solidity constants:

```shell
cargo run --bin zksync_verifier_contract_generator --release -- --variant airbender-v3
```

This will:

- Use input file: `data/AirbenderV3_chain_hashes.json` (the six hashes and
  their provenance; `--airbender_v3_chain_hashes_path` overrides it)
- Generate output: `data/ZKsyncOSAirbenderV3ChainHashes.sol`
  (`--airbender_v3_output_path` overrides it)

See `docs/airbender-v3-verifier.md` for how to fill the input file.

### 3. Custom Variant (Default)

Allows specifying custom paths for both input and output files. The custom
variant generates both a PLONK and an FFLONK verifier, so all four paths must
be provided. No custom verification keys ship in this repo, so the input keys
must be supplied externally; the paths below are placeholders:

```shell
cargo run --bin zksync_verifier_contract_generator --release -- --variant custom --plonk_input_path /path/to/plonk_scheduler_verification_key.json --fflonk_input_path /path/to/fflonk_scheduler_verification_key.json --plonk_output_path /path/to/VerifierPlonk.sol --fflonk_output_path /path/to/VerifierFflonk.sol
```

Omitting the `--variant` flag defaults to `custom` behavior and falls back to
the `data/` default paths, none of which ship in this repo — always pass
explicit paths (as above) when generating custom verifiers.

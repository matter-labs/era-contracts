# ZKsync OS multi-proof verifiers

`MultiProofVerifier` selects between Airbender-only (type 2) and combined
Airbender + ZiSK (type 5) proofs according to the chain's switch. See
[proof-mode discovery and switch semantics](../../../../protocol-docs/multi-proof-verification.md). `ZiskVerifier`
is its range verifier: it pins three values, RECONSTRUCTS the 576-byte ZiSK
public values on-chain from those pins and the batch public inputs (the
self-contained seed-0 chain), and delegates the Plonk check to a standalone
snarkJS-generated verifier referenced through `IZiskSnarkPlonkVerifier`. The
public values are not carried in the proof, so there is nothing redundant to
cross-check and the cross-proof binding is inherent.

The public values are `aggregatorProgramVK(32) || guest publics(512) ||
rootCVadcopFinal(32)`. The guest-publics section is 64 little-endian u64
slots, one per guest public. A guest public holds a 32-bit value, so each
slot carries four significant bytes and four zero pad bytes. The aggregator
guest writes the binding digest into the first eight slots, bytes
`[32..96]`, and leaves the remaining slots zero.

The three pins are:

- `innerProgramVK` — the programVK of the inner state-transition guest ELF.
  It enters the binding digest
  `keccak256(innerProgramVK || rootCVadcopFinal || chainedPI)`, because the
  aggregator guest builds that digest from the inner proofs it ingests. The
  `rotate-program-vks` dispatch in the ZiSK repository publishes it.
- `aggregatorProgramVK` — the programVK of the aggregator guest ELF. The
  aggregated proof attests to that program, so this pin is public-values
  bytes `[0..32]`. The same `rotate-program-vks` dispatch publishes it.
- `rootCVadcopFinal` — the vadcop-final recursive-setup constant of the ZiSK
  release. One cargo-zisk setup produces the inner proofs and the aggregated
  proof, so a single pin serves both the digest and public-values bytes
  `[544..576]`.

Put the four limbs of each pin into `tools/verifier-gen/data/ZiSK_vk.json`
and regenerate the contract.

`verificationKeyHash()` is `keccak256` over the three pins in that order, so
a rotation of any pin rotates the hash.

The current `rootCVadcopFinal` and the committed Plonk verification key match
ZiSK [v1.3.0-alpha](https://github.com/0xPolygonHermez/zisk/releases/tag/v1.3.0-alpha)
(`zisk-contracts/` at the tag). The program VK pins are the 1.3.0-alpha
`cargo-zisk setup` values of the zksync-os-zisk guests, derived in
[rotation runs 35695453171](https://github.com/matter-labs/zksync-os-zisk/actions/runs/35695453171) (aggregator) and [35702731860](https://github.com/matter-labs/zksync-os-zisk/actions/runs/35702731860) (inner, after the guest moved its state commitment to the blake2sf precompile).
The real-proof fixtures use the same 1.3.0-alpha setup and program VKs, from
[GPU run 36396740141](https://github.com/matter-labs/zksync-os-zisk/actions/runs/36396740141).
The run reproduces both guest ELFs, compares all four proved batch commitments
with native execution, and checks the aggregated binding digest before the
fixtures are verified against the real Plonk backend in Foundry.

## Preparing the backend

Deployment requires a standalone backend implementing `IZiskSnarkPlonkVerifier`.
If one is already deployed for the selected verification key, use its address as
`zisk_plonk_verifier_addr`. Reuse that backend across guest VK updates: the
inner/aggregator program VKs and vadcop-final root are pinned in our
`ZiskVerifier` wrapper. A new backend is needed only when its final PLONK
circuit/setup verification key changes. Multiple wrappers on the same L1 can
use the same backend.

Backend preparation and optional deployment live in
[zk-deployer](https://github.com/matter-labs/zksync-os-integration-tests/blob/d1be31737c3d68346cf36495ec0991cefd5233e3/bin/zk-deployer/README.md).
It reads this checkout's `tools/verifier-gen/data/ZiSK_plonk_verification_key.json`,
fetches the pinned upstream dependencies, and builds outside Git checkouts.
The upstream source and notices are preserved; generated outputs retain their
upstream license and stay out of published packages.

To prepare, deploy, or test directly from a zk-deployer checkout:

```bash
node bin/zk-deployer/tools/zisk-backend/zisk-backend.js deploy /path/to/era-contracts -- \
  --rpc-url "$RPC_URL" --account deployer --broadcast
```

The helper prints `zisk_plonk_verifier_addr` for the deployment config. Its
`prepare` command only builds and prints the external artifact path.

### Pinning the backend for review

No build in this repository describes the backend, so `protocol-ops ecosystem
verify-package` holds the code at `ZiskVerifier.PLONK_VERIFIER()` to the
runtime pinned in `tools/verifier-gen/data/ZiSK_plonk_backend.toml`, next to the
verification key it renders. The pin is the keccak256 of the backend's
deployed runtime under the recipe the file records (template, compiler and
builder). The backend has no constructor and no immutables, so that runtime is
a pure function of the key and the recipe: one pin serves every L1, and the
backend's address is not pinned. An entry may restrict itself to some upgrade
envs with `envs = [...]`; without it, it applies to every env.

To recompute the pin, extract the helper at the commit the file names and run
`prepare` against this checkout under the pinned upstream Foundry
(`.github/foundry-versions.env`; the helper refuses another). The cache must
sit outside any Git checkout, and `npm ci` needs network access:

```bash
mkdir -p /tmp/zk-deployer && git -C /path/to/zksync-os-integration-tests archive \
  d1be31737c3d68346cf36495ec0991cefd5233e3 bin/zk-deployer/tools/zisk-backend | tar -x -C /tmp/zk-deployer
ARTIFACT=$(ZISK_BACKEND_CACHE=/tmp/zisk-backend-cache \
  node /tmp/zk-deployer/bin/zk-deployer/tools/zisk-backend/zisk-backend.js prepare /path/to/era-contracts)
jq -r '.deployedBytecode.object' "$ARTIFACT" | cast keccak   # runtime_keccak256
jq '.deployedBytecode.immutableReferences // {}' "$ARTIFACT" # must be {}
shasum -a 256 tools/verifier-gen/data/ZiSK_plonk_verification_key.json
```

`immutableReferences` must be empty: a backend with immutables would need its
slots masked, which the pin does not do. After a SNARK circuit or setup change,
re-pin in the same change as the verification key; the
`the_committed_pin_matches_the_committed_verification_key` protocol-ops test
fails until the file's `verification_key_sha256` matches the key again.

## Generating the range verifier

From `tools/verifier-gen/`, regenerate our wrapper after updating the guest VKs:

```bash
cargo run -- --variant zisk \
  --zisk_vk_path data/ZiSK_vk.json \
  --zisk_output_path ../../l1-contracts/contracts/state-transition/verifiers/ZiskVerifier.sol
```

This command only generates `ZiskVerifier`; backend preparation is independent.

## Deploying and wiring

Set `zisk_plonk_verifier_addr` in `config-deploy-ctm.toml`. With
`multi_proof_verifier = true`, `DeployCTM` wires that backend into `ZiskVerifier`
and `MultiProofVerifier`. Deployment rejects an address without code; the
operator must select the backend for the intended verification key.

After a SNARK circuit change, update the committed Plonk verification key,
prepare/deploy the new backend, and redeploy `ZiskVerifier` with its address.

## The Airbender side

The same `multi_proof_verifier = true` deploy also deploys `ZKsyncOSVerifier`
and wires it as the Airbender inner verifier of `MultiProofVerifier`. That
verifier holds the PLONK
sub-verifier, and both multi-proof wrappers expose `PLONK_VERIFIER()` through
it, so the deployment and upgrade tooling reads a single sub-verifier.

`ZKsyncOSVerifier` parses its own header, so the Airbender sub-proof at
`proof[3 .. 3+N]` is the envelope that verifier expects: `proof[3]` is
`ZKSYNC_OS_PLONK_VERIFICATION_TYPE`, `proof[4]` is zero, and
`proof[5 .. 3+N]` are the Airbender proof words. `proof[4]` is the
carried-hash slot, which `ZKsyncOSVerifier.computeZKsyncOSHash` requires to be
zero.

## Airbender v3 verifier

On L1 the PLONK sub-verifier slot holds `ZKsyncOSAirbenderV3Verifier`, which checks the Airbender v3
L1 wrap proof through the vendored `GkrWhirVerifier`
([protocol-docs/airbender-v3-verifier.md](../../../../protocol-docs/airbender-v3-verifier.md)). Its
proof words are `[byteLength, data...]`: the raw `GkrWhirVerifier` calldata packed big-endian into
words and zero-padded.

`l1-contracts/contracts-vendored/airbender-v3/` holds two files copied byte for byte from
zksync-airbender#609 (`1132405b5`, branch `av_gkr_compiler`),
`verifier_evm/generated_contracts/ethproofs_soundcalc/merged/`:

- `GkrWhirVerifier.sol` (from `src/`; sha256
  `607ce3ccf2aed6012192b06df4ab3bec1de3aba99ef1bc814b1d2423e0d54a99`);
- `setup.json` (sha256 `bd9b510d4031070880ebbb15f4ba019ceea716f695b3ea7a8e0a25fb35ecc975`): the setup
  data contract's init code, runtime hash and the wrap program's final PC, which `DeployCTM` passes to
  the `GkrWhirVerifier` constructor next to the `ZKsyncOSAirbenderV3Registry` and setup data
  contract it deploys first.

Only the Ethproofs soundness mode is integrated.

To update them:

1. Copy both files unmodified from the zksync-airbender commit and record the commit and sha256s
   above and in `tools/verifier-gen/data/airbender_v3_gkr_whir_verifier.toml`.
2. `yarn build:airbender-v3-verifier`, then run
   `forge test --match-contract ZKsyncOSAirbenderV3VerifierTest --match-test ReviewPin`: its failures
   report the new creation code's keccak256, the runtime's keccak256 with the immutables zeroed and
   its length, and the setup init code and runtime hashes and final PC, for the pin file.
3. Replace the real-proof fixture under `test/foundry/l1/integration/fixtures/airbender-v3/` with the
   commit's `verifier_evm/debug_data/ethproofs_soundcalc/single_tx_calldata.hex` and its statement
   (`verified_mark.hex`) in `ZKsyncOSAirbenderV3VerifierTest`.

The accepted chain hashes are constants of `ZKsyncOSAirbenderV3Verifier`, computed with
zksync-airbender's `cli l1-chain-hashes --soundness-mode ethproofs-soundcalc` on the ZKsync OS
program. They are zero (accepting no proof) until the ZKsync OS v0.7.0 program exists.

## Tests

`ZiskVerifierRealProofTest` drives a real aggregated cargo-zisk proof through
`ZiskVerifier.verify`, so it exercises the on-chain reconstruction and the
real pairing together. Run the full Foundry suite with a locally prepared
backend from a zk-deployer checkout:

```bash
node bin/zk-deployer/tools/zisk-backend/zisk-backend.js test /path/to/era-contracts
```

Additional test flags may follow `--`, for example
`-- --match-contract ZiskVerifierRealProofTest`. The helper sets
`ZISK_PLONK_BYTECODE` from the prepared artifact and requires the real-proof
suite's prerequisite.

This repository's CI does not depend on zk-deployer, so its `yarn test:foundry`
run skips the real-proof suite. The suite runs in zk-deployer's CI against a
pinned era-contracts revision.

Ordinary `yarn test:foundry` runs skip the real-proof suite when
`ZISK_PLONK_BYTECODE` is unset. Invalid supplied bytecode fails setup.
`ZISK_REQUIRE_REAL_PROOFS=true` also makes absent bytecode fail setup.

`MultiProofRangeVectorTest` pins the same aggregation vector against a
signal stand-in, which lets it assert the exact reconstructed signal and
reject near-misses. The remaining multi-proof tests use mocks and run
unconditionally.

These suites live in `test/foundry/l1/unit/concrete/Verifier/`, the path the
`test:foundry` script runs.

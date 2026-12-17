# Airbender v3 verifier

The multi-proof verifier requires an Airbender v3 (GKR + WHIR) proof whatever the chain's ZiSK
switch, next to the Airbender (v2) proof unless the chain opted out of Airbender v2
({docs/multi-proof-verification.md}). The proof L1 receives is the
"L1 wrap" of the last recursion layer, checked by `GkrWhirVerifier`, a contract that zksync-airbender
generates and builds (`verifier_evm`). This repository does not compile it: it imports upstream's
build as a bytecode artifact, together with the setup data contract it reads (see
[Provenance](#provenance)).

## Contracts

- `GkrWhirVerifier` is upstream's build (solc 0.8.38, Osaka, via-IR, one optimizer run, no
  metadata), deployed from the creation code in `verifier.json`. It takes the raw proof as calldata, without an ABI selector, and returns
  `(publicInput, chainHash)`: the proven registers x10..x17 and x18..x25, each a little-endian u32.
  It does not check which program the recursion proved, but it does check the recursion chain's
  state, the final registers x26..x29: the chain went through every step before the wrap in the
  Ethproofs soundness mode, with that mode's number of compression proofs and a bounded number of
  recursion layers. Its constructor keeps four values as
  immutables: the registry, the setup data contract, that contract's runtime hash and the wrap
  program's final PC. It checks the setup data contract's code hash at construction and on every
  proof, so it accepts proofs of that program only. It reports every statement it accepts to its
  registry with `markVerified(publicInput, auxInput)` before returning it.
- The setup data contract holds the wrap program's setup (a STOP byte, the setup frontier, the setup
  cap image and the GKR term table), which `GkrWhirVerifier` reads with EXTCODECOPY. It is not
  Solidity: its init code is `contract.initcode` of upstream's `setup.json`, which also records its
  runtime hash and the final PC.
- `ZKsyncOSAirbenderV3Verifier` (the adapter) is `GkrWhirVerifier`'s registry: it implements
  upstream's `IVerificationRegistry`, vendored unmodified as
  `l1-contracts/contracts/vendor/airbender-v3/IVerificationRegistry.sol`. Its constructor takes
  the verifier's creation code, the setup data contract, the setup runtime hash and the final PC,
  and deploys `GkrWhirVerifier` itself with CREATE2 (zero salt) with the adapter as the registry, so
  neither needs the other's address in advance; `GKR_WHIR_VERIFIER` is that deployment. Its
  `markVerified` accepts reports from `GKR_WHIR_VERIFIER` only, reverts with `UnacceptedChainHash`
  unless `auxInput` is one of the [accepted chain hashes](#accepted-chain-hashes) (never zero), and
  records `publicInput`. The accepted chain hashes are constants, so the record need not keep the
  chain hash.
- The adapter also sits in the `PLONK_VERIFIER` slot (the name predates v3) of a second
  `ZKsyncOSVerifier`, `MultiProofVerifier.AIRBENDER_V3_VERIFIER`, so it receives the batch-range
  input that verifier folds (`ZKsyncOSVerifier.computeZKsyncOSHash`), as the Airbender PLONK
  verifier does. Its proof words are exactly `[publicInput]`. It accepts them when `publicInput`
  shifted right by `PUBLIC_INPUT_SHIFT` equals the folded input and it holds a record of
  `publicInput`. It does not call `GkrWhirVerifier`, and does not see the chain hash: any accepted
  chain hash is accepted for any range length (see [Accepted chain hashes](#accepted-chain-hashes)).

`DeployCTM` deploys the setup data contract, the adapter (with the creation code from
`verifier.json` and the values from `setup.json`), which deploys `GkrWhirVerifier`, and the
adapter's `ZKsyncOSVerifier`, each through the deterministic CREATE2 factory under the run's salt. It records
`GKR_WHIR_VERIFIER` as `gkr_whir_verifier_addr`.

Each runtime fits EIP-170's 24,576 bytes, so all of them deploy on Osaka: `GkrWhirVerifier` is
20,389 bytes and the setup data contract 16,666 bytes. The adapter's init code carries the
verifier's creation code and stays within EIP-3860's 49,152 bytes (`ZKsyncOSAirbenderV3VerifierTest`
checks all three).

## Submitting a proof

An Airbender v3 proof settles in two transactions:

1. The prover's L1 sender calls `GkrWhirVerifier` directly, with the raw proof as calldata (no ABI
   selector). The verifier checks the proof and reports its statement to the adapter, which checks
   the chain hash and records the public input. A rejected proof, or a proof under a chain hash the
   adapter does not accept, reverts and records nothing. The verifier writes to the adapter, so it
   cannot run inside a `view` call: the proof needs a transaction of its own.
2. `proveBatches` carries the public input, not the proof: the Airbender v3 section of the
   multi-proof is `[ZKSYNC_OS_PLONK_VERIFICATION_TYPE, 0, publicInput]`, `publicInput` being the
   first of the two words the verifier returned. `MultiProofVerifier` hands it to the Airbender v3
   `ZKsyncOSVerifier` and the adapter checks its own record.

So the ~110 KB proof is copied once, into the verifier's own calldata, instead of through
`Executor`, `MultiProofVerifier`, `ZKsyncOSVerifier` and the adapter. The server must send the first
transaction and wait for it to land before it sends `proveBatches`, and send both again if the first
one is dropped or reorged out. A record does not expire: a public input recorded once can be proven
again, which only ever proves the batch range that public input commits to.

## Accepted chain hashes

The chain hash commits to the proven ZKsync OS program and every recursion program above it. A batch
takes zero, one, or at least two unrolled recursion layers depending on its size, so a single-batch
proof carries one of three chains (`SINGLE_BATCH_CHAIN_HASH_0`, `_1`, `_2`). An aggregated
(multi-batch) proof comes from a separate ZKsync OS aggregator program over several single-batch
proofs, and the aggregator's own proof likewise takes zero, one, or at least two unrolled recursion
layers, so it carries one of three further chains (`AGGREGATED_CHAIN_HASH_0`, `_1`, `_2`), which
commit to the aggregator program and the single-batch chains it accepts. Its public input is
`keccak256(abi.encodePacked(batchCommitments))`, the same fold `computeZKsyncOSHash` applies to a
range. A single-batch proof cannot match a range fold, nor the reverse, without a keccak collision.

The six values are constants of `ZKsyncOSAirbenderV3Verifier` and change with every ZKsync OS or
aggregator program. They are the chains of proofs made with the ZK compression exit
(zksync-airbender's `--zk-compression-exit`, whose repeatable compression guest ends with a
zero-knowledge masking sequence), so the adapter accepts only such proofs: a proof made with the
plain exit carries another chain hash and is rejected. Each release fills them, with the provenance
in `tools/verifier-gen/data/AirbenderV3_chain_hashes.json`; a zero value accepts nothing.
`markVerified` checks the chain hash when the verifier reports a statement, so a new set of values
needs a new adapter, whose records start empty.

`verificationKeyHash()` is the same on every network. The adapter's constructor computes it once,
from deployment-independent inputs only, and keeps it as an immutable:

```solidity
keccak256(abi.encodePacked(keccak256(creationCode), setupRuntimeHash, finalPc, chainHashes))
```

The 260-byte preimage is the keccak256 of `GkrWhirVerifier`'s creation code without constructor
arguments (`verifier.json`'s `creation_code_keccak256`), the setup data contract's runtime hash, the
wrap program's final PC as 4 big-endian bytes, and the six accepted chain hashes, 32 bytes each,
in the order `SINGLE_BATCH_CHAIN_HASH_0` to `_2`, then `AGGREGATED_CHAIN_HASH_0` to `_2`. The first three are the values `AirbenderV3Pins` in
`protocol-ops` pins, so tooling can recompute the hash from them and the data file. It does not
commit to `GkrWhirVerifier`'s code hash: its immutables hold the adapter's and the setup data
contract's addresses, which depend on the deployment's CREATE2 salt.
`MultiProofVerifier.verificationKeyHash()` reports only the Airbender v2 key hash (`AIRBENDER_VERIFIER`).

### Updating the chain hashes

The adapter takes the six values from `ZKsyncOSAirbenderV3ChainHashes.sol`, next to it, which
`tools/verifier-gen` generates from `tools/verifier-gen/data/AirbenderV3_chain_hashes.json`, the way
it generates `ZiskVerifier` from the ZiSK pins. To fill them from a ZKsync OS release, run from this
repository's root, with `gh` (read access to `matter-labs/zksync-os-private`), Rust, `jq` and
Foundry. `AIRBENDER_REF` is `UPSTREAM_REF` of `l1-contracts/scripts/check-airbender-v3-verifier.ts`,
the zksync-airbender release whose verifier is imported:

```bash
TAG=v0.7.0-v3-rc1          # the ZKsync OS release
AIRBENDER_REF=v0.7.0-rc.1
CONTRACTS=$(pwd)
ASSETS=$(mktemp -d)

# 1. Download the two programs and the aggregator's accepted set, and check them against checksums.txt.
gh release download "$TAG" -R matter-labs/zksync-os-private -D "$ASSETS" \
  -p multiblock_batch.bin -p multiblock_batch.text -p aggregator.bin -p aggregator.text \
  -p aggregator_accepted_chain_hashes.json -p checksums.txt
(cd "$ASSETS" && sha256sum -c --ignore-missing checksums.txt)

# 2. Compute the L1 chain hashes of the ZK compression exit.
git clone --depth 1 --branch "$AIRBENDER_REF" https://github.com/matter-labs/zksync-airbender "$ASSETS/zksync-airbender"
cd "$ASSETS/zksync-airbender"
for program in multiblock_batch aggregator; do
  cargo run --release -p cli -- l1-chain-hashes --soundness-mode ethproofs-soundcalc --zk-compression-exit --json \
    --bin "$ASSETS/$program.bin" --text "$ASSETS/$program.text" > "$ASSETS/$program.l1.json"
  jq -e '.compression_exit == "ZkMasking"' "$ASSETS/$program.l1.json"
done

# 3. Cross-check: the batch program's unified chains are the set the aggregator was built with, from this binary.
cargo run --release -p cli -- l1-chain-hashes --soundness-mode ethproofs-soundcalc --target recursion-unified --json \
  --bin "$ASSETS/multiblock_batch.bin" --text "$ASSETS/multiblock_batch.text" > "$ASSETS/multiblock_batch.unified.json"
diff <(jq -S .chain_hashes "$ASSETS/multiblock_batch.unified.json") \
  <(jq -S .chain_hashes "$ASSETS/aggregator_accepted_chain_hashes.json") && echo "accepted set: OK"
[ "$(jq -r .app_bin_keccak256 "$ASSETS/aggregator_accepted_chain_hashes.json")" = \
  "$({ printf 0x; xxd -p "$ASSETS/multiblock_batch.bin" | tr -d '\n'; } | cast keccak)" ] && echo "batch binary: OK"

# 4. Fill the data file. The unrolled layers "0", "1" and "2+" are the suffixes _0, _1 and _2.
cd "$CONTRACTS/tools/verifier-gen"
sha() { awk -v file="$1" '$2 == file { print $1 }' "$ASSETS/checksums.txt"; }
jq --arg tag "$TAG" --arg batch "$(sha multiblock_batch.bin)" --arg aggregator "$(sha aggregator.bin)" \
  --arg commit "$(git -C "$ASSETS/zksync-airbender" rev-parse HEAD)" \
  --slurpfile single "$ASSETS/multiblock_batch.l1.json" --slurpfile aggregated "$ASSETS/aggregator.l1.json" '
  .provenance = {
    zksync_os_tag: $tag,
    multiblock_batch_sha256: $batch,
    aggregator_sha256: $aggregator,
    zksync_airbender_commit: $commit,
    soundness_mode: "ethproofs-soundcalc"
  }
  | .chain_hashes = {
    SINGLE_BATCH_CHAIN_HASH_0: $single[0].chain_hashes["0"],
    SINGLE_BATCH_CHAIN_HASH_1: $single[0].chain_hashes["1"],
    SINGLE_BATCH_CHAIN_HASH_2: $single[0].chain_hashes["2+"],
    AGGREGATED_CHAIN_HASH_0: $aggregated[0].chain_hashes["0"],
    AGGREGATED_CHAIN_HASH_1: $aggregated[0].chain_hashes["1"],
    AGGREGATED_CHAIN_HASH_2: $aggregated[0].chain_hashes["2+"]
  }' data/AirbenderV3_chain_hashes.json > "$ASSETS/chain_hashes.json"
mv "$ASSETS/chain_hashes.json" data/AirbenderV3_chain_hashes.json

# 5. Regenerate the constants.
cargo run --release --bin zksync_verifier_contract_generator -- --variant airbender-v3 \
  --airbender_v3_output_path ../../l1-contracts/contracts/state-transition/verifiers/ZKsyncOSAirbenderV3ChainHashes.sol

# 6. Test. test_ProductionAdapterAcceptsEachOfItsChainHashes runs instead of skipping.
cd "$CONTRACTS/l1-contracts"
forge test --match-contract ZKsyncOSAirbenderV3VerifierTest
yarn test:foundry
```

The generator rejects a malformed value, and a non-zero hash without complete provenance. CI
(`check-verifier-generator-l1`) regenerates the file and diffs it against the committed one: it
checks that the contract matches the data file, not that the hashes match the programs, as for the
Airbender PLONK verification key and the ZiSK pins. New values change the adapter's bytecode, so
the PR needs the "Update All Generated Artifacts" run before merge.

## Provenance

`l1-contracts/contracts/vendor/airbender-v3/` holds upstream's files, taken unmodified from
zksync-airbender's release `v0.7.0-rc.1` (commit `b18faac88`), the pinned tag. Two of them are
the imported verifier artifacts zksync-airbender publishes next to the generated verifier
(`verifier_evm/generated_contracts/ethproofs_soundcalc/merged/`), copied byte for byte:

- `verifier.json`: `GkrWhirVerifier`'s creation code without constructor arguments, its runtime
  with the immutables zeroed and their offsets, the compiler settings, the constructor inputs and
  the sha256 of the source and of `setup.json`;
- `setup.json`: the setup data contract's init code, its runtime hash and the wrap program's final
  PC.

The third is the registry interface `GkrWhirVerifier` calls, `IVerificationRegistry.sol`, vendored
unmodified and compiled with the other L1 contracts; `verifier.json` records its sha256.

`l1-contracts/scripts/check-airbender-v3-verifier.ts`, which CI runs
(`check-airbender-v3-verifier`), checks the three files against upstream's at the recorded tag
and against the hashes `verifier.json` records,
checks upstream's `GkrWhirVerifier.sol` there against the recorded source hash, and compiles it
with the recorded settings (Foundry fetches the recorded solc): the result must be the imported
creation code and runtime byte for byte. Set `AIRBENDER_DIR` to a local zksync-airbender clone to
read upstream from it instead of GitHub. To verify a deployed `GkrWhirVerifier` on a block explorer,
submit upstream's `GkrWhirVerifier.sol` at that tag with the settings `verifier.json` records
(solc 0.8.38, Osaka, via-IR, one optimizer run, `appendCBOR: false`, `bytecodeHash: none`) and
the constructor arguments the adapter passed.

### Updating the verifier

1. Copy the three files unmodified from the new zksync-airbender release into
   `l1-contracts/contracts/vendor/airbender-v3/`: `verifier.json` and `setup.json`, and
   `src/IVerificationRegistry.sol`. Set `UPSTREAM_REF` (the release tag) in
   `l1-contracts/scripts/check-airbender-v3-verifier.ts` and run it (`yarn check-airbender-v3-verifier`
   in `l1-contracts`).
2. Run `forge test --match-contract ZKsyncOSAirbenderV3VerifierTest --match-test MatchesThePin`: its
   failures report the new creation code's keccak256, the runtime's keccak256 with the immutables
   zeroed and its length, and the setup init code and runtime hashes and final PC, for the test's
   pins. Update the immutable offsets from `verifier.json`'s `immutable_references`, and
   `AirbenderV3Pins` in `protocol-ops` (see [Review](#review)).
3. Replace the real-proof fixture under `l1-contracts/test/foundry/l1/integration/fixtures/airbender-v3/`
   with the release's `verifier_evm/debug_data/ethproofs_soundcalc/single_tx_calldata.hex`, and set
   `FIXTURE_PUBLIC_INPUT` and `FIXTURE_CHAIN_HASH` in `ZKsyncOSAirbenderV3VerifierTest` from its
   `verified_mark.hex`.

## Review

`GkrWhirVerifier` and the setup data contract are not built from this repository's sources, so
they are outside `l1-contracts/out` and `AllContractsHashes.json`. `ZKsyncOSAirbenderV3VerifierTest`
pins the keccak256 of the verifier's creation code and of its runtime with the immutables zeroed
(upstream's `creation_code_keccak256` and `runtime_code_immutables_zeroed_keccak256`), the
runtime's length and the immutables' offsets, the setup data contract's init code and runtime
hashes and the final PC, so a change to an imported artifact fails the suite until it is
re-pinned. It verifies upstream's real proof fixture with the deployed verifier, and checks that
the immutables hold the constructor arguments in declaration order.

`protocol-ops`' upgrade verification decodes the adapter's recorded constructor arguments: the
creation code must hash to the pinned one, the setup data contract must be the recorded one, the setup
runtime hash and the final PC must be the pinned ones, and `gkr_whir_verifier_addr` must be the
address the adapter deploys that code at. It holds the adapter's `ZKsyncOSVerifier` to its CREATE2
deployment and `MultiProofVerifier` to all three of its sub-verifiers. The setup data contract is not
in `AllContractsHashes.json`, so its deployment is not recognized; the verifier's constructor holds
its code to the pinned runtime hash.

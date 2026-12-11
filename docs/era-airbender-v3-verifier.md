# Era Airbender v3 verifier

An Era batch is proven by Boojum (FFLONK) and Airbender v3 (GKR + WHIR), unless the chain disabled one of the two
(`Admin.setProofSystemStatus`; never both). `EraMultiProofVerifier` holds both verifiers. The Airbender proof L1
receives is the "L1 wrap" of the last recursion layer, checked by `GkrWhirVerifier`, which zksync-airbender generates and
builds. This repository imports its build instead of compiling it (see [Provenance](#provenance)).

## Contracts

- `GkrWhirVerifier`: upstream's build (solc 0.8.38, Osaka, via-IR, one optimizer run, no metadata), deployed from the
  creation code in `verifier.json`. It takes the raw proof as calldata, without a selector, and returns
  `(publicInput, chainHash)`: the proven registers x10..x17 and x18..x25. Its immutables are the registry, the setup
  data contract, that contract's runtime hash and the wrap program's final PC; it checks the setup data contract's
  code hash. It does not check `chainHash`. Before returning, it reports the statement to its registry with
  `markVerified(publicInput, chainHash)`.
- The setup data contract: the wrap program's setup, read with EXTCODECOPY. Its init code is `setup.json`'s
  `contract.initcode`.
- `EraAirbenderV3Verifier` (the adapter): `GkrWhirVerifier`'s registry, implementing the vendored
  `IVerificationRegistry`. Its constructor CREATE2s `GkrWhirVerifier` with a zero salt and itself as the registry;
  `GKR_WHIR_VERIFIER()` returns it. `markVerified` accepts calls from `GKR_WHIR_VERIFIER` only, reverts with
  `UnacceptedChainHash` unless the chain hash is one of the [accepted ones](#accepted-chain-hashes), and records
  `publicInput`: as a batch's public input under `CHAIN_HASH_0..2`, as a verified aggregate under
  `AGGREGATED_CHAIN_HASH_0..2` (see [Aggregated proofs](#aggregated-proofs)).

`EraMultiProofVerifier` accepts the Airbender v3 word `publicInput` if `uint256(publicInput) >> PUBLIC_INPUT_SHIFT`
equals the Airbender public input and `isVerified(publicInput)`. A record is not tied to a chain: it proves the batch
transition `publicInput` commits to, for whichever chain has that transition.

The EraVM guest proves `keccak256(prevBatch.airbenderCommitment || batch.airbenderCommitment)` as its public input, and
`Executor` passes the same value shifted by `PUBLIC_INPUT_SHIFT` as the Airbender public input.

## Submitting a proof

1. The prover's L1 sender calls `GkrWhirVerifier` directly, with the raw proof as calldata (no selector), not through
   the `ValidatorTimelock`. It finds it as `getVerifier().AIRBENDER_VERIFIER().GKR_WHIR_VERIFIER()`. A rejected proof,
   or one under a chain hash the adapter does not accept, reverts and records nothing. Anyone can send a proof; only a
   valid one is recorded.
2. `proveBatchesSharedBridge`, through the `ValidatorTimelock` as for every proof system, carries `[ERA_MULTI_PROOF_TYPE, boojumProof (24 words), publicInput (1 word)]` with
   `ERA_MULTI_PROOF_TYPE = 10`. `publicInput` is `keccak256(prevBatch.airbenderCommitment || batch.airbenderCommitment)`,
   unshifted, which the adapter's `MarkedVerified(publicInput, chainHash)` event also reports.

It takes two transactions so that the `view` `verify` path needs no raw call to `GkrWhirVerifier`, and the ~110 KB
proof is copied once instead of through `Executor` and both verifiers. The server
must wait for the first transaction to land before sending `proveBatches`, and resend both if the first one is dropped
or reorged out. A record does not expire; it only ever proves the batch transition it commits to.

`ERA_MULTI_PROOF_TYPE` moved from 4 to 10, so a v0.34.1 proof (44-word Airbender v2 section) fails on its type, and the
type does not overlap with ZKsync OS's 6–9.

`verificationKeyHash(2)` returns the adapter's `verificationKeyHash()`.

## Aggregated proofs

An aggregator program proves several batch proofs at once. It verifies each inner proof, requires its chain hash to be
one of `CHAIN_HASH_0..2` and its recursion chain state to be one L1 settles, and proves
`keccak256(pi_1 || … || pi_n)` over their public inputs, `n >= 1` (`AIRBENDER_V3_MIN_AGGREGATED_BATCHES`). Each `pi_i`
is the 32-byte statement a single-batch proof of that batch would prove,
`keccak256(prevBatch.airbenderCommitment || batch.airbenderCommitment)`. `GkrWhirVerifier` verifies the aggregated
proof like any other; its chain hash is one of `AGGREGATED_CHAIN_HASH_0..2`, the aggregator's chains with zero, one, or
two or more unrolled recursion layers.

1. The prover sends the aggregated proof to `GkrWhirVerifier` directly, as for a single-batch proof. Its report to
   `markVerified` records `publicInput` as a verified aggregate and emits `MarkedVerifiedAggregate`;
   `isAggregateVerified(publicInput)` reads it. It records no batch yet.
2. Anyone calls the adapter's `recordAggregatedBatches(batchPublicInputs)`. It reverts with `TooFewAggregatedBatches`
   for an empty list and with `AggregateNotVerified` unless `keccak256(abi.encodePacked(batchPublicInputs))` is
   a verified aggregate, then records each input as `markVerified` records a single-batch proof's, and emits
   `MarkedVerifiedAggregatedBatches(aggregatePublicInput, count)`. It needs no permission: it only records statements
   the aggregated proof proved.
3. `proveBatchesSharedBridge` proves each of those batches as before, one per call, with its `pi_i` as the Airbender
   word.

The proof goes to `GkrWhirVerifier` directly, so it is copied once, and the second transaction carries only the batch
public inputs. `proveBatches`, `EraMultiProofVerifier`, `Executor` and the proof layout stay as they are. Records only
accumulate, so Boojum's one batch per `proveBatches` and the Airbender aggregates need not line up: aggregates may
overlap each other and single-batch proofs. The server must wait for each transaction to land before sending the next,
and resend from the first dropped or reorged-out one.

A single batch may also go through the aggregator (`n = 1`), for example to keep one settlement path. Its aggregate
`keccak256(pi_1)` cannot pass for a single-batch statement or the reverse: verified aggregates are kept apart from
batch public inputs, and only a proof under one of `AGGREGATED_CHAIN_HASH_0..2` records one.

### Gas

Forge's count of each call as a transaction (21,000, calldata and execution), with cold accounts and slots
(`EraAirbenderV3VerifierAggregatedTest`, `EraAirbenderV3VerifierTest`). The aggregator's proof does not exist yet;
upstream's rc.1 single-batch proof (109,268 bytes) stands in for it.

| Transaction                                             | Gas                                        |
| ------------------------------------------------------- | ------------------------------------------ |
| 1: the proof to `GkrWhirVerifier`, recorded for a batch | 5,334,692                                  |
| 1: the same proof, recorded as an aggregate             | 5,341,778                                  |
| 2: `recordAggregatedBatches`, 1 / 2 / 10 / 100 batches  | 48,572 / 71,416 / 254,168 / 2,310,053      |
| 2: each further batch                                   | ~22,840 (a cold SSTORE, 32 calldata bytes) |

Recording an aggregate costs what recording a batch does: one slot and one event. The ~7k difference is the test
adapter reading its aggregated chain hashes from storage; the production adapter's are constants. So `n` batches cost
one aggregated proof plus ~25k and ~22.8k per batch, against `n` single-batch proofs.

## Accepted chain hashes

The chain hash commits to the proven EraVM program and every recursion program above it. A batch takes zero, one, or
two or more unrolled recursion layers, so a proof carries one of three chains: `CHAIN_HASH_0`, `_1`, `_2`. They are
constants of `EraAirbenderV3Verifier`, currently those of `eravm-airbender-verifier-v31.7.0-alpha.3` with the
zero-knowledge compression exit; a zero hash accepts nothing. The aggregator program's three chains are
`AGGREGATED_CHAIN_HASH_0..2`, currently those of an aggregator built for `eravm-airbender-verifier-v31.7.0-alpha.3`'s
chains with the zero-knowledge compression exit, not released yet: its provenance in the data file must be re-pointed
to the release that ships it. The two sets must be disjoint: a hash in the first
records a batch's public input, one in the second a verified aggregate. A new set of hashes needs a new adapter, whose
records and verified aggregates start empty.

`verificationKeyHash()` is computed once by the constructor from deployment-independent inputs:

```solidity
keccak256(
  abi.encodePacked(
    keccak256(creationCode),
    setupRuntimeHash,
    finalPc,
    CHAIN_HASH_0,
    CHAIN_HASH_1,
    CHAIN_HASH_2,
    AGGREGATED_CHAIN_HASH_0,
    AGGREGATED_CHAIN_HASH_1,
    AGGREGATED_CHAIN_HASH_2
  )
)
```

`finalPc` is 4 big-endian bytes, so the preimage is 260 bytes. It does not commit to `GkrWhirVerifier`'s code hash,
whose immutables hold deployment-specific addresses.

### Updating the chain hashes

The adapter imports them from `EraAirbenderV3ChainHashes.sol`, generated from
`tools/verifier-gen/data/EraAirbenderV3_chain_hashes.json`:

1. Compute them with zksync-airbender's `cli l1-chain-hashes --soundness-mode ethproofs-soundcalc` on the release's
   `app.bin`/`app.text`, adding `--zk-compression-exit` when its proofs use the zero-knowledge exit. Recursion paths
   `0`, `1` and `2+` are `CHAIN_HASH_0`, `_1`, `_2`. They must equal the release's `l1_chain_hashes.json`.
2. Write them into the data file with their provenance: the eravm-airbender-verifier release tag, the program's sha256,
   the zksync-airbender commit, the soundness mode and whether `--zk-compression-exit` was used. The generator rejects a
   non-zero hash without complete provenance.
3. Regenerate from `tools/verifier-gen/`:

   ```bash
   cargo run --bin zksync_verifier_contract_generator --release -- --variant era-airbender-v3 \
     --era_airbender_v3_output_path ../../l1-contracts/contracts/state-transition/verifiers/EraAirbenderV3ChainHashes.sol
   ```

The aggregated chain hashes are filled the same way, in the data file's `aggregated_chain_hashes` and
`aggregated_provenance`: `l1-chain-hashes` on the aggregator program's `app.bin`/`app.text` (recursion paths `0`, `1`,
`2+` are `AGGREGATED_CHAIN_HASH_0`, `_1`, `_2`), with the aggregator's own provenance. The aggregator must be built for
the `CHAIN_HASH_0..2` of the same file. Filling them is a data change: edit the data file and regenerate; the tests
read the hashes from the adapter. The generator checks each set and its provenance separately and rejects a non-zero
hash that is in both sets.

CI (`check-verifier-generator-l1`) regenerates the file and diffs it against the committed one.

## Deployment

`DeployCTM` (with `airbender_verifier = true`) deploys, through the deterministic CREATE2 factory: the setup data
contract, the adapter (which deploys `GkrWhirVerifier`), then
`EraMultiProofVerifier` over `EraVerifierFflonk` and the adapter. The CTM output's `state_transition` table records them as `airbender_verifier_addr` (the adapter),
`gkr_whir_verifier_addr` and `gkr_whir_verifier_setup_data_addr`.

Gateway's CTM deployer deploys no Airbender verifier: its `EraMultiProofVerifier` has a zero Airbender verifier and
requires Boojum only.

## Provenance

`l1-contracts/contracts/vendor/airbender-v3/` holds upstream's files from zksync-airbender v0.7.0-rc.1 (`b18faac88d`),
unmodified: `verifier.json` and `setup.json` from
`verifier_evm/generated_contracts/ethproofs_soundcalc/merged/`, and `src/IVerificationRegistry.sol` from there.
`yarn check-airbender-v3-verifier` (CI job `check-airbender-v3-verifier`) checks them against upstream at that commit
and rebuilds `GkrWhirVerifier.sol` with the recorded settings: the result must equal the imported creation code and
runtime. `AIRBENDER_DIR` points it at a local zksync-airbender clone.

### Updating the verifier

1. Copy the three files from the new commit, set `UPSTREAM_COMMIT` in `l1-contracts/scripts/check-airbender-v3-verifier.ts`
   and run it.
2. Re-pin `EraAirbenderV3VerifierTest` (creation code and zeroed-runtime keccak256, runtime length, immutable offsets
   from `immutable_references`, setup init code and runtime hashes, final PC) and `AirbenderV3Pins::VENDORED` in
   `protocol-ops/src/commands/ecosystem/airbender_v3.rs`.
3. Replace the fixture in `l1-contracts/test/foundry/l1/integration/fixtures/airbender-v3/` with the commit's
   `verifier_evm/debug_data/ethproofs_soundcalc/single_tx_calldata.hex`, and set `FIXTURE_PUBLIC_INPUT` and
   `FIXTURE_CHAIN_HASH` from its `verified_mark.hex`.

## Review

`GkrWhirVerifier` and the setup data contract are not in `AllContractsHashes.json`. `EraAirbenderV3VerifierTest` pins
the imported artifacts and verifies upstream's proof fixture with the deployed verifier. protocol-ops' built-in
forge-script checks accept a deployment of the vendored setup data contract, hold an `EraAirbenderV3Verifier`'s
constructor arguments to the pinned creation code, setup runtime hash and final PC and to the output's
`gkr_whir_verifier_setup_data_addr`, and require `gkr_whir_verifier_addr` to be where
the adapter deploys `GkrWhirVerifier`.

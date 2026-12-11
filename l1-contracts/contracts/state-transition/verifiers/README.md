# ZKsync OS multi-proof verifiers

`MultiProofVerifier` requires Airbender and Airbender v3 proofs, and a ZiSK
proof as well when the chain's switch enables ZiSK: type 6 without ZiSK, type
7 with it. While its owner, CTM governance, sets `airbenderV2Optional`, a chain
may opt out of Airbender v2 and prove with type 8 (Airbender v3 alone) or type 9
(Airbender v3 and ZiSK), still accepting type 6 or 7. Its sub-verifiers are
immutable; `airbenderV2Optional` is its one mutable value. See
[proof-mode discovery and switch semantics](../../../../docs/multi-proof-verification.md). `ZiskVerifier`
is its range verifier: it pins three values, RECONSTRUCTS the 576-byte ZiSK
public values on-chain from those pins and the batch public inputs (the
self-contained seed-0 chain), and delegates the SNARK check to ZiSK's own
pilfflonk verifier, `PilfflonkVerifier`, through `IZiskSnarkVerifier`. The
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

The pins come from the move of the ZiSK lane to ZiSK
[v1.4.0-alpha](https://github.com/0xPolygonHermez/zisk/releases/tag/v1.4.0-alpha)
in [zksync-os-zisk#66](https://github.com/matter-labs/zksync-os-zisk/pull/66),
the ZKsync OS 0.6.0 guest on zksync-os-revm v0.4.0. That PR records both
reproducible ELF hashes, both program VKs and the vadcop-final root. The
combined verification-key hash is
`0x38afdbde9dffe0a1ef942e7214d59700b47319d225d4558bb6f166ef09a31dd7`.

The real-proof fixtures come from
[fixture-session run 41671348755](https://github.com/matter-labs/zksync-os-zisk/actions/runs/41671348755),
which reproduced both guest ELFs, proved four deterministic batches on the
pins, compared their commitments with native execution, and produced the
aggregated binding digest
`0x5afe2e89a27ddd841b343cff7fb3a9f3c0dc18b0d6bc7d685fbfa55af59c9bd0`.

## The SNARK verifier

`PilfflonkVerifier.sol` is ZiSK's generated verifier for the release's
Poseidon1 pilfflonk verification key (digest
`0xe8f7e04ba2ff5bedda661368eb890d4b70fa8c139cac772ef42cb30cac2f454b`). It is
upstream's `zisk-contracts/poseidon1/PilfflonkVerifier.sol` at ZiSK
v1.4.0-alpha (commit `64a1f1664184e76053686745d50c6b9aaa51b034`), copied
unmodified (sha256
`13a14c51355acc520ace141112bb6b97b42f8e6db6490a2f85173bfdce85646a`). Upstream
licenses it MIT OR Apache-2.0. The file carries only the SPDX line and our root
`LICENSE-MIT` is Matter Labs' own, so ZiSK's MIT notice ships next to it as
`PilfflonkVerifier.LICENSE-MIT`; refresh both from the same upstream commit on a
rotation. Keep it byte-identical to upstream, so a review
of a key rotation is a diff of two upstream files, and so lint and formatting
skip it.

`verifyProof(bytes32[69], uint256[1])` takes the 2,208-byte proof as 69
big-endian words and the circuit's single public signal. It compiles to
9,767 bytes of runtime code.

The SNARK verifier changes only with the release's pilfflonk key. Guest program
changes rotate the three pins of `ZiskVerifier` and leave the SNARK verifier as
it is, so one deployed `PilfflonkVerifier` serves every `ZiskVerifier` of the
same ZiSK release.

## Generating the range verifier

From `tools/verifier-gen/`, regenerate our wrapper after updating the guest VKs:

```bash
cargo run -- --variant zisk \
  --zisk_vk_path data/ZiSK_vk.json \
  --zisk_output_path ../../l1-contracts/contracts/state-transition/verifiers/ZiskVerifier.sol
```

This command only generates `ZiskVerifier`.

## Deploying and wiring

`DeployCTM`, and every CTM upgrade through it, deploys `PilfflonkVerifier`,
then `ZiskVerifier` over it, and wires `ZiskVerifier` into
`MultiProofVerifier`. The output records both, as `zisk_snark_verifier_addr`
and `zisk_verifier_addr`.

An operator may instead supply a range verifier of their own through
`zisk_range_verifier_addr`. Deployment rejects an address without code, and it
then deploys neither `PilfflonkVerifier` nor `ZiskVerifier`.

## The Airbender side

The same deploy also deploys `ZKsyncOSVerifier` and wires it as the Airbender
inner verifier of `MultiProofVerifier`, owned by CTM governance with
`airbenderV2Optional` off unless the config sets `airbender_v2_optional`. That verifier holds the PLONK
sub-verifier, and both multi-proof wrappers expose `PLONK_VERIFIER()` through
it, so the deployment and upgrade tooling reads a single sub-verifier.

`ZKsyncOSVerifier` parses its own header, so the Airbender sub-proof at
`proof[3 .. 3+N]` is the envelope that verifier expects: `proof[3]` is
`ZKSYNC_OS_PLONK_VERIFICATION_TYPE`, `proof[4]` is zero, and
`proof[5 .. 3+N]` are the Airbender Plonk proof words. `proof[4]` is the
carried-hash slot, which `ZKsyncOSVerifier.computeZKsyncOSHash` requires to be
zero.

## The Airbender v3 side

The same deploy deploys the setup data contract from the imported `setup.json`,
then `ZKsyncOSAirbenderV3Verifier`, which deploys the imported `GkrWhirVerifier`
over the setup data contract with itself as the verifier's registry, then a
second ZKsync OS verifier of the same lane with that adapter as its PLONK
sub-verifier, and wires the last one as `MultiProofVerifier.AIRBENDER_V3_VERIFIER`
([docs/airbender-v3-verifier.md](../../../../docs/airbender-v3-verifier.md)).
The output records the four as `gkr_whir_verifier_setup_data_addr`,
`airbender_v3_adapter_addr`, `gkr_whir_verifier_addr` and
`airbender_v3_verifier_addr`.

The Airbender v3 sub-proof follows the ZiSK one (types 7 and 9), the Airbender
one (type 6) or the two header words (type 8), and runs to the end of the
proof. Like the Airbender sub-proof, it is
the envelope its ZKsync OS verifier expects, with the adapter's `[publicInput]`
as the proof words: the public input a direct `GkrWhirVerifier` call recorded
in the adapter beforehand, see
[docs/airbender-v3-verifier.md](../../../../docs/airbender-v3-verifier.md).

The adapter's `markVerified` records a public input only under one of six
recursion chain hashes, and reverts otherwise:
`SINGLE_BATCH_CHAIN_HASH_0`, `_1` and `_2` for a single-batch proof whose batch
took zero, one, or two or more unrolled recursion layers, and
`AGGREGATED_CHAIN_HASH_0`, `_1` and `_2` for an aggregated proof whose
aggregator proof took zero, one, or two or more. Each release fills them from
zksync-airbender's
`cli l1-chain-hashes --soundness-mode ethproofs-soundcalc --zk-compression-exit`
on its ZKsync OS and aggregator programs, so only proofs made with the ZK
compression exit are accepted; until then they are zero, and a zero hash
accepts nothing. They live in `tools/verifier-gen/data/AirbenderV3_chain_hashes.json`
with their provenance, and `tools/verifier-gen` (`--variant airbender-v3`)
generates `ZKsyncOSAirbenderV3ChainHashes.sol` from it, which the adapter
imports. CI checks that the committed file matches the data file, not that the
hashes match the programs, see
[Updating the chain hashes](../../../../docs/airbender-v3-verifier.md#updating-the-chain-hashes).

The adapter's `verificationKeyHash()` is `keccak256` over the creation code's
keccak256, the setup runtime hash, the final PC and the six chain hashes, so it
is the same on every network; see
[Accepted chain hashes](../../../../docs/airbender-v3-verifier.md#accepted-chain-hashes).

`GkrWhirVerifier` is not compiled here. zksync-airbender generates it and
publishes its build next to it. `contracts/vendor/airbender-v3/` holds
upstream's files, taken unmodified at the pinned release, zksync-airbender
`v0.7.0-rc.1` (commit `b18faac88`):

- `verifier.json`, imported from the build in
  `verifier_evm/generated_contracts/ethproofs_soundcalc/merged/`: the
  verifier's creation code (no constructor arguments), its runtime with the
  immutables zeroed, the compiler settings (solc 0.8.38, Osaka, via-IR, one
  optimizer run, no metadata) and the sha256 of its source and of `setup.json`;
- `setup.json`, imported from the same build: the setup data contract's init
  code, its runtime hash and the wrap program's final PC, which the adapter
  passes to `GkrWhirVerifier`'s constructor next to itself, as the registry,
  and the setup data contract;
- `IVerificationRegistry.sol`, vendored: the registry interface
  `ZKsyncOSAirbenderV3Verifier` implements.

`DeployCTM` reads the two JSON files.
`scripts/check-airbender-v3-verifier.ts` (run by CI) checks that the three
files are upstream's at the tag it records and that upstream's source there
compiles to that creation code and runtime with the recorded settings, see
[docs/airbender-v3-verifier.md](../../../../docs/airbender-v3-verifier.md).
Lint and formatting skip them. Only the Ethproofs soundness mode is integrated.
To update them, see
[Updating the verifier](../../../../docs/airbender-v3-verifier.md#updating-the-verifier).

## Tests

`ZiskVerifierRealProofTest` drives a real aggregated cargo-zisk proof through
`ZiskVerifier.verify` over the vendored `PilfflonkVerifier`, so it exercises the
on-chain reconstruction and the real pairing together. It also checks a real
per-batch proof against its own signal, and that a tampered proof, public value
or range is rejected. It runs in every `yarn test:foundry`.

`MultiProofRangeVectorTest` pins the same aggregation vector against a
signal stand-in, which lets it assert the exact reconstructed signal and
reject near-misses. The remaining multi-proof tests use mocks.

These suites live in `test/foundry/l1/unit/concrete/Verifier/`, the path the
`test:foundry` script runs.

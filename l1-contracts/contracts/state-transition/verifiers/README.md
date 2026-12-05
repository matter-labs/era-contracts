# ZKsync OS multi-proof verifiers

`MultiProofVerifier` selects between Airbender-only (type 2) and combined
Airbender + ZiSK (type 5) proofs according to the chain's switch. See
[proof-mode discovery and switch semantics](../../../../protocol-docs/multi-proof-verification.md). `ZiskVerifier`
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

The current pins and real-proof fixtures use the `zksync-os-zisk` 0.0.11
release pins with ZiSK
[v1.4.0-alpha](https://github.com/0xPolygonHermez/zisk/releases/tag/v1.4.0-alpha).
[Fixture-session run 45818119218](https://github.com/matter-labs/zksync-os-zisk/actions/runs/45818119218)
reproduced the guest ELFs, proved four deterministic batches, and checked their
commitments against native execution. The combined verification-key hash is
`0xdb14dd4e90244a5924f1cb2c59149dfcf945939f10440c85880b73dcf0473c36`.
The aggregated binding digest is
`0xb1449f75ebc58ce20243dd3774c8f1a617b4e06df533c7e74c2e8cedc7bfb0b0`.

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

The package verifier follows `ZiskVerifier.SNARK_VERIFIER()` to the vendored
`PilfflonkVerifier` and checks its code against the reviewed build.

## Generating the range verifier

From `tools/verifier-gen/`, regenerate our wrapper after updating the guest VKs:

```bash
cargo run -- --variant zisk \
  --zisk_vk_path data/ZiSK_vk.json \
  --zisk_output_path ../../l1-contracts/contracts/state-transition/verifiers/ZiskVerifier.sol
```

This command only generates `ZiskVerifier`.

## Deploying and wiring

Fresh CTM deployments and CTM upgrades that deploy a new verifier tree use
`PilfflonkVerifier` as the default backend for `ZiskVerifier` and wire
`ZiskVerifier` into `MultiProofVerifier`. The output records the ZiSK
addresses as `zisk_snark_verifier_addr` and `zisk_verifier_addr`. When an
upgrade reuses the existing tree, introspection supplies its top-level address
as `verifier_addr`.

An operator may instead supply a range verifier of their own through
`zisk_range_verifier_addr`. Deployment rejects an address without code, and it
then deploys neither `PilfflonkVerifier` nor `ZiskVerifier`.

## The Airbender side

The same deploy also deploys `ZKsyncOSVerifier` and wires it as the Airbender
inner verifier of `MultiProofVerifier`. That verifier holds the PLONK
sub-verifier, and both multi-proof wrappers expose `PLONK_VERIFIER()` through
it, so the deployment and upgrade tooling reads a single sub-verifier.

`ZKsyncOSVerifier` parses its own header, so the Airbender sub-proof at
`proof[3 .. 3+N]` is the envelope that verifier expects: `proof[3]` is
`ZKSYNC_OS_PLONK_VERIFICATION_TYPE`, `proof[4]` is zero, and
`proof[5 .. 3+N]` are the Airbender Plonk proof words. `proof[4]` is the
carried-hash slot, which `ZKsyncOSVerifier.computeZKsyncOSHash` requires to be
zero.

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

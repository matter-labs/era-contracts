# Airbender v3 verifier

The multi-proof verifier requires an Airbender v3 (GKR + WHIR) proof next to the Airbender proof,
whatever the chain's ZiSK switch ({docs/multi-proof-verification.md}). The proof L1 receives is the
"L1 wrap" of the last recursion layer, checked by `GkrWhirVerifier`, a contract that zksync-airbender
generates (`verifier_evm`) and this repository vendors unmodified, together with the setup data
contract it reads.

## Contracts

- `GkrWhirVerifier` (`l1-contracts/contracts-vendored/airbender-v3/`) keeps the compiler settings it
  is generated with (Foundry profile `airbender-v3-verifier`: solc 0.8.38, osaka, via-IR, one
  optimizer run). It takes the raw proof as calldata, without an ABI selector, and returns
  `(publicInput, chainHash)`: the proven registers x10..x17 and x18..x25, each a little-endian u32.
  It does not check which program the recursion proved. Its constructor keeps four values as
  immutables: the registry, the setup data contract, that contract's runtime hash and the wrap
  program's final PC. It checks the setup data contract's code hash at construction and on every
  proof, so it accepts proofs of that program only.
- The setup data contract holds the wrap program's setup (a STOP byte, the setup frontier, the setup
  cap image and the GKR term table), which `GkrWhirVerifier` reads with EXTCODECOPY. It is not
  Solidity: its init code is `contract.initcode` of the vendored `setup.json`
  (`l1-contracts/contracts-vendored/airbender-v3/`), which also records its runtime hash and the
  final PC.
- `ZKsyncOSAirbenderV3Registry` is the registry `GkrWhirVerifier` is built with. `GkrWhirVerifier`
  reports every statement it accepts with `markVerified(publicInput, auxInput)` before returning it,
  and the registry records it under `keccak256(abi.encode(msg.sender, publicInput, auxInput))`, as
  zksync-airbender's `TestRegistry` does. The registry has no owner and no list of verifiers: anyone
  may record a statement, and a record counts only for a reader that trusts its reporter.
- `ZKsyncOSAirbenderV3Verifier` sits in the `PLONK_VERIFIER` slot (the name predates v3) of a second
  `ZKsyncOSVerifier`, `MultiProofVerifier.AIRBENDER_V3_VERIFIER`, so it receives the batch-range
  input that verifier folds (`ZKsyncOSVerifier.computeZKsyncOSHash`), as the Airbender PLONK
  verifier does. Its proof words are exactly `[publicInput, chainHash]`. It accepts them when
  `publicInput` shifted right by `PUBLIC_INPUT_SHIFT` equals the folded input, `chainHash` is one of
  four accepted values (never zero), and the registry holds a record of `(publicInput, chainHash)`
  by its `GKR_WHIR_VERIFIER`. It does not call `GkrWhirVerifier`.

`DeployCTM` deploys the registry, the setup data contract, `GkrWhirVerifier` over both and the values
from `setup.json`, the adapter over `GkrWhirVerifier` and the registry, and the adapter's
`ZKsyncOSVerifier`, each through the deterministic CREATE2 factory under the run's salt.

## Submitting a proof

An Airbender v3 proof settles in two transactions:

1. The prover's L1 sender calls `GkrWhirVerifier` directly, with the raw proof as calldata (no ABI
   selector). The verifier checks the proof and records its statement in the registry; a rejected
   proof reverts and records nothing. The verifier writes to the registry, so it cannot run inside a
   `view` call: the proof needs a transaction of its own.
2. `proveBatches` carries the statement, not the proof: the Airbender v3 section of the multi-proof
   is `[ZKSYNC_OS_PLONK_VERIFICATION_TYPE, 0, publicInput, chainHash]`, the last two words exactly
   what the verifier returned. `MultiProofVerifier` hands it to the Airbender v3 `ZKsyncOSVerifier`
   and the adapter checks the record.

So the ~110 KB proof is copied once, into the verifier's own calldata, instead of through
`Executor`, `MultiProofVerifier`, `ZKsyncOSVerifier` and the adapter. The server must send the first
transaction and wait for it to land before it sends `proveBatches`, and send both again if the first
one is dropped or reorged out. A record does not expire: a statement recorded once can be proven
again, which only ever proves the batch range that statement commits to.

Each runtime fits EIP-170's 24,576 bytes, so all of them deploy on Osaka: `GkrWhirVerifier` is
20,235 bytes and the setup data contract 16,666 bytes (`ZKsyncOSAirbenderV3VerifierTest` checks
both).

## Accepted chain hashes

The chain hash commits to the proven ZKsync OS program and every recursion program above it. A batch
takes zero, one, or at least two unrolled recursion layers depending on its size, so a single-batch
proof carries one of three chains. A multi-batch proof — zksync-airbender's aggregation layer over
several single-batch proofs — carries one chain, which commits to the three accepted single-batch
chains and to the aggregation program; its public input is
`keccak256(abi.encodePacked(batchCommitments))`, the same fold `computeZKsyncOSHash` applies to a
range. A single-batch proof cannot match a range fold, nor the reverse, without a keccak collision.

The four values are constants of `ZKsyncOSAirbenderV3Verifier` and change with every ZKsync OS
program: compute them with zksync-airbender's `cli l1-chain-hashes --soundness-mode
ethproofs-soundcalc` on the release's program, then ship a new verifier. `verificationKeyHash()`
commits to the `GkrWhirVerifier` code hash, which covers its immutables (the registry and setup data
contract addresses, the setup runtime hash and the final PC), to the registry the adapter reads, and
to the four values.
`MultiProofVerifier.verificationKeyHash()` reports the Airbender verifier's key hash only.

## Review

`GkrWhirVerifier` and the setup data contract are built outside `l1-contracts/out` and
`AllContractsHashes.json`. `ZKsyncOSAirbenderV3VerifierTest` pins the keccak256 of the verifier's
creation code and of its runtime with the immutables zeroed, the runtime's length, the setup data
contract's init code and runtime hashes and the final PC, so a change to a vendored source or to the
`airbender-v3-verifier` profile fails the suite until it is re-pinned. It also checks that the
immutables hold the constructor arguments in declaration order.

`protocol-ops`' upgrade verification holds the registry, the adapter (over the recorded
`gkr_whir_verifier_addr` and the registry) and the adapter's `ZKsyncOSVerifier` to their CREATE2
deployments, and
`MultiProofVerifier` to all three of its sub-verifiers. It recognizes no CREATE2 deployment as
`GkrWhirVerifier` or as the setup data contract, so it does not check those two.

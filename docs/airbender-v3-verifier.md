# Airbender v3 verifier

The multi-proof verifier requires an Airbender v3 (GKR + WHIR) proof next to the Airbender proof,
whatever the chain's ZiSK switch ({docs/multi-proof-verification.md}). The proof L1 receives is the
"L1 wrap" of the last recursion layer, checked by `GkrWhirVerifier`, a contract that zksync-airbender
generates (`verifier_evm`) and this repository vendors unmodified, together with the setup data
contract it reads.

## Contracts

- `GkrWhirVerifier` (`l1-contracts/contracts/state-transition/verifiers/GkrWhirVerifier.sol`, from
  zksync-airbender#612 at `84e1ec28d`) is built by the default Foundry profile through a compiler
  profile restricted to that file: via-IR, one optimizer run and no metadata hash, as upstream
  builds it, on the repository's solc 0.8.28 and Prague target instead of upstream's 0.8.38 and
  Osaka. Its runtime is upstream's byte for byte, plus a 13-byte metadata trailer. It takes the raw proof as calldata, without an ABI selector, and returns
  `(publicInput, chainHash)`: the proven registers x10..x17 and x18..x25, each a little-endian u32.
  It does not check which program the recursion proved. Its constructor keeps four values as
  immutables: the registry, the setup data contract, that contract's runtime hash and the wrap
  program's final PC. It checks the setup data contract's code hash at construction and on every
  proof, so it accepts proofs of that program only. It reports every statement it accepts to its
  registry with `markVerified(publicInput, auxInput)` before returning it.
- The setup data contract holds the wrap program's setup (a STOP byte, the setup frontier, the setup
  cap image and the GKR term table), which `GkrWhirVerifier` reads with EXTCODECOPY. It is not
  Solidity: its init code is `contract.initcode` of upstream's `setup.json`, vendored next to the
  verifier as `GkrWhirVerifier.setup.json`, which also records its runtime hash and the final PC.
- `ZKsyncOSAirbenderV3Verifier` (the adapter) is `GkrWhirVerifier`'s registry. Its constructor takes
  the verifier's creation code, the setup data contract, the setup runtime hash and the final PC,
  and deploys `GkrWhirVerifier` itself with CREATE2 (zero salt) with the adapter as the registry, so
  neither needs the other's address in advance; `GKR_WHIR_VERIFIER` is that deployment. Its
  `markVerified` accepts reports from `GKR_WHIR_VERIFIER` only and records the statement.
- The adapter also sits in the `PLONK_VERIFIER` slot (the name predates v3) of a second
  `ZKsyncOSVerifier`, `MultiProofVerifier.AIRBENDER_V3_VERIFIER`, so it receives the batch-range
  input that verifier folds (`ZKsyncOSVerifier.computeZKsyncOSHash`), as the Airbender PLONK
  verifier does. Its proof words are exactly `[publicInput, chainHash]`. It accepts them when
  `publicInput` shifted right by `PUBLIC_INPUT_SHIFT` equals the folded input, `chainHash` is one of
  four accepted values (never zero), and it holds a record of `(publicInput, chainHash)`. It does
  not call `GkrWhirVerifier`.

`DeployCTM` deploys the setup data contract, the adapter (with the creation code of the vendored
artifact and the values from `GkrWhirVerifier.setup.json`), which deploys `GkrWhirVerifier`, and the adapter's
`ZKsyncOSVerifier`, each through the deterministic CREATE2 factory under the run's salt. It records
`GKR_WHIR_VERIFIER` as `gkr_whir_verifier_addr`.

Each runtime fits EIP-170's 24,576 bytes, so all of them deploy on Osaka: `GkrWhirVerifier` is
20,248 bytes and the setup data contract 16,666 bytes. The adapter's init code carries the
verifier's creation code and stays within EIP-3860's 49,152 bytes (`ZKsyncOSAirbenderV3VerifierTest`
checks all three).

## Submitting a proof

An Airbender v3 proof settles in two transactions:

1. The prover's L1 sender calls `GkrWhirVerifier` directly, with the raw proof as calldata (no ABI
   selector). The verifier checks the proof and records its statement in the adapter; a rejected
   proof reverts and records nothing. The verifier writes to the adapter, so it cannot run inside a
   `view` call: the proof needs a transaction of its own.
2. `proveBatches` carries the statement, not the proof: the Airbender v3 section of the multi-proof
   is `[ZKSYNC_OS_PLONK_VERIFICATION_TYPE, 0, publicInput, chainHash]`, the last two words exactly
   what the verifier returned. `MultiProofVerifier` hands it to the Airbender v3 `ZKsyncOSVerifier`
   and the adapter checks its own record.

So the ~110 KB proof is copied once, into the verifier's own calldata, instead of through
`Executor`, `MultiProofVerifier`, `ZKsyncOSVerifier` and the adapter. The server must send the first
transaction and wait for it to land before it sends `proveBatches`, and send both again if the first
one is dropped or reorged out. A record does not expire: a statement recorded once can be proven
again, which only ever proves the batch range that statement commits to.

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
commits to the `GkrWhirVerifier` code hash, which covers its immutables (the adapter as its registry,
the setup data contract, the setup runtime hash and the final PC), and to the four values.
`MultiProofVerifier.verificationKeyHash()` reports the Airbender verifier's key hash only.

## Review

`GkrWhirVerifier` is built into `l1-contracts/out` with the other L1 contracts; the setup data
contract is not Solidity, so it is outside `l1-contracts/out` and `AllContractsHashes.json`.
`ZKsyncOSAirbenderV3VerifierTest` pins the keccak256 of the verifier's
creation code and of its runtime with the immutables zeroed, the runtime's length, the setup data
contract's init code and runtime hashes and the final PC, so a change to a vendored source or to the
verifier's compiler settings (`foundry.toml`'s `airbender-v3-verifier` compiler profile) fails the
suite until it is re-pinned. The runtime pin is upstream's: the test strips the metadata trailer
before hashing. The test also verifies upstream's real proof fixture with this build. It also checks that the
immutables hold the constructor arguments in declaration order.

`protocol-ops`' upgrade verification decodes the adapter's recorded constructor arguments: the
creation code must hash to the pinned one, the setup data contract must be the recorded one, the setup
runtime hash and the final PC must be the pinned ones, and `gkr_whir_verifier_addr` must be the
address the adapter deploys that code at. It holds the adapter's `ZKsyncOSVerifier` to its CREATE2
deployment and `MultiProofVerifier` to all three of its sub-verifiers. The setup data contract is not
in `AllContractsHashes.json`, so its deployment is not recognized; the verifier's constructor holds
its code to the pinned runtime hash.

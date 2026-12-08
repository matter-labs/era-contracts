# Airbender v3 verifier

ZKsync OS proofs settle on L1 as Airbender v3 (GKR + WHIR) proofs. The proof L1 receives is the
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
  reports every statement it accepts with `markVerified` before returning it. The adapter below
  checks the returned statement itself and reaches `GkrWhirVerifier` from the `view` function
  `IVerifier.verify`, so the report runs under STATICCALL: the registry keeps no state and accepts
  every report. A registry that writes state would fail every proof.
- `ZKsyncOSAirbenderV3Verifier` sits in `ZKsyncOSVerifier`'s `PLONK_VERIFIER` slot (the name
  predates v3). It accepts a proof when `GkrWhirVerifier` accepts it, the reported public input
  shifted right by `PUBLIC_INPUT_SHIFT` equals the folded batch-range input
  (`ZKsyncOSVerifier.computeZKsyncOSHash`), and the chain hash is one of four accepted values.

`DeployCTM.deployVerifiers` deploys the registry, the setup data contract, `GkrWhirVerifier` over
both and the values from `setup.json`, and then the adapter, each through the deterministic CREATE2
factory under the run's salt.

Each runtime fits EIP-170's 24,576 bytes, so all four deploy on Osaka: `GkrWhirVerifier` is 20,235
bytes and the setup data contract 16,666 bytes (`ZKsyncOSAirbenderV3VerifierTest` checks both).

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
commits to the `GkrWhirVerifier` code hash, which covers its immutables (so the setup runtime hash
and the final PC), and to the four values.

## Review

`tools/verifier-gen/data/airbender_v3_gkr_whir_verifier.toml` pins the vendored sources by sha256,
the `GkrWhirVerifier` creation code and its runtime with the immutables zeroed, the setup data
contract's init code and runtime, and the final PC. `GkrWhirVerifier` and the setup data contract are
built outside `l1-contracts/out` and `AllContractsHashes.json`, so the deployer-plan check admits a
deployment of either only when its init code is the pinned creation code followed by the recorded
constructor arguments (none for the setup data contract). `protocol-ops`
judges a deployed `GkrWhirVerifier` by its runtime with the immutables zeroed, then holds each
immutable: the registry must run the reviewed `ZKsyncOSAirbenderV3Registry`, the setup data contract
must run the pinned setup runtime, and the setup runtime hash and the final PC must be the pinned
values.

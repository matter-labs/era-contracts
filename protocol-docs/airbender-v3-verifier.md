# Airbender v3 verifier

ZKsync OS proofs settle on L1 as Airbender v3 (GKR + WHIR) proofs. The proof L1 receives is the
"L1 wrap" of the last recursion layer, checked by `GkrWhirVerifier`, a contract that zksync-airbender
generates (`verifier_evm`) and this repository vendors unmodified.

## Contracts

- `GkrWhirVerifier` (`l1-contracts/contracts-vendored/airbender-v3/`) keeps the compiler settings it
  is generated with (Foundry profile `airbender-v3-verifier`: solc 0.8.38, osaka, via-IR, one
  optimizer run). Its runtime embeds the wrap program's setup and final PC, so it accepts proofs of
  that program only. It takes the raw proof as calldata, without an ABI selector, and returns
  `(publicInput, chainHash)`: the proven registers x10..x17 and x18..x25, each a little-endian u32.
  It does not check which program the recursion proved. Its runtime exceeds EIP-170, so it needs
  Glamsterdam's EIP-7954 size limit, and its deployment relies on EIP-8037's state gas.
- `ZKsyncOSAirbenderV3Verifier` sits in `ZKsyncOSVerifier`'s `PLONK_VERIFIER` slot (the name
  predates v3). It accepts a proof when `GkrWhirVerifier` accepts it, the reported public input
  shifted right by `PUBLIC_INPUT_SHIFT` equals the folded batch-range input
  (`ZKsyncOSVerifier.computeZKsyncOSHash`), and the chain hash is one of four accepted values.

## Deployment gas

Deploying `GkrWhirVerifier` costs about 77.7M gas, ~76.8M of it EIP-8037 state gas. EIP-7825 caps
only a transaction's execution gas, but the whole `tx.gas` must still fit in the block gas limit, so
the deployment needs a block limit of roughly 78M: mainnet's 60M today is too low, its 200M target
after Glamsterdam is enough. CI checks both on anvil v1.9.0 (`--hardfork amsterdam`, tx gas cap on):
the deployment fails under a 60M block limit and succeeds under 200M
(`l1-contracts/scripts/check-airbender-v3-verifier-deployment.sh`). The Amsterdam anvil nightly
pinned for the upgrade tests (2026-10-17) predates Foundry #17719, the state-gas reservoir fix, and
rejects the deployment with the cap on; v1.9.0 has the fix. The Glamsterdam upgrade test runs its L1
at 200M for the same reason.

## Code size

The runtime is 49,999 bytes: above EIP-170's 24 KiB, within EIP-7954's 64 KiB. By default
`protocol-ops` keeps the target network's limit: its forge scripts keep forge's EIP-170 check and
its L1 forks the forked network's limit, so a rehearsal against a pre-Glamsterdam network fails the
way its broadcast would. `PROTOCOL_OPS_EIP7954_CODE_SIZE_LIMIT=1` opts a run into EIP-7954; CI's
anvil-interop harness sets it for its local L1s, which run with a 64 KiB limit.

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
commits to the `GkrWhirVerifier` code hash and the four values.

## Review

`GkrWhirVerifier`'s constructor builds its runtime, so no build artifact describes the deployed
code. `protocol-ops` checks it against the keccak256 pinned in
`tools/verifier-gen/data/airbender_v3_gkr_whir_verifier.toml`, which pins the vendored source too.
The same file pins the keccak256 of its creation code: the verifier is built outside `l1-contracts/out`
and `AllContractsHashes.json`, so the deployer-plan check admits a `GkrWhirVerifier` deployment only
when its init code hashes to that pin.

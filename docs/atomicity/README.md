# Atomic interop without L1 coordination

The `l1-contracts/contracts/atomic-interop/` module makes a multi-leg interop flow **atomic** — no leg's
destination may execute unless _every_ leg was committed in time, and otherwise the committed legs
become refundable — **without a central L1 coordinator**. (Atomicity gates whether execution is
_permitted_, not whether every destination actually runs; see
{docs/atomicity/security.md#guarantees}.) It rides on the normal interop bundle
path (`InteropCenter.sendBundle`/`sendMessage` -> `InteropHandler.executeAtomicBundle`, hopping through
`L2AssetRouter` only for indirect asset-transfer calls — a direct call never touches it) — and is in
fact the _only_ L2->L2 path: the `atomicBundle` attribute is mandatory on every L2->L2 send, since
L1-published (non-atomic) L2->L2 interop was removed; the only non-atomic send left is an L2->L1
withdrawal (see {docs/interop.md#atomic-bundles}). The only addition to that path is an
**Indexed Merkle Tree (IMT)** per chain that records the flows' commitments, plus
**IMT proofs** of them authenticated against the regular **interop-root channel**. There is no extra L1
contract, no global-root registry, and no L2->L1 finality message — finality is proven, not dispatched.
(Each inserted IMT leaf _is_ mirrored into an L2->L1 log, but purely so the tree stays reconstructible
from L1 data; nothing reads it on L1. See {docs/atomicity/security.md#data-availability}.)

## How to read these docs

This folder is the **canonical home** for the atomic-interop protocol. It is layered: each file opens
with an engineer-facing summary and defers the rigorous arguments to clearly-marked deep-dive sections.

| File                             | Covers                                                                                                   | Audience              |
| -------------------------------- | -------------------------------------------------------------------------------------------------------- | --------------------- |
| this README                      | What atomic interop is, the key values, a lifecycle tour, contracts, genesis, tooling                    | everyone (start here) |
| [imt.md](./imt.md)               | The per-chain commitment tree: how the IMT is used, seeded, and read by the bootloader                   | engineers             |
| [flow.md](./flow.md)             | End-to-end lifecycle, the shared data structures, and the `AtomicFlowManager` state machine              | engineers             |
| [proofs.md](./proofs.md)         | The proof system: the two authenticated clocks, finality, the timeout branches, soundness & completeness | auditors              |
| [recovery.md](./recovery.md)     | The timeout/refund path and its best-effort recovery semantics                                           | engineers + auditors  |
| [acceptance.md](./acceptance.md) | Accepted flows (`0x02`): every chain accepts its incoming legs and inserts one participation value       | engineers + auditors  |
| [security.md](./security.md)     | Guarantees, non-guarantees, on-chain preconditions, trust assumptions, edge cases                        | auditors              |

The atomic protocol's **integration** with the surrounding stack is documented where that stack lives,
and referenced from here rather than restated: the interop send/execute wiring in
{docs/interop.md#atomic-bundles}, the asset-router recovery hook in
{docs/bridging.md#atomic-recovery-hook}, and the generic IMT / chain-batch-root / interop-root
machinery in {docs/message-root.md}.

To build on atomic interop, start with the [developer guide](../atomic-interop/README.md): the flows, a tutorial on two
local chains, and a reference.

## Key values

- `bundleHash = keccak256(abi.encode(bundle))` (`InteropDataEncoding.encodeInteropBundleHash`) — a leg's
  bundle. Chain-specific, because `sourceChainId` is one of the bundle's own fields.
- `flowId = keccak256(abi.encode(preimage))` — binds the preimage `version`, all legs, each leg's source
  and destination chain, the deadline, and the settlement layer (a `0x01` flow has no destinations and hashes
  the other five fields). `legBundleHashes` is strictly ascending (a canonical, deduplicated order);
  `legSourceChainIds` and `legDestinationChainIds` are positional (aligned 1:1, may repeat); `deadline` is a
  settlement-layer timestamp. See {docs/atomicity/flow.md#data-structures}.
- `participationValue = uint256(keccak256(abi.encode(ATOMIC_PARTICIPATION_LEAF_TAG, flowId, chainId)))` — the
  IMT leaf value a chain inserts once it has committed every leg it sends in the flow and accepted every leg it
  receives ([acceptance](./acceptance.md#commitments)). It bakes in `flowId` (hence all legs) and the chain's
  id, so it can only ever be inserted into that chain's IMT. This self-binding is what lets an **inclusion**
  proof stand on its own while a **non-inclusion** proof must additionally be bound to the chain (see
  {docs/atomicity/proofs.md}).
- `commitValue = uint256(keccak256(abi.encode(LEGACY_ATOMIC_COMMIT_LEAF_TAG, flowId, bundleHash)))` — the IMT
  leaf value for a leg of a `0x01` flow, inserted at send; the chain-specific `bundleHash` binds it to the
  leg's source chain the same way.

The atomic-send parameters (the full `flowId` **preimage** — `version`, `deadline`,
`settlementLayerChainId`, `legBundleHashes`, `legSourceChainIds`, `legDestinationChainIds` — plus `lowNullifierIndex`)
travel out-of-band as the ERC-7786
`atomicBundle((bytes1,uint64,uint256,bytes32[],uint256[],uint256[]),uint256)` bundle attribute — deliberately **not**
part of the bundle, so `bundleHash` does not depend on the preimage (which would be circular: the
preimage's leg hashes include the bundle's own hash). The attribute carries the preimage rather than an
opaque `flowId` so that `AtomicFlowManager.append` can recompute the id on-chain and verify the sent
bundle is actually one of the flow's legs. See {docs/interop.md#atomic-bundles} for the
interop-side send wiring.

## Lifecycle at a glance

1. **Atomic send and acceptance.** The user sends each leg's bundle on its source chain with the
   `atomicBundle` attribute; `AtomicFlowManager.append` validates the preimage and marks the leg `Committed`.
   Anyone then accepts the bundle on its destination (`acceptAtomicBundle`), which marks it `Accepted` there.
   A chain's last such step inserts its `participationValue` into its IMT.
2. **Root settlement + import.** The bootloader snapshots the IMT root at every batch boundary; the
   snapshot settles into the settlement layer's `MessageRoot` and is re-imported into every chain
   through the standard interop-root channel.
3. **Finalize** (destination). `InteropHandler.executeAtomicBundle(bundle, finalityProof)` proves, via
   the manager, that **every** chain's participation was in its IMT before the deadline; only then do the
   bundle's calls execute.
4. **Timeout / refund.** If a chain never participates in time, a single absence proof authorizes refunds;
   each committed leg reverses its own burn best-effort.

New flows are accepted flows (`0x02`, [acceptance.md](./acceptance.md)). Source-only flows (`0x01`) sent before
this release insert one commit value per leg at send instead, and finality and the timeout cover those values.

Steps 1 and 3–4 are detailed in [flow.md](./flow.md); the proof mechanics of steps 3–4 in
[proofs.md](./proofs.md); the refund in [recovery.md](./recovery.md); step 2's channel in
{docs/message-root.md}.

Leg state machine (`LegState`): `Unset -> Committed` (send) `-> Revertable -> Reverted` (timeout path) on the
source; `Unset -> Accepted` on the destination.

## Contracts

| Contract                                                                                                        | Layer | Role                                                                                                                                                                                                                                                                                                                                                                                           |
| --------------------------------------------------------------------------------------------------------------- | ----- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `L2InteropCommitmentTree`                                                                                       | L2    | Per-chain append-only **Indexed** Merkle Tree. `insert` is appender-gated (the flow manager). The root is never published — the bootloader reads it straight from the tree's (consensus-critical) storage at batch boundaries; each inserted leaf is separately recorded as an L2->L1 log via `INTEROP_COMMITMENT_LEAF_HOOK` (`0x7004`) for DA. Built-in at `0x10012`. See [imt.md](./imt.md). |
| `AtomicFlowManager`                                                                                             | L2    | `append` (from `InteropCenter`), `accept` and `requireFlowFinalized` (from `InteropHandler`), `authorizeRefund` / `claimRefund` (timeout). Holds per-leg `LegState`. Built-in at `0x10014`. See [flow.md](./flow.md).                                                                                                                                                                          |
| `libraries/AtomicInteropProof`                                                                                  | L2    | `verifyInclusion` and `verifyTimeoutAbsence`, `participationValue` and `commitValue`, and root authentication against the imported interop root. See [proofs.md](./proofs.md).                                                                                                                                                                                                                 |
| `IL2InteropCommitmentTree`, `IAtomicFlowManager`, `IAtomicInterop`, `IAtomicRecoverable`, `AtomicInteropErrors` | L2    | Interfaces, shared structs (`ImtProof`, `AtomicFlow`, `AtomicFlowPreimage`, `AtomicFinalityProof`, `LegState`), and errors.                                                                                                                                                                                                                                                                    |

The flow's entry points live outside this directory: `InteropCenter`
(`l1-contracts/contracts/interop/`, `0x1000d`) drives the send + `append`; `InteropHandler`
(`l1-contracts/contracts/interop/`, `0x1000e`) drives `executeAtomicBundle`; `L2AssetRouter`
(`l1-contracts/contracts/bridge/asset-router/`, `0x10003`) does the burn / mint and implements
`IAtomicRecoverable.recoverAtomicCall` for the timeout recovery. The underlying IMT data structure is
`l1-contracts/contracts/common/libraries/IndexedMerkleTree.sol`, documented generically in
{docs/message-root.md#indexed-merkle-tree-indexedmerkletree}.

> Address `0x10013` is intentionally reserved/empty — it formerly held a global-root importer that was
> removed when atomic interop moved to the interop-root channel.

## ZKsync OS genesis

The two L2 contracts are predeployed in the ZKsync OS genesis (settlement-layer support lives in the
core protocol: the `Executor` pushes batch roots via `addChainBatchRootV32` and verifies imported
dependency roots; the genesis batch leaf is seeded by `MessageRootBase.seedGenesisRoot`):

- registered in the genesis-gen tool (`tools/zksync-os-genesis-gen`) at `0x10012`
  (`L2InteropCommitmentTree`) and `0x10014` (`AtomicFlowManager`) — constants in
  `l1-contracts/contracts/common/l2-helpers/L2ContractAddresses.sol`;
- seeded in `l1-contracts/contracts/l2-upgrades/L2GenesisForceDeploymentsHelper._initContractsAfterWiring`
  on the genesis path only: every chain an upgrade from this release applies to (v33 or later) already
  runs them initialized. The v31→v33 edge, which seeded them on upgrading chains, shipped with its own
  release branch. The commitment tree's `initL2`
  seeds the IMT; the manager's `initL2(l1ChainId)` records the L1 chain id every flow's settlement layer is
  checked against.

No further wiring is needed — every collaborator is referenced by its canonical fixed address: the
tree's appender and the manager's tree / interop center / interop handler are constant getters, and the
asset router recognises the manager via `_getAtomicFlowManagerAddr()`. For recovery the manager calls
`IAtomicRecoverable.recoverAtomicCall` on a bundle call's **local sender** (`InteropCall.from`), and only
when that sender is the canonical L2 asset router (`from == L2_ASSET_ROUTER_ADDR`) — the interface is not
dispatched generically, and not to the call's target. Send-time validation makes the asset router the
only possible indirect call sender (`IndirectCallOnlyToAssetRouter`, see
{docs/interop.md#restrictions}), so the pinned dispatch reaches every indirect burn — see
[recovery.md](./recovery.md) for the recovery mechanisms.

## Off-chain tooling

- `l1-contracts/test/anvil-interop/src/helpers/imt-engine-lib.ts` — the off-chain IMT engine: commit
  values, the low-nullifier index for an insert, and the O(log n) inclusion / non-inclusion proofs (must
  match `IndexedMerkleTree` bit-for-bit), plus the settlement-proof byte builder (metadata header, the
  3-hop chain-batch-root leaf path, `l1Timestamp`).
- `l1-contracts/test/anvil-interop/test/hardhat/13-imt-atomic-swap.spec.ts` — the anvil-interop
  atomic-swap spec (the atomic built-ins are predeployed in the harness chain states, as genesis would).

In production, the IMT proofs are served by the zksync-os-server `zks_getImtInclusionProof` /
`zks_getImtLowNullifierIndex` RPCs (a Rust port of the engine above), paired with the settlement proof
(the chain-batch-root leaf path plus the batch-leaf / chain-tree / shared-tree hops) for the
interop-root half of each proof.

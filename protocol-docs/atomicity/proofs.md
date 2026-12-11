# The atomic-interop proof system

> This page is the **canonical specification** of the atomic-interop finality and timeout conditions and
> their soundness/completeness arguments. The `AtomicInteropProof` library
> (`atomic-interop/libraries/AtomicInteropProof.sol`) implements it and its header points here.

Cross-chain authentication checks whether a required commitment is present in or absent from its chain's
IMT at the deadline. A source-only flow checks each leg's `commitValue` on its source chain. An accepted flow
checks one [participation value](./acceptance.md#commitments) per participating chain.
Both directions authenticate the claimed IMT root the same way; they differ in which IMT root leaf they
target, which timestamp comparison they make, and — for the timeout end branch alone — one extra
last-batch check.

## Two authenticated clocks

Everything is timed against the flow `deadline` (a settlement-layer timestamp). Two clocks are compared
to it, and both are as trustworthy as the root they ride with — neither is a caller-supplied field:

- **`t` (`l1BatchTimestamp`)** — when the batch root was aggregated into the settlement layer's shared
  root. It is folded into the chain batch leaf, so it is proven by the _same_ inclusion proof that
  authenticates the IMT root, and read positionally from the verified `settlementProof` words
  (see {protocol-docs/message-root.md#interop-root-import-and-the-batch-execution-double-check}).
- **`T`** — the imported aggregation root's own creation time, stored alongside the root in
  `L2InteropRootStorage.interopRoots(slChainId, slBlock)` and double-checked on the settlement layer at
  batch execution.

**Invariant — atomic interop is L1-only in this release.** Every chain participating in a flow settles
on L1: `AtomicFlowManager` rejects any flow whose `settlementLayerChainId` is not the L1 chain id
(`ManagerSettlementLayerNotL1`), on `append`, finality and refund alike — see
{protocol-docs/atomicity/security.md#trust-assumptions}. `deadline`, `t` and `T` are therefore all
timestamps of an L1 block. The proof library itself stays layer-agnostic: `verifyInclusion` /
`verifyTimeoutAbsence` only require each proof's resolved `slChainId` to equal the flow's
`settlementLayerChainId` (else `ProofSettlementLayerMismatch`), which under the invariant pins every
commitment's proof to L1 and keeps all `t`/`T`/`deadline` comparisons on one clock.

## Root authentication (shared by both directions)

`_authenticateRoot` establishes that a claimed `chainImtRoot` really is chain `sourceChainId`'s batch
begin/end IMT snapshot, and hands back the settlement metadata:

- The claimed root is proven to be **chain-batch-root leaf `_imtRootLeafIndex`** — `2` = batch begin,
  `3` = batch end (`ChainBatchRootTree.IMT_BEGIN_ROOT_LEAF_INDEX` / `IMT_END_ROOT_LEAF_INDEX`) — of
  `(sourceChainId, batchNumber)`, via `L2_MESSAGE_VERIFICATION.proveL2LeafInclusionShared` against an
  imported interop root.
- The chain-batch-root path length is required to be **exactly `ChainBatchRootTree.TREE_DEPTH`**. This
  exact-depth check is load-bearing: without it a longer path could descend _into_ the IMT (whose
  internal nodes hash the same way) and pass off an IMT-internal node as "the root," against which a
  crafted low-nullifier leaf could fake non-inclusion of a value that is actually committed.
- The settlement-layer metadata (`slBlock`, `slChainId`, `l1BatchTimestamp` = `t`) is read
  positionally from the same proof bytes (`MessageHashing.readSettlementLayerReference`) only after
  the verifier has authenticated them, so the words are bound to the verified root. A
  single-level "final node" proof carries no settlement-layer batch reference (neither `t` nor the
  deadline could be checked), so it is rejected (`ProofMissingSettlementLayerBatch`).

The `provesAgainstBeginRoot` selector in `ImtProof` is a bool, not a raw leaf index, so authentication
can only ever target leaf 2 or leaf 3 — never the logs or multichain leaves of the chain batch root.

## Finality

> **A flow finalizes when every required commitment is present in its chain's batch-end IMT root (leaf 3)
> for a batch with `t <= deadline` on the flow's settlement layer.**

`verifyInclusion` authenticates the root as the batch-**end** leaf, requires `slChainId ==
settlementLayerChainId` and `t <= deadline` (`ProofDeadlineExceeded` otherwise), and then runs a plain
IMT membership proof for the commitment. Because a batch's inclusion time `t` only ever rises, a commitment
cannot be back-dated to look in-time after the fact.

Inclusion is **self-binding**. The leg's `commitValue` incorporates its chain-specific `bundleHash`, and the
participation value incorporates the participating chain ID. The manager checks the proof's chain for both
finality and timeout. The timeout check is essential because the value is also absent on unrelated chains.

## Timeout

> **A flow times out when a required commitment is proven absent using an aggregated root created
> strictly after the deadline (`T > deadline`) and one batch of the commitment's chain in that root.**

Throughout this page, "times out" means a valid timeout proof exists, so `authorizeRefund` will mark the
flow's committed legs `Revertable`. Whether the assets are then actually returned is a separate,
conditional step (`claimRefund`) — see {protocol-docs/atomicity/recovery.md#non-guarantees}.

The prover declares the branch (`ImtProof.provesAgainstBeginRoot`), which `verifyTimeoutAbsence`
validates against the authenticated `t` — no unverified value drives control flow. Both branches first
require `T > deadline` (`ProofInteropRootNotAfterDeadline`; and `T != 0`, i.e. the root was actually
imported) and `slChainId == settlementLayerChainId`, then a non-inclusion (low-nullifier) proof of
the required commitment:

- **Begin branch** (`t > deadline` required): the value is absent from the batch-**begin** IMT root
  (leaf 2). The tree is append-only and `begin(N) == end(N-1)`, so absence at the begin of a late batch
  means absence from every batch with `t <= deadline`.
- **End branch** (`t <= deadline` required): the batch is _additionally_ proven to be the chain's
  **last** batch inside the aggregated root (`_verifyLastBatchInRoot`: wherever the batch-leaf path node
  is a left child, its right sibling must be the empty-subtree hash of the `DynamicIncrementalMerkle`
  zero cascade), and the value is absent from its batch-**end** IMT root (leaf 3) — the final IMT state
  reachable in time, since any later batch has `t' >= T > deadline`. This branch keeps a timeout proof
  producible for a chain that **halts** and never settles a post-deadline batch; the required
  "last batch" always exists (see {protocol-docs/atomicity/security.md#timeout-protocol-preconditions}).

### Unseeded tree snapshot

`L2InteropCommitmentTree` is seeded by `initL2` inside the genesis or upgrade transaction, so the batch
carrying that transaction snapshots its begin root as `bytes32(0)`. `verifyTimeoutAbsence` proves absence
from an authenticated zero snapshot against `EMPTY_IMT_ROOT`: the unseeded tree holds no value, exactly like
the freshly seeded one that L1 assumes for batch 0 (`ChainBatchRootTree.genesisChainBatchRoot`). Without
this, a leg whose deadline falls before that batch is settled has no timeout proof at all: the begin root
is zero, and every later snapshot already contains the leg.

The absence proof is bound by the caller to a chain leg `i` declares: its source `legSourceChainIds[i]`, or in an
accepted flow also its destination `legDestinationChainIds[i]` (`authorizeRefund` checks `sourceChainId` is one of
them, `ManagerAbsenceChainNotInLeg`). This binding is essential: a commitment value is trivially absent
from _any other_ chain's tree, so an unbound absence proof would let a finalized flow be refunded too — a double-mint. Non-inclusion is not self-binding the way inclusion is,
which is exactly why the commitment's chain must be checked explicitly here.

## Soundness

Both timeout branches are **mutually exclusive with finalization**. A value committed in a batch `B`
with `t_B <= deadline` is contained in:

- `begin(L)` of every batch `L` with `t_L > deadline` (batch order follows aggregation-time order) — so
  the begin branch cannot succeed for it; and
- `end(L')` of the last batch `L'` of any root with `T > deadline >= t_B` (that root already contains
  `B`, so `L' >= B`) — so the end branch cannot succeed for it.

Hence no value that satisfies the finality condition can also produce a valid timeout proof, and vice
versa: a flow is either finalizable or refund-authorizable, never both.

## Completeness

If a required commitment is absent past the deadline and the
[leaf data is available](./security.md#data-availability), a valid timeout proof can be produced from
_any_ aggregated root with `T > deadline`, even if the commitment's chain inserts the value later:

- if the root contains a batch with `t > deadline`, the **first** such batch works — its begin root
  equals the end root of the last in-time batch, and the value is absent there (begin branch);
- otherwise the chain's last batch in the root is in time, and its end root — the final in-time IMT
  state — cannot contain the value either (end branch).

So this liveness — of the _proof_, hence of `authorizeRefund` — does not depend on catching any
particular root; any post-deadline root suffices. It does not extend to `claimRefund` returning the
assets ({protocol-docs/atomicity/recovery.md#non-guarantees}).

## Error surface

All revert reasons are declared in `atomic-interop/AtomicInteropErrors.sol`, which also holds the
manager-side `Manager*` errors (see {protocol-docs/atomicity/flow.md#the-atomicflowmanager}). The
`Proof*` set is raised entirely from `AtomicInteropProof`, one per check above:

- `ProofInvalidChainBatchRootDepth` — the exact-depth guard on the chain-batch-root path;
- `ProofImtRootInclusionFailed` — the claimed root is not that batch's begin/end IMT leaf;
- `ProofMissingSettlementLayerBatch` — final-node proof, so there is no settlement-layer batch to time
  against;
- `ProofSettlementLayerMismatch` — the resolved `slChainId` is not the flow's settlement layer;
- `ProofDeadlineExceeded` — finality with `t > deadline`;
- `ProofSettlementLayerInteropRootNotImported` / `ProofInteropRootNotAfterDeadline` — the `T` guard
  (root imported at all; created strictly after the deadline);
- `ProofTimeoutBranchMismatch` — the declared branch contradicts the authenticated `t`;
- `ProofNotLastBatchInRoot` — the end-branch last-batch check;
- `ProofInclusionFailed` / `ProofNonInclusionFailed` — the IMT membership / low-nullifier proofs
  themselves.

The one exception is `ProofSourceChainMismatch`, raised by the **caller** rather than the library:
`AtomicFlowManager` checks each proof's `sourceChainId` against its commitment's chain
(`legSourceChainIds[i]` in a source-only flow, the i-th participating chain in an accepted flow; for a refund, the
missing leg's source or destination) —
defense-in-depth on the finality path, load-bearing on the refund path (see [Timeout](#timeout)).

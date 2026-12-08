# Interop

ZKsync interop sends calls and assets from an L2 source chain to another chain through an
`InteropBundle`. The current release has two deliberately different delivery paths:

- L2 -> L2 bundles are atomic. Every send carries the `atomicBundle` attribute and commits a leg on the
  source chain, and the destination accepts it. The leg executes only after every chain of the flow is
  proven to have recorded its participation in its interop commitment tree before the deadline
  ([acceptance](../atomicity/acceptance.md)).
- L2 -> L1 bundles are non-atomic, single-call asset withdrawals. The bundle is published as an
  L2 -> L1 message and executed by `L1InteropHandler` after a message-inclusion proof.
- From v37, an L1 sends the same kind of bundle to a chain that settles on it, and a chain exchanges
  them with a chain whose roots an interop root writer brings. These one-way bundles are off until a
  chain opts in: {protocol-docs/interop.md#one-way-bundles}.

There is no public non-atomic L2 -> L2 path, no trigger object, no automatic-execution account, and no
aliased account in this protocol version. Relayers or users submit execution proofs directly to the
destination handler.

## Reading order

### Interop

1. [The interop protocol](../interop.md) — bundle and call encoding, ERC-7786 attributes, fees, send
   restrictions, handlers, replay protection, and layer-specific execution.
2. [Contract architecture](./architecture.md) — complete component map, protocol layers, source and
   destination flows, gas/retries/cancellation, proof transport, bridging, and deployment scope.
3. [Forms of finality](./forms_of_finality.md) — the proof used by each supported route and the role
   of imported roots.

### Atomic interop

1. [Atomic interop overview](../atomicity/README.md) — the L2 -> L2 commitment, finality, timeout, and
   recovery protocol, followed by its detailed pages: [commitment tree](../atomicity/imt.md),
   [lifecycle](../atomicity/flow.md), [acceptance](../atomicity/acceptance.md),
   [proofs](../atomicity/proofs.md), [recovery](../atomicity/recovery.md), and
   [security](../atomicity/security.md).

### Related subsystems

1. [Message root](../message-root.md) — settlement aggregation and dependency-root import.
2. [Bridging](../bridging.md) — asset-router, native-token-vault, and recovery integration.

The [examples](./examples/README.md) describe message, asset-transfer, and multi-leg flows without
presenting a second source of truth for the contract behavior.

## End-to-end lifecycle

1. The sender previews every L2 -> L2 leg's bundle hash, constructs the shared atomic-flow preimage,
   and calls `sendMessage` or `sendBundle` with a fresh salt and the `atomicBundle` attribute. An
   L2 -> L1 withdrawal skips the preview/flow step and sends a non-atomic one-call bundle.
2. `InteropCenter` validates and funds the bundle. Direct calls preserve the requested destination
   call; an indirect asset-router call first burns the asset on the source chain and returns the actual
   destination call.
3. An L2 -> L2 leg is committed on the source chain, and anyone accepts it on its destination with the
   full bundle. Each chain of the flow inserts its participation value into its commitment tree with its
   last step. An L2 -> L1 withdrawal is sent through the L2-to-L1 messenger.
4. Settlement folds the relevant root into `MessageRoot`. Destination chains import dependency roots
   through the bootloader, and batch execution double-checks the imported `(root, timestamp)` values.
5. Anyone satisfying the optional execution permission submits the bundle and its proof to the
   destination handler. The handler validates destination context, proof, status, and call versions,
   marks the bundle processed before external calls, and invokes each ERC-7786 recipient.
6. If an atomic flow misses its deadline, a timeout proof makes committed source legs claimable for
   best-effort recovery instead of executable.

Execution is not automatic and atomic finality does not force all destinations to execute. It proves
that execution is allowed everywhere or recovery is allowed on committed source legs, never both.

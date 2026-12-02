# ZKsync Interop Protocol

This document is the single source of truth for the protocol-level behaviour of the interop contracts under `l1-contracts/contracts/interop/`. Doc comments in the contracts are intentionally brief and reference this file.

## Overview

Interop is ZKsync's mechanism for sending messages and value between chains in the ecosystem. The `InteropCenter` (an L2 contract) is the primary entry point for communication between chains connected to interop, facilitating interactions between end users and bridges. As of v31 the `InteropCenter` is only deployed on L2s, not on L1. Interop was **not activated in v31**; the contracts here target v33+ and are expected to run on ZKsync OS chains only (the EraVM bootloader does not support the timestamp-carrying interop-root import entry points).

The lifecycle of an interop interaction is:

1. **Prepare** — for L2 -> L2, preview every leg's bundle hash and construct the shared atomic-flow
   preimage. L2 -> L1 withdrawals need no atomic preimage.
2. **Send** — `sendMessage` (one call) or `sendBundle` (one or more calls) forms an `InteropBundle`,
   funds it, and either commits an atomic leg, which anyone then accepts on the destination
   ([acceptance](./atomicity/acceptance.md)), or publishes the withdrawal to L1.
3. **Settle and import** — chain batch roots enter the settlement-layer `MessageRoot`; L2 bootloaders
   import dependency roots into `L2InteropRootStorage`, and batch execution double-checks them.
4. **Receive** — the destination handler verifies atomic IMT finality on L2 or message inclusion on L1,
   then executes the full bundle or marks it `Verified` for unbundling.

## Core data structures (`common/Messaging.sol`)

### `InteropBundle`

A set of `InteropCall`s sent to a single destination chain:

- `version` — `INTEROP_BUNDLE_VERSION` (`0x01`); checked on decode (`InvalidInteropBundleVersion`).
- `sourceChainId` / `destinationChainId` — origin and target EVM chain IDs.
- `destinationBaseTokenAssetId` — asset ID of the destination chain's base token. Committed into the bundle and re-checked on the destination, driving the same-vs-cross-base-token value handling.
- `interopBundleSalt` — see [Replay protection and bundle uniqueness](#replay-protection-and-bundle-uniqueness).
- `calls` — the `InteropCall` array.
- `bundleAttributes` — `BundleAttributes` (execution/unbundling permissions, fee mode, salt).

Messages are **always sent in bundles**, even when there is only one call (`sendMessage` wraps its single call into a bundle).

### `InteropCall`

A single call within a bundle:

- `version` — `INTEROP_CALL_VERSION` (`0x01`); checked for every call at verification and atomic acceptance, and per executed call at execution (`InvalidInteropCallVersion`).
- `shadowAccount` — reserved, always `false`. ShadowAccount routing was removed; the slot is kept to preserve the on-wire `InteropBundle` encoding (bundle hash / event topics / pre-generated chain states) and may host a future feature.
- `to` / `from` — destination contract and original sender.
- `value` — base-token amount delivered with the call on the destination chain.
- `data` — calldata payload.

### Statuses

- `BundleStatus`: `Unreceived` → `Verified` → (`FullyExecuted` | `Unbundled`), but `Verified` is not a required stop: execution accepts `Unreceived` **or** `Verified` (`_requireExecutable`), so a bundle that proves inclusion inline goes straight `Unreceived` → `FullyExecuted`. `unbundleBundle` accepts `Verified` **or** `Unbundled`, so it may be called repeatedly — `Unbundled` is not terminal, and replay is prevented per call via `CallStatus`, not by capping the number of unbundle calls.
- `CallStatus` (per call, used by unbundling): `Unprocessed`, `Executed`, `Cancelled`.

### Identifiers and hashes

- Bundles are published to L1 prefixed with `BUNDLE_IDENTIFIER` (`0x01`).
- `bundleHash = keccak256(abi.encode(bundle))` (`InteropDataEncoding.encodeInteropBundleHash`, which hashes the encoded bundle bytes). It is chain-specific because `sourceChainId` is a field of `InteropBundle`, and unique for every bundle (guaranteed by the salt scheme).
- The ERC-7786 `sendId` / `receiveId` of call `i` is `keccak256(abi.encodePacked(bundleHash, i))`.

## ERC-7786 and ERC-7930 usage

- `InteropCenter` implements `IERC7786GatewaySource` (`sendMessage`, `supportsAttribute`, `MessageSent` event). One `MessageSent` event is emitted per call in a bundle, carrying the original (unparsed) attributes.
- Destination recipients implement `IERC7786Recipient.receiveMessage(receiveId, sender, payload)` and must return its selector. Attributes are not yet supported on the receive side.
- Addresses cross chains as **ERC-7930 interoperable addresses** (version 2 bytes + chainType 2 bytes + chainReferenceLength 1 byte + addressLength 1 byte = minimum length `ERC7930_V1_MIN_LENGTH = 0x06`), restricted to EVM/EIP-155 encodings (`InteroperableAddress.parseEvmV1`).
- Encoding conventions enforced at send time:
  - `sendBundle`'s `_destinationChainId` is an ERC-7930 address that MUST have an **empty address field** (it encodes only the chain).
  - Each `InteropCallStarter.to` MUST have an **empty ChainReference field** — the chain ID is always provided at the bundle level, so repeating it per call would be redundant.
  - A recipient that parses to `address(0)` (a chain-only encoding) is rejected in both entry points: such a call would collect value up-front yet never be executable and has no refund path.
- In permission checks (execution/unbundling), an ERC-7930 address whose chain ID is `0` acts as a **chain wildcard**: the address matches on any chain.

## Attributes

Attributes are ERC-7786 attribute byte strings (4-byte selector from `IERC7786Attributes` + ABI-encoded arguments, decoded by `AttributesDecoder`). `SUPPORTED_INTEROP_ATTRIBUTES = 7` selectors are supported. Each attribute may be passed at most once (`AttributeAlreadySet`); unknown selectors revert with `UnsupportedAttribute`. `InteropCenter.parseAttributes` enforces positional restrictions (`AttributeParsingRestrictions`): call-level attributes are only valid on calls, bundle-level attributes only on bundles; `sendMessage` accepts both kinds in its single attributes array.

### Call attributes (`CallAttributes`)

- `interopCallValue(uint256)` — base-token value **on the destination chain** delivered with the call.
- `indirectCall(uint256 indirectCallMessageValue)` — marks the call as indirect (see below); the argument is base-token value **on the source chain** forwarded to the indirect-call target. Default is a direct call.

### Bundle attributes (`BundleAttributes`)

- `executionAddress(bytes)` — ERC-7930 address allowed to execute the bundle on the destination. **Empty ⇒ execution is permissionless.**
- `unbundlerAddress(bytes)` — ERC-7930 address allowed to unbundle the bundle. Unlike `executionAddress`, it is always non-empty in the final bundle: if the sender does not set it, `InteropCenter` defaults it to `(block.chainid, msg.sender)` on the **source** chain. On L2 -> L2 this can be exercised through the handler's `receiveMessage` rescue path (see below). The default deliberately pins the source chain rather than using the chain wildcard (chainId 0): a wildcard would let a same-address contract on another chain (e.g. a malicious clone) unbundle. The default is not reachable for an L2 -> L1 withdrawal because arbitrary L2 -> L1 rescue messages are unsupported; a sender that needs L1 unbundling must provide an explicit L1 or wildcard address. See {protocol-docs/atomicity/security.md#known-issues-and-accepted-limitations}.
- `useFixedFee(bool)` — fee mode selector, defaults to `false`. See [Fee model](#fee-model).
- `interopBundleSalt(bytes32)` — user-provided salt; see [Replay protection](#replay-protection-and-bundle-uniqueness).
- `atomicBundle(AtomicFlowPreimage, uint256 lowNullifierIndex)` — marks the bundle as an atomic-interop leg; see [Atomic bundles](#atomic-bundles). Its payload is deliberately **not** stored in `BundleAttributes` (i.e. not part of the cross-chain bundle): the bundle hash must not depend on the flowId preimage, because the preimage's `legBundleHashes` include this very bundle's hash — a circular dependency. It is parsed separately (`InteropAttributeParser.parseAtomicSend`) into the send-side-only `AtomicSend` struct.

## Direct vs indirect calls

- **Direct call**: the call starter directly becomes the `InteropCall` — `to`/`data` are used as-is, `from` is the original sender.
- **Indirect call**: the call starter's target is first invoked on the **source** chain via `IL2CrossChainSender.initiateIndirectCall{value: indirectCallMessageValue}(destinationChainId, sender, interopCallValue, data)`, and the _returned_ call starter forms the `InteropCall` (with `from` set to the indirect-call target — the L2 `AssetRouter`, the only allowed target for this release: `IndirectCallOnlyToAssetRouter`, see [Restrictions](#restrictions)). This is how interop token transfers work. The returned starter's `interopCallValue` must equal the requested one (`IndirectCallValueMismatch`). `interopCallValue` is always **zero** for an indirect call — `InteropCenter` rejects a non-zero one before the sender is ever invoked (`IndirectCallCannotCarryValue`, see [Restrictions](#restrictions)), so this is not a per-sender capability. For an indirect asset transfer the token amount rides in the `finalizeDeposit` burn/mint data, and `indirectCallMessageValue` is the separate **source-side** `msg.value` forwarded to the sender.

## Fee model

Every user of interop can choose between two fee options per bundle (via `useFixedFee`; all calls in a bundle share one mode). Fees are charged per call:

- **Dynamic base-token fee** (`useFixedFee = false`, default): `interopProtocolFee` (in the source chain's base token) per call, paid via `msg.value`. The fee value is fully operator-controlled — it is set by the bootloader as a system transaction (`setInteropFee`) and may be 0.
- **Fixed ZK fee** (`useFixedFee = true`): `ZK_INTEROP_FEE` in ZK tokens per call, pulled via ERC-20 `transferFrom`; no base-token fee is charged. This provides **Stage 1 protection**: users can pay fees independent of chain-operator settings, so interop keeps working even if the operator sets arbitrary dynamic fees. The default (`DEFAULT_ZK_INTEROP_FEE = 10 ZK`) is intentionally higher than the intended dynamic fee to incentivize users to use the dynamic path. `ZK_INTEROP_FEE` is not changeable at runtime; it is a storage variable (not a constant) only so a protocol upgrade can change the value without redeploying.
  - Requires the ZK token to already be bridged to the source chain (resolved from `ZK_TOKEN_ASSET_ID` via the NativeTokenVault and cached in `zkToken`); otherwise the send reverts with `ZKTokenNotAvailable`.
  - On chains where ZK is the base token, the NativeTokenVault maps the ZK asset to the base token system contract, which is not an ERC-20. There the fee token is the chain's wrapped base token (`L2NativeTokenVault.WETH_TOKEN`), so `useFixedFee = true` pulls wrapped ZK, while `useFixedFee = false` accepts native ZK via `msg.value`. This is intentional.
- **L2→L1 bundles are free**: they are withdrawals, not interop, so neither fee is charged.

Fees are **accumulated per `block.coinbase`** (`accumulatedProtocolFees` / `accumulatedZKFees`) rather than pushed, and later claimed by the coinbase via `claimProtocolFees` / `claimZKFees`. Accumulation (instead of direct transfer) prevents a malicious operator from failing sends by supplying a faulty coinbase, and avoids calls to untrusted contracts during a send.

Separately from these user fees, every call of an L2→L2 bundle counts as one interop fee unit, which governance can charge the chain operator for on L1 when the batch executes. See {protocol-docs/interop-fee.md}.

## Send flow

Both entry points (`sendMessage` and `sendBundle`, both `nonReentrant`) funnel through the internal `_sendBundle`, which:

1. **Validates destination** (see [Restrictions](#restrictions)) and, for atomic bundles, rejects L1 destinations before any burn.
2. **Enforces salt uniqueness** and marks the (sender, salt) pair used.
3. **Resolves `destinationBaseTokenAssetId`**: for an L2 destination, from the L2 `Bridgehub` registry (unregistered chains revert with `DestinationChainNotRegistered`, chains this chain's admin hasn't whitelisted with `DestinationChainNotAllowed`, see {protocol-docs/interop-gating.md#interop-peer-whitelist}); for an L1 destination, the L1-native ETH asset ID — the L1 chain is not registered as an interop destination in the L2 Bridgehub, and L1's base token is ETH (which is not necessarily this L2's base token; they only coincide on ETH-based chains).
4. **Processes each call starter** (direct or indirect, applying the L1-destination restrictions) and accumulates two totals: `totalBurnedCallsValue` (sum of destination-side `interopCallValue`s) and `totalIndirectCallsValue` (sum of source-side `indirectCallMessageValue`s).
5. **Collects fixed ZK fees**, if `useFixedFee` and the destination is not L1.
6. **Collects and burns value** (`_ensureCorrectTotalValue`): `msg.value` must exactly match the expected total (`MsgValueMismatch`), where the expected total is:
   - same base token on both chains: `totalBurnedCallsValue + totalIndirectCallsValue + protocolFee`; the interop-call value is burned on the source chain via `L2_BASE_TOKEN_HOLDER.burnAndStartBridging` (notifying the L2AssetTracker);
   - different base tokens: `totalIndirectCallsValue + protocolFee`; the destination-chain value is instead deposited via `AssetRouter.bridgehubDepositBaseToken`.
7. **Dispatches the bundle** (`_dispatchBundle`): an L2 -> L1 withdrawal is ABI-encoded, prefixed with
   `BUNDLE_IDENTIFIER`, and sent through the `L2ToL1Messenger`; an atomic L2 -> L2 bundle is appended
   to the interop IMT via `AtomicFlowManager` and is **not** published as an L2 -> L1 message.
8. **Emits events**: one ERC-7786 `MessageSent` per call, plus one `InteropBundleSent(l2l1MsgHash, bundleHash, bundle)`.

There is intentionally **no settlement-mode requirement** on the send side. Route correctness is enforced
by the destination proof rather than by inspecting the sending chain's settlement configuration. An
atomic send does require the flow's declared `settlementLayerChainId` to equal L1
(`ManagerSettlementLayerNotL1`); that validates the flow parameter, not the sender's current settlement
configuration.

## Restrictions

- **No interop initiation on L1**: bundles can only be initiated on an L2 (`CannotInitiateInteropOnL1`). The `InteropCenter` never runs on L1.
- **No interop to self** (`InteropToSelfNotSupported`): a chain can end up registered for interop on its own Bridgehub, and a self-destination bundle would burn value into an unsupported self-bridging accounting path.
- **`sendMessage` is strictly L2→L2** (`NotL2ToL2`); the L2→L1 path goes through `sendBundle` as a single-call bundle.
- **L1 destinations are restricted to single-call asset withdrawals** (for this release):
  - exactly one call (`MultiCallToL1NotSupported`);
  - the call must be **indirect** (`DirectCallToL1NotSupported`) and target the **L2 AssetRouter** (`InteropCallToL1NotToAssetRouter`) — `initiateIndirectCall` rewrites it into a call to the L1 AssetRouter's `finalizeDeposit`. This keeps the L1-side attack surface to the asset router only, rather than allowing arbitrary L2→L1 calls to any `IERC7786Recipient`;
  - the call must carry **zero `interopCallValue`** (`NonZeroValueToL1NotSupported`): the withdrawn amount rides in the transfer data / indirect-call message value, and a value-bearing call could end up in an unfinalizable bundle;
  - an L1-destined bundle must **not be atomic** (`AtomicBundleToL1NotSupported`).
- **Indirect calls must target the L2 AssetRouter** (`IndirectCallOnlyToAssetRouter`) for this release: the atomic timeout-recovery hook (`recoverAtomicCall`) is dispatched to the asset router only, so pinning the starter guarantees every indirect burn is reachable by recovery. (For L1 destinations this is additionally enforced by the more specific `InteropCallToL1NotToAssetRouter` above.) Lifting the restriction requires first making `AtomicFlowManager._recoverBundle`'s dispatch generic (an indirect-call marker in the bundle encoding, or a registry of recoverable senders) — the manager silently skips any non-router `from`, so a second starter without a manager change would strand its burns.
- **Indirect calls may not carry `interopCallValue`** (`IndirectCallCannotCarryValue`): recovery returns native value to the call's `InteropCall.from`, which for an indirect call is the asset router rather than the payer, so the value could never reach the original sender. Direct calls may carry value — on timeout it is refunded via `bridgehubRecoverBaseToken` — except a call to the destination's interop handler (the [`receiveMessage` rescue path](#receivemessage-rescue-path)), which must carry none (`InteropHandlerCallCannotCarryValue`). Everything else is allowed (an atomic bundle may mix recoverable fund calls, e.g. asset-router deposits, with fund-free calls); timeout recovery is best-effort and refund safety of fund-moving legs is the flow author's responsibility.
- **`atomicBundle` is required on every L2→L2 send, `sendMessage` included.** `sendMessage` parses the attribute like any other send and wraps its single call into a one-leg atomic flow; `_sendBundle` then rejects a non-atomic L2→L2 send outright (`NonAtomicSendUnsupported`). So omitting the attribute on `sendMessage` reverts — it is not "a single-call send is never atomic". Conversely an L2→L1 send must **not** carry it (`AtomicBundleToL1NotSupported`), which makes the rule a biconditional: atomic ⟺ L2→L2, non-atomic ⟺ L2→L1.

## Replay protection and bundle uniqueness

The bundle hash commits to `interopBundleSalt = keccak256(abi.encodePacked(msg.sender, userProvidedSalt))`, where the user salt comes from the `interopBundleSalt` bundle attribute. `InteropCenter.isInteropBundleSaltUsed` enforces that each (sender, salt) pair is used at most once (`InteropBundleSaltAlreadyUsed`), which makes **every emitted bundle hash unique** even for identical bundle contents. Mixing in `msg.sender` ensures bundles from different senders can never collide; the user-controlled part lets a sender control uniqueness of its own bundles. What the protocol requires is only that the salt be **fresh** for the sender — a counter is as valid as a random value. Nothing about the salt provides confidentiality: the send calldata carries the inputs and `InteropBundleSent` emits the fully resolved `InteropBundle`, so a bundle's contents are public regardless. (Atomic senders must in fact be able to predict their own `bundleHash` before sending, in order to build the flow preimage — see [Atomic bundles](#atomic-bundles).) Omitting the attribute (salt `bytes32(0)`) is allowed but discouraged — it works at most once per sender.

(Historical note: the salt used to be derived from a per-sender nonce; the deprecated `__DEPRECATED_interopBundleNonce` mapping slot is retained only to preserve the storage layout.)

On the destination, replay is prevented by the bundle/call status machines. Full execution marks the
bundle and every call before external interaction and cannot be repeated. Unbundling may be invoked
more than once, but each call can transition out of `Unprocessed` only once; an `Executed` call can
never be cancelled or executed again.

## Bundle-hash preview

Atomic flow construction needs every leg's `bundleHash` before any real send, but the flow preimage
itself contains those hashes. `previewMessageHash` and `previewBundleHash` solve that dependency by
running the same bundle assembly as the corresponding send, including indirect-call processing, and
then **always reverting** with `InteropPreviewHash(bundleHash)`. They must be invoked through a static
`eth_call` / `callStatic`; the revert rolls back every intermediate state change and burn.

The preview accepts the send inputs without requiring `msg.value`, does not consume the sender's salt,
and stops before atomic append. The real send must use the same caller and every bundle-affecting input
(recipient/call starters, payload, salt, permissions, fee mode, and values), adding the `atomicBundle`
metadata derived from all previewed hashes. `AtomicFlowManager.append` recomputes the flow and requires
the actual bundle hash to be one of its correctly sourced legs, so a stale or inaccurate preview makes
the entire send revert, including its burns.

## Interop roots and message verification

### Root import (`L2InteropRootStorage`)

`L2InteropRootStorage` stores the message roots of other chains on the L2, keyed by `(chainId, blockOrBatchNumber)`. The roots of the settlement layer are imported **only by the bootloader** via `addSingleInteropRoot` / `addInteropRootsInBatch`, as full `(blockOrBatchNumber, root, timestamp)` tuples (`InteropRoot` → `StoredInteropRoot`); the roots of chains outside the ecosystem can be written by [interop root writers](#interop-root-writers):

- `blockOrBatchNumber` is the settlement layer's **block number**.
- `sides` currently must contain exactly one element — the root itself (`SidesLengthNotOne`). The array
  shape is reserved for possible future proof forms; pre-commit/parallel-building interop is not
  supported by this release.
- A bootloader-imported tuple is double-checked on the settlement layer during batch execution (`ExecutorFacet._verifyDependencyInteropRoots`, against `MessageRoot.historicalRoot`), so time-sensitive proofs — e.g. the atomic-interop timeout protocol — can rely on the timestamp as much as on the root itself.
- Zero roots and zero timestamps are rejected on import, keeping the invariant structural: a zero stored timestamp only ever means "nothing imported at this key" (the atomic timeout path relies on this). A root for a given key can be set only once (`InteropRootAlreadyExists`).
- This logic is **not compatible with EraVM** (its bootloader does not support the timestamp-carrying import entry points); it is deployed on ZKsync OS chains only. No roots recorded under previous protocol versions exist, because interop was not activated in v31; the v31→v33 widening of the stored value from `bytes32` to a struct is storage-safe (the mapping was empty, and the struct's first member occupies the old slot).

### Interop root writers

From protocol version v0.36.0, a chain can also hold the roots of a source chain outside the ecosystem, written by an
address registered for that source chain: its **interop root writer**, for example an operator key or a light client
of the source chain that the chain's admin trusts. The writer can be any address; the protocol checks only who calls.

- `L2InteropRootStorage.addInteropRootFromWriter(InteropRoot)` adds a root of `interopRoot.chainId`. Only
  `interopRootWriter(chainId)` may call it, and only while the chain feature `INTEROP_ROOT_WRITERS_FEATURE`
  ({protocol-docs/interop-gating.md#chain-features}) is enabled in the chain's `L2Bridgehub`, so disabling the feature
  stops every writer at once. The root is stored under the same invariants as a bootloader import: `sides` holds
  exactly the root, the root and the timestamp are non-zero, a key is written once, and `latestInteropRootTimestamp`
  never decreases. `interopRoots` and `latestInteropRootTimestamp` read both kinds of root the same way. Atomic
  interop reads only the settlement layer's roots, under its chain id, for which no writer can be set.
- Writes emit `InteropRootAddedByWriter`, not `InteropRootAdded`. ZKsync OS folds every `InteropRootAdded` of
  `L2InteropRootStorage` (its interop-root event hook) into the batch's `dependencyRootsRollingHash`, and the
  settlement layer re-derives that hash only from its own message root
  ({protocol-docs/message-root.md#interop-root-import-and-the-batch-execution-double-check}), so a written root would
  make the batch unexecutable (`CommitBasedInteropNotSupported`). A written root is therefore **not** checked by the
  settlement layer: it is exactly as trustworthy as the writer.
- A written root vouches only for its source chain's own messages. `L2MessageVerification` lets a proof name its
  chain's settlement layer, and trusts every settlement layer's roots for any chain settling there; it refuses a
  writer's source chain as the settlement layer of another chain (`SettlementLayerIsWriterSource`). Otherwise the
  writer, or whoever controls the source chain's roots, could prove messages of any ZK chain to this chain. The
  source chain may name itself: when the source is an L1 and its writer writes the L1's `MessageRoot` root, a
  message of the L1 is proven through the L1's own chain tree first. Nothing in this release appends to that tree;
  the one-way bundles from an L1 planned for v37 do.
  `isWriterSource(chainId)` records that a writer was ever set for `chainId`, and stays true after the writer is
  removed, as its roots do.
- `setInteropRootWriter(sourceChainId, writer)` sets or (zero) removes a writer. It accepts only a service
  transaction, which `ChainRegistrationSender.setInteropRootWriter(chainId, sourceChainId, writer)` sends on L1, the
  same route as the peer whitelist and the chain features ({protocol-docs/interop-gating.md}):
  - the chain must run v0.36.0 or later (`INTEROP_ROOT_WRITERS_MIN_PROTOCOL_VERSION`, `InteropRootWritersNotSupported`
    otherwise), the first version whose `L2InteropRootStorage` has the writers. The chain's L2 runs its upgrade
    transaction before any later service transaction, so a chain that reports the version already has the setter;
  - setting a writer is up to the chain's admin, as the trust it adds is the chain's own, once the ecosystem enabled
    `INTEROP_ROOT_WRITERS_FEATURE` for the chain (`InteropRootWritersNotEnabled`);
  - removing one is also open to the owner and the Bridgehub admin;
  - a source chain belongs to one chain, which the ecosystem picks: the owner or the Bridgehub admin assigns it
    (`assignInteropRootSource(sourceChainId, chainId)`, recorded in `interopRootSourceChain`), and a writer can be
    set only for a source assigned to the chain (`InteropRootSourceNotAssigned`). Asset ids are derived from the
    origin chain's id ({protocol-docs/bridging.md#asset-ids-asset-handlers-deployment-trackers}), so a second chain
    with its own writer for the same source id could mint, with a root of its own, the bridged tokens the first
    chain backs with real deposits. No protocol path in this release mints from a written root (atomic interop
    reads only settlement-layer roots); the rule holds from the first writer because written roots and
    `isWriterSource` are permanent, so it could not be added later for a source two chains already write. A chain
    admin does not pick its own sources, since first-come claims would let a chain take the id of another chain's
    source;
  - only a chain outside the ecosystem is assigned: not L1 and not a registered ZK chain
    (`InvalidInteropRootSource`), as their roots reach the chain through its settlement layer, and the bootloader
    and a writer never share a key space. The chain itself is rejected as well, on L1 and on the L2. In turn the
    Bridgehub registers no chain under an assigned id (`ChainIdIsInteropRootSource`), so a source never becomes a
    ZK chain;
  - the first writer the chain sets for a source makes the assignment permanent (`isInteropRootSourceUsed`):
    whatever the chain minted from the source's roots stays on it, so the source can't move to another chain.
    Before that, the owner or the Bridgehub admin can undo a mistaken assignment (`releaseInteropRootSource`,
    `InteropRootSourceInUse` once used). While `INTEROP_ROOT_WRITERS_FEATURE` is enabled for the chain, its admin
    can set a writer ahead of a pending release, or of disabling the feature, and so make the assignment permanent.
    A release is therefore safe only between assigning the source and enabling the feature: assign a source while the
    feature is off for the chain, check the assignment, then enable it.
- The writer mapping and `isWriterSource` are appended to `L2InteropRootStorage`'s storage (slots 2 and 3, after
  `storedInteropRoots` and `latestInteropRootTimestamp`), so the built-in upgrades in place; both start empty.

### Message verification (`L2MessageVerification`)

`L2MessageVerification` proves generic L2 -> L1 message inclusion **on an L2**. It reuses the shared
recursive proof logic (`MessageVerification` / `MessageHashing`); the terminal step anchors the proof
to a root in `L2InteropRootStorage`: the imported settlement-layer root, or a writer's root when the proven
chain is its source. Recursion depth is limited to one hop.
A proof may name any settlement layer whose roots the chain holds; the roots of a writer's source chain
serve only that chain's own messages ([interop root writers](#interop-root-writers)).
The current `L2InteropHandler` does not use this path for public bundles: all supported L2 -> L2
interop is atomic and authenticates each leg through `AtomicFlowManager` instead. L1 withdrawals use
`L1InteropHandler` and the L1 `MessageRoot` directly.

## Destination-side processing (interop handlers)

`InteropHandlerBase` owns the proof-independent behavior: bundle decoding, destination-context checks,
execution/unbundling permissions, status transitions, call dispatch, and the `receiveMessage` rescue
path. The derived handlers authenticate a fresh bundle differently:

| Concern                                | L2 (`L2InteropHandler`)                           | L1 (`L1InteropHandler`)                               |
| -------------------------------------- | ------------------------------------------------- | ----------------------------------------------------- |
| supported route                        | atomic L2 -> L2                                   | L2 -> L1 withdrawal                                   |
| proof entry points                     | `executeAtomicBundle` / `verifyAtomicBundle`      | `executeBundle` / `verifyBundle`                      |
| proof                                  | `AtomicFinalityProof` through `AtomicFlowManager` | `MessageInclusionProof` through `MessageRoot`         |
| `_handleCallValue`                     | pulls value from the `BaseTokenHolder` (`give`)   | requires zero value (`InteropWithdrawalNonZeroValue`) |
| `_expectedDestinationBaseTokenAssetId` | NTV `BASE_TOKEN_ASSET_ID`                         | L1 ETH asset ID                                       |
| execution pause                        | none                                              | owner-controlled pausable gate                        |
| call target                            | bundle-selected ERC-7786 recipient                | canonical L1 asset router only                        |

Before verification or execution, `_validateBundleDestinationContext` checks
`destinationChainId == block.chainid` and the expected destination base-token asset ID. On L1 it also
binds `sourceChainId` to the proof's chain ID. On L2, source-chain authenticity comes from the atomic
proof's source-bound IMT paths; passing the bundle's own source ID into the common context check is
only a self-consistency step.

### Verification

Verification proves a bundle without executing it, changes `Unreceived` to `Verified`, and enables
unbundling. It is permissionless and does not move assets. It rejects a bundle with any call whose
header this release cannot execute (`InvalidInteropCallVersion`, `ShadowAccountNotSupported`), since
unbundling could only cancel or skip such calls. Such a bundle stays `Unreceived`: none of its calls
can run or be cancelled. Only a non-canonical sender can produce one, since `InteropCenter` always
writes a supported header.

- `L2InteropHandler.verifyAtomicBundle` calls `AtomicFlowManager.requireFlowFinalized`, proving every
  leg of the flow committed in its declared source-chain tree before the deadline.
- `L1InteropHandler.verifyBundle` substitutes `BUNDLE_IDENTIFIER || bundle` into the supplied message,
  requires its sender to be `L2_INTEROP_CENTER_ADDR`, and proves inclusion through `MessageRoot`.

### Execution

`executeAtomicBundle` on L2 and `executeBundle` on L1 execute **all** calls atomically: if any call
fails, the transaction reverts. They accept `Unreceived` (prove inline) or `Verified` (reuse the prior
proof); any other status reverts with `BundleAlreadyProcessed`. If `executionAddress` is set, only that
address on this chain (or a chain-wildcard address), or the handler itself on the rescue path, may
execute. Empty means permissionless.

Following CEI, the handler marks the bundle `FullyExecuted` and every call `Executed` before any
external call. It delivers each call through `IERC7786Recipient.receiveMessage{value}` and requires the
correct selector. L2 obtains call value from `BaseTokenHolder`; L1 rejects non-zero call value.

### Unbundling (`unbundleBundle`)

A more flexible processing/cancellation path: the caller provides a desired `CallStatus[]` (same length as the bundle's calls — a guard against unintended unbundling), and per call requests `Executed` (only if currently `Unprocessed`), `Cancelled` (only if not already `Executed`; idempotent if already cancelled), or skip. It can be invoked multiple times until all calls are processed. Only allowed from status `Verified` or `Unbundled` — the first unbundling requires prior verification, which validates bundle correctness; no destination-context re-validation is needed afterwards because every context input is immutable once verified (chain IDs are committed in the bundle hash; the chain's base-token asset ID is set-once). Permission mirrors execution but uses `unbundlerAddress` (which is always non-empty).

### `receiveMessage` rescue path

The handler itself implements `IERC7786Recipient.receiveMessage`, callable **only by itself** (i.e. only as a call inside an executing bundle). Its purpose is a rescue mechanism for a contract executor/unbundler pinned to another chain: on the supported L2 -> L2 path it sends another atomic bundle whose call payload is `abi.encodeCall` of `executeAtomicBundle`, `verifyAtomicBundle`, or `unbundleBundle`. `receiveMessage` rejects any value (`NonEmptyMsgValue`). The handler validates the cross-chain sender against the bundle's `executionAddress`/`unbundlerAddress` (verification is permissionless) and then self-calls the target function, which skips its own permission check because `msg.sender == address(this)`. The L1 handler retains analogous selector dispatch for compatibility, but the current send restrictions provide no general L2 -> L1 rescue-message path. Changing a dispatched selector makes rescue messages already sent with the old one unexecutable, so a selector may only change while no such message can be in flight. v36 changes the `executeAtomicBundle` and `verifyAtomicBundle` selectors (`AtomicFlowPreimage` gained `legDestinationChainIds`), so no rescue message carrying the old ones may be pending for a chain when it upgrades.

### L1 specifics (`L1InteropHandler`)

`L1InteropHandler` accepts exactly one asset-withdrawal call resolving to the canonical L1 asset
router's `finalizeDeposit`. The router target is pinned again during execution, even though the source
send path already enforces it. The handler is pausable so withdrawals can be halted; verification
remains available while paused because it only records a proof. The zero-value rule is likewise
enforced both at send (`NonZeroValueToL1NotSupported`) and receive
(`InteropWithdrawalNonZeroValue`).

## Atomic bundles

An atomic bundle is a leg of an **atomic interop flow** (L2↔L2 only), marked with the `atomicBundle` attribute. The atomic protocol itself (IMT commitments, proofs, timeout) is described in {protocol-docs/atomicity/README.md}; this section covers the interop-side integration:

- **Send side**: instead of publishing to L1, `_dispatchBundle` commits the leg via `AtomicFlowManager.append`: the leg is recorded and the chain's last local step inserts its participation value into the interop IMT ([acceptance](./atomicity/acceptance.md)) (source-side funds are still collected by the normal send machinery — `initiateIndirectCall` burns for _indirect_ asset-transfer calls, while a direct call's `interopCallValue` is collected by `_ensureCorrectTotalValue` through the `BaseTokenHolder` or the asset router; a fund-free direct call burns nothing). The `AtomicSend` metadata (`AtomicFlowPreimage` = preimage `version`, deadline, settlement-layer chain ID, leg bundle hashes, leg source and destination chain IDs; plus `lowNullifierIndex` and `isAtomic`) travels out-of-band and never enters the bundle, keeping `bundleHash` independent of the preimage. The `AtomicFlowManager` recomputes `flowId = keccak256(abi.encode(preimage))` and requires the sent bundle's hash to be one of its legs with this chain as the declared source and the bundle's destination as the declared destination — so if the hash obtained from `previewMessageHash` / `previewBundleHash` was wrong or went stale (e.g. an upgrade changed the bundle encoding), the whole send reverts and nothing is burned, instead of committing a leg under a `flowId` that could neither finalize nor be refunded.
- **Execution side**: `L2InteropHandler.executeAtomicBundle(bundle, AtomicFinalityProof)` mirrors `executeBundle`, but the L1-message inclusion proof is replaced by the **atomicity gate** `AtomicFlowManager.requireFlowFinalized`: proof that _every_ commitment of the flow (each leg's commit value, or each participating chain's participation value for an accepted flow) was in its chain's IMT before the deadline, and that this bundle is one of the legs. Replay is prevented by marking `FullyExecuted` (CEI) before calls run. The source chain ID used for destination-context validation is the bundle's own field; the cross-chain binding comes from the IMT inclusion proofs.
- **Atomic verification**: `verifyAtomicBundle(bundle, AtomicFinalityProof)` runs the same atomicity gate without executing the calls, marking the bundle `Verified` and enabling the verify→unbundle flow. `executeAtomicBundle` therefore accepts a bundle that is already `Verified` and **skips** the gate in that case (it was checked at verify time) — the accepted statuses are `Unreceived` and `Verified`, not `Unreceived` alone. Note this is what makes an atomic bundle partially executable: once `Verified`, individual calls can be executed or `Cancelled` via [`unbundleBundle`](#unbundling-unbundlebundle), so the atomicity gate governs whether execution is _permitted_, not that every call runs (see {protocol-docs/atomicity/security.md#guarantees}).
- **Settlement layer**: the IMT proofs are authenticated against the imported interop root, but atomic interop is **L1-only in this release**: `AtomicFlowManager` rejects any flow whose `settlementLayerChainId` is not the L1 chain id (`ManagerSettlementLayerNotL1`) on send, finality and refund alike (see {protocol-docs/atomicity/security.md#trust-assumptions}).
- **Timeouts**: if a flow misses its deadline, recovery is best-effort via `AtomicFlowManager._recoverBundle` / `IAtomicRecoverable.recoverAtomicCall`. This is why _indirect_ calls may not carry `interopCallValue` (see [Restrictions](#restrictions)) — recovery returns value to `InteropCall.from`, the asset router for an indirect call, never the payer; direct calls may carry value and are refunded through `bridgehubRecoverBaseToken`. L1 destinations are banned because L1 has no atomic execution, so the only outcome would be a timeout refund, while L2→L1 withdrawal accounting must stay append-only and never revertable.

## Initialization and versioning notes

- `InteropCenter.initL2` is a one-shot initializer called by the complex upgrader. Because the `InteropCenter` is introduced in v31, it runs for both new chains (genesis) and chains upgraded to v31; in both cases storage is fresh (the SystemProxy is freshly deployed). After v31 it must never be called again (`reentrancyGuardInitializer` + `_disableInitializers` guards). It sets `L1_CHAIN_ID`, the owner, `ZK_TOKEN_ASSET_ID` (must be non-zero; anyone updating it later must also update the cached `zkToken` address) and the default `ZK_INTEROP_FEE`.
- `L2InteropHandler.initL2` only locks the reentrancy guard (the handler holds no configurable state); `L1InteropHandler` is initialized behind its proxy with an owner for pause control, and its implementation is locked in the constructor.
- `L1_CHAIN_ID` always refers to the base-most L1, on whichever layer the contract is deployed.
- Deprecated storage slots retained for layout compatibility: `InteropCenter.__DEPRECATED_interopBundleNonce`, `InteropHandlerBase.__DEPRECATED_L1_CHAIN_ID` (the handler now operates on `block.chainid`).
- `InteropCenter` is not pausable: it keeps the `PausableUpgradeable` inheritance (and its storage) for potential future use, but exposes no `pause`/`unpause` and gates no entry point on it. An L2 chain is stopped through the L1 freezing mechanism instead (see the L2 pausability rule in `AGENTS.md`).

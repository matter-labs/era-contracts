# Interop gating

Interop is opt-in at two levels:

- Chains are **disabled** by default. Governance (the Bridgehub owner) enables a chain manually and one-way,
  normally only after the chain has permanently required its second proof system.
- A chain's admin chooses its interop peers on L1. Both chains of a pair must be enabled.

|                   | Disabled chain (default)                                                                                       | Enabled chain                                                                                              |
| ----------------- | -------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------- |
| L1 escrow         | capped once backfilled: the chain can withdraw only what was deposited into it ([cap](#per-chain-balance-cap)) | capped together: the enabled chains can withdraw only what was deposited into them ([pool](#interop-pool)) |
| Interop peers     | none can be whitelisted                                                                                        | enabled chains its admin whitelisted ([whitelist](#interop-peer-whitelist))                                |
| L1 asset handlers | the native token vault and the chain asset handler ([restriction](#asset-handler-restriction))                 | any                                                                                                        |

Separately, the ecosystem opts single chains into protocol features ([chain features](#chain-features)).

## Safety argument

Moving a chain's balance into the [interop pool](#interop-pool) at enabling already requires governance to trust the
chain's whole history, so forged interop state is covered by the same attestation. An enabled chain's broken prover
can lose the pool, but not the escrow of disabled chains. Before enabling, and once it is [backfilled](#backfill), a
disabled chain's broken prover can only lose funds deposited into that chain:

- the [cap](#per-chain-balance-cap) stops it from withdrawing more than was deposited into it;
- the [asset handler restriction](#asset-handler-restriction) keeps it away from L1 handlers that don't apply the cap;
- the [receive filter](#receive-filter) stops enabled chains from accepting its interop.

The [second proof system requirement](#second-proof-system-requirement) makes every batch of an enabled chain carry
both an Airbender and a ZiSK proof from then on, unless governance turns ZiSK off in an emergency. Governance may waive
the requirement for a chain it trusts for reasons checked offchain ([Enabling interop](#enabling-interop)).

## Second proof system requirement

`AdminFacet.permanentlyRequireSecondProofSystem()` is called by the chain admin on the chain's settlement layer. It
requires `getProofMode()` to be `ZKSYNC_OS_MULTI_PROOF_VERIFICATION_TYPE` (a multi-proof verifier with ZiSK enabled,
see {protocol-docs/multi-proof-verification.md}) and reverts with `NotMultiProofMode` otherwise. The requirement is
one-way (`SecondProofSystemAlreadyRequired`) and is read with `isSecondProofSystemRequired()`. Once it is set:

- **ZiSK-off is governance's.** `setProofSystemStatus(ProofSystem.Zisk, false)` is reserved for the Bridgehub owner,
  for emergencies such as a ZiSK bug. Turning ZiSK back on stays with the chain admin, except in active Priority Mode,
  where the Bridgehub owner makes every proof-system change
  ([Chain configuration in Priority Mode](system/contracts/chain_management/stage1.md#chain-configuration-in-priority-mode)).
- **Upgrades keep the second proof system.** An upgrade that installs a verifier (`BaseZkSyncUpgrade._setVerifier`,
  used by every upgrade whose target release ships a new verifier, a same-minor verifier patch included) reverts with
  `NotMultiProofMode` unless the new verifier reports multi-proof mode with no proof system disabled. The `AdminFacet` checks the chain's verifier the same way
  after every diamond cut, so an upgrade that sets the verifier another way can't drop it either.

The requirement doesn't change which proofs the chain accepts. It only takes the way back to a single proof system
out of the chain admin's hands.

## Enabling interop

`L1MessageRoot.enableInterop(chainId, requireSecondProofSystem)` is callable only by the Bridgehub owner. It
requires the chain to be registered and no longer pending its [backfill](#backfill) (`ChainBalanceBackfillPending`).
It is one-way: there is no way to disable interop again (`InteropAlreadyEnabled`). `isInteropEnabled(chainId)` reads
the result.

With `requireSecondProofSystem`, the chain must also permanently require its second proof system
(`SecondProofSystemNotRequired`) and be in multi-proof mode right now, so not during an emergency ZiSK-off
(`NotMultiProofMode`). Governance enables without it only a chain it trusts for reasons checked offchain.

These checks are necessary, not sufficient: governance enables a chain only after the checks in
[Before enabling](#before-enabling).

## Per-chain balance cap

`L1NativeTokenVault` tracks, for every disabled chain and every asset not native to that chain, what passed through
the vault since the cap was introduced:

- `chainTotalDeposited[chainId][assetId]`: everything bridged to the chain, base-token deposits included.
- `chainTotalWithdrawn[chainId][assetId]`: everything released or minted on L1 for the chain's finalized
  withdrawals and claimed failed deposits.

A withdrawal or failed-deposit claim that would make `chainTotalWithdrawn` exceed
`chainTotalDeposited + chainBalanceBackfill` reverts with `ChainBalanceExceeded`, unless the chain is pending its
[backfill](#backfill): its balance from before the upgrade is not known yet, so its withdrawals are not capped, but they
still count in `chainTotalWithdrawn`. Once the chain is enabled, its flows count in the [interop pool](#interop-pool)
instead, and these counters stop.

- Assets native to the chain are not tracked. The chain mints them anyway, so a forged withdrawal of one only
  affects the holders of that chain's token.
- On a writer source, the assets of third chains are capped through the backfill
  ([below](#the-cap-on-a-writer-source)).
- For L1-native assets, the global `bridgedOut` check ({protocol-docs/bridging.md#native-token-vault}) still applies
  first, to all chains.
- Only the vault applies the cap. Hence the [asset handler restriction](#asset-handler-restriction).

### The cap on a writer source

A [writer source](interop.md#one-way-bundles-with-a-writer-source) runs this vault, and a chain C that has it as
a writer source is registered in its Bridgehub. C sends the source two kinds of assets the source never sent it:

- tokens native to C, which are not tracked, as for any chain: the source mints them with no bound, trusting C's
  batch roots;
- bridged tokens of a third chain, which C locked for the source. They are tracked, and the cap refuses them until
  the source's owner sets C's [backfill](#backfill) for the asset. The backfill is then the most the source mints
  of that asset for C beyond what it sent to C. What the source can still mint is
  `chainBalanceBackfill + chainTotalDeposited - chainTotalWithdrawn` for C and the asset.

This uses the backfill for something it was not made for, so a writer link has these operating requirements:

- **Before the first transfer.** The source's owner sets C's backfill for an asset before C sends it. A transfer
  beyond what the source can still mint reverts on the source with `ChainBalanceExceeded`. It is not lost: it
  waits, and executes once the backfill is set or enough has gone back to C. But a one-way send is never
  refunded on C, so whoever sends from C, a client or an operator, checks what the source can still mint first.
- **Who sends toward the source.** Nothing on C refuses a send the source has no room for, and anyone who
  transacts on C can call `InteropCenter.sendBundle` toward the source. So either only parties that check the
  source first send from C, as on a chain where only the operator's own contracts transact and clients don't,
  or the chain accepts that a user's mistaken send waits on the source until its owner sets the backfill,
  possibly for good.
- **A fresh vault.** The source deploys its vault fresh. A vault upgraded in place marks every chain registered
  before the upgrade as pending its backfill, and caps none of them until the owner marks them backfilled.
- **Set once.** The backfill can never be raised, lowered or removed (`ChainBalanceBackfillAlreadySet`).
- **Bounded.** The cap adds `chainTotalDeposited` to the backfill, so a backfill of `type(uint256).max` makes
  every transfer of the asset from C overflow and revert once anything has gone back to C, for good. Set at most
  `type(uint128).max`: it is above the supply of any token, so it bounds nothing in practice, and the deposits
  can't come near the `2^256 - 2^128` left before an overflow. A smaller value limits what the source trusts
  C's batch roots with.
- **No interop for C on the source.** With interop enabled for C, C's transfers would count against the
  [interop pool](#interop-pool), and anyone could call `moveChainBalanceToInteropPool`, adding C's backfill to
  what every chain with interop can withdraw.
- **Keep the backfill.** The link depends on `setChainBalanceBackfill` and `chainBalanceBackfill` in
  `L1NativeTokenVault`, so they stay while a writer link runs, even once no chain is pending its backfill.
- **The source's own assets.** The owner sets no backfill for them: their releases stay bounded by what was
  deposited into C.
- **Two writer sources.** If C also has a writer source S1, an asset native to S1 reaches C through S1's writer.
  A backfill another source sets for that asset trusts S1's writer too, not only C's batch roots: a forged root
  of S1 mints the asset on C, and C can then lock it toward the other source.

## Interop pool

Enabled chains share one balance per asset, because interop moves tokens between them without passing L1. The vault
keeps it in the same counters as a chain's, under `INTEROP_POOL_CHAIN_ID = uint256(keccak256("interop.pool")) - 1`,
which no chain can have: the Bridgehub caps chain IDs at `type(uint48).max` (`ChainIdTooBig`).

- `chainTotalDeposited[INTEROP_POOL_CHAIN_ID][assetId]`: everything bridged to enabled chains since they were
  enabled, plus the moved balances.
- `chainTotalWithdrawn[INTEROP_POOL_CHAIN_ID][assetId]`: everything released or minted on L1 for enabled chains since
  they were enabled.

A withdrawal or failed-deposit claim from an enabled chain that would make the pool's withdrawn total exceed its
deposited total reverts with `ChainBalanceExceeded`, which then carries the pool's totals. The pool has no backfill of
its own: the moved balances bring theirs.

- Assets native to an enabled chain, the withdrawing chain included, are not tracked: interop brings them to the
  other enabled chains without passing L1, so the pool can't bound them. An asset whose origin chain is enabled
  later stops being tracked from then on.
- A chain's balance from before it was enabled stays outside the pool until
  `moveChainBalanceToInteropPool(chainId, assetId)` adds it, `chainTotalDeposited + chainBalanceBackfill -
chainTotalWithdrawn`, to the pool's deposits. A negative balance, possible only for withdrawals made while the chain
  was pending its backfill, moves zero: the pool doesn't take on the chain's deficit. Anyone can call it, once per
  chain and asset (`ChainBalanceAlreadyInInteropPool`), after the chain is enabled and once it is no longer pending
  its [backfill](#backfill) (`ChainBalanceBackfillPending`).
- Until the move, the chain's withdrawals draw only on the pool and may revert, so the chain is backfilled before
  enabling and the balance is moved right after ([Order per chain](#order-per-chain)).

## Backfill

The counters start at zero when the cap is introduced, while chains already hold escrow. The upgrade that introduces
the cap marks every chain registered so far as pending its backfill (`chainBalanceBackfillPending`), from the vault's
`initializeUpgrade`, which only the proxy admin can call (`upgradeToAndCall`), once; chains registered later are
capped from creation. The vault owner (governance) supplies a pending chain's pre-upgrade balance as
`chainBalanceBackfill[chainId][assetId]` and then closes the chain's window. A writer source also uses the backfill
for the chains it serves ([the cap on a writer source](#the-cap-on-a-writer-source)), so it outlives the upgrade:

- `setChainBalanceBackfill(chainId, assetIds, amounts)` sets the amounts, once per chain and asset
  (`ChainBalanceBackfillAlreadySet`; a zero amount leaves the asset settable). A chain's assets may take several
  calls. It refuses `INTEROP_POOL_CHAIN_ID` (`InvalidChainId`), which has no backfill.
- `markBackfilled(chainId)` ends the chain's pending state (`ChainBalanceBackfillNotPending` otherwise), which caps
  it in every asset from then on.

While a chain is pending, it is not capped ([cap](#per-chain-balance-cap)), it can't be
[enabled](#enabling-interop), and its balances can't move to the pool.
A backfill set on a chain that is not pending raises its cap at once, so governance can still add an asset it missed.
If the asset was already moved to the pool, the pool's deposits grow instead, by what the move would have added with
the backfill set: the chain's own counters no longer change once it is enabled.
The amounts are in [Backfill amounts](#backfill-amounts).

## Asset handler restriction

`L1AssetRouter` routes transfers to and from a disabled chain only to the native token vault and to the Bridgehub's
chain asset handler. Any other handler reverts with `AssetHandlerNotAllowed`. The check runs at all four entry points
(`bridgehubDepositBaseToken`, `bridgehubDeposit`, `finalizeDeposit`, `bridgeConfirmTransferResult`), and an asset
without a handler resolves to the vault.

A custom handler doesn't apply the cap, so without this check a disabled chain's broken prover could withdraw through
one what was deposited into other chains. As a side effect, a custom-handler deposit to a disabled chain can't be
withdrawn or claimed back while the chain stays disabled (see [Other limitations](#other-limitations)).

## Interop peer whitelist

`ChainRegistrationSender` keeps `interopPeerAllowed[chainId][peerChainId]` and mirrors it into each chain's
`L2Bridgehub` as `isPeerAllowed(peerChainId)`. The chain's `InteropCenter` sends only to allowed peers
(`DestinationChainNotAllowed`, {protocol-docs/interop.md}).

- **`allowInteropPeer(chainId, peerChainId)`** is callable only by `chainId`'s admin. It sets the flag and sends an
  L2 service transaction to `chainId`'s `L2Bridgehub.allowInteropPeer`, which sets `isPeerAllowed` and the peer's
  `baseTokenAssetId`.
  - Both chains must be registered and enabled (`InteropNotEnabled`). The peer can be neither the
    chain itself nor L1 (`InvalidInteropPeer`), and must have a batch in L1's message root
    ({protocol-docs/chain-lifecycle.md#interop-registration-chainregistrationsender}).
  - An allowed peer stays allowed (`InteropPeerAlreadyAllowed` on a second call) until `deregisterInteropPairs`
    removes it.
- **Consent is per side.** Each admin writes only its own chain's side, and a chain sends interop to and accepts
  it from only the peers on its own side ([receive filter](#receive-filter)). Two-way interop needs both admins,
  and a one-sided whitelist can strand flows ([K1](#k1-stuck-flows)). SDKs should check both sides on L1 before
  sending.
- **`bridgehubDeposit`** (Bridgehub two-bridges path, encoding version `0x02`, data `abi.encode(peerChainId)`)
  re-sends the registration of an allowed pair, and reverts with `InteropPeerNotAllowed` for any other pair. Anyone
  can call it, and the caller pays the L1->L2 transaction in the base token.
- **`registerChain`**, the retired consent-free registration, is removed. Its paid counterpart, deposit encoding
  version `0x01`, reverts with `UnsupportedEncodingVersion`.
- **`deregisterInteropPairs(chainRegisteredOn, chainsToDeregister)`** removes peers from one chain's L2 Bridgehub.
  It is callable by the owner and by that chain's admin (`Unauthorized` otherwise). For each peer, it clears
  `interopPeerAllowed` and sends a service transaction to `L2Bridgehub.deregisterChainForInterop`, which clears
  `baseTokenAssetId` and `isPeerAllowed`. The chain's L2 must already be upgraded, or that transaction fails. It
  refuses a peer that settles on the chain (`InvalidInteropPeer`), whose entry the chain needs as a settlement layer.
  - Its main use is the cleanup of the pairs `registerChain` registered ([Legacy registrations](#legacy-registrations)).
    Nothing depends on that cleanup: `registerChain` set only `baseTokenAssetId`, never `isPeerAllowed`, so neither
    `InteropCenter` nor the [receive filter](#receive-filter) accept a legacy pair.
  - It also removes allowed pairs, which can strand the pair's unfinalized flows ([K1](#k1-stuck-flows)). Whoever
    removes a pair is responsible for them: an admin removing its chain's pair, for its users. The admin can allow
    the pair again.
- **`L2Bridgehub.registerChainForInterop`**, the target of the retired registration, is removed too. A legacy
  registration still in the priority queue when the chain's L2 is upgraded fails there and registers nothing.
  `L2Bridgehub.allowInteropPeer` requires a non-zero `baseTokenAssetId` (`EmptyAssetId`).

## Receive filter

A chain S is **allowed** for a chain C if S is C, or if C's `L2Bridgehub.isPeerAllowed(S)` holds. C's
`AtomicFlowManager` reverts with `ManagerLegChainNotAllowed` otherwise:

- **Finality** ([`requireFlowFinalized`](./atomicity/flow.md#3-finalize--requireflowfinalized)) needs every
  commitment's chain to be allowed: all sources, or all participating chains for
  [accepted flows](./atomicity/acceptance.md).
- **Refunds** ([`authorizeRefund`](./atomicity/recovery.md#authorizerefund--claimrefund)) need the chain of the
  missing commitment to be allowed: the source for a missing commit or the chain whose participation is missing.

The filter reads the whitelist when the bundle is verified, or executed if it wasn't verified first, not when it was
sent. A bundle from a peer that is removed stays unreceived, and executes once the admin allows the peer again; one
verified before the removal still executes. `append` and `accept` also apply the filter to every chain of the flow,
each leg's source and destination, so a chain takes part only in flows it can execute and refund.

The message root can't tell enabled chains apart: L1 aggregates every L1-settled chain's batch roots, so a disabled
chain's batches are as provable as any other. The filter has to cover refunds too. Otherwise a disabled chain's
broken prover could forge "present" toward one chain and "absent" toward another, so that one chain finalizes the
flow while another refunds it, and a leg is paid twice.

## Chain features

Some protocol features are opt-in per chain, so that the ecosystem knows which chains use them and can change or
remove a feature that turns out not to be needed. `ChainRegistrationSender` keeps `isChainFeatureEnabled` per chain
and per feature id, a `bytes32` the feature's consumer defines. Only the owner or the Bridgehub admin sets it, with
`setChainFeatureEnabled`; a chain that wants a feature asks for it offchain, as for enabling interop.

Each change of `isChainFeatureEnabled` is also sent to the chain's own `L2Bridgehub` as a service transaction
(`setChainFeatureEnabled`), where the chain's contracts read it with `L2Bridgehub.isChainFeatureEnabled`. A chain
only ever reads its own features, so nothing is sent to other chains. A feature gates only what the chain itself
does; a chain never has to know whether its peers enabled one.

The service transaction would fail on a chain whose L2 doesn't have `setChainFeatureEnabled` yet, leaving the
feature off on L2 while L1 shows it enabled. So `setChainFeatureEnabled` reverts with `ChainFeaturesNotSupported`
while the chain's diamond reports an older protocol version than `CHAIN_FEATURES_MIN_PROTOCOL_VERSION`. Once it
reports that version, the chain's L2 runs the upgrade transaction before any later service transaction. Calling
`setChainFeatureEnabled` again sends the value again.

A feature brings its id, by convention the `keccak256` of its name, and the check that reads it with the upgrade that
ships it, without changing `ChainRegistrationSender` or `L2Bridgehub`. Neither checks the id, so setting one that
nothing reads has no effect. The gated features:

| Feature id                                                         | Gates                                                                                                                                                                                                  |
| ------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `INTEROP_ROOT_WRITERS_FEATURE` (`keccak256("InteropRootWriters")`) | the chain's interop root writers ({protocol-docs/interop.md#interop-root-writers}), and its interop counterparts for a writer source ({protocol-docs/interop.md#one-way-bundles-with-a-writer-source}) |
| `L1_TO_L2_INTEROP_FEATURE` (`keccak256("L1ToL2Interop")`)          | the chain's interop counterparts for its own L1 ([below](#one-way-bundles-from-an-l1))                                                                                                                 |

## One-way bundles from an L1

One-way bundles from an L1 to a chain ({protocol-docs/interop.md#one-way-bundles-from-an-l1}) are off for every
chain until three switches are set, by two parties:

| Switch                                        | Where                                     | Who                                                                  |
| --------------------------------------------- | ----------------------------------------- | -------------------------------------------------------------------- |
| the chain feature `L1_TO_L2_INTEROP_FEATURE`  | `ChainRegistrationSender`, then the chain | the owner or the Bridgehub admin                                     |
| the chain's interop counterparts for L1       | `ChainRegistrationSender`, then the chain | the chain's admin, once the feature is enabled                       |
| `L1InteropCenter.destinationEnabled[chainId]` | L1                                        | the owner of the `L1InteropCenter`; the chain's admin can disable it |

- The first two reach the chain as service transactions and need the chain to run v0.37.0
  (`INTEROP_COUNTERPARTS_MIN_PROTOCOL_VERSION`, `InteropCounterpartsNotSupported`). Without counterparts the chain
  executes no bundle (`InteropCounterpartsNotSet`), and it also re-reads the feature at execution
  (`ChainFeatureNotEnabled`), so each party has a switch that stops the bundles already sent. The owner and the
  Bridgehub admin can remove the counterparts too.
- The third stops new sends on L1; the chain's admin can switch it off as well, but only the owner switches it on.
  **Enable a destination only after its counterparts are set**: a bundle sent before waits on the chain until they
  are, and a bundle has no refund. Sends also stop while the chain's deposits are paused for a migration.
- The order is: the chain on v0.37.0, the feature, the counterparts, then the destination.

Dormancy. After the upgrade, on a chain where nothing was set: `L2CounterpartInteropHandler.executeBundle` reverts at the
counterparts lookup; the `InteropCenter` has no new destination, since a non-atomic send to anything but L1 still
reverts with `NonAtomicSendUnsupported`; `L2AssetRouter` keeps its sender rule and its destination; the asset
tracker's rules of writer links read `isWriterSource`, false for every chain. The cost is two static calls on an
atomic asset transfer, at the send and again at the receive: the asset router reads the counterparts and the asset
tracker reads `isWriterSource`, at the receive only for an asset not native to the sending chain. A deposit from L1 and a withdrawal to L1 of an asset of L1 or of the chain itself
make no extra call. On L1,
`sendLocalMessage` and `L1AssetRouter.initiateIndirectCall` each accept one caller, and that caller sends to no
chain.

What a bundle from L1 bypasses, compared to a deposit through the Bridgehub. It mints the same token with the same
accounting ({protocol-docs/bridging.md#one-way-bundles-and-the-deposit-accounting}), but it is not a priority
transaction:

- the chain's **transaction filterer** is not consulted. A chain that relies on one to control what is deposited
  must not set the counterparts;
- pausing the Bridgehub does not stop it; pausing the `L1InteropCenter` or the `L1AssetRouter` does;
- the chain's node chooses when to import an L1 root and whether to include the execution: there is no forced
  inclusion. The bundle stays executable by anyone.

A writer source has the same switches on its own side of the link, with the roles of its own deployment; on the
chain's side the feature is `INTEROP_ROOT_WRITERS_FEATURE` and the counterparts come second to the writer
({protocol-docs/interop.md#counterpart-addressing}).

## Governance procedure

### Legacy registrations

The removed `registerChain` registered pairs without consent. Once a chain's L2 is upgraded, its `InteropCenter`
no longer sends to them ([whitelist](#interop-peer-whitelist)), so they are cleanup, not a safety issue: clear them
with `deregisterInteropPairs` in the first governance transaction after the chain's upgrade. Governance enables a chain
only once every legacy pair involving it is cleared; this order is enforced offchain. To find them:

1. list the L1 priority transactions that call the retired `registerChainForInterop(uint256,bytes32)` selector;
2. cross-check each pair against `baseTokenAssetId` on the target chain's `L2Bridgehub`.

### Backfill amounts

For each chain D and each asset not native to D, the backfill is the sum of two parts:

- **Pre-upgrade L1 flows:** deposits, minus finalized withdrawals, minus claimed failed deposits, up to the core
  upgrade transaction.
- **D's net interop:**
  - subtract every leg D appended;
  - credit the legs to D whose flow is final;
  - credit a timed-out leg only if it is in D's subtracted set;
  - count only evidence from roots that governance trusts.

D appends legs to legacy peers until its L2 upgrade, and to no one from then until it is enabled. So set D's
backfill only after D's upgrade. Otherwise the legs appended in between are never subtracted, and D's cap becomes
unbacked.

### Before enabling

Before `enableInterop(X)`:

- confirm on L2 that every [legacy pair](#legacy-registrations) involving X is cleared;
- wait for X's second proof system requirement, unless governance waives it;
- check X's whole history:
  - the proof modes since the upgrade (no single-proven batches is recommended);
  - the interop X finalized or refunded while it was disabled;
- set X's backfill for every asset X holds, then mark X backfilled (`enableInterop` refuses X until then).

### Order per chain

1. Chain upgrade.
2. Governance deregisters the chain's legacy pairs.
3. Governance sets the chain's backfill and marks it backfilled.
4. The admin turns ZiSK on and calls `permanentlyRequireSecondProofSystem`.
5. Governance calls `enableInterop`.
6. Anyone calls `moveChainBalanceToInteropPool` for each asset the chain holds.
7. The admin calls `allowInteropPeer` for each peer.

## Known issues

### K1: stuck flows

A flow gets stuck when a chain's [receive filter](#receive-filter) refuses one of the flow's chains. With every
commitment present, that chain can't finalize the flow; with one missing, a committed leg on that chain can't be
refunded. `append` and `accept` apply the filter to every chain of the flow, so a chain that refuses another never
takes a step in the flow: it times out, and the chains that did take a step refund. Causes:

- a pair removed after a chain committed or accepted a leg of the flow;
- a `0x01` flow sent before this release with a one-sided whitelist, or with a leg from a chain that the
  destination doesn't whitelist;
- legacy flows that involve a chain that stays disabled.

SDKs should check both whitelists on L1 before sending.

### K2: undetermined backfill credits

A [backfill credit](#backfill-amounts) that depends on a chain that stays disabled may never be determined. Since the
backfill of an asset is set once, governance either includes it at its own risk or leaves it out, and then the
affected users can't withdraw it.

### Other limitations

- Enabled chains stay in the pool, even after an emergency ZiSK-off.
- Assets native to an enabled chain are not tracked by the pool ([interop pool](#interop-pool)).
- Pre-upgrade history is trusted.
- A chain registered before the upgrade is not capped until governance marks it backfilled, so governance does that
  soon after the chain's upgrade.
- The CTM, the upgrade contracts and the verifier code are trusted.
- Disabled chains' L2->L1 messages stay verifiable, so apps that accept them take on that chain's prover risk.
- Custom-handler deposits to disabled chains would be stranded ([restriction](#asset-handler-restriction)). There
  are none on mainnet.

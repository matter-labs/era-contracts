# Interop gating

Interop is opt-in at two levels:

- Chains are **disabled** by default. Governance (the Bridgehub owner) enables a chain manually and one-way, only
  while the chain uses a [publishing DA pair](#publishing-da-requirement), and normally only after it has
  permanently required its second proof system.
- A chain's admin chooses its interop peers on L1. Both chains of a pair must be enabled.

|                   | Disabled chain (default)                                                                       | Enabled chain                                                                                              |
| ----------------- | ---------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------- |
| L1 escrow         | capped: the chain can withdraw only what was deposited into it ([cap](#per-chain-balance-cap)) | capped together: the enabled chains can withdraw only what was deposited into them ([pool](#interop-pool)) |
| Interop peers     | none can be whitelisted                                                                        | enabled chains its admin whitelisted ([whitelist](#interop-peer-whitelist))                                |
| L1 asset handlers | the native token vault and the chain asset handler ([restriction](#asset-handler-restriction)) | any                                                                                                        |

Enabling a chain is one of the ecosystem's per-chain switches, which all go through `ChainRegistrationSender`
([Chain features](./chain-features.md)).

## Safety argument

Moving a chain's balance into the [interop pool](#interop-pool) at enabling already requires governance to trust the
chain's whole history, so forged interop state is covered by the same attestation. An enabled chain's broken prover
can lose the pool, but not the escrow of disabled chains. Before enabling, a disabled chain's broken prover can only
lose funds deposited into that chain:

- the [cap](#per-chain-balance-cap) stops it from withdrawing more than was deposited into it;
- the [asset handler restriction](#asset-handler-restriction) keeps it away from L1 handlers that don't apply the cap;
- the [receive filter](#receive-filter) stops enabled chains from accepting its interop.

The [second proof system requirement](#second-proof-system-requirement) makes every batch of an enabled chain carry
both an Airbender and a ZiSK proof from then on, unless governance turns ZiSK off in an emergency. Governance may waive
the requirement for a chain it trusts for reasons checked offchain ([Enabling interop](#enabling-interop)).

## Second proof system requirement

`AdminFacet.permanentlyRequireSecondProofSystem()` is called by the chain admin on the chain's settlement layer. It
requires `getProofMode()` to be `ZKSYNC_OS_MULTI_PROOF_VERIFICATION_TYPE` (a multi-proof verifier with ZiSK enabled,
see {docs/multi-proof-verification.md}) and reverts with `NotMultiProofMode` otherwise. The requirement is
one-way (`SecondProofSystemAlreadyRequired`) and is read with `isSecondProofSystemRequired()`. Once it is set:

- **ZiSK-off is governance's.** `setProofSystemStatus(ProofSystem.Zisk, false)` is reserved for the Bridgehub owner,
  for emergencies such as a ZiSK bug. Turning ZiSK back on stays with the chain admin, except in active Priority Mode,
  where the Bridgehub owner makes every proof-system change
  ([Chain configuration in Priority Mode](system/contracts/chain_management/stage1.md#chain-configuration-in-priority-mode)).
- **Upgrades keep the second proof system.** An upgrade that installs a verifier (`BaseZkSyncUpgrade._setVerifier`,
  used by every upgrade whose target release ships a new verifier, a same-minor verifier patch included) reverts with
  `NotMultiProofMode` unless the new verifier reports multi-proof mode with no proof system disabled. The `AdminFacet` checks the chain's verifier the same way
  after every diamond cut, so an upgrade that sets the verifier another way can't drop it either.
- **Releases keep the second proof system too.** The chain-side check can only refuse. Once any chain of a CTM holds
  the requirement, every later release of that CTM must ship a multi-proof verifier, or the CTM commits an edge those
  chains can never cross. Nothing on L1 knows about the lock, so `protocol-ops` package verification enforces it before
  the vote: it refuses a transition whose target release's verifier is not multi-proof (`getProofMode(0)`) when the
  departing release's is. A chain can only take the requirement on a multi-proof verifier, so keeping the proof mode
  across every edge keeps it for every locked chain.

The requirement doesn't change which proofs the chain accepts. It only takes the way back to a single proof system
out of the chain admin's hands.

## Publishing DA requirement

A refund needs the leaf set of the source chain's interop commitment tree. Batches commit to the leaves
as L2->L1 logs. The logs reach L1 only with a DA validator pair that publishes them. A validium pair
(`ValidiumL1DAValidator` with `EMPTY_NO_DA`) publishes nothing.
See [Data availability](./atomicity/security.md#data-availability).

The requirement follows the interop flag. While `isChainFeatureEnabled(chainId, INTEROP_FEATURE)` is set,
`setDAValidatorPair`, and a scheduled chain config update that lists the DA pair, accept only pairs the
`RollupDAManager` allows (`PublishingDANotAllowed`), as they already do for a permanent rollup
(`InvalidDAForPermanentRollup`). Interop can't be disabled, so neither can the requirement.

The requirement leaves the pubdata content configurable. With `PubdataContent.LOGS_ONLY` only the L2->L1 log
region, IMT leaves included, has to be published, and state diffs stay off L1.

Enabling interop checks the chain's current pair ([Enabling interop](#enabling-interop)). Chains enabled before
v0.36.0 kept their flag without that check, and facets from before v0.36.0 don't read the flag, so until it upgrades
such a chain can switch to any pair. The v0.36.0 chain upgrade engine (`V36Upgrade`) therefore refuses a chain with
interop enabled whose pair the `RollupDAManager` of the AdminFacet it installs doesn't allow (`PublishingDANotAllowed`):
such a chain switches to an allowed pair before it upgrades. `protocol-ops` refuses to schedule or prepare its upgrade
until it has ([Per chain](./ecosystem-upgrade.md#6-per-chain)).

From v0.36.0 on, the AdminFacet runs the check after every diamond cut, later chain upgrades and the `ChainTypeManager`
owner's direct `executeUpgrade` included, so later engines don't repeat it. Such a cut reverts on an enabled chain whose
pair the `RollupDAManager` in place after it doesn't allow: the cut installs an AdminFacet over another manager, or the
manager's owner disallowed the pair since. The way out is a pair that manager allows. The chain's admin can switch to one
first, if its current `RollupDAManager` allows it too (the v0.36.0 facets check that). Otherwise that manager's owner
allows the chain's pair, or the cut's initializer writes an allowed one (the check runs after it).

The setters, a scheduled update and the check after a cut all read the `RollupDAManager` the diamond's
`getRollupDAManager()` returns, not the one of the facet running them. A cut can route single selectors, so this keeps a
cut that moves only some of the AdminFacet's selectors to a facet over another manager from leaving them on different
managers.

## Enabling interop

The Bridgehub owner enables interop for a chain with
`ChainRegistrationSender.setChainFeatureEnabled(chainId, INTEROP_FEATURE, true)` ([Chain features](./chain-features.md)).
The sender requires the chain to be registered. Enabling is one-way: there is no way to disable interop again
(`InteropCannotBeDisabled`, and `InteropAlreadyEnabled` on a second call). The sender keeps the flag, and
`isChainFeatureEnabled(chainId, INTEROP_FEATURE)` reads it
([Upgrading to v0.36.0](./chain-features.md#upgrading-to-v0360)).

The chain must run v0.36.0 facets or later (`ProtocolVersionTooLowForInterop`), since earlier ones don't read the
flag, and use a DA validator pair its `RollupDAManager` allows (`DAValidatorPairNotAllowed`). From then on it can't
leave the allowed pairs ([publishing DA requirement](#publishing-da-requirement)). The waiver below covers neither.

The chain must also permanently require its second proof system (`SecondProofSystemNotRequired`) and be in
multi-proof mode right now, so not during an emergency ZiSK-off (`NotMultiProofMode`). Governance can waive both for
a chain it trusts for reasons checked offchain, by setting `INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE` for the chain
before enabling it. The waiver then stays readable as a record of whether governance skipped those checks; it is
unset for chains enabled before v36.

These checks are necessary, not sufficient: governance enables a chain only after the checks in
[Before enabling](#before-enabling).

## Per-chain balance cap

`L1NativeTokenVault` tracks, for every disabled chain and every asset not native to that chain, what passed through
the vault since the cap was introduced:

- `chainTotalDeposited[chainId][assetId]`: everything bridged to the chain, base-token deposits included.
- `chainTotalWithdrawn[chainId][assetId]`: everything released or minted on L1 for the chain's finalized
  withdrawals and claimed failed deposits.

A withdrawal or failed-deposit claim that would make `chainTotalWithdrawn` exceed
`chainTotalDeposited + chainBalanceBackfill` reverts with `ChainBalanceExceeded`. Once the chain is enabled, its
flows count in the [interop pool](#interop-pool) instead, and these counters stop.

- Assets native to the chain are not tracked. The chain mints them anyway, so a forged withdrawal of one only
  affects the holders of that chain's token.
- For L1-native assets, the global `bridgedOut` check ({docs/bridging.md#native-token-vault}) still applies
  first, to all chains.
- Only the vault applies the cap. Hence the [asset handler restriction](#asset-handler-restriction).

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
chainTotalWithdrawn`, to the pool's deposits. A negative balance, possible only for withdrawals made while v0.35.0
  left the chain uncapped ([backfill](#backfill)), moves zero: the pool doesn't take on the chain's deficit. Anyone can
  call it, once per chain and asset (`ChainBalanceAlreadyInInteropPool`), after the chain is enabled.
- Until the move, the chain's withdrawals draw only on the pool and may revert, so the chain is backfilled before
  enabling and the balance is moved right after ([Order per chain](#order-per-chain)).

## Backfill

The counters started at zero when v0.35.0 introduced the cap, while chains already held escrow. v0.35.0 left every
chain registered by then uncapped, as pending its backfill, until the vault owner (governance) supplied its
pre-upgrade balance as `chainBalanceBackfill[chainId][assetId]` and marked it backfilled. v0.36.0 drops the pending
state and caps every chain, so governance finishes every v0.35.0 backfill before the v0.36.0 core upgrade, whose
prepare refuses while the vault still marks any chain pending. The order for a chain registered before v0.35.0 is:

1. the v0.35.0 core upgrade, which starts the counters;
2. the chain's v0.35.0 upgrade, including its L2 part, after which the chain sends no more legs to legacy peers;
3. governance sets the chain's backfill for every asset it holds, and marks the chain backfilled;
4. the v0.36.0 core upgrade, once every chain is through step 3;
5. the chain's v0.36.0 upgrade.

An asset whose backfill was missed is then capped at what was deposited since v0.35.0. The cap counts every withdrawal
of the asset, so withdrawals of the older escrow use it up, and then withdrawals of new deposits revert with
`ChainBalanceExceeded` too. If the chain is enabled for interop before the backfill is set, its withdrawals draw on the
[interop pool](#interop-pool) instead, and withdrawals from other enabled chains can revert. Both last until governance
sets the backfill and, on an enabled chain, the asset is moved with `moveChainBalanceToInteropPool`. Nothing is lost.

`setChainBalanceBackfill(chainId, assetIds, amounts)` sets the amounts, once per chain and asset
(`ChainBalanceBackfillAlreadySet`; a zero amount leaves the asset settable). A chain's assets may take several calls.
It refuses `INTEROP_POOL_CHAIN_ID` (`InvalidChainId`), which has no backfill. A backfill raises the chain's cap at
once, so governance can still add an asset it missed. If the asset was already moved to the pool, the pool's deposits
grow instead, by what the move would have added with the backfill set: the chain's own counters no longer change once
it is enabled.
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
(`DestinationChainNotAllowed`, {docs/interop.md}).

- **`allowInteropPeer(chainId, peerChainId)`** is callable only by `chainId`'s admin. It sets the flag and sends an
  L2 service transaction to `chainId`'s `L2Bridgehub.allowInteropPeer`, which sets `isPeerAllowed` and the peer's
  `baseTokenAssetId`.
  - Both chains must be registered and enabled (`InteropNotEnabled`). The peer can be neither the
    chain itself nor L1 (`InvalidInteropPeer`), and must have a batch in L1's message root
    ({docs/chain-lifecycle.md#interop-registration-chainregistrationsender}).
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

- **L1 flows before the cap:** deposits, minus finalized withdrawals, minus claimed failed deposits, up to the
  v0.35.0 core upgrade transaction.
- **D's net interop:**
  - subtract every leg D appended;
  - credit the legs to D whose flow is final;
  - credit a timed-out leg only if it is in D's subtracted set;
  - count only evidence from roots that governance trusts.

D appends legs to legacy peers until its v0.35.0 L2 upgrade, and to no one from then until it is enabled. So set D's
backfill only after that upgrade ([order](#backfill)). Otherwise the legs appended in between are never subtracted, and
D's cap becomes unbacked.

### Before enabling

Before enabling interop for X:

- confirm on L2 that every [legacy pair](#legacy-registrations) involving X is cleared;
- check that no [scheduled chain config update](./chain-config.md#scheduled-configuration-updates) of X lists a DA
  validator pair the `RollupDAManager` doesn't allow: once X is enabled it can't be applied, and the node holds X's
  commits until it is;
- wait for X's second proof system requirement, unless governance waives it;
- check X's whole history:
  - the proof modes since the upgrade (no single-proven batches is recommended);
  - the interop X finalized or refunded while it was disabled;
  - the DA validator pairs X used: the enabling check reads only the current one, and the commitment tree leaves of
    batches settled on a validium pair aren't on L1 ([data availability](./atomicity/security.md#data-availability));
- check that X's backfill is set for every asset X holds.

### Order per chain

This order starts after the v0.36.0 core upgrade, so a chain registered before v0.35.0 already has its
[backfill](#backfill). An asset that was missed is set before step 4.

1. Chain upgrade.
2. Governance deregisters the chain's legacy pairs.
3. If its DA validator pair isn't one the `RollupDAManager` allows, the admin sets one that is. The admin then turns
   ZiSK on and calls `permanentlyRequireSecondProofSystem`.
4. Governance enables interop for the chain through `ChainRegistrationSender`.
5. Anyone calls `moveChainBalanceToInteropPool` for each asset the chain holds.
6. The admin calls `allowInteropPeer` for each peer.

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
- Chains enabled before v0.36.0 kept their flag without the [publishing DA](#publishing-da-requirement) check.
  Until such a chain upgrades, its facets let it switch to a pair the `RollupDAManager` doesn't allow; its upgrade
  refuses to run until it switches back.
- Assets native to an enabled chain are not tracked by the pool ([interop pool](#interop-pool)).
- Pre-upgrade history is trusted.
- The CTM, the upgrade contracts and the verifier code are trusted.
- Disabled chains' L2->L1 messages stay verifiable, so apps that accept them take on that chain's prover risk.
- Custom-handler deposits to disabled chains would be stranded ([restriction](#asset-handler-restriction)). There
  are none on mainnet.

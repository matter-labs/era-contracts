# Chain features

Some protocol features are opt-in per chain, so that the ecosystem knows which chains use them and can change or
remove a feature that turns out not to be needed. `ChainRegistrationSender` is the one place where the ecosystem turns
a feature on or off for a chain, and where the result can be read:

- `setChainFeatureEnabled(chainId, feature, enabled)` sets a feature for a registered chain and emits
  `ChainFeatureSet`.
- `isChainFeatureEnabled(chainId, feature)` reads it. It is `false` for a feature the sender does not know.

A chain that wants a feature asks for it offchain; its admin cannot set one. Some features gate an option that the
chain's admin sets itself: turning the option on reverts with `ChainFeatureNotEnabled` unless the feature is enabled,
and turning it off never needs the feature.

## Rules

A feature id is a `bytes32`, the `keccak256` of the feature's name (`ChainFeatures.sol`). The sender knows a fixed
list of features and reverts with `UnknownChainFeature` for any other id, so a mistyped id fails and nobody can set
a future feature before its rules exist. Each feature has its own rules (`ChainFeatureRules`):

| Rule             | Meaning                                                                                   |
| ---------------- | ----------------------------------------------------------------------------------------- |
| `governanceOnly` | Only the Bridgehub owner can set it. Otherwise the Bridgehub admin can too.               |
| `sentToL2`       | Each change is also sent to the chain's own L2 Bridgehub ([below](#features-sent-to-l2)). |

The authorities are the Bridgehub's owner and admin, not the sender's own owner. Interop was enabled by the Bridgehub
owner before v36, so its authority does not move.

## Features

| Feature                    | Id                                           | Set by         | Sent to L2 | Stored by       |
| -------------------------- | -------------------------------------------- | -------------- | ---------- | --------------- |
| Interop                    | `INTEROP_FEATURE`                            | owner          | no         | `L1MessageRoot` |
| Second proof system waiver | `INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE` | owner          | no         | the sender      |
| Validium                   | `VALIDIUM_FEATURE`                           | owner or admin | no         | the sender      |
| Transaction filtering      | `TRANSACTION_FILTERING_FEATURE`              | owner or admin | no         | the sender      |
| ZKsync OS L1 tx filtering  | `ZKSYNC_OS_L1_TX_FILTERING_FEATURE`          | owner or admin | no         | the sender      |
| Unbundling                 | `UNBUNDLING_FEATURE`                         | owner or admin | yes        | the sender      |

- **Interop.** The sender calls `L1MessageRoot.enableInterop`, which only the sender can call; the message root runs
  the remaining checks and keeps the flag. Interop can't be disabled (`InteropCannotBeDisabled`). See
  [Enabling interop](./interop-gating.md#enabling-interop).
- **Second proof system waiver.** Lets interop be enabled for a chain that has not permanently required its second
  proof system. It is frozen once interop is enabled (`InteropAlreadyEnabled`).
- **Validium.** Lets the chain's admin set a DA validator pair that the chain's `RollupDAManager` does not allow
  (`setDAValidatorPair`), or a pubdata content other than `FULL_PUBDATA` (`setPubdataContent`). A permanent rollup
  still cannot leave its rollup pairs. `RegisterZKChain` enables it for a chain registered in validium mode; any later
  move to validium DA, `chain upgrade --da-mode` included, needs it enabled first.
- **Transaction filtering.** Lets the chain's admin set a transaction filterer (`setTransactionFilterer`), which
  rejects L1 → L2 transactions on L1 before they are queued. The Priority Mode filterer is not gated.
  `DeployPrividiumTransactionFilterer` enables it through the Bridgehub admin (`AdminFunctions.enableTransactionFiltering`)
  before setting the filterer, so it needs that admin's key too unless the feature is already on;
  `AdminFunctions.setTransactionFilterer` needs it enabled first.
- **ZKsync OS L1 tx filtering.** Lets the chain's admin turn on ZKsync OS L1 transaction filtering
  (`setZKsyncOSL1TxFiltering`), under which the operator may reject priority transactions that are already queued
  ([L1 transaction filtering](./chain-config.md#l1-transaction-filtering)). It gives the operator a different power
  than a filterer does, so it is a feature of its own: enabling either one does not enable the other.
  `AdminFunctions.setZKsyncOSL1TxFiltering` needs it enabled first.
- **Unbundling.** Lets the chain's `L2InteropHandler` unbundle the bundles it receives, which it checks through
  `L2Bridgehub.isChainFeatureEnabled` ([Unbundling](./interop.md#unbundling-unbundlebundle)). L1 never unbundles.

On a CTM from before chain features (`ProtocolVersionFeatures.CHAIN_FEATURES`), `RegisterZKChain` and
`enableTransactionFiltering` skip the feature: the sender has no features there, and the chain doesn't check them.

## Features sent to L2

A feature that the chain's own contracts read is also sent to the chain's `L2Bridgehub` as a service transaction
(`setChainFeatureEnabled`), where they read it with `L2Bridgehub.isChainFeatureEnabled`. A chain only reads its own
features, so nothing is sent to other chains. Setting the same value again sends it again.

The service transaction would fail on a chain whose L2 doesn't have the setter yet, so the sender reverts with
`ChainFeaturesNotSupported` while the chain reports an older protocol version than
`CHAIN_FEATURES_MIN_PROTOCOL_VERSION`. A chain that reports it has already run the upgrade transaction on L2.

## Upgrading an ecosystem to v36

The v36 core upgrade swaps `ChainRegistrationSender` through its inventory row, and the `L1MessageRoot` the same way.
From then on `enableInterop` only takes the sender's call. A chain enabled before the upgrade stays enabled with
nothing migrated, since the message root still stores the flag. No other feature is enabled by the upgrade: a chain
that already uses validium DA, a transaction filterer or ZKsync OS L1 transaction filtering keeps it, and needs the
feature only to set one again. Unbundling, which chains had before v36 without a feature, is off once a chain
upgrades, and `L1InteropHandler` stops unbundling with the upgrade ([known issues](#known-issues)).

## Adding a feature

A feature comes with the upgrade that ships the code reading it:

- its id in `ChainFeatures.sol` and its rules in `ChainRegistrationSender._chainFeatureRules`, so a new
  implementation of the sender, swapped through its inventory row;
- the check where it is used: `ZKChainBase._requireChainFeature` in a facet, `L2Bridgehub.isChainFeatureEnabled` on
  L2. An option of the chain's admin is checked where it is turned on, never where it is turned off, so a chain can
  always return to the default.

A feature with checks or state of its own, as interop has, gets its own branch in `setChainFeatureEnabled`.

Not everything that differs per chain is a chain feature. The interop peer whitelist is per pair of chains and set by
the chain admin ([peer whitelist](./interop-gating.md#interop-peer-whitelist)), and a chain's own one-way commitments,
such as becoming a permanent rollup or requiring its second proof system, need no approval from the ecosystem.

## Known issues

- **Disabling leaves what is set.** Disabling Validium or either filtering feature stops only the next change that
  needs it: a chain keeps the DA pair, pubdata content, filterer or L1 transaction filtering it already set.
- **Waiver unset before v36.** The waiver is unset for chains enabled before v36, including those whose second-proof
  checks were skipped, so it is no record of them.
- **Disabling Unbundling holds unbundled bundles.** The calls left in a bundle that was unbundled in part wait until
  Unbundling is enabled again: `executeAtomicBundle` rejects an `Unbundled` bundle (`BundleAlreadyProcessed`). This
  includes a bundle unbundled in part before v36, when every chain could unbundle. On L1, which never unbundles from
  v36, such a withdrawal is held for good. A bundle that was only verified can still be executed in full.
- **A failing call holds its bundle.** While Unbundling is off a bundle executes only in full, and a finalized flow
  cannot be refunded, so a call that always reverts holds every other call of its bundle, value included, until
  Unbundling is enabled for the chain.
- **Filtered L2 updates.** A chain with ZKsync OS L1 transaction filtering on can filter the service transaction that
  sends a feature to its L2, so L2 keeps the old value. Sending again retries; it does not force the update.

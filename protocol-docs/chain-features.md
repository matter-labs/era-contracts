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

| Feature                    | Id                                           | Set by         | Sent to L2 |
| -------------------------- | -------------------------------------------- | -------------- | ---------- |
| Interop                    | `INTEROP_FEATURE`                            | owner          | no         |
| Second proof system waiver | `INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE` | owner          | no         |
| Validium                   | `VALIDIUM_FEATURE`                           | owner or admin | no         |
| Transaction filtering      | `TRANSACTION_FILTERING_FEATURE`              | owner or admin | no         |
| ZKsync OS L1 tx filtering  | `ZKSYNC_OS_L1_TX_FILTERING_FEATURE`          | owner or admin | no         |

- **Interop.** Enabling it runs the checks in [Enabling interop](./interop-gating.md#enabling-interop). It can't be
  disabled (`InteropCannotBeDisabled`). `L1MessageRoot.isInteropEnabled` reads it from the sender
  ([Upgrading to v0.36.0](#upgrading-to-v0360)).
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

The DA, pubdata and L1 tx filtering checks also apply to
[scheduled configuration updates](./chain-config.md#scheduled-configuration-updates).

On a CTM from before chain features (`ProtocolVersionFeatures.CHAIN_FEATURES`), `RegisterZKChain` and
`enableTransactionFiltering` skip the feature: the sender has no features there, and the chain doesn't check them.

## Features sent to L2

A feature that the chain's own contracts read is also sent to the chain's `L2Bridgehub` as a service transaction
(`setChainFeatureEnabled`), where they read it with `L2Bridgehub.isChainFeatureEnabled`. A chain only reads its own
features, so nothing is sent to other chains. Setting the same value again sends it again.

The service transaction would fail on a chain whose L2 doesn't have the setter yet, so the sender reverts with
`ChainFeaturesNotSupported` while the chain reports an older protocol version than
`CHAIN_FEATURES_MIN_PROTOCOL_VERSION`. A chain that reports it has already run the upgrade transaction on L2.

No production feature is sent to L2 yet.

## Upgrading to v0.36.0

Before v0.36.0 the `L1MessageRoot` kept the interop flag. The v36 core upgrade swaps the message root and then the
sender through their inventory rows, and the sender's row calls its `initializeUpgrade`. It copies the flag of every
chain the Bridgehub lists (`getAllZKChainChainIDs`) and emits `ChainFeatureSet` for each chain that has it. Only the
proxy admin can call it. It copies once: a later call, such as a v0.36.x patch replacing the sender through the same
script, changes nothing. From then on the sender stores interop like any other feature:

- The message root's `enableInterop` is gone, and its old flag stays readable as `__DEPRECATED_interopEnabled`,
  which nothing writes.
- `L1MessageRoot.isInteropEnabled` forwards to the sender, for its readers: the `L1NativeTokenVault`, which v0.36.0
  does not replace, and the `L1AssetRouter`, which reads it only for assets with a handler of their own. Each read
  costs them a Bridgehub read and a call into the sender. v0.37.0 can point both at the sender and remove the
  forwarder and `__DEPRECATED_interopEnabled`, with the sender's copy (`initializeUpgrade`) and protocol-ops'
  sender-migration checks (including `Inventory::reinitializes`).

The package verifier checks both sides of this order. If either row is absent, the live contract at the reviewed
Bridgehub must answer the getter the new one needs; a live sender must also be bound to that Bridgehub and message
root, with every old interop-enabled chain still enabled. A sender row already at its new implementation is skipped
by the on-chain applier, including its initializer, so the verifier checks its live flags too. Later patches can omit
rows already installed.

No other feature is enabled by the upgrade: a chain that already uses validium DA, a transaction filterer or ZKsync OS
L1 transaction filtering keeps it, and needs the feature only to set one again.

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
- **Filtered L2 updates.** A chain with ZKsync OS L1 transaction filtering on can filter the service transaction that
  sends a feature to its L2, so L2 keeps the old value. Sending again retries; it does not force the update.

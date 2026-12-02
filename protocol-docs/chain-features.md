# Chain features

Some protocol features are opt-in per chain, so that the ecosystem knows which chains use them and can change or
remove a feature that turns out not to be needed. `ChainFeatureGate` is the one place where the ecosystem turns a
feature on or off for a chain, and where the result can be read. It is an L1 contract that the Bridgehub points to
(`L1Bridgehub.chainFeatureGate()`):

- `setChainFeatureEnabled(chainId, feature, enabled)` sets a feature for a registered chain and emits
  `ChainFeatureSet`.
- `isChainFeatureEnabled(chainId, feature)` reads it. It is `false` for a feature the gate does not know.

A chain that wants a feature asks for it offchain; its admin cannot set one. Some features gate an option that the
chain's admin sets itself: turning the option on reverts with `ChainFeatureNotEnabled` unless the feature is enabled,
and turning it off never needs the feature.

## Rules

A feature id is a `bytes32`, the `keccak256` of the feature's name (`ChainFeatures.sol`). The gate knows a fixed
list of features and reverts with `UnknownChainFeature` for any other id. So a mistyped id fails, and nobody can
set the id of a future feature before its rules exist. Each feature has its own rules (`ChainFeatureRules`):

| Rule             | Meaning                                                                                   |
| ---------------- | ----------------------------------------------------------------------------------------- |
| `governanceOnly` | Only the Bridgehub owner can set it. Otherwise the Bridgehub admin can too.               |
| `oneWay`         | It can never be disabled again (`ChainFeatureIsOneWay`).                                  |
| `sentToL2`       | Each change is also sent to the chain's own L2 Bridgehub ([below](#features-sent-to-l2)). |

The gate has no owner of its own: its authorities are the Bridgehub's owner and admin.

## Features

| Feature                    | Id                                           | Set by         | One-way                            | Sent to L2 | Stored by       |
| -------------------------- | -------------------------------------------- | -------------- | ---------------------------------- | ---------- | --------------- |
| Interop                    | `INTEROP_FEATURE`                            | owner          | yes                                | no         | `L1MessageRoot` |
| Second proof system waiver | `INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE` | owner          | no; frozen once interop is enabled | no         | the gate        |
| Validium                   | `VALIDIUM_FEATURE`                           | owner or admin | no                                 | no         | the gate        |
| Transaction filtering      | `TRANSACTION_FILTERING_FEATURE`              | owner or admin | no                                 | no         | the gate        |

- **Interop.** The gate checks the caller and calls `L1MessageRoot.enableInterop`, which only the gate can call.
  The message root runs the remaining checks and keeps the flag, and the L1 contracts keep reading it there
  (`isInteropEnabled`). See [Enabling interop](./interop-gating.md#enabling-interop).
- **Second proof system waiver.** Interop requires a chain to have permanently required its second proof system,
  unless the chain has this waiver when interop is enabled. Once interop is enabled the waiver can no longer be
  changed (`InteropAlreadyEnabled`). For chains enabled through the gate, it records whether those checks were waived.
- **Validium.** Lets the chain's admin weaken its DA: set a DA validator pair that the chain's `RollupDAManager` does
  not allow (`setDAValidatorPair`), or a pubdata content other than `FULL_PUBDATA` (`setPubdataContent`). A permanent
  rollup still cannot leave its rollup pairs. Users of a validium rely on DA outside Ethereum, so the ecosystem
  decides which chains may become one. `RegisterZKChain` enables it for a chain registered in validium mode, before
  `chain init` sets the chain's DA. Any later move to validium DA, `chain upgrade --da-mode` included, needs it
  enabled first.
- **Transaction filtering.** Lets the chain's admin filter L1 transactions: set a transaction filterer
  (`setTransactionFilterer`) or enable ZKsync OS L1 transaction filtering (`setZKsyncOSL1TxFiltering`). The Priority
  Mode filterer is not gated. The scripts that set a filterer (`DeployPrividiumTransactionFilterer`,
  `AdminFunctions.setTransactionFilterer`) need it enabled first.

Disabling Validium or Transaction filtering leaves what the chain has already set in place: it stops only the next
change that needs the feature.

## Features sent to L2

A feature that the chain's own contracts read is also sent to the chain's `L2Bridgehub` as a service transaction
(`setChainFeatureEnabled`), where they read it with `L2Bridgehub.isChainFeatureEnabled`. A chain only ever reads its
own features, so nothing is sent to other chains. A feature gates only what the chain itself does; a chain never has
to know whether its peers enabled one.

The gate sends through `ChainRegistrationSender.sendChainFeature`, which only the gate can call. So the set of
contracts that may send a service transaction to a chain stays the same.

The service transaction would fail on a chain whose L2 doesn't have `setChainFeatureEnabled` yet, leaving the
feature off on L2 while L1 shows it enabled. So `sendChainFeature` reverts with `ChainFeaturesNotSupported`, and the
feature stays unset on L1, while the chain's diamond reports an older protocol version than
`CHAIN_FEATURES_MIN_PROTOCOL_VERSION`. Once it reports that version, the chain's L2 runs the upgrade transaction
before any later service transaction. Setting the same value again sends it again.

No feature is sent to L2 yet.

## Upgrading an ecosystem to v36

An ecosystem from before v36 has no gate. The v36 core upgrade deploys the gate's implementation, and its engine
(`CoreUpgradeEngineV36`) deploys the gate's proxy under the ecosystem `ProxyAdmin` and sets it on the Bridgehub, in
the same leg that upgrades the Bridgehub and the `L1MessageRoot`. From that leg on, `enableInterop` only takes the
gate's call. A chain enabled before the upgrade stays enabled with nothing migrated, since the message root still
stores the flag.

The waiver is unset for chains enabled before v36, including those whose second-proof checks were skipped.

No other feature is enabled by the upgrade. A chain that already uses validium DA or a transaction filterer keeps
it, and needs the feature only to set one again.

## Adding a feature

A feature comes with the upgrade that ships the code reading it:

- its id in `ChainFeatures.sol` and its rules in `ChainFeatureGate._rules`;
- the check in the code it gates: `L2Bridgehub.isChainFeatureEnabled` on L2, `ChainFeatureGate.isChainFeatureEnabled`
  on L1.

A feature with checks or state of its own, as interop has, gets its own branch in `setChainFeatureEnabled`.

A feature that gates an option of the chain's admin is checked where the option is turned on
(`AdminFacet._requireChainFeature`), never where it is turned off, so a chain can always return to the default.

The rules are code, so a new feature takes a new implementation of the gate. The gate is not a member of the upgrade
inventory, so no inventory row swaps it: the release that adds a feature upgrades the gate's proxy from its core
upgrade engine and holds the result in the engine's postconditions. Giving
the gate an inventory slot takes a new `CoreUpgradeExecutor`
(`docs/registry-driven-upgrades.md`, "Enum-indexed proxy inventories").

On a v36 patch, `CoreUpgrade_v36` deploys a new implementation under the patch's salt and records the live gate
implementation as the engine's expected source. The engine upgrades only from that source, skips a gate already at
its target, and reverts if a stale transition runs after a later gate move.

Not everything that differs per chain is a chain feature. The interop peer whitelist is per pair of chains and set by
the chain admin ([peer whitelist](./interop-gating.md#interop-peer-whitelist)), and a chain's own one-way commitments,
such as becoming a permanent rollup or requiring its second proof system, need no approval from the ecosystem.

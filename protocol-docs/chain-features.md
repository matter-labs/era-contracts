# Chain features

Some protocol features are opt-in per chain, so that the ecosystem knows which chains use them and can change or
remove a feature that turns out not to be needed. `ChainRegistrationSender` is the one place where the ecosystem turns
a feature on or off for a chain, and where the result can be read:

- `setChainFeatureEnabled(chainId, feature, enabled)` sets a feature for a registered chain and emits
  `ChainFeatureSet`.
- `isChainFeatureEnabled(chainId, feature)` reads it. It is `false` for a feature the sender does not know.

A chain that wants a feature asks for it offchain; its admin cannot set one.

## Rules

A feature id is a `bytes32`, the `keccak256` of the feature's name (`ChainFeatures.sol`). The sender knows a fixed
list of features and reverts with `UnknownChainFeature` for any other id, so a mistyped id fails and nobody can set
a future feature before its checks exist. Only the Bridgehub owner can set the current features, as for interop before
v36. The sender's own owner has no authority to set them.

## Features

| Feature                    | Id                                           |
| -------------------------- | -------------------------------------------- |
| Interop                    | `INTEROP_FEATURE`                            |
| Second proof system waiver | `INTEROP_SECOND_PROOF_SYSTEM_WAIVER_FEATURE` |
| Interop root writers       | `INTEROP_ROOT_WRITERS_FEATURE`               |

- **Interop.** Enabling it runs the checks in [Enabling interop](./interop-gating.md#enabling-interop). It can't be
  disabled (`InteropCannotBeDisabled`). The L1 asset router and native token vault read it from the sender
  ([Upgrading to v0.36.0](#upgrading-to-v0360)).
- **Second proof system waiver.** Lets interop be enabled for a chain that has not permanently required its second
  proof system. It is frozen once interop is enabled (`InteropAlreadyEnabled`).
- **Interop root writers.** Lets the chain's admin set
  [interop root writers](./interop.md#interop-root-writers). It can't be disabled
  (`InteropRootWritersCannotBeDisabled`), as the chain may already hold written roots. It is the one feature the
  chain's L2 reads: enabling it also sends `setChainFeatureEnabled` to the chain's own `L2Bridgehub` as a service
  transaction, where `L2InteropRootStorage` reads it. The service transaction would fail on an L2 without the setter,
  leaving the feature on in L1 only, so it requires the chain's diamond to report v0.36.0 or later
  (`INTEROP_ROOT_WRITERS_MIN_PROTOCOL_VERSION`, `InteropRootWritersNotSupported` otherwise); the chain's L2 runs its
  upgrade transaction before any later service transaction. Enabling it again sends it again.

## Upgrading to v0.36.0

Before v0.36.0 the `L1MessageRoot` kept the interop flag. The v36 core upgrade swaps the message root and then the
sender through their inventory rows, and the sender's row calls its `initializeUpgrade`. It copies the flag of every
chain the Bridgehub lists (`getAllZKChainChainIDs`) and emits `ChainFeatureSet` for each chain that has it. Only the
proxy admin can call it. It copies once: a later call, such as a v0.36.x patch replacing the sender through the same
script, changes nothing. From then on the sender stores interop like any other feature:

- The message root's `enableInterop` is gone, and its old flag stays readable as `__DEPRECATED_interopEnabled`,
  which nothing writes.
- The core leg replaces both `L1NativeTokenVault` and `L1AssetRouter`, which read interop directly from the sender.
  The router looks the sender up on the Bridgehub. The vault stores it: the vault's row also calls its
  `initializeUpgrade` (proxy admin only), which stores the Bridgehub's sender and does so again on every later swap
  through the same script. A fresh ecosystem stores it with `syncChainRegistrationSender` after wiring the Bridgehub.
  Governance calls that again whenever it changes the Bridgehub's sender (`setAddresses`); until then the vault keeps
  reading the old one. A release that changes the Bridgehub's sender in `_afterSwaps` also leaves the vault on the
  old one, because rows run first; governance then calls `syncChainRegistrationSender`.
  `__DEPRECATED_interopEnabled` stays readable on the v0.36.0 message root because the sender's initializer reads
  it during the atomic upgrade. A later release can remove that getter with the sender's copy
  (`initializeUpgrade`), protocol-ops' sender-migration checks (including the sender's arm of
  `Inventory::reinitializes`) and its v0.35.0-root check (`verify_root_leaves_no_v35_reader`).

The package verifier checks both sides of this order. If either row is absent, the live contract at the reviewed
Bridgehub must answer the getter the new one needs; a live sender must also be bound to that Bridgehub and message
root, with every old interop-enabled chain still enabled. A sender row already at its new implementation is skipped
by the on-chain applier, including its initializer, so the verifier checks its live flags too. A leg that moves a
v0.35.0 message root must also carry the vault, router and sender rows, because their v0.35.0 code calls the root's
`isInteropEnabled`, which v0.36.0 removes. Later patches can omit rows already installed.

No other feature is enabled by the upgrade.

## Adding a feature

A feature comes with the upgrade that ships the code reading it:

- its id in `ChainFeatures.sol` and its handling in `ChainRegistrationSender.setChainFeatureEnabled`, so a new
  implementation of the sender, swapped through its inventory row;
- the check where it is used. An option of the chain's admin is checked where it is turned on, never where it is
  turned off, so a chain can always return to the default.

A feature the chain's L2 reads is also sent to the chain's own `L2Bridgehub`, as for the interop root writers; a chain
only reads its own features, so nothing is sent to other chains.

A feature with checks or state of its own, as interop has, gets its own branch in `setChainFeatureEnabled`.

Not everything that differs per chain is a chain feature. The interop peer whitelist is per pair of chains and set by
the chain admin ([peer whitelist](./interop-gating.md#interop-peer-whitelist)), and a chain's own one-way commitments,
such as becoming a permanent rollup or requiring its second proof system, need no approval from the ecosystem.
Validium DA, logs-only pubdata, L1 transaction filterers and ZKsync OS L1 transaction filtering are chain-admin
settings; a permanent rollup still cannot leave full pubdata or its approved DA pairs.

## Known issues

- **Waiver unset before v36.** The waiver is unset for chains enabled before v36, including those whose second-proof
  checks were skipped, so it is no record of them.

# ZKsync OS chain configuration

## Proof commitment

Starting with protocol v34, every `CommitBatchInfoZKsyncOS` includes `chainConfigHash`.
The committer checks it against the current on-chain runtime configuration before accepting the batch.

The batch proof public input commits to the runtime configuration through
`chain_config_hash`. Solidity's `ZKChainBase._getZKsyncOSChainConfigHash()` and ZKsync OS's `ChainConfig::hash`
hash the following six 32-byte big-endian words, in order:

1. Chain ID.
2. FRI proof verification enabled (always zero on the settlement layer).
3. Maximum transaction gas limit (the default applies when storage contains zero).
4. Pubdata content (`FULL_PUBDATA = 0`, `LOGS_ONLY = 1`).
5. L1 transaction filtering enabled (`false = 0`, `true = 1`).
6. Large contracts enabled (`false = 0`, `true = 1`).

Both boolean words are included even when disabled. The sixth word changes the
hash from the previous five-word encoding, so the contracts and ZKsync OS runtime
must be upgraded together with this field order. The Solidity public-input tests
pin the shared default and flag-combination vectors from ZKsync OS's
[`public_input.rs`](https://github.com/matter-labs/zksync-os-private/blob/ca730149b70ceb296dd2c4158823e152c90ae92b/basic_bootloader/src/bootloader/block_flow/zk/post_tx_op/public_input.rs).
The batch output now ends with the interop fee units word ([interop-fee.md](./interop-fee.md)),
so the pinned values differ from that revision; they match the paired ZKsync OS change.
The vectors with exactly one flag enabled detect swaps of the boolean words.
Batch-proving tests explicitly cover all four combinations.

The stored batch commitment is the full, untruncated public-input hash:

```
keccak256(previousState || newState || chainConfigHash || batchOutputHash)
```

`StoredBatchInfo.commitment` contains this value; its ABI and storage layout do not change.
Proving authenticates the stored batch hash and passes the commitment directly to the verifier.
It does not read chain configuration. The existing verifier applies public-input truncation after
folding a proof's batch range. Execution authenticates the same stored batch.

## External-node signatures

The external node derives the hash from the configuration used by its own batch execution and
compares the resulting commit data with the operator's request before signing. The existing
MultisigCommitter EIP-712 envelope signs the entire commit payload, including the new hash.
Copying the operator's hash into the signed payload without checking local execution would defeat
this protection. A config change between signing and committing invalidates the stale commit.

## Activation

Commit encoding version 5 appends the config hash; the new decoder rejects earlier commit versions.
The server and external nodes must switch formats at protocol v34. Historical v33 and earlier data
must still be decoded using their original formats.

Before upgrading across the v34 boundary, all committed batches must be executed or reverted. This
keeps the new executor from treating legacy batch-output hashes as full public-input hashes.

The v34 per-chain upgrade also applied the priority gas-limit clamp described in
{docs/l1-transaction-gas-limit.md}, and its all-executed check enforces the boundary above.

v34 is prepared from its release branch, with its inputs under `upgrade-envs/v0.34.0-chain-config/`. Later
releases' branches no longer carry its scripts.

Config setters retain their existing guard against updates with unproved committed batches to keep
this commitment-format upgrade from also changing the existing administrative update policy. This
guard is no longer required for provability: each committed batch retains its own configuration hash.
Relaxing the update policy is a separate protocol decision.

`getZKsyncOSChainConfigHash()` exposes the hash on the queried chain copy. Tooling should query the
active settlement-layer copy, at the relevant block when checking a historical commit. This getter
helps cross-check the encoding; external nodes still derive the hash from their own execution config.

The runtime public-input formula and the ZKsync OS runtime's
[`ChainStateCommitment`](https://github.com/matter-labs/zksync-os-private/blob/draft-0.6.0/basic_bootloader/src/bootloader/block_flow/zk/post_tx_op/public_input.rs)
are unchanged.

## L1 transaction filtering

Filtering is disabled by default, including for chains deployed before the storage
field existed. The chain admin can opt in with `setZKsyncOSL1TxFiltering`; the current
value is exposed by `isZKsyncOSL1TxFilteringEnabled`.
`AdminFunctions.setZKsyncOSL1TxFiltering` prepares or sends the corresponding admin call.
`protocol_ops chain upgrade` takes the choice as a required `--l1-tx-filtering`: `enable` adds the
call to the upgrade's `ChainAdmin.multicall`, after the diamond cut, and `unchanged` leaves the
chain's setting alone. `chain upgrade-bundles` requires the same flag and applies it to every chain
of the run.

When enabled, the operator's transaction validator applies its begin/finish hooks
to priority transactions. A rejected transaction must still be processed and
proven: its body is skipped or rolled back, its full gas limit is charged, the rest
of its deposit is refunded, and its L1 transaction result log reports failure.
Upgrade transactions are never filtered. ZKsync OS records the operator decision
and replays it during proving; committing the flag prevents this discretion from
being used for chains that have not opted in.

### Priority Mode compatibility

L1 transaction filtering cannot coexist with permanently allowed Priority Mode.
The admin must disable filtering before calling `permanentlyAllowPriorityMode`,
and cannot enable it once `canBeActivated` is set, even before Priority Mode is
activated. Disabling filtering remains permitted outside active Priority Mode.

Priority Mode activation depends on the oldest unprocessed priority request
expiring. Filtered transactions still advance the priority queue when their
batches are executed on the settlement layer, so an operator could otherwise
reject recovery calls while keeping that activation condition from being met.

## Large contracts

Large contracts are disabled by default, including for existing chains. The chain
admin can opt in with `setZKsyncOSLargeContractsEnabled`; the current value is
exposed by `isZKsyncOSLargeContractsEnabled`.
`AdminFunctions.setZKsyncOSLargeContractsEnabled` prepares or sends the
corresponding admin call.

| Enabled | Maximum deployed code | Maximum initcode |
| ------- | --------------------- | ---------------- |
| `false` | 24 KiB                | 48 KiB           |
| `true`  | 64 KiB                | 128 KiB          |

The runtime enforces these limits; its
[`ChainConfig`](https://github.com/matter-labs/zksync-os-private/blob/ca730149b70ceb296dd2c4158823e152c90ae92b/zk_ee/src/system/metadata/chain_config.rs)
defines both sizes. See the runtime's
[code-size documentation](https://github.com/matter-labs/zksync-os-private/blob/ca730149b70ceb296dd2c4158823e152c90ae92b/docs/system/large_contracts.md)
for the unchanged gas pricing and resource budgets. Disabling the option restricts
subsequent deployments; already deployed large contracts remain callable.

### Large contracts and Priority Mode

Once `permanentlyAllowPriorityMode` has been called, large contracts cannot be disabled
(`NotCompatibleWithPriorityMode`), directly or through a scheduled update. Otherwise the
admin could disable them while a priority request that deploys a large contract is pending:
the deployment would fail, but the request would still be processed, so it could never lead
to Priority Mode. A chain can enable them at any time outside active Priority Mode, and can
allow Priority Mode with them disabled.

## Configuration updates

The filtering, large-contracts, and maximum-transaction-gas setters require the
chain admin on the active settlement layer, or the chain type manager's `ServerNotifier`
applying a scheduled update. Validators and the chain type manager do not have direct permission
to call them unless they are also the chain admin.
In active Priority Mode they revert with `OnlyNormalMode`
([Chain configuration in Priority Mode](system/contracts/chain_management/stage1.md#chain-configuration-in-priority-mode)).
The admin can also schedule a change of these values, the pubdata content and the
DA validator pair for a validator to apply ([below](#scheduled-configuration-updates)).

All committed batches must be verified before a runtime configuration update.
This existing admin guard is retained even though proof verification now uses the stored
batch commitment. Operators must drain the committed batch queue and
coordinate the runtime's configuration with the admin transaction before committing
new batches. Successful updates emit `NewZKsyncOSL1TxFiltering`,
`NewZKsyncOSLargeContracts`, or `NewZKsyncOSMaxTxGasLimit`, respectively, with the
old and new values.

### Pending priority requests

Filtering follows the configuration used to execute and commit a batch, not the configuration
at the time a priority request was admitted on L1. Enabling filtering does not
require an empty priority queue and does not preserve the previous policy for
requests already in that queue. Such requests may be rejected with the full gas
charge described above, even if filtering was disabled when they were submitted.

Changing the flag does not alter already-verified batch results. However, verified
but unexecuted batches may be reverted and their transactions subsequently
recommitted and reproved with filtering enabled. Executed batches cannot be reverted.

## Scheduled configuration updates

A setter call takes effect in the L1 transaction that makes it, so the node cannot tell which batch
the change belongs to. A scheduled update instead names a time from which it applies, so the node
can move to the new configuration at a batch boundary it picks.

The update covers the parameters a chain changes most often: the DA validator pair
(`l1DAValidator` and the L2 DA commitment scheme), the pubdata content, the maximum transaction gas
limit, L1 transaction filtering and large contracts. Every other parameter is changed by the admin
directly.

1. The chain admin calls `scheduleChainConfigUpdate(chainId, changes, timestamp)` on the CTM's
   `ServerNotifier`, as it schedules a protocol upgrade ([upgrade-scheduling.md](./upgrade-scheduling.md)).
   Each change is an `IAdmin` setter call encoded with `abi.encodeCall`: the calldata of the setter
   of one field, with its new value. The update lists each field it sets once and
   leaves the others as they are. The notifier keeps one update per chain: it stores the changes and
   the timestamp, which `chainConfigUpdates(chainId)` returns, and emits `ChainConfigUpdateScheduled`.
2. The node reads the scheduled changes from `chainConfigUpdates`. The first batch it seals after
   `timestamp` runs under the new configuration, and the node holds committing that batch until the
   update is applied: the committer accepts it only under the new configuration hash.
3. A validator holding the chain's `UPGRADER_ROLE` on the `ValidatorTimelock` (a `MultisigCommitter`)
   calls `applyChainConfigUpdate(chain, changesHash)` on it once `timestamp` has passed, with
   `keccak256(abi.encode(changes))` of the changes it read. The timelock forwards it to the chain type
   manager's `ServerNotifier`, which reverts with `ChainConfigUpdateMismatch` unless the stored changes
   hash to it. The notifier then removes the update, calls each change on the chain in the order the
   update lists them and emits `ChainConfigUpdateApplied`. The setters accept the notifier as they
   accept the chain admin and emit their usual events; a change that reverts reverts them all and
   leaves the update scheduled.
   The chain admin may call `applyChainConfigUpdate` on the notifier too; the chain type manager and
   a validator whitelisted on the chain itself may not. Applying before the node has committed the
   batches it sealed under the old configuration strands them, as a setter call does.

Accepting the notifier in the setters adds no trust: the notifier's owner is the chain type manager's
governing authority, which already upgrades the chain.

Encoding the changes as setter calls rather than as one struct of every field lets the set of fields
grow without changing the format: a chain whose `ChainConfigFacet` predates a new field rejects an
update listing it with `UnsupportedChainConfigChange` and still accepts the others. An update that
lists no change or a field twice is rejected too, and so is a change that is not exactly its setter's
calldata (`MalformedChainConfigChange` for trailing or missing bytes), so the chain and the node,
whatever its decoder, read the same update from the same bytes.

Scheduling runs the setters' checks for each field the update lists, through the chain's
`validateChainConfigUpdate`, which checks a DA pair against the `RollupDAManager` the chain's
`getRollupDAManager()` returns, as `setDAValidatorPair` does; applying calls the setters, which run them again, because the chain's
state may have changed in between (for example, priority mode allowed after filtering was scheduled,
the chain made a permanent rollup after a pubdata change was scheduled, interop enabled after a change to
a DA pair the `RollupDAManager` doesn't allow was scheduled, or an upgrade installed an AdminFacet over
another `RollupDAManager`). A field the update does
not list is not checked: a permanent rollup whose DA pair the `RollupDAManager` has since disallowed
can still change its other fields. Applying an update that lists a field of the configuration hash
requires all committed batches to be verified, as the setters do
([Configuration updates](#configuration-updates)). The DA pair is not part of the hash, so a change of
the DA pair alone does not, as with `setDAValidatorPair`.

Both scheduling and applying revert with `NotSettlementLayer` while the chain settles elsewhere than L1.
Neither works in active Priority Mode either, where they revert with `OnlyNormalMode`
as the setters do, so an update that falls due then waits until Priority Mode ends or the admin
cancels it.

To change a scheduled update, the admin cancels it with `cancelChainConfigUpdate`, which it may call
at any time, and schedules another: `scheduleChainConfigUpdate` reverts with
`ChainConfigUpdateAlreadyScheduled` while an update is scheduled, so the node learns of every update
the admin cancels from `ChainConfigUpdateCancelled`. An update can also become inapplicable without
that event: when the chain type manager's owner replaces the notifier (`NewServerNotifier`), the
setters no longer accept the old one, so the node tracks the notifier too. Cancelling a due update
strands the blocks the node already produced under it: the committer no longer accepts their
configuration hash. A validator applies only the changes it read, so other changes the admin
scheduled after a cancel in the meantime stay scheduled until a validator applies them under their
own hash.

Applying an update sets the fields it lists, so it undoes a setter call the admin made for one of them
after scheduling it.

# v33 (`v0.33.0-atomic-interop`) upgrade calldata — TESTNET

Public ZKsync OS testnet on Sepolia. Bridgehub `0xc4FD2580C3487bba18D63f50301020132342fdbD`,
governed by the ProtocolUpgradeHandler `0x803e5E7aF1FDD504F8844E28a249203Cfa7c471D`.

> **Historical: this artifact has been executed on Sepolia.** It is kept as the record of what ran. Do not
> regenerate it or replay it.
>
> It predates the stage-1 reorder that puts `setNewVersionUpgrade` before `setChainCreationParams`. Here
> the CTM gets `setChainCreationParams` first (stage-1 call 19 of 20, `0x9b016b8b`) and
> `setNewVersionUpgrade` last (call 20, `0x8265f458`), so the current `ecosystem verify-upgrade` rejects it.
> The results under "Validation" come from the tooling of that time.
>
> `setChainCreationParams` keys `newChainCreationParamsBlock` on the version the CTM is on. In this order
> that was still v31 (`0x1f00000001`), so the call overwrote the v31 entry and left the v33 entry empty. On
> Sepolia `newChainCreationParamsBlock(0x2100000000)` reads 0 at block 11899524, with the CTM on
> `0x2100000000`. `GetDiamondCutData` looks the creation params up through that entry, so
> `RegisterZKChain.s.sol` and `GatewayUtils.dumpForceDeployments` revert with `NoLogsFound` on this CTM;
> on-chain `createNewChain` is not affected. The fix is a follow-up governance call that repeats
> `setChainCreationParams` with the same params, now that the CTM is on v33 (#2596). It is not part of this
> artifact.

## Scope: one CTM, not two

Two CTMs are registered on this bridgehub:

| CTM                                          | kind              | chains        | version before |
| -------------------------------------------- | ----------------- | ------------- | -------------- |
| `0x54D55e74De9c6003E7a68a1fE70E633f05761eb5` | ZKsync OS (Atlas) | 25            | `0x1f00000001` |
| `0x3Cc81628a14C824057a97C1B4Ab17758E5D18864` | EraVM             | 1 (chain 301) | `0x1f00000000` |

**Only the ZKsync OS CTM is upgraded.** v33 is a ZKsync OS-only release — there is no Era
counterpart to `V32UpgradeZKsyncOS`, and `CTMUpgrade_v33.noGovernancePrepare` refuses an
EraVM CTM outright. `upgrade-prepare-all` logs `skipping Era CTM 0x3cc81628…` and emits
nothing for it, so chain 301 stays on v31.

The `[create2_factory_salts]` table in `../../testnet.toml` has a single entry for the same
reason.

## What is committed here

| file                          | what it is                                                                                                                                                                          |
| ----------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `ecosystem.toml`              | **The artifact.** Merged `[governance_calls]` (stage 0/1/2 hex) plus every new address. This is what reviewers diff and what every downstream tool reads.                           |
| `transactions.txt`            | Real-Sepolia tx hashes for the deployer bundle (see "Deployed contracts").                                                                                                          |
| `extra-verification-logs.txt` | One `forge verify-contract` line per deployed contract, with constructor args.                                                                                                      |
| `sim-inputs/`                 | Machine-independent inputs the simulator emit consumes: a normalized `manifest.json` plus the Camp-B `*.safe.json` bundles. Camp-A (deployer) bundles are excluded by construction. |
| `simulator/`                  | The transaction-simulator scenario JSON.                                                                                                                                            |

Not committed (git-ignored): `prepare/` (per-run Safe bundles + manifest), `fork-rehearsal/`,
`anvil.log`, `sepolia-deploy-executed.json`, `manifest-deployer-only.json`.

## The governance ceremony

Decoded from `ecosystem.toml`. Every call is executed by the PUH.

**Stage 0** — 2 calls

1. `L1ChainAssetHandler.pauseMigration()`
2. `GovernanceUpgradeTimer.startTimer()` — arms a `governance_upgrade_timer_initial_delay`
   (1200 s) gate

**Stage 1** — 20 calls: `pauseMigration()` re-asserted, 12 × `ProxyAdmin.upgrade(proxy, impl)`
(bridgehub, nullifier, asset router, NTV, message root, CTM deployment tracker, chain asset
handler, chain registration sender, and the CTM-side proxies), `L1Nullifier` +
`L1AssetRouter` `.setL1InteropHandler(...)`, `GovernanceUpgradeTimer.checkDeadline()`,
`UpgradeStageValidator.checkMigrationsPaused()`, and finally on the CTM:
`setDefaultUpgrade(DefaultUpgradeZKsyncOS)`, `setChainCreationParams(...)`,
`setNewVersionUpgrade(cut, 0x1f00000001, ∞, 0x2100000000, ZKsyncOSTestnetVerifier)`.

**Stage 2** — 3 calls: `unpauseMigration()`,
`UpgradeStageValidator.checkProtocolUpgradePresence()`, `.checkMigrationsUnpaused()`.

**Stage 3** — not governance, and not in this artifact. See "Stage 3" below; it must run
before the per-chain cuts.

> **Two upgrade contracts, and they are not interchangeable.** The diamond cut delegates to
> `V32UpgradeZKsyncOS` (`0x957d0c89…`), this release's one-shot payload — it requires a recorded
> priority-op lower bound and a fully executed batch queue. What the CTM _stores_ as its
> `defaultUpgrade` is the generic `DefaultUpgradeZKsyncOS` (`0xB0747C54…`), because that is what
> later upgrades reuse when they need no custom logic (a verifier-only patch, say). Storing the
> one-shot contract there would make every such upgrade revert on preconditions that only ever
> held during v31 -> v33.

---

> **Stages 0 and 1 are two separate ceremonies, ≥ 20 minutes apart.** Stage 0 arms the
> `GovernanceUpgradeTimer`; stage 1's `checkDeadline()` only passes once `INITIAL_DELAY` has
> elapsed. They cannot be replayed on one anvil fork — the simulator scenario handles this
> with a `timeIncrease` field, which is why the simulator, not `ecosystem
upgrade-governance`, is the validation path for this artifact.

After stage 2 the per-chain diamond cuts follow (`chain upgrade`, one bundle per chain,
preceded by `chain record-priority-op-lower-bound` and `chain set-upgrade-timestamp`);
those are per-chain-admin actions and are not part of this ecosystem artifact.

## Deployed contracts

The 31 new L1 contracts in `extra-verification-logs.txt` are **live on Sepolia** and
**source-verified on Etherscan** (31/31). They were deployed by the deployer bundle described
under "Camp A / Camp B" below — 33 transactions, 75.4M gas total, whose hashes are in
`transactions.txt`.

Deploying them does not change the ecosystem: they are inert CREATE2 deployments until the
governance ceremony points the proxies at them. Nothing in `transactions.txt` touches live
state.

## Validation

| check                                                                                | result                                                               |
| ------------------------------------------------------------------------------------ | -------------------------------------------------------------------- |
| `ecosystem verify-upgrade` (PUVT)                                                    | 172 checks, 0 errors, 18 warnings                                    |
| Fork rehearsal — every prepare bundle replayed under impersonation on a Sepolia fork | 33/33 txs pass                                                       |
| Simulator — both scenario files against a Sepolia fork                               | `All simulations succeed`: 44 txs, 0 failures                        |
| era-contracts copy-paste check (`validate-upgrade-transactions`)                     | PASS — 27 txs byte-for-byte                                          |
| `setNewVersionUpgrade` args                                                          | `0x1f00000001 -> 0x2100000000`, verifier = `ZKsyncOSTestnetVerifier` |
| `setChainCreationParams` `zkTokenAssetId`                                            | byte-identical to the live v31 value                                 |
| Etherscan verification                                                               | 31/31                                                                |

The 44 simulated transactions are the two scenario files (28 + 2) plus the ownership and
protocol-version invariant checks the simulator appends. The create-chain smoke test brings up
chain 556 on v33.0.0.

### Two scenario files

| file                     | contents                                                                                                                 | produced by                                                                            |
| ------------------------ | ------------------------------------------------------------------------------------------------------------------------ | -------------------------------------------------------------------------------------- |
| `…-1-ecosystem.json`     | Camp-B ChainAdmin bundle, governance stages 0/1/2, `test_create_chain_zkos`, and an `ack_test_upgrade_chain_zkos` marker | `ecosystem governance-toml-to-simulator --ack test_upgrade_chain_zkos`                 |
| `…-2-chain-8022833.json` | `set-upgrade-timestamp` then the diamond cut, for one chain                                                              | `chain set-upgrade-timestamp` + `chain upgrade`, via `ecosystem manifest-to-simulator` |

The transaction-simulator shares **one fork across every scenario file** and walks them in
alphabetical order, so the chain file runs on the state the ecosystem file left behind. Hence
the `-1-` / `-2-` prefixes: sorted the other way the chain file would revert, because
`ServerNotifier.setUpgradeTimestamp` requires `ctm.upgradeCutHash(oldVersion)` to exist and only
stage 1 puts it there.

The per-chain scenarios and their bundles (`chain-upgrades/<id>/`) are no longer committed:
`generate-chain-upgrade-calldata.yaml` regenerates them into its run's artifact.

### Why the per-chain upgrade is not in the artifact

Earlier releases had the CTM prepare emit a `test_upgrade_chain` smoke call into
`[test_upgrade_calls]`, and the simulator scenario carried it. v33 opts out
(`CTMUpgrade_v33.TESTONLY_emitsTestUpgradeChainCall() == false`).

A single generated call cannot stand for this release's per-chain upgrade. `V32UpgradeZKsyncOS`
requires a **recorded priority-op lower bound** and **all batches executed**, and the real
rollout sets an upgrade timestamp first. Emitting one call would either revert or — worse — pass
while silently skipping the preconditions. So the artifact says nothing about it, and
`protocol_ops chain upgrade` produces the real per-chain bundle as its own scenario.

The ecosystem scenario then carries `ack_test_upgrade_chain_zkos`: an empty-calldata marker
recording that the per-chain upgrade is deliberately elsewhere. The transaction-simulator's
provenance check validates the claim rather than trusting it — the acknowledged tag must be a
real checked tag, it must genuinely not be derivable from the TOML (so an ack can never hide a
dropped transaction), and the calldata must be exactly `0x`. The simulator skips it at replay
and re-checks the calldata rule there.

### Stage 3: populate `L1NativeTokenVault.bridgedOut`

**This step is required and is not part of the calldata in this artifact.** Skipping it leaves
withdrawals and failed-deposit recovery broken for assets that existed before the upgrade.

v33 replaces the removed L2 asset tracker's accounting with two new mappings on the vault,
`bridgedOut` and `bridgedOutPopulated`. Both start empty, so for a pre-existing asset the vault
cannot tell "nothing was ever bridged out" from "we have not looked yet" — and it refuses to
decrement rather than guess. `populateBridgedOut(assetIds)` folds each asset's pre-upgrade
amount in and flips its `bridgedOutPopulated` flag.

Run it with:

```bash
protocol_ops ecosystem stage3 --env testnet --sender <EOA> --private-key <KEY>
```

It needs **no governance privileges** — any signable EOA works, which is why it is a separate
phase rather than a fourth governance stage. It is additive and idempotent per asset, so an
interrupted run is resumed by running it again. `PopulateBridgedOutScript` is the standalone
forge entry point for the same library, useful for assets registered in the NTV later.

**Ordering.** Stage 3 runs after governance stage 2 and _before_ the per-chain diamond cuts, so
that by the time a chain's cut lands every asset it can withdraw is already populated. The full
sequence is therefore:

| phase      | what                                       | who signs          |
| ---------- | ------------------------------------------ | ------------------ |
| deploy     | the CREATE2 bundle in `transactions.txt`   | any EOA            |
| ceremony 1 | governance stage 0 (arms the timer)        | PUH                |
| ceremony 2 | governance stages 1 + 2, ≥ 20 min later    | PUH                |
| stage 3    | `bridgedOut` population                    | any EOA            |
| per chain  | `setUpgradeTimestamp` then the diamond cut | that chain's admin |

**Why PUVT does not check it.** PUVT verifies _calldata_ — the governance bundles this artifact
carries. Stage 3 emits no calldata to verify: it is a broadcast loop whose input is the live set
of registered assets and whose correct result is on-chain state, not bytes in a TOML. Asserting
it belongs in an integration test that upgrades, observes a withdrawal fail, runs stage 3, and
observes the same withdrawal succeed.

### Preconditions that live on chain, not in the calldata

`PriorityOpLowerBound.lowerBoundPriorityOp(chain)` must have been called for a chain before it
can take the cut. It is permissionless and first-call-wins, and pinning it while the chain's
priority queue is drained fixes a bound that `firstUnprocessed` already satisfies — and only
ever grows past. This has been done on Sepolia for all 9 eligible chains.

Eligibility is `baseTokenSupportsTotalSupply()`, which is true for exactly the 9 ZKsync OS chains
already on v31. The other 16 are still on v29/v30, where the getter does not exist, and **cannot
take this upgrade at all** until they go to v31 first.

The cut also needs all batches executed. A live chain normally has a few committed-but-unexecuted
batches, so the scenario carries `emulateAllBatchesExecuted`; a real rollout waits for them.

## PUVT

`regen-upgrade-calldata.sh` runs `ecosystem verify-upgrade` as its last step. **It passes for
this artifact: exit 0, 172 checks, 0 errors, 18 warnings.**

Getting there took two rounds. The first was the module rename: the verifier lived in
`upgrade_verification/versions/v31/`, which reads as "a verifier for v31" — it never was. It is
the verifier for the upgrade _out of_ v31, written while this release was still numbered v32,
and it said so (`EXPECTED_NEW_PROTOCOL_VERSION_STR = "0.32.0"` against a genesis declaring
`0.33.0`). It is now `versions/v33/`, with the load-bearing v31 strings deliberately left alone:
`GOV_SALT_SEED = b"v31:gov"` is a CREATE2 salt, and the expected _old_ protocol version really is
0.31.0.

The second round closed the two classes that were left:

**The bytecode registry and the deployment are built under different profiles.** Provenance
matches a deploy by hashing its creation code against `AllContractsHashes.json`. The artifact was
originally built under `FOUNDRY_PROFILE=anvil-interop` (`cbor_metadata = false`), while the
registry is generated under the default profile, _with_ metadata — a 54-byte CBOR difference on
`L1Bridgehub`, enough that no deployment ever matched and all 29 landed as "not present in the
create2 deployments". Resolved by rebuilding and redeploying under the **default** profile, so
the deployed code and the registry agree: 31 CREATE2 deployments now resolve. See "Why the
default profile" below for what this costs.

**The stage-0/1/2 expected-call tables described v31's ceremony.** Rewritten against the call
sequence the v33 scripts actually assemble, read out of the generators rather than off the
artifact:

- Stage 1 core: `pauseMigration()` (unconditional in v33 — it re-asserts the stage-0 pause that
  `PUH.executeEmergencyUpgrade` clears), then the eight `prepareUpgradeProxiesCalls` impl swaps
  (`L1MessageRoot` is a plain `upgrade`; v31's `initializeL1V31Upgrade` reinitializer is gone),
  then the two `setL1InteropHandler` wiring calls — present only when this run deployed the
  handler, which PUVT decides from the CREATE2 log rather than from the call list.
- Stage 1 per-CTM (9 calls): `checkDeadline`, `checkMigrationsPaused`, the four
  `prepareUpgradeCTMCalls` proxy swaps, then `setDefaultUpgrade`, `setChainCreationParams`,
  `setNewVersionUpgrade`. `setDefaultUpgrade` is checked to store the _generic_
  `DefaultUpgradeZKsyncOS` and explicitly not this release's one-shot `V32UpgradeZKsyncOS` —
  storing the one-shot contract would silently re-run this release's migration on a later patch
  upgrade.
- Stage 2 expected `canonical + 13` calls unconditionally; the 13 are the new-Gateway bring-up
  block, and v33 brings up no Gateway. Now conditional on the artifact carrying `[new_gateway]`.

Three further things surfaced while doing this and are worth knowing:

- **Four constructor signatures were stale.** `ExecutorFacet` takes no arguments, and
  `MailboxFacet`, `L1Nullifier` and `L1AssetRouter` no longer take `eraChainId` /
  `eraDiamondProxy`. PUVT expected the v31 shapes.
- **`L1MessageRoot.ERA_GATEWAY_CHAIN_ID` had two sources of truth.** `DefaultCoreUpgrade.s.sol`
  reads `[legacy_gateway] chain_id` from the _upgrade input_ and passes 0 when absent; PUVT read
  it from _permanent-values_, where testnet carries a documented placeholder (EVM-1200) that no
  contract should be constructed with. PUVT now mirrors the deploy script.
- **The core `ProxyAdmin` was checked by bytecode hash.** It predates this release, so its code
  will never match the current `TransparentProxyAdmin` artifact — which is why two historical
  hashes were already hard-coded as exceptions. Replaced with the property that actually has to
  hold for the stage-1 swaps to execute: it has code, and its owner is the governance issuing
  the calls.

### Known gap in the emitted artifact

`ecosystem.toml` records `bytecodes_supplier_addr` and `permissionless_validator_addr` but no
matching `*_implementation_addr`, so a reader cannot tell from the artifact alone which
implementation those two proxies are upgraded to. PUVT works around this by requiring the
address in the governance call to be a contract this upgrade CREATE2-deployed from
`l1-contracts/BytecodesSupplier` / `l1-contracts/PermissionlessValidator` — a stronger tie than
comparing two artifact fields, but it does not make the artifact self-describing. Adding the two
fields to the serializer is a one-line change on each side; it was not done here because it
changes `ecosystem.toml` and therefore forces a full regen of the scenarios and the provenance
check.

### The 18 warnings

All expected. Sixteen are ZKsync OS chains still on v0.29/v0.30 — this upgrade starts from v31,
so they cannot take it until they get there (see "Preconditions" above). One is chain 278701 on
v0.31.0 rather than v0.31.1, which is fine: the old-version check compares major.minor. One is
chain 301, which sits on a CTM this artifact does not touch.

## Reproducing

```bash
# 0. Toolchain: foundry-zksync v0.1.5 (.github/actions/install-zksync-foundry) on PATH,
#    plus `cd protocol-ops && cargo build --release`.
#    Build with the DEFAULT profile — see "Why the default profile" below. Do NOT set
#    FOUNDRY_PROFILE=anvil-interop here, even though other anvil-interop tooling does.
yarn da build:foundry && yarn sc build:foundry && yarn l1 build:foundry

# 1 + 2. Prepare against a Sepolia fork, then rehearse the bundles on it.
cd l1-contracts/test/anvil-interop
DEPLOYER_PK_FILE=<path> L1_FORK_URL="$SEPOLIA_RPC" ./regen-upgrade-calldata.sh testnet

# 3. Broadcast the DEPLOYER bundle (Camp A) to real Sepolia. Filter the manifest first —
#    upgrade-broadcast wants a --key per distinct signer, and the other bundle is signed by
#    an EOA we do not hold. Idempotent: re-run to resume, deployed CREATE2 targets are skipped.
protocol_ops ecosystem upgrade-broadcast \
  --manifest <out>/prepare/manifest-deployer-only.json \
  --l1-rpc-url https://ethereum-sepolia-rpc.publicnode.com \
  --key "0x<deployer>=0x<key>" --out <out>/sepolia-deploy-executed.json

# 4. Emit the simulator scenario + the committed sim-inputs.
protocol_ops ecosystem governance-toml-to-simulator --env testnet \
  --camp-a-signers 0x<deployer> --ack test_upgrade_chain_zkos \
  --include-manifest <out>/sim-inputs/manifest.json \
  --out <out>/simulator/<date>-v0.33.0-atomic-interop-testnet-1-ecosystem.json
protocol_ops ecosystem governance-toml-to-simulator --env testnet \
  --camp-a-signers 0x<deployer> --emit-sim-inputs <out>/sim-inputs

# 5. Rehearse the scenario (forks Sepolia; needs the step-3 deploys to be on chain).
yarn --cwd <transaction-simulator> simulate --file <scenario.json>
```

### Why the default profile

`anvil-interop` sets `cbor_metadata = false`, stripping the trailing metadata blob so CREATE2
addresses come out identical on any machine. This artifact deliberately does **not** use it.

PUVT resolves each deployment by hashing its creation code and looking the hash up in
`AllContractsHashes.json`, which is generated under the default profile. A metadata-stripped
build is ~54 bytes shorter per contract (measured on `L1Bridgehub`: 18824 vs 18878), so no
deployment ever matches and provenance reports every contract as "not present in the create2
deployments" — the check silently verifies nothing.

The cost is that CREATE2 addresses now depend on the metadata hash, which embeds source paths.
A reviewer re-running the prepare from a different checkout path will get **different
addresses**. Verify the artifact by its contents and by the on-chain deployments listed in
`transactions.txt`, not by diffing addresses against your own run.

### Emit sim-inputs _before_ the scenarios, or delete it first

`governance-toml-to-simulator` prefers `<env-out>/sim-inputs/manifest.json` over `prepare/` when
both exist. A stale `sim-inputs/` therefore wins silently: the first scenario emitted after the
profile switch carried the _previous_ build's ServerNotifier implementation, and only the
provenance check's byte comparison caught it (one differing word out of 714).

### Salts must be rotated per regen

`[contracts] create2_factory_salt` and the `[create2_factory_salts]` entry in
`../../testnet.toml` were minted fresh for this run. CREATE2 returns the _previously
deployed_ contract for a repeated (salt, initcode) pair, so a regen that reuses a salt
silently keeps old bytecode. Mint new ones before re-running:

```bash
python3 -c "import secrets; print('0x'+secrets.token_hex(32))"
```

## Camp A / Camp B

Every tx in the prepare has a signer, and there are exactly two camps:

- **Camp A — we hold the key.** The deployer EOA's bundle (32 CREATE2 deploys +
  `BytecodesSupplier.publishBytecodes`). Broadcast to real Sepolia in step 3; **never** put
  into the simulator scenario, whose fork inherits the effect from chain tip. Re-running it
  there fails with `AddressAlreadySet(...)`.
- **Camp B — we do not hold the key.** Here: one `ChainAdmin.multicall` from
  `0x5555555590930f501c88B73Ea43B3EEb5A71643c` (owner of the CTM admin
  `0x7cbdDA00285de05a1353803db38770043e359B6d`) wrapping
  `ProxyAdmin.upgrade(serverNotifierProxy, newImpl)`. It goes into the scenario with
  `from = bundle.target`, and the simulator impersonates it.

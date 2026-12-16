# Upgrade scripts — runbook

How a registry-driven upgrade is prepared, composed, verified, replayed and how chains cross.
Why the pieces look the way they do is in
[the architecture document](../../../docs/registry-driven-upgrades.md); what the executor calls
governance makes do on-chain, and in which order, is in
[the coordination spec](../../../docs/ecosystem-upgrade-coordination.md). The roles, the
artifacts and the order of the phases are in
[docs/ecosystem-upgrade.md](../../../docs/ecosystem-upgrade.md). Start a security
review from the [root README review guide](../../../README.md#reviewing-registry-driven-upgrades).

The Forge scripts in this directory are not run with `forge script` directly in a rollout:
`protocol_ops` (see [protocol-ops/README.md](../../../protocol-ops/README.md)) invokes their entry
points on an Anvil fork and turns the recorded broadcasts into Safe bundles. `chain upgrade` and
`chain set-upgrade-timestamp` go through `AdminFunctions.s.sol`. In a rollout `protocol_ops` runs in
the released image, from the root of a checkout of its commit (`./protocol-ops.sh --tag sha256:<digest>`,
as below; [release flow](../../../.github/workflows/README.md#release-flow)). File arguments are then
paths in the image: the image's own files, `l1-contracts/script-out/` and each upgrade's `output/`
(the wrapper mounts those from the checkout), or what `EXTRA_MOUNTS` mounts.

## Layout

- `default-upgrade/` — the version-independent prepare pipeline. `DefaultCoreUpgrade` (ecosystem
  side) deploys each L1 ecosystem implementation the version declares changed, reuses the rest
  (each must already run the code the current sources produce) and pins the replacements in a
  Core-domain `ProxyUpgradeTransition`.
  `DefaultCTMUpgrade` (per-CTM side) deploys the release members the version changes, the
  `CTMTransition` and, when a CTM-domain implementation changes, a CTM-domain
  `ProxyUpgradeTransition`, each independently. Neither emits the executor calls — each is a
  function of an (executor, object) pair the prepares report, and the merge derives them; anything
  else a version needs governance (or an admin) to do goes through `declareExternalAction`
  (`ExternalActionsLib`) and is listed in the output's `external_actions`.
  `DefaultChainUpgrade` is the per-chain leg the Foundry integration tests use; the chain reads its
  cut from the CTM.
- `v<minor>/` — the current release's edge, for the minor version of
  `configs/genesis/zksync-os/latest.json`: `CoreUpgrade_v<minor>` and `CTMUpgrade_v<minor>` subclass
  the default scripts and override only what the release changes. It is the template for the next
  one.
- `SystemContractsProcessing.s.sol` — the L2 force-deployment set shared by genesis and upgrades.
- `EmergencyUpgradeCalldata.s.sol` and its companions — executing a prepared package as an
  emergency upgrade ("Emergency execution" below).

Other one-off scripts of shipped upgrades live on their release branches, not here.

## 1. Inputs

Per-environment inputs are `upgrade-envs/<version>/<env>.toml` (the current release's are in its
`upgrade-envs/v<major>.<minor>.<patch>-<name>/`), permanent values `upgrade-envs/permanent-values/<env>.toml`.
Keep inputs minimal — the prepare reads the departing version, the live implementations, the
CTM's owner and the ecosystem `ProxyAdmin`'s owner from L1. One input cannot be derived and must
be carried forward from the previous prepare's output: `[contracts] eip7702_checker`
(`upgrade-envs/README.md` explains why omitting it replaces the Mailbox facet on every chain).

## 2. Prepare and compose

```sh
./protocol-ops.sh --tag sha256:<digest> ecosystem upgrade-prepare-all \
  --env <env> --l1-rpc-url <rpc> --deployer-address <EOA>
```

On one anvil fork of L1, in this order:

1. `AdminFunctions.ensureCtmsAndProxyAdminsOwnedByGovernance` — the ownership precondition.
2. The core prepare (`noGovernancePrepare`): each ecosystem implementation the version declares
   changed is redeployed, and every other one reused when it already runs the code the current
   sources produce (refused otherwise), then the Core-domain `ProxyUpgradeTransition` (none when the run deployed no ecosystem
   implementation), pinning the `DefaultProxyUpgradeEngine` it deploys (`deployProxyUpgradeEngine()`
   is the override point for a release engine with follow-up calls). Output `[registry]`:
   `core_transition_addr` (zero when none) and
   `core_upgrade_executor_addr` — the executor read from the live ecosystem `ProxyAdmin`'s owner.
3. Each ZKsync OS CTM prepare, in input order (Era CTMs are skipped): every release member the
   version names in `changedReleaseMembers()` is redeployed, and every other one reused when it
   already runs the code the current sources produce (refused otherwise); the release itself is new on every version bump
   and reused only by an infrastructure-only edge. Then the transition (validated) unless the
   version declares an infrastructure-only edge, the CTM-domain `ProxyUpgradeTransition` when a
   CTM-domain implementation changed. The prepare refuses an upgrade with no core transition, no
   CTM-domain object and no transition. The CTM executor is read on-chain (the CTM's owner, bound
   to it). Output `[registry]`: `ctm_transition_addr`, `ctm_infrastructure_transition_addr` (each
   zero when none), `ctm_release_addr` and `ctm_upgrade_executor_addr` (nonzero whenever one of
   those objects exists). As on the core side, the CTM-domain transition pins the engine.
4. On PUH-governed environments whose release input declares `redeploy_zk_governance = true`, the
   PUH/Guardians redeploy (`zk_governance.rs`). `yarn new-release` drops the key, so a release declares it
   only on purpose. The deployer plan check refuses such a release until it learns the redeploy's salt
   and artifacts ([Deployer signing](../../../docs/upgrade-operations.md#deployer-signing)).
5. The merge (`upgrade.rs::write_merged_ecosystem_toml`) writes `<env-out>/ecosystem.toml` with ONE
   governance bundle, `[governance_calls] calls`: the merger's own extras (PUH wiring when the
   release redeploys the governance set) → the core prepare's declared calls → the executor legs,
   derived from the `[registry]` objects and executors the prepares reported, one contiguous run in
   canonical order (`applyL1Upgrade(core_transition_addr)`,
   `applyInfrastructureUpgrade(ctm_infrastructure_transition_addr)`,
   `applyCTMUpgrade(ctm_transition_addr)`, each only when its object is nonzero; none for a
   replacement) → the CTM prepare's declared calls. The layout is documented on that
   function. The merge authors nothing else and refuses a prepare's `[governance_calls] calls`
   unless every call is a declared external action — matched by identity, target, value and
   calldata alike, not by headcount (`check_bundle_provenance`).

Every prepare deployment rides the CREATE2 factory; the deployer's Safe bundles and `manifest.json`
land under `--out` (default `upgrade-envs/<version>/output/<env>/protocol-ops/prepare/`). Each
prepare output also records every contract the run deployed through `deploySimpleContract` or as a
proxy implementation — reused deployments included, since the factory returns the existing address —
in `[member_deployments]`, keyed by address: the contract, the CREATE2 factory, the salt and the exact
constructor arguments (`MemberDeploymentsRecord`). The merge carries it under `[core]` and
`[ctms.<key>]`, and the review ([§4](#4-verify)) re-derives every member the package newly
installs from it.

## 3. Review

The reviewable content is the objects, not the calldata. For each object in `[registry]`, read the
manifest (`getManifest()`) and compare `manifestHash()` with the audited manifest; that the
objects at those addresses were built from it is what step 4 establishes. Then read
`external_actions`: one `[[external_actions]]` entry per call the objects do not describe,
carrying the call itself (`target`, `value`, `data`) beside its `phase` (`governance` or `admin`),
`label` and the `authority` that performs it. A registry-driven upgrade has none beyond the
merger's extras.

## 4. Verify

```sh
./protocol-ops.sh --tag sha256:<digest> ecosystem verify-bootstrap \
  --ecosystem-toml <env-out>/ecosystem.toml --l1-rpc-url <rpc> --expected-governance-owner 0x... \
  --env <env> \
  --executor-record <the ecosystem/ctm init outputs, or the v35 bootstrap package, that deployed the executors> \
  [--create2-salt <a salt the package does not record>]
```

Run it before every vote: governance approves the exact deployed objects, and this is where their
construction is established ("Provenance and validation" in the architecture document).
`verify-bootstrap` (alias `verify-package`, `upgrade_verification/registry/`; the name predates the
removal of the bootstrap edge in v36) verifies a registry-driven package against live L1 and
decides from the package itself which kind it is: an upgrade driven through the domain executors'
legs, or the replacement of a committed transition (prepared by `DefaultTransitionReplacement` or a release's
subclass of it). It
checks every object's construction (the write-once objects from their manifests — under the salts each prepare leg records in its output
(`create2_factory_salt`) — and the executors from the `[upgrade_executors]` record of the run that
deployed them, without which an executor is unverified), that every object and every member it
names runs the reviewed build's code for its role (a transition's engine the one its edge needs), that every member
the package newly installs
re-derives from its `[member_deployments]` record with each constructor argument equal to the live or
env value the prepare took it from (without a record it is unverified), that `ZiskVerifier`'s
`SNARK_VERIFIER()` runs the reviewed `PilfflonkVerifier` build, that every proxy row names its slot's proxy,
the bound authority and the owner the upgrade is driven by, every row's departing implementation,
that chains crossing the edge keep the system-proxy logic new chains get, readiness, that no
chain on the CTM is below v35 when the package lands the v36 CTM, by the edge into v36 or by an
infrastructure row swapping the CTM proxy (step 6),
and that the calldata governance signs invokes the reviewed upgrade, in canonical order, and
nothing else. What it
checks and deliberately does not is in its module docs,
[`protocol-ops/src/upgrade_verification/registry/mod.rs`](../../../protocol-ops/src/upgrade_verification/registry/mod.rs).

## 5. Deployer broadcast

Replay the deployer bundles under the EOA keys, one transaction per call. Do not send a deployer
bundle as one Safe UI batch: its deploys together exceed EIP-7825's 2^24 per-transaction cap, and
after Glamsterdam single deploys exceed it on their own (their state gas is outside the cap), which
`upgrade-broadcast` accounts for:

```sh
./protocol-ops.sh --tag sha256:<digest> ecosystem upgrade-broadcast --manifest <out>/manifest.json --l1-rpc-url <rpc> --key 0x<addr>=0x<key>
```

`upgrade-broadcast` checks nothing it signs: run the deployer plan check first
([what it admits](../../../docs/upgrade-operations.md#deployer-signing)). For a deploy bundle, sign
with `replay-bundle` instead, which refuses a checkout other than the bundle's clean
`contracts_commit`, then runs the check, then broadcasts:

```sh
cargo run -p protocol_ops -- ecosystem replay-bundle --bundle <bundle> --rpc <rpc> --key 0x<key>
```

For a prepare output that is not packed into a bundle, run the check against the env's reviewed
inputs before the `upgrade-broadcast` above:

```sh
cargo run -p protocol_ops -- ecosystem check-deployer-plan --manifest <out>/manifest.json \
  --ecosystem-toml <env-out>/ecosystem.toml --deployer 0x<addr> --env <env> --l1-rpc-url <rpc>
```

## 6. Governance

**Before the v36 proposal executes, every chain on the CTM must be at v35 or later**: past it, a
chain below v35 has no upgrade path (step 7). Move each such chain to v35 first, while the v35 CTM
still serves it; `verify-package` reports every chain still below v35 as an error.

```sh
./protocol-ops.sh --tag sha256:<digest> ecosystem upgrade-governance --env <env> --l1-rpc-url <rpc>
```

replays the governance bundle of `<env-out>/ecosystem.toml` on a fork as governance, fails unless
the fork is left in the state the package describes
([where each check lives](../../../docs/ecosystem-upgrade.md#where-each-check-lives)), and
emits the governance Safe bundle; `ecosystem governance-toml-to-simulator` emits the transaction-simulator JSON.
Monitoring and recovery: the [operations document](../../../docs/upgrade-operations.md).

## Emergency execution

On a PUH-governed environment (`governance_kind = "puh"`) the package can run as an emergency
upgrade instead of step 6: `EmergencyUpgradeBoard.executeEmergencyUpgrade` has the
`ProtocolUpgradeHandler` execute the calls at once. The scripts make ONE emergency proposal of the
governance bundle in `<env-out>/ecosystem.toml` (`[governance_calls] calls`).

1. Dry run on a fork before any approval is collected. It impersonates the board, so only the
   signature check is skipped:

   ```sh
   forge script deploy-scripts/upgrade/VerifyEmergencyUpgrade.s.sol:VerifyEmergencyUpgrade \
     --sig 'verify(address,string)' <puh> <env-out>/ecosystem.toml --rpc-url <fork>
   ```

2. Emit the calldata. This step is read-only and needs no key:

   ```sh
   forge script deploy-scripts/upgrade/EmergencyUpgradeCalldata.s.sol:EmergencyUpgradeCalldata \
     --sig 'run(address,string)' <puh> <env-out>/ecosystem.toml --rpc-url <l1>
   ```

   It prints one `approveHash` transaction per required approval: the first `EIP1271_THRESHOLD`
   members of the Guardians, then of the Security Council, then the ZK Foundation Safe. The one EOA
   that owns every approving Safe sends them. The board call comes last and any account may send it.
   The script refuses a board whose approving Safes are not 1-of-1 Safes of that EOA, the staging
   setup, because the "approved hash" marker it emits stands for that owner's approval only.

Gotchas:

- **Governance redeploy.** In a release that redeploys the governance set (`redeploy_zk_governance`),
  the rewiring runs inside the proposal. The proposal is still approved through the board the
  handler names when the calldata is emitted. The deployer plan check refuses such a release for
  now (step 5).

Companions:

- `VerifyEmergencyApproveHash.s.sol` (`run(address)`, fork only) checks that the board accepts the
  approved-hash route, using an empty proposal.
- `SecurityCouncilEmergencyStageUpgrade.s.sol` and `SecurityCouncilApproveStageUpgrade.s.sol` cover
  the SIGNED route through `Utils`. They need the Safes' owner key and read the env vars
  `PROTOCOL_UPGRADE_HANDLER`, `PRIVATE_KEY` and `UPGRADE_ID`. The first executes an empty emergency
  proposal; the second records the Security Council's approval of a standard-path proposal id.
- A fix outside a prepared package — restoring a single CTM-domain proxy, say — is a
  `CTMUpgradeExecutor.forward` call, packaged by the same builder from a file whose
  `[governance_calls] calls` (an `abi.encode(Call[])`) carries it.

Tests: `test/foundry/l1/integration/emergency-upgrade/`.

## 7. Chain crossing

After the governance proposal, each chain crosses on its own: `protocol-ops chain upgrade` runs
`AdminFunctions.upgradeChainFromCTM`, which encodes the cut-reading entrypoint
(`UpgradeChainCall`) and refuses a chain below v35.
Who may trigger the crossing and when is `CTMUpgradeExecutor.upgradeChain`'s policy (architecture
document, "Flow: upgrading"). `chain set-upgrade-timestamp` schedules it on the ServerNotifier
({docs/upgrade-scheduling.md}); `chain set-da-validator-pair` restores the DA pair the
upgrade resets.

A chain below v35 cannot cross: its version has no committed transition, and v36 removed the
cut-taking path (`ChainTypeManager.upgradeChainFromVersion(chainId, oldVersion, cut)` and the
`ValidatorTimelock` forwarder) that brought pre-v35 chains across the v35 bootstrap edge, along with
the `upgradeCutHash` and `protocolVersionVerifier` views a pre-v35 chain's upgrade reads. The v36
package installs those trimmed `ChainTypeManager`, `ValidatorTimelock` (`MultisigCommitter`) and
`ServerNotifier` implementations through its CTM-domain leg (`applyInfrastructureUpgrade`), ahead of
the commit.

**Node pre-flight.** A node follows a registry-driven edge as
[Node integration](../../../docs/node-upgrade-integration.md) requires; a zksync-os-server
release without it stops on the chain's first `UpgradeTimestampUpdated` of such an edge. Before any
`chain set-upgrade-timestamp` of such an edge, confirm that every node of every chain that will
cross runs a server release that meets that page, and schedule a chain only once all of its nodes
do. Server and monitoring consumers read the final transaction through
`transition.l2UpgradeTx(bridgehub, chainId)`, which uses the same chain-context composition as
execution; there is no `getL2UpgradeTxData(bridgehub, chainId, zksyncOS, data)`, so its external
consumers must be updated and verified before rollout.

**After a transition replacement.** `replaceUpgradeTransition` changes what a chain departing that
version crosses
([replacing a committed transition](../../../docs/ecosystem-upgrade-coordination.md#replacing-a-committed-transition)).
Before it executes, check that no chain still on that version has a schedule
(`ServerNotifier.protocolVersionToUpgradeTimestamp(chainId, oldVersion)`) that has already passed:
its nodes may have executed the replaced edge's L2 transaction, which is not the one its crossing
would record. After it executes, the admin of every chain that had scheduled that departure re-runs
`chain set-upgrade-timestamp`; nodes resolve the edge at execution
([requirement 4](../../../docs/node-upgrade-integration.md#requirements)).

**DA during a crossing.** `chain upgrade` leaves the chain's DA setup as it is unless
`--da-mode <mode> --l1-da-validator <address>` names the one it moves to, set in the same multicall;
`--l2-da-commitment-scheme` overrides the scheme the mode derives and is refused without
`--da-mode`. The multicall sets the DA after the cut, so a chain with interop enabled on a pair the
`RollupDAManager` of the AdminFacet its cut installs doesn't allow, which the cut refuses, moves with `chain set-da-validator-pair` first
([publishing DA requirement](../../../docs/interop-gating.md#publishing-da-requirement)):
`chain set-upgrade-timestamp` and `chain upgrade` refuse it until it has, and `chain upgrade` refuses
a bundle that moves such a chain to a pair the manager doesn't allow. The bundle sets the pubdata content only when the mode changes it, so a permanent rollup
can move its pair in the same multicall. From v33 on, `chain upgrade` refuses to prepare a crossing
after which the chain (with what the bundle sets, and its live DA pair and `getPubdataContent()` for
the rest) commits full pubdata and delivers nothing, which does not prove; commits full pubdata
through an L1 DA validator that does not check its delivery; commits the log region and delivers
nothing L1 checks, unless `--acknowledge-unrecommended-noda` is passed; or commits full pubdata
while priced as a validium. A blobs or calldata scheme is checked only through a pair the
`RollupDAManager` of the AdminFacet the cut installs allows; `pubdata-keccak256` takes any external DA validator on trust, but not a
rollup one or the no-DA validator the chain runs today. The one exception is a chain already at or
past v33 whose crossing sets no DA: with `--acknowledge-unrecommended-noda` it keeps the setup it
runs today, whichever of these it is; a crossing that sets the DA is refused as above.

## Preparing the scripts for a new upgrade

On the next release's branch, merge the outgoing release's branch first. From the repo root, preview
the plan and review its changes before creating the release:

```sh
yarn new-release <name> --previous-release-ref <outgoing-release-ref> --dry-run
```

After reviewing the preview, create the release:

```sh
yarn new-release <name> --previous-release-ref <outgoing-release-ref>
```

The explicit ref freezes the outgoing release's chain states for the upgrade tests; the local
snapshots on the next release's branch may already include new contracts. `new-release` bumps the
genesis protocol version, creates `upgrade-envs/v0.<minor>.0-<name>/` from the current release's inputs with fresh salts, and
generates `v<minor>/CoreUpgrade_v<minor>` and `CTMUpgrade_v<minor>` as plain subclasses of the default
scripts unless the branch already carries them. protocol-ops' defaults and the generate workflow
follow the genesis version, so they move with the bump. The header of `scripts/new-release.ts`
lists what it changes and what it leaves to you.

Start from the current release's `v<minor>/`: inherit the `Default*Upgrade` bases, override
`deployNew*Contracts` with the contracts the release changes, name every release member you replace
in `changedReleaseMembers()`, and keep everything else derived. Declare every contract the release
changes, even when only its constructor changed: the build has no CBOR metadata, so such a change keeps
the runtime code, and only the declaration makes the prepare redeploy it.

**Declare what the upgrade is.** `DefaultCTMUpgrade.upgradeKind()` returns `ChainRelease` by
default — the edge deploys the upgrade engine and a `CTMTransition`, and the protocol version
moves. An upgrade that only replaces ecosystem or CTM-domain singletons behind their proxies
overrides it with `InfrastructureOnly`: no transition, no engine, no cut, only the proxy upgrade
transitions, so a `ValidatorTimelock` swap costs no fleet-wide version adoption. The
declaration is a version-script hook rather than an input key for the same reason
`changedReleaseMembers()` is one — what an upgrade sets out to change is a property of the release,
identical on every environment — and the version numbers are checked AGAINST it: an
infrastructure-only edge whose input names another version is refused, and so is a chain-release
edge whose input forgot to move it.

**Every implementation the run deploys must be installed.** Preparation refuses an implementation
it deployed that no inventory row installs, unless the version names its slot in
`uninstalledCoreDeployments()` / `uninstalledCTMDeployments()` — a deployment nothing references is
either a swap that will silently not ship or a row builder nobody wrote, and both look like a
successful prepare from the output alone.

A release whose L2 built-ins change must also author the L2
side (`authorL2Side`: delegate/extra bytecode infos, the pinned composer and the bytecode
artifacts needed to publish the constructed plan’s factory dependencies) because the release-pair derivation puts the
changed built-ins in the L2 leg. `standardL2Side()` is the stock one: `L2DefaultUpgrade` through
`L2DefaultDelegateCalldataComposer`, and the L1-only side on a patch edge. Any governance or
admin call the version needs beyond the executor legs is a `declareExternalAction`.

Register new L2 built-ins in `SystemContractsProcessing.s.sol` and, for the genesis path, in the
genesis generator, so that upgraded and freshly created chains match
([`docs/ai-review/docs/genesis-and-upgrades.md`](../../../docs/ai-review/docs/genesis-and-upgrades.md)).

After the release-specific scripts and inputs are ready, run `cd protocol-ops && cargo test`, both
Anvil upgrade suites (`yarn test:upgrade` and `yarn test:upgrade-recurring` in
`l1-contracts/test/anvil-interop`), and the Foundry upgrade suite
(`forge test --ffi --match-path 'test/foundry/l1/integration/UpgradeTest*'` in `l1-contracts`).

## Testing an upgrade end to end

- `test/foundry/l1/integration/UpgradeTest_Local.t.sol` — the release's edge through the real
  prepare pipeline, in-forge, over the previous release's frozen L1 state, including a chain crossing.
- `test/foundry/l1/integration/UpgradeTestRecurring_Local.t.sol` — RECURRING prepares on the
  ecosystem that fixture leaves behind: the infrastructure-only, chain-release, mixed and
  three-leg shapes preparation can emit, each run as its ordered bundle, and the ones it must
  refuse (an upgrade that changes nothing, either version/kind contradiction, an orphaned
  deployment on either domain).

  The states, like the build, carry no CBOR metadata, and a prepare decides reuse by comparing
  code, so these hold a release to declaring every contract whose code it changes.

- `test/anvil-interop/run-upgrade-test.ts` — the release's edge driven end to end by protocol-ops
  against the frozen departing-version chain states, then a same-minor patch on the same
  chains (required to derive no facet cut). Each hop's merged artifact is verified and asserted to
  carry its executor legs as one contiguous run in canonical order, and one transaction must emit
  every leg's domain event, in order.
- `test/anvil-interop/run-recurring-upgrade-test.ts` — the registry-driven hop with objects
  deployed by the harness itself.
- `test/foundry/l1/unit/concrete/Upgrades/registry/` — the bundle-execution (all legs in one
  `Governance` proposal), executor-domain, executor, transition-replacement
  and individual-upgrade suites.

Script retirement — what tooling still decides and the batches that move it on-chain — is
tracked in [the retirement plan](../../../docs/upgrade-script-retirement.md).

## Rules

- Never use `try`/`catch` or `staticcall` in these scripts. A revert means the script is being
  run at the wrong time or against the wrong state; fix that instead of masking it.
- Read addresses from L1 (through the Bridgehub) rather than adding input fields; the inputs a
  release needs are listed in [`upgrade-envs/README.md`](../../upgrade-envs/README.md).
- Every release ships with the anvil-interop upgrade test (`test/anvil-interop/run-upgrade-test.ts`,
  above), which runs these scripts end to end on the previous release's chain states.

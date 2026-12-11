# Registry-Driven Protocol Upgrades

A protocol upgrade is a set of **write-once contracts** deployed ahead of time. Governance approves
the object addresses and the contents they commit to; the contracts validate them and the executors
apply them. What governance signs is one proposal: a fixed-signature call per object on the executor
of its domain, in a canonical order, plus whatever the prepare declared as an external action.

**Scope:** L1 + L2 era-contracts, upgrade tooling, governance proposal shape.

The Era (EraVM) and ZKsync OS ecosystems are split: Era chains and the Era CTM take nothing from v34
on and stay on their own line, also where an Era CTM is registered on the same Bridgehub (ZKsync OS
testnet). Every prepare, bootstrap and package described here is ZKsync OS only.

This is the architecture document. Two other documents complete it and are not restated here:

- [`ecosystem-upgrade-coordination.md`](./ecosystem-upgrade-coordination.md)
  is the **coordination spec**: what each domain executor's entrypoint does, the order governance
  calls them in within one proposal, and where ordering and atomicity are enforced.
- [`l1-contracts/deploy-scripts/upgrade/README.md`](../l1-contracts/deploy-scripts/upgrade/README.md)
  is the **runbook**: how a prepare is run, composed, verified, replayed and how chains cross.

[`upgrade-operations.md`](upgrade-operations.md) keeps the operational policies that belong to
neither: the ServerNotifier's place in the CTM domain, executor succession, monitoring, recovery and the
incident-only migration pauses.

Start with the [contract maps](#contract-map) for the component inventory, then read
[objects](#objects), [authority](#authority) and [upgrading](#flow-upgrading). The central security question is whether the reviewed objects and the
declared external actions account for every executable change: review source/target edges,
target identities, the deployed code at every named address, initializers, engine and composer
code and ownership changes together, check that the proposal carries every leg the upgrade needs in
canonical order, and include governance's `forward` and executor-replacement powers. Execution
verifies the applied L1 state, not completion on every L2 chain.

## Model

Two objects, deliberately separate:

|          | **Release**                                                                                                               | **Transition**                                   |
| -------- | ------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------ |
| Answers  | what a chain **is**                                                                                                       | how release A **becomes** release B              |
| Contains | complete facet set (routing self-described by the facets), `DiamondInit`, verifier, genesis params, force-deployment data | upgrade engine, chain schedule, L2 plan          |
| Version  | the protocol version it IS — one release per version                                                                      | reads its `old -> new` edge off its two releases |
| VM flag  | none — every release is a ZKsync OS release                                                                               | —                                                |

A release is the chain state of ONE protocol version: everything a chain _runs_ belongs to it,
including the verifier (the chain stores it as `s.verifier`), and so does the version number itself.
What a release does **not** carry is anything about _when_ — the schedule is the transition's. A
transition authors no version edge: it reads it off its two releases. The CTM moves its version and
its `currentRelease` in one call — `setNewVersionUpgradeFromTransition` installs the transition's
`newRelease` — and refuses a release of any other version, so the pointer and the version cannot come apart. A bump
that changes no member still publishes a release, differing from its predecessor in the version alone.

**A transition's facet cuts are not authored.** They are derived from its
`(fromRelease, newRelease)` pair in the constructor and stored: a full reinstall — remove the
departing release's routing, install the target's. One shortcut to an empty cut, by value: two
releases whose routing is byte-identical. Governance
reviews two releases plus the transition's own fields; the cuts are computed, not written.

A transition describes one CTM's chain-version edge and nothing else. Infrastructure changes belong
to a third object, the **proxy upgrade transition** (one per domain), which is also what makes them
separable: replacing a singleton behind a CTM-domain proxy is an upgrade with no transition at all,
and therefore costs no chain-version edge. See
[the coordination document](./ecosystem-upgrade-coordination.md).

## Contract map

The upgrade change introduces **6 production contract types**, all deployed on L1. They are
two persistent executors, three write-once upgrade records and the L1 calldata composer. The larger
file count also includes **two abstract bases**, **twelve internal libraries**, **twelve runtime
interfaces** and **two data-only files**. Libraries
and inherited bases add code to their callers, rather than additional protocol deployments.

These small maps show records, authority and shared code separately. Existing contracts
appear as context and are marked explicitly. [The runbook](../l1-contracts/deploy-scripts/upgrade/README.md)
covers the preparation scripts and CLI commands around these contracts.

### Records and their references

Dashed arrows are reads or stored references. An upgrade carries any nonempty subset of the three
top objects and nothing links them: the governance proposal applies them in order. A transition
always names both releases.

```mermaid
flowchart TB
    CORE["ProxyUpgradeTransition · Core domain<br/>ecosystem proxy inventory"]
    INFRA["ProxyUpgradeTransition · CTM domain<br/>CTM-domain proxy inventory"]
    TRANS["CTMTransition<br/>schedule, engine, derived cuts and L2 plan"]
    PROXIES["Ecosystem and CTM-domain proxies · existing"]
    FROM["CTMRelease<br/>source version"]
    TO["CTMRelease<br/>target version"]
    ENGINE["DefaultUpgrade · existing, extended"]
    COMPOSER["L2DefaultDelegateCalldataComposer<br/>L1 view contract for the L2 delegate"]

    CORE -.->|"rows: proxy, expectedOldImpl, implNew"| PROXIES
    INFRA -.->|"rows"| PROXIES
    TRANS -.->|"fromRelease"| FROM
    TRANS -.->|"newRelease"| TO
    TRANS -.->|"chainUpgradeEngine"| ENGINE
    TRANS -.->|"l2Plan.delegateComposer, with a delegate"| COMPOSER
```

The two release boxes are instances of the same `CTMRelease` type, and the two inventory boxes of
the same `ProxyUpgradeTransition` type, told apart by the domain in their manifests. A release names
the facets, `DiamondInit`, verifier and genesis engine it installs, together with genesis data and L2
bytecodes.
It holds no executor or authority. The engine and composer boxes show the current production
implementations; manifests pin addresses and can name version-specific implementations. The
[authority map](#authority) shows which executors consume these records.

### Inherited code

Arrows point from a caller to the base it inherits. These bases do not introduce separate deployed
instances. `ManifestStorage` stores the encoded manifest and supplies the common hash; each record
retains its own typed decoder.

```mermaid
flowchart TB
    DOMAIN["CoreUpgradeExecutor<br/>CTMUpgradeExecutor"]
    RECORDS["CTMRelease · CTMTransition<br/>ProxyUpgradeTransition"]
    UBASE["UpgradeExecutorBase<br/>owner-only forward"]
    MBASE["ManifestStorage<br/>encoded manifest + manifestHash"]
    OWN["Ownable2Step · existing dependency"]

    DOMAIN --> UBASE
    UBASE --> OWN
    RECORDS --> MBASE
```

The existing engine hierarchy supplies the common diamond-storage upgrade logic. Arrows again
point from a contract to its base; no type in this diagram is new.

```mermaid
flowchart TB
    DEFAULT["DefaultUpgrade · existing, extended"]
    GENESIS["L1GenesisUpgrade · existing, extended"]
    GENBASE["BaseZkSyncUpgradeGenesis · existing"]
    BASE["BaseZkSyncUpgrade · existing, extended<br/>shared diamond-storage upgrade logic"]

    DEFAULT --> BASE
    GENESIS --> GENBASE
    GENBASE --> BASE
```

The L2 calldata composer implements `IL2DelegateCalldataComposer`; it is called on L1, and its output is executed
later on L2.

<details>
<summary>Interfaces and data declarations: no deployed instances</summary>

| Surface                       | New interfaces                                                                                                   |
| ----------------------------- | ---------------------------------------------------------------------------------------------------------------- |
| Executor authority            | `IUpgradeExecutorBase`, `ICoreUpgradeExecutor`, `ICTMUpgradeExecutor`                                            |
| Records and shared reads      | `ICTMRelease`, `ICTMTransition`, `IProxyUpgradeTransition`, `ICommittedUpgrade`, `IManifestHash`                 |
| Composition                   | `IL2DelegateCalldataComposer`                                                                                    |
| Compatibility and member APIs | `ILegacyChainTypeManager`, `ISelfDescribingFacet`, `IProxyUpgradeInitializable` (declared in `IUpgradeInit.sol`) |

`RegistryTypes.sol` defines manifests and rows. `ContractIdentifiers.sol` defines the inventory enums
and their counts; despite its directory name, it declares no library. Preparation-only interfaces
(`ICoreUpgradePrepare`, `ICTMUpgradePrepare`) and test doubles are outside this runtime inventory.

</details>

## Objects

All are storage-backed, built once from a manifest they take in the constructor, and commit
`manifestHash = keccak256(abi.encode(manifest))`. The struct definitions and their field docs are
in `l1-contracts/contracts/upgrades/registry/RegistryTypes.sol`.

| Contract                 | Holds                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| ------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `CTMRelease`             | `diamondInit`, `verifier`, `GenesisFacet[]` (address + freezability), `fixedForceDeploymentsData`, genesis params incl. the genesis upgrade, `l2BytecodeInfos` (the `L2EcosystemContract`-indexed implementation table), one shared `l2SystemProxyBytecodeInfo` shell                                                                                                                                                                                                                                                              |
| `CTMTransition`          | version edge, `fromRelease`, `newRelease`, `chainUpgradeEngine`, `oldProtocolVersionDeadline`, `upgradeTimestamp`, `AuthoredL2Plan`; **derived and stored:** `Diamond.FacetCut[]` and the L2 force deployments                                                                                                                                                                                                                                                                                                                     |
| `ProxyUpgradeTransition` | its `domain` and that domain's enum-indexed inventory of `(proxy, expectedOldImpl, implNew)` rows: `Core` for the SHARED singletons (bridges, Bridgehub, MessageRoot, …), `CTM` for the CTM-domain proxies, incl. the CTM itself. One instance per changed domain per upgrade. Also pins its `proxyUpgradeEngine` ([below](#follow-up-calls-the-pinned-upgrade-engine)); with no participating row it only runs that engine's hooks, and the upgrade review refuses it unless that engine is a reviewed one with hooks of its own. |

### Enum-indexed proxy inventories

Proxy upgrades are not carried as anonymous row lists. Each manifest carries a **complete row
array indexed by the canonical contract enum** — the SAME enum that identifies the contract for
deployment, one enum per domain (`ContractIdentifiers.sol`) — whose length must be exactly the
enum's member count (`L1_ECOSYSTEM_CONTRACT_COUNT` / `CTM_CONTRACT_COUNT`):

- `ProxyUpgradeTransitionManifest.proxyUpgrades` is indexed by `L1EcosystemContract` in the `Core`
  domain and by `CTMContract` in the `CTM` domain. The domain is part of the manifest, and the
  required length follows from it, never from the caller.

In the CTM domain only the members behind a proxy under the CTM-domain `ProxyAdmin` can
participate: ChainTypeManager, ValidatorTimelock, BytecodesSupplier, PermissionlessValidator, the
ServerNotifier and the L1InteropFeeManager.

Slot `uint256(member)` IS that contract's row; a slot whose `implNew` is zero is the **"not
upgraded" statement**. The length check means every contract of the domain HAS a slot and none can
be smuggled in, and the enum — being the same one deployment uses — is the single naming scheme end
to end. `ProxyUpgradeRowLib.toRows` flattens the array into the `ProxyUpgradeRow[]` the executors
apply, dropping the inert slots. An executor has its domain's inventory length compiled in and checks it
again after the engine returns, so a member appended to the enum needs a new executor.

**The slot is a label the chain does not bind.** On chain a row applies to whatever proxy its
`proxy` field names, provided the applying executor's `ProxyAdmin` administers it: a row placed in
another member's slot applies just the same, and the duplicate-row check compares proxies, not
slots. That a slot names its own member is established by package verification, which resolves
each slot's proxy from live state (the Bridgehub for the ecosystem domain, the CTM for the CTM
domain) and refuses a row naming any other contract. Rows also apply in enum order, so a row's
`initializeUpgrade` runs with the lower-numbered slots already upgraded and the higher-numbered
ones not yet: a reinitializer may depend only on lower-numbered members, which is part of
reviewing every new `initializeUpgrade`.

**What the length check does not give you.** It guarantees the SLOTS exist, not that preparation
populated every intended change: an inert slot is the same bytes whether the upgrade deliberately
leaves the contract alone or whether nobody wrote its row builder. Nothing on-chain can tell those
apart — only the run that produced the deployments can. That is why preparation refuses an
implementation it deployed that no row installs and no version script named as deliberately
uninstalled (`_requireDeployedImplementationsInstalled` on both `DefaultCoreUpgrade` and
`DefaultCTMUpgrade`; `uninstalledCoreDeployments` / `uninstalledCTMDeployments` are the
declarations). A reviewer reading a manifest is reading recorded decisions, and still has to check
them against the release.

**A row has no admin of its own.** Every row is applied through the applying executor's bound
`ProxyAdmin`, which administers every proxy of its domain — the ServerNotifier included.
A row under an admin the executor does not own reverts, and so does an object of the other domain
(`ProxyUpgradeDomainMismatch`): a misbound executor is a configuration error, not something to skip
past. `applyRows` re-reads every row after the swaps and reverts
unless each proxy runs its `implNew`, so execution verifies what it applied in the same transaction.

### Reinitializers: a fixed call, no data

A row never carries calldata. Its `callInitializeUpgrade` BOOLEAN is the entire reinitialization
surface: when set, the apply performs `upgradeAndCall` with the FIXED, argument-less
`IProxyUpgradeInitializable.initializeUpgrade()` selector. Everything the reinitializer needs
lives in the new implementation's own audited code — constants, or immutables on L1, both settled
by the deployment governance reviewed — or in the live state of contracts the release reviews. It must be safe
to replay: a reinitializer version, or an idempotent call such as the native token vault storing the
Bridgehub's sender. A manifest cannot route the init call to an arbitrary function or
smuggle arguments into it; a wrong reinitialization value is a missing line in an audited contract
diff, never a wrong byte in offchain-authored data. Which rows set the flag is part of the reviewed
release too: protocol-ops holds every participating row's flag to its slot's
(`Inventory::reinitializes` in `protocol-ops/src/upgrade_verification/registry/rows.rs`), so a release
that adds or drops a reinitializing row changes it there with its prepare.

### Follow-up calls: the pinned upgrade engine

A reinitializer reaches only its own proxy. Work BETWEEN contracts after a swap — re-pointing the
CTM at a new contract (not at another ServerNotifier: that is a `forward`), wiring the ServerNotifier
it has, anything `setAddresses`-shaped — used to be a
declared governance call, which a reviewer of contracts never sees. Every
`ProxyUpgradeTransition` therefore pins a `proxyUpgradeEngine`, and the domain's executor applies the
transition by DELEGATECALLING exactly `IProxyUpgradeEngine.executeUpgrade(context, inventory)` on
it (`ProxyUpgradeExecutorBase`):

- `DefaultProxyUpgradeEngine` applies the rows (`ProxyUpgradeRowLib.applyRows`, unchanged) between
  three no-op hooks: `_beforeSwaps`, `_afterSwaps`, `_checkPostconditions`. Its `executeUpgrade` is
  not virtual, so the order is fixed.
- A release with follow-up work subclasses it and writes the calls as typed Solidity in the hooks.
  The engine is a member like any other: deployed by the prepare (`deployProxyUpgradeEngine()`),
  pinned in the manifest, reviewed with the release.
- The context is the executor's own, built from its immutables: the transition, the engine, the
  domain, the executor's `ProxyAdmin` and (CTM domain) its CTM. So the hooks act with exactly the
  executor's authority ([what an engine can reach](#what-an-engine-can-reach)).
- Running in the executor's storage, an engine must not read or write storage. A release engine
  keeps its configuration in immutables set by its constructor: they are part of its code, so they
  read the same under the delegatecall. Only configuration an immutable cannot hold (a dynamic
  array, say) goes in the engine's own storage, read through an external call to
  `context.proxyUpgradeEngine`.
- Before the engine runs, a CTM executor refuses a CTM whose `admin()` is the `ProxyAdmin`
  (`ProxyUpgradeCTMAdminIsProxyAdmin`): a CTM the `ProxyAdmin` no longer administers answers
  `getProxyAdmin` with its own `admin()`, so in that state a moved CTM would read as unmoved.
- After the engine returns, the executor requires its `owner` and `pendingOwner` unchanged
  (`ProxyUpgradeEngineChangedExecutorOwnership`), the owner of its `ProxyAdmin` and, for a CTM executor,
  the CTM's owner, pending owner, admin, proxy admin and ServerNotifier, and that ServerNotifier's
  owner, pending owner, proxy admin and CTM, unchanged (`ProxyUpgradeEngineMovedDomainAuthority`: a
  hook cannot transfer those holders, nominate an owner, take the CTM's admin role, re-point the CTM
  at another ServerNotifier or the ServerNotifier at another CTM, nor move those proxies with
  `changeProxyAdmin`; a succession is a `forward`), and every row at its `implNew` again, so a hook
  that moves a row's proxy is caught. The CTM's `pendingAdmin` is private, so a hook that only
  nominates a CTM admin is not seen; today that role gates only its own succession. The check
  compares what those getters return, and rows: a hook that swaps the implementation of, or
  `upgradeAndCall`s into, any proxy under the `ProxyAdmin` (rows, the CTM and the ServerNotifier
  included) can change what it returns or stores, and that, like moving another proxy to another
  `ProxyAdmin`, is engine code the release review covers. Called directly with a real `ProxyAdmin`,
  an engine reverts (`ProxyUpgradeEngineAuthorityMismatch`); a direct call lends nothing anyway, as
  the engine holds no authority or storage of its own.
- A transition can be applied again; the rows skip themselves and the hooks run again. Every hook
  is therefore source-checked like a row: skip what is at its target, act on the reviewed source
  state, revert on anything else; `_checkPostconditions` reads the result back, so a forgotten or
  wrong follow-up fails the leg. Any revert rolls back the whole leg, swaps included.

`ProxyUpgradeEngine.t.sol` holds the shape on the real CTM fixture.

### What an engine can reach

An engine reaches what its executor holds:

- a CTM executor: the CTM, the CTM-domain `ProxyAdmin`, the ServerNotifier and the
  `RollupDAManager` (so a release can change the allowed DA pairs with `updateDAPair`);
- the core executor: the ecosystem `ProxyAdmin`, and the L1 wiring setters below.

Governance keeps ownership of the ecosystem contracts: the Bridgehub's owner freezes chains
directly ([freezing a chain](../docs/ecosystem-upgrade-coordination.md#freezing-a-chain)).
Their wiring setters accept the owner and the contract's _upgrade authority_: the owner of the
`ProxyAdmin` in the proxy's EIP-1967 admin slot (`UpgradeAuthorityLib`), which is the core executor.

| Contract               | Setters                                                            |
| ---------------------- | ------------------------------------------------------------------ |
| `L1Bridgehub`          | `setAddresses`                                                     |
| `CTMDeploymentTracker` | `setCtmAssetHandlerAddressOnL1`                                    |
| `L1ChainAssetHandler`  | `setAddresses`                                                     |
| `L1Nullifier`          | `setL1NativeTokenVault`, `setL1AssetRouter`, `setL1InteropHandler` |
| `L1AssetRouter`        | `setNativeTokenVault`, `setL1InteropHandler`                       |

This grants no new power: the core executor can already `upgradeAndCall` these proxies. Every other
owner method (ownership, pausing, CTM and asset registration, settlement-layer status) stays
owner-only. The authority follows the `ProxyAdmin`, so an executor succession moves it with no
change to these contracts. A contract not behind a proxy, or behind an admin with no code, has no
upgrade authority. On L2 the Bridgehub's upgrader is still the complex upgrader.

A release calls the setter of a contract it upgrades from `_afterSwaps`, where the new
implementation is already live; a contract it leaves alone needs an implementation that already
has the check. A release that only wires deploys a `ProxyUpgradeTransition` with no
participating row: its prepare returns true from `engineRunsWithoutSwaps()`, and the upgrade review
refuses a transition with no rows unless its engine is a reviewed one with hooks of its own.

`UpgraderWiring.t.sol` holds this on real proxies and a real `CoreUpgradeExecutor`.

### Supporting libraries

All twelve helpers below have only internal/private functions and compile into their callers.
The maps below group their responsibilities; an arrow means “uses this code” unless labelled as an
external view call. They show representative callers, rather than every Solidity import.

| Library                                                                                                         | Role                                                                       |
| --------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------- |
| [TransitionDerivationLib](../l1-contracts/contracts/upgrades/registry/libraries/TransitionDerivationLib.sol)    | Facet cuts and L2 deployments from the source and target releases          |
| [ReleaseFacetReader](../l1-contracts/contracts/upgrades/registry/libraries/ReleaseFacetReader.sol)              | Genesis installation from a release's self-described routing               |
| [LiveRoutingReader](../l1-contracts/contracts/upgrades/registry/libraries/LiveRoutingReader.sol)                | Reads departing diamond routing; checks it against the source release      |
| [CTMUpgradeComposer](../l1-contracts/contracts/upgrades/registry/libraries/CTMUpgradeComposer.sol)              | Committed cut and L2 protocol transaction from a transition                |
| [L2InventoryLib](../l1-contracts/contracts/upgrades/registry/libraries/L2InventoryLib.sol)                      | Maps inventory members to fixed L2 addresses                               |
| [L2PlanLib](../l1-contracts/contracts/upgrades/registry/libraries/L2PlanLib.sol)                                | Constructs the executable L2 plan and checks bytecode publication          |
| [VersionEdgeLib](../l1-contracts/contracts/upgrades/registry/libraries/VersionEdgeLib.sol)                      | Checks version ordering and schedule constraints                           |
| [ProxyUpgradeRowLib](../l1-contracts/contracts/upgrades/registry/libraries/ProxyUpgradeRowLib.sol)              | Normalizes inventory rows and applies source-checked, verified proxy swaps |
| [RegistryAuthorityLib](../l1-contracts/contracts/upgrades/registry/libraries/RegistryAuthorityLib.sol)          | Checks executor bindings and ownership, the notifier's included            |
| [ObjectAnchorLib](../l1-contracts/contracts/upgrades/registry/libraries/ObjectAnchorLib.sol)                    | Checks that an object or member has code; does not attest its provenance   |
| [L2CanonicalTransactionLib](../l1-contracts/contracts/state-transition/libraries/L2CanonicalTransactionLib.sol) | Shared construction of canonical L2 transactions                           |
| [ZKChainSpecificForceDeploymentsLib](../l1-contracts/contracts/upgrades/ZKChainSpecificForceDeploymentsLib.sol) | Builds the per-chain base-token and context payload                        |

#### Constructing a committed edge

```mermaid
flowchart TB
    EDGE["CTMTransition"]
    DERIVE["TransitionDerivationLib<br/>facet / L2 deployment derivation"]
    INVENTORY["L2InventoryLib<br/>member to fixed L2 address"]
    PLAN["L2PlanLib<br/>final deployments, delegate and factory deps"]
    VERSION["VersionEdgeLib<br/>version and schedule rules"]

    EDGE --> DERIVE
    DERIVE --> INVENTORY
    EDGE --> PLAN
    EDGE --> VERSION
```

A transition derives its delta from two releases, constructs the final plan and enforces the edge
rules.

#### Applying rows and checking authority

```mermaid
flowchart TB
    EXECUTORS["CoreUpgradeExecutor / CTMUpgradeExecutor<br/>post-check: executor ownership and domain holders"]
    ENGINE["pinned upgrade engine (delegatecall)<br/>hooks around the rows"]
    ROWS["ProxyUpgradeRowLib<br/>source-checked proxy swaps and post-state reads"]
    SHAPE["Fresh-deployment authority checks<br/>DeployOwnershipHandOff.t.sol"]
    AUTH["RegistryAuthorityLib<br/>ownership and bindings"]
    OBJECTS["Upgrade records / executors<br/>construction or validation paths"]
    CODE["ObjectAnchorLib<br/>nonempty code check"]

    EXECUTORS --> ENGINE
    ENGINE --> ROWS
    SHAPE --> AUTH
    ROWS --> CODE
    AUTH --> CODE
    OBJECTS --> CODE
```

`ObjectAnchorLib` checks that code exists. The separate
[provenance verification](#provenance-and-validation) establishes whether it is the reviewed code.

#### Diamond routing and committed cuts

```mermaid
flowchart TB
    CTM["ChainTypeManager · existing, extended"]
    ENGINE["DefaultUpgrade · existing, extended"]
    GENESIS["DiamondInit · existing, extended"]
    COMPOSE["CTMUpgradeComposer<br/>engine init cut and L2 transaction"]
    LIVE["LiveRoutingReader<br/>live diamond routing"]
    FACETS["ReleaseFacetReader<br/>release to genesis installation cuts"]

    CTM --> COMPOSE
    ENGINE --> COMPOSE
    ENGINE --> LIVE
    GENESIS --> FACETS
```

These engine calls run in the chain diamond's storage through delegatecall. Upgrades check the
source release's routing and apply the transition's stored cuts.

#### Composing the L2 transaction on L1

```mermaid
flowchart TB
    COMPOSE["CTMUpgradeComposer"]
    CANONICAL["L2CanonicalTransactionLib<br/>canonical transaction envelope"]
    CALLDATA["L2DefaultDelegateCalldataComposer<br/>L1 contract"]
    CONTEXT["ZKChainSpecificForceDeploymentsLib<br/>per-chain base-token and context payload"]
    GENESIS["L1GenesisUpgrade · existing, extended"]
    COMPLEX["L2ComplexUpgrader · existing<br/>executes the protocol transaction on L2"]
    L2["L2DefaultUpgrade · existing<br/>L2 upgrade delegate"]

    COMPOSE --> CANONICAL
    COMPOSE -->|"external view call via IL2DelegateCalldataComposer"| CALLDATA
    CALLDATA --> CONTEXT
    GENESIS --> CANONICAL
    GENESIS --> CONTEXT
    CALLDATA -.->|"produces calldata for"| L2
    COMPOSE -.->|"encodes forceDeployAndUpgradeUniversal"| COMPLEX
    COMPLEX -->|"later on L2: delegatecalls after force deployments"| L2
```

The composer reads the target release and Bridgehub to encode the L2 delegate's arguments for one
chain. It holds no chain state and executes on L1; its result is part of the L2 protocol transaction.

There is no intermediate genesis-manifest type between a build and its `ReleaseManifest`:
`DeployCTMUtils.deployCurrentRelease` (and `deployAdditionalReleaseFacets`) assembles the
`GenesisFacet[]` directly as it deploys each facet, and the release's implementation table and its
one shared `l2SystemProxyBytecodeInfo` shell come from `SystemContractsProcessing`.

## Authority

```mermaid
flowchart TB
    GOV["Governance · existing<br/>owner of both executors"]
    CO["CoreUpgradeExecutor"]
    CE["CTMUpgradeExecutor"]
    PA["ecosystem ProxyAdmin · existing"]
    CPA["CTM-domain ProxyAdmin · existing"]
    CTM["ChainTypeManager · existing"]
    NOTIFIER["ServerNotifier · existing"]

    GOV -->|"owns · forward<br/>1. applyL1Upgrade"| CO
    GOV -->|"owns · forward<br/>2. applyInfrastructureUpgrade<br/>3. applyCTMUpgrade"| CE
    CO -->|"owns"| PA
    CE -->|"owns"| CTM
    CE -->|"owns"| CPA
    CE -->|"owns"| NOTIFIER
    CE -->|"owns"| RDM["RollupDAManager · existing"]
```

Two executors, one authority root. Governance owns both; each holds one domain's protocol
authority and answers only to its owner. Neither calls nor names the other: what ties one upgrade's
legs together is the governance proposal that calls them, in the numbered order above
([coordination spec](./ecosystem-upgrade-coordination.md#execution)).

A fresh ecosystem is born in this shape. `DeployL1CoreContracts` deploys the core executor and
hands it the ecosystem `ProxyAdmin`; `DeployCTM` deploys the CTM executor bound to the CTM and the
CTM-domain `ProxyAdmin` (every CTM gets its own, even when it reuses the ecosystem's governance and
ChainAdmin), hands it the CTM, that `ProxyAdmin`, the ServerNotifier and the `RollupDAManager`, and
nominates the ecosystem
governance it reads off the core executor; `RegisterCTM` registers the CTM and binds nothing. The
scripts construct the executors for the deployer, which makes these handovers, and nominate
governance, which accepts in `protocol-ops hub init` / `ctm init`.
`RegistryAuthorityLib.requireRegistryAuthority` describes that end state
(`DeployOwnershipHandOff.t.sol` holds a fresh deployment to it).

A pre-registry CTM (below v35) has no `currentRelease`, and transitions never accept a zero
`fromRelease`. The one-time v34 -> v35 bootstrap edge that brought such CTMs, their authorities and
their chains into this model was removed in v36: a v36 CTM does not bring a pre-v35 chain across.

| Executor              | Bound to (immutable)                      | Entrypoints                                                                                                                                                                     |
| --------------------- | ----------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `CoreUpgradeExecutor` | the ecosystem `ProxyAdmin`                | `applyL1Upgrade`, `forward` (owner)                                                                                                                                             |
| `CTMUpgradeExecutor`  | one `ChainTypeManager` + its `ProxyAdmin` | `applyInfrastructureUpgrade`, `applyCTMUpgrade`, `forward` (owner); `upgradeChain` (owner, or the chain's own admin); `acceptCTMOwnership` (owner, or the nominating CTM owner) |

What each entrypoint checks is the
[coordination spec](./ecosystem-upgrade-coordination.md#execution).

`UpgradeExecutorBase` gives every executor ONE role. `owner` (`Ownable2Step`) drives the fixed
entrypoints, whose inputs are write-once objects, and the same owner can `forward` raw calls — the
escape hatch that keeps the authority the executor holds reachable, every call logged as
`CallForwarded`. It has no gate of its own: routine proposals and the `EmergencyUpgradeBoard` both
reach the executor through the `ProtocolUpgradeHandler`, so no on-chain distinction between them
exists, and what guards a raw call is the owner's governance process (the handler's timelock, the
Security Council's veto, the board's quorum).

### Authority matrix

Who can do what once the CTM domain is owned by `CTMUpgradeExecutor`. "Chain side" is the
`onlyAdmin` / `onlyAdminOrChainTypeManager` path on the chain's own Admin facet;
`onlyChainTypeManager` methods have no such path; governance reaches them, like every CTM owner
method the executor has no entrypoint for, through the executor's owner-gated, logged `forward`.
A release's pinned upgrade engine reaches the same methods from inside `applyInfrastructureUpgrade`,
reviewed with the release and not logged as `CallForwarded`
([above](#follow-up-calls-the-pinned-upgrade-engine)), so every `forward` cell below holds for it
too, except a completed `setPendingAdmin` (the admin role changing hands), `setServerNotifier` and the
last row: the executor's post-check refuses those (`ProxyUpgradeEngineMovedDomainAuthority`), as it
refuses any other change of the holders it compares.

| CTM owner method                                                                                    | Through the executors                                                                                                                      | Chain side                              |
| --------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------ | --------------------------------------- |
| `setNewVersionUpgradeFromTransition` (installs the target release too)                              | `applyCTMUpgrade` (the transition governance approved)                                                                                     | —                                       |
| `upgradeChainFromVersion(chainId, oldVersion)`                                                      | `upgradeChain`                                                                                                                             | —                                       |
| `L1ChainAssetHandler.pauseCTMMigration` / `unpauseCTMMigration` (as CTM owner; incident control)    | `forward`                                                                                                                                  | —                                       |
| `replaceUpgradeTransition` (repair a departed version's transition)                                 | `forward`                                                                                                                                  | —                                       |
| `setProtocolVersionDeadline`                                                                        | `forward`                                                                                                                                  | —                                       |
| `freezeChain`, `unfreezeChain`                                                                      | `forward`; the Bridgehub's owner also calls them directly ([freezing a chain](../docs/ecosystem-upgrade-coordination.md#freezing-a-chain)) | — (`onlyChainTypeManager`)              |
| `setValidator`, `setPriorityTxMaxGasLimit`, `deactivatePriorityMode`, `setValidatorTimelockPostV29` | `forward`                                                                                                                                  | — (`onlyChainTypeManager`)              |
| `revertBatches`                                                                                     | `forward`                                                                                                                                  | validator (`revertBatchesSharedBridge`) |
| `changeFeeParams`, `setTokenMultiplier`                                                             | `forward` only                                                                                                                             | chain admin                             |
| `setPendingAdmin`                                                                                   | `forward` only                                                                                                                             | CTM admin (`onlyOwnerOrAdmin`)          |
| `setServerNotifier` (owner only: the notifier binding is governance's)                              | `forward` only                                                                                                                             | —                                       |
| `executeUpgrade` (arbitrary cut)                                                                    | `forward` only — deliberately: the bypass the object-driven path exists to remove                                                          | —                                       |
| CTM / ProxyAdmin `transferOwnership` (executor succession)                                          | `forward` only                                                                                                                             | —                                       |

The executors hold more authorities, reached the same way (`forward`, or the pinned engine
inside a proxy leg):
`CTMUpgradeExecutor.forward` for the CTM-domain `ProxyAdmin`, the ServerNotifier's owner methods
(`setUpgradePreconditionChecker`, `setChainTypeManager`) and the `RollupDAManager`'s `updateDAPair`,
and `CoreUpgradeExecutor.forward` for the ecosystem `ProxyAdmin` and the L1 wiring setters ([what an
engine can reach](#what-an-engine-can-reach)). Governance stays the `L1ChainAssetHandler`'s owner:
the executor reaches only its `setAddresses`. The executor's post-check does not cover the
`RollupDAManager`: the executor binds no address for it, so a release engine that moved it would be
a reviewed change of the release. An ecosystem deployed before v36 hands its `RollupDAManager` over
once, in the v36 governance bundle (`CTMUpgrade_v36`), when the bundle's signer owns it or is
nominated on it; a CTM deployed with its own governance hands it over through that governance. That
bundle's `forward([acceptOwnership()])` is the one call to an executor outside the legs
`protocol-ops` accepts, and only when its target is the CTM's `RollupDAManager`.

## Provenance and validation

**Governance approves the exact deployed objects, and verifying them off-chain is a mandatory step
before every vote.** `protocol-ops ecosystem verify-bootstrap` re-derives each object's address from
the reviewed creation code and the arguments it was constructed with — for a write-once object, the
manifest it serves — and treats "unverifiable" as an error. Nothing on-chain attests to an object's
construction or to what its members run: the code checks on chain only prove that the contracts an
object names are deployed code.

Construction, not runtime code, is what has to be verified: creation code can write arbitrary
storage and then return whatever runtime bytecode it likes, so a contract running the audited
runtime code proves only that — never that the audited CONSTRUCTOR produced the state that code
reads. A `CTMTransition` derives its facet cuts and L2 plan at construction and every chain applies
those cuts by delegatecall; a counterfeit built from adversarial creation code could serve the
approved manifest, pass `validate()` and still route security-critical selectors wherever its author
chose. Objects therefore carry no codehash of themselves or of their members: a hash supplied
beside the address it describes can only agree with itself.

Every package kind is verified against one reviewed Bridgehub, the env's `bridgehub_proxy_addr` or
`--expected-bridgehub`, and every ecosystem lookup below starts there. What the package names is
held against it: its `bridgehub_proxy_addr` must be it, every CTM it drives must be registered on it
and built over it, and the executors' `ProxyAdmin`s must be the ones administering the Bridgehub and
the CTM.

The verification answers three questions for every object a package names:

1. **Was it PRODUCED by the reviewed code's constructor, from its reviewed arguments?** Every
   object is deployed through the deterministic CREATE2 factory (`0x4e59…4956C`), so
   `address == keccak256(0xff ++ factory ++ salt ++ keccak256(creationCode ++ abi.encode(args)))[12:]`.
   For a write-once object the arguments are the manifest it serves: the verifier reads it off the
   object, re-encodes it, and recomputes that address from the reviewed creation code. For both
   domain executors, the arguments are the ones each was constructed with, as its record states
   them (below): the initial owner, the ecosystem `ProxyAdmin`, the CTM and its `ProxyAdmin`.
   Never the object's own getters: a genuine executor built for an attacker's owner answers every
   getter like the reviewed one. What legitimately moves after construction — the current owner
   and a pending nomination — is checked live against the reviewed governance. A match proves the
   canonical constructor ran on those arguments, which covers the object's WHOLE state —
   immutables, storage and derived fields. The creation-code BYTES come from the local build
   (`l1-contracts/out`), held against the committed `evmBytecodeHash`, so a doctored build
   directory cannot pass. The salt is per prepare leg (the
   core prepare's `[contracts] create2_factory_salt`, each CTM prepare's `[create2_factory_salts]`
   entry); each prepare records the one it deployed under (`create2_factory_salt`), a reviewer may
   add more, and every object is tried under each. The executors outlive the run that deployed them, so that run — `ecosystem init`,
   `ctm init`, or the v35 bootstrap prepares on an ecosystem that crossed that retired edge — records each one's salt and ORIGINAL constructor
   arguments in its output (`[upgrade_executors]`); a later package is verified against that
   record (`--executor-record`), so an executor whose owner has legitimately moved since still
   re-derives. The record is mandatory: an executor without one is unverified.
2. **Does it — and does every member it names — run the reviewed code?** The live code against the
   reviewed build's deployed bytecode of the contract its role admits, byte for byte outside the
   artifact's immutable slots, the build held against `AllContractsHashes.json`. For a write-once
   object that is beside question 1; the executors, whose bindings are immutables, rest on
   question 1 alone. For the MEMBERS — a release's facets, `DiamondInit`, genesis upgrade and
   verifier tree, each engine and composer, each row's `implNew`, and on L2 each bytecode info a
   release's table or a transition's plan names (against the reviewed `(blake2s, length,
keccak256)`) — it is the identity check, which proves their code but not the values their
   constructors wrote into the masked slots. Those come from question 1 applied to the members:
   every prepare records each contract it deploys (`[member_deployments]`: contract, factory, salt,
   constructor arguments), and each L1 member a package NEWLY installs — including the
   implementation behind a proxy the package introduces, a proxy that must run the reviewed
   `TransparentUpgradeableProxy` with the CTM-domain `ProxyAdmin` in its EIP-1967 admin slot — is
   re-derived from its record and the reviewed creation code, and each recorded argument is held against the live source the prepare
   read it from (the L1 chain id, the reviewed Bridgehub and the proxies discovered through it, the
   chain cap, the asset router's WETH token and owner, the rollup DA manager of a chain on the CTM,
   the CTM's own immutables, the sub-verifiers the walk read) or the env's permanent values
   (`testnet_verifier`), never against anything the package supplies. A member the departing release already names was reviewed when it was installed and
   is not re-derived. A release may carry over the verifier already in force where it departs
   from, which an earlier build produced. The verifier walk reads `ZiskVerifier.SNARK_VERIFIER()` and checks that it runs the
   reviewed `PilfflonkVerifier`. Every proxy row must also name the
   proxy of its slot, discovered on chain from the reviewed Bridgehub or from a CTM registered on
   it. Code the build does not produce for the role is a finding.
3. **Do the governance calls execute those objects, and nothing else?** For an upgrade the bundle
   carries the executor legs its objects need, each re-encoded from the reviewed executor and
   object, exactly once and as one contiguous run in canonical order (core, CTM infrastructure, CTM
   transition), and no other call may reach the executors, the objects, the CTM or either
   `ProxyAdmin`. For every package kind, the calls other than the executor legs ARE the package's
   governance-phase declarations: one for one, in declared order, every declaration present; a
   replacement's `forward` is declared like any other call.

The tool's full checklist, including what it deliberately does not check, is in its module docs,
[`protocol-ops/src/upgrade_verification/registry/mod.rs`](../protocol-ops/src/upgrade_verification/registry/mod.rs).

Its limits, stated so they are not mistaken for coverage: the salt is a package input, so an
attacker free to choose both a salt and a counterfeit deployment faces the standard ~2^80 CREATE2
address-collision bound rather than a 160-bit preimage; the reviewed Bridgehub is an input too, so
a review run against the wrong env reviews the wrong ecosystem, while the package's own Bridgehub
and CTM are cross-checked against it, never trusted; the derivation binds an object to its
MANIFEST, never to what the manifest's members RUN — a genuine object built from a manifest naming
an attacker's facet verifies perfectly, which is why question 2 holds every member to the reviewed
build; the values in a CARRIED-OVER member's immutable slots are the ones an earlier review
accepted (or none, for a release `ctm init` deployed), not re-checked here; and a proxy a package
introduces is held to its code, admin and implementation, not to the `initialize` calldata its
constructor ran. The first two
boundaries are pinned by
`test/foundry/l1/upgrades/CounterfeitObject.t.sol`, which builds an actual counterfeit from real
initcode and asserts the derivation rejects it.

For this to hold, manifest data must live in **storage**, never in immutables: immutables are
patched into runtime code, which would make an object's runtime bytes depend on its manifest and
break question 2.

**Members are named by address.** Everything executable an object names — facets, `DiamondInit`,
the verifier, the genesis upgrade, the upgrade engine, the composer, each `implNew` — is
an ADDRESS; what it runs is held to the reviewed build off chain (question 2), never on chain.

**What the chain enforces**, on every path:

- `ObjectAnchorLib.requireCode` on every object and every member an object names. Not bookkeeping:
  a call to a codeless address SUCCEEDS silently, and a codeless delegatecall target turns a
  chain's upgrade into a no-op that reports success.
- `validate()` on each release and transition where it is built over, committed or installed
  (transition construction for both releases, the CTM's commit and replacement), and a code check
  on every proxy row's `implNew` before the first swap (`ProxyUpgradeRowLib.applyRows`, for
  `applyL1Upgrade` and `applyInfrastructureUpgrade`). Two paths deliberately skip it and say so in code: the per-chain `upgradeChain`
  and the engine's `upgradeFromTransition` execute only the transition the CTM already committed,
  whose members cannot have lost their code since.
- The source-checked edges: every proxy row departs from `expectedOldImpl`, and a transition
  departs from the CTM's live `currentRelease` and its live `protocolVersion`.
- Domains: each executor applies only objects of its own domain (`ProxyUpgradeDomainMismatch`),
  through the `ProxyAdmin` it is bound to, and only for its owner. Before the pinned engine runs, a
  CTM executor refuses a CTM whose admin is its `ProxyAdmin` (`ProxyUpgradeCTMAdminIsProxyAdmin`).

**Post-state verification.** A second layer proves the upgrade LANDED, in the transaction that
applies it:

- `ProxyUpgradeRowLib.applyRows` re-reads every row after the swaps and reverts unless each proxy
  runs its `implNew` — for both domains' proxy upgrade transitions alike.
- After the pinned engine returns, the executor reads its ownership, the domain's holders and every
  row's implementation again ([the engine](#follow-up-calls-the-pinned-upgrade-engine)), and the
  engine's `_checkPostconditions` reads back the release's follow-up calls.
- `CTMUpgradeExecutor.applyCTMUpgrade` ends by requiring that the CTM commits exactly this
  transition for its departure and has reached its target.

`ecosystem upgrade-governance` holds the whole post-state a second time after its fork replay.

Whether a chain's diamond routes exactly its release's facets is not checked on chain: the chain's
loupe (`facets()`, `isFacetFreezable`) and each release facet's `selectors()` are public, and
monitoring compares them off chain.

## Chain-type manager state

The CTM stores one release pointer and derives genesis data from it:

- `currentRelease` — the release every new chain is created at. `storedBatchZero()` and
  `l1GenesisUpgrade()` are views over `ICTMRelease(currentRelease).genesisParams()`.
- `upgradeTransition[oldProtocolVersion]` — the transition committed for chains departing from that
  version, and the ONLY commitment for registry-driven edges: `upgradeCutForVersion` derives the cut
  from it on read (a chain is never handed cut bytes), and `protocolVersionDeadline` resolves the
  departing version's deadline from it. The transition's deadline is only the STARTING value:
  `setProtocolVersionDeadline` (owner, through the executor's `forward`) keeps moving it afterwards,
  and a stored value takes precedence. `replaceUpgradeTransition` repairs a departed version's
  transition without moving the CTM (see "Replacing a committed transition" in the
  [coordination spec](../docs/ecosystem-upgrade-coordination.md#replacing-a-committed-transition)).
- The legacy cut-taking commit path and its state are gone since v36: `setNewVersionUpgrade`,
  `setUpgradeDiamondCut` and the `upgradeCutHash`, `protocolVersionVerifier` and
  `upgradeCutDataBlock` views were removed, and their slots remain only as `__DEPRECATED_*` for the
  storage layout.

Nothing else about a chain's installed state is keyed by protocol version on the CTM: a
chain several versions behind resolves its verifier from the release its own transition names
(`transition.newRelease()`), so a lagging chain is never affected by where `currentRelease` has
moved since.

When a release is installed, the CTM requires its version to be the version it moves to and its
genesis batch hash to be non-zero, and runs the release's `validate()`.

## Flow: creating a chain

1. `L1Bridgehub.createNewChain` records base token and settlement layer, then calls
   `CTM.createNewChain(chainId, admin)`.
2. The CTM builds a genesis cut with **empty** `facetCuts`,
   `initAddress = currentRelease.diamondInit()` and `initCalldata = initialize(chainId, admin)`, and
   deploys the `DiamondProxy`.
3. `DiamondInit.initialize(chainId, admin)` is delegatecalled from the proxy constructor, so
   `msg.sender` is the CTM. It reads `currentRelease`, installs that release's self-described routing via
   `ReleaseFacetReader`, and takes the verifier from the release.
4. The CTM runs `IAdmin.genesisUpgrade`, which delegatecalls the release's genesis engine.
   The engine takes no arguments: it reads the chain context out of the storage `DiamondInit` just
   wrote and the force deployments out of the release its CTM points at, and composes the L2 genesis
   transaction from those. That transaction is the release's initialization edge — the same
   envelope a registry-driven upgrade commits, differing only in the call the `L2ComplexUpgrader`
   performs (`upgrade` into the L2 genesis upgrade, rather than an upgrade's deployment plan), and
   carrying the per-chain `ZKChainSpecificForceDeploymentsData` an upgrade composes for that chain
   (see "Base-token data" below). `IL1GenesisUpgrade.genesisUpgradeTx` serves that composition for
   inspection, the way `IDefaultUpgrade.l2UpgradeTx` does for a transition.

`chainId` and `admin` are the only per-chain inputs; everything else comes from the CTM and the
release it points at. When a chain migrates between settlement layers, `forwardedBridgeBurn`
forwards only `(admin, protocolVersion)`; the destination CTM rebuilds the genesis cut from its
**own** `currentRelease`.

**Base-token data.** Genesis and upgrades build the per-chain data with one builder,
`ZKChainSpecificForceDeploymentsLib`, from the chain's base token on L1
(`bridgehub.baseToken(chainId)`). `L2NativeTokenVault.updateL2` rewrites the base token's metadata on
every upgrade, so the builder reads it tolerantly: a strict read would leave a chain whose base
token serves no usable metadata unable to upgrade. A `name()` or `symbol()` that reverts or answers a
`bytes32` becomes "Base Token" / "BT". `decimals` is the token's own `decimals()`, at genesis as on
an upgrade (18 when that call reverts or does not answer one ABI word): interop carries the vault's
value to the base token's bridged copies on other chains, which keep the first value they receive.

## Flow: upgrading

```mermaid
sequenceDiagram
    participant G as Governance
    participant CO as CoreUpgradeExecutor
    participant E as CTMUpgradeExecutor
    participant C as ChainTypeManager
    participant D as Chain diamond

    Note over G,E: One proposal: the legs in canonical order, all or nothing
    G->>CO: applyL1Upgrade(coreTransition)
    Note over CO: Ecosystem rows through the<br/>ecosystem ProxyAdmin, verified
    G->>E: applyInfrastructureUpgrade(infrastructureTransition)
    Note over E: CTM-domain rows through the<br/>CTM-domain ProxyAdmin, verified
    G->>E: applyCTMUpgrade(transition)
    E->>C: setNewVersionUpgradeFromTransition(transition) — transition, version and newRelease together
    Note over G,D: Later, once per chain
    G->>E: upgradeChain(transition, chainId)
    E->>C: upgradeChainFromVersion(chainId, oldV)
    C->>D: upgradeChainFromVersion(oldV)
    D->>C: upgradeCutForVersion(oldV) — derived from upgradeTransition[oldV]
    Note over D: Applies derived cuts,<br/>version and verifier,<br/>and L2 transaction
```

### Preconditions checked against live state

The prepares refuse two upgrades that would be unsafe to apply to the live state they read
(`UpgradeSafetyChecks`):

- **A plain swap of a validator timelock below initializer version 2.** Such a proxy still runs as a
  plain `ValidatorTimelock`; moving it to `MultisigCommitter` takes `upgradeAndCall(…, reinitializeV2)`,
  which a plain swap does not send. Do that first, outside the upgrade.
- **A core upgrade of an Ethereum mainnet bridgehub that hosts a chain on an EraVM chain type manager, or
  a chain below v0.33.0.** This line's L1 code keeps no state or message format from before v0.33.0: no
  finalizer for old-format withdrawals, no legacy deposit hashes, no proof path for batches settled on the
  legacy Era Gateway. Swapped in under such chains, it would strand their withdrawals and failed deposits.
  An operator who has settled those first can set `UPGRADE_ALLOW_CORE_UPGRADE_OVER_LEGACY_CHAINS=true`.

The executor legs are ALL a registry-driven upgrade emits; every other call is a declared external
action listed in the prepare output (see the runbook). One proposal applies the legs it carries in
order — the ecosystem rows, then the CTM-domain rows, then the transition — and reverts all of them
if one fails. One CTM may still manage many chains. What each leg checks, and where ordering and
atomicity are enforced, are the
[coordination spec](./ecosystem-upgrade-coordination.md).

**`upgradeChain(transition, chainId)`** is the per-chain crossing. The executor's owner may
upgrade any chain at any time; a chain's **own admin** may upgrade **that** chain at any time
(scoped per chain because `chainId` is an argument); anyone else is refused (`Unauthorized`), also
after the old-version deadline. The named transition must be the one the CTM committed for the
departing version. Chain admins additionally retain their own direct path on the chain diamond. A
chain below v35 cannot cross: its version has no committed transition, and the legacy cut-taking
path that brought pre-v35 chains across was removed in v36.

**Where the cut is composed.** The cut is a pure function of the transition — an
`chainUpgradeEngine.upgradeFromTransition(transition)` init over no facet cuts — constructed by
`CTMUpgradeComposer.buildUpgradeCutData(ICTMTransition)`. Prepare and the CTM use this same
function. The CTM commits the transition address (`setNewVersionUpgradeFromTransition`)
and derives the cut on read (`upgradeCutForVersion`). Cut bytes never travel in governance calls or to the chain: the chain's Admin facet takes only the departing version and
reads the cut from its CTM. The chain diamond still treats the cut it reads as opaque bytes and stays unaware of
transitions.

On the chain, `DefaultUpgrade.upgradeFromTransition` first requires the chain's live routing to be
exactly the departing release's (`LiveRoutingDiverged`): the derived cuts remove that release's
routing, not the live one, so a chain a CTM-owner `executeUpgrade` recovery left elsewhere would keep
the recovery's routing under the new release, or fail mid-cut. Such a recovery ends by restoring the
release's routing. The check binds a transition to its departing release's routing, not to a
CTM: a transition names no CTM, and `setNewVersionUpgradeFromTransition` checks only that it departs
the CTM's `currentRelease` and version, so another CTM on `fromRelease` would commit it and its
chains would cross. The CTM boundary is the executor's binding
([coordination spec](./ecosystem-upgrade-coordination.md#ordering-and-atomicity)).
The engine then applies `transition.facetCuts()` verbatim, then
runs the shared storage part (`BaseZkSyncUpgrade._upgrade`) with inputs read straight from the same
object: the version edge and schedule from the transition, the verifier of its TARGET release (never
the CTM's live `currentRelease()`), and the L2 protocol upgrade transaction composed from its L2
plan with the executing chain’s ID and Bridgehub. The delegate composer builds final
chain-specific calldata directly, in one pass; tooling reads that same transaction through
`ICTMTransition.l2UpgradeTx(bridgehub, chainId)`, which forwards to the per-release engine. What a
node must do to follow an edge is [Node integration](../docs/node-upgrade-integration.md).
There is no intermediate proposal struct, selector resolution or re-diffing at execution time.

The transition's third derived read is for reviewers: `ICTMTransition.releaseDiff()` compares the two
pinned releases member by member — `diamondInit`, `verifier`, `genesisUpgrade`, the facet set, the L2
table, the shared L2 shell, the fixed force-deployments blob, the genesis batch — and returns a
`ReleaseDiff` of booleans. A verifier-only patch therefore reads as exactly one flag and an empty
`facetCuts()`: the whole edge from two calls, with no manifest diffing. Like the cuts it is derived
from the releases on every call and never stored.

## What the derivation guarantees

For any representable release pair, the L1-side guarantee is that **the facet routing and verifier
an existing chain ends up with are byte-for-byte what a fresh chain at `newRelease` gets**, given
the live-routing check above. The
upgrade path and the genesis path resolve to the same release, so they cannot drift. There
is no second mechanism for any part of installed chain state.

The **L2 force deployments are derived too**: only changed, nonempty target rows of the
`l2BytecodeInfos` table are deployed at their member’s fixed address (`L2InventoryLib`). The release
stores each implementation descriptor and one shared system-proxy shell; derivation joins them
into the executable descriptor. Unchanged rows are not reinstalled. A changed shell alone derives
nothing: `updateZKsyncOSContract` deploys a shell only at a system address with no code yet, so a
new shell reaches the members first populated after the edge, and new chains through the genesis
image, but never an existing member's proxy. The shell is rebuilt with every release, so it is not
frozen across edges: a change to the shell's logic needs its own migration of existing proxies,
which no transition derives. The build carries no compiler metadata, so the shell's bytes change
only with its code, and `verify-package` compares the departing and arriving releases' shells
directly. It refuses a changed shell on an edge whose delegate
is absent, the stock `L2DefaultUpgrade` or code the reviewed commit does not build, and asks the
reviewer to confirm any other delegate migrates the existing proxies. A compiler bump that
changes the shell's code counts as a change. A row for a member with no fixed address — a proxy, a bridged-token template, the `L2DefaultUpgrade` delegate (deployed from the authored plan below) —
is refused at transition construction (`RegistryMemberHasNoFixedAddress`).

The reviewed input outside that table is `AuthoredL2Plan`: delegate bytecode info, extra bytecode
infos and a calldata composer. `L2PlanLib.build` constructs the delegate and extra
`Unsafe` deployments at bytecode-derived addresses, sets the delegate target, and collects and
deduplicates every installed bytecode’s observable hash into the factory dependencies. Those
addresses, deployment types and dependency hashes are not separately authored or cross-checked.
The CTM’s `BytecodesSupplier` must hold those dependencies published where the edge COMMITS
(`ChainTypeManager.setNewVersionUpgradeFromTransition` and `replaceUpgradeTransition`). What is not proven is what the delegate does on L2: its
bytecode hash names an auditable artifact, not a behavior.

## Rules enforced at construction

**Release shape.** At construction: nonzero `DiamondInit`, genesis upgrade and verifier, a nonzero
genesis batch hash, a nonempty facet array, exactly one row per nonzero facet address
(`Diamond._addOneFunction` requires uniform freezability per facet), and an L2 table with one slot
per `L2EcosystemContract`. The rules that read the members' code are the release's `validate()`:
code at every member, facets included; every facet row has selectors; a selector appears in at
most one row. It runs on every path that installs or applies a release: a transition's constructor
(both releases) and `ChainTypeManager._setCurrentRelease` (initialization and a transition commit).
`ChainTypeManager.initialize` installs a release without cutting a diamond, so a collision would
otherwise surface only when chains execute. The release names each L2 implementation twice — in `l2BytecodeInfos`, which
transitions read, and in `fixedForceDeploymentsData`, which genesis reads — so each bytecode-info
field of the latter must equal `abi.encode(row, l2SystemProxyBytecodeInfo)` for its member's table
row (empty for an empty row), and the genesis and upgrade paths cannot describe different L2 code.
`beaconDeployerInfo` is the exception: its member is not in the force-deployed table, so the blob
is its only copy.

**Version edge.** Read off the two releases, then `newProtocolVersion > oldProtocolVersion` — which
also refuses the same release on both edges; both majors zero; the minor delta is within
`MAX_ALLOWED_MINOR_VERSION_DELTA`. These mirror the rules chains apply at execution, so a
transition cannot construct successfully and then strand every chain.

**Patches.** A patch names a NEW release, like every edge. A release is the immutable snapshot of the intended
contracts, so replacing one of its L1 members — the verifier, a facet — is not by itself a change
of chain-visible L2 state, and should not force a minor bump. What a patch may not do is carry an
L2 upgrade: `BaseZkSyncUpgrade` refuses an L2 protocol upgrade transaction on a patch edge, and a
patch deliberately does NOT require an earlier L2 upgrade to be finalized first, so a pending one
must survive it untouched. The transition therefore validates what a patch CONTAINS rather than
which release it names: no L2 side (derived or authored).

**L2 description.** Every edge without an L2 side — every patch, and a minor edge that only moves
L1 members — must carry the departing release's L2 description over to the target release: the
implementation table and shared proxy shell, the force-deployment blob, the genesis upgrade (it
composes a new chain's L2 genesis transaction) and the genesis batch. Existing chains receive no L2
transaction on such an edge, so a new chain created at the target release must start from the same
L2 state they are in (`L1OnlyEdgeChangesL2State`). A minor edge without an L2 side runs only on
nodes that accept its all-zero transaction
([node integration](./node-upgrade-integration.md#requirements), requirement 3);
until then it has no working path on ZKsync OS. An edge that changes the L2 description must
carry an L2 side — at least an authored delegate that brings existing chains there — and so is a
minor edge. The prepare rebuilds the L2 bytecode and reuses the live genesis upgrade only when its
code is identical, so such an edge is built from a tree in which they compile to the departing
release's bytes: an edit to a source they share with L1 that reaches their code (an error they
raise, say) changes those bytes, and the edge then needs an L2 side, so a minor version. A patch
that changes nothing but the version names a copy of the departing release one patch version up,
and derives nothing.

A verifier rotation is therefore: deploy the verifier, publish release B copying release A except
that member, publish the `0.35.0 -> 0.35.1` transition naming `A -> B` with no L2 side, execute it
as an ordinary upgrade. Mechanical permission is not a safety argument: a facet patch still needs the
usual compatibility review of storage layout, proof handling and L2 interaction.

**Schedule.** `oldProtocolVersionDeadline >= upgradeTimestamp`, so the old protocol is never disabled
before chains may upgrade. Both are the transition's, and both are chain-side — see
[the coordination document](./ecosystem-upgrade-coordination.md#the-chain-schedule).

**L2 plan.** `L2PlanLib.build` checks the remaining input constraints: canonical bytecode-info
lengths, a delegate whenever deployments or a composer exist, a composer whenever there is a
delegate (`L2DefaultUpgrade` has no fallback for empty calldata), and the execution limit on the
constructed factory-dependency count. Deployment addresses, types, delegate membership and
factory-dependency membership follow from construction rather than caller-supplied fields.

**Verifier.** Zero means "leave unchanged" on the upgrade path, which is how the genesis upgrade runs
after `DiamondInit` has already installed it; a release itself can never name a zero verifier. ZKsync
OS chains have no base-system bytecodes, so releases carry none, transitions derive no hash changes,
and the engines take no bytecode-hash inputs.

**Row sets.** Every participating row is a real, unique edge: all fields nonzero, an `implNew`
other than `expectedOldImpl`, one row per proxy, in an inventory of exactly its domain's length.
Every row's
`implNew` must be deployed code when the rows are applied, before the first swap.

**Proxy upgrade transitions.** A nonzero engine. An all-inert inventory is allowed: the transition
then only runs its engine's hooks ([what an engine can reach](#what-an-engine-can-reach)). The
prepare deploys one only for an engine with hooks of its own, and the upgrade review refuses one
unless its engine is a reviewed one with hooks of its own; an upgrade that leaves a domain alone
omits that domain's object. Preparation refuses an upgrade with no object at all. A package
upgrades one CTM through that CTM's own executor; the
[multi-CTM extension boundary](./ecosystem-upgrade-coordination.md#future-multi-ctm-extension)
identifies what a package spanning several CTMs needs.

## Deployment determinism

Objects take their manifest as a constructor argument, so the manifest is part of the initcode and a
CREATE2 address commits to it, and no deployed-but-uninitialized instance ever exists. Every
prepare deployment rides the CREATE2 factory, because the deployer Safe bundle replays factory
transactions only.

Prepares deploy each object from its build artifact (`BytecodeUtils.readBytecodeL1`), the same
bytes a reviewer's build of the reviewed commit produces and which `AllContractsHashes.json`
commits to. The construction check in `protocol-ops ecosystem verify-bootstrap` rests on that.

The anvil registry runner (`test/anvil-interop/run-recurring-upgrade-test.ts`) deploys its objects
from a committed manifest, `l1-contracts/scripts/registry-manifests/v35-local.json`, and fails on
any drift from it. The manifest is a generated artifact
(`yarn regen:registry-manifest` in `l1-contracts/test/anvil-interop`).

**Gateway.** EraVM has no constructors, so these objects cannot be constructed there. A Gateway CTM
therefore cannot deploy its own `CTMRelease` in-flow and the registry model cannot bump it yet; the
Gateway deployer takes a pre-deployed release address instead (`GatewayCTMDeployerCTM`).

## Related

- [Ecosystem upgrade coordination](./ecosystem-upgrade-coordination.md) — the
  coordination spec.
- [Upgrade operations](upgrade-operations.md) — the ServerNotifier's place in the CTM domain,
  executor succession, monitoring, recovery and the incident-only migration pauses.
- [Node integration](../docs/node-upgrade-integration.md) — what a ZKsync OS node must do
  to follow an edge; a rollout gate.
- [Upgrade scripts runbook](../l1-contracts/deploy-scripts/upgrade/README.md) — prepare, compose,
  verify, replay, chain crossing.
- [Script retirement plan](upgrade-script-retirement.md) — what tooling still decides, and the
  batches that move it on-chain.
- [Governance self-migration](governance-self-migration.md) — how the authority root above
  upgrades itself.

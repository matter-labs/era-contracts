# Threat model: ZKsync era-contracts

## What this project does and where untrusted input enters

era-contracts holds the protocol contracts of ZKsync chains (the ZK Stack). This model covers ZKsync OS chains
and the L1 contracts they settle on:

- `l1-contracts/`, the settlement contracts on Ethereum. These are `L1Bridgehub`; the shared bridge
  (`L1AssetRouter`, `L1NativeTokenVault`, `L1Nullifier`); the chain type managers; and one diamond proxy per
  chain whose facets (`Committer`, `Executor`, `Mailbox`, `Admin`, `Getters`, `Migrator`) commit batches, verify
  proofs, run the priority queue and store batch commitments. The same tree holds the contracts a ZKsync OS
  chain runs on L2: the L2 halves of the bridge (`L2AssetRouter`, `L2NativeTokenVaultZKOS`,
  `BridgedStandardERC20`), interop, and the L2 system contracts (`L1MessengerZKOS`, `L2BaseTokenZKOS`,
  `ZKOSContractDeployer`, `SystemContext`, and `BaseTokenHolder`, whose reserve pays out base token in place of
  minting).
- `da-contracts/`, the L1 DA validators and `EIP7702Checker`, which `Mailbox` uses to decide L1->L2 sender
  aliasing.

The tree also holds the code of EraVM chains: `system-contracts/`, `l2-contracts/`, `gas-bound-caller/` and
parts of `l1-contracts/`. That code is out of scope (see EraVM chains below).

All chains of an ecosystem share one set of L1 bridge contracts (one `L1Bridgehub` and its shared bridge), so
the escrow of every chain in it sits behind the same code. Mainnet runs more than one ecosystem. The L1 code on
this branch is deployed as new ecosystems that start at v33 and take chains in by regenesis; every chain in
them is a ZKsync OS chain. The older ecosystems, ZKsync Era and the chains next to it, run separately released
code (the `era-v*` and `zip-*` tags). So on mainnet no ecosystem that runs this code holds an EraVM chain, or
state from before v33: withdrawals in the old message formats, deposits recorded with the legacy transaction
hash, chains below v33, or batches settled on the legacy Era Gateway. A finding that needs an EraVM chain or
such state is out of scope; whether to add an EraVM chain type manager to such an ecosystem, or to run an
upgrade over an ecosystem that holds such state, is governance's call.
L1 does not cap what each chain can withdraw (per-chain balances were removed, see `docs/bridging.md`): only
the proofs stop a chain from withdrawing funds deposited into other chains. This is by design; do not report
the missing cap. The one cap left on L1 is `L1NativeTokenVault.bridgedOut`, the total of each L1-native asset
bridged out to all chains, which the permissionless `populateBridgedOut` fills in for escrow from before the
upgrade. Until it has run for an asset, that asset's pre-upgrade escrow cannot be withdrawn; this is expected.

Untrusted input:

- Any L1 account: deposits and L1->L2 transactions through `L1Bridgehub` and `Mailbox`, withdrawal
  finalization and failed-deposit claims with Merkle proofs (`L1Nullifier`, `L1AssetRouter`,
  `L1InteropHandler`), and every other permissionless entry point. Withdrawals finalize only as interop
  bundles through `L1InteropHandler`; there is no legacy withdrawal-message path (`docs/bridging.md`). An L1
  contract acts on L2 only from its aliased address (`AddressAliasHelper`); `Mailbox` leaves EOAs and EIP-7702
  accounts (`EIP7702Checker`) unaliased.
- Any L2 account: calls into the L2 contracts of this tree (the bridge, interop and the L2 system contracts),
  withdrawals and L2->L1 messages. ZKsync OS, which executes the transactions, lives in another repository.
- Other chains: any user of a chain, or the whole chain if it is malicious, writes the interop bundles and
  messages it sends. `L1InteropHandler` and `L2InteropHandler` may trust them only for what they attribute to
  that chain.
- Tokens: anyone can bridge an arbitrary ERC-20, including malicious, reentrant, fee-on-transfer and rebasing
  ones. A token like that is a threat only as an attack vector against other people's funds: other users'
  balances, the bridge's holdings of other tokens, or other chains' escrow. A token that is not widely used is
  not itself a target. If a non-standard token only loses, freezes or misaccounts its own bridged balance, so
  that only the people who chose to hold it are affected, do not report it.
- Custom asset handlers and asset deployment trackers: anyone can deploy one, an asset gets one only through
  governance (`L1AssetRouter.setAssetDeploymentTracker`), and it is trusted only for its own asset.
- Batch data, DA pubdata and proofs submitted by chain operators, or by anyone in Priority Mode (see the trust
  assumptions and Priority Mode below).

## Trust assumptions

- Ecosystem governance is trusted. That covers `Governance`, the owners of `L1Bridgehub` and the chain type
  managers, and protocol upgrades. Report any path by which someone other than governance reaches these
  powers.
- A chain admin is trusted for its own chain only. A malicious chain (its admin, its operator and its L2 users
  acting together) must not be able to take funds escrowed for other chains, mint unbacked tokens that other
  chains or L1 honour, forge messages attributed to another chain, or escape the restrictions the ecosystem
  places on chain admins. On mainnet, chain admins are `ChainAdminOwnable` contracts (or the chain's own admin
  contract); no chain uses `ChainAdmin` or `PermanentRestriction`, so a finding that needs either is Low.
- Operators and validators (`ValidatorTimelock`) may delay or refuse to process batches. They must not be
  able to get a batch executed without a valid proof, execute a batch that differs from what was committed,
  skip, reorder or forge priority transactions, or bypass the execution delay.
- Some chains also require independent validators to sign off on their batches, the "2FA" of
  `docs/bridging.md`: `MultisigCommitter` checks validator signatures before a commit. Operators must not be
  able to commit a batch without the signatures the chain requires.
- The proof system (circuits and provers) and ZKsync OS, which lives in another repository, are out of scope:
  assume a proof that verifies attests to ZKsync OS having run as written. That makes the logic of the L2
  contracts in this tree in scope: ZKsync OS runs them as written, so a bug in them is a bug in what the chain
  proves. So are the on-chain verifiers (`ZKsyncOSVerifier`, `ZKsyncOSVerifierPlonk`) and the public input that
  `Executor` computes and passes to them. Any gap between what is committed and what is proven is critical.
- The rest of the chains' L1 side (`ZKsyncOSChainTypeManager`, `DefaultUpgradeZKsyncOS`,
  `BlobsL1DAValidatorZKsyncOS`) is in scope too, since a bug there reaches the escrow of every chain in the
  ecosystem.
- On L2, privilege is by caller address. ZKsync OS calls from `L2_BOOTLOADER_ADDRESS`, the bootloader's formal
  address: only it may import interop roots (`L2InteropRootStorage`), set the interop fee
  (`InteropCenter.setInteropFee`) and set the settlement layer (`SystemContext`). Upgrade transactions come from
  `L2_FORCE_DEPLOYER_ADDR` into `L2ComplexUpgrader`, which alone may call `initL2`, `updateL2` and
  `ZKOSContractDeployer.setBytecodeDetailsEVM`. The contracts also restrict functions to each other
  (`BaseTokenHolder.give` to `L2InteropHandler`). An ordinary L2 account must not reach any of these.
- The system hooks of ZKsync OS (`docs/system/system-hooks.md`) take calls only from the contracts in front of
  them: `L1MessengerZKOS` (L2->L1 messages), `ZKOSContractDeployer` (the bytecode at an address),
  `L2BaseTokenZKOS` (minting base token) and `L2InteropCommitmentTree` (commitment-tree leaves). ZKsync OS also
  reads the events of `SystemContext` and `L2InteropRootStorage`. The hooks are out of scope with ZKsync OS, but
  who can make these contracts call a hook or emit such an event, and with what data, is in scope.
- Service transactions (`Mailbox.requestL2ServiceTransaction`) are privileged L1->L2 transactions: free, with a
  72M gas limit, and sent from `SERVICE_TRANSACTION_SENDER`, which `L2Bridgehub` and `L2ChainAssetHandler`
  trust on L2. Only the senders that `onlyServiceTransaction` lists may send one: the chain's own diamond
  (only from `Admin.allowEvmEmulation`, which a ZKsync OS chain cannot call), `L1ChainAssetHandler` (Gateway
  only) and the bridgehub's `chainRegistrationSender`. A chain admin grants a peer through `allowInteropPeer`.
  The chain admin or the registration sender's owner can revoke pairs through `deregisterInteropPairs`.
  Both actions send service transactions to the L2 Bridgehub. Anyone can resubmit a registration for an
  allowed pair through a caller-funded deposit. See [Interop peer whitelist](../docs/interop-gating.md#interop-peer-whitelist).
- `ZKsyncOSTestnetVerifier` is never used on mainnet. Findings that need it are out of scope.

## Gateway

Gateway is not used in production: every chain settles on L1, and chain migrations between settlement layers
are disabled in code. `CHAIN_MIGRATIONS_ENABLED` is `false` in `l1-contracts/contracts/common/Config.sol`, and
`whenMigrationsEnabled` makes the chain asset handlers' `bridgeBurn` and `bridgeMint` revert. There is no
setter: lifting the ban takes new chain asset handler implementations (`docs/chain-lifecycle.md`). A finding
must work while every chain settles on L1 and the flag is `false`. Any path that migrates a chain while the
flag is `false` is Critical.

Some chains of the Era ecosystem settled on the legacy Era Gateway (`L1MessageRoot.ERA_GATEWAY_CHAIN_ID`) before
migrations were disabled. That ecosystem does not run this branch's L1 code, and no ecosystem that does has
such batches (see above), so `L1ChainAssetHandler.setHistoricalMigrationInterval` and proofs through the legacy
Gateway are out of scope.

Out of scope: what happens once a chain settles on or migrates to a Gateway, and the code that only serves
Gateway:
`l1-contracts/contracts/state-transition/chain-deps/gateway-ctm-deployer/`, `GatewayTransactionFilterer`,
`CalldataDAGateway` and `RelayedSLDAValidator`.

Gateway code that is reachable while every chain settles on L1 stays in scope, rated by its impact on chains
that settle on L1. That includes:

- the entry points of the chain asset handlers and their checks (`onlyAssetRouter`, the chain admin check,
  `whenMigrationsEnabled`);
- the entry points of `CTMDeploymentTracker` and their owner checks (`bridgehubDeposit` through
  `L1Bridgehub.requestL2TransactionTwoBridges`, and `bridgeCheckCounterpartAddress`);
- `L1ChainAssetHandler.bridgeConfirmTransferResult`, which the flag deliberately does not gate, and the
  `forwardedBridgeConfirmTransferResult` calls it makes into the chain type manager and the `Migrator` facet;
- `Migrator.pauseDepositsBeforeInitiatingMigration` and `Migrator.unpauseDeposits`;
- the settlement-layer hop that `MessageHashing` still accepts in L2->L1 message proofs, and
  `L1ChainAssetHandler.isValidSettlementLayer` as `L1MessageRoot` calls it;
- any other branch for a settlement layer other than L1 that an L1 or L2 user can enter.

## EraVM chains

No ecosystem that runs this code has an EraVM chain. A chain's type is fixed when the chain is created:
`DiamondInit` writes `zksyncOS` to the chain's storage once, and nothing changes it afterwards. EraVM chains
(ZKsync Era and the chains like it) are released from other branches (the `era-v*` tags), so the code here that
only serves them is out of scope:

- `system-contracts/` (the bootloader, the EraVM system contracts, the EVM emulator and the precompiles),
  `l2-contracts/` and `gas-bound-caller/`;
- in `l1-contracts/contracts/`: `EraChainTypeManager`, the Era verifiers (`EraVerifierPlonk`,
  `EraVerifierFflonk`, `EraDualVerifier`, `EraTestnetVerifier`), `EraMultisigValidator` and `l2-system/era/`
  (`L2BaseTokenEra`);
- the branches of shared contracts that only an EraVM chain takes: where `zksyncOS` is `false` (for example
  the Era commit path and precommits in `Committer`, and the Era public input in `Executor`), functions marked
  `onlyEra` (`Admin.allowEvmEmulation`), and the Era paths of the L2 genesis and upgrade contracts.

A finding must work on a ZKsync OS chain. Code that both chain types share stays in scope. So does any way for
someone other than governance to make a ZKsync OS chain take an Era-only branch, to change a chain's type, or
to bring an EraVM chain into an ecosystem; rate it by its impact.

## Priority Mode

Priority Mode is the escape hatch of ZKsync OS chains that settle on L1
(`docs/system/contracts/chain_management/stage1.md`). A chain admin opts in, irreversibly, with
`Admin.permanentlyAllowPriorityMode`. Once a priority transaction has waited `PRIORITY_EXPIRATION`, anyone can
call `Admin.activatePriorityMode` on a permanent rollup (`isPermanentRollup`), which reverts the batches not yet
executed. From then on anyone can commit, prove and execute batches through
`PermissionlessValidator.settleBatchesSharedBridge`.

No chain intends to opt in. Review the code anyway for harm an opted-in chain, or anyone settling its batches,
can do to the ecosystem: other chains' escrow, the shared contracts, messages attributed to other chains.
Findings that only break Priority Mode's guarantees to the chain's own users (censorship resistance, liveness)
are at most Medium. That includes the chain admin escaping the limits that opting in places on it
(`NotCompatibleWithPriorityMode`), despite the High rating for escaping an enforced restriction. The fee speed
limit (at most 30% a day) compares the old and new price at two reference L1 gas prices,
`PRICE_REFERENCE_LOW_L1_GAS` (0) and `PRICE_REFERENCE_HIGH_L1_GAS` (1000 gwei); a `batchOverheadL1Gas` increase that
raises the price between them further, to less than twice the highest price the limit allows, is known.

## Components that matter most / least

Highest priority (they hold funds, mint base token, or decide what L1 accepts):

- `l1-contracts/contracts/bridge/`: `L1AssetRouter`, `L1NativeTokenVault`, `L1Nullifier`, `AssetRouterBase`,
  `NativeTokenVaultBase`, the L2 halves, `BridgedStandardERC20`, `L2WrappedBaseToken`; and the two ends of
  every withdrawal: `l1-contracts/contracts/interop/InteropCenter.sol` on L2, where it starts and which sets
  the bundle sender, and `interop/interop-handler/L1InteropHandler.sol`, whose `executeBundle` and
  `unbundleBundle` check that sender and pay out of the L1 escrow.
- Atomic interop refunds (`l1-contracts/contracts/atomic-interop/`, `AtomicFlowManager`,
  `L2AssetRouter.recoverAtomicCall`, `docs/atomicity/`): each leg of a flow is either delivered or refunded,
  never both.
- `l1-contracts/contracts/core/`: `L1Bridgehub`, `L1MessageRoot`, `ChainRegistrationSender`, the entry points
  of `L1ChainAssetHandler` that are reachable while every chain settles on L1 (see Gateway), and their L2
  counterparts `L2Bridgehub`, `L2MessageRoot` and `L2ChainAssetHandler`.
- L2 message verification: `l1-contracts/contracts/interop/L2MessageVerification.sol`,
  `interop/L2InteropRootStorage.sol` and `atomic-interop/L2InteropCommitmentTree.sol`.
- `l1-contracts/contracts/state-transition/`: `ZKsyncOSChainTypeManager` and its base, `validators/`
  (`ValidatorTimelock`, `MultisigCommitter`, `PermissionlessValidator`), `chain-deps/` (the diamond, its
  storage and all facets, including the L1->L2 sender aliasing and service transactions in `Mailbox`),
  `libraries/` (`PriorityTree`, `PriorityQueue`, `BatchDecoder`, `TransactionValidator`, ...), the ZKsync OS
  `verifiers/`, `data-availability/`.
- `l1-contracts/contracts/common/`: `MessageVerification` and `libraries/` (Merkle trees and proofs,
  `MessageHashing`, `DataEncoding`, `UnsafeBytes`).
- The L2 base token supply, in `l1-contracts/contracts/l2-system/`: `zksync-os/L2BaseTokenZKOS.sol` and
  `BaseTokenHolder.sol` (payouts from the holder's reserve replace minting), and `L2InteropHandler`
  (`interop/interop-handler/`), the only caller of `BaseTokenHolder.give`.
- The other ZKsync OS L2 system contracts in `l1-contracts/contracts/l2-system/zksync-os/`: `L1MessengerZKOS`
  (what reaches L1) and `ZKOSContractDeployer`.
- `da-contracts/contracts/`: the L1 DA validators and `EIP7702Checker`.
- `l1-contracts/contracts/governance/` and `upgrades/`: `Governance`, `ChainAdminOwnable` (the admin contract
  chains use), `ServerNotifier`, the upgrade contracts (a non-governance actor triggering an upgrade, or an
  upgrade corrupting state), including the permissionless `PriorityOpLowerBound` that gates the upgrade of
  ZKsync OS chains; `l1-contracts/contracts/l2-upgrades/` (`L2ComplexUpgrader` and the L2 genesis and upgrade
  contracts).

Lower priority: `da-contracts/contracts/da-layers/`, and `ChainAdmin` with its restrictions
(`PermanentRestriction`), which no chain uses.

In scope without a section here yet, rated by the severity rules below: the rest of
`l1-contracts/contracts/interop/` and `l1-contracts/contracts/atomic-interop/`, `L2AssetTracker`,
`PrividiumTransactionFilterer`, and the rest of the ZKsync OS L2 contracts (`l2-system/zksync-os/SystemContext`,
`L2NativeTokenVaultZKOS`). `L2AssetTracker` is bookkeeping that no bridging decision reads
(`docs/bridging.md`): a wrong counter matters only where it blocks a flow, as its
`assertRecoveryIsAccountingNeutral` checks can block a recovery.

Out of scope: `dev-contracts/`, `test/`, `deploy-scripts/`, `scripts/`, `script-interfaces/`, `upgrade-system/`,
`tools/`, `protocol-ops/`, `lib/`, `Dummy*` contracts, `ZKsyncOSTestnetVerifier`, the Gateway-only code listed
under Gateway and the Era-only code listed under EraVM chains.

## How to exercise it

- Everything, tests included, is already compiled with foundry-zksync: `da-contracts` and `l1-contracts` for EVM
  (`*/out`), and `l1-contracts`, `l2-contracts` and `system-contracts` for EraVM (`*/zkout`). ZKsync OS chains
  run the EVM build on L2 as well; the EraVM builds serve only EraVM chains. `FOUNDRY_OFFLINE=true` is set, so
  forge never tries to fetch a compiler.
- L1 contracts and the L2 contracts of ZKsync OS chains, as CI runs them: `cd l1-contracts && yarn test:foundry`.
  This runs `forge test --threads 1 --ffi --match-path 'test/foundry/{l1,zksync-os}/*'`, skipping the
  mainnet-fork test. After editing a core contract, the recompile takes about a minute.
  Unit tests per component are in `l1-contracts/test/foundry/l1/unit/concrete/`. The L2 contracts are tested in
  EVM in `l1-contracts/test/foundry/zksync-os/` and
  `l1-contracts/test/foundry/l1/integration/l2-tests-in-l1-context/`. Fixtures that deploy a whole
  ecosystem (Bridgehub, chain type manager, chains, tokens) are in
  `l1-contracts/test/foundry/l1/integration/_Shared*.sol`. A proof of concept is most useful as a Foundry
  test that extends these fixtures. If one reverts with `Can't acquire config lock`, an earlier run died holding
  it: delete `l1-contracts/test/foundry/l1/integration/deploy-scripts/script-config/.lock`.
- `_SharedGatewayDeployer.t.sol` (`_enableChainMigrationsForTesting`) and some other tests swap in
  `L1ChainAssetHandlerDev` or `L2ChainAssetHandlerDev`, which turn chain migrations back on. A reproducer that
  needs them shows a path that cannot happen in production.
- `yarn test:zkfoundry` and `forge test --zksync` run the L2 contracts in EraVM, which no ZKsync OS chain uses.
  A reproducer that passes only there does not show an issue in scope.
- Mainnet-fork tests need an RPC endpoint and cannot run here.

## How we rate severity

- Critical: theft or permanent freezing of funds held by the L1 bridge contracts or of bridged tokens on L2;
  minting unbacked tokens or base token; finalizing a withdrawal twice, or one never initiated on L2;
  delivering and also refunding the same atomic interop leg; forging an L2->L1 message, or one attributed to
  another chain; an L1 contract acting on L2 from its own, unaliased address; sending a service transaction
  from anyone other than the senders `onlyServiceTransaction` lists, or anyone choosing its target or calldata
  beyond the checked inputs its sender takes (such as the peer chain IDs); L1 executing a batch that was not
  proven, or whose proven public input differs from what was committed; one chain spending or minting
  against another chain's balance; an ordinary L2 account reaching a function that an L2 system contract
  restricts to the system; migrating a chain while migrations are disabled; taking over governance, an upgrade
  path or another chain's admin.
- High: temporary freezing of funds; blocking deposits or withdrawals for every chain, or for a chain other
  than the attacker's; skipping, reordering or censoring priority transactions; a transaction that halts
  batch production, produces a batch that cannot be proven or settled (shown from the code here, since ZKsync
  OS and the circuits are out of scope), or bricks a chain so that only a governance upgrade recovers it;
  committing a batch without the validator signatures the chain requires; a chain admin escaping an enforced
  restriction with bounded impact.
- Medium: griefing with bounded impact that recovers without governance; a single user's or asset's flow stuck
  but recoverable.
- Low: events, getters and view functions; issues that need trusted governance to misconfigure something.

## Known behaviour

Known and accepted; do not report:

- On v33 chains, ZKsync OS credits the deposit of a successful L1->L2 transaction, minus the maximum fee, to
  the sender (`from`), and refunds only unused gas to the refund recipient; for a failed one, the refund
  recipient gets everything but the fee. For a deposit through a second bridge the sender is
  that bridge's alias, so the surplus of successful deposits collects there. A successful deposit through
  `L1AssetRouter` with a non-zero `l2Value` pays that value out of the alias's balance, so anyone depositing
  an asset whose handlers on both sides accept value can spend the surplus. `NativeTokenVault` and
  `ChainAssetHandler` reject value, and a custom handler needs governance (see Untrusted input). The surplus
  is dust when `mintValue` comes from a fee estimate; a depositor who sends more gives up the excess.
- `L2InteropHandler.executeAtomicBundle` and `verifyAtomicBundle` check a leg against the bundle's own
  `sourceChainId` and do not bind it to the chain whose commitment tree proves the leg. `InteropCenter` stamps
  `block.chainid` into every bundle, `AtomicFlowManager.append` takes legs only from `InteropCenter` and only
  with this chain as their source, and `L2InteropCommitmentTree.insert` takes leaves only from the flow
  manager. Using this needs a leaf those checks would not write or a broken proof system; a way around those
  checks or the proof verification is still in scope.
- Publishing a bytecode in `BytecodesSupplier` ahead of a prepared `publishEVMBytecodes` call (the path ZKsync
  OS upgrades use) so that the call reverts: publishing is permissionless, and the deployer prepares the call
  again.

## How we would like reports and patches

- One root cause per report. Where the code can be exercised here, the reproducer is a Foundry test that
  runs offline with the commands above; name its file and test.
- State the attacker's role (any L1 or L2 user, token or asset-handler deployer, chain admin, operator) and
  any configuration the attack needs.
- Keep patches minimal. These contracts sit behind upgradeable proxies, and the L2 system contracts live at
  fixed addresses with fixed storage: never reorder, retype or remove storage variables. A change to a contract
  that runs on L2 changes its hashes in `AllContractsHashes.json`; say so in the patch.

## Anything to leave alone

- Findings already in `audits/`.
- The power of the trusted roles above, and misconfiguration by them.
- Issues confined to one non-standard or little-used token that affect only that token's own holders.
- Gas optimizations, style and natspec.

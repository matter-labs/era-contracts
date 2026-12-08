# Bridging

This document is the single source of truth for the protocol-level behavior of the bridge contracts
(`l1-contracts/contracts/bridge/`). Contract doc comments reference this file instead of repeating the
narrative. For the atomic interop flow itself, see {protocol-docs/atomicity/README.md}.

## Contract map

| Contract                                                             | Chain                      | Role                                                                                                                                                                  |
| -------------------------------------------------------------------- | -------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `AssetRouterBase` / `L1AssetRouter` / `L2AssetRouter`                | L1 + every ZK chain        | Routes asset transfers (L1 <-> ZK chain bridging and L2 <-> L2 interop) to per-asset handlers.                                                                        |
| `NativeTokenVaultBase` / `L1NativeTokenVault` / `L2NativeTokenVault` | L1 + every ZK chain        | The default asset handler for ETH and ERC20 tokens: escrows native tokens, mints/burns bridged representations.                                                       |
| `L2AssetTracker`                                                     | every ZK chain             | Chain-local token bookkeeping: outbound/inbound amounts, pre-v31 total-supply snapshots, L1-deposit/withdrawal counters kept for a future settlement-layer migration. |
| `L1Nullifier`                                                        | L1                         | Tracks initiated L1 -> L2 deposits (`depositHappened`) and verifies/clears them when a failed deposit is claimed back on L1.                                          |
| `BaseTokenHolder` (`l2-system/`)                                     | every ZK chain             | Escrow of the chain's base-token reserves; replaces mint/burn with transfers for EVM compatibility.                                                                   |
| `BridgedStandardERC20`                                               | ZK chains (beacon-proxied) | The standard bridged-token implementation, deployed per token behind the NTV's beacon.                                                                                |
| `L2WrappedBaseToken`                                                 | ZK chains                  | The canonical wrapped-base-token (WETH-style) implementation. An `ERC20PermitUpgradeable`, deployed behind its own proxy — **not** the bridged-token beacon.          |

The `L2AssetRouter`, `L2NativeTokenVault`, `L2AssetTracker`, `BaseTokenHolder`, interop center/handler and
atomic-flow manager are genesis-deployed built-ins at fixed, identical addresses on every ZK chain
(`L2ContractAddresses.sol`). L2 contracts must not have constructors or immutables (ZKsync OS
compatibility); they are initialized via `initL2`/`updateL2` called by the complex upgrader, and
several "immutable-looking" CAPSLOCK names (`L1_CHAIN_ID`, `BASE_TOKEN_ASSET_ID`, ...) are plain storage
variables kept capitalized for backward compatibility with older versions where they were immutables.

## Asset IDs, asset handlers, deployment trackers

- **Asset ID**: `keccak256(abi.encode(originChainId, assetDeploymentTracker, assetRegistrationData))`
  (`DataEncoding.encodeAssetId`). For NTV-managed tokens the deployment tracker is the L2 NTV address and
  the registration data is the token address (`DataEncoding.encodeNTVAssetId`).
- **Asset handler** (`assetHandlerAddress` mapping in the asset router): the contract where bridged funds
  are locked/minted for a given asset ID. Current handlers: the NTV for tokens, the Bridgehub for chains.
  (Liquidity used to be locked directly in the SharedBridge.)
- **Asset deployment tracker** (`assetDeploymentTracker` mapping, L1 only): the contract that is allowed to
  set asset handlers for its assets on L2 chains. Current trackers: the NTV for tokens, the
  `CTMDeploymentTracker` for chains; custom tokens may have their own.

Registration flows:

- `setAssetHandlerAddressThisChain` — sets the handler locally. The caller is encoded into the asset ID, so
  only the NTV or the asset's registered deployment tracker may call it.
- `L1AssetRouter.bridgehubDeposit` with encoding version `0x02`
  (`SET_ASSET_HANDLER_COUNTERPART_ENCODING_VERSION`) — sets the handler for an asset on a remote ZK chain via
  an L1 -> L2 transaction; the deployment tracker's `bridgeCheckCounterpartAddress` validates the counterpart
  address (the L1 NTV only accepts `L2_NATIVE_TOKEN_VAULT_ADDR`). The L2 side (`L2AssetRouter.setAssetHandlerAddress`)
  only accepts this from the aliased L1 asset router.
- If a burn is requested for an asset with no handler, the router calls
  `INativeTokenVaultBase.tryRegisterTokenFromBurnData` as a UX feature: the NTV registers the token on the
  fly if it is native to the chain, and is trusted to revert otherwise. Token registration in the NTV is
  deliberately permissionless (`registerToken`, `ensureTokenIsRegistered`) so bridging native tokens never
  needs an allowlist.

![Custom asset handler registration](./img/custom_asset_handler_registration.png)

## Asset routing: burn / mint

All transfers follow one pattern: the source-side asset handler's `bridgeBurn` locks or burns the funds and
returns `bridgeMintData`; the destination-side handler's `bridgeMint` consumes that data to unlock or mint.

### Deposit initiation (source side)

- `bridgehubDeposit` (L1, called only by the Bridgehub via `requestL2TransactionTwoBridges`) or
  `initiateIndirectCall` (L2, called only by the `InteropCenter`; L1, called only by the `L1InteropCenter`, see
  [below](#one-way-bundles-and-the-deposit-accounting)) decode the user data. Only encoding
  version `0x01` (`NEW_ENCODING_VERSION`) is supported for asset transfers; depositing the destination
  chain's base token through this path is rejected (`AssetIdNotSupported`).
- The router calls `bridgeBurn` on the handler and builds the destination calldata:
  `finalizeDeposit(block.chainid, assetId, bridgeMintData)`.
- On L1 the deposit is identified by `txDataHash = keccak256(0x01 || abi.encode(originalCaller, assetId, transferData))`
  (`DataEncoding.encodeTxDataHash`); the `0x01` prefix is collision-resistant with the removed legacy
  format, whose first encoded word was an address with zero upper bytes. The Bridgehub confirms the L1 -> L2
  transaction hash via `bridgehubConfirmL2Transaction`, which the router forwards to
  `L1Nullifier.bridgehubConfirmL2TransactionForwarded`; the nullifier records
  `depositHappened[chainId][l2TxHash] = txDataHash` (rejecting duplicates).
- For L2 -> L2 the `InteropCallStarter` targets the L2 asset router (same address on every ZK chain); for an
  L2 -> L1 withdrawal it targets the known `L1_ASSET_ROUTER` address instead, and for a chain the L2 has interop
  counterparts for, the counterparts' asset router ({protocol-docs/interop.md#counterpart-addressing}) — the
  `finalizeDeposit` calldata is identical. The bridged amount travels inside that calldata, not as call value: the returned
  starter merely echoes the requested `interopCallValue` (always zero for an indirect call) so the
  InteropCenter's `IndirectCallValueMismatch` check passes.
- `bridgehubDepositBaseToken` lets the Bridgehub (L1) / `InteropCenter` (L2) acquire the destination
  chain's `mintValue`: it burns the base token through the
  handler but records nothing, because a failed transaction refunds the base token to the L2
  `refundRecipient` rather than being claimable on L1. The historical exception for the Era diamond
  proxy (`onlyBridgehubOrEra`, serving the retired legacy `Mailbox.requestL2Transaction` path) is gone:
  a deployed diamond that still exposes that path must be upgraded off it before the shared router is
  upgraded to this implementation, otherwise its legacy direct deposits revert with `Unauthorized`.

### Priority-transaction factory dependencies

ZKsync OS does not support factory dependencies in priority transactions. The Mailbox requires
`factoryDeps` to be empty. The shared canonical transaction format retains the field because system
upgrade transactions use it to identify bytecode preimages. Contract deployment in ordinary priority
transactions uses EVM execution.

![Token deposit via requestL2TransactionTwoBridges](./img/deposit_two_bridges.png)

![Base-token deposit via requestL2TransactionDirect](./img/deposit_direct.png)

### Refund-recipient resolution

A priority transaction's `refundRecipient` names the L2 account credited if the transaction fails (and
with any gas refund). Resolution is split between two helpers in `AddressAliasHelper`:

- `actualRefundRecipient` resolves only the **default** (unset) case to the caller's L2 identity: an EOA
  caller stays as is; a caller with deployed code is deferred to the Mailbox; a codeless non-`tx.origin`
  caller (a contract calling from its own constructor) is aliased. The returned `aliasingFinalized` flag
  marks whether the result is final — the constructor case must not be aliased again even if code happens
  to exist at the aliased address.
- `applyRefundRecipientAlias` (Mailbox-only) aliases a non-finalized recipient if it has deployed code,
  exempting EIP-7702 accounts — only the Mailbox can detect those (via `EIP_7702_CHECKER`, L1 only),
  which is why deployed-code callers and all explicit recipients are finished there. An explicit EOA
  recipient is left unaliased; an explicit recipient that is a contract still in construction is
  indistinguishable from an EOA and is likewise left unaliased (such callers must pass their aliased
  address themselves).

The legacy `Mailbox.requestL2Transaction` path composes both helpers in one place, so the
`aliasingFinalized` flag fully protects it from double aliasing. On the Bridgehub / L1AssetRouter paths
the default is resolved early (the Mailbox never sees the original caller) and the flag is deliberately
dropped — carrying it would require extending `BridgehubL2TransactionRequest` and the Bridgehub <-> chain
interface. The theoretical double-alias caveat — a contract deployed at exactly the alias of a
constructor caller would be aliased a second time by the Mailbox — therefore applies to those paths
only. Triggering it requires any contract to exist at exactly the alias of the constructor caller (a
~2^160 grind unless one party deliberately deploys both); stealing the refund additionally requires
controlling the doubly-aliased address on L2.

### One-way bundles and the deposit accounting

A one-way bundle from an L1 ({protocol-docs/interop.md#one-way-bundles-from-an-l1}) moves an asset with the
accounting of a deposit, on both sides, without being a priority transaction.

- **L1.** `L1AssetRouter.initiateIndirectCall(chainId, originalCaller, data)` is callable only by
  `l1InteropCenter` and takes the second-bridge data of a deposit. It checks the asset handler as a deposit does
  ({protocol-docs/interop-gating.md#asset-handler-restriction}), runs the same `bridgeBurn`, and returns the
  `finalizeDeposit` call for the destination's asset router. The vault's `bridgeBurn` does its accounting
  whichever way it is reached: `bridgedOut` for an L1-native asset and `chainTotalDeposited` (or the interop
  pool). The router also checks that the chain settles on this L1, whatever its caller checked, and refuses a
  zero receiver for a vault asset: the bridged token could not mint to it, and a bundle has no refund. The
  destination's base token is refused as for a deposit, and ETH can't be sent, since there is no value.
- **What is not recorded.** Nothing is written to `L1Nullifier.depositHappened`, and `claimFailedDeposit` does not
  apply: a bundle does not fail, it waits until someone executes it. A transfer whose mint can never succeed
  stays locked, as an L2 -> L1 withdrawal that can never be finalized does.
- **L2.** The mint goes through `finalizeDeposit` and the vault like any other, so the asset tracker's
  `handleFinalizeBridgingOnL2` counts it in `totalSuccessfulDepositsFromL1`, which it does only while the chain
  settles on L1. A bundle of L1 is therefore executable only while the chain settles on L1 (`NotSettlingOnL1`):
  executed on another settlement layer it would be in L1's `chainTotalDeposited` and missing from the L2's
  counter for good. Between the send and the execution a bundle is "deposited on L1, not yet successful on L2",
  the same class as an unprocessed priority deposit; a future settlement-layer migration that reads
  `interopInfo` has to treat it so.
- **Same token.** The first transfer of an asset deploys its bridged token from the mint data, at the address a
  deposit through the Bridgehub would deploy it at.

`setL1InteropCenter` sets the caller of `initiateIndirectCall`; the owner or the upgrade authority can replace it
({protocol-docs/interop.md#replacing-the-counterparts}).

### Finalization (destination side)

`finalizeDeposit(sourceChainId, assetId, transferData)` is the finalization entry point: there is no
legacy withdrawal-message path on this branch, every finalization arrives as an interop bundle call. It
looks up the asset handler and calls `bridgeMint`; if no handler is registered yet, it registers the NTV as the handler and
mints through it (`msg.value` is forwarded so ETH cannot get stuck in the router; whether non-zero value is
supported is decided at the handler layer). `_sourceChainId` is the source chain of the _message_, not
necessarily the origin chain of the token; since chains can be malicious and supply arbitrary transfer
data, any data that affects chains other than the source chain must be validated with special care.

Authorization:

- Cross-chain messages reach `finalizeDeposit` only through `receiveMessage` (ERC-7786), called by the
  chain's interop handler (`L2InteropHandler` system contract on L2, configured `l1InteropHandler` on L1)
  while executing an interop bundle. `receiveMessage` re-invokes the payload via a self-call and enforces:
  - the ERC-7930 sender is the asset-router counterpart on the source chain
    (`_isValidInteropSender`): on L1, any non-L1 chain with sender `L2_ASSET_ROUTER_ADDR`; on L2, for a chain
    the L2 has interop counterparts for ({protocol-docs/interop.md#counterpart-addressing}), exactly the
    counterparts' asset router, and otherwise any non-L1 chain with sender equal to this router's own address
    (identical on all ZK chains);
  - the payload selector is exactly `finalizeDeposit` and the payload is long enough;
  - the message sender's chain ID equals the payload's `_sourceChainId`. Under the honest-proof trust
    model these are always equal, but the check guarantees a payload can never finalize a deposit under a
    chain ID other than the one whose message inclusion was proven — asset accounting depends on this.
  - Reverts of the inner call are bubbled up verbatim so callers can react to specific errors (e.g. the
    TBM flow retries withdrawals on `InsufficientChainBalance`).
- On L2, `finalizeDeposit` is additionally callable by the aliased L1 asset router (L1 -> L2 deposits) and
  rejects the chain's own base-token asset ID. An asset whose handler is not the native token vault is refused
  from, and in `initiateIndirectCall` toward, a counterpart other than L1 (`AssetHandlerNotAllowed`): only the
  vault applies the rules of that link ([L2 Asset Tracker](#l2-asset-tracker)). On L1 it is `onlySelf`, i.e. reachable only through
  `receiveMessage`'s self-call.
- Replay protection is the interop handler's `bundleStatus` mapping: a bundle executes at most once.

## Native Token Vault

The NTV is the asset handler for "standard" tokens. It does not support custom token logic (e.g. rebase
tokens) and rejects fee-on-transfer tokens (`TokensWithFeesNotSupported`).

- `originChainId` / `tokenAddress` / `assetId` mappings are always populated atomically. A token is
  **native** if `originChainId[assetId] == block.chainid`, otherwise **bridged**.
- `bridgeBurn`: for a native token, escrows it in the vault (`safeTransferFrom`); for a bridged token,
  burns it via `IBridgedStandardToken.bridgeBurn`, except toward a writer source that is not the asset's origin,
  where the L2 vault escrows it too ([L2 Asset Tracker](#l2-asset-tracker)). Zero amounts are rejected. It returns
  `bridgeMintData = (originalCaller, remoteReceiver, originToken, amount, erc20Metadata)`. Bridging
  a natively-registered WETH is forbidden (`BurningNativeWETHNotSupported`); WETH can only be registered in
  the _L1_ NTV, so all WETH-related operations are restricted to L1 deposits to keep future logic upgrades easy.
- `bridgeMint`: for a bridged token, mints it, deploying the token contract on first bridging, except from a
  writer source that is not the asset's origin, where the L2 vault releases what it escrowed; for a native token, releases escrowed funds
  (`_withdrawFunds`; on L1 the ETH base token is sent with a raw call, ERC20s with `safeTransfer`). Chain-balance bookkeeping is decreased **before** funds are handed out so that a
  malicious token or ETH recipient cannot overwrite the transient values from `L1Nullifier`.
  The mint amount's correctness is guaranteed by the ZK proofs of the sending chain (plus 2FA on ZKsync OS
  chains). On L1, chains without interop are additionally capped at what was deposited into them, chains
  registered before the cap once they are backfilled ({protocol-docs/interop-gating.md#per-chain-balance-cap}). Token _metadata_ in the mint data is not
  verified — a known issue affecting UX only, never loss of funds, acceptable while chain type managers are
  decently trusted.
- Bridged tokens are `BridgedStandardERC20` beacon proxies deployed via CREATE2 at a deterministic address
  (`calculateCreate2TokenAddress`); the deployed address is checked against the expectation. The salt is
  `keccak256(abi.encode(originChainId, originToken))`, except on L2 for L1-origin tokens where it is the
  plain L1 token address (legacy compatibility). On L2 the NTV uses plain CREATE2 over the canonical
  `BeaconProxy` creation code and the current beacon constructor argument. `L2TokenBeaconUpdated`
  reports that proxy's runtime-code hash; governance no longer supplies or stores an independent hash.
- **L1 accounting**: `L1NativeTokenVault.bridgedOut[assetId]` is the net amount of each L1-native token
  currently bridged out of L1. It increases on outbound flows and decreases on inbound ones, so unlike raw
  `balanceOf` it cannot be skewed by direct transfers into the vault, and it is bounded by the actually
  escrowed amount. An inbound amount exceeding `bridgedOut` is only possible if bridged representations
  were forged upstream, so `_handleBridgeFromChain` reverts with `InsufficientChainBalance` instead of
  recording it. The old per-chain `chainBalance` accounting is deprecated (`DEPRECATED_chainBalance`); the
  `chainBalance(chainId, assetId)` getter remains for backwards compatibility and will revert in the next release.
- **Pausability**: inherited by both vaults from the base. On L1 it is part of the emergency controls; on
  L2 it exists only for shared-code reasons and should not be used as an emergency mechanism — future L2
  logic should rely on L1-governed emergency controls.

### Populating `bridgedOut` during an in-place upgrade

A vault that is upgraded in place starts with `bridgedOut == 0` while still holding all of the escrow that
was bridged out before the upgrade. Every withdrawal of an L1-native asset would therefore look like an
inbound amount exceeding the outstanding one and be rejected as forged. `populateBridgedOut(assetIds)` folds
the pre-upgrade accounting into `bridgedOut`, once per asset. The v33 upgrade's `stage3` ran it for the
L1-native assets in the vault's `bridgedTokens` enumeration that have a non-zero pre-upgrade amount, batched
across transactions. That tooling (`BridgedOutPopulationLib`, `PopulateBridgedOut.s.sol`, which can resume a
population) lives on `release/v0.33.0-atomic-interop`, where the v33 operation runs; assets whose amount is zero are left out of the batches entirely, so their `bridgedOutPopulated` flag stays unset — there
is nothing to fold in for them, now or later. The entry point itself is permissionless and stays callable
for any asset that still has a legacy amount.

- For an asset the removed v31 `L1AssetTracker` registered, the amount is the complement of **L1's own
  bulkhead** there: L1 is the origin chain of these assets, so its bulkhead starts at `MAX_TOKEN_BALANCE`
  and moves by exactly the amount of every outflow from and inflow to L1. Reading that instead of summing
  the tracker's per-chain entries makes the result immune to amounts being moved between chains, which the
  tracker's own migration entry points can still do after the upgrade. The tracker is located through the
  vault's retained `__DEPRECATED_l1AssetTracker` slot.
- Otherwise — for an asset that never went through the tracker migration — the amount is the sum of the
  vault's own `DEPRECATED_chainBalance` entries over the chains the bridgehub reports. The chain list is read
  by the vault itself rather than supplied by the caller, so the caller cannot undercount it; the sum is exact
  as long as the bridgehub still lists every chain that holds a non-zero entry, which holds because chains are
  never removed from it.
  On an ecosystem deployed after the trackers were removed both sources are empty and the population is a
  no-op.
- No privileges are required. Neither source can be influenced by the caller, and an asset can only be
  folded in once. Amounts bridged in the window between the upgrade and the population are preserved, since
  the population only ever adds to `bridgedOut`.
- Until an asset is populated, only its pre-upgrade escrow is unwithdrawable — amounts bridged out after the
  upgrade raise `bridgedOut` normally and can be withdrawn against. Legacy tokens that predate the
  `bridgedTokens` enumeration have to be backfilled into it before they can be populated at all, which is why
  the v33 `stage3` registered them first.

## Base-token handling

- The chain's base token is escrowed off-vault in `BaseTokenHolder`, initialized with `2^127 - 1` base
  tokens; transfers from the holder replace minting (better EVM/Foundry compatibility). `give` (interop
  handler only) pays out inbound value; `burnAndStartBridging` (InteropCenter or NTV) receives outbound
  value; both notify the `L2AssetTracker` first. Its balance means "funds the chain can still mint";
  force-sent funds (refund recipient, selfdestruct) only skew the `totalSupply()` view, never
  bridging accounting.
  - The operator must keep the base-token total supply below `2^127`, otherwise the holder's balance
    could underflow; overflow is impossible since users can only gain what the holder loses.
  - The holder's initial balance is minted by `L2BaseToken.initL2()` via a raw call to
    `MINT_BASE_TOKEN_HOOK` with the amount abi-encoded as a `uint256`; the hook credits the caller and
    only accepts calls from the L2 base-token address.
  - `totalSupply()` adds the historical `zkosPreV31TotalSupply` baseline to the initial reserve before
    subtracting the holder's balance. Returning historical circulating tokens can raise that balance
    above the initial reserve, but never above the sum of the reserve and the historical supply:
    subsequent issuance draws from the holder. This keeps the subtraction valid even after a net burn.
- In `NativeTokenVaultBase._getTokenAndBridgeToChain`, a base-token burn requires `amount == msg.value`.
  If the base token is bridged (always the case on L2), the value goes through
  `BaseTokenHolder.burnAndStartBridging`; the native branch (plain accounting) only occurs on L1 for ETH.
- The `L2NativeTokenVault` stores the base token's origin token, name, symbol and decimals
  (set in `initL2`/`updateL2`) and maps its asset ID to the `L2BaseToken` system contract address.
  `BASE_TOKEN_ASSET_ID` is frozen once set — changing it would strand in-flight bundles whose snapshotted
  destination base-token asset ID no longer matches.
- `L2WrappedBaseToken` is the canonical WETH-style wrapper: no silent fallback, `receive`, `permit`,
  `depositTo`/`withdrawTo`. Its `bridgeMint` always reverts (use `deposit`); `bridgeBurn` burns and returns
  ether to the bridge. It carries the _base token's_ asset ID — the wrapper has no asset ID of its own.
  Still upgradeable for now; upgradeability will be removed later to make it trustless.

## L2 Asset Tracker

`L2AssetTracker` is chain-local, write-mostly bookkeeping. Correctness of transfers is guaranteed by ZK
proofs (plus 2FA on ZKsync OS chains), not by these balances — no bridging decision consults them, and the
mappings may be removed later (do not rely on them). The exception is the rules of writer links below, which
transfers depend on. The former `AssetTrackerBase`, `L1AssetTracker` and `GWAssetTracker` (cross-chain
token-balance migration) were removed; only L2 bookkeeping remains, and the
contract keeps `Ownable2StepUpgradeable`/`PausableUpgradeable` (unused on L2) plus deprecated slots purely
to preserve the deployed storage layout.

- `chainBalance[chainId][assetId]` is tracked only for tokens **native to this chain**. By convention a
  native token is treated as if `MAX_TOKEN_BALANCE = 2^256 - 1` was deposited at the chain's inception:
  the balance starts at max and decreases as tokens are bridged out.
- Hooks called by the NTV / `BaseTokenHolder`:
  - `handleInitiateBridgingOnL2` / `handleInitiateBaseTokenBridgingOnL2` — outbound transfers. If the
    destination is L1 _and_ the chain currently settles on L1, `interopInfo[assetId].totalWithdrawalsToL1`
    is increased.
  - `handleFinalizeBridgingOnL2` / `handleFinalizeBaseTokenBridgingOnL2` — inbound transfers. If the source
    is L1 and the chain settles on L1, `totalSuccessfulDepositsFromL1` is increased. For the base token,
    failed deposits are refunded on L2 to the `refundRecipient` rather than claimed on L1, so the gap
    between initiated deposits and this counter is not uniformly "claimable on L1" across asset types.
    The OS runtime also calls the base-token hook as `L2BaseToken` for L1-transaction minting, operator
    payments and refunds, including zero-amount prewarming calls; both system callers remain authorized.
  - `assertRecoveryIsAccountingNeutral` (and its base-token wrapper
    `assertBaseTokenRecoveryIsAccountingNeutral`, called by `BaseTokenHolder.recoverBaseToken`) — recovery of
    a failed/timed-out bridge-out. Only L2 -> L2 bridge-outs are recoverable, and beyond the `chainBalance`
    re-credit `handleFinalizeBridgingOnL2` performs there is nothing to reverse: the destination was not L1,
    and the base token is never native to the chain (so it has no `chainBalance` at all). Both invariants
    are asserted, for every asset — the vault asks before disbursing a failed transfer.
- **The rules of writer links.** The same hooks decide how an asset crosses the link with a writer source, a
  chain whose roots come from an interop root writer (`L2InteropRootStorage.isWriterSource`,
  {protocol-docs/interop.md#one-way-bundles-with-a-writer-source}). Unlike the bookkeeping above, transfers
  depend on them:
  - outbound to a writer source: the asset must not be the chain's base token (`OneWayAssetOriginNotAllowed`);
    the base-token burn of `BaseTokenHolder` reaches the same check. An asset whose origin is not that source
    is added to `lockedForWriterSource[source][assetId]`, and `handleInitiateBridgingOnL2` returns `true`: the
    vault escrows the token instead of burning it;
  - inbound from a writer source: an asset whose origin is not that source is taken out of
    `lockedForWriterSource[source][assetId]` (`InsufficientChainBalance` if less is locked), and
    `handleFinalizeBridgingOnL2` returns `true`: the vault releases the token instead of minting it. A zero
    amount is refused (`AmountMustBeGreaterThanZero`): it would release nothing, and only let a root deploy
    the bridged token of any asset with the metadata it carries;
  - outbound to L1: the asset's origin must not be a writer source (`OneWayAssetOriginNotAllowed`).

  The origin is the one the vault authenticated from the asset id, so a root a writer forged mints only assets of
  its own source, and releases only what is locked for that source. Transfers of a writer source's asset between
  other chains are not restricted. A deposit from L1 and a withdrawal of an asset of L1 or of this chain make no
  extra call. `assertRecoveryIsAccountingNeutral` also refuses a writer source as the destination
  (`RecoveryToOneWayDestinationNotSupported`): a one-way transfer is never recovered.

  The other counters treat a writer source as any chain other than L1. A token native to this chain leaves
  `chainBalance` when it is locked, as toward any chain, and returns when it is released; `interopInfo` counts
  only transfers with L1. Locking burns nothing and releasing mints nothing, so the supply of a third chain's
  asset on this chain never exceeds what arrived from elsewhere.

- `interopInfo` (`totalWithdrawalsToL1`, `totalSuccessfulDepositsFromL1`) is the L2-side accounting a
  settlement-layer migration would need to compute the amount to keep on L1. Nothing consumes it in this
  release, but `totalWithdrawalsToL1` must stay append-only for that use.
- **v31 migration accounting**: `totalPreV31TotalSupply[assetId]` snapshots the token's total supply before
  its first post-v31 bridge operation (for pre-v31 tokens this should equal
  `totalSuccessfulDeposits - totalWithdrawalsToL1`). Bridged tokens snapshot `totalSupply()`; native tokens snapshot
  `2^256 - 1 - balanceOf(NTV)` (tokens already escrowed in the NTV count as bridged out; tokens sent
  directly to the NTV are treated the same, since they are effectively frozen). New tokens registered via
  `registerNewTokenIfNeeded` get `MAX_TOKEN_BALANCE` (native) or `0` (first-time bridged). Legacy tokens are
  registered lazily on their first bridge operation, or eagerly by anyone via `registerLegacyToken`.
- **ZKsync OS base token**: the pre-v31 supply of an upgraded ZKsync OS chain lives in
  `L2BaseToken.zkosPreV31TotalSupply`, populated while the chain ran v31 (via the since-removed backfill
  service transaction), so `totalSupply()` is always available here. This release carries no backfill path:
  the v33 per-chain upgrade of a ZKsync OS chain was refused on L1 unless `baseTokenHasTotalSupply` was set
  by the v31 backfill _and_ its L2 execution was proven (through a priority-op lower bound recorded after the
  flag was set). That one-off gate shipped with v33 only; every chain this line upgrades is already past it.
  Fresh chains have no pre-v31 history and keep
  zero. The tracker's own backfill flag and entry point are gone, and its slot is deprecated.

## L1Nullifier and failed-deposit recovery

`L1Nullifier` tracks initiated L1 -> L2 deposits so users can claim funds back if the L2 execution fails.

- `bridgehubConfirmL2TransactionForwarded` (asset router only) records
  `depositHappened[chainId][l2TxHash] = txDataHash`, refusing overwrites.
- `bridgeRecoverFailedTransfer` (permissionless) / `bridgeConfirmTransferResult` verify, via
  `MessageRoot.proveL1ToL2TransactionStatusShared`, a Merkle proof that the L1 -> L2 transaction reached
  the claimed status; check that the recomputed `txDataHash` matches the recorded deposit; delete the
  record (each deposit is claimable once); and forward to `L1AssetRouter.bridgeConfirmTransferResult`,
  which dispatches to the asset handler's `IL1AssetHandler.bridgeConfirmTransferResult`.
- `L1NativeTokenVault.bridgeConfirmTransferResult` only accepts `TxStatus.Failure` and non-zero amounts. It
  resolves the token's origin chain (with fallbacks for pre-registration legacy deposits based on vault /
  nullifier balances) and calls `_disburseFailedTransfer`, which refunds the `_depositSender`: unlock via
  `_withdrawFunds` for a native asset, re-mint via `bridgeMint` for a bridged one. WETH deposits are no
  longer allowed, but legacy WETH deposits may still be claimed; no wrap/unwrap is performed.
- `_disburseFailedTransfer` (in `NativeTokenVaultBase`) is shared by this failed-deposit claim path and the
  atomic-interop recovery path below, and applies the same "decrease chain balance before releasing funds"
  ordering as `bridgeMint`. On L2 it is overridden to route the base token to
  `BaseTokenHolder.recoverBaseToken` (the base token is escrowed off-vault, the inverse of
  `burnAndStartBridging`).

## Atomic-recovery hook

`L2AssetRouter` implements `IAtomicRecoverable.recoverAtomicCall`, the timeout-refund hook of the atomic
interop (IMT) flow — see {protocol-docs/atomicity/flow.md} for the full flow. Summary:

- Callable only by the canonical `AtomicFlowManager`, a genesis built-in at a fixed address
  (`L2_ATOMIC_FLOW_MANAGER_ADDR`); on chains without the atomic-flow stack nothing is deployed there, so
  the gate never passes.
- Given the original bundle call's calldata, it recognizes only `finalizeDeposit` calls and returns `false`
  for anything else, so the manager can skip non-recoverable calls in a mixed bundle. Returning `false`
  (rather than reverting) is what keeps an unrecognized call from failing the whole refund — but a
  _recognized_ call can still revert: on malformed `finalizeDeposit` payload (the `abi.decode` throws) or
  if the downstream `bridgeRecoverFailedTransfer` fails. Such a revert takes the entire `claimRefund`
  with it; see {protocol-docs/atomicity/recovery.md#the-walk-is-all-or-nothing-not-per-call-isolated}.
- For a recognized burn it calls `IL2AssetHandler.bridgeRecoverFailedTransfer(destChainId, assetId,
mintData)` on the asset handler registered for the asset (`assetHandlerAddress[assetId]` — the same
  lookup the burn used; the NTV for standard tokens, a custom handler otherwise), forwarding the
  bundle's mint data verbatim; the handler refunds the data's `originalCaller` (the source depositor)
  regardless of the intended `remoteReceiver`, reversing the `bridgeBurn` performed at send time by
  `initiateIndirectCall`. `_chainId` must be the burn-time destination chain so the accounting reverses
  correctly. Two caveats: every calldata format the router has ever produced must stay recognized
  forever (see the `IMPORTANT` note in `recoverAtomicCall` and
  {protocol-docs/atomicity/security.md#known-issues-to-be-fixed-in-this-release}), and overwriting a
  registered handler misroutes in-flight recoveries
  ({protocol-docs/atomicity/security.md#known-issues-and-accepted-limitations}).
- Recovery to L1 is rejected (`RecoverToL1NotSupported`), see below.

## Security notes

- **L2 -> L1 withdrawals are never revertable.** The `InteropCenter` rejects L1-destined atomic bundles at
  send time, and both `L2AssetRouter.recoverAtomicCall` and
  `L2AssetTracker.assertRecoveryIsAccountingNeutral` assert `destChainId != L1_CHAIN_ID`. The reason is
  accounting: `totalWithdrawalsToL1` must stay append-only for a future settlement-layer migration, where a
  revertable withdrawal would corrupt the migrated balance.
- **Message forgery**: finalization is only reachable through the interop handler with a proven message,
  the sender must be the counterpart asset router, the payload selector is pinned to `finalizeDeposit`, and
  the sender chain ID must equal the payload's source chain ID.
- **Forged bridged tokens**: on L1, an inbound transfer of an L1-native asset exceeding the outstanding
  `bridgedOut` amount is blocked rather than recorded.
- **Reentrancy/ordering**: chain-balance bookkeeping is always updated before funds are released, so a
  malicious token or ETH recipient cannot overwrite the transient values from `L1Nullifier`.
- **Malicious source chains**: mint data comes from the (potentially malicious) source chain; handlers must
  treat it as "chain X claims asset Y should be minted with data Z" and validate accordingly.

## Legacy compatibility

- The legacy **withdrawal** path is removed on this branch: withdrawals are interop bundles only (see
  [Finalization (destination side)](#finalization-destination-side)). Numerous
  `__DEPRECATED_*` storage slots remain across `L1AssetRouter`, `L2AssetRouter`, `L1Nullifier`,
  `L2NativeTokenVault`, `L1NativeTokenVault` and `L2AssetTracker` solely to preserve the upgradeable
  storage layouts of already-deployed proxies; they must not be reused.
  `L1NativeTokenVault.__DEPRECATED_l1AssetTracker` is still read to locate legacy accounting while
  populating `bridgedOut`. `L1Nullifier.__DEPRECATED_l2BridgeAddress` and
  `L1Nullifier.__DEPRECATED_chainBalance` remain declarations with generated compatibility getters;
  production withdrawal authentication and accounting no longer use them.
- Legacy bridged tokens on L2 may predate the NTV: `BridgedStandardERC20.onlyNTV` lazily migrates them by
  setting `nativeTokenVault` to `L2_NATIVE_TOKEN_VAULT_ADDR` and deriving the asset ID on first use.
  `addLegacyTokenToBridgedTokensList` backfills such tokens into the vault's `bridgedTokens` enumeration,
  and `L2AssetTracker.registerLegacyToken` backfills their pre-v31 supply snapshot.
- `L2NativeTokenVault.l2TokenAddress(l1Token)` is the legacy getter mapping an L1 token to its L2
  counterpart; the L1-origin CREATE2 salt (plain L1 address) keeps legacy token addresses stable.
- `updateL2` on `L2AssetRouter`/`L2NativeTokenVault` resets the owner to the aliased L1 governance if it
  differs (pre-v31 ZKsync OS testnets ran with a temporary multisig owner).

## Bridged token contracts

- `BridgedStandardERC20`: beacon-proxied ERC20 (with permit) minted/burned only by the NTV. It stores
  which of `name`/`symbol`/`decimals` the origin token actually implemented and reverts on the missing
  getters, mimicking the origin token. `reinitializeToken` lets the beacon owner update metadata, one
  version step at a time so reinitialization can never be accidentally disabled. No custom token logic
  (e.g. rebasing) is supported.
- `L2WrappedBaseToken`: see "Base-token handling" above.

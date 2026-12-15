# v0.34.2 — Era Airbender v3 verifier patch

Era's Airbender proofs move from the PLONK SNARK wrapper to Airbender v3: zksync-airbender v0.7.0-rc.1's L1
GKR/WHIR verifier behind `EraAirbenderV3Verifier` (`docs/era-airbender-v3-verifier.md`). This patch gives the Era CTM a
multi-proof verifier for the v3 proof layout as v0.34.2 and moves each chain to it. The Boojum side is unchanged, and
nothing else changes: no facets, no validators, no L2 upgrade transaction, no base-system hashes, no chain-creation
params.

The adapter also accepts aggregated v3 proofs (the doc's "Aggregated proofs"). This upgrade only makes that path
available: the plan is to keep sending one proof per batch.

| Environment                | Status                                                      |
| -------------------------- | ----------------------------------------------------------- |
| stage (Sepolia, chain 499) | Executed 2026-12-14 as one Emergency Upgrade Board proposal |
| mainnet (chain 324)        | Generated before ZIP-20; not deployed                       |

- stage: `output/stage/` is generate run [48861964983](https://github.com/matter-labs/era-contracts/actions/runs/48861964983)
  (Sepolia block 12317737), deployed by run [48869778269](https://github.com/matter-labs/era-contracts/actions/runs/48869778269);
  `DefaultUpgrade`'s Etherscan verification came from the verify-only run
  [49260756700](https://github.com/matter-labs/era-contracts/actions/runs/49260756700). Governance executed at Sepolia
  block 12336551. Chain 499 was upgraded the same day by its operator through the multisig validator (block 12337878)
  and has been proven with v3 proofs since.
- mainnet: `output/mainnet/` is generate run [49595817822](https://github.com/matter-labs/era-contracts/actions/runs/49595817822)
  (block 26637102, on `f4e98d48f7`), with ZIP-20's stages 1 and 2 sent on the fork. To be regenerated once ZIP-20 has
  executed.

Generated at `45d6af73b6`, on #2760's `7d9e2dd77d`, whose contracts are what #2760 merged as `95c168fb1`: the verifier with the chain
hashes of `eravm-airbender-verifier-v31.7.0-alpha.3`, the aggregated chain hashes of an aggregator that isn't released
yet, and the genesis with the Airbender key.

## What changes

- **Deployments**, through CREATE2 with the env's salt:
  - `GkrWhirVerifierSetupData`: the vendored setup data contract (`contracts/vendor/airbender-v3/setup.json`'s init
    code);
  - `EraAirbenderV3Verifier`, the adapter. Its constructor deploys `GkrWhirVerifier` from the vendored creation code
    (CREATE2, salt 0) with itself as the registry;
  - `EraMultiProofTestnetVerifier` over the FFLONK verifier and the adapter;
  - `DefaultUpgrade`.
- **Reused:** the FFLONK verifier named in `<env>.toml` (`boojum_verifier`). The genesis FFLONK key `0x1249034b…` is the
  one v0.34.1 deployed, so stage reuses v0.34.1's `EraVerifierFflonk`.
- **Governance and per chain:** as v0.34.1. Stage 0 pauses migrations. Stage 1 pauses them again, then calls
  `CTM.createNewPatchUpgrade(v0.34.1, no deadline, v0.34.2, verifier, DefaultUpgrade)`. Stage 2 unpauses. Each chain
  then gets its ServerNotifier timestamp and `upgradeChainFromVersion(diamond, v0.34.1, cut)` from `protocol_ops chain`
  bundles.
- **Keys:** `verificationKeyHash()` and `verificationKeyHash(0)` stay the FFLONK key. `verificationKeyHash(2)` becomes
  the adapter's `0x17193836…`, the keccak of `GkrWhirVerifier`'s creation-code hash, the setup runtime hash, the final
  PC, the three accepted chain hashes and the three aggregated ones (was the PLONK key `0x010341d9…`).

## The proof

- v0.34.1, type 4: `[4, Boojum 24 words, Airbender PLONK 44 words]`, checked in one `proveBatches`.
- v0.34.2, type 10: `[10, Boojum 24 words, Airbender public input]`. The Airbender proof goes first, as raw calldata
  (no selector) to the adapter's `GKR_WHIR_VERIFIER()`, from any sender. `GkrWhirVerifier` verifies it and reports it
  to the adapter's `markVerified`, which records the public input if the proof's chain hash is one of Era's.
  `proveBatches` then checks the record. Records aren't tied to a chain: a record proves the batch transition whose
  commitments hash to it. Verification costs a few million gas and the proof is about 109 KB of calldata.

A chain's verifier changes at `upgradeChainFromVersion`: every proof sent before it must be type 4, every proof after it
type 10. A v3 proof can be recorded as soon as the deployments are on chain; until stage 1 names the new verifier, the
`GkrWhirVerifier` address comes from the output's `gkr_whir_verifier_addr`.

## Executing it (stage)

Follows `AGENTS.md`, "Executing Stage and Testnet Upgrades".

1. **Prerequisites.**
   - The contracts commit: #2760 as merged. Records are keyed by the public input alone, in place of #2764's
     per-chain records.
   - The server release for v0.34.2 sends v3 proofs: the raw proof to `GKR_WHIR_VERIFIER()`, then type-10
     `proveBatches` on the usual path (the multisig validator on stage). The Airbender prover's key is `0x17193836…`:
     it covers the aggregated chain hashes even when nothing is aggregated, so the prover must compute its key over
     both sets, or the node hands it no batch. The proof transaction's 109 KB of calldata alone needs about 7.0M gas on
     Sepolia (its calldata floor), more than a calculated estimate gives: stage's node sends with a fixed 11M limit.
   - **Switch-over, agreed with the server owners:** pause sealing until every committed batch is proven under
     v0.34.1, then set the timestamp and upgrade; or record v3 proofs for every committed, unproven batch before the
     upgrade, for the node to prove after it.
   - **Fallback:** if v3 proving fails after the upgrade, the ChainAdmin's owner announces it with
     `ServerNotifier.notifyProofSystemStatus(chain, (false, true))`, then disables Airbender
     (`setProofSystemStatus(Airbender, false)`), both through the ChainAdmin; after that only the Boojum part of a
     type-10 proof is checked. Check that the server handles the announcement and can send such proofs.
2. **Deploy** the bundle with `deploy-ecosystem-upgrade.yaml`. `verify_chain` must pass. Etherscan:
   - the adapter, the verifier and `DefaultUpgrade` from the bundle's verification commands;
   - `GkrWhirVerifier` by hand: standard JSON input from zksync-airbender `b18faac88` (`src/GkrWhirVerifier.sol`),
     solc 0.8.38, EVM osaka, via-IR, optimizer with 1 run, `bytecode_hash = none`, no CBOR metadata, constructor args
     (adapter, setup data, setup runtime hash, final PC);
   - the setup data contract is raw init code with no source and can't be verified; `verify_chain` checks its runtime
     hash.
3. **Governance:** `output/stage/EXECUTE.md` (`approveHash` on each Board member Safe, then `executeEmergencyUpgrade`),
   in one sitting once step 1 holds. Then require `CTM.protocolVersion() = 146028888066`,
   `protocolVersionVerifier(146028888066)` = the output's `verifier`, `upgradeCutHash(146028888065)` =
   `upgrade_cut_hash`, and migrations unpaused.
4. **Timestamp**, only at the agreed switch-over, sent by the ChainAdmin's owner, from the bundle
   `protocol_ops chain set-upgrade-timestamp --env stage --chain-id 499 --new-protocol-version 146028888066 --upgrade-timestamp 1 --l1-rpc-url <rpc> --out <dir>`
   writes. Once it passes, the node can upgrade the chain itself: `0x62F9…C89F3` holds `UPGRADER_ROLE` for chain 499
   on the multisig validator, which holds it on the timelock.
5. **The chain upgrade**, if the node hasn't sent it: the ChainAdmin's owner sends the bundle
   `protocol_ops chain upgrade --env stage --chain-id 499 --l1-rpc-url <rpc> --out <dir>` writes.
6. **Afterwards:** chain 499 is on v0.34.2 with the new verifier, both proof systems required, and batches keep being
   committed, proven with v3 proofs and executed.

## Files

- `stage.toml`: versions and the testnet flag (checked against the CTM), salt, chain ids, the reused FFLONK verifier,
  and the committed v0.34.0 output whose creation params the script checks against the CTM's hashes.
- `mainnet.toml`: the same for mainnet, plus ZIP-20's output (chain 324's first hop) and the Board proposal's salt.
- `output/<env>/`: the generate run's outputs, committed after each run. For mainnet also `[emergency_proposal]`,
  `[chain_upgrades.324]` and `sim-inputs/chain-324-txs.json`.
- `rehearse.sh`: the checks behind `upgrade.toml`'s `verify_fork` and `verify_chain`; its header lists them and how to
  run it alone.

## Not covered by the checks

- An Era batch proven with v3: the checks predate the first EraVM v3 proof. Upstream's fixture proof is verified by
  the deployed `GkrWhirVerifier` and rejected by the adapter for its chain hash, which isn't Era's; the record path is
  shown by sending `markVerified` as `GkrWhirVerifier`.
- Gas on Sepolia: CI's Anvil (Foundry 1.5.1) prices Sepolia as Prague. Sepolia's 2026-10 fork made contract creation
  dearer and stopped enforcing EIP-7825's 16,777,216 cap, so there the setup data contract and the adapter need about
  26.4M and 35.7M gas (estimated on 2026-12-11). `protocol_ops` sizes each transaction from a live estimate, below the
  200M block limit. The rehearsal's per-transaction cap check holds only where the old pricing and the cap still apply.
- An aggregated proof. The aggregator isn't released, so no proof of it exists: the aggregated path is shown the same
  way, with `markVerified` sent as `GkrWhirVerifier` and `recordAggregatedBatches` from anyone. If the released
  aggregator's chain hashes differ from the adapter's, using it needs a new adapter and another patch.
- Node and prover behaviour: the two transactions, the switch-over, the fallback.
- stage's Board path: `rehearse.sh` sends stage's stages as the PUH. Mainnet's goes through the Board, signed with
  approved hashes.
- Mainnet's node and provers through the two hops, and a proof of the first v34 batch, whose predecessor has no
  Airbender commitment.

## testnet3

testnet3 (still on v0.34.0) can go straight to v0.34.2: a `testnet3.toml` with `old_protocol_version` v0.34.0 and
`boojum_verifier` = the FFLONK verifier v0.34.1 deployed there. It takes the PUH's normal path (no `EXECUTE.md`), and
its bare pause and unpause stages repeat v0.34.1's proposal ids, so check that they are unused first.

## Mainnet

In order: ZIP-20 (v0.34.1's L1 part: the Era CTM from v0.33.0 to v0.34.1, and its ServerNotifier upgrade), then this
patch as one Emergency Upgrade Board proposal, then chain 324 from v0.33.0 to v0.34.1 to v0.34.2. The CTM's other
chains can take v0.34.2 later.

`mainnet.toml` differs from stage's input by:

- `testnet_verifier = false`: the verifier is `EraMultiProofVerifier`.
- `previous_upgrade_toml`: ZIP-20's output. Chain 324 takes its cut first; the script checks that the cut is the
  CTM's, leads to v0.34.1 and adds `disabledProofSystems()`. 324 gets `[chain_upgrades.324]` and
  `sim-inputs/chain-324-txs.json`.
- `emergency_salt`: the three stages as one proposal for the two-group Board (the Security Council, 6 of its 8 member
  Safes, and the ZK Foundation Safe), in `[emergency_proposal]`. `[execution]` covers stage's Board only, so no
  governance `EXECUTE.md` is generated for mainnet.

`test_upgrade_chain_era` is hop 2: on a fork it succeeds only after hop 1 and its drain.

### The Board proposal

`[emergency_proposal]` holds the calls, salt and `proposal_id`, the `executor` (the PUH's Board), both EIP-712 digests,
the signature encodings, and for each signer Safe its threshold and `safe_message_hash`, read on chain. The owners sign
that hash: the Safe message is the raw 32-byte digest, not text.

Before the first signature: ZIP-20's stage 2 is done (`PUH.upgradeState(<its id>)` = 6), `verify_chain` passes at the
tip with nothing skipped, `PUH.emergencyUpgradeBoard()` = `executor`, and `PUH.upgradeState(proposal_id)` = 0.
Executing the proposal unfreezes every chain and unpauses the bridges and migrations, so nothing may be paused on
purpose then.

Then anyone sends `Board.executeEmergencyUpgrade(calls, salt, scSigs, zkfSigs)`. Afterwards: `CTM.protocolVersion()` =
146028888066, `protocolVersionVerifier(146028888066)` = the output's `verifier`, and chain 324 is still on v0.33.0.
Tell the operators of the CTM's other chains.

### Chain 324

Its ChainAdmin (`target` in `[chain_upgrades.324]`, also the CTM's admin) is owned by a Safe (`sender`). Hop 1 reverts
until every committed batch is executed, and 324's execution delay is 24 h. `ServerNotifier.setUpgradeTimestamp` keys
by the chain's current version, so v0.34.2's timestamp can only be set after hop 1, and reverts after hop 2.

`[chain_upgrades.324]`, each a `ChainAdmin.multicall` from the Safe:

- `guarded_v0_34_2_timestamp` (tag `timestamp`):
  `[diamond.disabledProofSystems(), ServerNotifier.setUpgradeTimestamp(324, 1)]`. The getter reverts with "F" on
  v0.33.0, so it can be signed in advance;
- `boojum_only_fallback_notify` and `boojum_only_fallback_disable` (tag `boojum-only`):
  `notifyProofSystemStatus(324, (false, true))`, then `setProofSystemStatus(Airbender, false)`;
- `airbender_reenable_notify` and `airbender_reenable` (tag `airbender-reenable`): the way back.

One runbook per tag, run from `protocol-ops/`, where `<dir>` is
`../l1-contracts/upgrade-envs/v0.34.2-era/output/mainnet/chain-upgrades/324`:

```
protocol_ops dev execution-runbook --env mainnet \
  --input ../l1-contracts/upgrade-envs/v0.34.2-era/output/mainnet/sim-inputs/chain-324-txs.json \
  --exclude-tag boojum-only --exclude-tag airbender-reenable --out <dir>/timestamp-v0.34.2/EXECUTE.md
```

and likewise for `boojum-only` and `airbender-reenable`.

1. **Prepare.** Check that:
   - ZIP-20's `server_notifier_upgrade` went out from the same Safe: the ServerNotifier's implementation is ZIP-20's
     `server_notifier_implementation_addr`. The fallbacks need it;
   - the multisig validator holds `UPGRADER_ROLE` for 324 on the ValidatorTimelock, and 324's commit and prove
     transactions go through it;
   - the ValidatorTimelock's `getExecutionDelay(diamond)` ≤ 86400. **Stop** if higher;
   - the server release for v0.34.2 is live.

   Read the Safe's nonce N; nothing else goes out from the Safe until the end. Sign in one round:
   - at N, v0.34.1's timestamp T1: both calls of the bundle
     `protocol_ops chain set-upgrade-timestamp --env mainnet --chain-id 324 --new-protocol-version 146028888065 --upgrade-timestamp <T1> --l1-rpc-url <rpc> --out <dir>/timestamp-v0.34.1`
     writes, as one batch;
   - at N+1, `guarded_v0_34_2_timestamp` with `safeTxGas = baseGas = gasPrice = 0`, so that a revert leaves the nonce
     and signatures valid;
   - at N, a cancel, used only if T1 must not happen.

   Don't sign the fallbacks in advance: once signed, anyone could send them. Choose T1 so that T1 + 24 h falls in
   working hours.

2. **v0.34.1's timestamp** (N), before T1. Check `UpgradeTimestampUpdated(324, 141733920768, T1)`.
3. **Hop 1:** the node sends it through the multisig validator once every committed batch is executed, about 24 h
   after T1. If it hasn't within 2 h of that, the Safe sends the bundle
   `protocol_ops chain upgrade --env mainnet --chain-id 324 --l1-rpc-url <rpc> --out <dir>/hop1` writes, at N+1; then
   re-sign the guarded timestamp at N+2.
4. **v0.34.2's timestamp**, right after hop 1: anyone sends the signed `guarded_v0_34_2_timestamp`. Check that the event
   and the ServerNotifier's mapping are keyed 146028888065 with timestamp 1; **stop** otherwise. If the chain gets past
   v0.34.1 without it, cancel its nonce: left signed, it would set the timestamp of the next upgrade from v0.34.2.
5. **Hop 2:** the node sends it. If it doesn't, the Safe sends the bundle `protocol_ops chain upgrade` writes with
   `--out <dir>/hop2`, but only once no committed batch still needs a type-4 proof.
6. **Afterwards:** v0.34.2 with the new verifier, `disabledProofSystems()` = (false, false), and one `MarkedVerified`
   per proven batch. After 24 h: the first batch after hop 2 is executed, `getL2SystemContractsUpgradeTxHash()` = 0,
   and batches keep being executed.

**Boojum-only fallback.** If no type-10 `proveBatches` succeeds within 6 h of hop 2, or a `markVerified` or
`proveBatches` reverts, the Safe sends `boojum_only_fallback_notify`, then `boojum_only_fallback_disable`, signed at
that time. Both also work between the hops. Once v3 proving works again: `airbender_reenable_notify`, then
`airbender_reenable`.

### The checks on mainnet

Until ZIP-20 executes, `upgrade.toml`'s `[pending_governance]` makes the generate and replay forks send its stages 1
and 2 as the PUH before anything else. Once it has, the table goes and a regeneration must give the same outputs. If the
fork lacks ZIP-20's ServerNotifier upgrade, the rehearsal sends it first.
`replay-bundle` skips the check of `sim-inputs/chain-324-txs.json`, which a bundle doesn't carry. `verify_chain` needs
ZIP-20's stage 1 on chain.

# v0.34.2 — Era Airbender v3 verifier patch (stage)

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

- stage: `output/stage/` is generate run [48861964983](https://github.com/matter-labs/era-contracts/actions/runs/48861964983)
  (Sepolia block 12317737), deployed by run [48869778269](https://github.com/matter-labs/era-contracts/actions/runs/48869778269);
  `DefaultUpgrade`'s Etherscan verification came from the verify-only run
  [49260756700](https://github.com/matter-labs/era-contracts/actions/runs/49260756700). Governance executed at Sepolia
  block 12336551. Chain 499 was upgraded the same day by its operator through the multisig validator (block 12337878)
  and has been proven with v3 proofs since.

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

## Executing it

Follows `AGENTS.md`, "Executing Stage and Testnet Upgrades".

1. **Prerequisites.**
   - The contracts commit: #2760 as merged. Records are keyed by the public input alone (Anton's review of #2760), in
     place of #2764's per-chain records.
   - The server and provers send v3 proofs (zksync-era-private#303): the raw proof to `GKR_WHIR_VERIFIER()`, then
     type-10 `proveBatches` on the usual path (the multisig validator on stage). The Airbender prover's key is
     `0x17193836…`: it covers the aggregated chain hashes even when nothing is aggregated, so the prover must compute
     its key over both sets, or the node hands it no batch. The proof transaction's 109 KB of calldata alone needs about 7.0M gas on Sepolia (its calldata
     floor): stage's node sends with a fixed 11M limit, but #303's calculated gas mode gives 6.9M, which Sepolia
     rejects.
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
- `output/stage/`: the generate run's outputs, committed after each run.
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
- The Board path itself; `rehearse.sh` sends the stages as the PUH.

## testnet3 and mainnet

- **testnet3** (still on v0.34.0) can go straight to v0.34.2: a `testnet3.toml` with `old_protocol_version` v0.34.0 and
  `boojum_verifier` = the FFLONK verifier v0.34.1 deployed there. It takes the PUH's normal path (no `EXECUTE.md`), and
  its bare pause and unpause stages repeat v0.34.1's proposal ids, so check that they are unused first.
- **mainnet** (planned: v0.34.1's L1 part, then this patch through the Emergency Upgrade Board, then chain 324) needs
  more than a toml. The script requires at least one chain, every one on the old version, but 324 would still be on
  v0.33.0; `protocol_ops chain upgrade` builds one hop per call, so 324 takes v0.34.1 first; and the Board runbook
  (`[execution]`) covers stage's 1-of-1 Safes only. It also needs `testnet_verifier = false` and the creation params
  from `v0.34.0-era/output/mainnet/ecosystem.toml` (v0.34.1's mainnet cut).

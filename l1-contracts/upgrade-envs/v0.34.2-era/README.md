# v0.34.2 — Era Airbender v3 verifier patch (stage)

Era's Airbender proofs move from the PLONK SNARK wrapper to Airbender v3: zksync-airbender v0.7.0-rc.1's L1
GKR/WHIR verifier behind `EraAirbenderV3Verifier` (`docs/era-airbender-v3-verifier.md`). This patch gives the Era CTM a
multi-proof verifier for the v3 proof layout as v0.34.2, upgrades the validators that submit v3 proofs, and moves each
chain to the new verifier. The Boojum side is unchanged, and so are the facets, the base-system hashes and the
chain-creation params; there is no L2 upgrade transaction.

| Environment                | Status                                                                    |
| -------------------------- | ------------------------------------------------------------------------- |
| stage (Sepolia, chain 499) | Generated, not deployed. Governance: one Emergency Upgrade Board proposal |

- stage: `output/stage/` is generate run [48620626599](https://github.com/matter-labs/era-contracts/actions/runs/48620626599)
  (Sepolia block 12310767).

Built from the unmerged #2760 (the verifier) with #2750's genesis (the Airbender key). Until those land, the generated
addresses and hashes are placeholders.

## What changes

- **Deployments**, through CREATE2 with the env's salt:
  - `GkrWhirVerifierSetupData`: the vendored setup data contract (`contracts/vendor/airbender-v3/setup.json`'s init
    code);
  - `EraAirbenderV3Verifier`, the adapter. Its constructor deploys `GkrWhirVerifier` from the vendored creation code
    (CREATE2, salt 0) with itself as the registry;
  - `EraMultiProofTestnetVerifier` over the FFLONK verifier and the adapter;
  - `DefaultUpgrade`;
  - new `ValidatorTimelock` and `PermissionlessValidator` implementations, and an `EraMultisigValidator` one if the env
    lists any (stage lists none, see below). Each takes the bridgehub.
- **Reused:** the FFLONK verifier named in `<env>.toml` (`boojum_verifier`). The genesis FFLONK key `0x1249034b…` is the
  one v0.34.1 deployed, so stage reuses v0.34.1's `EraVerifierFflonk`.
- **Governance:** stage 0 pauses migrations. Stage 1 pauses them again, upgrades the `ValidatorTimelock`, the
  `PermissionlessValidator` and each listed `EraMultisigValidator` with `ProxyAdmin.upgrade` (no initializer), then
  calls `CTM.createNewPatchUpgrade(v0.34.1, no deadline, v0.34.2, verifier, DefaultUpgrade)`. Stage 2 unpauses.
- **Per chain:** as v0.34.1. Each chain gets its ServerNotifier timestamp and
  `upgradeChainFromVersion(diamond, v0.34.1, cut)` from `protocol_ops chain` bundles.
- **Keys:** `verificationKeyHash()` and `verificationKeyHash(0)` stay the FFLONK key. `verificationKeyHash(2)` becomes
  the adapter's `0x667bac3e…`, the keccak of `GkrWhirVerifier`'s creation-code hash, the setup runtime hash, the final
  PC and the three accepted chain hashes (was the PLONK key `0x010341d9…`).

## The proof

- v0.34.1, type 4: `[4, Boojum 24 words, Airbender PLONK 44 words]`, checked in one `proveBatches`.
- v0.34.2, type 10: `[10, Boojum 24 words, Airbender public input]`. The Airbender proof goes first, in
  `ValidatorTimelock.submitAirbenderV3Proof(chain, proof)` from a `PROVER_ROLE` holder (in priority mode,
  `PermissionlessValidator.settleBatchesWithAirbenderV3Proof`). The adapter accepts submissions only from those two
  contracts, has `GkrWhirVerifier` verify the proof, and records the public input if its chain hash is one of Era's;
  `proveBatches` then checks that the input was recorded. Verification costs a few million gas and the proof is about
  109 KB of calldata.

A chain's verifier changes at `upgradeChainFromVersion`: every proof sent before it must be type 4, every proof after it
type 10.

## The validators

Stage's live `ValidatorTimelock` and `PermissionlessValidator` have no submit path, so both are upgraded. The new
implementations bring everything merged since the live ones were built:

- `ValidatorTimelock` (live implementation from v0.31.0-interopB): `submitAirbenderV3Proof`, and the per-chain execution
  delay of #2439. A chain's admin can raise its own delay (`increaseChainExecutionDelay`), the owner can set any
  chain's (`setChainExecutionDelay`), the enforced delay is the larger of the chain's and the ecosystem's, and every
  delay is capped at `MAX_EXECUTION_DELAY` (30 days). With no chain delay set, execution behaves as before. Storage: the
  chain delays take one slot of the gap. On stage the timelock also serves chains 37111, 6475 and 123, whose admins
  gain the same right.
- `PermissionlessValidator`: `settleBatchesWithAirbenderV3Proof`, and a `BRIDGE_HUB` immutable it checks the chain
  against. No storage changes.
- `EraMultisigValidator`: `submitAirbenderV3Proof`, forwarded to its timelock. Stage's (`0x7de6…3275`) is left alone:
  it runs the one-time-key variant (`4efd1f754`, `vb/evm-1908-2fa-one-time-keys`), which this base would replace. So
  stage's node must send `submitAirbenderV3Proof` to the `ValidatorTimelock`, where its prover EOAs also hold
  `PROVER_ROLE` for chain 499.

`rehearse.sh` fails if a new implementation drops a function of the live one, but it doesn't compare storage layouts:
before listing an environment's multisig validators, check both.

## Executing it

Follows `AGENTS.md`, "Executing Stage and Testnet Upgrades".

1. **Prerequisites.**
   - The contracts commit: #2760 and the genesis merged, or a commit agreed with their owners.
   - The server and provers send v3 proofs: `submitAirbenderV3Proof` to the `ValidatorTimelock` (on stage, not the
     multisig validator), then type-10 `proveBatches`; the Airbender prover's key is `0x667bac3e…`.
   - The validator changes above are reviewed: they apply to every chain behind the timelock, at stage 1, whatever the
     chain's version.
   - **Switch-over, agreed with the server owners:** pause sealing until every committed batch is proven under
     v0.34.1, then set the timestamp and upgrade; or have v3 records in place for every committed batch before the
     upgrade.
   - **Fallback:** if v3 proving fails after the upgrade, the ChainAdmin's owner can disable Airbender
     (`setProofSystemStatus(Airbender, false)`), after which only the Boojum part of a type-10 proof is checked. Check
     that the server can send such proofs.
2. **Deploy** the bundle with `deploy-ecosystem-upgrade.yaml`. `verify_chain` must pass. Etherscan:
   - the adapter, the verifier, `DefaultUpgrade` and the validator implementations from the bundle's verification
     commands;
   - `GkrWhirVerifier` by hand: standard JSON input from zksync-airbender `b18faac88` (`src/GkrWhirVerifier.sol`),
     solc 0.8.38, EVM osaka, via-IR, optimizer with 1 run, `bytecode_hash = none`, no CBOR metadata, constructor args
     (adapter, setup data, setup runtime hash, final PC);
   - the setup data contract is raw init code with no source and can't be verified; `verify_chain` checks its runtime
     hash.
3. **Governance:** `output/stage/EXECUTE.md` (`approveHash` on each Board member Safe, then `executeEmergencyUpgrade`),
   in one sitting once step 1 holds. Then require `CTM.protocolVersion() = 146028888066`,
   `protocolVersionVerifier(146028888066)` = the output's `verifier`, `upgradeCutHash(146028888065)` =
   `upgrade_cut_hash`, migrations unpaused, and the validator proxies on the output's `*_implementation_addr`.
4. **Timestamp**, only at the agreed switch-over, sent by the ChainAdmin's owner, from the bundle
   `protocol_ops chain set-upgrade-timestamp --env stage --chain-id 499 --new-protocol-version 146028888066 --upgrade-timestamp 1 --l1-rpc-url <rpc> --out <dir>`
   writes. Once it passes, the node can upgrade the chain itself: `0x62F9…C89F3` holds the timelock's `UPGRADER_ROLE`
   for chain 499.
5. **The chain upgrade**, if the node hasn't sent it: the ChainAdmin's owner sends the bundle
   `protocol_ops chain upgrade --env stage --chain-id 499 --l1-rpc-url <rpc> --out <dir>` writes.
6. **Afterwards:** chain 499 is on v0.34.2 with the new verifier, both proof systems required, and batches keep being
   committed, proven with v3 proofs and executed.

## Files

- `stage.toml`: versions and the testnet flag (checked against the CTM), salt, chain ids, the reused FFLONK verifier,
  the multisig validators to upgrade, and the committed v0.34.0 output whose creation params the script checks against
  the CTM's hashes.
- `output/stage/`: committed from the generate run.
- `rehearse.sh`: the checks behind `upgrade.toml`'s `verify_fork` and `verify_chain`; its header lists them and how to
  run it alone.

## Not covered by the checks

- An Era batch proven with v3, and so a recorded input accepted by the new verifier. No EraVM v3 proof exists yet:
  upstream's fixture proof is verified by the deployed `GkrWhirVerifier` and rejected by the adapter for its chain hash,
  which isn't Era's. A record can't be made otherwise: the adapter takes one only during its own `submitProof`.
- Gas on Sepolia: CI's Anvil (Foundry 1.5.1) prices Sepolia as Prague. Sepolia's 2026-10 fork made contract creation
  dearer and stopped enforcing EIP-7825's 16,777,216 cap, so there the setup data contract, the adapter and the
  timelock implementation need about 26.4M, 37.0M and 16.9M gas (estimated on 2026-12-10). `protocol_ops` sizes each
  transaction from a live estimate, below the 200M block limit. The rehearsal's per-transaction cap check holds only
  where the old pricing and the cap still apply.
- Node and prover behaviour: the two transactions, the switch-over, the fallback.
- The Board path itself; `rehearse.sh` sends the stages as the PUH.

## testnet3 and mainnet

- **testnet3** (still on v0.34.0) can go straight to v0.34.2: a `testnet3.toml` with `old_protocol_version` v0.34.0,
  `boojum_verifier` = the FFLONK verifier v0.34.1 deployed there, and its multisig validators after checking their
  implementations. It takes the PUH's normal path (no `EXECUTE.md`), and its bare pause and unpause stages repeat
  v0.34.1's proposal ids, so check that they are unused first.
- **mainnet**: after v0.34.1's L1 part, this patch through the Emergency Upgrade Board, then chain 324 takes both hops
  in one ChainAdmin multicall. It needs `testnet_verifier = false`, the creation params from v0.34.1's mainnet output,
  and its multisig validator (`0xdc26…539d`) checked as above.

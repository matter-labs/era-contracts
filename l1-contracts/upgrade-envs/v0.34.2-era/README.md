# v0.34.2 — Era Airbender v3 verifier patch (stage)

Era's Airbender proofs move from the PLONK SNARK wrapper to Airbender v3: zksync-airbender v0.7.0-rc.1's L1
GKR/WHIR verifier behind `EraAirbenderV3Verifier` (`docs/era-airbender-v3-verifier.md`). This patch gives the Era CTM a
multi-proof verifier for the v3 proof layout as v0.34.2 and moves each chain to it. The Boojum side is unchanged, and
nothing else changes: no facets, no L2 upgrade transaction, no base-system hashes, no chain-creation params.

| Environment                | Status                                                          |
| -------------------------- | --------------------------------------------------------------- |
| stage (Sepolia, chain 499) | Not generated. Governance: one Emergency Upgrade Board proposal |

Built from the unmerged #2760 (the verifier) with #2750's genesis (the Airbender key). Until those land, the generated
addresses and hashes are placeholders.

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
  the adapter's `0x667bac3e…`, the keccak of `GkrWhirVerifier`'s creation-code hash, the setup runtime hash, the final
  PC and the three accepted chain hashes (was the PLONK key `0x010341d9…`).

## The proof

- v0.34.1, type 4: `[4, Boojum 24 words, Airbender PLONK 44 words]`, checked in one `proveBatches`.
- v0.34.2, type 10: `[10, Boojum 24 words, Airbender public input]`. The Airbender proof is verified beforehand, in a
  transaction to `GkrWhirVerifier`, which records the public input in the adapter (`markVerified`) if its chain hash is
  one of Era's. `proveBatches` then checks that the input was recorded. Verification costs a few million gas and its
  calldata is about 109 KB.

A chain's verifier changes at `upgradeChainFromVersion`: every proof sent before it must be type 4, every proof after it
type 10.

## Executing it

Follows `AGENTS.md`, "Executing Stage and Testnet Upgrades".

1. **Prerequisites.**
   - The contracts commit: #2760 and the genesis merged, or a commit agreed with their owners.
   - The server and provers send v3 proofs: the `GkrWhirVerifier` transaction, then type-10 `proveBatches`; the
     Airbender prover's key is `0x667bac3e…`.
   - **Switch-over, agreed with the server owners:** pause sealing until every committed batch is proven under
     v0.34.1, then set the timestamp and upgrade; or have v3 records in place for every committed batch before the
     upgrade.
   - **Fallback:** if v3 proving fails after the upgrade, the ChainAdmin's owner can disable Airbender
     (`setProofSystemStatus(Airbender, false)`), after which only the Boojum part of a type-10 proof is checked. Check
     that the server can send such proofs.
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
4. **Timestamp**, sent by the ChainAdmin's owner, from the bundle
   `protocol_ops chain set-upgrade-timestamp --env stage --chain-id 499 --new-protocol-version 146028888066 --upgrade-timestamp 1 --l1-rpc-url <rpc> --out <dir>`
   writes.
5. **The chain upgrade**, at the agreed switch-over: the ChainAdmin's owner sends the bundle
   `protocol_ops chain upgrade --env stage --chain-id 499 --l1-rpc-url <rpc> --out <dir>` writes. Stage has no server
   path (see v0.34.1's README).
6. **Afterwards:** chain 499 is on v0.34.2 with the new verifier, both proof systems required, and batches keep being
   committed, proven with v3 proofs and executed.

## Files

- `stage.toml`: versions and the testnet flag (checked against the CTM), salt, chain ids, the reused FFLONK verifier,
  and the committed v0.34.0 output whose creation params the script checks against the CTM's hashes.
- `output/stage/`: committed from the generate run.
- `rehearse.sh`: the checks behind `upgrade.toml`'s `verify_fork` and `verify_chain`; its header says what it checks and
  how to run it alone. Beyond v0.34.1's, it checks the vendored artifacts against protocol-ops' pins,
  `GkrWhirVerifier`'s code and immutables, upstream's fixture proof against the deployed `GkrWhirVerifier`, the record
  path through the new verifier, and the Airbender fallback.

## Not covered by the checks

- An Era batch proven with v3. The fixture proof is verified by the deployed `GkrWhirVerifier` and rejected by the
  adapter for its chain hash, which isn't Era's; the record path is shown by sending `markVerified` as
  `GkrWhirVerifier`.
- Gas on Sepolia: the rehearsal's Anvil has no block gas limit. Each deployer transaction is checked against EIP-7825's
  16,777,216 cap.
- Node and prover behaviour: the two transactions, the switch-over, the fallback.
- The Board path itself; `rehearse.sh` sends the stages as the PUH.

## testnet3 and mainnet

- **testnet3** (still on v0.34.0) can go straight to v0.34.2: a `testnet3.toml` with `old_protocol_version` v0.34.0 and
  `boojum_verifier` = the FFLONK verifier v0.34.1 deployed there. It takes the PUH's normal path (no `EXECUTE.md`), and
  its bare pause and unpause stages repeat v0.34.1's proposal ids, so check that they are unused first.
- **mainnet**: after v0.34.1's L1 part, this patch through the Emergency Upgrade Board, then chain 324 takes both hops
  in one ChainAdmin multicall. It needs `testnet_verifier = false` and the creation params from v0.34.1's mainnet
  output.

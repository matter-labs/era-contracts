# Multi-proof verification

For ZKsync OS chains, `getProofMode()` on the chain diamond reports the accepted real proof type:

| Verifier                | ZiSK disable mask | Accepted real proof                      |
| ----------------------- | ----------------- | ---------------------------------------- |
| Airbender-only verifier | 0 or 4            | Type 2: Airbender                        |
| Multi-proof verifier    | 0                 | Type 7: Airbender, Airbender v3 and ZiSK |
| Multi-proof verifier    | 4                 | Type 6: Airbender and Airbender v3       |

A multi-proof verifier rejects type 7 when ZiSK is disabled and type 6 when ZiSK is enabled. A submitted ZiSK component is never silently ignored. Airbender and Airbender v3 are mandatory in both modes. Airbender v3 has no `ProofSystem` identifier, so no chain admin call can disable it; only a protocol upgrade to a verifier without it can. The disable mask alone does not identify the deployed verifier; clients should use `getProofMode()` to select their encoding.

The envelope is `[type, 0, N, airbender (N words), zisk (69 words, type 7 only), airbender v3 (the rest)]`. The Airbender v3 section runs to the end of the proof, so no submitted word goes unchecked. It carries the statement a direct `GkrWhirVerifier` call recorded beforehand, not the proof ({docs/airbender-v3-verifier.md}).

The chain admin toggles one system through `setProofSystemStatus(ProofSystem proofSystem, bool enabled)`. The shared enum identifies `Boojum = 0`, `Airbender = 1`, and `Zisk = 2`; these are system identifiers, not mask bits or proof-envelope types. Only `ProofSystem.Zisk` is writable on ZKsync OS. Boojum and Airbender are rejected, and out-of-range enum values fail ABI decoding. Mask bits are derived as `1 << uint8(proofSystem)`, preserving Boojum (`1`), Airbender (`2`), and ZiSK (`4`). Enum ordinals define the stored bit positions and must not be reordered; new systems must be appended. The diamond emits `NewDisabledProofSystems(oldMask, newMask)` on each successful setter call, including calls that retain the current value. The change takes effect immediately, including for already committed, unproved batches. Proof submitters must refresh the mode after a switch and rebuild the envelope; stale proof formats revert.

`disabledProofSystems()` returns `DisabledProofSystems { bool boojum; bool airbender; bool zisk; }`, exposing the stored disable bits by name. A false flag does not establish that the deployed verifier supports that prover; use `getProofMode()` for the accepted proof format. The underlying storage and `NewDisabledProofSystems` event remain bitmasks.

The setter still has the ABI selector of `setProofSystemStatus(uint8,bool)`, but its argument is now the enum ordinal: callers must replace the old ZiSK mask argument `4` with `ProofSystem.Zisk` (`2`). The getter keeps its selector but now returns three boolean words instead of one mask word. Regenerate client bindings and update verifier callers together when adopting this API.

Proof mode is read from the chain at verification time, so chains sharing a verifier remain independent. The executor calls `verify`, which uses the calling diamond's mask. The testnet wrapper forwards the original diamond address through `verifyForChain`; this explicit-context helper is for verification composition and does not settle batches or modify chain state. Its real-proof path follows the same mode. Empty and type-3 mock proofs remain explicit testnet bypasses and are not advertised by `getProofMode()`.

Platform clients can query the getter initially and refresh it after `NewDisabledProofSystems` or a verifier/protocol upgrade. The server must compose a standalone type-2 Airbender proof for an Airbender-only verifier, and for a multi-proof verifier a type-6 or type-7 envelope, as the chain's ZiSK bit selects.

## Rollout

Every CTM deploy and upgrade installs the multi-proof verifier, and every chain takes it from the CTM when it is created or upgraded. Whether a chain proves with ZiSK is the chain's own choice.

The disable bit is zero on a new diamond, so the contracts start every chain with ZiSK enabled. The tooling makes ZiSK opt-in instead. `RegisterZKChain` disables it right after creating a chain, and `AdminFunctions.upgradeChainFromCTM` disables it in the same multicall as the cut that takes a chain into v34, the one that installs `setProofSystemStatus`. A chain several versions behind takes the stored cuts one at a time, so only its step into v34 disables ZiSK. Upgrades that start at v34 or later leave the bit alone. `protocol-ops chain init --enable-zisk` and `protocol-ops chain upgrade --enable-zisk` skip the disable. A chain created or upgraded without this tooling starts with ZiSK enabled. So does the diamond created for a chain on a settlement layer it migrates to, because the migration data does not carry the bit.

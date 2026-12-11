# Multi-proof verification

For ZKsync OS chains, `getProofMode()` on the chain diamond reports the accepted real proof type:

| Verifier             | Disable mask           | `airbenderV2Optional` | Accepted real proof                                  |
| -------------------- | ---------------------- | --------------------- | ---------------------------------------------------- |
| Multi-proof verifier | 0                      | either                | Type 7: Airbender, Airbender v3 and ZiSK             |
| Multi-proof verifier | 4 (ZiSK)               | either                | Type 6: Airbender and Airbender v3                   |
| Multi-proof verifier | 2 (Airbender)          | on                    | Type 9: Airbender v3 and ZiSK (type 7 also accepted) |
| Multi-proof verifier | 6 (Airbender and ZiSK) | on                    | Type 8: Airbender v3 alone (type 6 also accepted)    |
| Multi-proof verifier | 2 or 6                 | off                   | None: `getProofMode()` and every proof revert        |

From v34, `DeployCTM` registers the multi-proof verifier for every chain, so Airbender v3 is required (type 6 or 7) and an Airbender-only (type 2) proof is not accepted.

A multi-proof verifier rejects type 7 when ZiSK is disabled and type 6 when ZiSK is enabled. A submitted ZiSK component is never silently ignored. Airbender v3 is mandatory in every mode, and Airbender (v2) in every mode unless the chain opted out of it (see [Opting out of Airbender v2](#opting-out-of-airbender-v2)). Airbender v3 has no `ProofSystem` identifier, so no chain admin call can disable it; only a protocol upgrade to a verifier without it can. The disable mask alone does not identify the deployed verifier; clients should use `getProofMode()` to select their encoding.

The envelope is `[type, 0, N, airbender (N words), zisk (69 words, type 7 only), airbender v3 (the rest)]`. Types 8 and 9 have no Airbender section, so they drop the `N` word too: `[type, 0, zisk (69 words, type 9 only), airbender v3 (the rest)]`. The second word is the carried-hash slot of every ZKsync OS envelope, reserved and zero. The Airbender v3 section runs to the end of the proof, so no submitted word goes unchecked. It carries the public input a direct `GkrWhirVerifier` call recorded beforehand, not the proof ({docs/airbender-v3-verifier.md}).

The chain admin toggles one system through `setProofSystemStatus(ProofSystem proofSystem, bool enabled)`. The shared enum identifies `Boojum = 0`, `Airbender = 1`, and `Zisk = 2`; these are system identifiers, not mask bits or proof-envelope types. `ProofSystem.Zisk` and `ProofSystem.Airbender` are writable on ZKsync OS. Boojum is rejected, and out-of-range enum values fail ABI decoding. Disabling Airbender takes a verifier that allows it (see [Opting out of Airbender v2](#opting-out-of-airbender-v2)). Mask bits are derived as `1 << uint8(proofSystem)`, preserving Boojum (`1`), Airbender (`2`), and ZiSK (`4`). Enum ordinals define the stored bit positions and must not be reordered; new systems must be appended. The diamond emits `NewDisabledProofSystems(oldMask, newMask)` on each successful setter call, including calls that retain the current value. The change takes effect immediately, including for already committed, unproved batches. Proof submitters must refresh the mode after a switch and rebuild the envelope; stale proof formats revert.

`disabledProofSystems()` returns `DisabledProofSystems { bool boojum; bool airbender; bool zisk; }`, exposing the stored disable bits by name. A false flag does not establish that the deployed verifier supports that prover; use `getProofMode()` for the accepted proof format. The underlying storage and `NewDisabledProofSystems` event remain bitmasks.

The setter still has the ABI selector of `setProofSystemStatus(uint8,bool)`, but its argument is now the enum ordinal: callers must replace the old ZiSK mask argument `4` with `ProofSystem.Zisk` (`2`). The getter keeps its selector but now returns three boolean words instead of one mask word. Regenerate client bindings and update verifier callers together when adopting this API.

Proof mode is read from the chain at verification time, so chains sharing a verifier remain independent. The executor calls `verify`, which uses the calling diamond's mask. The testnet wrapper forwards the original diamond address through `verifyForChain`; this explicit-context helper is for verification composition and does not settle batches or modify chain state. Its real-proof path follows the same mode. Empty and type-3 mock proofs remain explicit testnet bypasses and are not advertised by `getProofMode()`.

Platform clients can query the getter initially and refresh it after `NewDisabledProofSystems`, `AirbenderV2OptionalSet` on the chain's multi-proof verifier, or a verifier/protocol upgrade. The server must compose the envelope `getProofMode()` reports, or for a chain that opted out of Airbender v2 the full type 6 or 7.

## Opting out of Airbender v2

`ProofSystem.Airbender` and `DisabledProofSystems.airbender` are Airbender v2, the proof `AIRBENDER_VERIFIER` checks. Airbender v3 has no `ProofSystem` and is always required.

`MultiProofVerifier` has an owner, CTM governance, set at construction (`Ownable2Step`). Its sub-verifiers stay immutable; its one mutable value is `airbenderV2Optional`, which only the owner sets (`setAirbenderV2Optional`, emitting `AirbenderV2OptionalSet(old, new)`). The initial value is a constructor argument, so a verifier upgrade can carry it over; `DeployCTM` reads it from the optional `airbender_v2_optional` config key and an upgrade deploys the verifier with it off.

While `airbenderV2Optional` is on, a chain admin may opt out of Airbender v2 with `setProofSystemStatus(ProofSystem.Airbender, false)`. The setter checks every mask with the Airbender bit through the verifier's `getProofMode`, which rejects the Airbender bit while `airbenderV2Optional` is off, so the admin cannot opt out without the owner's leave. Enabling Airbender again is always allowed.

An opted-out chain proves with type 8 (ZiSK disabled) or type 9 (ZiSK enabled). It also accepts the full type of the same ZiSK mode, 6 or 7, and verifies every section of it, Airbender included, so a server can switch formats without coordinating with the chain admin.

The verifier reads `airbenderV2Optional` at every verification. If the owner turns it off again, `getProofMode()` and every proof of an opted-out chain revert with `InvalidDisabledProofSystemsMask`, and its admin can no longer toggle ZiSK, until the admin enables Airbender again; the chain then settles the full type at once, including batches committed in the meantime.

## Rollout

Every CTM deploy and upgrade installs the multi-proof verifier, and every chain takes it from the CTM when it is created or upgraded. Whether a chain proves with ZiSK is the chain's own choice.

The disable bit is zero on a new diamond, so the contracts start every chain with ZiSK enabled. The tooling makes ZiSK opt-in instead. `RegisterZKChain` disables it right after creating a chain, and `AdminFunctions.upgradeChainFromCTM` disables it in the same multicall as the cut that takes a chain into v34, the one that installs `setProofSystemStatus`. A chain several versions behind takes the stored cuts one at a time, so only its step into v34 disables ZiSK. Upgrades that start at v34 or later leave the bit alone. `protocol-ops chain init --enable-zisk` and `protocol-ops chain upgrade --enable-zisk` skip the disable. A chain created or upgraded without this tooling starts with ZiSK enabled. So does the diamond created for a chain on a settlement layer it migrates to, because the migration data does not carry the bit.

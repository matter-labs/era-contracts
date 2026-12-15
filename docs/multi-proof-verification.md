# Multi-proof verification

For ZKsync OS chains using the v34 multi-proof verifier, `getProofMode()` on the chain diamond reports the minimum required proof type.

| Disable mask           | `airbenderV2Optional` | Required proof                               | Also accepted |
| ---------------------- | --------------------- | -------------------------------------------- | ------------- |
| 0                      | either                | Type 7 (Airbender v2, Airbender v3 and ZiSK) | —             |
| 4 (ZiSK)               | either                | Type 6 (Airbender v2 and Airbender v3)       | 7             |
| 2 (Airbender)          | on                    | Type 9 (Airbender v3 and ZiSK)               | 7             |
| 6 (Airbender and ZiSK) | on                    | Type 8 (Airbender v3 alone)                  | 6, 7, 9       |
| 2 (Airbender)          | off                   | Type 7                                       | —             |
| 6 (Airbender and ZiSK) | off                   | Type 6                                       | 7             |

From v34, `DeployCTM` registers the multi-proof verifier for every chain. Airbender v3 is mandatory in every mode. It has no `ProofSystem` identifier, so only a protocol upgrade can remove that requirement. An Airbender-only (type 2) proof is rejected.

A type 7 proof remains valid across proof-mode changes, including during Priority Mode settlement. The verifier checks all three sections even if the chain has disabled one or both optional systems. Type 6 is accepted only when ZiSK is disabled. Clients should use `getProofMode()` to select their encoding.

The envelope is `[type, 0, N, airbender (N words), zisk (69 words, type 7 only), airbender v3 (the rest)]`. Types 8 and 9 have no Airbender section, so they drop the `N` word too: `[type, 0, zisk (69 words, type 9 only), airbender v3 (the rest)]`. The second word is the carried-hash slot of every ZKsync OS envelope, reserved and zero. The Airbender v3 section runs to the end of the proof, so no submitted word goes unchecked. It carries the public input a direct `GkrWhirVerifier` call recorded beforehand, not the proof ({docs/airbender-v3-verifier.md}).

The chain admin toggles one system through `setProofSystemStatus(ProofSystem proofSystem, bool enabled)`. The shared enum identifies `Boojum = 0`, `Airbender = 1`, and `Zisk = 2`; these are system identifiers, not mask bits or proof-envelope types. `ProofSystem.Zisk` and `ProofSystem.Airbender` are writable on ZKsync OS. Boojum is rejected, and out-of-range enum values fail ABI decoding. Disabling Airbender takes a verifier that allows it (see [Opting out of Airbender v2](#opting-out-of-airbender-v2)). Mask bits are derived as `1 << uint8(proofSystem)`, preserving Boojum (`1`), Airbender (`2`), and ZiSK (`4`). Enum ordinals define the stored bit positions and must not be reordered; new systems must be appended. The diamond emits `NewDisabledProofSystems(oldMask, newMask)` on each successful setter call, including calls that retain the current value. The change takes effect immediately, including for already committed, unproved batches. After a switch, submitters using a shorter proof should check whether they need to rebuild it.

`disabledProofSystems()` returns `DisabledProofSystems { bool boojum; bool airbender; bool zisk; }`, exposing the stored disable bits by name. A false flag does not establish that the deployed verifier supports that prover; use `getProofMode()` for the accepted proof format. The underlying storage and `NewDisabledProofSystems` event remain bitmasks.

The setter still has the ABI selector of `setProofSystemStatus(uint8,bool)`, but its argument is now the enum ordinal: callers must replace the old ZiSK mask argument `4` with `ProofSystem.Zisk` (`2`). The getter keeps its selector but now returns three boolean words instead of one mask word. Regenerate client bindings and update verifier callers together when adopting this API.

Proof mode is read from the chain at verification time, so chains sharing a verifier remain independent. The executor calls `verify`, which uses the calling diamond's mask. The testnet wrapper forwards the original diamond address through `verifyForChain`; this explicit-context helper is for verification composition and does not settle batches or modify chain state. Its real-proof path follows the same mode. Empty and type-3 mock proofs remain explicit testnet bypasses and are not advertised by `getProofMode()`.

Platform clients can query the getter initially and refresh it after `NewDisabledProofSystems`, `AirbenderV2OptionalSet` on the chain's multi-proof verifier, or a verifier/protocol upgrade. The server can submit the reported type or an alternative listed above.

## Opting out of Airbender v2

`ProofSystem.Airbender` and `DisabledProofSystems.airbender` are Airbender v2, the proof `AIRBENDER_VERIFIER` checks. Airbender v3 has no `ProofSystem` and is always required.

`MultiProofVerifier` has an owner, CTM governance, set at construction (`Ownable2Step`). Its sub-verifiers stay immutable; its one mutable value is `airbenderV2Optional`, which only the owner sets (`setAirbenderV2Optional`, emitting `AirbenderV2OptionalSet(old, new)`). The initial value is a constructor argument, so a verifier upgrade can carry it over; `DeployCTM` reads it from the optional `airbender_v2_optional` config key and an upgrade deploys the verifier with it off.

A chain admin can opt out with `setProofSystemStatus(ProofSystem.Airbender, false)` only if the verifier reports type 8 or 9 for the proposed mask. This excludes the single-proof verifier, which always reports type 2. Enabling Airbender again is always allowed.

If the owner turns off `airbenderV2Optional` or an upgrade installs a multi-proof verifier with it off, a stored opt-out stays in the mask but the verifier requires Airbender v2 again (type 6 or 7). The chain admin can still toggle ZiSK. The opt-out takes effect again if the owner turns the flag back on, unless the chain admin has cleared it.

## Rollout

Every CTM deploy and upgrade installs the multi-proof verifier, and every chain takes it from the CTM when it is created or upgraded. Whether a chain proves with ZiSK is the chain's own choice.

The disable bit is zero on a new diamond, so the contracts start every chain with ZiSK enabled. The tooling makes ZiSK opt-in instead. `RegisterZKChain` disables it right after creating a chain, and `AdminFunctions.upgradeChainFromCTM` disables it in the same multicall as the cut that takes a chain into v34, the one that installs `setProofSystemStatus`. A chain several versions behind takes the stored cuts one at a time, so only its step into v34 disables ZiSK. Upgrades that start at v34 or later leave the bit alone. `protocol-ops chain init --enable-zisk` and `protocol-ops chain upgrade --enable-zisk` skip the disable. A chain created or upgraded without this tooling starts with ZiSK enabled. So does the diamond created for a chain on a settlement layer it migrates to, because the migration data does not carry the bit.

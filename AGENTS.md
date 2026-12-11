# General guidelines

## Public repository

This repo is public. Keep details that exist only in private repositories out of files, commit messages and PR text: names, branches, commit SHAs, PR numbers and implementation notes. Refer to the server by protocol version.

## NEVER kill Anvil processes globally

**THIS IS AN ABSOLUTE RULE - NO EXCEPTIONS**

Never run `pkill -f anvil`, `killall anvil`, or any blanket kill command for Anvil processes. Multiple Anvil sessions may be running in parallel (e.g., interop tests, local development chains). Killing all Anvil processes can destroy other users' or sessions' work.

Instead, use the `cleanup.sh` script in the anvil-interop directory, which targets only processes on known ports.

## Gateway is softly deprecated

v33 onwards deploys no Gateway, and its ceremony tooling is gone. The settlement-layer machinery in the contracts, the scripts that stand a Gateway up in tests, the foundry Gateway suites and the anvil-interop Gateway specs (04 and 05) remain so that a future settlement layer can use chain migration; removing them is tracked in EVM-1729. Support for the legacy Era Gateway is gone. Beyond keeping those tests passing, nothing depends on the Gateway.

Unless the user explicitly asks about the Gateway:

- Don't reason about the Gateway, Gateway-settled chains or chain migration while designing, implementing or reviewing a change, and don't add Gateway cases to new tests or docs.
- Don't extend, refactor or rename Gateway code. Gateway-named identifiers in the core contracts (`migrateToGateway`, `InteropCenter.forwardTransactionOnGateway`, …) are ABI and stay as they are.
- If a change breaks an existing Gateway test, the smallest fix that keeps it passing is enough.

## Era (EraVM) does not get v34 or later

Era chains and the Era CTM receive nothing from v34 onward; they stay on their own line. Everything on
`draft/v0.34.0` and later, including the v35 registry-driven upgrade system, is for ZKsync OS only.

Unless the user explicitly asks about Era:

- Don't design, review or test a v34+ change for Era chains, the Era CTM, EraVM-only contracts or Era server
  consumers (the zksync-era server, EraVM bootloader paths).
- An Era-only consequence of a v34+ change is not a finding.

## Code style requirements

1. Avoid using magic numbers. Most constant numbers especially for system params / well known chain ids must be represented as a constant.
2. All constants should be placed in the dedicated file (e.g. `common/Config.sol` in `l1-contracts`). if you do not know where to put the constant to, please closely analyze the corresponding project. If this file can not be found, please create one.
3. Function parameters must be prefixed with `_` (e.g. `_value`, `_owner`). This convention applies to all functions across all contracts.
4. Always use `{ }` for `if` blocks — never inline the body (`if (cond) revert X();` is forbidden; write `if (cond) { revert X(); }`). The same applies to `for`/`while` bodies.
5. Declare custom errors in the dedicated error file for the component, never inside contracts or interfaces.
6. Never write doc comments (`///` natspec) for custom errors — error files contain only the `// 0x<selector>` lines maintained by the errors lint. Put any rationale at the revert site instead. When a new file with errors is added, it MUST be registered in the errors lint (`CONTRACTS_DIRECTORIES` in `l1-contracts/scripts/errors-lint.ts`) and `yarn errors-lint --fix` must be run.
7. New L2 contracts inherit `PausableUpgradeable` for the purpose of potential future use. Adding it to an existing L2 contract is a storage-layout change: inherited storage is laid out before the contract's own, so listing it ahead of a base that holds storage shifts that storage in the deployed proxy or built-in. That is why `L2InteropHandler` doesn't inherit it ({docs/interop/architecture.md#l2interophandler-storage-across-the-v31--v33-upgrade}). At the moment none of the L2 contracts actually use it as the intended flow of pausing chains is the freezing mechanism: <TODO: link to the zknation doc about freezing>. This is not a strict rule: some shared bases are used on both L1 and L2, and for ease of implementation the pausability defined there may leak into the L2 version. New L2-only contracts should avoid `whenNotPaused` and `pause` / `unpause` externals.

## ⚠️ CRITICAL SOLIDITY CODE RULES ⚠️

### NEVER USE try-catch OR staticcall

**THIS IS AN ABSOLUTE RULE - NO EXCEPTIONS**

❌ **FORBIDDEN PATTERNS:**

```solidity
// NEVER DO THIS:
try contract.someFunction() returns (address result) {
    // ...
} catch {
    return address(0);
}

// NEVER DO THIS:
(bool ok, bytes memory data) = target.staticcall(abi.encodeWithSignature("someFunction()"));
if (ok) {
    return abi.decode(data, (address));
}

// NEVER DO THIS:
address result = _tryAddress(target, "someFunction()");
```

✅ **CORRECT APPROACH:**

- If a function reverts, it means the contract is not properly initialized or the script is being called at the wrong time
- Do NOT try to "handle" or "catch" reverts - fix the root cause instead
- If you think you need try-catch or staticcall, you are solving the wrong problem
- Query protocol version, check initialization state, or restructure when the script runs

**WHY THIS RULE EXISTS:**

- try-catch and staticcall hide real errors instead of fixing them
- These patterns make debugging extremely difficult
- They mask initialization issues and timing problems
- The codebase should fail fast and clearly, not silently return defaults

**SCOPE:**

- The rule stops our own code from hiding failures of our own contracts and scripts.
- It does not forbid protocol code that probes arbitrary third-party contracts where "unsupported"
  is a valid, specified answer (for example a base token without `name()`/`symbol()` or one
  returning `bytes32`, where a typed call would make the chain impossible to create or upgrade).
- Never remove or rewrite an existing try/catch or `staticcall` in protocol contracts to satisfy
  this rule, because that changes protocol behaviour; raise it with the PR owner.
- A new use needs the owner's approval and a comment naming the "unsupported" answer it handles.

### NEVER Override Storage Slots in Tests

**THIS IS AN ABSOLUTE RULE - NO EXCEPTIONS**

❌ **FORBIDDEN PATTERNS:**

- `anvil_setStorageAt` to set contract state
- Any direct manipulation of storage slots to bypass contract logic

✅ **CORRECT APPROACH:**

- Use real contract calls and flows to achieve the desired state
- If a flow requires multiple steps (e.g., a chain migration), implement all steps properly
- If a relay transaction fails, fix the root cause instead of setting storage directly

**WHY THIS RULE EXISTS:**

- Storage slot overrides hide real bugs in the test setup
- They make tests fragile and tightly coupled to storage layout
- Real flows validate that the contracts work correctly end-to-end
- Storage layouts change between versions, silently breaking tests

### NEVER Declare ABIs Inline in TypeScript

**THIS IS AN ABSOLUTE RULE - NO EXCEPTIONS**

❌ **FORBIDDEN PATTERNS:**

```typescript
// NEVER DO THIS:
const someAbi = ["function someMethod(uint256 param) view returns (address)"];
const contract = new Contract(addr, someAbi, provider);
```

✅ **CORRECT APPROACH:**

- Always import ABIs from the centralized `contracts.ts` file (or equivalent ABI module)
- If an ABI doesn't exist yet, add it to `contracts.ts` and import it

**WHY THIS RULE EXISTS:**

- Inline ABIs are duplicated across files and easily go out of sync with actual contracts
- Centralized ABIs are easier to maintain and update when contracts change
- Import-based ABIs provide a single source of truth

### Constructors and Immutables

- ONLY contracts deployed on L1 should have immutables. Contracts on L2 are deployed within zksync os environment and so and so DO NOT SUPPORT CONSTRUCTORS ALL (and so no immutable can be set). It is important that the `*Base` contracts that the L2 contracts inherit from dont have immutables or constructors too.
- If you want to add an immutable for L1, always double check whether it is possible to deterministically obtain from other contracts.
- If there is variable that can be an immutable on L1, but we need a similar field on L2, a common pattern is to create a method in the base contract that can be inherited by both. On L2 it can be either a constant (esp if it is an L2 built-in contract address) or a storage variable that must be initialized within during the genesis. For example, look how `initL2` functions are used.

## Documentation and Comments

AI-generated code tends to over-explain: huge doc comments that restate the protocol, repeat themselves, and carry a high noise-to-signal ratio. The rules below exist to keep every piece of information described **exactly once**, in the right place.

### Single source of truth: `docs/`

- The protocol (flows, motivations, security arguments, design trade-offs) is described in markdown files under `docs/`.
- Every piece of information must be described once if possible. If the motivation for a function's behavior is already described in the protocol docs, reference it as `{docs/<path>.md}` instead of restating it.
- `{protocol-docs/<path>.md}` is the same pointer under the folder's old name and resolves to `docs/` too. Leave it as is in contract sources: rewriting a comment changes the contract's metadata hash, and so its bytecode.
- When adding a feature whose design/motivation is not yet in `docs/`, add it there — do not write it into contract comments instead.

### Doc comments (natspec)

- Contract and function doc comments consist of a `@notice` with a high-level summary plus `@param` descriptions (and `@return` where useful). That's it.
- Anything inherited from an interface **MUST** use `/// @inheritdoc` — never copy the interface docs into the implementation.
- `@dev` comments and inline comments are allowed, but they must only describe implementation or UX gotchas (things a reader of _this code_ would trip over) — never protocol motivation or behavior descriptions that belong in `docs/` or in the function's own `@notice`.

### Never re-describe a function at its call sites

A very common AI failure mode: the behavior of a new function `X` gets described not only in `X`'s own doc comment, but again in the doc comments of every function that calls `X`, and again inline right where the call happens.

- Describe what a function does **only** in its own doc comment. At call sites, rely on the reader following the call to the definition and reading the docs there.
- A call-site comment is justified only for a genuine local gotcha (e.g., ordering constraints with surrounding code, a surprising argument choice) — not for what the callee does.

### Never explain the language

Do not write comments that explain how Solidity works, or that preempt a misreading of a line that reads correctly on its own. Typical offenders: "this is a memory reference, so the write is visible to the caller", "this is a no-op when the value is already set", "note that this loop is bounded". Reviewers know the language; these comments only add bulk. Comment the protocol decision or the local gotcha, not the mechanics of the statement in front of you.

### SDKs, tests, scripts

- Test files, dev tooling, deploy scripts, and SDK code follow the same rules: point to `docs/` for protocol context instead of restating it in comments.

## Protocol Versions That Ship Out of Order (Server Side)

Sometimes an environment needs a protocol version that server `dev` already uses for something else. Example (2026-09):
stage's Era chains got v0.33.0 = compiler only (zksolc 1.5.17 + DSE bootloader, from `draft-v31`), while server `dev`
used Version33 for the undeployed force-fail/Airbender release. The procedure is written for the EraVM line: the Era
paths it names (`configs/genesis/era/`, `upgrade-envs/v0.31.0-interopB/foundry-upgrade.toml`) do not exist on the
ZKsync OS-only `draft/v0.34.0` line. Terms used below:

- **Deployment candidate:** the exact era-contracts commit going to the environment (here `draft-v31` at v0.33.0).
- **Dev integration:** the contracts commit server `dev` checks out after the change: `dev`'s current `contracts` pin
  with the deployment candidate merged in, renumbered to the next minor.

The server uses contracts in two ways: **prebuilt** bootloaders per VM in `etc/multivm_bootloaders/<vm>/`, used for
`eth_call` and fee estimation and chosen per protocol version in `core/lib/vm_executor/src/oneshot/contracts.rs`; and the
**checked-out** `contracts` submodule, used only for init (genesis, ecosystem init, CI).

- **Contracts (dev integration).** Record server `dev`'s `contracts` submodule SHA, create an era-contracts branch from
  it, merge the deployment candidate in, and renumber it to the next minor. Don't substitute a newer feature branch
  (e.g. `draft-v34-era-only`): features the server doesn't support yet make the server PR depend on unmerged server work.
  Then:
  - relabel `configs/genesis/era/latest.{json,toml}`;
  - in `l1-contracts/upgrade-envs/v0.31.0-interopB/foundry-upgrade.toml`, set `old_protocol_version` to the new genesis
    version and `[contracts].new_protocol_version` and `latest_protocol_version` to the next minor;
  - regenerate `AllContractsHashes.json` (CI), then the Era genesis from the CI Linux build artifacts with the server
    repo's `genesis_generator` (no workflow does this step), then the anvil chain states. On merge conflicts in derived
    files, regenerate them instead of picking either side.
- **Server mapping.** Define the intended protocol → VM → prebuilt mapping in code and check it in tests.
  - Add the deployment candidate's bootloaders as a new prebuilt folder built from its CI Linux artifacts (macOS zksolc
    output differs), with the source commit in the folder's `commit` file. Never change a folder older versions use.
  - Move the old meaning up one version by reviewing each gate of the old version by what it does (state keeper,
    consensus conversion, oneshot mapping, tests), not by search-and-replace: a blanket rename would also move the new
    mapping. In 2026-09: V33 → V32 VM + DSE prebuilts; force-fail/Airbender → V34.
  - Keep `latest()` equal to the dev integration's genesis version and `next()` above it.
  - Refresh the checkout line's prebuilts (e.g. `vm_force_fail`) from the dev integration's CI Linux artifacts; their
    `proved_batch` hash must equal its genesis `bootloader_hash`.
- **Prover.** `PROVER_PROTOCOL_VERSION` equals the dev integration's genesis minor (the prover e2e needs that). A prover
  proves one protocol version, so the deployment candidate's prover is never built from `dev`.
- **Server PRs** (for out-of-order releases; neither is stacked on another open server PR):
  - **Validation PR.** In zksync-era-private, create a base branch from the last validated server commit (the previous
    `era-validated/<version>` tag; a PR base must be a branch) and a candidate branch from it. Pin `contracts` to the
    deployment candidate, add any server changes it needs, and open the PR. Validate before the upgrade is activated.
    The only accepted failure is the Airbender e2e's missing-verifier failure when the candidate has no Airbender
    verifier; investigate anything else. When green, push `era-validated/<version>` at the PR head, then close the PR
    and delete both branches. The environment's prover, and its node until the dev PR is released, are cut from that
    tag.
  - **Dev PR.** Adds the new prebuilts and mapping and pins the dev integration; it must pass CI for its own pin. Cut the
    environment's node from `dev` only after it lands: before that, `dev` maps the version to its old meaning.
- **Feature lines.** Owners of feature branches (e.g. `draft-v34-era-only`) merge the dev integration into their branch
  (no force-push) and regenerate derived files. The feature becomes the checkout through its own server PR, which adds
  the server support, refreshes the prebuilts and moves the pin together.
- **Example (2026-09).** The v0.33.0 validation PR passed on a base cut from the last server commit before the
  force-fail integration; no `era-validated` tag exists yet. A later server PR that pinned `draft-v34-era-only`
  therefore depended on unmerged server support for contracts #2451 ("require both Boojum and Airbender proofs"),
  which is what the rules above avoid.
- A bootloader change needs a minor bump: patch upgrades cannot set the bootloader.

## Executing Stage and Testnet Upgrades

- **Order.** Use the exact reviewed contracts commit and its generated outputs:
  1. the deployments and factory-dependency publication, verified on chain;
  2. the ecosystem governance transactions;
  3. each chain's upgrade (and its timestamp operation where needed), once the environment runs a node and prover for
     the new version. These bundles are not committed: take them from the artifact of a
     `generate-chain-upgrade-calldata.yaml` run on that commit.

  The upgrade's own README lists its prerequisites.

- **Runbook.** Have a generated `EXECUTE.md` for each phase before sending anything, and check that it exists and matches
  the intended transactions. The generate pipeline writes it for prepare-all upgrades and for forge-script upgrades that
  configure `[execution]` in `upgrade.toml`, into its run's artifact (it is not committed); the chain commands (`chain upgrade`, `chain set-upgrade-timestamp`) write it
  into `--out`, but only warn if rendering fails. By hand:
  `protocol_ops dev execution-runbook --input <tx list or manifest> --env <env> --check-fork-url <l1-rpc>`; the fork
  must already contain the prerequisite deployments. Don't hand-assemble transactions.
- **Sending.** Send from the owning EOA in MetaMask, with the key from a restricted 1Password vault; never paste keys
  into a terminal. Before signing, check the network and that the runbook's sender still holds the authority on chain.
  Require a successful receipt before the next tx. Afterwards verify the ecosystem state (e.g. the CTM's
  `protocolVersion()`), each chain's protocol version after its upgrade, and that batches keep being produced and proven.
- **Owners** (reference values from 2026-09; check before use):
  - stage: `0xd669494442609879b209CcA8eba2BdC904D2E69D`, owner of the 12 member Safes behind the Emergency Upgrade Board
    (`approveHash` on each, then `executeEmergencyUpgrade`);
  - testnet2 (the customer ZKsync OS testnets): `0xD64e136566a9E04eb05B30184fF577F52682D182`, same emergency path;
  - testnet3 (EraVM): `0xeC6A5c568A59C0858ed6680A6862d64aA2DA8D4b`, owner of the member Safes behind the Emergency
    Upgrade Board of its ProtocolUpgradeHandler (since 2026-10, so the same emergency path) and of the ChainAdmins of
    chains 312 and 300300;
  - stage3: `0xd2d5391421f98A0086F4143D2EA0337a31Ca89E5`, through a legacy `Governance` (`scheduleTransparent` +
    `execute`);
  - chain upgrades are a ChainAdmin `multicall` from that ChainAdmin's owner.
- **Parked.** A two-person-approval executor for these governance/owner transactions, keeping keys in GitHub secrets,
  exists but is parked (era-contracts #2540, Linear EVM-1731): security vetoed GitHub-held keys for customer testnets.
  The deployer workflow (`deploy-ecosystem-upgrade.yaml`) is separate and still used.

## Testing Guidelines

All PRs that include feature work, bug fixes, or behavioral changes **MUST** follow these testing requirements.

### Test Structure

Every test **MUST** have proper structure:

- Relevant storage changes **MUST** be asserted.
- Relevant event emissions **MUST** be asserted.
- Relevant logic asserts **MUST** be in place.
- Other relevant side effects **MUST** be asserted.
- Tests **MUST** validate outcomes — not just execute calls.
- Only **relevant** effects need to be checked; there is no need to check every storage write, event emission, etc.

### Coverage Requirements

- Any feature PR **MUST** include tests for happy, unhappy, and edge-case paths.
  - Happy and unhappy path coverage should be straightforward for PR owners and reviewers to verify.
  - Edge-case testing is best effort: PR owners and reviewers should try their best to ensure good coverage, but it is acknowledged that sometimes not all edge cases can be anticipated.
- Ideally, testing should include fuzz and invariant tests where possible. Different testing approaches lead to flexibility and thorough coverage.
- Total coverage **MUST NOT** decrease after any PR.
  - In rare extraordinary cases (e.g., splitting contracts into L1/L2 counterparts) where maintaining coverage would require disproportionate work relative to PR size, this requirement can be discussed on an individual basis. Such cases should be very rare.

### Mocks

- Mocks **MUST** only be used when the intention is to separate concerns or isolate components.
- Mocks should **not** be used as a convenience shortcut to simplify setup when triggering the full execution flow is feasible.
- It should be clear from comments in the test why mocks are being used. The test writer should clearly denote that the file or test is expected to be isolated from the part of the flow being mocked.

### Regression Tests

- Every bug found through audits or the bug bounty program **MUST** have a regression test.
- If the bug is not yet publicly known, consult with the security team before including the regression test to determine appropriate timing.

### Readability

Tests **MUST** be readable for both humans and AI:

- Follow a clear folder structure: separate folders for contracts, separate test files for sections of a contract or logic blocks.
- Add comments for non-trivial tests, especially edge cases and complex flows. Missing context is easily recovered by a few well-placed comments.
- Any guideline deviation (use of mocks, missing checks, etc.) should be explicitly explained in the test.
- Structure tests and the overall codebase to be AI-friendly: keep things clean, avoid complicated structures, and include in-code documentation. AI usage is increasing, and investing effort into clarity pays off.

### CI Workflows and Tooling

- Test workflow logic only where a regression would go unnoticed and be costly: mainly the safety guards of workflows that hold keys or broadcast to real networks.
- Don't add tests for workflow behaviour whose failure shows up as a red run you can fix by hand.
- Logic that needs real tests belongs in `protocol_ops`, not in bash inside a workflow file.

## Debugging Strategies

When debugging Solidity compilation or script failures:

1. **Read Error Messages Carefully**
   - Look for "Member X not found" or "Identifier not found" errors
   - Check if interfaces are properly imported
   - Verify struct field names match between definitions and usage

2. **Check Contract Versions**
   - Functions may not exist in all versions of a contract
   - Query protocol version before calling version-specific functions
   - Check git history to see when functions were added/removed

3. **Verify Interface Implementations**
   - Ensure contracts implement required interfaces
   - Check function signatures match interface declarations
   - Add missing interface implementations if needed

4. **Trace Import Paths**
   - Verify all imports resolve correctly
   - Check for typos in import paths
   - Ensure imported contracts/interfaces exist

5. **Fix Struct/Type Mismatches**
   - Check struct field names in definitions vs usage
   - Verify types match (e.g., `assetRouter` vs `chainAssetHandler`)
   - Look at the actual struct definition in Types.sol or similar files

6. **Test Incrementally**
   - Fix one error at a time
   - Rebuild after each fix to catch new errors
   - Use forge script traces to see where execution fails

- If the function was introduced in a new version, query the protocol version from the ChainTypeManager or the Diamond proxy.

## Running Foundry Tests

### Installing Foundry

The repository builds and tests with upstream Foundry (ordinary EVM, no `--zksync`). One pinned
version covers forge, cast and anvil alike, and it lives in
[`.github/foundry-versions.env`](.github/foundry-versions.env) — CI installs it through
`.github/actions/install-foundry`, `recompute_hashes.sh` reads the same file, and so does the
Docker image's toolchain stage. Install it with:

```bash
curl -L https://foundry.paradigm.xyz | bash
foundryup --install "$(. .github/foundry-versions.env && echo "$FOUNDRY_VERSION")"
```

Note the version must be upstream Foundry, not the `foundry-zksync` fork: both report a `1.x.y`
version, and building or generating `selectors` with the fork mismatches CI in both directions
without saying so.

Never bump the pin in a workflow directly — change it in `.github/foundry-versions.env` and
regenerate whatever it invalidates. The build carries no CBOR metadata, so a bump changes bytecode
only if it changes the solc version or the settings Foundry passes to it; run the hash check and
regenerate `AllContractsHashes.json` if it fails (`zkstack-out` and `selectors` are ABI-derived and
unaffected — measured, not assumed). Anvil's trace schema must stay compatible with the
committed anvil-interop chain states; regenerate those too if a bump changes it.

One anvil is pinned separately: [`.github/amsterdam-anvil.env`](.github/amsterdam-anvil.env), for
the L1 of the Glamsterdam gas check only. Its header says what it covers and when to bump it.

### Building Artifacts

Before running tests, build the artifacts from the repository root:

```bash
yarn l1 build:foundry
```

### Running Tests

```bash
# Run l1-contracts foundry tests
cd l1-contracts
yarn test:foundry
```

### Running Anvil Interop Tests

```bash
cd l1-contracts

# Run with pre-generated chain states (fastest, ~180s)
yarn test:hardhat:interop

# Use port offset to avoid conflicts with other Anvil instances
ANVIL_INTEROP_PORT_OFFSET=100 yarn test:hardhat:interop

# Force fresh deployment (skips pre-generated states, ~330s)
ANVIL_INTEROP_FRESH_DEPLOY=1 yarn test:hardhat:interop

# Keep chains running after tests (for debugging with cast)
ANVIL_INTEROP_KEEP_CHAINS=1 yarn test:hardhat:interop
```

After modifying mock system contracts (e.g., `MockL1MessengerHook`, `MockMintBaseTokenHook`), the committed chain states are stale: test locally with `ANVIL_INTEROP_FRESH_DEPLOY=1`, and regenerate them with the **Update All Generated Artifacts** dispatch before merge, not locally (see "Generated Artifacts and Draft-PR CI Policy" below).

### Common Issues

1. **Stale compilation cache**: after large batches of file restores/deletions, forge's incremental cache can go inconsistent (e.g. a deployer's embedded `type(X).creationCode` differing from X's own artifact). Run `rm -rf cache out` (or `forge clean`) and rebuild before chasing phantom failures, and always clean-build before hash checks.

2. **Config lock errors**: Some tests may fail with "Can't acquire config lock". This is usually a transient issue - try running the tests again.

3. **L1-context vs L2-context tests**: Tests in `l2-tests-in-l1-context` run L2 logic in an L1 environment. Some L2 system contract features may not work as expected in these tests, so assertions should account for this limitation.

4. **zkstack-out artifacts out of date**: If CI fails with "l1-contracts/zkstack-out is out of date", the compiled artifacts need regenerating. This happens when you modify interface files (e.g., adding events, functions). Unlike the other generated artifacts, commit it together with the contract change that moved it, drafts included: it is ABI-only, and the per-commit `protocol-ops-clippy` job compiles against the committed copy (see "Generated Artifacts and Draft-PR CI Policy" below). `yarn l1 build:foundry` already rewrites it; the manual equivalent is:

   ```bash
   cd l1-contracts
   forge build
   yarn copy-to-zkstack-out
   cd ..
   yarn prettier:fix  # Required to add trailing newlines to JSON files
   ```

   Then commit the updated JSON files in `zkstack-out/`.

5. **Selectors out of date**: If CI fails with selectors check, ignore it on a draft PR (see "Generated Artifacts and Draft-PR CI Policy" below), and when preparing for merge prefer the **Update All Generated Artifacts** dispatch. Manual alternative:

   ```bash
   cd l1-contracts
   yarn selectors --fix
   ```

   Then commit the updated `selectors` file.

6. **Facet self-descriptions out of date**: every diamond facet's `selectors()` is generated from its
   ABI. If `FacetSelfDescription.t.sol` or the `Check facet self-descriptions` CI step fails after a
   facet gained, lost or changed a function, regenerate them:

   ```bash
   cd l1-contracts
   forge build
   yarn facet-selectors --fix
   ```

   Then commit the rewritten facets. Never edit a `selectors()` list by hand.

## Order of Work

Two rules decide when to run what. The whole-repo gates run **once**, after the source is final.
Generated artifacts are regenerated **last of all**.

### While you are working

Your loop is compile plus the tests covering what you touched, and nothing else:

```bash
cd l1-contracts && forge build
```

```bash
cd l1-contracts && forge test --match-path 'test/foundry/l1/unit/concrete/Upgrades/**' --threads 1 --ffi --gas-limit 20000000000
```

Do **not** run `yarn lint:sol`, `yarn lint:ts`, `yarn prettier:fix`, `yarn errors-lint` or the full
`yarn test:foundry` after each edit. They walk the whole repository, cost far more than the edit that
triggered them, and rewrite files you never touched — which turns into merge conflicts on lines
nobody changed when several branches or worktrees land on one base. To check your own formatting
mid-flight, scope it to the files you changed:

```bash
npx prettier --write path/to/Changed.sol
```

```bash
cd l1-contracts && npx solhint path/to/Changed.sol
```

### Once, when the source is final

Each step once, in this order:

1. Make the tree compile — contracts, deploy scripts, tests, TypeScript.
2. `cd l1-contracts && yarn test:foundry` — the whole suite, green.
3. `cd l1-contracts && yarn errors-lint --fix` — **only if** an error declaration was added or removed.
4. `yarn lint:sol --fix --noPrompt && yarn lint:ts --fix && yarn prettier:fix` from the repository root.
5. Commit.
6. Only then, regenerate artifacts.

Tests come before formatting, never after. Formatting cannot break a test, so a green suite stays
green; the reverse order makes you re-run the suite after every fix-up. `yarn lint:sol --fix` is
not only formatting: solhint's fixer rewrites code. It must be a no-op on `.sol` files at step 4;
if it changes one, review the change, then run `forge build` and the tests covering that file again
before committing.

### Subagents and parallel branches

When work is split across subagents or worktrees, the agent making the edits runs steps 1 and 2 and
scopes any formatting to its own changed files. Whoever merges runs steps 3 and 4 once, over the
merged tree. Three agents each formatting the whole repository produces three formatting diffs to
reconcile and no extra safety.

### Regenerate artifacts LAST — after every source change is final

Every generated artifact (`AllContractsHashes.json`, `zkstack-out/`, `selectors`,
`test/anvil-interop/chain-states/`, `scripts/registry-manifests/`, `configs/genesis/`) is a function
of the contract sources. A one-line contract edit invalidates all of them, and a full regeneration
takes tens of minutes. Regenerating early therefore guarantees doing it again.

They also depend on each other, so the order within regeneration matters: hashes
(`update-hashes-on-demand`, CI is its only oracle), then the ZKsync OS genesis image, then the
anvil-interop chain states (chain creation reads the genesis root), then the registry manifests
(they are generated against those states).

## Generated Artifacts and Draft-PR CI Policy

The repo commits several build-derived artifacts: `AllContractsHashes.json`, `l1-contracts/selectors`, `l1-contracts/zkstack-out/`, and the anvil-interop chain-state snapshots (`l1-contracts/test/anvil-interop/chain-states/`). A contract change can invalidate any of them (the hashes and chain states follow bytecode, the selectors and zkstack-out follow ABIs), and the only fix is a regeneration + commit. The checks that validate them (`check-hashes`, `check-selectors`, `check-zkstack-out`, `state-generation-check`) are the pre-merge tier in `.github/workflows/pre-merge-checks.yaml`: they skip while a PR is a draft, and `pre-merge-verified` reports their verdict. The full flow is "CI tiers" in `docs/ai-review/docs/ci-green.md`.

**Regenerate once per PR, right before merge — never per commit** (one exception below: zkstack-out).

Open PRs as **drafts** while iterating. While a PR is in draft / under active development:

- Do NOT regenerate these artifacts after every change, locally or via CI dispatch. The exception is `l1-contracts/zkstack-out/`: it is ABI-only, `yarn l1 build:foundry` rewrites it, and the per-commit `protocol-ops-clippy` job compiles against the committed copy, so commit whatever the build changes there together with the contract change that moved it.
- These checks skip on a draft PR; a red result from an earlier non-draft run (theirs or `pre-merge-verified`'s) is EXPECTED and ACCEPTABLE there. Do not spend time investigating these failures, do not treat them as blockers, and do not try to fix them — they will all be cleared by the single pre-merge regeneration. `check-zkstack-out` is the exception: commit the build output as above.
- Stale chain-state snapshots also break the tests that consume them: the anvil-interop integration tests load contract bytecode from the snapshots, so after a bytecode change they may fail — or silently exercise the old code — until the snapshots are regenerated. When interop tests fail right after a contract change, suspect snapshot staleness before debugging the contracts; to run the suite against your actual code locally, use `ANVIL_INTEROP_FRESH_DEPLOY=1`.

When the PR is done and ready to merge:

1. If the PR changed anything that feeds the artifacts (Solidity or Yul sources, compiler settings, deploy or generator scripts, the anvil-interop setup), dispatch the **Update All Generated Artifacts** workflow (Actions tab) with the PR number. One dispatch regenerates and commits everything to the PR branch: hashes + selectors + zkstack-out, then the chain-state snapshots. It only accepts PRs whose branch is in this repo; for a PR from a fork, ask a maintainer. Never regenerate `AllContractsHashes.json` or the chain states locally — local toolchains diverge from CI, and CI is the only oracle. A PR that changes none of those (docs only, say) skips the dispatch: the regen always commits a new chain-state snapshot, even when nothing changed.
2. Mark the PR **ready for review**: the pre-merge checks then run (a PR touching only docs and Markdown skips them), and `pre-merge-verified` must be green, with every other check, before merging. If a pre-merge check fails on a PR you didn't dispatch for, dispatch then. They also run on every later push, so a review fix that changes bytecode needs another dispatch.

## Before Pushing Changes

Push only from a state that has been through **Order of Work** above: the full suite green, then one
lint and format pass, then the commit. Re-running those gates per edit does not make CI more likely
to pass; it only makes the work slower.

### Running Linting and Formatting

From the repository root:

```bash
# Fix Solidity linting issues
yarn lint:sol --fix --noPrompt

# Fix TypeScript linting issues
yarn lint:ts --fix

# Fix formatting issues
yarn prettier:fix

# Check solc warnings (needs forge; ~5s)
yarn l1 solc-warnings
```

### solc warnings

`forge build` is not the warning gate: `ignored_error_codes` in `foundry.toml` only filters what it
prints, and a full `l1-contracts` build exceeds solc's cap of 256 reported warnings, so later ones are
silently dropped. `yarn l1 solc-warnings` (`scripts/solc-warnings.ts`) is what CI enforces. It
compiles every `.sol` under the project's `roots` without generating bytecode, which removes the
code-size warnings (production sizes are checked by the `contract-size` CI job). Every other warning
fails the check unless the project's `solc-warnings.json` lists it under `exceptions`, keyed by file,
code and the first line of the flagged source. The check prints the entry to paste for each new
warning, and fails on exceptions solc no longer reports.

Fix the warning rather than adding an exception: an unused parameter an interface requires loses its
name (`uint256,`), and a contract with a payable `fallback` gets a `receive` running the same logic.

### Pre-Push Checklist

1. **Run foundry tests**: `cd l1-contracts && yarn test:foundry`
2. **Run the errors lint**, only if an error declaration changed: `cd l1-contracts && yarn errors-lint --fix`
3. **Run linting fixes**, one pass: `yarn lint:sol --fix --noPrompt && yarn lint:ts --fix && yarn prettier:fix` (a `.sol` change by `lint:sol --fix` means re-testing, see Order of Work)
4. **Check solc warnings**: `yarn l1 solc-warnings`
5. **Review what you're about to push** when it addresses review comments or changes behavior: run `/ai-review` (Codex: `$ai-review`). Fix what it confirms. After two rounds, leave anything still open to a human.
6. **Verify no uncommitted changes**: `git status`
7. **Commit and push**: only after all checks pass

### Common Linting Issues

1. **Line length**: Solidity lines should not exceed the configured max length
2. **Import ordering**: Imports may need to be reordered
3. **Trailing whitespace**: Will be fixed by prettier
4. **Missing or extra newlines**: Will be fixed by prettier

## PR Description Maintenance

Whenever an agent makes changes in a PR, it **MUST** update the PR description to reflect the current state of the changes and ensure it is up to date. If the PR already has a description with existing styling or wording, the agent **MUST** follow that same style and tone when updating it.

### Description Structure

The description explains the change at a high level. Keep the headers of `.github/pull_request_template.md` (What / Why / Checklist). Under **What**:

- **Goal:** 1–2 sentences.
- **How it works:** 3–4 sentences, more only if needed. Describe the flows, not contract names.
- **Affected contracts**, **breaking changes** and **upgrade** (how the upgrade is supposed to happen): each only if relevant. If one needs more than 1–2 sentences, summarize it in 1–2 and link the docs the PR adds or changes (e.g. under `docs/`).

Under **Why**: the problem behind the change, briefly, without repeating the Goal.

Test results, regenerated files and other status don't go at the top: fold them into a `<details>` block before the Checklist.

## Linear Review Queue

PRs in this repo are reviewed from a Linear queue: the Protocol (EVM) team's issues that carry the `era-contracts PR` label. When the task an agent works on is a PR in this repo, the agent **MUST** make sure the PR is in that queue:

- If the task already has an open Linear ticket, add the `era-contracts PR` label to it and keep its other labels.
- If it has none (or only closed ones), create one in the Protocol (EVM) team with that label, before opening the PR.
- Name the ticket (`EVM-123`) in the branch name or the PR title so the workflow can attach the PR. Do not add a plain PR URL as a ticket attachment.

The `Linear review queue` workflow does the same for every PR that has no open ticket yet, and fills in the ticket's Area label and release project. It finds the ticket by the PR link or by the `EVM-123` in the branch or title, so an agent that skips that step can end up with a second ticket for the same PR. It changes existing tickets only for PRs whose author can push to the repo; any other PR gets a ticket of its own, unless an open ticket in the queue is already linked to it.

The workflow tries to replace plain PR links with native GitHub attachments. It reports a failure if Linear returns a plain link.

An agent without Linear access **MUST** say so in its report instead of skipping this silently.

## PR Title Release Tag

Every PR title **MUST** start with the release the change ships in: `[v36]`, `[v34-era]`, ..., or `[infra]` for work into main that isn't tied to a release (CI, tooling, docs). For example: `[v36] feat(interop): ...`. A PR into a release branch ships in that release, so it takes that release's tag even for CI or docs; a later release than the base branch's is fine for feature work stacked on that branch (`[v37]` into `draft/v0.36.0`). A release branch merged from this repo takes its own tag. The `PR title release tag` workflow adds the tag when the base branch, or a head branch in this repo (not a fork's), is a release branch, and fails otherwise until the title has one. The Linear review queue uses the tag to pick the ticket's project.

## Git Best Practices

### Pushing and Creating PRs

If the credentials you run with have push access to `matter-labs/era-contracts`, push your branch there and open the PR from it. Otherwise, push to a **fork** and open the PR from the fork.

Either way, push only to your own feature branch: never push directly to `main`, `draft/*` or release branches; changes to them go through a PR.

### Never Force Push

**Do NOT use `--force`, `--force-with-lease`, or `git push -f`**

- Always use regular `git push`
- If you need to make additional changes, create a new commit instead of amending
- Force pushing rewrites history and can cause issues for others working on the same branch

❌ **FORBIDDEN:**

```bash
git commit --amend
git push --force
git push --force-with-lease
git push -f
```

✅ **CORRECT:**

```bash
git commit -m "Fix: additional changes"
git push
```

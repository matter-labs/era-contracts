# General guidelines

## Public repository

Keep private repository details out of files, commit messages and PR descriptions. Reference public interfaces and public issues.

## Never kill Anvil processes globally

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
3. New L2 contracts inherit `PausableUpgradeable` for the purpose of potential future use. Adding it to an existing L2 contract is a storage-layout change: inherited storage is laid out before the contract's own, so listing it ahead of a base that holds storage shifts that storage in the deployed proxy or built-in. That is why `L2InteropHandler` doesn't inherit it ({docs/interop/architecture.md#l2interophandler-storage-across-the-v31--v33-upgrade}). At the moment none of the L2 contracts actually use it as the intended flow of pausing chains is the freezing mechanism: <TODO: link to the zknation doc about freezing>. This is not a strict rule: some shared bases are used on both L1 and L2, and for ease of implementation the pausability defined there may leak into the L2 version. New L2-only contracts should avoid `whenNotPaused` and `pause` / `unpause` externals.

## Rules the checks enforce

`yarn lint:check` runs `conventions-lint`, which enforces: no try/catch and no low-level `staticcall`, no direct storage writes in tests (`vm.store`, `stdstore`, `*_setStorageAt`), no inline ABIs in TypeScript or Rust, braces on every `if`/`for`/`while` body, `_`-prefixed parameters, custom errors only in the errors files and no natspec there, every job in its workflow's gate, no bare `vm.expectRevert()`, and no `revert(x, mload(x))`. `yarn l1 errors-lint` owns the errors files. Their messages say why and what to do instead. A new exception is a hand edit of `conventions-lint.json` that the PR owner approves.

Removing or rewriting an existing try/catch or `staticcall` in a protocol contract changes protocol behaviour, and so does a new call to a helper that wraps one (`BridgeHelper.getERC20Getters`), which the checks can't see. Either needs the PR owner's approval.

## Solidity code rules

### Constructors and Immutables

- Only contracts deployed on L1 may have immutables. Contracts on L2 are deployed within the ZKsync OS environment, which does not support constructors at all, so no immutable can be set. The `*Base` contracts that the L2 contracts inherit from must not have immutables or constructors either.
- Before adding an immutable on L1, check whether the value can be obtained deterministically from other contracts instead.
- If there is variable that can be an immutable on L1, but we need a similar field on L2, a common pattern is to create a method in the base contract that can be inherited by both. On L2 it can be either a constant (esp if it is an L2 built-in contract address) or a storage variable that must be initialized within during the genesis. For example, look how `initL2` functions are used.

## Documentation and Comments

AI-generated code tends to over-explain: huge doc comments that restate the protocol, repeat themselves, and carry a high noise-to-signal ratio. The rules below exist to keep every piece of information described **exactly once**, in the right place.

### Single source of truth: `docs/`

- The protocol (flows, motivations, security arguments, design trade-offs) is described in markdown files under `docs/`.
- Every piece of information must be described once if possible. If the motivation for a function's behavior is already described in the protocol docs, reference it as `{docs/<path>.md}` instead of restating it.
- `{docs/<path>.md}` is the same pointer under the folder's old name and resolves to `docs/` too. Leave it as is in contract sources: rewriting a comment changes the contract's metadata hash, and so its bytecode.
- When adding a feature whose design/motivation is not yet in `docs/`, add it there — do not write it into contract comments instead.

### Doc comments (natspec)

- Contract and function doc comments consist of a `@notice` with a high-level summary plus `@param` descriptions (and `@return` where useful). That's it.
- Anything inherited from an interface must use `/// @inheritdoc` — never copy the interface docs into the implementation.
- `@dev` comments and inline comments are allowed, but they must only describe implementation or UX gotchas (things a reader of _this code_ would trip over) — never protocol motivation or behavior descriptions that belong in `docs/` or in the function's own `@notice`.

### Never re-describe a function at its call sites

A very common AI failure mode: the behavior of a new function `X` gets described not only in `X`'s own doc comment, but again in the doc comments of every function that calls `X`, and again inline right where the call happens.

- Describe what a function does **only** in its own doc comment. At call sites, rely on the reader following the call to the definition and reading the docs there.
- A call-site comment is justified only for a genuine local gotcha (e.g., ordering constraints with surrounding code, a surprising argument choice) — not for what the callee does.

### Never explain the language

Do not write comments that explain how Solidity works, or that preempt a misreading of a line that reads correctly on its own. Typical offenders: "this is a memory reference, so the write is visible to the caller", "this is a no-op when the value is already set", "note that this loop is bounded". Reviewers know the language; these comments only add bulk. Comment the protocol decision or the local gotcha, not the mechanics of the statement in front of you.

### SDKs, tests, scripts

- Test files, dev tooling, deploy scripts, and SDK code follow the same rules: point to `docs/` for protocol context instead of restating it in comments.

## Testing Guidelines

All PRs that include feature work, bug fixes, or behavioral changes must follow these testing requirements.

### Test Structure

Every test must have proper structure:

- Relevant storage changes must be asserted.
- Relevant event emissions must be asserted.
- Relevant logic asserts must be in place.
- Other relevant side effects must be asserted.
- Tests must validate outcomes — not just execute calls.
- Only **relevant** effects need to be checked; there is no need to check every storage write, event emission, etc.

### Coverage Requirements

- Any feature PR must include tests for happy, unhappy, and edge-case paths.
  - Happy and unhappy path coverage should be straightforward for PR owners and reviewers to verify.
  - Edge-case testing is best effort: PR owners and reviewers should try their best to ensure good coverage, but it is acknowledged that sometimes not all edge cases can be anticipated.
- Ideally, testing should include fuzz and invariant tests where possible. Different testing approaches lead to flexibility and thorough coverage.
- Total coverage must not decrease after any PR.
  - In rare extraordinary cases (e.g., splitting contracts into L1/L2 counterparts) where maintaining coverage would require disproportionate work relative to PR size, this requirement can be discussed on an individual basis. Such cases should be very rare.

### Mocks

- Mocks must only be used when the intention is to separate concerns or isolate components.
- Mocks should **not** be used as a convenience shortcut to simplify setup when triggering the full execution flow is feasible.
- It should be clear from comments in the test why mocks are being used. The test writer should clearly denote that the file or test is expected to be isolated from the part of the flow being mocked.

### Regression Tests

- Every bug found through audits or the bug bounty program must have a regression test.
- If the bug is not yet publicly known, consult with the security team before including the regression test to determine appropriate timing.

### Readability

Tests must be readable for both humans and AI:

- Follow a clear folder structure: separate folders for contracts, separate test files for sections of a contract or logic blocks.
- Add comments for non-trivial tests, especially edge cases and complex flows. Missing context is easily recovered by a few well-placed comments.
- Any guideline deviation (use of mocks, missing checks, etc.) should be explicitly explained in the test.
- Structure tests and the overall codebase to be AI-friendly: keep things clean, avoid complicated structures, and include in-code documentation. AI usage is increasing, and investing effort into clarity pays off.

### CI Workflows and Tooling

- Test workflow logic only where a regression would go unnoticed and be costly: mainly the safety guards of workflows that hold keys or broadcast to real networks.
- Don't add tests for workflow behaviour whose failure shows up as a red run you can fix by hand.
- Logic that needs real tests belongs in `protocol_ops`, not in bash inside a workflow file.

## Debugging Strategies

Two things specific to this repository to check when a Solidity build or a script fails on a missing function, member or struct field:

- **Contract versions.** Functions may not exist in all versions of a contract. Check git history to see when a function was added or removed. If it was introduced in a new version, query the protocol version from the ChainTypeManager or the Diamond proxy before calling it.
- **Struct and type mismatches** (e.g. `assetRouter` vs `chainAssetHandler`). Look at the actual struct definition in `Types.sol` or similar files.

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

### Common Issues

1. **Stale compilation cache**: after large batches of file restores/deletions, forge's incremental cache can go inconsistent (e.g. a deployer's embedded `type(X).creationCode` differing from X's own artifact). Run `rm -rf cache out` (or `forge clean`) and rebuild before chasing phantom failures, and always clean-build before hash checks.

2. **Config lock errors**: Some tests may fail with "Can't acquire config lock". This is usually a transient issue - try running the tests again.

3. **L1-context vs L2-context tests**: Tests in `l2-tests-in-l1-context` run L2 logic in an L1 environment. Some L2 system contract features may not work as expected in these tests, so assertions should account for this limitation.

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
4. `yarn lint:sol --fix --noPrompt && yarn lint:ts --fix && yarn prettier:fix` from the repository root, then
   `yarn lint:check`, `yarn l1 errors-lint --check` and `yarn l1 solc-warnings`.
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
(`yarn calculate-hashes:fix` after a clean local build; CI's Linux build is authoritative), then the ZKsync OS genesis image, then the
anvil-interop chain states (chain creation reads the genesis root), then the registry manifests
(they are generated against those states).
`yarn l1 regen` reads the existing genesis image, so refresh genesis first if its inputs changed;
the **Update All Generated Artifacts** workflow refreshes the CI-checked artifacts on a PR.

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
Before pushing a behavioral change or a review fix, run the fresh-context `ai-review` skill on the diff
and fix the findings it confirms.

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

## Reviewing a change

Read [`REVIEW.md`](REVIEW.md) and each guide in `docs/ai-review/docs/` whose "Relevant files" cover the diff.

## PR Description Maintenance

Whenever an agent makes changes in a PR, it must update the PR description to reflect the current state of the changes and ensure it is up to date. If the PR already has a description with existing styling or wording, the agent must follow that same style and tone when updating it.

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

Don't use `git push --force`, `git push --force-with-lease` or `git push -f`, and don't use `git commit --amend`. Force pushing rewrites history and can cause issues for others working on the same branch. Don't skip hooks either (`--no-verify`). Signing is the other way round: commit with `--no-gpg-sign`, and the PR's owner signs the commits once before merge (the protected branches require signed commits).

If you need to make additional changes, create a new commit and use a regular `git push`:

```bash
git commit -m "Fix: additional changes"
git push
```

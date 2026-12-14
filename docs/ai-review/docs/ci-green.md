# Getting CI green

## Relevant files

- `.github/workflows/lint.yaml` — Solidity / TS lint, codespell, typos, `cargo fmt --check`, `cargo clippy -D warnings` for `protocol-ops`.
- `.github/workflows/l1-contracts-ci.yaml` — l1-contracts build, foundry tests, verifier-generator check, coverage.
- `.github/workflows/pre-merge-checks.yaml` — `check-hashes`, `check-selectors`, `check-zkstack-out`, `state-generation-check`, and the `pre-merge-verified` gate. Skipped while a PR is a draft (see "CI tiers" below).
- `.github/workflows/build-contract-artifacts.yaml` — the shared `build` job (`workflow_call`) both of the above use; `.github/actions/restore-ci-artifacts` is how their other jobs read what it built.
- `.github/workflows/l1-contracts-foundry-ci.yaml` — foundry test build + contract-size check.
- `.github/workflows/anvil-interop-ci.yaml` — interop integration test, v31→v33 upgrade test.
- `.github/workflows/l2-contracts-ci.yaml`, `system-contracts-ci.yaml` — peer projects.
- `.github/workflows/update-generated-artifacts.yaml` — the one-dispatch regen (hashes + selectors + zkstack-out, then chain states) that clears every pre-merge check.
- `recompute_hashes.sh` — one-shot rebuild + recompute + write hashes.
- `package.json`, `l1-contracts/package.json`, `system-contracts/package.json`, `l2-contracts/package.json` — top-level scripts referenced below.

## CI tiers: per-commit vs pre-merge

- **Per-commit** (`l1-contracts-ci`, `anvil-interop-ci`, `lint`, `slither`, …): builds, tests, and
  static checks. They run on every push, drafts included.
- **Pre-merge** (`pre-merge-checks`): the checks of committed _generated_ artifacts —
  `AllContractsHashes.json`, `l1-contracts/selectors`, `l1-contracts/zkstack-out`, and the
  anvil-interop chain-state snapshots (`state-generation-check`). A contract change invalidates
  these (bytecode the hashes and chain states, ABIs the selectors and zkstack-out) and the only fix
  is a regen + commit, so they **skip while the PR is a draft** and run once
  it is marked ready for review (plus on every later push while it stays non-draft). They also skip
  on PRs that touch no artifact-affecting paths (documentation only). `pre-merge-verified`
  is the aggregate job that reports the tier's verdict and is the one to require on the base branch.

The per-commit test workflows end in the same kind of aggregate job, named after the file:
`lint-verified`, `l1-contracts-ci-verified`, `anvil-interop-ci-verified` and so on. Those and
`pre-merge-verified` are the checks to require on the base branch, together with the workflows that
have a single job, which are required by that job's name: `Slither check`, `TruffleHog`,
`PR title release tag`, and on `main` the dead-links check and the protocol-ops image build. A new
job has to go into the `needs` of its workflow's aggregate job, and a new workflow with more than
one job needs an aggregate job of its own.

So: **iterate on a draft PR, regenerate once at the end.** Red pre-merge checks on a draft are
expected and are not worth debugging — steps 3 and 5 below are exactly what the single regen fixes
(step 4, zkstack-out, goes in with the contract change that moved it).
`AGENTS.md` carries the same policy for agents.

Two consequences worth internalizing while iterating on a draft:

- The anvil-interop `integration-test` loads bytecode from the committed chain-state snapshots. After
  a genesis-affecting contract change it can fail — or silently exercise the old code — until the
  snapshots are regenerated. Suspect snapshot staleness before debugging the contracts, and use
  `ANVIL_INTEROP_FRESH_DEPLOY=1` locally to run the suite against your actual code.
- `check-hashes` / `check-selectors` / `check-zkstack-out` failing after a contract change means
  exactly one thing: regenerate. It is not a signal about your code.

When the PR is done: if it changed anything that feeds the artifacts (Solidity or Yul sources,
compiler settings, deploy or generator scripts, the anvil-interop setup), dispatch **Update All Generated Artifacts** with
the PR number (one dispatch commits hashes + selectors + zkstack-out, then the chain states). Then
mark the PR ready for review and merge once `pre-merge-verified` is green; if a pre-merge check
fails on a PR you didn't dispatch for, dispatch then. A PR that changes none of those (docs only,
say) needs no dispatch: the regen always commits a new chain-state snapshot, even
when nothing changed.

## TL;DR — the order to fix things

CI checks form a dependency chain. Fix in this order:

```
1. Tests       ← foundry, anvil-interop, v31→v33 upgrade. Biggest signal; bytecode-shaping bugs surface here.
2. Linting     ← solhint, eslint, prettier, errors-lint, cargo fmt, cargo clippy, codespell, typos.
3. Selectors   ← yarn l1 selectors --fix. Depends on final ABIs.
4. zkstack-out ← regenerated JSON ABIs. Depends on final compile output.
5. Hashes      ← regenerated in CI only. Depends on final bytecode hashes — the most sensitive of all.
```

Steps 3-5 are the pre-merge tier: do them **once**, at the end, via the dispatch above. The exception is zkstack-out, which goes in with the contract change that moved it (see step 4).

**Why this order matters:** every step further down consumes outputs of an earlier one. Regenerating selectors / hashes on top of code that still has bugs means doing both again after each test fix. Linting comes after tests because a real fix often shifts code around, and re-running linters on the stable post-test code is cheaper than re-running them after every test iteration. Hashes go last because they're the most expensive to regenerate and the most fragile to subsequent change.

Doing steps 3 and 5 before step 1 is the most common time-sink.

## 1. Tests

This is where the bulk of regressions surface — get this green first. Three test suites in CI: **foundry** (per-project), **anvil-interop** (full L1↔L2 flow), and **v31 → v33 upgrade** (real-state replay).

### Install foundry-zksync (the version CI uses)

CI installs `foundry-zksync` via `./.github/actions/install-zksync-foundry`. To match locally:

```bash
mkdir ./foundry-zksync
curl -LO https://github.com/matter-labs/foundry-zksync/releases/download/foundry-zksync-v0.1.5/foundry_zksync_v0.1.5_linux_amd64.tar.gz
tar zxf foundry_zksync_v0.1.5_linux_amd64.tar.gz -C ./foundry-zksync
chmod +x ./foundry-zksync/forge ./foundry-zksync/cast
rm foundry_zksync_v0.1.5_linux_amd64.tar.gz
export PATH="$PWD/foundry-zksync:$PATH"
```

(macOS: swap in the darwin tarball; check the install-zksync-foundry action for the exact pinned version.)

Anvil-interop tests _also_ need vanilla `foundry-toolchain` (matching `foundry-rs/foundry-toolchain@v1` `version: v1.5.1`) because they run anvil directly. If both are on `PATH`, foundry-zksync's `forge`/`cast` win, which is what CI does for the upgrade tests.

### Build artifacts (in this order)

From the repo root:

```bash
yarn da build:foundry   # da-contracts → da-contracts/out
yarn l1 build:foundry   # l1-contracts → l1-contracts/out, zkout, zkstack-out
yarn sc build:foundry   # system-contracts → system-contracts/zkout
yarn l2 build:foundry   # l2-contracts → l2-contracts/zkout
```

Order matters: l1 needs da artifacts, anvil-interop needs all four, and `l1 build:foundry` regenerates `zkstack-out` (see step 4). If `yarn l1 build:foundry` fails, **stop and fix the Solidity** — every later step will fail too.

### 1a. Foundry tests

```bash
cd l1-contracts
yarn test:foundry      # forge test --threads 1 --ffi --match-path 'test/foundry/{l1,zksync-os}/*'

cd ../system-contracts
yarn test:foundry
```

Common foundry test failures and their root causes:

- **"zkout/BeaconProxy.sol/BeaconProxy.json not found"** — you skipped `yarn l2 build:foundry` (or `sc`).
- **"Can't acquire config lock"** — transient; rerun.
- **`L2-context vs L1-context` assertion mismatches** — tests in `l2-tests-in-l1-context` run L2 logic in an L1 environment; some L2 system features don't behave identically. Fix the assertion or move the test, don't paper over it.

### 1b. Anvil-interop tests

These run the full L1↔L2 interop flow against real anvil instances on ports 9545/4050-4053. They need:

- All four foundry builds done above.
- Pre-generated chain states under `l1-contracts/test/anvil-interop/chain-states/` (committed; stale after any change to deployed contract bytecode, mock system contracts included — see "Regenerating chain states" below).

```bash
cd l1-contracts
yarn test:hardhat:interop                    # ~180s, uses pre-generated states
ANVIL_INTEROP_PORT_OFFSET=100 yarn test:hardhat:interop  # avoid port collisions
ANVIL_INTEROP_FRESH_DEPLOY=1 yarn test:hardhat:interop   # ~330s, fresh deploy
ANVIL_INTEROP_KEEP_CHAINS=1 yarn test:hardhat:interop    # keep chains running for cast debugging
```

**Cleanup.** Never `pkill -f anvil` / `killall anvil` — other developers may have anvils running on different ports. Use the targeted cleanup script:

```bash
cd l1-contracts/test/anvil-interop
bash cleanup.sh
```

CI runs this in the `if: always()` cleanup step; do the same locally.

**Regenerating chain states.** Needed after any change to deployed contract bytecode — mock system contracts (`MockL2ToL1Messenger`, `MockMintBaseTokenHook`, etc.) included, but also e.g. a verifier change. Don't generate and commit them locally — local generation depends on the pinned foundry version, and CI is the only oracle. While iterating, run the suite against your code with `ANVIL_INTEROP_FRESH_DEPLOY=1`; before merge, the **Update All Generated Artifacts** dispatch (see "CI tiers" above) commits fresh snapshots to the PR branch. CI never regenerates them on a PR by itself: the pre-merge `state-generation-check` only _verifies_ that a from-scratch regeneration matches what is committed.

### 1c. Upgrade tests (v31→v33)

This exercises the full upgrade flow against the captured v31 chain states. It uses protocol-ops's split flow: `ecosystem upgrade-prepare-all` to deploy core + per-CTM contracts and emit merged governance calls, `ecosystem upgrade-governance` to replay stages 0/1/2, `ecosystem stage3` to register bridged tokens and populate `bridgedOut`, then `chain upgrade` per chain. In production a chain's priority-op lower bound must also be recorded (`RecordPriorityOpLowerBound.s.sol`) well before its `chain upgrade`; the test harness models the draft-v31 backfill prerequisite instead (see `harness-shims.ts`).

```bash
cd l1-contracts/test/anvil-interop
npx ts-node run-upgrade-test.ts
```

Prerequisites: same as anvil-interop tests (all foundry builds done). Plus:

- `protocol-ops` must build (`cd protocol-ops && cargo build`). The test runner shells out to it.
- foundry-zksync on `PATH` (the test runner shells out to `forge --zksync` for L2 deploys).

Common failures:

- **"Script not found: deploy-scripts/upgrade/v33/CoreUpgrade_v33.s.sol"** or **`CTMUpgrade_v33.s.sol`** — `yarn l1 build:foundry` not run, or the test override path is wrong.
- **"call to non-contract address 0x0…"** — usually the upgrade script reading an address before the contract is deployed/registered. Use `cast run <txhash>` against the still-running anvil to get the trace; see `AGENTS.md` "Debugging Failed Transactions with cast run" for the recipe.
- **"vm.writeToml: path not allowed"** — script-out path concatenation issue. Check that `vm.projectRoot()` is concatenated once, not twice.

For deeper debugging, run with `ANVIL_INTEROP_KEEP_CHAINS=1` and inspect L1 state with `cast` after the test exits.

## 2. Linting

Run after tests are green. Lint failures are mostly cosmetic, but real fixes from step 1 often shift code around — running linting once on the post-test code is cheaper than re-running it after every test iteration.

From repo root:

```bash
yarn lint:sol --fix --noPrompt   # Solidity
yarn lint:ts --fix               # TypeScript
yarn prettier:fix                # All formats — adds trailing newlines, etc.

# Solidity error-naming convention
yarn l1 errors-lint --check
```

For `protocol-ops` (Rust):

```bash
cd protocol-ops
cargo +stable fmt --check  # nightly disagrees with CI on edge cases
cargo clippy --all-targets -- -D warnings
```

CI also runs `codespell` and `crate-ci/typos` as separate jobs (see `.github/workflows/lint.yaml`). They are easy to forget locally because neither is wired into `yarn lint:check`. Both must pass independently.

**Important: filter out submodule paths locally.** CI's `actions/checkout@v6` runs without `submodules: true`, so it never sees the contents of `lib/`, `l1-contracts/lib/`, `system-contracts/lib/`, etc. Locally those directories are populated and produce hundreds of false-positive errors that CI doesn't see. Use `typos`'s native `--exclude` (do **not** pipe `git ls-files | xargs typos` — file paths with spaces in submodule audits will silently break the pipeline before scanning starts):

```bash
# typos — exclude submodule paths to match CI's view
typos . \
  --exclude 'lib/**' \
  --exclude 'l1-contracts/lib/**' \
  --exclude 'system-contracts/lib/**' \
  --exclude 'l2-contracts/lib/**' \
  --exclude 'da-contracts/lib/**'

# codespell — `skip` already supports comma-separated paths
codespell . \
  --skip='_typos.toml,*.json,*.lock,*.html,*.map,target,node_modules,venv,dist,report,yarn-error.log,lib,l1-contracts/lib,system-contracts/lib,l2-contracts/lib,da-contracts/lib'

# Quick "did *I* introduce a typo" check: only run on what your branch changed
git diff --name-only -z main -- ':!lib' ':!*/lib/*' | xargs -0 typos
```

Sanity-check the filter is right: a clean run on the current branch should print **0** errors. If your numbers are in the hundreds you're seeing submodule noise — fix the filter, don't fix the code.

A real-world catch: `typos` splits hyphenated words. A prefix like the three letters "m-i-s" with a dash, then `encoded` (the kind of phrasing you get when adding a hyphenated negation to a verb), tokenizes to two words and the prefix is flagged because it matches a known short typo. Either rephrase the comment to use the verb form (e.g. "encoded incorrectly") or whitelist that prefix in `_typos.toml` under `[default.extend-words]`. Other hyphenated forms (`pre-state`, `co-located`) can fire similarly when the prefix isn't on `typos`'s known-prefix list.

Install once locally:

```bash
# typos (Rust binary) — brew is easiest on macOS
brew install typos-cli
cargo install typos-cli                        # newest, requires recent rustc
cargo install typos-cli --version 1.42.3       # last version that builds on rustc 1.87

# codespell (Python)
brew install codespell
pip install codespell
```

When a real domain word fires:

- For `typos`: add to `[default.extend-words]` in `_typos.toml` (key = lowercased typo, value = canonical replacement; use `word = "word"` to whitelist the word itself).
- For `codespell`: add to `.codespellrc` under `ignore-words-list = ...` (comma-separated).

Don't whitelist actual misspellings — fix them. cSpell warnings shown in the IDE are a separate VS Code extension and **do not run in CI**; ignore those unless `typos` or `codespell` agrees.

## 3. Selectors

`check-selectors` is fast and depends on the current ABIs. Run before zkstack-out so failures are isolated to selector drift, not the larger zkstack-out regeneration noise.

```bash
cd l1-contracts
yarn selectors --fix
git add selectors         # from l1-contracts; from repo root: git add l1-contracts/selectors
```

CI runs `yarn l1 selectors --check`; locally run `--fix` first, then `--check` to confirm.

## 4. zkstack-out

CI re-runs `yarn l1 build:foundry` and fails if `zkstack-out/` differs from what's committed. Unlike selectors and hashes, don't defer it to the pre-merge dispatch: it is ABI-only, and the per-commit `protocol-ops-clippy` job compiles against the committed copy, so commit whatever the build changes there together with the contract change that moved it, drafts included.

```bash
cd l1-contracts
forge build
npx ts-node scripts/copy-to-zkstack-out.ts
cd ..
yarn prettier:fix     # required: prettier adds trailing newlines to the JSON files
git add l1-contracts/zkstack-out
```

Most commonly out of date when you've added/changed:

- A function or event on an interface that protocol-ops imports (via `alloy::sol!` in `protocol-ops/src/common/abi.rs`).
- A new `IFoo.sol` interface that needs to be picked up.

If you forget `yarn prettier:fix`, `check-zkstack-out` will still fail because the committed JSON has trailing newlines and your regenerated file doesn't.

## 5. Hashes (LAST)

Bytecode hashes for genesis system contracts and force-deployed contracts are committed in `AllContractsHashes.json`. CI regenerates and diffs. **Don't fix until everything else above is green** — every contract change invalidates these, so doing it last avoids redoing work.

Don't regenerate them locally: local toolchains (macOS zksolc in particular) diverge from CI, and CI is the only oracle. `recompute_hashes.sh` is also **strictly version-pinned** to a specific foundry-zksync version (currently `v0.1.5`, commit `807f47ace`). Regenerate them with the **Update All Generated Artifacts** dispatch (see "CI tiers" above), which recomputes them in CI together with selectors, zkstack-out and the chain states. The per-commit `yarn test:verification-input` (system-contracts CI) reads the committed file too, so a PR that adds or renames a system contract fails it with `<contract> is not in AllContractsHashes.json` until that dispatch: on a draft, dispatch then.

## Practical pre-push checklist

Before pushing, run from repo root:

```bash
# 1. Build everything (catches Solidity break first)
yarn da build:foundry
yarn l1 build:foundry
yarn sc build:foundry
yarn l2 build:foundry

# 2. Tests
cd l1-contracts && yarn test:foundry && cd ..
cd system-contracts && yarn test:foundry && cd ..
# (Only if you touched contracts that affect interop or upgrades)
cd l1-contracts && ANVIL_INTEROP_FRESH_DEPLOY=1 yarn test:hardhat:interop && cd ..

# 3. Lint
yarn lint:sol --fix --noPrompt
yarn lint:ts --fix
yarn prettier:fix
yarn l1 errors-lint --check
( cd protocol-ops && cargo +stable fmt --check && cargo clippy --all-targets -- -D warnings )

# 4. Verify nothing else changed
git status
```

Selectors, hashes and chain states are not part of this checklist: they are regenerated once, before merge, by the **Update All Generated Artifacts** dispatch (see "CI tiers" above). zkstack-out is: the checklist's `yarn l1 build:foundry` rewrites it, so commit what it changes there (see "4. zkstack-out" above).

## When CI is failing on a PR you didn't push

`update-generated-artifacts.yaml` is the `workflow_dispatch` workflow to reach for: it regenerates hashes + selectors + zkstack-out (via `update-hashes-on-demand.yaml`) and then the chain-state snapshots, pushing both commits to the PR branch. It only works on PRs from the same repo (not forks). Besides being the pre-merge step of your own PR (see "CI tiers" above), it unblocks a peer's PR that is merge-blocked solely on stale artifacts.

## Things to NOT do when chasing green

- **Don't `pkill -f anvil`** to clean up. Use `cleanup.sh`. (See `AGENTS.md`.)
- **Don't add `try-catch` / `staticcall` to make a script "robust"** to a missing precondition. The CI failure points at a real ordering / initialization bug; fix the precondition.
- **Don't `anvil_setStorageAt`** to skip a flow that's reverting. The reverting flow is the bug. (The one exception, `anvil::emulate_all_batches_executed`, is in [protocol-ops.md](protocol-ops.md#forbidden-patterns).)
- **Don't `--no-verify`, `--no-gpg-sign`, `--force-push`, or `--amend` published commits.** All of these turn a CI failure into something worse later. Add a new commit.
- **Don't run a full `cargo update` in `system-contracts/bootloader/test_infra/`.** Use the selective update recipe in `AGENTS.md` — full updates pull in `crc-fast` / `zerocopy` versions that need post-1.89 nightly intrinsics and break the toolchain.

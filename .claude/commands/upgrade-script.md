Start a new protocol release and, only if it needs one, its release-specific upgrade preparation.

## Usage

Invoke with: `/upgrade-script <release-name>` (e.g., `/upgrade-script chain-config`)

## What this skill does

Every release is prepared by its own `CoreUpgrade_v{N}` + `CTMUpgrade_v{N}`
(`l1-contracts/deploy-scripts/upgrade/v{N}/`), which `yarn new-release` generates as plain subclasses of
`DefaultCoreUpgrade` / `DefaultCTMUpgrade`: the **default upgrade** unless the release adds release-specific work.
`protocol-ops ecosystem upgrade-prepare-all` runs them by default, targets the protocol version in
`configs/genesis/zksync-os/latest.json`, and reads its local input from the current release's upgrade-env dir
(`current_release()?.env_dir()` in `protocol-ops/src/common/forge/scripts/mod.rs`). The upgrade tests run exactly
these defaults, so they always cover the release being built.

There is no per-version chain script: every chain crosses through
`AdminFunctions.upgradeChainFromCTM`, which has the chain read the cut its CTM committed
(`upgradeChainFromVersion(chain, version)`) and refuses a chain below v35. `DefaultChainUpgrade`
is the per-chain leg the Foundry integration tests use.

## Steps

1. On the new release's branch, merge the outgoing release's branch in first (the script refuses otherwise).
   From the repo root run `yarn new-release <release-name> --previous-release-ref <outgoing release branch>
--dry-run`, show the user the planned changes, then run it without `--dry-run`. What it changes and the
   follow-ups it cannot do are listed in the header of `scripts/new-release.ts` and printed at the end of a run;
   do those follow-ups.

2. Ask the user what the release changes. Only if it needs release-specific preparation (extra contracts, a
   custom per-chain initializer, one-off governance calls), override only what the release needs in the
   generated `CoreUpgrade_v{N}` / `CTMUpgrade_v{N}`; protocol-ops and the upgrade tests already run them.
   Use the most recent version as the template:
   - `l1-contracts/deploy-scripts/upgrade/v36/CoreUpgrade_v36.s.sol`
   - `l1-contracts/deploy-scripts/upgrade/v36/CTMUpgrade_v36.s.sol`

3. Declare the release scope. `changedReleaseMembers()` lists the release members this version
   replaces; anything not listed is reused from the live release, and a member that changes without
   being declared makes the prepare fail. Override it whenever the version changes chain code.

4. Run `cd protocol-ops && cargo test`, the anvil upgrade tests (`yarn test:upgrade` and
   `yarn test:upgrade-recurring` in `l1-contracts/test/anvil-interop`) and the foundry upgrade tests
   (`forge test --ffi --match-path 'test/foundry/l1/integration/UpgradeTest*'` in `l1-contracts`).

## Key rules

- No try-catch or staticcall in upgrade scripts (`AGENTS.md`, "No try-catch or staticcall")
- Prefer the default upgrade; the release's scripts override the `Default*` ones only where it needs to
- No hand-authored governance calls: the merge derives the executor legs (`applyL1Upgrade`,
  `applyInfrastructureUpgrade`, `applyCTMUpgrade`, in that order) from the objects the prepares deploy;
  anything else governance must do is a declared external action
- Never pin the upgrade tests to a release by hand: they follow protocol-ops' defaults (moved by
  `yarn new-release`) and the genesis version
- Test with `forge script` in simulation mode before broadcasting

Start a new Era protocol release and, when the release needs one, its upgrade script.

## Usage

Invoke with: `/upgrade-script` on the new `draft/v0.<minor>.0-era` branch, cut from the previous Era release's branch.

## Steps

1. From the repo root run `yarn new-release --dry-run`, show the user the planned changes, then run `yarn new-release`.
   The header of `scripts/new-release.ts` lists what it changes and what it leaves to you.
2. Open the "start the release" PR, then dispatch "Regenerate Anvil Interop Chain States" for it
   (`gh workflow run regenerate-chain-states.yaml --ref <base> -f pr_number=<N>`).
3. Check the server's protocol-version gates for the new minor. If any changes genesis behaviour, regenerate the
   genesis root and commitments with the server's `genesis_generator` from CI Linux artifacts.
4. Ask the user what the release changes. Write `l1-contracts/deploy-scripts/upgrade/v<minor>-era/CTMUpgrade_v<minor>Era`
   and `l1-contracts/upgrade-envs/v0.<minor>.0-era/` with fresh CREATE2 salts, using the previous release's as the
   template (`v34-era/CTMUpgrade_v34Era.s.sol`, `upgrade-envs/v0.34.0-era/`).
5. Run the foundry upgrade tests (`forge test --ffi --match-path 'test/foundry/l1/integration/UpgradeTest*'` in
   `l1-contracts`) and the anvil interop tests (`yarn test:hardhat:interop` in `l1-contracts`).

## Key rules

- NEVER use try-catch or staticcall in upgrade scripts
- Read the target version from the genesis, never from a literal
- The previous release is prepared from its own branch: its scripts read the new version from the genesis
- Test with `forge script` in simulation mode before broadcasting

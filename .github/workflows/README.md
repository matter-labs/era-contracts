# Calldata Generation Workflows

Each `generate-*.yaml` workflow invokes a `protocol_ops` subcommand via
`protocol-ops.sh --tag <docker-tag>` (the wrapper forwards the rest of the
args to `protocol_ops` unless the first post-flag word is `forge`/`cast`).

## Mapping

| Workflow                                        | Entry point                                                |
| ----------------------------------------------- | ---------------------------------------------------------- |
| `generate-chain-init-calldata`                  | `protocol-ops chain init`                                  |
| `generate-chain-upgrade-calldata`               | `protocol-ops chain upgrade`                               |
| `generate-chain-set-upgrade-timestamp-calldata` | `protocol-ops chain set-upgrade-timestamp`                 |
| `generate-chain-add-validator-calldata`         | `protocol-ops chain add-validator`                         |
| `generate-chain-remove-validator-calldata`      | `protocol-ops chain remove-validator`                      |
| `generate-upgrade-calldata-prepare`             | `protocol-ops ecosystem upgrade-prepare-all`               |
| `generate-upgrade-calldata-governance`          | `protocol-ops ecosystem upgrade-governance` (stages 0+1+2) |

## Execute workflows

| Workflow                        | Purpose                                                                                                                                                                                  |
| ------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `execute-deployer-safe-bundles` | Apply Safe bundles whose `target` is the ecosystem deployer EOA (bundles from the chain-init workflow and the upgrade-prepare workflow). Signs with `DEPLOYER_PRIVATE_KEY_<env>` secret. |

## Ecosystem-upgrade workflows

| Workflow                              | Purpose                                                                                                                                                                                                                                                                                                                              |
| ------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `generate-ecosystem-upgrade-calldata` | Step 1: regenerate the release's calldata on a fork, verify it (`verify-bootstrap`), and publish the **deploy bundle** (`ecosystem-upgrade-deploy-inputs-<env>`). Its `verify-bundle-handoff` job re-deploys + re-verifies that bundle from the artifact and a contract build of the commit it names, proving it is self-sufficient. |
| `deploy-ecosystem-upgrade`            | Step 2: broadcast the bundle's deployer calls to a real L1, then verify on Etherscan. Takes the step-1 run id.                                                                                                                                                                                                                       |

See [`docs/ecosystem-upgrade-deploy.md`](../../docs/ecosystem-upgrade-deploy.md)
for the local equivalents (`protocol_ops ecosystem rehearse-upgrade` and
`replay-bundle`) and why the bundle — not a re-run — is what
transfers between machines.

## Conventions

- **All workflows** share: `environment`, `protocol_ops_tag`, `l1_rpc_url`
- **Integration-test-only** env vars (e.g. `L1_DIAMOND_CUT_DATA`) are NOT workflow inputs
- **v30-only** overrides are marked `[v30 only]` in descriptions and `TODO(v30-removal)` in code
- **Artifact names**:
  - per-chain workflows: `safe-bundles-{operation}-{chain_id}-{environment}` (the two upgrade workflows; older per-chain workflows still take `chain_name`)
  - ecosystem-wide workflows (`upgrade-prepare`, `upgrade-governance`): `safe-bundles-{operation}-{environment}` (no chain component)

## CI tiers

- **Per-commit** (`l1-contracts-ci`, `anvil-interop-ci`, `lint`, `slither`, …): builds, tests, and
  static checks. They run on every push, drafts included.
- **Pre-merge** (`pre-merge-checks`): the checks of committed _generated_ artifacts —
  `AllContractsHashes.json`, `l1-contracts/selectors`, `l1-contracts/zkstack-out`,
  `configs/genesis/zksync-os/latest.json`, and the anvil-interop chain-state snapshots
  (`state-generation-check`). Any bytecode change invalidates these and the only fix is to
  regenerate and commit, so they **skip while the PR is a draft** and run once it is marked
  ready for review (plus on every later push while it stays non-draft). They also skip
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
expected and are not worth debugging: the single regen fixes them.

Two consequences worth internalizing while iterating on a draft:

- The anvil-interop `integration-test` loads bytecode from the committed chain-state snapshots. After
  a genesis-affecting contract change it can fail — or silently exercise the old code — until the
  snapshots are regenerated. Suspect snapshot staleness before debugging the contracts, and use
  `ANVIL_INTEROP_FRESH_DEPLOY=1` locally to run the suite against your actual code.
- `check-hashes` / `check-selectors` / `check-zkstack-out` / `check-zksync-os-genesis` failing
  after a contract change means exactly one thing: regenerate. It is not a signal about your code.
  **Update All Generated Artifacts** covers the ZKsync OS genesis image too: its hashes step
  (`update-hashes-on-demand`) runs `tools/zksync-os-genesis-gen` and commits
  `configs/genesis/zksync-os/latest.json`.

When the PR is done: dispatch **Update All Generated Artifacts** from the PR's base branch
(`gh workflow run update-generated-artifacts.yaml --ref <base> -f pr_number=<N>`; a dispatch runs the
chosen ref's workflow files, and an older PR branch's would push unsigned commits). It works only for
PRs from this repository, not forks. One dispatch commits hashes + selectors + zkstack-out, then the
chain states. Then mark the PR ready for review and merge once `pre-merge-verified` is green.

Coverage compares combined Foundry and Anvil line coverage against the exact base commit. CI reuses a valid base report or generates it alongside the PR. Changes to helpers, comments, remappings, or coverage tooling do not block that comparison by themselves. Each revision uses its own test and coverage code, so review changes to measurement logic alongside the reported delta. Missing or invalid reports and coverage decreases still fail.

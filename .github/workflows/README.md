# GitHub Workflows

Each `generate-*.yaml` workflow invokes a `protocol_ops` subcommand inside a released
`ghcr.io/matter-labs/protocol-ops` image, via `protocol-ops.sh --tag <docker-tag>` (the wrapper
forwards the rest of the args to `protocol_ops` unless the first post-flag word is `forge`/`cast`).
Nothing is compiled per run: the image is what gets released and tested.

## Release flow

1. Merge the PRs that change the upgrade's scripts and inputs (`l1-contracts/upgrade-envs/<upgrade>/`,
   `AllContractsHashes.json`, the chain states).
2. Test that commit with zksync-os-integration-tests: in a PR there, point `protocol_ops` and
   `zksync_os_genesis_gen` in its `Cargo.toml` at the commit (`rev = "<commit>"`). That PR's passed
   `integration-tests.yaml` run is the one the release cites.
3. Release the image:
   `gh workflow run build-docker.yaml --ref <release branch> -f ref=<commit> -f integration_tests_run_id=<that run's id>`.
   `--ref` picks the copy of the workflow that runs, so use the release branch's. It refuses to push
   unless that run passed and its `Cargo.lock` pins its era-contracts crates at the commit. Before pushing, it checks the image's contract build against
   its `AllContractsHashes.json`, runs the generate, handoff and deploy commands through
   `protocol-ops.sh --tag` against the anvil-interop fixture (the previous release's chain states),
   then the governance calls and a partner's chain commands (`set-upgrade-timestamp`,
   `add-validator`) with `docker run`, as the partner guide does (`yarn test:release-flow` in `l1-contracts/test/anvil-interop`).
   The run summary gives the digest.
4. Pass `protocol_ops_tag=sha256:<digest>` to `generate-ecosystem-upgrade-calldata`, the chain
   workflows and `execute-deployer-safe-bundles`; `deploy-ecosystem-upgrade` runs the image its
   bundle names. Run it on `stage` first, then `testnet` and `mainnet`. Partners (ADI) get the same
   digest only once our chain workflows have run it on `stage`, and run it with their own keys:
   [docs/protocol-ops-for-partners.md](../../docs/protocol-ops-for-partners.md).
5. Before each ecosystem's governance vote, mainnet's included, run
   [phase 3](../../docs/ecosystem-upgrade.md#3-verify) against its L1: `verify-bootstrap` on
   the deployment, in the same image, and the transaction simulator on a fork of that L1 with
   generate's `transaction-simulator.json` (the other signers' bundles, the governance call, the
   post-upgrade test calls). That is the rehearsal in the target's own state.

The calldata workflows refuse an image without the `org.opencontainers.image.revision` label
`build-docker` sets, the only workflow that builds the image. `protocol-ops.sh --tag` runs the
image's own configs and mounts only output directories from the checkout, so a change to
`upgrade-envs/` (salts, owners, presets) needs a new image. Our deployer keys serve only `stage`,
`testnet` and `mainnet`.

## Mapping

| Workflow                                        | Entry point                                |
| ----------------------------------------------- | ------------------------------------------ |
| `generate-chain-init-calldata`                  | `protocol-ops chain init`                  |
| `generate-chain-upgrade-calldata`               | `protocol-ops chain upgrade-bundles`       |
| `generate-chain-set-upgrade-timestamp-calldata` | `protocol-ops chain set-upgrade-timestamp` |
| `generate-chain-add-validator-calldata`         | `protocol-ops chain add-validator`         |
| `generate-chain-remove-validator-calldata`      | `protocol-ops chain remove-validator`      |

## Execute workflows

| Workflow                        | Purpose                                                                                                                                                                                                                                    |
| ------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `execute-deployer-safe-bundles` | Apply Safe bundles that all target the ecosystem deployer EOA (e.g. the chain-init workflow's, when the deployer signs all of them). Signs with the deployer secret of the environment's L1, `DEPLOYER_PRIVATE_KEY_SEPOLIA` or `_MAINNET`. |

## Ecosystem-upgrade workflows

| Workflow                              | Purpose                                                                                                                                                                                                                                                                                                                                 |
| ------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `generate-ecosystem-upgrade-calldata` | Step 1: regenerate the release's calldata on a fork, verify it (`verify-bootstrap`), and publish the **deploy bundle** (`ecosystem-upgrade-deploy-inputs-<env>`). Its `verify-bundle-handoff` job re-deploys + re-verifies that bundle from the artifact and the image it names, with no contract build, proving it is self-sufficient. |
| `deploy-ecosystem-upgrade`            | Step 2: broadcast the bundle's deployer calls to a real L1, then verify on Etherscan. Takes the step-1 run id.                                                                                                                                                                                                                          |

See [`docs/ecosystem-upgrade-deploy.md`](../../docs/ecosystem-upgrade-deploy.md)
for the local equivalents (`protocol_ops ecosystem rehearse-upgrade` and
`replay-bundle`) and why the bundle — not a re-run — is what
transfers between machines.

## Conventions

- **Calldata workflows** share: `environment`, `protocol_ops_tag`, `l1_rpc_url`
- **`environment`** is a preset the image holds: `l1-contracts/upgrade-envs/permanent-values/<env>.toml`
  (`stage`, `testnet`, `mainnet` or a partner's), passed as `--env <env>`; it gives the bridgehub and
  the L1 chain id. It is a free string, so a new partner preset needs no workflow change.
  Chain workflows take the chain as `chain_id` (`--chain-id`).
- **Integration-test-only** env vars (e.g. `L1_DIAMOND_CUT_DATA`) are NOT workflow inputs
- **v30-only** overrides are marked `[v30 only]` in descriptions and `TODO(v30-removal)` in code
- **Artifact names**:
  - per-chain workflows: `safe-bundles-{operation}-{chain_id}-{environment}`
  - `generate-chain-upgrade-calldata`, which takes several chains: `safe-bundles-chain-upgrade-{environment}-{run_id}`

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

## AI security review

[AI security review](ai-security-review.yaml) runs on ready, human-authored PRs from this repository targeting
`draft/v0.36.0`. It skips drafts, forks and bot-triggered events. Findings are advisory. An incomplete review fails
the workflow.

The caller skips direct PRs from `draft/v0.35.0` to `draft/v0.36.0` and all source branches starting with `sync/`.
Reserve `sync/` for branch synchronization. Ordinary feature branches remain eligible even if they contain merge
commits. Review the combined changes and conflict resolutions manually on skipped PRs.

When adding a release target, update the base branch filter and the explicit synchronization pairs together.

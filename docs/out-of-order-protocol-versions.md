# Protocol versions that ship out of order (server side)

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
- **Server mapping.** Write down the intended protocol → VM → prebuilt mapping and check it in tests.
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

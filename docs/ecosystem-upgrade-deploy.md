# Ecosystem upgrade: generate → deploy

> **Scope.** The current release's upgrade, `upgrade-envs/<release>/`: the one
> `v<major>.<minor>.<patch>-<name>/` of the version in `configs/genesis/zksync-os/latest.json`. It is
> the default `upgrade` of the generate workflow and of `rehearse-upgrade`, and the only directory
> that may use `prepare = "prepare-all"`. The v31 rollout (PUVT, `ecosystem verify-upgrade`,
> `upgrade-envs/v0.31.0-interopB/`) is run from the `draft-v31` branch and its copy of this guide.

The ecosystem upgrade is produced and shipped in **two steps**, each runnable
locally and in CI:

1. **Generate the calldata** — deploy nothing; on a fork, compute the upgrade
   artifacts (`ecosystem.toml`, `sim-inputs/`, `transaction-simulator.json`) and
   the _deployer bundles_ that step 2 will broadcast.
2. **Deploy** — broadcast the deployer bundles to a real L1, producing
   `transactions.txt`, then verify the deployed contracts on Etherscan.

Both run in a released `ghcr.io/matter-labs/protocol-ops` image
([release flow](../.github/workflows/README.md#release-flow)), locally and in CI
alike — CI is only a wrapper around the commands below.

**Step 1 output is a handoff, not a recipe.** The build carries no CBOR metadata,
so a reviewer's build of the same commit with the pinned toolchain produces the
same bytecode, CREATE2 addresses and governance calldata. What travels is still
the **deploy bundle**: the deployer transactions carry the CREATE2 init code
verbatim, so whoever broadcasts them deploys exactly the reviewed bytecode at the
addresses the reviewed `ecosystem.toml` names, without compiling anything. See
[Deploying + verifying from a deploy bundle](#deploying--verifying-from-a-deploy-bundle).

```
             ┌────────────────────── step 1: GENERATE (fork) ──────────────────────┐
 fork L1 ──▶ upgrade-prepare-all ──▶ ecosystem.toml + prepare/ bundles + verify log
                     │                         │
                     ▼                         ▼
             governance-toml-to-simulator   (deployer bundles = manifest targets == deployer)
                     │
                     ▼
             sim-inputs/ + transaction-simulator.json
             ┌────────────────────── step 2: DEPLOY (real L1) ─────────────────────┐
 prepare/ bundles ──▶ upgrade-broadcast (deployer key, --skip-unkeyed) ──▶ transactions.txt
                                          │
                                          ▼
                    etherscan-verify (each contract as it lands) ──▶ etherscan-check
```

Then `ecosystem verify-bootstrap` (the registry verifier) holds `ecosystem.toml`
against the on-chain result before governance signs (step 3).

---

## Running the image

The local commands below run the image too. `./protocol-ops.sh --tag <tag>` (or
`--tag sha256:<digest>`) pulls it; `EXTRA_MOUNTS="<host-dir>:<container-dir>"` mounts anything else.
Run them from a checkout of the image's commit: the wrapper mounts each upgrade's `output/` from it,
so outputs land in the checkout. Everything else, configs included, is the image's.

---

## Step 1 — generate the calldata

**What it does.** Forks L1, runs `upgrade-prepare-all` (deploys every new
ecosystem contract _on the fork_ to compute deterministic CREATE2 addresses),
replays the prepare bundles, runs `verify-bootstrap`, and emits the git-portable calldata set.
Nothing touches real L1 — the deployer is impersonated.

**Outputs** (under `l1-contracts/upgrade-envs/<release>/output/<env>/`):

| Artifact                                        | Purpose                                                            |
| ----------------------------------------------- | ------------------------------------------------------------------ |
| `ecosystem.toml`                                | merged addresses + the governance bundle (verifier input)          |
| `sim-inputs/`                                   | Camp-B manifest + bundles for the transaction simulator            |
| `transaction-simulator.json`                    | ready-to-paste simulator input (Camp-B + governance + smoke tests) |
| `prepare/manifest.json` + `prepare/*.safe.json` | **the bundles step 2 broadcasts**                                  |
| `extra-verification-logs.txt`                   | `forge verify-contract` commands for step 2                        |
| `deploy-bundle/`                                | the above, packed with provenance for handoff (see below)          |

**Locally:**

```bash
# The released protocol-ops image
TAG=sha256:<digest>
# 1a) fork + prepare + verify-bootstrap (writes ecosystem.toml + prepare/ + extra-verification-logs.txt)
./protocol-ops.sh --tag "$TAG" ecosystem rehearse-upgrade --env mainnet \
  --fork-url <l1-rpc> --deployer-address <deployer-eoa>

# 1b) emit the sim-inputs + transaction-simulator.json
OUT=l1-contracts/upgrade-envs/<release>/output/mainnet
./protocol-ops/target/release/protocol_ops ecosystem governance-toml-to-simulator \
  --env mainnet --include-manifest "$OUT/prepare/manifest.json" \
  --camp-a-signers <deployer-eoa> --emit-sim-inputs "$OUT/sim-inputs"
./protocol-ops.sh --tag "$TAG" ecosystem governance-toml-to-simulator \
  --env mainnet --out "$OUT/transaction-simulator.json"
```

A zk-governance checkout (`ZK_GOVERNANCE_DIR`, `--zk-governance-commit`) is needed only by a
release whose input declares `redeploy_zk_governance = true`; no input of the current release does, and the deployer plan
check refuses such a release for now ([Deployer signing](upgrade-operations.md#deployer-signing)).

**In CI:** run the **`Ecosystem Upgrade Calldata: Regenerate + Verify`**
workflow (`generate-ecosystem-upgrade-calldata.yaml`) with `protocol_ops_tag` = the
released image. It does 1a + 1b in that image and uploads two artifacts:
`ecosystem-upgrade-calldata-<env>` (the review set) and
`ecosystem-upgrade-deploy-inputs-<env>` (the deploy bundle for step 2 / for a
local deploy + verify). Its second job, `verify-bundle-handoff`, then re-deploys
and re-verifies that bundle from scratch with only the bundle and the image it
names (by digest; the image holds the contract build the verifier reads), which is
the standing proof that the artifact is self-sufficient.

### Which ecosystems this runs for

`environment` is just the basename of a config pair — `permanent-values/<env>.toml`
plus `<release>/<env>.toml` — and the L1 to fork is read from that env's
`l1_chain_id` (`1` → mainnet, `11155111` → Sepolia). Adding an ecosystem therefore
needs no workflow edit: commit the config pair, add its anvil port to
`ENV_ANVIL_PORTS` in `protocol-ops/src/commands/ecosystem/bundle.rs` if it needs its own fork, and
release an image with them. The
verifier takes its reviewer inputs from the env config (the upgrade input's `owner_address` and
CREATE2 salts, the permanent values' `bridgehub_proxy_addr`, the reviewed Bridgehub, and
`zk_token_asset_id`), so the env must declare them. Committed today: `stage`, `testnet`,
`mainnet`, `zksync-os-mainnet`. The check must pass for both the generate job and the independent
bundle-handoff verification job.

`zksync-os-mainnet` is the ZKsync OS ecosystem on L1 mainnet (Bridgehub `0xEe293Fd0…`, one CTM),
separate from `mainnet` (the Era ecosystem) and owned by a legacy `Governance.sol` with
`minDelay() == 0`.

`adi` (single-chain ZKsync OS on L1 mainnet, owned by a legacy `Governance.sol` with a real
security council and a three-day `minDelay()`) has a v31 config pair
(`v0.31.0-interopB/adi.toml`) and none for the current release yet.

`zksync-os-mainnet` is the ZKsync OS ecosystem on L1 mainnet (Bridgehub `0xEe293Fd0…`, one CTM),
separate from `mainnet` (the Era ecosystem) and owned by a legacy `Governance.sol` with
`minDelay() == 0`.

> **Already-deployed ecosystems.** Re-running the prepare against the chain tip
> of an ecosystem whose upgrade is already live reverts (the deployer no
> longer owns the ecosystem contracts). Pass `fork_block` = a block _before_ the
> deployment; CREATE2 addresses are deterministic, so the output is identical.

---

## Step 2 — deploy (broadcast) + verify

**What it does.** Broadcasts **only the deployer bundles** (the ones whose
`manifest.bundles[].target` is the deployer EOA) to a real L1 — the legacy-Gov /
ProtocolUpgradeHandler (Camp-B) bundles are the governance ceremony and are run
separately by their multisig, so `--skip-unkeyed` drops them. Every deployer tx
is broadcast **one at a time** and confirmed. Each deployed contract is verified
on Etherscan as soon as its code lands, and the run then checks that Etherscan
shows this checkout's sources for every one of them.

**Why verification follows the broadcast.** The build carries no CBOR metadata,
so the bytecode does not bind its verified source: anyone can verify our
bytecode with altered comments, and Etherscan keeps the first verification of an
address, with no self-service way to replace it (until then, it shows one of
identical code elsewhere; every address is submitted all the same).
`protocol_ops ecosystem etherscan-verify --l1-rpc-url` therefore runs next to the
broadcast and submits each contract the moment its code is on L1. If it exits with
an error, the broadcast stops before its next transaction (`upgrade-broadcast
--halt-when`); a resumed deploy's verifier first submits what already landed. A
contract Etherscan refuses does not stop the broadcast: the verifier reports it once
the broadcast is over.
`protocol_ops ecosystem etherscan-check` then holds what Etherscan shows for every
address to this checkout: the contract name and every source file, byte for byte.
A similar match (another address's verification) is held to the same sources:
Etherscan lets only whitelisted accounts replace it. A re-cut of the release
keeps a contract whose code and salt did not change, and Etherscan then shows
the sources of the cut that deployed it: name that cut's `contracts_commit` with
`--also-commit` (the workflow's `etherscan_earlier_commits`); it must be an
ancestor of this checkout. For every address that fails, `etherscan-check`
prints what to do.

The sender (`submit_and_confirm` in
`protocol-ops/src/commands/dev/execute_safe.rs`) is robust to real-L1 hazards:

- **Stuck (underpriced) tx** — if no receipt lands within ~90s it re-broadcasts
  the _same nonce_ at a higher gas price (+15% per retry, ≥ geth's 10%
  replacement floor), up to `--max-gas-price-gwei`, then keeps trying at the
  ceiling until a 20-minute per-tx deadline.
- **Spent nonce** — if the sender's nonce moves past ours, it keeps asking for
  receipts of every hash it sent at that nonce for ~36s: a load-balanced RPC can
  serve the new nonce before the receipt of our own mined tx. If none of ours
  shows up, the run stops and names those hashes instead of resending, because a
  resend would execute the call twice if one of them did mine. Only a call never
  sent at that nonce (a stale pending nonce) is resent at the next free one.
- **Idempotent** — CREATE2 deploys already on-chain and known already-done
  reverts are skipped, so a re-run after a partial deploy resumes cleanly. A
  `publishEraBytecodes` / `publishEVMBytecodes` batch is skipped only when every
  bytecode in it is published, and an `AddressAlreadySet` only when the address
  already set is the one the call sets. A skipped CREATE2 deploy leaves no
  journal entry (its deployment tx is unknown), so the log names the address: to
  keep the record complete, append its deployment tx hash to `transactions.txt`.

It journals each confirmed receipt immediately: the mined hash is appended to
`transactions.txt` (next to `--out`) and the matching calldata is atomically
recorded in `deploy-executed.json`. Both files are loaded and extended on a
retry, so a later failure cannot erase the record of earlier transactions. The
journal is the operational record of the broadcast; the verifier does not read it.

**Locally** (real signing — needs the deployer key). Sign only in the image the bundle names,
after holding every deployer call against that image's build
([Deployer signing](upgrade-operations.md#deployer-signing)). `replay-bundle --key` runs the image
check, the plan check and the broadcast as one command
([below](#deploying--verifying-from-a-deploy-bundle)); the separate steps, Etherscan included, are:

```bash
BUNDLE=<absolute path of the unpacked deploy bundle>
# protocol_ops_image.digest in bundle-metadata.json, after the @
TAG=sha256:<digest>
git checkout "$(jq -r .contracts_commit "$BUNDLE/bundle-metadata.json")"
# The bundle and this deployment's journal, at the same paths in the image. Keep the journal out of
# the env's output directory: the committed transactions.txt there also holds earlier broadcasts.
RESULT="$PWD/deploy-result" && mkdir -p "$RESULT"
export EXTRA_MOUNTS="$BUNDLE:$BUNDLE:ro $RESULT:$RESULT"
po() { ./protocol-ops.sh --tag "$TAG" "$@"; }

# Hold every deployer call against the image's build before the key signs anything.
po ecosystem check-deployer-plan --bundle "$BUNDLE" --l1-rpc-url <l1-rpc>

# Start verifying on Etherscan before the broadcast: each contract step 1 logged
# (`forge verify-contract <address> <Contract> [--constructor-args <hex>]`, from the
# CREATE2 init code it deployed) is submitted as soon as its code is on L1. If the
# verifier fails, the broadcast stops before its next transaction.
export ETHERSCAN_API_KEY   # protocol-ops.sh passes it into the image
# Left by an earlier run, either would stop the verifier or the broadcast at once.
rm -f "$RESULT/broadcast-done" "$RESULT/verifier-failed"
(po ecosystem etherscan-verify --bundle "$BUNDLE" --l1-rpc-url <l1-rpc> \
  --stop-when "$RESULT/broadcast-done" || touch "$RESULT/verifier-failed") &
verifier=$!

# Broadcast the deployer bundles → writes $RESULT/transactions.txt.
DEPLOYER_ADDR=$(po cast wallet address --private-key "$DEPLOYER_KEY")
po ecosystem upgrade-broadcast \
  --manifest "$BUNDLE/prepare/manifest.json" \
  --l1-rpc-url <l1-rpc> \
  --key "${DEPLOYER_ADDR}=${DEPLOYER_KEY}" \
  --skip-unkeyed \
  --max-gas-price-gwei 500 \
  --out "$RESULT/deploy-executed.json" \
  --halt-when "$RESULT/verifier-failed"

# The broadcast is over: the verifier makes a last pass and reports what it could not submit.
touch "$RESULT/broadcast-done"
wait "$verifier"

# It did not wait for Etherscan's verdicts: submit the whole bundle again, waiting for each.
po ecosystem etherscan-verify --bundle "$BUNDLE"

# Etherscan must show the bundle commit's sources for every deployed address. On a re-cut, add
# `--also-commit <contracts_commit>` for each earlier cut of the release on this L1; the image reads
# them from this checkout's history: EXTRA_MOUNTS="$EXTRA_MOUNTS $PWD/.git:/contracts/.git:ro" (a
# clone's: a worktree's .git is a file naming a path the image does not have).
po ecosystem etherscan-check --bundle "$BUNDLE"
```

**In CI:** run the **`Ecosystem Upgrade: Deploy + Verify`** workflow
(`deploy-ecosystem-upgrade.yaml`) with `generate_run_id` = the step-1 run to pull
the deploy bundle from. It uploads `transactions.txt` as
`ecosystem-upgrade-deploy-result-<env>`. The selected generation run must be a
successful manual run of `generate-ecosystem-upgrade-calldata.yaml`, and its
`verify-bundle-handoff` job must have succeeded. The downloaded bundle's strict
metadata must also identify that exact run and environment, and name the image it
was generated in (`protocol_ops_image.digest`): the job pulls that digest, checks
that the image was built from the bundle's `contracts_commit`, checks that commit
out, and runs every command, broadcast and Etherscan verify and check included,
in that image. Diagnostic artifacts from failed generation runs and bundles
without an image digest are rejected before any secret is selected.

Before any step reads the deployer key, the job runs `protocol_ops ecosystem
check-deployer-plan --bundle` in that image against the selected L1
([Deployer signing](upgrade-operations.md#deployer-signing)).

Which L1 it signs against comes from the bundle's `bundle-metadata.json`
(`l1.chain_id`), **not** from the `environment` name: chain ID `1` uses
`L1_RPC_URL_MAINNET` + `DEPLOYER_PRIVATE_KEY_MAINNET`, while `11155111` uses the
`_SEPOLIA` pair. Before exporting either secret to later steps, the job requires
`cast chain-id` against that RPC to equal the bundle's chain ID. It also refuses
to start if the key's address isn't the deployer the bundle was prepared for,
since `--skip-unkeyed` would otherwise drop every bundle and report success
having deployed nothing. `ETHERSCAN_API_KEY` is needed with `run_verify` (the
default): the verifier starts before the deployer key is loaded, and the source
check fails the run whenever Etherscan does not show this checkout's sources.

> A single deployer bundle can revert mid-way (e.g. RPC 429). The broadcast is
> idempotent, so retry it with the same journal — already-deployed /
> already-transferred txs are skipped and it resumes. Locally, re-run the same
> `replay-bundle --key` from the same checkout (its journal is `output/<env>/replay/`), or the
> same `upgrade-broadcast` with the same `--out`. In CI, dispatch a new deploy run with `resume_deploy_run_id` set
> to the failed deploy run; the workflow validates and restores that run's
> partial result artifact before broadcasting. Do not use GitHub's plain
> “re-run failed jobs” button, which cannot add the resume input.
>
> With a journal, a resume skips every call the journal proves already mined —
> matched on target, calldata and value, then confirmed by the on-chain
> receipt's sender, target and status — so ownership transfers that already
> moved off the deployer are skipped too, not re-sent into a revert. Without a
> journal only CREATE2 deploys whose address has code and a few revert
> signatures (already-published bytecodes, already-scheduled governance ops)
> are skipped.
>
> The same mechanism completes a **re-cut** deployment: when contracts changed
> after a partial or full broadcast, regenerate the bundle (forking BEFORE the
> earlier broadcast, so the prepare still owns what it deploys) and dispatch
> the deploy with `resume_deploy_run_id` = the earlier deploy run and
> `resume_from_other_bundle` = true. Unchanged contracts and their setup calls
> are byte-identical to the journaled ones and are skipped; only the changed
> contracts, their setup calls and new bytecode publishes go out.

---

## Step 3 — verify the deployment (`verify-bootstrap`)

Run it after step 2 and before governance signs: it is a pre-execution check. It
runs in the image `bundle-metadata.json` names, from a checkout of the commit it
names: it re-derives every object from the reviewed creation code in the image's
`l1-contracts/out` and holds that build against the image's `AllContractsHashes.json`:

```bash
# protocol_ops_image.digest in bundle-metadata.json, after the @
TAG=sha256:<digest>
export EXTRA_MOUNTS="$PWD/<unpacked-bundle-dir>:/contracts/bundle:ro"
./protocol-ops.sh --tag "$TAG" ecosystem replay-bundle \
  --bundle /contracts/bundle --rpc <l1-rpc> --verify-only
```

`replay-bundle` runs `ecosystem verify-bootstrap` on the bundle's `ecosystem.toml`
with the reviewer inputs the env config supplies: the reviewed Bridgehub (the permanent values'
`bridgehub_proxy_addr`), the expected governance owner (the upgrade input's `owner_address`) and
the CREATE2 salts (its core and per-CTM salts). The executors an upgrade drives were deployed
earlier — by `ecosystem init` / `ctm init`, or, on an ecosystem that crossed the v34 -> v35
bootstrap edge (removed in v36), by that edge's package — so pass that run's output with
`--executor-record`. `ecosystem verify-bootstrap`
takes the same inputs as flags when run on its own (see `protocol-ops/README.md`).

No receipt journal is involved: the verifier re-derives each CREATE2 address from
the reviewed creation code and salts rather than resolving deployments from
broadcast receipts, so it verifies anyone's broadcast from the bundle alone.

---

## Deploying + verifying from a deploy bundle

A generation run packs `output/<env>/deploy-bundle/` (uploaded by CI as
`ecosystem-upgrade-deploy-inputs-<env>`). It is the unit of handoff between the
machine that compiled the upgrade and whoever deploys or audits it:

| File                          | Why it is in there                                                                                                                   |
| ----------------------------- | ------------------------------------------------------------------------------------------------------------------------------------ |
| `prepare/manifest.json`       | the bundles, in execution order, each with its signer (`target`)                                                                     |
| `prepare/*.safe.json`         | the calls themselves — `to`/`value`/`data`, CREATE2 init code included                                                               |
| `ecosystem.toml`              | the resulting addresses + the governance bundle's calldata                                                                           |
| `bundle-metadata.json`        | provenance (commit, image digest, hashes digest, fork block, deployer, toolchain) plus the SHA-256 of every other file in the bundle |
| `extra-verification-logs.txt` | `forge verify-contract` commands, constructor args included                                                                          |

**The broadcasting EOA must be the bundle's `deployer_address`.** The deployer is
not just the fork-rehearsal signer: it is the `from` of every deployer transaction, and a release
may pass it into init code, which makes those contracts' CREATE2 addresses a function of it.
Broadcasting with a different EOA puts those contracts at different addresses while
`ecosystem.toml` and the governance calldata still name the original ones — a
silently broken upgrade. The bundle records the deployer as `deployer_address` in
`bundle-metadata.json`; `replay-bundle --key` and `deploy-ecosystem-upgrade.yaml` both
refuse a key for any other account. Generate with the EOA that will deploy; never with
a placeholder.

Both the replay command and the deploy workflow verify every file digest in the
metadata, and that every bundle file the manifest names is covered, before sending
any transaction.

**Run the image `bundle-metadata.json` names, from a checkout of its commit.**
`verify-bootstrap` re-derives every object from the creation code of the image's
contract build, holds that build against the image's `AllContractsHashes.json` and
identifies deployed code against the same file; in any other image the deployments
are not recognised and the verdict is meaningless. `replay-bundle` compares the
file's hash with the bundle's and exits on a mismatch. The image is
`protocol_ops_image.digest` (`--tag sha256:<digest>`); the checkout of
`contracts_commit` supplies `protocol-ops.sh`.

**Rehearse the deploy and verify it — no regeneration:**

```bash
# protocol_ops_image.digest in bundle-metadata.json, after the @
TAG=sha256:<digest>
export EXTRA_MOUNTS="$PWD/<unpacked-bundle-dir>:/contracts/bundle:ro"
./protocol-ops.sh --tag "$TAG" ecosystem replay-bundle \
  --bundle /contracts/bundle --fork-url <l1-rpc>
```

That forks L1 at the bundle's recorded height, funds every bundle signer, replays
all the manifest's bundles under impersonation and runs `ecosystem verify-bootstrap`
against the result.

To broadcast the deployer bundles for real, then verify (`--verify-only` in place of `--key` verifies a
chain the bundle was already broadcast to, as in step 3):

```bash
./protocol-ops.sh --tag "$TAG" ecosystem replay-bundle \
  --bundle /contracts/bundle --rpc <l1-rpc> --key "$DEPLOYER_KEY"
```

`--key` signs only the deployer's bundles (`--skip-unkeyed`); the governance
ceremony bundles stay for their multisig. Same broadcast path, and same
idempotency, as step 2 above. `replay-bundle` writes its own state (`executed.json`
and the receipts in `transactions.txt`) to
`l1-contracts/upgrade-envs/<release>/output/<env>/replay/`, never into the
bundle directory.

Both `--rpc` modes first read `eth_chainId` and require it to equal the bundle's
recorded `l1.chain_id`, and refuse to continue otherwise. That check matters most
for `--key`: the deployer address is baked into some init code, so the same key is
valid on every chain, and a wrong `--rpc` would otherwise receive real, correctly
signed transactions.

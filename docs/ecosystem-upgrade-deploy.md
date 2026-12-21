# v31 ecosystem upgrade: generate → deploy

> **Scope.** Written for the v31 rollout from the `draft-v31` line, and its commands assume that
> line's `protocol_ops`. On the v33 release line the same two steps run the release's upgrade:
> the generate workflow defaults to `upgrade = v0.33.0-atomic-interop` (only that directory may use
> `prepare = "prepare-all"`), outputs land under `upgrade-envs/v0.33.0-atomic-interop/output/<env>/`,
> and `ecosystem verify-upgrade` takes no `--gw-rpc-url` (the v33 PUVT has no Gateway checks). The
> workflow writes the dated `simulator/<date>-<upgrade>-<env>-1-ecosystem.json` scenario in place of
> `transaction-simulator.json`, for every kind of upgrade.

The v31 ecosystem upgrade is produced and shipped in **two steps**, each runnable
locally and in CI:

1. **Generate the calldata** — deploy nothing; on a fork, compute the upgrade
   artifacts (`ecosystem.toml`, `sim-inputs/`, `transaction-simulator.json`) and
   the _deployer bundles_ that step 2 will broadcast.
2. **Deploy** — broadcast the deployer bundles to a real L1, producing
   `transactions.txt`, then verify the deployed contracts on Etherscan.

The same `protocol_ops` binary drives both locally and in CI — CI is only a
wrapper around the commands below.

**Step 1 output is a handoff, not a recipe.** Solidity output is not byte-stable
across build environments (the default foundry profile embeds path-dependent CBOR
metadata), so the bytecode — and therefore every CREATE2 address and all the
governance calldata — belongs to the machine that compiled it. Re-running step 1
somewhere else does not "reproduce" the addresses; it produces a different,
equally valid upgrade. What travels is the **deploy bundle**: the deployer
transactions carry the CREATE2 init code verbatim, so whoever broadcasts them
deploys that exact bytecode at the addresses the reviewed `ecosystem.toml` names,
without compiling anything. See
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
                              forge verify-contract (Etherscan)
```

Then `ecosystem verify-upgrade` (PUVT) consumes `ecosystem.toml` +
`transactions.txt` to check the on-chain result.

---

## Step 1 — generate the calldata

**What it does.** Forks L1, runs `upgrade-prepare-all` (deploys every new
ecosystem contract _on the fork_ to compute deterministic CREATE2 addresses),
replays the prepare bundles, runs PUVT, and emits the git-portable calldata set.
Nothing touches real L1 — the deployer is impersonated.

**Outputs** (under `l1-contracts/upgrade-envs/v0.31.0-interopB/output/<env>/`):

| Artifact                                        | Purpose                                                            |
| ----------------------------------------------- | ------------------------------------------------------------------ |
| `ecosystem.toml`                                | merged addresses + governance stage 0/1/2 calls (PUVT input)       |
| `sim-inputs/`                                   | Camp-B manifest + bundles for the transaction simulator            |
| `transaction-simulator.json`                    | ready-to-paste simulator input (Camp-B + PUH stages + smoke tests) |
| `prepare/manifest.json` + `prepare/*.safe.json` | **the bundles step 2 broadcasts**                                  |
| `extra-verification-logs.txt`                   | `forge verify-contract` commands for step 2                        |
| `deploy-bundle/`                                | the above, packed with provenance for handoff (see below)          |

**Locally:**

```bash
# 1a) fork + prepare + PUVT (writes ecosystem.toml + prepare/ + extra-verification-logs.txt)
export PATH="$PWD/foundry-zksync:$PATH"          # foundry-zksync v0.1.5
cd protocol-ops && cargo build --release && cd ..
ZK_GOVERNANCE_DIR=<zk-governance checkout> \
  ./protocol-ops/target/release/protocol_ops ecosystem rehearse-upgrade --env mainnet \
    --fork-url <l1-rpc> --deployer-address <deployer-eoa> \
    --zk-governance-commit 9b06a16159cd58add109f25598e79731450d1772

# 1b) emit the sim-inputs + transaction-simulator.json
OUT=l1-contracts/upgrade-envs/v0.31.0-interopB/output/mainnet
./protocol-ops/target/release/protocol_ops ecosystem governance-toml-to-simulator \
  --env mainnet --include-manifest "$OUT/prepare/manifest.json" \
  --camp-a-signers <deployer-eoa> --emit-sim-inputs "$OUT/sim-inputs"
./protocol-ops/target/release/protocol_ops ecosystem governance-toml-to-simulator \
  --env mainnet --out "$OUT/transaction-simulator.json"
```

**In CI:** run the **`Ecosystem Upgrade Calldata: Regenerate + Verify (v31)`**
workflow (`generate-ecosystem-upgrade-calldata.yaml`). Set `zk_governance_commit`
to the full 40-character lowercase SHA of a commit on zk-governance's default
branch, `master`.
Both generation and the deploy workflow check this pin.

The workflow does 1a + 1b and uploads two artifacts,
`ecosystem-upgrade-calldata-<env>` (the review set) and
`ecosystem-upgrade-deploy-inputs-<env>` (the deploy bundle for step 2 / for a
local deploy + PUVT). Its second job, `verify-bundle-handoff`, then re-deploys
and re-verifies that bundle from scratch **with no contract build**, which is the
standing proof that the artifact is self-sufficient.

### Which ecosystems this runs for

`environment` is just the basename of a config pair — `permanent-values/<env>.toml`
plus `v0.31.0-interopB/<env>.toml` — and the L1 to fork is read from that env's
`l1_chain_id` (`1` → mainnet, `11155111` → Sepolia). Adding an ecosystem therefore
needs no workflow edit: commit the config pair, add its anvil port to
`ENV_ANVIL_PORTS` in `protocol-ops/src/commands/ecosystem/bundle.rs` if it needs its own fork, and (if PUVT
should accept it) a variant in `VerifyUpgradeEnv`. Committed today: `stage`,
`testnet`, `mainnet`, `adi`. PUVT must pass for both the generate job and the
independent bundle-handoff verification job.

`adi` is the first standalone ecosystem in this list: single-chain, ZKsync-OS, on L1
mainnet, and owned by a legacy `Governance.sol` rather than a ProtocolUpgradeHandler.
Its config pair is committed and the env is dispatchable, but PUVT does not yet model
that topology — it runs the Era-diamond fee-parameter check against a chain the
ecosystem never registered, and its ownership checks do not allow a
legacy-Governance-owned ValidatorTimelock with governance pending. Expect those
errors on an `adi` run until PUVT gains the matching gates; read the printed output
rather than trusting the exit code. Note also that ADI's Governance has a real
security council and a three-day `minDelay()`, so a ceremony replay needs the council
impersonated or the delay advanced.

> **Already-deployed ecosystems.** Re-running the prepare against the chain tip
> of an ecosystem whose v31 upgrade is already live reverts (the deployer no
> longer owns the ecosystem contracts). Pass `fork_block` = a block _before_ the
> deployment; CREATE2 addresses are deterministic, so the output is identical.

---

## Step 2 — deploy (broadcast) + verify

**What it does.** Broadcasts **only the deployer bundles** (the ones whose
`manifest.bundles[].target` is the deployer EOA) to a real L1 — the legacy-Gov /
ProtocolUpgradeHandler (Camp-B) bundles are the governance ceremony and are run
separately by their multisig, so `--skip-unkeyed` drops them. Every deployer tx
is broadcast **one at a time** and confirmed, then the deployed contracts are
verified on Etherscan.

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
  journal entry (its deployment tx is unknown), so the log names the address: if
  PUVT reports it missing, append its deployment tx hash to `transactions.txt`.

It journals each confirmed receipt immediately: the mined hash is appended to
`transactions.txt` (next to `--out`) and the matching calldata is atomically
recorded in `deploy-executed.json`. Both files are loaded and extended on a
retry, so a later failure cannot erase the provenance PUVT needs for earlier
CREATE2 deployments.

**Locally** (real signing — needs the deployer key):

```bash
OUT=l1-contracts/upgrade-envs/v0.31.0-interopB/output/mainnet
DEPLOYER_ADDR=$(cast wallet address --private-key "$DEPLOYER_KEY")
export DEPLOYER_KEY   # read by --key-env, which keeps it off the command line

# Broadcast the deployer bundles → writes ./deploy-result/transactions.txt, this
# deployment's journal. Keep it out of $OUT: the committed $OUT/transactions.txt
# also holds earlier broadcasts and is step 3's reference log.
./protocol-ops/target/release/protocol_ops ecosystem upgrade-broadcast \
  --manifest "$OUT/prepare/manifest.json" \
  --l1-rpc-url <l1-rpc> \
  --key-env "${DEPLOYER_ADDR}=DEPLOYER_KEY" \
  --skip-unkeyed \
  --max-gas-price-gwei 500 \
  --out ./deploy-result/deploy-executed.json

# Verify on Etherscan — the logged forge verify-contract lines. Step 1 already
# wrote the exact `--constructor-args <hex>` for every contract (from the CREATE2
# init code it deployed), so nothing is guessed. The lines are parsed, never
# evaluated: the log is bundle text. (bash, for BASH_REMATCH.)
cd l1-contracts
export ETHERSCAN_API_KEY   # forge reads it from the env
line='^forge verify-contract (0x[0-9a-fA-F]{40}) ([A-Za-z_][A-Za-z0-9_]*)( --constructor-args (0x([0-9a-fA-F]{2})*))?$'
grep 'forge verify-contract' \
    "upgrade-envs/v0.31.0-interopB/output/mainnet/extra-verification-logs.txt" |
  sed 's/^.*forge verify-contract/forge verify-contract/' | sort -u |
  while IFS= read -r cmd; do
    [[ "$cmd" =~ $line ]] || { echo "not a verification line, not run: $cmd"; continue; }
    args=(verify-contract "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}")
    [ -z "${BASH_REMATCH[3]}" ] || args+=(--constructor-args "${BASH_REMATCH[4]}")
    root=.   # da-contracts builds these two
    case "${BASH_REMATCH[2]}" in EIP7702Checker|RollupL1DAValidator) root=../da-contracts ;; esac
    (cd "$root" && forge "${args[@]}" --chain mainnet --watch --retries 8 --delay 20) || true
  done
```

**In CI:** run the **`Ecosystem Upgrade: Deploy + Verify`** workflow
(`deploy-ecosystem-upgrade.yaml`) with `generate_run_id` = the step-1 run to pull
the deploy bundle from. It uploads `transactions.txt` as
`ecosystem-upgrade-deploy-result-<env>`.

- **Deploy from the branch and commit used in step 1.** Later commits may
  change only `l1-contracts/upgrade-envs/*/output/`. Regenerate after any
  other change.
- **A person dispatches it, and a second person approves it.** Only the `deploy`
  job can sign as the deployer, and it runs in the `deploy-mainnet` or
  `deploy-sepolia` GitHub environment, which waits for a reviewer other than the
  dispatcher. The workflow rejects bot dispatches or bot re-runs of either
  step and all re-runs of step 2 (resume instead, below). Before approving,
  check the `resolve` summary for the generation run and dispatcher, commits,
  toolchain, fork block, digests and each deployer call's target, value and
  first four bytes.
- **The selected generation run must be a successful manual run** of
  `generate-ecosystem-upgrade-calldata.yaml`, and its `verify-bundle-handoff` job
  must have succeeded. The downloaded bundle's strict metadata must also identify
  that exact run, commit, and environment; diagnostic artifacts from failed
  generation runs and metadata-free legacy bundles are rejected by the keyless
  `resolve` job, before anyone is asked to approve.
- **The `deploy` job installs and builds nothing.** It runs the `protocol_ops`
  binary `resolve` built (after checking its sha256) on the bundle `resolve`
  checked (after checking its digest), so no dependency, build script or cache
  runs next to the key.

Which L1 it signs against comes from the bundle's `bundle-metadata.json`
(`l1.chain_id`), **not** from the `environment` name: chain ID `1` uses the
`deploy-mainnet` environment and `L1_RPC_URL_MAINNET`, while `11155111` uses
`deploy-sepolia` and `L1_RPC_URL_SEPOLIA`. Each environment signs with its own
GCP KMS key (below); the key never leaves KMS. Before signing, the job requires
`eth_chainId` from that RPC to equal the bundle's chain ID. `protocol_ops`
refuses a key that does not sign as the deployer the bundle was prepared for,
since `--skip-unkeyed` would otherwise drop every bundle and report success
having deployed nothing.
`ETHERSCAN_API_KEY` is optional (verify only).

**The deployer key lives in GCP KMS.** Each of `deploy-mainnet` and
`deploy-sepolia` has its own `EC_SIGN_SECP256K1_SHA256` key and these
environment variables:

| Variable                         | Value                                                                                               |
| -------------------------------- | --------------------------------------------------------------------------------------------------- |
| `GCP_WORKLOAD_IDENTITY_PROVIDER` | `projects/<number>/locations/global/workloadIdentityPools/<pool>/providers/<provider>`              |
| `GCP_SERVICE_ACCOUNT`            | the service account to impersonate; leave unset to grant the key to the federated identity directly |
| `DEPLOYER_GCP_KMS_KEY`           | `projects/<p>/locations/<l>/keyRings/<r>/cryptoKeys/<k>/cryptoKeyVersions/<n>`                      |

The `deploy` job exchanges its GitHub OIDC token for GCP credentials; no job
holds a long-lived credential. Grant `roles/cloudkms.signerVerifier` on each key
only to tokens from that environment: the provider's attribute condition must
pin the repository by ID (`assertion.repository_id`, which survives renames,
unlike its name) and the environment
(`assertion.environment == 'deploy-mainnet'`), so no other job or environment
can sign. The key's address is the deployer: pass it as
`deployer_address` to step 1. A KMS key is a new address, so bundles prepared
for an earlier deployer must be regenerated.

**Mainnet runs from a protected branch.** An admin must list each approved
branch by its exact name in `deploy-mainnet`. Restrict creation and deletion of
those branches and require reviewed PRs for updates, with no ruleset bypass.
The dispatched branch supplies the workflow and all its checks.

1. Generate on the listed branch without `commit_outputs`.
2. Land the step-1 outputs on it through a PR. They change only
   `upgrade-envs/*/output/`, which the deploy accepts on top of the generation
   commit.
3. Dispatch the deploy on that branch with the step-1 run's ID.

**Sepolia requires independent review.** `deploy-sepolia` admits any branch.
The branch supplies both the bot check and the summary. Before approving,
compare `.github/`, `protocol-ops/` and any `.cargo/` directories at the
dispatched commit against `main`. GitHub blocks self-review only for the
account that started the run. Check “Triggered by” and approve only if
another person started it.

**To verify an existing deployment on Etherscan**, use the original
`generate_run_id`, set `verify_only=true` and `run_verify=true`, and leave
`resume_deploy_run_id` empty. If the original branch has moved on, use a
new branch at the generation commit. The same commit check applies, but
verification skips the branch check and never loads a deployer key.

> A single deployer bundle can revert mid-way (e.g. RPC 429). The broadcast is
> idempotent, so retry it with the same journal — already-deployed /
> already-transferred txs are skipped and it resumes. Locally, reuse the same
> `--out` path. In CI, dispatch a new deploy run with `resume_deploy_run_id` set
> to the failed deploy run, whose `deploy` job a reviewer approved for the same
> environment; the workflow validates and restores that run's partial result
> artifact before broadcasting. GitHub's “re-run” buttons are refused: a re-run
> keeps the journal from before the failed broadcast and would send its mined
> calls again.
>
> With a journal, a resume skips every call the journal proves already mined —
> matched on target, calldata and value, then confirmed against the mined
> transaction (sender, target, calldata, value) and its receipt's status, one
> mined transaction per skipped call — so ownership transfers that already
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

## Step 3 — verify the deployment (PUVT)

```bash
OUT=l1-contracts/upgrade-envs/v0.31.0-interopB/output/mainnet
# ./deploy-result: step 2's local journal, or the deploy run's
# `ecosystem-upgrade-deploy-result-<env>` artifact downloaded there.
./protocol-ops/target/release/protocol_ops ecosystem verify-upgrade \
  --env mainnet \
  --ecosystem-toml "$OUT/ecosystem.toml" \
  --transactions-log ./deploy-result/transactions.txt \
  --reference-transactions-log "$OUT/transactions.txt" \
  --l1-rpc-url <l1-rpc> --gw-rpc-url <l1-rpc> \
  --zk-governance-commit 9b06a16159cd58add109f25598e79731450d1772
```

`--transactions-log` is salt-gated, so it must be this deployment's own journal.
The committed `$OUT/transactions.txt` also holds earlier broadcasts (mainnet's
July 2026 deployment), whose deploys carry that regen's salts, so it goes in as
the reference log, as the deploy-bundle handoff passes it. Leaving
`--transactions-log` out defaults to the committed file and fails the salt gate.

Pre-governance (contracts deployed, governance not yet executed) this reports the
allowed exemptions for contracts still owned by the legacy Governor pending their
ceremony; everything else must be clean.

---

## Deploying + verifying from a deploy bundle

A generation run packs `output/<env>/deploy-bundle/` (uploaded by CI as
`ecosystem-upgrade-deploy-inputs-<env>`). It is the unit of handoff between the
machine that compiled the upgrade and whoever deploys or audits it:

| File                          | Why it is in there                                                                                                     |
| ----------------------------- | ---------------------------------------------------------------------------------------------------------------------- |
| `prepare/manifest.json`       | the bundles, in execution order, each with its signer (`target`)                                                       |
| `prepare/*.safe.json`         | the calls themselves — `to`/`value`/`data`, CREATE2 init code included                                                 |
| `ecosystem.toml`              | the resulting addresses + governance stage 0/1/2 calldata                                                              |
| `bundle-metadata.json`        | provenance (commit, hashes digest, fork block, deployer, toolchain) plus the SHA-256 of every other file in the bundle |
| `extra-verification-logs.txt` | `forge verify-contract` commands, constructor args included                                                            |

**The broadcasting EOA must be the bundle's `deployer_address`.** The deployer is
not just the fork-rehearsal signer: the prepare passes it as the initial owner of
two proxies (`initialize(deployer)`) and to `ZKsyncOSDualVerifier`'s constructor, so
it sits in their init code and their CREATE2 addresses are a function of it.
Broadcasting with a different EOA puts those contracts at different addresses while
`ecosystem.toml` and the governance calldata still name the original ones — a
silently broken upgrade. The bundle records the deployer as `deployer_address` in
`bundle-metadata.json`; `replay-bundle --key` and `deploy-ecosystem-upgrade.yaml` both
refuse a key for any other account. Generate with the EOA that will deploy; never with
a placeholder.

Both the replay command and the deploy workflow verify every file digest in the
metadata, and that every bundle file the manifest names is covered, before sending
any transaction.

**Check out the commit `bundle-metadata.json` names.** PUVT identifies deployed
contracts by matching their code against the committed `AllContractsHashes.json`;
from a different commit the deployments are not recognised and the verdict is
meaningless. `replay-bundle` compares the hash and exits on a mismatch.

**Rehearse the deploy and run PUVT — no compiler, no regeneration:**

```bash
cd protocol-ops && cargo build --release && cd ..     # the only build needed
./protocol-ops/target/release/protocol_ops ecosystem replay-bundle \
  --bundle <unpacked-bundle-dir> --fork-url <l1-rpc>
```

That forks L1 at the bundle's recorded height, funds every bundle signer, replays
all bundles under impersonation (including the governance ceremony, so PUVT sees
the post-upgrade state) and runs `ecosystem verify-upgrade`.

Variants:

```bash
# verify a chain the bundle was already broadcast to (no replay)
./protocol-ops/target/release/protocol_ops ecosystem replay-bundle \
  --bundle <dir> --rpc <l1-rpc> --verify-only \
  --transactions-log <deploy-result/transactions.txt>

# broadcast the deployer bundles for real, then verify
./protocol-ops/target/release/protocol_ops ecosystem replay-bundle \
  --bundle <dir> --rpc <l1-rpc> --key "$DEPLOYER_KEY"
```

`--key` signs only the deployer's bundles (`--skip-unkeyed`); the governance
ceremony bundles stay for their multisig. Same broadcast path, and same
idempotency, as step 2 above. `replay-bundle` writes its own state (`executed.json`
and the receipts in `transactions.txt`) to
`l1-contracts/upgrade-envs/v0.31.0-interopB/output/<env>/replay/`, never into the
bundle directory, so a real broadcast's receipts are picked up by a later
`--verify-only` run on the same machine. A rehearsal (`--fork-url`) writes to
`replay-rehearsal/` next to it instead, and starts it empty each time: every
rehearsal forks the same block, so its transactions get the same hashes, and a
journal kept from an earlier fork would claim them.

Both `--rpc` modes first read `eth_chainId` and require it to equal the bundle's
recorded `l1.chain_id`, and refuse to continue otherwise. That check matters most
for `--key`: the deployer address is baked into some init code, so the same key is
valid on every chain, and a wrong `--rpc` would otherwise receive real, correctly
signed transactions.

**Verifying someone else's broadcast.** PUVT resolves CREATE2 deployments from a
receipt journal, and `--verify-only` defaults to the one `replay-bundle` writes
itself — which exists only if _this_ machine did the broadcast. When the broadcast
happened in CI, or on another operator's machine, download that run's receipts and
pass them explicitly:

```bash
gh run download <deploy-run-id> -R matter-labs/era-contracts \
  -n ecosystem-upgrade-deploy-result-<env> -D ./deploy-result
./protocol-ops/target/release/protocol_ops ecosystem replay-bundle \
  --bundle <dir> --rpc <l1-rpc> --verify-only \
  --transactions-log ./deploy-result/transactions.txt
```

The journal is one 0x-prefixed L1 transaction hash per line; blank lines and `#`
comments are ignored. Without it the command stops with a message naming the
artifact to fetch rather than reporting a missing file.

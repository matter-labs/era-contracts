# protocol-ops

Rust CLI that runs Foundry scripts and optionally generates calldata for ecosystem, chain, CTM and upgrade flows.

## Build

```bash
cd protocol-ops
cargo build --release
```

## Use

Run all commands below from the `protocol-ops` directory.

```bash
cargo run --release --bin protocol_ops -- --help
```

### Example: register a new chain

```bash
cargo run --release --bin protocol_ops -- chain init \
  --bridgehub 0x0000000000000000000000000000000000000001 \
  --l1-da-validator 0x0000000000000000000000000000000000000002 \
  --deployer-address 0x0000000000000000000000000000000000000003 \
  --commit-operator 0x0000000000000000000000000000000000000004 \
  --prove-operator 0x0000000000000000000000000000000000000005 \
  --execute-operator 0x0000000000000000000000000000000000000006 \
  --chain-id 271 \
  --l1-rpc-url http://localhost:8545
```

See `chain init --help` for owners, advanced input, and forge passthrough flags.

### Common flags (most init / upgrade commands)

Most subcommands flatten **`SharedRunArgs`** from `common/args.rs`:

| Flag                  | Role                                                                |
| --------------------- | ------------------------------------------------------------------- |
| **`--l1-rpc-url`**    | L1 RPC (default `http://localhost:8545`).                           |
| **`--out`**           | Output directory for Safe bundles + `manifest.json`.                |
| _(forge passthrough)_ | Forwarded via **`ForgeScriptArgs`** (see `--help` on each command). |

> **`--deployer-address` / `--private-key`** are **not** part of `SharedRunArgs`.
> Bootstrap and apply commands declare their own deployer key flags because they need
> an EOA to simulate forge scripts against the Anvil fork. Extra signers (e.g.
> **`--owner`**) stay on specific commands.

## Preparing protocol v34

`ecosystem upgrade-prepare-all` defaults to `DefaultCoreUpgrade` and `CTMUpgrade_v34` (the default CTM
upgrade with the v34 per-chain upgrade, `V34UpgradeZKsyncOS`), using `upgrade-envs/v0.34.0-chain-config/local.toml` for a local v33-to-v34 upgrade.
With `--env <name>` the input is `<release dir>/<name>.toml` (see [Environment inputs](#environment-inputs));
missing inputs fail before deployment.

`--ctm-script-path`, `--core-script-path`, and `--upgrade-input-path` are visible in `--help`.
Historical preparations must select the matching scripts and input explicitly. The anvil upgrade test
(`l1-contracts/test/anvil-interop/run-upgrade-test.ts`) uses the defaults with no overrides, so it always
covers the current release's upgrade. See
[the activation requirements](../protocol-docs/chain-config.md#activation).

## Environment inputs

`--env <name>` reads `upgrade-envs/permanent-values/<name>.toml` and the release input
`<release dir>/<name>.toml`. A release input holds only what is read from it: `owner_address`, `era_chain_id`
and the CREATE2 / legacy-Gov salts (`[contracts] create2_factory_salt`, `legacy_gov_salt`,
`[create2_factory_salts]`, rotated every release because CREATE2 returns the previously deployed contract on a
reused salt) for protocol-ops, and `governance_upgrade_timer_initial_delay` for `DefaultCTMUpgrade`. The old
protocol version comes from each CTM and the target from `configs/genesis/zksync-os/latest.json`. The release dir is the current release's (`current_upgrade_env_dir!` in
`src/common/forge/scripts/mod.rs`) unless `--upgrade-env-dir` selects another (on the commands built on the
shared `--env` topology args and on `verify-upgrade`; `ecosystem init` / `ctm init` always use the current
release). It is the only release selector: `upgrade-prepare-all` rejects an `--upgrade-input-path` outside the
selected release dir rather than mixing one release's input with another's salts. The owner, `era_chain_id`
and CREATE2 salts come
from that release input, and a command that needs one of them fails when the release has no input for the
env: it never falls back to the deployer, local's values or random salts. `yarn new-release` creates the next
release's inputs from the current ones with fresh salts.

## Execution model

Every command that generates Safe bundles runs **exclusively against a temporary Anvil fork**
of `--l1-rpc-url`. The real L1 is **never modified** by the CLI. The fork exists only for
the duration of the command and stops when it exits.

To apply the generated Safe bundles to a real chain, use `ecosystem upgrade-broadcast --manifest
<out>/manifest.json` (one `--key` per signer in the manifest), `dev execute-safe` per bundle, or
any Safe-bundle-aware executor.

## Running the Protocol Upgrade Verification Tool (PUVT)

> The verifier is reconciled with v34's contracts and default upgrade scripts. It accepts v0.33.x
> source versions, reads the target version from genesis, and distinguishes `v34_upgrade_addr`
> (the cut initializer) from `default_upgrade_addr` (the generic stored default). The Solidity-payload
> regression below exercises the ABI and force-deployment checks; it does not exercise live RPC state
> or the full governance ceremony.

`ecosystem verify-upgrade` re-derives and cross-checks the calldata produced by
`ecosystem upgrade-prepare-all` for a **ZKsync OS upgrade**. It is
**read-only**: it never runs forge or spins up an Anvil fork. It reads the merged
`ecosystem.toml`, replays the append-only `transactions.txt` deployment log against L1,
and matches every CREATE2 deployment against `AllContractsHashes.json`. The tool is
OS-only — an `ecosystem.toml` carrying a `[ctms.era]` section is rejected at parse time.

```bash
cargo run --release --bin protocol_ops -- ecosystem verify-upgrade \
  --env stage \
  --ecosystem-toml <path-to>/ecosystem.toml \
  --zk-governance-commit <commit>
```

| Flag                         | Role                                                                                           |
| ---------------------------- | ---------------------------------------------------------------------------------------------- |
| **`--env`**                  | `stage` / `testnet` / `mainnet`; selects the permanent-values + current-release input TOMLs.   |
| **`--ecosystem-toml`**       | Merged artifact from `upgrade-prepare-all`.                                                    |
| **`--zk-governance-commit`** | zk-governance commit for PUH / Guardians / SecurityCouncil / EUB bytecode metadata (required). |
| **`--contracts-commit`**     | Optional era-contracts commit; when omitted, the local checkout is the authority.              |
| **`--transactions-log`**     | Deployment tx-hash log; defaults to the env's `output/<env>/transactions.txt`.                 |
| **`--upgrade-env-dir`**      | Release dir for the env input and the default log; defaults to the current release.            |
| **`--l1-rpc-url`**           | L1 RPC (default `http://localhost:8545`).                                                      |
| **`--display-upgrade-data`** | Print each stage's ABI-encoded `UpgradeProposal` and skip the rest of the verifier.            |

## Output

Commands that support **`--out`** write, into that directory, one Safe Transaction Builder JSON
file per consecutive run of transactions by the same signer, plus a **`manifest.json`**:

| Field          | Meaning                                                                                                                             |
| -------------- | ----------------------------------------------------------------------------------------------------------------------------------- |
| **`bundles`**  | One entry per bundle file, in execution order: `index`, `file`, `target` (the signer), `steps`, `tx_count`.                         |
| **`metadata`** | One entry per command run into this directory: `command` (CLI path id, e.g. `chain.init`), `input` and `output` (both may be `{}`). |

`chain upgrade` and `chain set-upgrade-timestamp` end every bundle with `assertTxOrigin()` on an env
that configures a `TxOriginAsserter`, unless `--skip-tx-origin-assertion` is passed: see
[`upgrade-envs/README.md`](../l1-contracts/upgrade-envs/README.md). `chain upgrade-bundles` runs both
for several chains, as `generate-chain-upgrade-calldata.yaml` does, takes `--assert-tx-origin false`
instead, and fails unless every bundle under `<out>/chain-upgrades/` ends with the call on such an env
(`dev check-tx-origin-assertion`).
It passes its required `--l1-tx-filtering` to each chain's `chain upgrade`
([chain-config.md](../docs/chain-config.md#l1-transaction-filtering)).
With `--ecosystem-bundle <dir>` it prepares the bundles before the ecosystem upgrade has run on L1: the deploy
bundle of that upgrade's generation run and its governance stages are replayed on a fork of `--l1-rpc-url`
first, and every chain's bundle is prepared against that fork (the workflow's `ecosystem_generate_run_id`).
`ecosystem apply-upgrade-on-fork` is that replay for an anvil fork that is already running, given a prepared
upgrade's `manifest.json` and `ecosystem.toml`: the fork upgrade test
(`l1-contracts/test/anvil-interop/run-fork-upgrade-test.ts`) runs its ecosystem upgrade with it.
`chain eligible-chains` previews the chains its `--chains eligible` picks (with `--upgrade`, only chains of
that upgrade's CTMs: its `ctm`, else the env's `[[ctm_contracts.ctms]]`), and
`ecosystem chain-upgrade-scenarios` rebuilds the scenarios from a downloaded artifact.

Without `--out` no bundles are written, unless the command derives a default from `--env`:
`upgrade-prepare-all` (which also rewrites the release's canonical `ecosystem.toml`),
`upgrade-governance` and `chain upgrade` do.

## Requirements

You need a working Foundry toolchain (`forge`, `cast`, etc.) and repo contract artifacts as expected by the scripts this tool wraps. From the repo root, `l1-contracts` must be built (`forge build`).

### Checking the upgrade-verifier ABI against Solidity

After building L1/DA artifacts and refreshing `AllContractsHashes.json`, run with the pinned
Foundry version on `PATH`:

```bash
cargo test accepts_solidity_v34_payload_and_rejects_corrupted_deployments -- --ignored
```

This runs the v34 Solidity payload builder and checks its force deployments, factory dependencies,
and `IL2DefaultUpgrade` calldata with the Rust verifier. It also rejects a missing ComplexUpgrader
upgrade and corrupted delegate bytecode descriptors. RPC state and governance execution are covered
separately by the upgrade integration tests.

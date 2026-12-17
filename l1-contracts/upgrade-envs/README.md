# Upgrade environments

This directory holds the inputs and the committed outputs of ecosystem upgrades, per release and
per environment. The pipeline that consumes them is described in
[docs/ecosystem-upgrade.md](../../docs/ecosystem-upgrade.md).

## Layout

```
upgrade-envs/
  permanent-values/<env>.toml           # per-environment facts, independent of the release
  <release>/<env>.toml                  # per-release inputs for that environment
  <release>/output/<env>/               # the committed artifacts of that rollout
```

`<release>` is the full release name (`v0.33.0-atomic-interop`); `<env>` is `stage`, `testnet`,
`mainnet`, `local`, `foundry-upgrade` or `zksync-os-integration-test`. `protocol_ops --env <env>` reads
`permanent-values/<env>.toml` together with `<release>/<env>.toml` of the release named by
`UPGRADE_ENV_DIR` in `protocol-ops/src/common/env_config.rs`, and writes to
`<release>/output/<env>/`. Both files must exist for an environment: the tooling refuses to fall
back to `local` values.

### `permanent-values/<env>.toml`

What identifies the environment: L1 chain id, Bridgehub, the registered CTMs with their VM type,
the governance kind (`puh` for a `ProtocolUpgradeHandler`, otherwise the legacy `Governance`),
the testnet-verifier flag (`testnet_verifier`, true everywhere except mainnet; the prepare refuses
to run without it), the ZK token asset id, owners that must be wrapped rather than impersonated, and the legacy gateway history the verifier
cross-checks. Update it when a release moves an address; never put per-release values here.

An environment whose chain batches must be sent by a known executor names its `TxOriginAsserter` as
`[permanent_contracts] tx_origin_asserter_addr`. `chain upgrade` and `chain set-upgrade-timestamp`
then end every bundle with `assertTxOrigin()` on it, which reverts unless `tx.origin` is the
asserter's authority or, when the authority is a Safe, one of its owners. A Safe batch can otherwise
be sent by anyone who holds enough signatures. The call guards only what runs in the same
transaction, so such a bundle's `EXECUTE.md` has it executed whole, as one Safe transaction.
`--skip-tx-origin-assertion` (the chain workflows'
`assert_tx_origin` input, on by default) leaves the call out, for a chain whose own multisig executes
the bundle through an executor the asserter does not authorize. Fork replays send the call from an
address the asserter authorizes, so they check that it is deployed and accepts an executor, not who
executes on L1.

### `<release>/<env>.toml`

What the release needs from the environment: the owner address and Era chain id, the CREATE2 salt
for the core deploys and one per CTM under `[create2_factory_salts]`, the governance timer delay,
the legacy gateway chain id (`[legacy_gateway] chain_id`) and `pre_v32_introspection`. Keep it
small: anything derivable from L1 is read from L1 instead. The old protocol version in particular
is not read from here: the CTM script reads it from the CTM. The `old_protocol_version` and
`testnet_verifier` keys some input files still carry are dead.

The salts must be rotated before every regeneration. A repeated `(salt, init code)` pair resolves to
the contract an earlier run already deployed, so a regeneration with old salts deploys nothing new
for unchanged contracts and its run records no deployment transaction for them.

```bash
python3 -c "import secrets; print('0x' + secrets.token_hex(32))"
```

### `<release>/output/<env>/`

| File                           | Committed | Content                                                                                                                                                                                 |
| ------------------------------ | --------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `ecosystem.toml`               | yes       | the artifact: every new address plus the hex-encoded governance calls of stages 0, 1 and 2                                                                                              |
| `transactions.txt`             | yes       | L1 transaction hashes of the deployer's broadcasts, appended on every run; the verifier's provenance input                                                                              |
| `extra-verification-logs.txt`  | yes       | `forge verify-contract` lines with constructor arguments, one per deployed contract                                                                                                     |
| `EXECUTE.md`, `execution.json` | no        | the transactions to execute and, except for the release's `prepare-all` upgrade, their MetaMask runbook; `generate-ecosystem-upgrade-calldata.yaml` writes them into its run's artifact |
| `sim-inputs/`, `simulator/`    | no        | transaction-simulator inputs and scenarios; both generate workflows write them into their runs' artifacts                                                                               |
| `chain-upgrades/<chain-id>/`   | no        | the per-chain Safe bundles `chain upgrade` writes by default; `generate-chain-upgrade-calldata.yaml` builds them and their `-2-chain-<id>` simulator scenarios into its run's artifact  |
| `README.md`                    | yes       | the rollout record for that environment: ceremony, validation results, reproduction commands                                                                                            |
| `prepare/`, `fork-rehearsal/`  | no        | per-run Safe bundles, `manifest.json` and rehearsal logs, regenerated by the prepare (see below)                                                                                        |

`.gitignore` excludes the whole `fork-rehearsal/`, `chain-upgrades/`, `sim-inputs/` and `simulator/`
directories and every `EXECUTE.md` and `execution.json` (the `sim-inputs/` of v0.31.0-interopB, committed
before, stay tracked). Elsewhere under `output/`, including `prepare/`, the per-run files are ignored by
file pattern: every `*.safe.json` and `manifest.json` plus a list of scratch files (`executed.json`,
`anvil.log`, `manifest-deployer-only.json`, `sepolia-deploy-executed.json`, `regen/`, ...).
Anything else written into `prepare/` shows up as untracked and must not be committed.

If the deployer broadcast is run again after a regeneration, the previously deployed contracts
are skipped, so `transactions.txt` is append-only: the hashes of earlier runs stay in it so that
the verifier can still attribute those deployments.

## Earlier releases

The `v0.26.x` to `v0.30.0` directories predate the current tooling and keep the format of their
time (`*-ecosystem.yaml` outputs generated by `upgrade-yaml-output-generator`, `run-latest.json`
broadcast logs, `verification-logs`). They are historical records and are not regenerated.

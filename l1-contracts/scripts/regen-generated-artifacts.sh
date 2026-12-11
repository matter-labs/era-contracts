#!/usr/bin/env bash
#
# One canonical regeneration of every generated artifact whose input is the contract source,
# in DEPENDENCY ORDER. Each step's output feeds the next, which is why running them piecemeal
# (or in the wrong order) leaves the stale intermediate state CI then rejects:
#
#   build           -> artifacts every later step reads
#   zkstack-out     -> copied ABIs/bytecode; the anvil harness PREFERS these over out/, so a
#                      stale copy here makes the chain-state step run against the old interface
#   chain states    -> genesis deploys, so they move whenever contract bytecode moves
#   registry manifest -> records addresses taken from those chain states
#   selectors       -> derived from the built ABIs
#
# AllContractsHashes is deliberately NOT regenerated here: `yarn calculate-hashes:fix` can
# generate it locally after a clean build, but CI's Linux build is authoritative. Dispatch
# `update-generated-artifacts` for the CI-checked artifacts on a PR.
#
# Usage: yarn l1 regen   (from the repo root:  yarn l1 regen)
set -euo pipefail

cd "$(dirname "$0")/.."
PORT_OFFSET="${ANVIL_INTEROP_PORT_OFFSET:-300}"

echo "==> [1/5] building l1-contracts artifacts"
forge build

echo "==> [2/5] regenerating zkstack-out"
yarn copy-to-zkstack-out

echo "==> [3/5] regenerating anvil-interop chain states (port offset ${PORT_OFFSET})"
# setup-and-dump-state.ts builds l1-contracts, including its DA validators, before
# generating the snapshots.
(cd test/anvil-interop && ANVIL_INTEROP_PORT_OFFSET="${PORT_OFFSET}" npx ts-node setup-and-dump-state.ts)

echo "==> [4/5] regenerating the registry manifest from the fresh chain states"
(cd test/anvil-interop && ANVIL_INTEROP_PORT_OFFSET="${PORT_OFFSET}" REGEN_REGISTRIES=1 \
    npx ts-node run-recurring-upgrade-test.ts)

echo "==> [5/5] regenerating selectors"
yarn selectors --fix

echo
echo "Done. Now run the formatting gates and commit:"
echo "  yarn lint:sol --fix --noPrompt && yarn lint:ts --fix && yarn prettier:fix   (from the repo root)"
echo "AllContractsHashes can be regenerated locally after a clean build with yarn calculate-hashes:fix."
echo "For CI-checked artifacts on a PR, dispatch from its base branch:"
echo "  gh workflow run update-generated-artifacts.yaml --ref <base> -f pr_number=<pr>"

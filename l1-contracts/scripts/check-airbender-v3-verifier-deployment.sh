#!/usr/bin/env bash
# Deploys the vendored Airbender v3 GkrWhirVerifier on an Amsterdam anvil with EIP-7825's transaction gas cap
# enabled, see protocol-docs/airbender-v3-verifier.md. Under Amsterdam the cap bounds regular gas only and the
# rest of the deployment is EIP-8037 state gas, so a gas limit at the cap must fail and one above it must
# succeed. The deployed runtime must match the review pin.
#
# Usage (from l1-contracts, after `yarn build:airbender-v3-verifier`): check-airbender-v3-verifier-deployment.sh ANVIL_BIN
set -euo pipefail

ANVIL_BIN="${1:?usage: $0 ANVIL_BIN}"
PORT="${AIRBENDER_V3_CHECK_PORT:-28745}"
RPC="http://127.0.0.1:${PORT}"
TX_GAS_CAP=16777216
ARTIFACT="out-airbender-v3/GkrWhirVerifier.sol/GkrWhirVerifier.json"
PIN="../tools/verifier-gen/data/airbender_v3_gkr_whir_verifier.toml"

"$ANVIL_BIN" --port "$PORT" --hardfork amsterdam --enable-tx-gas-limit --gas-limit 200000000 --silent &
ANVIL_PID=$!
trap 'kill "$ANVIL_PID" 2>/dev/null || true' EXIT
for _ in $(seq 1 30); do
  cast chain-id --rpc-url "$RPC" >/dev/null 2>&1 && break
  sleep 1
done

INIT_CODE="$(node -e 'console.log(require("./'"$ARTIFACT"'").bytecode.object)')"
FROM="$(cast rpc --rpc-url "$RPC" eth_accounts | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>console.log(JSON.parse(s)[0]))')"

deploy() {
  cast send --rpc-url "$RPC" --unlocked --from "$FROM" --gas-limit "$1" --json --create "$INIT_CODE" 2>"$ERRORS" || true
}
ERRORS="$(mktemp)"
field() {
  node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const r=s?JSON.parse(s):{};console.log(r["'"$1"'"]??"")})'
}

CAPPED="$(deploy "$TX_GAS_CAP")"
if [[ "$(echo "$CAPPED" | field status)" == "0x1" ]]; then
  echo "GkrWhirVerifier deployed within ${TX_GAS_CAP} gas: the state-gas path is not exercised" >&2
  exit 1
fi

RECEIPT="$(deploy 100000000)"
if [[ "$(echo "$RECEIPT" | field status)" != "0x1" ]]; then
  echo "GkrWhirVerifier deployment failed with the transaction gas cap enabled: ${RECEIPT} $(cat "$ERRORS")" >&2
  exit 1
fi
ADDRESS="$(echo "$RECEIPT" | field contractAddress)"
GAS_USED="$(cast to-dec "$(echo "$RECEIPT" | field gasUsed)")"
RUNTIME_HASH="$(cast keccak "$(cast code --rpc-url "$RPC" "$ADDRESS")")"
PINNED_HASH="$(grep '^runtime_keccak256' "$PIN" | cut -d'"' -f2)"
if [[ "$RUNTIME_HASH" != "$PINNED_HASH" ]]; then
  echo "deployed runtime ${RUNTIME_HASH} is not the pinned ${PINNED_HASH}" >&2
  exit 1
fi
echo "GkrWhirVerifier deployed at ${ADDRESS} with the transaction gas cap enabled: ${GAS_USED} gas, runtime ${RUNTIME_HASH}"

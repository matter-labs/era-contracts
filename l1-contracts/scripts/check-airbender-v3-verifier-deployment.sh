#!/usr/bin/env bash
# Deploys the vendored Airbender v3 GkrWhirVerifier on Amsterdam anvils with EIP-7825's transaction gas cap enabled,
# see protocol-docs/airbender-v3-verifier.md. The cap bounds execution gas only and the rest of the deployment is
# EIP-8037 state gas, but the whole transaction must fit in a block: the deployment must succeed under a 200M block gas
# limit (Glamsterdam's target) and fail under today's 60M. The deployed runtime must match the review pin.
#
# Usage (from l1-contracts, after `yarn build:airbender-v3-verifier`): check-airbender-v3-verifier-deployment.sh ANVIL_BIN
# ANVIL_BIN must implement the EIP-8037 state-gas reservoir (the anvil of .github/airbender-v3-verifier-forge.env does).
set -euo pipefail

ANVIL_BIN="${1:?usage: $0 ANVIL_BIN}"
PORT="${AIRBENDER_V3_CHECK_PORT:-28745}"
RPC="http://127.0.0.1:${PORT}"
ARTIFACT="out-airbender-v3/GkrWhirVerifier.sol/GkrWhirVerifier.json"
PIN="../tools/verifier-gen/data/airbender_v3_gkr_whir_verifier.toml"
INIT_CODE="$(node -e 'console.log(require("./'"$ARTIFACT"'").bytecode.object)')"
ERRORS="$(mktemp)"
ANVIL_PID=""
trap 'stop_anvil' EXIT

field() {
  node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const r=s?JSON.parse(s):{};console.log(r["'"$1"'"]??"")})' < "$2"
}

stop_anvil() {
  if [ -n "$ANVIL_PID" ]; then
    kill "$ANVIL_PID" 2>/dev/null || true
    wait "$ANVIL_PID" 2>/dev/null || true
    ANVIL_PID=""
  fi
}

# Starts an Amsterdam anvil with block gas limit $1 and deploys the verifier with that much gas, writing the receipt
# to $2. The anvil keeps running for inspection until stop_anvil.
deploy_under_block_limit() {
  "$ANVIL_BIN" --port "$PORT" --hardfork amsterdam --enable-tx-gas-limit --gas-limit "$1" --silent >/dev/null 2>&1 &
  ANVIL_PID=$!
  for _ in $(seq 1 30); do
    cast chain-id --rpc-url "$RPC" >/dev/null 2>&1 && break
    sleep 1
  done
  local from
  from="$(cast rpc --rpc-url "$RPC" eth_accounts | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>console.log(JSON.parse(s)[0]))')"
  cast send --rpc-url "$RPC" --unlocked --from "$from" --gas-limit "$1" --json --create "$INIT_CODE" >"$2" 2>"$ERRORS" || true
}

AT_60M="$(mktemp)"
deploy_under_block_limit 60000000 "$AT_60M"
stop_anvil
if [[ "$(field status "$AT_60M")" == "0x1" ]]; then
  echo "GkrWhirVerifier deployed under a 60M block gas limit: the block-limit dependency is gone, update the docs" >&2
  exit 1
fi

RECEIPT="$(mktemp)"
deploy_under_block_limit 200000000 "$RECEIPT"
if [[ "$(field status "$RECEIPT")" != "0x1" ]]; then
  echo "GkrWhirVerifier deployment failed under a 200M block gas limit: $(cat "$RECEIPT") $(cat "$ERRORS")" >&2
  exit 1
fi
ADDRESS="$(field contractAddress "$RECEIPT")"
GAS_USED="$(cast to-dec "$(field gasUsed "$RECEIPT")")"
RUNTIME_HASH="$(cast keccak "$(cast code --rpc-url "$RPC" "$ADDRESS")")"
stop_anvil
PINNED_HASH="$(grep '^runtime_keccak256' "$PIN" | cut -d'"' -f2)"
if [[ "$RUNTIME_HASH" != "$PINNED_HASH" ]]; then
  echo "deployed runtime ${RUNTIME_HASH} is not the pinned ${PINNED_HASH}" >&2
  exit 1
fi
echo "GkrWhirVerifier fails under a 60M block gas limit and deploys under 200M with the transaction gas cap enabled:"
echo "  ${GAS_USED} gas at ${ADDRESS}, runtime ${RUNTIME_HASH}"

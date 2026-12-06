#!/usr/bin/env bash
# Re-pins the built Airbender v3 GkrWhirVerifier in tools/verifier-gen/data/airbender_v3_gkr_whir_verifier.toml:
# deploys it on an Amsterdam anvil under Glamsterdam's 200M block gas limit and records the keccak256 and length of the
# runtime its constructor builds and the keccak256 of its creation code. check-airbender-v3-verifier-deployment.sh and
# ZKsyncOSAirbenderV3VerifierTest then hold the build to these pins.
#
# Usage (from l1-contracts, after `yarn build:airbender-v3-verifier`): pin-airbender-v3-verifier.sh ANVIL_BIN
# ANVIL_BIN must implement the EIP-8037 state-gas reservoir (the anvil of .github/airbender-v3-verifier-forge.env does).
set -euo pipefail

ANVIL_BIN="${1:?usage: $0 ANVIL_BIN}"
PORT="${AIRBENDER_V3_PIN_PORT:-28746}"
RPC="http://127.0.0.1:${PORT}"
ARTIFACT="out-airbender-v3/GkrWhirVerifier.sol/GkrWhirVerifier.json"
PIN="../tools/verifier-gen/data/airbender_v3_gkr_whir_verifier.toml"
GAS_LIMIT=200000000

[ -f "$ARTIFACT" ] || { echo "pin-airbender-v3-verifier: $ARTIFACT is missing; run yarn build:airbender-v3-verifier" >&2; exit 1; }
[ "$(grep -c '^\[\[verifier\]\]' "$PIN")" = 1 ] || { echo "pin-airbender-v3-verifier: $PIN must hold exactly one [[verifier]] entry" >&2; exit 1; }

INIT_CODE="$(node -e 'console.log(require("./'"$ARTIFACT"'").bytecode.object)')"
[[ "$INIT_CODE" =~ ^0x[0-9a-fA-F]+$ ]] || { echo "pin-airbender-v3-verifier: $ARTIFACT has no creation code" >&2; exit 1; }

ANVIL_PID=""
stop_anvil() {
  if [ -n "$ANVIL_PID" ]; then
    kill "$ANVIL_PID" 2>/dev/null || true
    wait "$ANVIL_PID" 2>/dev/null || true
  fi
}
trap stop_anvil EXIT

"$ANVIL_BIN" --port "$PORT" --hardfork amsterdam --enable-tx-gas-limit --gas-limit "$GAS_LIMIT" --silent >/dev/null 2>&1 &
ANVIL_PID=$!
for _ in $(seq 1 30); do
  cast chain-id --rpc-url "$RPC" >/dev/null 2>&1 && break
  sleep 1
done

from="$(cast rpc --rpc-url "$RPC" eth_accounts | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>console.log(JSON.parse(s)[0]))')"
receipt="$(cast send --rpc-url "$RPC" --unlocked --from "$from" --gas-limit "$GAS_LIMIT" --json --create "$INIT_CODE")"
field() {
  node -e 'const r=JSON.parse(process.argv[1]);console.log(r[process.argv[2]]??"")' "$receipt" "$1"
}
[ "$(field status)" = "0x1" ] || { echo "pin-airbender-v3-verifier: deployment failed: $receipt" >&2; exit 1; }

runtime="$(cast code --rpc-url "$RPC" "$(field contractAddress)")"
runtime_keccak256="$(cast keccak "$runtime")"
runtime_length=$(( (${#runtime} - 2) / 2 ))
creation_code_keccak256="$(cast keccak "$INIT_CODE")"

node - "$PIN" runtime_keccak256 "\"$runtime_keccak256\"" creation_code_keccak256 "\"$creation_code_keccak256\"" \
  runtime_length "$runtime_length" <<'JS'
const fs = require("fs");
const [file, ...pairs] = process.argv.slice(2);
let text = fs.readFileSync(file, "utf8");
for (let i = 0; i < pairs.length; i += 2) {
  const [key, value] = [pairs[i], pairs[i + 1]];
  const line = new RegExp(`^${key} = .*$`, "m");
  if (!line.test(text)) throw new Error(`${file} has no ${key}`);
  text = text.replace(line, () => `${key} = ${value}`);
}
fs.writeFileSync(file, text);
JS

echo "runtime_keccak256=${runtime_keccak256}"
echo "runtime_length=${runtime_length}"
echo "creation_code_keccak256=${creation_code_keccak256}"
echo "gas_used=$(cast to-dec "$(field gasUsed)")"

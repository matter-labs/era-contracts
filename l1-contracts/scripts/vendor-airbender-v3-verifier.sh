#!/usr/bin/env bash
# Copies the Airbender v3 L1 verifier and its real-proof fixture, unmodified, from a zksync-airbender checkout into this
# repository, and updates every place that names them:
#   - l1-contracts/contracts-vendored/airbender-v3/GkrWhirVerifier.sol
#       <- verifier_evm/generated_contracts/ethproofs_soundcalc/merged/src/GkrWhirVerifier.sol
#   - test/foundry/l1/integration/fixtures/airbender-v3/ethproofs_single_tx_calldata.hex
#       <- verifier_evm/debug_data/ethproofs_soundcalc/single_tx_calldata.hex
#   - FIXTURE_PUBLIC_INPUT and FIXTURE_CHAIN_HASH in ZKsyncOSAirbenderV3VerifierTest
#       <- verifier_evm/debug_data/ethproofs_soundcalc/verified_mark.hex (abi.encode(publicInput, auxInput))
#   - `source_sha256` and `upstream` in tools/verifier-gen/data/airbender_v3_gkr_whir_verifier.toml, and the source
#     sha256 quoted in the verifiers README
#
# It runs no code from the checkout. The runtime and creation-code pins depend on the build, so re-pin afterwards:
#   yarn build:airbender-v3-verifier && bash scripts/pin-airbender-v3-verifier.sh "$AIRBENDER_V3_VERIFIER_ANVIL"
# The vendor-airbender-v3-verifier workflow runs both and opens the PR.
#
# Usage: vendor-airbender-v3-verifier.sh AIRBENDER_CHECKOUT UPSTREAM
#   UPSTREAM describes the checkout for the pin, e.g. "matter-labs/zksync-airbender@v0.7.0 (<commit>)".
# Prints "changed" when a vendored file changed and "unchanged" otherwise.
set -euo pipefail

if [ "$#" -ne 2 ] || [ -z "$1" ] || [ -z "$2" ]; then
  echo "usage: $0 AIRBENDER_CHECKOUT UPSTREAM" >&2
  exit 2
fi
upstream_root="$(cd "$1" && pwd)"
upstream="$2"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

UPSTREAM_VERIFIER_PATH="verifier_evm/generated_contracts/ethproofs_soundcalc/merged/src/GkrWhirVerifier.sol"
UPSTREAM_DEBUG_DATA="verifier_evm/debug_data/ethproofs_soundcalc"
VERIFIER="l1-contracts/contracts-vendored/airbender-v3/GkrWhirVerifier.sol"
FIXTURE="l1-contracts/test/foundry/l1/integration/fixtures/airbender-v3/ethproofs_single_tx_calldata.hex"
TEST="l1-contracts/test/foundry/l1/unit/concrete/Verifier/ZKsyncOSAirbenderV3VerifierTest.t.sol"
PIN="tools/verifier-gen/data/airbender_v3_gkr_whir_verifier.toml"
README="l1-contracts/contracts/state-transition/verifiers/README.md"
FOUNDRY_TOML="l1-contracts/foundry.toml"

fail() {
  echo "vendor-airbender-v3-verifier: $*" >&2
  exit 1
}

sha256_of() {
  if command -v sha256sum > /dev/null; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

cd "$repo_root"
for f in "$VERIFIER" "$FIXTURE" "$TEST" "$PIN" "$README" "$FOUNDRY_TOML"; do
  [ -f "$f" ] || fail "$f is missing: this branch does not vendor the Airbender v3 verifier yet"
done
[ "$(grep -c '^\[\[verifier\]\]' "$PIN")" = 1 ] || fail "$PIN must hold exactly one [[verifier]] entry"

up_verifier="$upstream_root/$UPSTREAM_VERIFIER_PATH"
up_calldata="$upstream_root/$UPSTREAM_DEBUG_DATA/single_tx_calldata.hex"
up_mark="$upstream_root/$UPSTREAM_DEBUG_DATA/verified_mark.hex"
for f in "$up_verifier" "$up_calldata" "$up_mark"; do
  [ -f "$f" ] || fail "the checkout has no ${f#"$upstream_root"/}"
done

# The verifier builds under its own Foundry profile with one exact compiler. A new pragma needs a new profile and
# forge pin (.github/airbender-v3-verifier-forge.env), which is a reviewed change, not a vendoring run.
solc="$(awk '/^\[profile\.airbender-v3-verifier\]/{p=1;next} /^\[/{p=0} p && /^solc_version/ {gsub(/[" ]/,"",$0); split($0,a,"="); print a[2]}' "$FOUNDRY_TOML")"
[ -n "$solc" ] || fail "$FOUNDRY_TOML has no solc_version in [profile.airbender-v3-verifier]"
grep -qxF "pragma solidity =${solc};" "$up_verifier" ||
  fail "the upstream verifier does not declare 'pragma solidity =${solc};', which the airbender-v3-verifier profile builds; move the profile and the forge pin first"

# verified_mark.hex is the statement the fixture proves: abi.encode(publicInput, auxInput), 64 bytes in hex.
mark="$(tr -d '[:space:]' < "$up_mark")"
mark="${mark#0x}"
[[ "$mark" =~ ^[0-9a-fA-F]{128}$ ]] || fail "verified_mark.hex is not 64 bytes of hex"
public_input="0x$(tr 'A-F' 'a-f' <<< "${mark:0:64}")"
chain_hash="0x$(tr 'A-F' 'a-f' <<< "${mark:64:64}")"
grep -qE '^[0-9a-fA-F]+[[:space:]]*$' "$up_calldata" || fail "single_tx_calldata.hex is not one line of hex"

old_sha256="$(sha256_of "$VERIFIER")"
before="$(cat "$VERIFIER" "$FIXTURE" "$TEST" | sha256_of /dev/stdin)"

# Byte for byte: no formatting, no header, so the vendored source hashes like upstream's.
cp "$up_verifier" "$VERIFIER"
cp "$up_calldata" "$FIXTURE"
new_sha256="$(sha256_of "$VERIFIER")"
[ "$new_sha256" = "$(sha256_of "$up_verifier")" ] || fail "the copy of the verifier differs from upstream"

set_constant() {
  local name="$1" value="$2" count
  count="$(grep -cE "bytes32 internal constant ${name} = 0x[0-9a-fA-F]{64};" "$TEST")"
  [ "$count" = 1 ] || fail "$TEST must declare $name exactly once (found $count)"
  sed -E -i.bak "s/(bytes32 internal constant ${name} = )0x[0-9a-fA-F]{64};/\1${value};/" "$TEST"
  rm -f "$TEST.bak"
}
set_constant FIXTURE_PUBLIC_INPUT "$public_input"
set_constant FIXTURE_CHAIN_HASH "$chain_hash"

if [ "$old_sha256" != "$new_sha256" ]; then
  if grep -qF "$old_sha256" "$README"; then
    sed -i.bak "s/${old_sha256}/${new_sha256}/g" "$README"
    rm -f "$README.bak"
  else
    echo "vendor-airbender-v3-verifier: $README does not quote the old source sha256; update its provenance by hand" >&2
  fi
fi

# TOML basic strings: the values are quoted with JSON's escaping, which TOML accepts for these characters.
node - "$PIN" source_sha256 "$new_sha256" upstream "$upstream $UPSTREAM_VERIFIER_PATH" <<'JS'
const fs = require("fs");
const [file, ...pairs] = process.argv.slice(2);
let text = fs.readFileSync(file, "utf8");
for (let i = 0; i < pairs.length; i += 2) {
  const [key, value] = [pairs[i], pairs[i + 1]];
  const line = new RegExp(`^${key} = .*$`, "m");
  if (!line.test(text)) throw new Error(`${file} has no ${key}`);
  text = text.replace(line, () => `${key} = ${JSON.stringify(value)}`);
}
fs.writeFileSync(file, text);
JS

after="$(cat "$VERIFIER" "$FIXTURE" "$TEST" | sha256_of /dev/stdin)"
if [ "$before" = "$after" ]; then
  echo unchanged
else
  echo changed
fi

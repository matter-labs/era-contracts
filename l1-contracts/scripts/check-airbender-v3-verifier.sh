#!/usr/bin/env bash
# Checks the imported Airbender v3 L1 verifier artifacts (deploy-scripts/ctm/airbender-v3/) and the
# vendored registry interface (contracts/vendor/airbender-v3/) against zksync-airbender at the commit
# they come from:
#   1. verifier.json, setup.json and IVerificationRegistry.sol are byte-identical to upstream's at
#      that commit, and the latter two have the sha256 verifier.json records;
#   2. upstream's GkrWhirVerifier.sol there has the source sha256 verifier.json records;
#   3. compiling it with the settings verifier.json records yields exactly its creation code and its
#      runtime with the immutables zeroed.
# Requires curl (or AIRBENDER_DIR, a local zksync-airbender clone holding the commit), jq and forge,
# which fetches the recorded solc.
set -euo pipefail

UPSTREAM_REPO="matter-labs/zksync-airbender"
# zksync-airbender#612. Re-point to the merge commit once it lands.
UPSTREAM_COMMIT="811de37bc703e4a7440fa66a1b41b9dc5fa7d7e0"
UPSTREAM_DIR="verifier_evm/generated_contracts/ethproofs_soundcalc/merged"

ARTIFACTS="$(cd "$(dirname "$0")/../deploy-scripts/ctm/airbender-v3" && pwd)"
VENDOR="$(cd "$(dirname "$0")/../contracts/vendor/airbender-v3" && pwd)"
VERIFIER="$ARTIFACTS/verifier.json"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

fetch() {
  if [ -n "${AIRBENDER_DIR:-}" ]; then
    git -C "$AIRBENDER_DIR" show "$UPSTREAM_COMMIT:$UPSTREAM_DIR/$1" >"$2"
  else
    curl -fsSL "https://raw.githubusercontent.com/$UPSTREAM_REPO/$UPSTREAM_COMMIT/$UPSTREAM_DIR/$1" -o "$2"
  fi
}

sha256() {
  if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1
}

for file in verifier.json setup.json; do
  fetch "$file" "$WORK/$file"
  cmp -s "$WORK/$file" "$ARTIFACTS/$file" || {
    echo "$file differs from $UPSTREAM_REPO@$UPSTREAM_COMMIT:$UPSTREAM_DIR/$file" >&2
    exit 1
  }
done

[ "$(sha256 "$ARTIFACTS/setup.json")" = "$(jq -r .setup.sha256 "$VERIFIER")" ] || {
  echo "setup.json does not match verifier.json's setup.sha256" >&2
  exit 1
}

SOURCE="$(jq -r .source.path "$VERIFIER")"
INTERFACE="$(jq -r .interface.path "$VERIFIER")"
mkdir -p "$WORK/build/$(dirname "$SOURCE")" "$WORK/build/$(dirname "$INTERFACE")"
fetch "$SOURCE" "$WORK/build/$SOURCE"
fetch "$INTERFACE" "$WORK/build/$INTERFACE"
cmp -s "$WORK/build/$INTERFACE" "$VENDOR/$(basename "$INTERFACE")" || {
  echo "contracts/vendor/airbender-v3/$(basename "$INTERFACE") differs from upstream's $INTERFACE" >&2
  exit 1
}
[ "$(sha256 "$WORK/build/$INTERFACE")" = "$(jq -r .interface.sha256 "$VERIFIER")" ] || {
  echo "$INTERFACE does not match verifier.json's interface.sha256" >&2
  exit 1
}
[ "$(sha256 "$WORK/build/$SOURCE")" = "$(jq -r .source.sha256 "$VERIFIER")" ] || {
  echo "$SOURCE does not match verifier.json's source.sha256" >&2
  exit 1
}

jq -r '.compiler | "[profile.default]
src = \"src\"
out = \"out\"
libs = []
auto_detect_solc = false
solc_version = \"\(.solc_version)\"
evm_version = \"\(.evm_version)\"
via_ir = \(.via_ir)
optimizer = \(.optimizer)
optimizer_runs = \(.optimizer_runs)
cbor_metadata = \(.cbor_metadata)
bytecode_hash = \"\(.bytecode_hash)\""' "$VERIFIER" >"$WORK/build/foundry.toml"
(cd "$WORK/build" && FOUNDRY_PROFILE=default forge build --quiet)

CONTRACT="$(jq -r .contract "$VERIFIER")"
BUILT="$WORK/build/out/$(basename "$SOURCE")/$CONTRACT.json"
[ "$(jq -r .bytecode.object "$BUILT")" = "$(jq -r .creation_code "$VERIFIER")" ] || {
  echo "the rebuilt creation code differs from verifier.json's creation_code" >&2
  exit 1
}
[ "$(jq -r .deployedBytecode.object "$BUILT")" = "$(jq -r .runtime_code_immutables_zeroed "$VERIFIER")" ] || {
  echo "the rebuilt runtime differs from verifier.json's runtime_code_immutables_zeroed" >&2
  exit 1
}
echo "verifier.json and setup.json are $UPSTREAM_REPO@$UPSTREAM_COMMIT's, and its source rebuilds to them."

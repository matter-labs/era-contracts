#!/usr/bin/env bash
# Installs the forge and anvil pinned in .github/airbender-v3-verifier-forge.env into <dest-dir> and prints the forge
# path (anvil sits beside it). An install already there is reused. Only those two are extracted and foundryup is
# never run, so the Foundry toolchain on PATH stays untouched.
#
# Usage: install-airbender-v3-verifier-forge.sh <dest-dir>
set -euo pipefail

if [ "$#" -ne 1 ] || [ -z "$1" ]; then
  echo "usage: $0 <dest-dir>" >&2
  exit 2
fi
dest="$1"

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=.github/airbender-v3-verifier-forge.env
. "$repo_root/.github/airbender-v3-verifier-forge.env"

platform="$(uname -s)/$(uname -m)"
case "$platform" in
  Linux/x86_64)
    asset="$AIRBENDER_V3_VERIFIER_FORGE_ASSET_LINUX_AMD64"
    expected_sha256="$AIRBENDER_V3_VERIFIER_FORGE_SHA256_LINUX_AMD64"
    ;;
  Darwin/arm64)
    asset="$AIRBENDER_V3_VERIFIER_FORGE_ASSET_DARWIN_ARM64"
    expected_sha256="$AIRBENDER_V3_VERIFIER_FORGE_SHA256_DARWIN_ARM64"
    ;;
  *)
    echo "install-airbender-v3-verifier-forge: no pinned asset for $platform (pinned: Linux/x86_64, Darwin/arm64)" >&2
    exit 1
    ;;
esac

# The asset name records the release, so a re-pin installs afresh.
marker="$dest/.asset"
if [ -x "$dest/forge" ] && [ -x "$dest/anvil" ] && [ "$(cat "$marker" 2>/dev/null)" = "$asset $expected_sha256" ]; then
  echo "$(cd "$dest" && pwd)/forge"
  exit 0
fi

sha256_of() {
  if command -v sha256sum > /dev/null; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

url="https://github.com/foundry-rs/foundry/releases/download/${AIRBENDER_V3_VERIFIER_FORGE_TAG}/${asset}"
echo "install-airbender-v3-verifier-forge: downloading $url" >&2
curl --fail --location --silent --show-error --retry 3 --output "$work/$asset" "$url"

actual_sha256="$(sha256_of "$work/$asset")"
if [ "$actual_sha256" != "$expected_sha256" ]; then
  echo "install-airbender-v3-verifier-forge: sha256 mismatch for $asset: got $actual_sha256, pinned $expected_sha256" >&2
  exit 1
fi

mkdir -p "$work/extract" "$dest"
tar -xzf "$work/$asset" -C "$work/extract" forge anvil
install -m 0755 "$work/extract/forge" "$dest/forge"
install -m 0755 "$work/extract/anvil" "$dest/anvil"
echo "$asset $expected_sha256" > "$marker"
echo "$(cd "$dest" && pwd)/forge"

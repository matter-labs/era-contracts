#!/usr/bin/env bash
# Builds the vendored Airbender v3 GkrWhirVerifier (Foundry profile `airbender-v3-verifier`) with the forge pinned in
# .github/airbender-v3-verifier-forge.env: `$AIRBENDER_V3_VERIFIER_FORGE` when set, else an install cached under
# `${XDG_CACHE_HOME:-$HOME/.cache}/era-contracts/`.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
forge_bin="${AIRBENDER_V3_VERIFIER_FORGE:-}"
if [ -z "$forge_bin" ]; then
  # shellcheck source=.github/airbender-v3-verifier-forge.env
  . ../.github/airbender-v3-verifier-forge.env
  forge_bin="$(bash scripts/install-airbender-v3-verifier-forge.sh \
    "${XDG_CACHE_HOME:-$HOME/.cache}/era-contracts/airbender-v3-verifier-forge-${AIRBENDER_V3_VERIFIER_FORGE_TAG}")"
fi
FOUNDRY_PROFILE=airbender-v3-verifier "$forge_bin" build

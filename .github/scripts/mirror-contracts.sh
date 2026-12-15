#!/usr/bin/env bash
# Run from a fresh full checkout of the destination. Never check out or run upstream code.
set -euo pipefail

branches=(main draft/v0.34.0 draft-v34-era-only)
fetch_specs=()
updates=()
for branch in "${branches[@]}"; do
  fetch_specs+=("refs/heads/$branch:refs/remotes/public/$branch")
done
git fetch --no-tags --no-recurse-submodules public "${fetch_specs[@]}"

for branch in "${branches[@]}"; do
  current=$(git rev-parse --verify "refs/remotes/origin/$branch^{commit}")
  source=$(git rev-parse --verify "refs/remotes/public/$branch^{commit}")
  if [[ "$current" == "$source" ]]; then
    continue
  fi
  if ! git merge-base --is-ancestor "$current" "$source"; then
    echo "::error::Cannot fast-forward $branch from $current to $source. Inspect both repositories." >&2
    exit 1
  fi
  updates+=("$source:refs/heads/$branch")
done

# A missing or divergent branch fails the whole run. Never push an empty refspec list.
if (( ${#updates[@]} )); then
  git push --atomic --no-follow-tags --recurse-submodules=no origin "${updates[@]}"
fi

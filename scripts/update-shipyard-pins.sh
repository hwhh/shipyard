#!/usr/bin/env bash
set -euo pipefail

repo_root=${1:?usage: update-shipyard-pins.sh <repo-root> <40-character-shipyard-sha>}
target_sha=${2:?usage: update-shipyard-pins.sh <repo-root> <40-character-shipyard-sha>}

[[ "$target_sha" =~ ^[0-9a-f]{40}$ ]] || {
  echo "error: target must be a full 40-character lowercase commit SHA" >&2
  exit 1
}
test -d "$repo_root/.github/workflows" || {
  echo "error: $repo_root has no .github/workflows directory" >&2
  exit 1
}

shipyard_pattern="uses:[[:space:]]*['\\\"]?hwhh/shipyard/"
references=$(grep -RInE --include='*.yml' --include='*.yaml' \
  "$shipyard_pattern" "$repo_root/.github/workflows" || true)
test -n "$references" || {
  echo "error: $repo_root has no Shipyard reusable-workflow references" >&2
  exit 1
}

reference_count=$(printf '%s\n' "$references" | wc -l | tr -d ' ')
while IFS= read -r workflow; do
  TARGET_SHA=$target_sha perl -pi -e \
    's{(uses:\s*["\x27]?hwhh/shipyard/[^@\s"\x27]+@)[^\s#"\x27]+}{$1$ENV{TARGET_SHA}}g' \
    "$workflow"
done < <(find "$repo_root/.github/workflows" -type f \( -name '*.yml' -o -name '*.yaml' \) -print | sort)

invalid=$(grep -RInE --include='*.yml' --include='*.yaml' \
  "$shipyard_pattern" "$repo_root/.github/workflows" \
  | grep -Ev "@${target_sha}([[:space:]#\"']|$)" || true)
if [ -n "$invalid" ]; then
  echo "error: one or more Shipyard references were not normalized to $target_sha" >&2
  printf '%s\n' "$invalid" >&2
  exit 1
fi

echo "normalized $reference_count Shipyard reference(s) to $target_sha"

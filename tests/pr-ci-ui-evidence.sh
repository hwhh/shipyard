#!/usr/bin/env bash
# The ui-evidence step is advisory: a UI change must pass with or without screenshots.
set -euo pipefail

workflow="${1:-.github/workflows/pr-ci.yml}"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/shipyard-ui-evidence-test.XXXXXX")"
trap 'rm -rf -- "$scratch"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com

scripts/extract-inline-block.sh "$workflow" "UI EVIDENCE" > "$scratch/step.sh"

repo="$scratch/repo"
git init -q "$repo"
git -C "$repo" commit -q --allow-empty -m base
base="$(git -C "$repo" rev-parse HEAD)"
mkdir "$repo/App"
echo ui > "$repo/App/View.swift"
git -C "$repo" add App
git -C "$repo" commit -q -m ui
head="$(git -C "$repo" rev-parse HEAD)"

# A run step without `shell:` runs as `bash -e {0}` on the runner.
expect() {
  local body="$1" want="$2" out
  out="$(cd "$repo" && UI_PATHS='App/**' BASE_SHA="$base" HEAD_SHA="$head" PR_BODY="$body" bash -e "$scratch/step.sh")" ||
    { printf 'ui-evidence step exited %s for body %q:\n%s\n' "$?" "$body" "$out" >&2; exit 1; }
  [[ "$out" == *"$want"* ]] || { printf 'ui-evidence output lacks %q:\n%s\n' "$want" "$out" >&2; exit 1; }
}

expect 'No screenshots here.' '::warning::ui-evidence (advisory)'
expect $'Before ![before](https://example.com/b.png)\nAfter ![after](https://example.com/a.png)' \
  'found 2 embedded screenshot(s)'

echo "pr-ci ui-evidence: ok"

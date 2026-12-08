#!/usr/bin/env bash
# Picks Shipyard SHAs for the staged rollout. Prints one SHA on stdout or nothing; reasons go to stderr.
#   canary-target --current <pin>  newest origin/main commit after <pin> that consumers would see
#   canary-pin <checkout-dir>      the single Shipyard pin of every hwhh/shipyard call in that checkout
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SHIPYARD_GIT=${SHIPYARD_GIT:-$ROOT}

# Shipyard-only paths: tests, runner-host files, docs and the rollout machinery itself. A commit touching
# only these changes nothing a consumer pins; no reusable workflow reads docs/ or tests/. Globs use pathspec
# glob magic, so '*.md' matches top-level files only. Kept here, not read from a workflow
# paths-ignore list, because the rollout runs from the operator's deployment repo.
# The deleted paths stay listed: git matches a deletion by path, so without them the commit that removed
# them would count as a consumer change.
LOCAL_ONLY=(
  .github/actionlint.yaml
  .github/workflows/ci.yml
  .github/workflows/ci-box-probe.yml
  .github/workflows/review.yml
  .github/workflows/rollout-consumers.yml
  '*.md'
  'docs/**'
  'cmd/ci-build-worker/**'
  config/ci-deploy-repos.json
  config/ci-fresh-repos.json
  config/shipyard-consumers.json
  scripts/bootstrap-project.sh
  scripts/ci-box-host.sh
  scripts/ci-build-vm-image.sh
  scripts/ci-fresh-image.sh
  scripts/ci-fresh-job.sh
  scripts/ci-fresh-pool.py
  scripts/ci_fresh_reader.py
  scripts/qualify-rollout-app.py
  scripts/register-runner.sh
  scripts/rollout-consumers.sh
  scripts/rollout-ruby.sh
  scripts/rollout-target.sh
  scripts/setup-ci-cache.sh
  scripts/setup-ruleset.sh
  scripts/stage-deploy-release.sh
  scripts/update-shipyard-pins.sh
  'templates/shipyard-*.service'
  'tests/**'
)

usage() {
  echo "usage: rollout-target.sh canary-target --current <40-character-sha> | canary-pin <checkout-dir>" >&2
  exit 1
}
die() { echo "error: $*" >&2; exit 1; }
sy() { git -C "$SHIPYARD_GIT" "$@"; }

require_main() {
  [ "$(sy rev-parse --is-shallow-repository 2>/dev/null)" = false ] \
    || die "$SHIPYARD_GIT is a shallow or missing Shipyard checkout; fetch the full history first"
  sy rev-parse -q --verify refs/remotes/origin/main >/dev/null \
    || die "origin/main is unavailable in $SHIPYARD_GIT; fetch the full Shipyard history first"
}

on_main() { # REF: a lowercase 40-hex commit reachable from origin/main
  [[ "$1" =~ ^[0-9a-f]{40}$ ]] && sy cat-file -e "$1^{commit}" 2>/dev/null \
    && sy merge-base --is-ancestor "$1" refs/remotes/origin/main
}

canary_target() {
  [ "$#" -eq 2 ] && [ "$1" = --current ] || usage
  local pin=$2 excludes=() path target
  require_main
  [[ "$pin" =~ ^[0-9a-f]{40}$ ]] || die "--current $pin is not a full 40-character lowercase SHA"
  sy cat-file -e "$pin^{commit}" 2>/dev/null || die "--current $pin is not a commit in $SHIPYARD_GIT"
  sy merge-base --is-ancestor "$pin" refs/remotes/origin/main || die "--current $pin is not reachable from origin/main"
  for path in "${LOCAL_ONLY[@]}"; do excludes+=(":(top,glob,exclude)$path"); done
  # --ancestry-path keeps only descendants of the pin, so a side-branch commit merged after it is never the
  # target; its merge commit is, because merges are compared only with parents on that path.
  target=$(sy log -1 --format=%H --ancestry-path "$pin..refs/remotes/origin/main" -- ':(top)' "${excludes[@]}")
  if [ -z "$target" ]; then
    echo "up to date: no consumer-relevant Shipyard commit after $pin" >&2
    return 0
  fi
  echo "$target"
}

# The strict loader pr-review.yml uses for pins (tests/pin-loader.sh keeps its two copies identical).
pin_loader() {
  bash "$ROOT/scripts/extract-inline-block.sh" "$ROOT/.github/workflows/pr-review.yml" "PIN REACHABILITY" \
    | awk '/^cat > "\$tmp\/pin-loader.rb" <<.RUBY.$/ { in_loader = 1; next } /^RUBY$/ { in_loader = 0 } in_loader'
}

canary_pin() {
  [ "$#" -eq 1 ] || usage
  local workflows=$1/.github/workflows loader files file pins ref found=
  [ -d "$workflows" ] || die "$workflows does not exist"
  require_main
  loader=$(pin_loader)
  [ -n "$loader" ] || die "cannot extract the pin loader from pr-review.yml"
  # Listed up front so a failed listing is fatal rather than a pin from a partial list. A path with a
  # newline splits into paths that do not exist, which the read below refuses.
  files=$(find "$workflows" -type f \( -name '*.yml' -o -name '*.yaml' \) | LC_ALL=C sort) \
    || die "cannot list $workflows"
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    pins=$(LC_ALL=C "$ROOT/scripts/rollout-ruby.sh" -e "$loader" pins base < "$file" 2>&1) \
      || die "$file: $pins"
    while IFS=$'\t' read -r _ ref; do
      [ -n "$ref" ] || continue
      on_main "$ref" || die "$file: hwhh/shipyard@$ref is not a 40-hex commit on Shipyard's origin/main"
      [ -z "$found" ] || [ "$ref" = "${found%%$'\t'*}" ] \
        || die "$file: pins Shipyard $ref but ${found#*$'\t'} pins ${found%%$'\t'*}"
      found=$ref$'\t'$file
    done <<< "$pins"
  done <<< "$files"
  [ -n "$found" ] || die "$workflows: no hwhh/shipyard reusable-workflow call"
  echo "${found%%$'\t'*}"
}

case "${1:-}" in
  canary-target) shift; canary_target "$@" ;;
  canary-pin) shift; canary_pin "$@" ;;
  *) usage ;;
esac

#!/usr/bin/env bash
# Complete a Box02 release directory whose ci-build-worker is already built (docs/SELF_HOSTED_RUNNERS.md).
# Usage: SHIPYARD_DEPLOY_POLICY=<private deployment repo>/ci-deploy-policy.json \
#        SHIPYARD_DEPLOY_REPOS=<private deployment repo>/rosters/ci-deploy-repos.json scripts/stage-deploy-release.sh RELEASE_DIR
# The worker reads ci-deploy-policy.json beside its executable and admits nothing without it.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
release=${1:?usage: SHIPYARD_DEPLOY_POLICY=FILE SHIPYARD_DEPLOY_REPOS=FILE $0 RELEASE_DIR}
policy=${SHIPYARD_DEPLOY_POLICY:-}
[[ -n "$policy" && -f "$policy" && -s "$policy" ]] || {
  echo "SHIPYARD_DEPLOY_POLICY must name the deployment repo's non-empty ci-deploy-policy.json" >&2
  exit 1
}
repos=${SHIPYARD_DEPLOY_REPOS:-}
[[ -n "$repos" && -f "$repos" && -s "$repos" ]] || {
  echo "SHIPYARD_DEPLOY_REPOS must name the deployment repo's non-empty ci-deploy-repos.json" >&2
  exit 1
}
jq -se 'length == 1 and (.[0] | type == "array" and length > 0 and all(.[]; type == "string" and test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")))' "$repos" >/dev/null 2>&1 || {
  echo "SHIPYARD_DEPLOY_REPOS must hold exactly one JSON array of owner/name strings" >&2
  exit 1
}
[[ -x "$release/ci-build-worker" ]] || { echo "build ci-build-worker into $release first" >&2; exit 1; }
install -m 0755 "$ROOT/scripts/ci-fresh-job.sh" "$ROOT/scripts/ci-fresh-pool.py" "$release/"
install -m 0644 "$ROOT/scripts/ci_fresh_reader.py" "$release/"
install -m 0644 "$repos" "$release/ci-deploy-repos.json"
install -m 0644 "$policy" "$release/ci-deploy-policy.json"

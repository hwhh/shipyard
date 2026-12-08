#!/usr/bin/env bash
# A Box02 release is staged with the deploy policy beside the worker, and refuses to stage without it.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf -- "$T"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir "$T/release"
printf '#!/bin/sh\n' > "$T/release/ci-build-worker"; chmod +x "$T/release/ci-build-worker"
echo '{"example-org/app":{}}' > "$T/policy.json"
echo '["example-org/app-one"]' > "$T/repos.json"
export SHIPYARD_DEPLOY_REPOS="$T/repos.json"

for bad in "" "$T/absent.json" "$T"; do
  rm -f "$T/release/ci-deploy-policy.json"
  if SHIPYARD_DEPLOY_POLICY="$bad" "$ROOT/scripts/stage-deploy-release.sh" "$T/release" 2>"$T/err"; then fail "staged with policy '$bad'"; fi
  [[ ! -e "$T/release/ci-deploy-policy.json" ]] || fail "policy appeared without a source"
done
: > "$T/empty.json"
if SHIPYARD_DEPLOY_POLICY="$T/empty.json" "$ROOT/scripts/stage-deploy-release.sh" "$T/release" 2>/dev/null; then fail "staged an empty policy"; fi
if env -u SHIPYARD_DEPLOY_POLICY "$ROOT/scripts/stage-deploy-release.sh" "$T/release" 2>/dev/null; then fail "staged with SHIPYARD_DEPLOY_POLICY unset"; fi

for bad in "" "$T/absent.json" "$T/empty.json"; do
  if SHIPYARD_DEPLOY_REPOS="$bad" SHIPYARD_DEPLOY_POLICY="$T/policy.json" "$ROOT/scripts/stage-deploy-release.sh" "$T/release" 2>/dev/null; then fail "staged with repos '$bad'"; fi
done
for malformed in '["example-org/a"] ["example-org/b"]' '[]' '["noslash"]' '{"a":"b/c"}' '[1]'; do
  printf '%s' "$malformed" > "$T/bad-repos.json"
  rm -f "$T/release/ci-deploy-repos.json"
  if SHIPYARD_DEPLOY_REPOS="$T/bad-repos.json" SHIPYARD_DEPLOY_POLICY="$T/policy.json" "$ROOT/scripts/stage-deploy-release.sh" "$T/release" 2>/dev/null; then fail "staged malformed repos $malformed"; fi
  [[ ! -e "$T/release/ci-deploy-repos.json" ]] || fail "roster installed despite malformed input"
done
if env -u SHIPYARD_DEPLOY_REPOS SHIPYARD_DEPLOY_POLICY="$T/policy.json" "$ROOT/scripts/stage-deploy-release.sh" "$T/release" 2>/dev/null; then fail "staged with SHIPYARD_DEPLOY_REPOS unset"; fi

SHIPYARD_DEPLOY_POLICY="$T/policy.json" "$ROOT/scripts/stage-deploy-release.sh" "$T/release"
cmp "$T/repos.json" "$T/release/ci-deploy-repos.json" || fail "repos roster not staged beside the worker"
cmp "$T/policy.json" "$T/release/ci-deploy-policy.json" || fail "policy not staged beside the worker"
for f in ci-fresh-job.sh ci-fresh-pool.py ci_fresh_reader.py ci-deploy-repos.json; do
  [[ -f "$T/release/$f" ]] || fail "$f missing from release"
done

# The fake worker above proves placement only. A real worker must accept the staged policy from any directory.
export GOTOOLCHAIN=local GOWORK=off GOFLAGS=
if [[ "$(go env GOVERSION 2>/dev/null || true)" != go1.27.3 ]]; then
  echo "stage-deploy-release: ok (worker smoke check skipped: needs Go 1.27.3 on PATH)"
  exit 0
fi
mkdir "$T/real"
(cd "$ROOT/cmd/ci-build-worker" && go build -mod=readonly -trimpath -o "$T/real/ci-build-worker" .)
good='{"example-org/app":{"id":1,"branch":"main","workflows":{"auto-fix.yml":{"jobs":["fix"],"events":["workflow_run"],"lane":"ci-deploy-vm-02"}}}}'
smoke() { # policy text -> worker stderr from an unrelated working directory with no credential
  printf '%s' "$1" > "$T/real-policy.json"
  SHIPYARD_DEPLOY_POLICY="$T/real-policy.json" "$ROOT/scripts/stage-deploy-release.sh" "$T/real"
  (cd "$T" && "$T/real/ci-build-worker" deploy-demand example-org/app </dev/null 2>&1 || true)
}
[[ "$(smoke "$good")" == invalid_credential ]] || fail "worker rejected a valid staged policy"
[[ "$(smoke '{')" == invalid_deploy_policy ]] || fail "worker accepted a malformed staged policy"
echo "stage-deploy-release: ok"

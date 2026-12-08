#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# pr-review.yml's publisher is always tested; pr-ci.yml's copy only while it still has one.
if [ -z "${WORKFLOW_FILE:-}" ]; then
  # pr-ci.yml's copy must stay byte-identical to pr-review.yml's for as long as pr-ci.yml has its claude-review job.
  # The job, not the marker text, is the condition, so removing the markers while keeping the job still fails.
  PR_CI_FILE="${PR_CI_WORKFLOW_FILE:-$ROOT/.github/workflows/pr-ci.yml}"
  if grep -q '^  claude-review:' "$PR_CI_FILE"; then
    CMP_DIR=$(mktemp -d)
    trap 'rm -rf "$CMP_DIR"' EXIT
    REVIEW_FILE="${PR_REVIEW_WORKFLOW_FILE:-$ROOT/.github/workflows/pr-review.yml}"
    bash "$ROOT/scripts/extract-inline-block.sh" "$PR_CI_FILE" "REVIEW FINDINGS PUBLISHER" > "$CMP_DIR/pr-ci.sh" &&
      bash "$ROOT/scripts/extract-inline-block.sh" "$REVIEW_FILE" "REVIEW FINDINGS PUBLISHER" > "$CMP_DIR/pr-review.sh" &&
      cmp -s "$CMP_DIR/pr-ci.sh" "$CMP_DIR/pr-review.sh" ||
      { echo "FAIL: pr-ci.yml's REVIEW FINDINGS PUBLISHER is missing or differs from pr-review.yml's while claude-review exists"; exit 1; }
  fi
  for wf in pr-review.yml pr-ci.yml; do
    [ "$wf" = pr-review.yml ] || grep -q 'TESTABLE REVIEW FINDINGS PUBLISHER' "$ROOT/.github/workflows/$wf" || continue
    echo "== $wf =="
    WORKFLOW_FILE="$ROOT/.github/workflows/$wf" bash "${BASH_SOURCE[0]}"
  done
  exit 0
fi
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT

PUBLISHER="$TEST_ROOT/publisher.sh"
awk '
  /# BEGIN TESTABLE REVIEW FINDINGS PUBLISHER/ { capture=1; next }
  /# END TESTABLE REVIEW FINDINGS PUBLISHER/ { capture=0; exit }
  capture { sub(/^          /, ""); print }
' "$WORKFLOW_FILE" > "$PUBLISHER"
[ -s "$PUBLISHER" ] || { echo "FAIL: no REVIEW FINDINGS PUBLISHER block in $WORKFLOW_FILE"; exit 1; }
chmod +x "$PUBLISHER"

TEST_REPO="$TEST_ROOT/repo"
mkdir -p "$TEST_REPO"
git -C "$TEST_REPO" init -q
git -C "$TEST_REPO" config user.email test@example.com
git -C "$TEST_REPO" config user.name "Shipyard Test"
printf 'one\ntwo\nthree\n' > "$TEST_REPO/app.txt"
printf 'steady\n' > "$TEST_REPO/untouched.txt"
git -C "$TEST_REPO" add app.txt untouched.txt
git -C "$TEST_REPO" commit -q -m base
BASE_SHA=$(git -C "$TEST_REPO" rev-parse HEAD)
printf 'one\ntwo changed\nthree\n' > "$TEST_REPO/app.txt"
git -C "$TEST_REPO" add app.txt
git -C "$TEST_REPO" commit -q -m head-one
HEAD_ONE=$(git -C "$TEST_REPO" rev-parse HEAD)

STATE="$TEST_ROOT/state"
RUNNER_TEMP="$TEST_ROOT/runner"
mkdir -p "$STATE" "$RUNNER_TEMP"
bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW_FILE" 'REVIEW COMPARISON' > "$RUNNER_TEMP/check-review-comparison.sh"
printf '[]' > "$STATE/issues.json"
printf '[]' > "$STATE/reviews.json"
printf '[]' > "$STATE/resolved_threads.json"
printf '{"issue":2000,"review":1000}' > "$STATE/counters.json"
: > "$STATE/operations.jsonl"
jq -nc --arg base "$BASE_SHA" --arg head "$HEAD_ONE" '{base:{sha:$base,ref:"main",repo:{id:123}},head:{sha:$head}}' > "$STATE/pr.json"

export PATH="$ROOT/tests/fixtures/bin:$PATH"
export MOCK_GH_STATE="$STATE"
export RUNNER_TEMP GITHUB_RUN_ID=99 GITHUB_RUN_ATTEMPT=1
export REPO=acme/demo PR=7 EVENT_BASE_REF=main EVENT_BASE_REPO_ID=123 EVENT_BASE_SHA="$BASE_SHA" EVENT_HEAD_SHA="$HEAD_ONE"
export GH_TOKEN=mock-github-token REVIEW_THREAD_TOKEN=mock-thread-token
export GITHUB_OUTPUT="$TEST_ROOT/github-output"
export OUTPUT='{"summary":"two findings","findings":[{"fingerprint":"changed-line","severity":"blocking","path":"app.txt","line":2,"body":"Fix the changed line."},{"fingerprint":"integration-point","severity":"blocking","path":"untouched.txt","line":1,"body":"This integration issue is outside the diff."}]}'

invalid_output='{"summary":"bad","findings":[{"fingerprint":"","severity":"blocking","path":"app.txt","line":2,"body":"Must not publish."}]}'
if (cd "$TEST_REPO" && OUTPUT="$invalid_output" bash "$PUBLISHER"); then
  echo "an invalid structured finding was accepted" >&2
  exit 1
fi
test ! -s "$STATE/operations.jsonl"

duplicate_output='{"summary":"bad","findings":[{"fingerprint":"same-bug","severity":"blocking","path":"app.txt","line":2,"body":"one"},{"fingerprint":"same-bug","severity":"blocking","path":"app.txt","line":2,"body":"two"}]}'
if (cd "$TEST_REPO" && OUTPUT="$duplicate_output" bash "$PUBLISHER"); then
  echo "duplicate fingerprints were accepted in one structured review" >&2
  exit 1
fi
test ! -s "$STATE/operations.jsonl"

(cd "$TEST_REPO" && bash "$PUBLISHER")
jq -e 'length == 1 and .[0].path == "app.txt" and .[0].line == 2 and .[0].side == "RIGHT" and (. [0].body | startswith("<!-- shipyard-finding:changed-line -->"))' "$STATE/reviews.json" >/dev/null
jq -e 'length == 1 and (. [0].body | startswith("<!-- shipyard-finding:integration-point -->"))' "$STATE/issues.json" >/dev/null
FIRST_INLINE_ID=$(jq -r '.[0].id' "$STATE/reviews.json")

: > "$STATE/operations.jsonl"
(cd "$TEST_REPO" && bash "$PUBLISHER")
jq -e 'length == 1 and .[0].id == $id' --argjson id "$FIRST_INLINE_ID" "$STATE/reviews.json" >/dev/null
if jq -e 'select(.method == "POST" or .method == "DELETE")' "$STATE/operations.jsonl" >/dev/null; then
  echo "idempotent rerun created or deleted a comment" >&2
  exit 1
fi

export OUTPUT='{"summary":"same anchored finding, renamed","findings":[{"fingerprint":"renamed-changed-line","severity":"blocking","path":"app.txt","line":2,"body":"Fix the same changed line."},{"fingerprint":"integration-point","severity":"blocking","path":"untouched.txt","line":1,"body":"This integration issue is outside the diff."}]}'
(cd "$TEST_REPO" && bash "$PUBLISHER")
jq -e 'length == 1 and .[0].id == $id and (. [0].body | startswith("<!-- shipyard-finding:renamed-changed-line -->"))' \
  --argjson id "$FIRST_INLINE_ID" "$STATE/reviews.json" >/dev/null

export OUTPUT='{"summary":"restore original fingerprint","findings":[{"fingerprint":"changed-line","severity":"blocking","path":"app.txt","line":2,"body":"Fix the changed line."},{"fingerprint":"integration-point","severity":"blocking","path":"untouched.txt","line":1,"body":"This integration issue is outside the diff."}]}'
(cd "$TEST_REPO" && bash "$PUBLISHER")
jq -e 'length == 1 and .[0].id == $id and (. [0].body | startswith("<!-- shipyard-finding:changed-line -->"))' \
  --argjson id "$FIRST_INLINE_ID" "$STATE/reviews.json" >/dev/null

ANCHOR_STATE="$TEST_ROOT/anchor-state"
mkdir -p "$ANCHOR_STATE"
printf '[]' > "$ANCHOR_STATE/issues.json"
printf '[]' > "$ANCHOR_STATE/reviews.json"
printf '{"issue":4000,"review":3000}' > "$ANCHOR_STATE/counters.json"
: > "$ANCHOR_STATE/operations.jsonl"
cp "$STATE/pr.json" "$ANCHOR_STATE/pr.json"
export MOCK_GH_STATE="$ANCHOR_STATE"
export OUTPUT='{"summary":"one anchored finding","findings":[{"fingerprint":"first-at-anchor","severity":"blocking","path":"app.txt","line":2,"body":"First issue."}]}'
(cd "$TEST_REPO" && bash "$PUBLISHER")
FIRST_ANCHOR_ID=$(jq -r '.[0].id' "$ANCHOR_STATE/reviews.json")
export OUTPUT='{"summary":"two anchored findings","findings":[{"fingerprint":"second-at-anchor","severity":"blocking","path":"app.txt","line":2,"body":"Separate second issue."},{"fingerprint":"first-at-anchor","severity":"blocking","path":"app.txt","line":2,"body":"First issue."}]}'
(cd "$TEST_REPO" && bash "$PUBLISHER")
jq -e 'length == 2 and any(.[]; .id == $first and (.body | startswith("<!-- shipyard-finding:first-at-anchor -->"))) and ([.[].id] | unique | length) == 2' \
  --argjson first "$FIRST_ANCHOR_ID" "$ANCHOR_STATE/reviews.json" >/dev/null
export MOCK_GH_STATE="$STATE"

printf 'zero\none\ntwo changed again\nthree\n' > "$TEST_REPO/app.txt"
git -C "$TEST_REPO" add app.txt
git -C "$TEST_REPO" commit -q -m head-two
HEAD_TWO=$(git -C "$TEST_REPO" rev-parse HEAD)
jq -nc --arg base "$BASE_SHA" --arg head "$HEAD_TWO" '{base:{sha:$base,ref:"main",repo:{id:123}},head:{sha:$head}}' > "$STATE/pr.json"
export EVENT_HEAD_SHA="$HEAD_TWO"
export OUTPUT='{"summary":"moved finding","findings":[{"fingerprint":"changed-line","severity":"blocking","path":"app.txt","line":3,"body":"Fix the moved changed line."},{"fingerprint":"integration-point","severity":"blocking","path":"untouched.txt","line":1,"body":"This integration issue is outside the diff."}]}'
export MOCK_FAIL_INLINE_POST=1
if (cd "$TEST_REPO" && bash "$PUBLISHER"); then
  echo "simulated inline failure unexpectedly succeeded" >&2
  exit 1
fi
unset MOCK_FAIL_INLINE_POST
jq -e 'length == 1 and .[0].id == $id and .[0].line == 2' --argjson id "$FIRST_INLINE_ID" "$STATE/reviews.json" >/dev/null

(cd "$TEST_REPO" && bash "$PUBLISHER")
jq -e 'length == 1 and .[0].line == 3 and .[0].id != $old' --argjson old "$FIRST_INLINE_ID" "$STATE/reviews.json" >/dev/null

jq '. + [{"id":2998,"user":{"login":"github-actions[bot]"},"body":"<!-- shipyard-finding: -->\nlegacy malformed marker"},{"id":2999,"user":{"login":"github-actions[bot]"},"body":"<!-- shipyard-finding:changed-line -->\nduplicate"}]' "$STATE/issues.json" > "$STATE/issues.next.json"
mv "$STATE/issues.next.json" "$STATE/issues.json"
(cd "$TEST_REPO" && bash "$PUBLISHER")
jq -s -e '[add[] | select(.body | startswith("<!-- shipyard-finding:changed-line -->"))] | length == 1' "$STATE/issues.json" "$STATE/reviews.json" >/dev/null
jq -s -e '[add[] | select(.body | startswith("<!-- shipyard-finding: -->"))] | length == 0' "$STATE/issues.json" "$STATE/reviews.json" >/dev/null

export OUTPUT='{"summary":"clean","findings":[]}'
(cd "$TEST_REPO" && bash "$PUBLISHER")
jq -e 'all(.[]; (.body | contains("This integration issue is outside the diff.")) and (.body | contains("Resolved by the latest completed Shipyard review")))' "$STATE/issues.json" >/dev/null
jq -e 'all(.[]; (.body | contains("Fix the moved changed line.")) and (.body | contains("Resolved by the latest completed Shipyard review")))' "$STATE/reviews.json" >/dev/null
jq -e 'length == 1 and .[0] == "PRRT_1002"' "$STATE/resolved_threads.json" >/dev/null
jq -s -e 'any(.[]; .endpoint == "graphql" and (.fields.query | contains("resolveReviewThread")) and .token == "mock-thread-token")' "$STATE/operations.jsonl" >/dev/null
jq -s -e 'all(.[] | select(.method == "PATCH"); .token == "mock-github-token")' "$STATE/operations.jsonl" >/dev/null

: > "$STATE/operations.jsonl"
(cd "$TEST_REPO" && bash "$PUBLISHER")
jq -e 'all(.[]; ([.body | splits("Resolved by the latest completed Shipyard review")] | length) == 2)' "$STATE/issues.json" >/dev/null
jq -e 'all(.[]; ([.body | splits("Resolved by the latest completed Shipyard review")] | length) == 2)' "$STATE/reviews.json" >/dev/null
if jq -s -e 'any(.[]; .method == "PATCH" or (.endpoint == "graphql" and (.fields.query | contains("resolveReviewThread"))))' \
  "$STATE/operations.jsonl" >/dev/null; then
  echo "idempotent resolution rewrote a comment or re-resolved its thread" >&2
  exit 1
fi

: > "$STATE/operations.jsonl"
export OUTPUT='{"summary":"finding recurred","findings":[{"fingerprint":"changed-line","severity":"blocking","path":"app.txt","line":3,"body":"Fix the recurring changed line."},{"fingerprint":"integration-point","severity":"blocking","path":"untouched.txt","line":1,"body":"The integration issue recurred."}]}'
(cd "$TEST_REPO" && bash "$PUBLISHER")
jq -e 'length == 0' "$STATE/resolved_threads.json" >/dev/null
jq -e 'all(.[]; (.body | contains("Fix the recurring changed line.")) and (.body | contains("Resolved by the latest completed Shipyard review") | not))' "$STATE/reviews.json" >/dev/null
jq -s -e 'any(.[]; .endpoint == "graphql" and (.fields.query | contains("unresolveReviewThread")))' "$STATE/operations.jsonl" >/dev/null

# A token that can't mutate threads (the Actions GITHUB_TOKEN) must not fail the review.
: > "$STATE/operations.jsonl"
export OUTPUT='{"summary":"clean","findings":[]}'
refused_log="$TEST_ROOT/refused-mutation.log"
(cd "$TEST_REPO" && MOCK_FAIL_THREAD_MUTATION=1 bash "$PUBLISHER") > "$refused_log"
grep -q '^::warning::resolveReviewThread failed for comment ' "$refused_log"
jq -e 'length == 0' "$STATE/resolved_threads.json" >/dev/null
jq -e 'all(.[]; .body | contains("Resolved by the latest completed Shipyard review"))' "$STATE/reviews.json" >/dev/null

: > "$STATE/operations.jsonl"
export GITHUB_OUTPUT="$TEST_ROOT/stale-output"
export EVENT_HEAD_SHA="$HEAD_ONE"
export OUTPUT='{"summary":"stale","findings":[{"fingerprint":"stale-run","severity":"blocking","path":"app.txt","line":3,"body":"Must not publish."}]}'
(cd "$TEST_REPO" && bash "$PUBLISHER")
grep -qx 'stale=true' "$GITHUB_OUTPUT"
if [ -s "$STATE/operations.jsonl" ]; then
  echo "stale run mutated comments" >&2
  exit 1
fi

: > "$STATE/operations.jsonl"
export GITHUB_OUTPUT="$TEST_ROOT/stale-base-output"
export EVENT_HEAD_SHA="$HEAD_TWO" EVENT_BASE_SHA="$HEAD_ONE"
(cd "$TEST_REPO" && bash "$PUBLISHER")
grep -qx 'stale=true' "$GITHUB_OUTPUT"
if [ -s "$STATE/operations.jsonl" ]; then
  echo "stale base run mutated comments" >&2
  exit 1
fi

echo "inline review publisher tests passed"

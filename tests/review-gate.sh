#!/usr/bin/env bash
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# pr-review.yml's gate is always tested; pr-ci.yml's copy only while it still has one. pr-review.yml's gate also
# demands proven pin reachability and a verdict for the current head commit; pr-ci.yml's ignores both.
if [ -z "${WORKFLOW_FILE:-}${GATE_SCRIPT:-}" ]; then
  rc=0
  echo "== pr-review.yml =="; WORKFLOW_FILE="$ROOT/.github/workflows/pr-review.yml" GATE_BINDS_HEAD=1 bash "$0" || rc=1
  # The claude-review job, not the marker text, is the condition, so removing the markers while keeping the job still fails.
  if grep -q '^  claude-review:' "$ROOT/.github/workflows/pr-ci.yml"; then
    echo "== pr-ci.yml =="; WORKFLOW_FILE="$ROOT/.github/workflows/pr-ci.yml" GATE_BINDS_HEAD=0 bash "$0" || rc=1
  fi
  exit "$rc"
fi
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
GATE="${GATE_SCRIPT:-$TMP/gate.sh}"
[ -n "${GATE_SCRIPT:-}" ] || bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW_FILE" "REVIEW GATE" > "$GATE" \
  || { echo "FAIL: cannot extract the REVIEW GATE block"; exit 1; }
BINDS_HEAD="${GATE_BINDS_HEAD:-1}"
failed=0

HEAD=0123456789abcdef0123456789abcdef01234567
OTHER=fedcba9876543210fedcba9876543210fedcba98
CLEAN="{\"summary\":\"ok\",\"sha\":\"$HEAD\",\"findings\":[]}"
verdict() { printf '{"summary":"s","sha":"%s","findings":%s}' "${2:-$HEAD}" "$1"; }
finding() { verdict "[{\"fingerprint\":\"a-bug\",\"severity\":\"$1\",\"path\":\"a\",\"line\":1,\"body\":\"b\"}]"; }

# expect NAME WANT_STATUS WANT_MESSAGE OUTPUT OUTCOME PIN_ONLY [REACHABLE] [HEAD_SHA] [PUBLISH_OUTCOME] [PUBLISH_STALE]
expect() {
  local out status
  out="$(
    if [ "$BINDS_HEAD" -eq 1 ]; then
      printf '%s' "$4" > "$TMP/review-verdict.json"
    else
      export OUTPUT="$4"
    fi
    RUNNER_TEMP="$TMP" REACHABLE="${7-true}" HEAD_SHA="${8-$HEAD}" REVIEW_OUTCOME="$5" PIN_ONLY="$6" \
      PUBLISH_OUTCOME="${9-success}" PUBLISH_STALE="${10-false}" bash -e "$GATE" 2>&1
  )"; status=$?
  if [ "$status" -eq "$2" ] && [[ "$out" == *"$3"* ]]; then
    echo "PASS: $1"
  else
    echo "FAIL: $1 (status $status, want $2; want '$3'; got: $out)"
    failed=1
  fi
}
pass() { expect "$1" 0 "${5:-gate passed}" "$2" "$3" "${4:-false}"; }
fail_with() { expect "$1" 1 "$2" "$3" "$4" "${5:-false}"; }

NO_VERDICT="::error::Claude returned no valid structured verdict"
NO_OUTCOME="::error::Claude review did not complete"

pass "clean verdict" "$CLEAN" success
pass "pin-only bump needs no verdict" "" skipped true "pin-only Shipyard bump"

fail_with "blocking finding" "reviewer found 1 blocking issue(s)" "$(finding blocking)" success
if [ "$BINDS_HEAD" -eq 1 ]; then
  for severity in nit P0 p1 P2 p3 Blocking; do
    fail_with "fresh $severity finding" "$NO_VERDICT" "$(finding "$severity")" success
  done
else
  pass "legacy nit-only verdict" "$(finding nit)" success
  pass "legacy P2 finding" "$(finding P2)" success
  fail_with "legacy P0 finding" "reviewer found 1 blocking" "$(finding P0)" success
  fail_with "legacy P1 finding" "reviewer found 1 blocking" "$(finding p1)" success
fi
fail_with "blocking counted per finding" "reviewer found 2 blocking" \
  "$(verdict '[{"severity":"blocking"},{"severity":"blocking"}]')" success
fail_with "blocking finding with a failed action outcome" "$NO_OUTCOME" "$(finding blocking)" failure

fail_with "empty output" "$NO_VERDICT" "" success
fail_with "null output" "$NO_VERDICT" "null" success
fail_with "findings missing" "$NO_VERDICT" '{"summary":"s"}' success
fail_with "findings an object" "$NO_VERDICT" '{"summary":"s","findings":{}}' success
fail_with "malformed JSON" "$NO_VERDICT" 'not json' success
fail_with "trailing garbage after a verdict" "$NO_VERDICT" "$CLEAN trailing" success
fail_with "two verdicts" "$NO_VERDICT" "$CLEAN $CLEAN" success
fail_with "unknown severity" "$NO_VERDICT" "$(finding critical)" success
fail_with "finding not an object" "$NO_VERDICT" "$(verdict '["blocking"]')" success
fail_with "valid finding hiding an invalid one" "$NO_VERDICT" \
  "$(verdict '[{"severity":"blocking"},{"severity":"bogus"}]')" success

fail_with "failed action with a clean verdict" "$NO_OUTCOME" "$CLEAN" failure
fail_with "skipped review without a pin-only proof" "$NO_OUTCOME" "$CLEAN" skipped
fail_with "outcome unset" "outcome: unset" "$CLEAN" ""
fail_with "pin_only that is not exactly true" "$NO_OUTCOME" "" skipped TRUE

if [ "$BINDS_HEAD" -eq 1 ]; then
  UNPROVEN="::error::Shipyard pin reachability was not proven"
  DIFFERENT="::error::the review verdict is for a different commit"

  ASSIGNMENT_REQUIRED=true ASSIGNMENT_OUTCOME=skipped fail_with "native pin bump cannot skip attestation" \
    "required Lattice assignment" "" skipped true
  ASSIGNMENT_REQUIRED=true ASSIGNMENT_OUTCOME=failure fail_with "clean verdict without native attestation" \
    "required Lattice assignment" "$CLEAN" success
  ASSIGNMENT_REQUIRED=true ASSIGNMENT_OUTCOME=success fail_with "a native receipt alone cannot replace the review" \
    "$NO_OUTCOME" "" skipped true
  expect "pin-only bump with proven pins" 0 "pin-only Shipyard bump" "" skipped true true
  expect "unreachable pins with a clean verdict" 1 "$UNPROVEN" "$CLEAN" success false ""
  expect "reachability unset with a clean verdict" 1 "$UNPROVEN" "$CLEAN" success false false
  expect "reachability not exactly true" 1 "$UNPROVEN" "$CLEAN" success false TRUE
  expect "unreachable pins on a pin-only bump" 1 "$UNPROVEN" "" skipped true ""
  expect "unreachable pins with a failed review" 1 "$UNPROVEN" "" failure false ""

  fail_with "a verdict followed by another JSON object" "$NO_VERDICT" "$CLEAN {}" success
  fail_with "a verdict followed by a scalar" "$NO_VERDICT" "$CLEAN 5" success
  fail_with "another JSON object before the verdict" "$NO_VERDICT" "{} $CLEAN" success
  fail_with "a verdict wrapped in an array" "$NO_VERDICT" "[$CLEAN]" success
  fail_with "verdict for another commit" "$DIFFERENT" "$(verdict '[]' "$OTHER")" success
  fail_with "verdict without a sha" "$DIFFERENT" '{"summary":"s","findings":[]}' success
  fail_with "verdict with a null sha" "$DIFFERENT" '{"summary":"s","sha":null,"findings":[]}' success
  fail_with "verdict with an abbreviated sha" "$DIFFERENT" "$(verdict '[]' "${HEAD:0:7}")" success
  fail_with "blocking verdict for another commit" "$DIFFERENT" "$(verdict '[{"severity":"blocking"}]' "$OTHER")" success
  expect "head commit unresolved" 1 "could not resolve the current PR head commit" "$CLEAN" success false true ""
  expect "head commit not a full sha" 1 "could not resolve the current PR head commit" "$CLEAN" success false true "${HEAD:0:7}"
  expect "head moved on since the verdict" 1 "$DIFFERENT" "$CLEAN" success false true "$OTHER"
  expect "failed publication blocks a clean verdict" 1 "not published" "$CLEAN" success false true "$HEAD" failure false
  expect "stale publication blocks a clean verdict" 1 "not published" "$CLEAN" success false true "$HEAD" success true
  expect "missing freshness proof blocks a clean verdict" 1 "not published" "$CLEAN" success false true "$HEAD" success ""
  expect "pin-only bypass needs no findings publication" 0 "pin-only Shipyard bump" "" skipped true true "$HEAD" skipped ""
fi

exit "$failed"

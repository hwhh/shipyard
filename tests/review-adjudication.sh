#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORKFLOW="${WORKFLOW_FILE:-$ROOT/.github/workflows/pr-review.yml}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export RUNNER_TEMP="$TMP"
export BASE_SHA=0123456789abcdef0123456789abcdef01234567
export HEAD_SHA=fedcba9876543210fedcba9876543210fedcba98
mkdir "$RUNNER_TEMP/pr-data"
history="$RUNNER_TEMP/pr-data/review-history.json"
bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" 'REVIEW VERDICT VALIDATOR' > "$RUNNER_TEMP/check-review-verdict.sh"
bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" 'REVIEW ADJUDICATION' > "$TMP/adjudicate"
bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" 'REVIEW GATE' > "$TMP/gate"
jq -cn --arg base "$BASE_SHA" --arg head "$HEAD_SHA" '
  {base_sha:$base,head_sha:$head,active_blockers:["inline-failure","off-diff"],
   comments:[{kind:"inline",id:4,in_reply_to_id:3,body:"Author says the invalid state cannot occur."},
             {kind:"timeline",id:5,body:("Rebuttal for off-diff on " + $head + ": b resets the state before reading.")}]}
' > "$history"

review() {
  jq -cn --arg head "$HEAD_SHA" --arg base "$BASE_SHA" --arg history_id "$(sha256sum < "$history" | cut -d' ' -f1)" '
    def finding($severity): {fingerprint:"inline-failure",severity:$severity,path:"a",line:2,body:"An exceptional exit leaves invalid state."};
    {sha:$head,base_sha:$base,history_id:$history_id,summary:"Reviewed both claims.",findings:[],
     dispositions:[
       {fingerprint:"inline-failure",decision:"rebutted",reason:"The exceptional exit proved impossible at the caller."},
       {fingerprint:"off-diff",decision:"rebutted",reason:"b resets the state before reading, including its exceptional exit."}
     ]} | '"$1"
}
expect() {
  local label="$1" want_adjudicate="$2" want_gate="$3" reason status=0
  review "$4" > "$RUNNER_TEMP/review-verdict.json"
  bash "$TMP/adjudicate" > "$TMP/log" 2>&1 || status=$?
  if [ "$status" != "$want_adjudicate" ]; then
    echo "FAIL: $label (adjudication status $status, expected $want_adjudicate)" >&2
    cat "$TMP/log" >&2
    exit 1
  fi
  if [ "$status" -eq 0 ]; then
    reason=success
  else
    reason=failure
    grep -q 'review verdict lacks valid dispositions' "$TMP/log"
  fi
  status=0
  REACHABLE=true PIN_ONLY=false REVIEW_OUTCOME="$reason" PUBLISH_OUTCOME=success PUBLISH_STALE=false \
    bash "$TMP/gate" > "$TMP/gate-log" 2>&1 || status=$?
  if [ "$status" != "$want_gate" ]; then
    echo "FAIL: $label (gate status $status, expected $want_gate)" >&2
    cat "$TMP/gate-log" >&2
    exit 1
  fi
  echo "PASS: $label"
}

expect 'both rebuttals explicitly accepted at the current comparison' 0 0 .
expect 'explicit fix with reason' 0 0 '.dispositions[0].decision = "fixed"'
expect 'credible inline defect remains blocking despite the reply' 0 1 '
 .dispositions[0] |= (.decision = "upheld" | .reason = "The retry caller can reach the exceptional exit, contrary to the reply.")
 | .findings = [finding("blocking")]'
expect 'an explicit downgrade cannot produce a fresh nit' 1 1 '.dispositions[0].decision = "downgraded" | .findings = [finding("nit")]'
expect 'empty verdict after rebuttal cannot clear prior blockers' 1 1 '.dispositions = []'
expect 'unavailable evidence for one blocker keeps the partial review from passing' 1 1 '
 del(.dispositions[1]) | .summary = "off-diff needs the missing retry call path."'
expect 'duplicate disposition' 1 1 '.dispositions = [.dispositions[0], .dispositions[0]]'
expect 'unknown disposition fingerprint' 1 1 '.dispositions[0].fingerprint = "another-blocker"'
expect 'unknown decision' 1 1 '.dispositions[0].decision = "ignore"'
expect 'non-substantive blank reason' 1 1 '.dispositions[1].reason = "  \n"'
expect 'unexpected disposition field' 1 1 '.dispositions[1].approved = true'
# shellcheck disable=SC2016 # jq binds the comparison SHAs.
expect 'disposition bound to another head' 1 1 '.sha = $base'
# shellcheck disable=SC2016 # jq binds the comparison SHAs.
expect 'disposition bound to another base' 1 1 '.base_sha = $head'
expect 'disposition bound to earlier history' 1 1 '.history_id = ("f" * 64)'
expect 'upheld blocker omitted from findings' 1 1 '.dispositions[0].decision = "upheld"'
expect 'upheld blocker reported as a nit' 1 1 '.dispositions[0].decision = "upheld" | .findings = [finding("nit")]'
expect 'downgraded blocker omitted from findings' 0 0 '.dispositions[0].decision = "downgraded"'
expect 'rebutted blocker still present as a finding' 1 1 '.findings = [finding("blocking")]'
expect 'fixed blocker still present as a nit' 1 1 '.dispositions[0].decision = "fixed" | .findings = [finding("nit")]'

jq '.active_blockers = []' "$history" > "$TMP/empty"
mv "$TMP/empty" "$history"
expect 'first review needs no dispositions' 0 0 '.dispositions = []'
expect 'first review rejects a fingerprint with a trailing newline' 1 1 '
 .dispositions = [] | .findings = [finding("blocking") | .fingerprint += "\n"]'
expect 'first review still gates new blockers' 0 1 '.dispositions = [] | .findings = [finding("blocking")]'
expect 'first review still returns the required dispositions array' 1 1 'del(.dispositions)'

# Each string includes multi-byte UTF-8 and JSON escapes. The resulting valid verdict is
# larger than a Linux x64 process environment entry even though every field fits the schema.
jq -cn --arg base "$BASE_SHA" --arg head "$HEAD_SHA" '
  {base_sha:$base,head_sha:$head,active_blockers:[range(10;35) | "old-\(.)"]}
' > "$history"
jq -cn --slurpfile history "$history" --arg id "$(sha256sum < "$history" | cut -d' ' -f1)" '
  $history[0].active_blockers as $blockers |
  {sha:$history[0].head_sha,base_sha:$history[0].base_sha,history_id:$id,summary:"25 reviewed blockers",
   findings:[$blockers[] | {fingerprint:.,severity:"blocking",path:"a",line:1,body:("🛰\\\"\n" * 1000)}],
   dispositions:[$blockers[] | {fingerprint:.,decision:"upheld",reason:("🛰\\\"\n" * 500)}]}
' > "$RUNNER_TEMP/codex-verdict.json"
[ "$(wc -c < "$RUNNER_TEMP/codex-verdict.json")" -gt 131072 ]

if [ "$(uname -s)" = Linux ] && [ "$(getconf PAGESIZE)" -eq 4096 ]; then
  python3 - "$RUNNER_TEMP/codex-verdict.json" <<'PYTHON'
import errno
from pathlib import Path
import subprocess
import sys

verdict = Path(sys.argv[1]).read_bytes()
try:
    subprocess.run(["/bin/bash", "-c", ":"], env={b"OUTPUT": verdict}, check=True)
except OSError as error:
    if error.errno != errno.E2BIG:
        raise
    print(f"PASS: Linux rejected the old {len(verdict)}-byte environment handoff with E2BIG")
else:
    raise SystemExit("FAIL: Linux accepted the oversized verdict in its environment")
PYTHON
fi

bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" 'REVIEW MERGE' > "$TMP/merge"
mkdir "$TMP/home"
jq -cs '[{type:"system",subtype:"init",tools:["mcp__shipyard__source"],mcp_servers:[{name:"shipyard",status:"connected"}]},
         {type:"result",subtype:"success",is_error:false,structured_output:.[0]}]' \
  "$RUNNER_TEMP/codex-verdict.json" > "$RUNNER_TEMP/claude-execution-output.json"
for provider in codex claude; do
  rm -f "$RUNNER_TEMP/review-verdict.json"
  : > "$TMP/merge-output"
  if [ "$provider" = codex ]; then
    HOME="$TMP/home" GITHUB_OUTPUT="$TMP/merge-output" CODEX_OUTCOME=success bash "$TMP/merge"
  else
    HOME="$TMP/home" GITHUB_OUTPUT="$TMP/merge-output" CLAUDE_OUTCOME=success \
      CLAUDE_FILE="$RUNNER_TEMP/claude-execution-output.json" bash "$TMP/merge"
  fi
  [ "$(cat "$TMP/merge-output")" = "provider=$provider" ]
  cmp -s "$RUNNER_TEMP/codex-verdict.json" "$RUNNER_TEMP/review-verdict.json"
  bash "$TMP/adjudicate"
  if REACHABLE=true PIN_ONLY=false REVIEW_OUTCOME=success PUBLISH_OUTCOME=success PUBLISH_STALE=false bash "$TMP/gate" > "$TMP/gate-log" ||
    ! grep -q 'reviewer found 25 blocking issue(s)' "$TMP/gate-log"; then
    echo "FAIL: the large verdict must retain all 25 blockers" >&2
    exit 1
  fi
  echo "PASS: $provider's oversized verdict keeps all 25 findings and dispositions through the review gate"
done

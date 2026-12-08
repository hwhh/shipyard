#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORKFLOW="${WORKFLOW_FILE:-$ROOT/.github/workflows/pr-review.yml}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PUBLISHER="$TMP/publisher"
bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" 'REVIEW FINDINGS PUBLISHER' > "$PUBLISHER"

export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME=Fixture GIT_COMMITTER_NAME=Fixture
export GIT_AUTHOR_EMAIL=fixture@example.invalid GIT_COMMITTER_EMAIL=fixture@example.invalid
export REPO=acme/demo PR=7 GITHUB_RUN_ID=1 GITHUB_RUN_ATTEMPT=1
export RUNNER_TEMP="$TMP/runner" GITHUB_OUTPUT="$TMP/output" MOCK_GH_STATE="$TMP/state"
export GH_TOKEN=fixture-token REVIEW_THREAD_TOKEN=fixture-thread-token
export PATH="$ROOT/tests/fixtures/bin:$PATH"

mkdir "$RUNNER_TEMP" "$MOCK_GH_STATE"
git init -q "$TMP/repo"
cd "$TMP/repo"
printf 'before\n' > a
git add a
git commit -qm base
EVENT_BASE_SHA="$(git rev-parse HEAD)"
printf 'before\nafter\n' > a
git commit -qam head
EVENT_HEAD_SHA="$(git rev-parse HEAD)"
export EVENT_BASE_SHA EVENT_HEAD_SHA EVENT_BASE_REF=main EVENT_BASE_REPO_ID=123
bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" 'REVIEW COMPARISON' > "$RUNNER_TEMP/check-review-comparison.sh"
for file in issues reviews resolved_threads; do printf '[]\n' > "$MOCK_GH_STATE/$file.json"; done
printf '{"issue":2000,"review":1000}\n' > "$MOCK_GH_STATE/counters.json"
jq -cn --arg base "$EVENT_BASE_SHA" --arg head "$EVENT_HEAD_SHA"   '{base:{sha:$base,ref:"main",repo:{id:123}},head:{sha:$head}}' > "$MOCK_GH_STATE/pr.json"

publish() {
  OUTPUT="$(jq -cn --arg fp "${2:-one-defect}" --arg severity "$1" --argjson line "${3:-2}" '
    {summary:"fixture",findings:[{fingerprint:$fp,severity:$severity,path:"a",line:$line,body:"A real defect."}]}
  ')" bash "$PUBLISHER"
}
thread_state() {
  jq -e --argjson expected "$1" '. == $expected' "$MOCK_GH_STATE/resolved_threads.json" > /dev/null
}
OUTPUT='{"summary":"Advisory — use the existing reader to avoid a second parser.","findings":[]}' bash "$PUBLISHER"
jq -es 'all(.[]; length == 0)' "$MOCK_GH_STATE/reviews.json" "$MOCK_GH_STATE/issues.json" >/dev/null
if publish nit; then
  echo "FAIL: fresh nits must be rejected before publishing" >&2
  exit 1
fi
if ! jq -e 'length == 0' "$MOCK_GH_STATE/reviews.json" >/dev/null; then
  echo "FAIL: the invalid nit verdict published a comment" >&2
  exit 1
fi
MOCK_FAIL_THREAD_MUTATION=1 REVIEW_THREAD_TOKEN='' publish blocking
echo "PASS: publication rejects fresh nits and posts the material blocker"

# Legacy nit and downgraded blocker threads retain their replies when retired.
jq '. + [{id:1010,user:{login:"contributor"},in_reply_to_id:1001,body:"Rebuttal on the old fingerprint."},
  {id:1020,user:{login:"github-actions[bot]"},path:"a",line:2,side:"RIGHT",
   body:"<!-- shipyard-finding:inline-nit -->\n**[nit]** `a:2` — Legacy inline nit."},
  {id:1021,user:{login:"contributor"},in_reply_to_id:1020,body:"Legacy nit discussion."}]' \
  "$MOCK_GH_STATE/reviews.json" > "$TMP/reviews"
mv "$TMP/reviews" "$MOCK_GH_STATE/reviews.json"
jq -n '[{id:2010,user:{login:"github-actions[bot]"},
  body:"<!-- shipyard-finding:off-diff-nit -->\n**[nit]** `a:1` — Legacy timeline nit."}]' > "$MOCK_GH_STATE/issues.json"
downgraded=$(jq -cn '
  {summary:"fixture", findings:[{fingerprint:"different-defect",severity:"blocking",path:"a",line:2,body:"A new blocker at the same anchor."}],
   dispositions:[{fingerprint:"one-defect",decision:"downgraded",reason:"Only cosmetic output is affected."}]}
')
: > "$MOCK_GH_STATE/operations.jsonl"
if ! MOCK_FAIL_THREAD_MUTATION=1 REVIEW_THREAD_TOKEN='' OUTPUT="$downgraded" bash "$PUBLISHER" > "$TMP/refused" 2>&1 ||
   ! grep -Fq 'resolveReviewThread failed for comment 1001' "$TMP/refused" ||
   ! grep -Fq 'resolveReviewThread failed for comment 1020' "$TMP/refused" ||
   ! thread_state '[]' ||
   ! jq -e '
     length == 5
     and any(.[]; .in_reply_to_id == 1020 and .body == "Legacy nit discussion.")
     and any(.[]; .id == 1002 and (.body | startswith("<!-- shipyard-finding:different-defect -->\n**[blocking]** ")))
     and any(.[]; .id == 1001 and (.body | contains("**[blocking]**")) and
       (.body | contains("Resolved by the latest completed Shipyard review")))
     and any(.[]; .id == 1020 and (.body | contains("Legacy inline nit.")) and
       (.body | contains("Resolved by the latest completed Shipyard review")))
     and any(.[]; .in_reply_to_id == 1001 and .body == "Rebuttal on the old fingerprint.")
   ' "$MOCK_GH_STATE/reviews.json" >/dev/null ||
   ! jq -e '
     length == 1 and .[0].id == 2010 and (.[0].body | contains("Resolved by the latest completed Shipyard review"))
   ' "$MOCK_GH_STATE/issues.json" >/dev/null ||
   ! jq -se '[.[] | select(.method == "POST" or .method == "DELETE") | .method] == ["POST"]' \
     "$MOCK_GH_STATE/operations.jsonl" >/dev/null; then
  echo "FAIL: legacy nits and downgraded blockers must retire without a thread token or losing replies" >&2
  cat "$TMP/refused" >&2
  exit 1
fi
echo "PASS: denied legacy thread retirement preserves replies and never publishes individual nits"

# Continue with the original blocker and its reply for the deduplication cases.
jq 'map(select(.id != 1020 and .id != 1021))' "$MOCK_GH_STATE/reviews.json" > "$TMP/reviews"
mv "$TMP/reviews" "$MOCK_GH_STATE/reviews.json"
printf '[]\n' > "$MOCK_GH_STATE/issues.json"
publish blocking different-defect
jq -e '
  length == 3
  and any(.[]; .id == 1001 and (.body | startswith("<!-- shipyard-finding:one-defect -->"))
            and (.body | contains("Resolved by the latest completed Shipyard review")))
  and any(.[]; .in_reply_to_id == 1001 and (.body | contains("Rebuttal on the old fingerprint.")))
  and any(.[]; .id != 1001 and (.body | startswith("<!-- shipyard-finding:different-defect -->")))
' "$MOCK_GH_STATE/reviews.json" >/dev/null
thread_state '["PRRT_1001"]'
echo "PASS: an anchor with replies retains its original fingerprint and discussion"

# Move a still-blocking fingerprint out of the diff while a reply is attached.
publish blocking one-defect
thread_state '["PRRT_1002"]'
publish blocking one-defect 1
moved_root_is_archived() {
  jq -e '
    length == 3 and any(.[]; .id == 1001 and (.body | startswith("<!-- shipyard-finding:one-defect -->"))
      and (.body | contains("Superseded by a newer Shipyard finding")))
    and any(.[]; .in_reply_to_id == 1001 and .body == "Rebuttal on the old fingerprint.")
  ' "$MOCK_GH_STATE/reviews.json" >/dev/null &&
  jq -e 'length == 1 and (.[0].body | startswith("<!-- shipyard-finding:one-defect -->\n**[blocking]** "))'     "$MOCK_GH_STATE/issues.json" >/dev/null
}
if ! moved_root_is_archived; then
  echo "FAIL: moving a blocker off diff lost its archived root or reply" >&2
  exit 1
fi
thread_state '["PRRT_1002","PRRT_1001"]'
publish blocking one-defect 1
moved_root_is_archived
echo "PASS: moving a blocker off diff preserves its discussion and archives the old root"

# A duplicate absent from the verdict must preserve its discussion during cleanup too.
jq '. + [{id:2009,user:{login:"github-actions[bot]"},
  body:"<!-- shipyard-finding:different-defect -->\n**[blocking]** `a:1` — Duplicate old finding."}]'   "$MOCK_GH_STATE/issues.json" > "$TMP/issues"
mv "$TMP/issues" "$MOCK_GH_STATE/issues.json"
jq '. + [{id:1011,user:{login:"github-actions[bot]"},in_reply_to_id:1002,body:"Prior automated feedback."}]'   "$MOCK_GH_STATE/reviews.json" > "$TMP/reviews"
mv "$TMP/reviews" "$MOCK_GH_STATE/reviews.json"
publish blocking one-defect 1
jq -e '
  length == 4 and any(.[]; .id == 1002 and (.body | contains("Superseded by a newer Shipyard finding")))
  and any(.[]; .in_reply_to_id == 1002 and .body == "Prior automated feedback.")
' "$MOCK_GH_STATE/reviews.json" >/dev/null
echo "PASS: duplicate cleanup preserves a root with an automated reply"

publish blocking one-defect
publish blocking one-defect
jq -e '
  any(.[]; .id == 1001 and (.body | contains("Superseded by a newer Shipyard finding")))
  and any(.[]; .in_reply_to_id == 1001 and .body == "Rebuttal on the old fingerprint.")
  and ([.[] | select(.body | startswith("<!-- shipyard-finding:one-defect -->") and
    (contains("Superseded by a newer Shipyard finding") | not)) | .id] == [1003])
' "$MOCK_GH_STATE/reviews.json" >/dev/null
jq -e 'all(.[]; .body | startswith("<!-- shipyard-finding:one-defect -->") | not)' \
  "$MOCK_GH_STATE/issues.json" >/dev/null
echo "PASS: returning inline creates one active root and preserves the archived discussion"

# Exercise the actual step, including its file load, with a verdict too large for Linux env.
awk '
  /^      - name: Upsert review findings$/ { step = 1; next }
  step && /^      - / { exit }
  step && /^        run: \|$/ { script = 1; next }
  script { sub(/^          /, ""); print }
' "$WORKFLOW" > "$PUBLISHER"
[ -s "$PUBLISHER" ]
mkdir "$RUNNER_TEMP/pr-data"
bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" 'REVIEW HISTORY' > "$RUNNER_TEMP/collect-review-history.sh"
for file in issues reviews resolved_threads; do printf '[]\n' > "$MOCK_GH_STATE/$file.json"; done
BASE_SHA="$EVENT_BASE_SHA" HEAD_SHA="$EVENT_HEAD_SHA" bash "$RUNNER_TEMP/collect-review-history.sh" \
  "$RUNNER_TEMP/pr-data/review-history.json"
jq -cn '
  {summary:"large file fixture",findings:[
    range(10;35) | {fingerprint:"large-\(.)",severity:"blocking",path:"off-diff",line:1,body:("🛰\\\"\n" * 999 + "🛰\\\"!")}
  ]}
' > "$RUNNER_TEMP/review-verdict.json"
[ "$(wc -c < "$RUNNER_TEMP/review-verdict.json")" -gt 131072 ]
base_advance=$(git commit-tree "$EVENT_BASE_SHA^{tree}" -p "$EVENT_BASE_SHA" -m unrelated-base-advance)
jq --arg base "$base_advance" '.base.sha = $base' "$MOCK_GH_STATE/pr.json" > "$TMP/pr.json"
mv "$TMP/pr.json" "$MOCK_GH_STATE/pr.json"
OUTPUT=exported-fixture bash "$PUBLISHER"
grep -qx 'stale=false' "$GITHUB_OUTPUT"
jq -e --arg base "$EVENT_BASE_SHA" --arg head "$EVENT_HEAD_SHA" '
  all(.[]; .body | endswith("<!-- shipyard-reviewed:" + $base + ":" + $head + " -->"))
' "$MOCK_GH_STATE/issues.json" >/dev/null
jq -e 'length == 25 and all(.[]; .body | contains("🛰\\\"\n🛰\\\""))' "$MOCK_GH_STATE/issues.json" >/dev/null
echo "PASS: the publisher starts with bounded environment and carries all 25 large escaped findings to GitHub"

# A contributor closed an active blocker in the UI. GitHub refuses to reopen it with the default token.
printf '["PRRT_1001"]\n' > "$MOCK_GH_STATE/resolved_threads.json"
jq -n '[{id:1001,user:{login:"github-actions[bot]"},created_at:"t",updated_at:"t",path:"a",line:2,side:"RIGHT",
  body:"<!-- shipyard-finding:one-defect -->\n**[blocking]** `a:2` — Still reachable."}]' > "$MOCK_GH_STATE/reviews.json"
jq -n '[{id:2030,user:{login:"github-actions[bot]"},created_at:"t",updated_at:"t",
  body:"<!-- shipyard-review -->\nEarlier review"}]' > "$MOCK_GH_STATE/issues.json"
export BASE_SHA="$EVENT_BASE_SHA" HEAD_SHA="$EVENT_HEAD_SHA"
history="$RUNNER_TEMP/pr-data/review-history.json"
bash "$RUNNER_TEMP/collect-review-history.sh" "$history"
jq -cn --arg sha "$HEAD_SHA" --arg base "$BASE_SHA" --arg id "$(sha256sum < "$history" | cut -d' ' -f1)" '
  {sha:$sha,base_sha:$base,history_id:$id,summary:"Blocker still applies.",findings:[
    {fingerprint:"one-defect",severity:"blocking",path:"a",line:2,body:"The retry still reaches this path."}],
   dispositions:[{fingerprint:"one-defect",decision:"upheld",reason:"The retry bypasses the check."}]}' > "$RUNNER_TEMP/review-verdict.json"
bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" 'REVIEW VERDICT VALIDATOR' > "$RUNNER_TEMP/check-review-verdict.sh"
bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" 'REVIEW ADJUDICATION' | bash
if ! MOCK_FAIL_THREAD_MUTATION=1 REVIEW_THREAD_TOKEN="$GH_TOKEN" bash "$PUBLISHER" > "$TMP/upheld" 2>&1; then
  echo "FAIL: denied reopening aborted publication of an upheld blocker" >&2
  cat "$TMP/upheld" >&2
  exit 1
fi
grep -Fq 'unresolveReviewThread failed for comment 1001' "$TMP/upheld"
jq -e 'length == 1 and .[0].id == 1001 and (.[0].body | contains("The retry still reaches this path."))' "$MOCK_GH_STATE/reviews.json" >/dev/null
thread_state '["PRRT_1001"]'
export PUBLISH_OUTCOME=success REVIEW_OUTCOME=success PIN_ONLY=false REACHABLE=true
bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" 'REVIEW STICKY FORMAT' > "$RUNNER_TEMP/review-sticky.jq"
bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" 'REVIEW STICKY' | PROVIDER=codex CODEX_USAGE=headroom CLAUDE_USAGE=headroom bash
jq -e '.[0].body | contains("Blocker still applies.") and contains("**upheld**") and contains("The retry still reaches this path.")' \
  "$MOCK_GH_STATE/issues.json" >/dev/null
bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" 'REVIEW GATE' > "$TMP/gate"
if PUBLISH_STALE=false bash "$TMP/gate" > "$TMP/gate-log" 2>&1 || ! grep -q 'found 1 blocking issue' "$TMP/gate-log"; then
  echo "FAIL: the gate must report the upheld blocker after publication" >&2
  exit 1
fi
echo "PASS: denied reopening publishes the upheld blocker and sticky disposition, and the gate blocks"

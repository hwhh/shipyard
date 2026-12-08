#!/usr/bin/env bash
# Checks for templates/auto-fix.yml: static shape (triggers, job if:, no ${{ }} in run: scripts)
# and the prep script's decisions, run behaviourally against a stub gh.
set -euo pipefail
cd "$(dirname "$0")/.."
f=templates/auto-fix.yml
fail() { echo "FAIL: $*" >&2; exit 1; }

grep -qE '^    workflows: \["pr", "review"\]$' "$f" || fail "workflow_run.workflows must list pr and review"
grep -q "workflow_run.name == 'review' && github.event.workflow_run.event == 'pull_request_target'" "$f" \
  || fail "review path must require pull_request_target"
grep -q "workflow_run.name == 'pr' && github.event.workflow_run.event == 'pull_request'" "$f" \
  || fail "pr path must require pull_request"
grep -q "workflow_run.conclusion == 'failure'" "$f" || fail "autonomous path must require failure"
grep -q 'workflow_run.pull_requests\[0\].number' "$f" || fail "PR number must prefer pull_requests[0]"
grep -q 'workflow_run.head_branch' "$f" && fail "head_branch is the PR branch, not a PR number; resolve the PR by number or head sha"
grep -q 'contains(fromJSON(.\["OWNER","MEMBER","COLLABORATOR"\].), github.event.comment.author_association)' "$f" \
  || fail "manual @claude fix must be restricted to OWNER/MEMBER/COLLABORATOR in the job if:"
grep -q "case \",\$LABELS,\" in \*,auto-fix,\*)" "$f" || fail "autonomous path must require the auto-fix label"

# The agent receives the reply protocol in the real Claude action input.
ruby -ryaml -e '
  job = YAML.safe_load(STDIN.read).fetch("jobs").fetch("fix")
  abort "fix must queue all triggers before updating the shared round" unless job["concurrency"] == {
    "group" => "shipyard-auto-fix-writes", "queue" => "max"
  }
  step = job.fetch("steps").find { |s| s["name"] == "Claude fix" }
  prompt = step.fetch("with").fetch("prompt")
  route = prompt.index(%r{POST /repos/\{owner\}/\{repo\}/pulls/\{pull_number\}/comments/\{comment_id\}/replies})
  fixed = prompt.index(/commit SHA and checks.*before pushing/)
  retry_edit = prompt.index(/PR description in one edit/)
  exit(route && fixed && retry_edit && route < fixed && fixed < retry_edit &&
       prompt.include?("Fixed in <40-char commit SHA>") &&
       prompt.include?("False positive at <40-char reviewed SHA>") &&
       prompt.match?(/Reuse existing replies.*skip links already in the description/))
' < "$f" || fail "Claude fix must receive the original-root, pre-push and same-head reply protocol"

# Behaviour: run the prep script (exactly as the workflow does) against a stub gh.
PREP=$(mktemp); T=$(mktemp -d); trap 'rm -rf "$PREP" "$T"' EXIT
bash scripts/extract-inline-block.sh "$f" "AUTO-FIX PREP" > "$PREP" || fail "prep block markers missing"
mkdir "$T/bin"
# Stub gh: serves $C/pulls.json (commits/<sha>/pulls), $C/view.json (pr view), $C/comments.json,
# honours --jq/-q via real jq, fails per $C/*.fail files, and logs writes to $C/writes.
cat > "$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
args="$*"; jq_expr=""; prev=""
for a in "$@"; do { [ "$prev" = "--jq" ] || [ "$prev" = "-q" ]; } && jq_expr=$a; prev=$a; done
serve() { if [ -n "$jq_expr" ]; then jq -r "$jq_expr" < "$1"; else cat "$1"; fi; }
case "$args" in
  "pr view"*)
    [ -e "$C/view.fail" ] && { echo "boom" >&2; exit 1; }
    [ -e "$C/base.fail" ] && case "$args" in *baseRefName*) echo "boom" >&2; exit 1;; esac
    serve "$C/view.json";;
  "api repos/r/r/commits/"*"/pulls"*) serve "$C/pulls.json";;
  "api repos/r/r/contents/.github/workflows/review.yml"*)
    [ -e "$C/review.404" ] && { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
    [ -e "$C/review.502" ] && { echo "gh: Bad Gateway (HTTP 502)" >&2; exit 1; }
    echo '{}';;
  "api repos/r/r/issues/"*"/comments"*) serve "$C/comments.json";;
  "api repos/r/r/issues/comments/5"*"PATCH"*|"api -X PATCH"*) echo "PATCH $args" >> "$C/writes";;
  "api repos/r/r/issues/comments/5"*) serve "$C/comment5.json";;
  "pr comment"*) echo "COMMENT $args" >> "$C/writes";;
  *) echo "stub gh: unexpected: $args" >&2; exit 99;;
esac
STUB
chmod +x "$T/bin/gh"

# run_case <name> <expect: skip|pr=N> <EVENT_NAME> <RUN_NAME> <RUN_PR> <view.json> <pulls.json> [flags...]
# flags: review404 review502 viewfail basefail rounds3 (files created in the case dir)
run_case() {
  local name=$1 want=$2 ev=$3 rn=$4 rpr=$5 view=$6 pulls=$7; shift 7
  export C="$T/$name"; mkdir -p "$C"
  printf '%s' "$view" > "$C/view.json"; printf '%s' "$pulls" > "$C/pulls.json"
  echo '[]' > "$C/comments.json"
  for fl in "$@"; do case $fl in
    review404) : > "$C/review.404";; review502) : > "$C/review.502";;
    viewfail) : > "$C/view.fail";; basefail) : > "$C/base.fail";;
    rounds3) echo '[{"id":5,"body":"<!-- auto-fix-rounds: 3 -->"}]' > "$C/comments.json"
             echo '{"body":"<!-- auto-fix-rounds: 3 -->"}' > "$C/comment5.json";;
  esac; done
  : > "$C/out"; : > "$C/writes"
  PATH="$T/bin:$PATH" GITHUB_OUTPUT="$C/out" REPO=r/r EVENT_NAME=$ev RUN_NAME=$rn RUN_PR=$rpr \
    ISSUE_NUMBER=$rpr HEAD_SHA=abc MAX_ROUNDS=3 GH_TOKEN=x bash "$PREP" > "$C/log" 2>&1 \
    || { cat "$C/log" >&2; fail "$name: prep script exited non-zero"; }
  if [ "$want" = skip ]; then
    grep -qx 'skip=yes' "$C/out" || { cat "$C/log" >&2; fail "$name: expected skip"; }
  else
    ! grep -qx 'skip=yes' "$C/out" && grep -qx "$want" "$C/out" || { cat "$C/log" "$C/out" >&2; fail "$name: expected $want"; }
  fi
}
LBL='{"name":"auto-fix"}'
V() { local l=$LBL; [ $# -ge 4 ] && l=$4; echo "{\"state\":\"${1:-OPEN}\",\"baseRefName\":\"${2-main}\",\"headRefOid\":\"${3:-abc}\",\"labels\":[$l]}"; }
P='[{"number":1,"state":"open","head":{"sha":"old"}},{"number":2,"state":"open","head":{"sha":"abc"}}]'

run_case review-run-pr  pr=7 workflow_run review 7 "$(V)" '[]'
run_case head-lookup    pr=2 workflow_run review "" "$(V)" "$P"
run_case head-nomatch   skip workflow_run review "" "$(V)" '[{"number":1,"state":"open","head":{"sha":"old"}}]'
run_case head-closed    skip workflow_run review "" "$(V)" '[{"number":2,"state":"closed","head":{"sha":"abc"}}]'
run_case run-pr-moved   skip workflow_run review 7 "$(V OPEN main other)" '[]'
run_case run-pr-viewfail skip workflow_run review 7 "$(V)" '[]' viewfail
run_case pr-main-review skip workflow_run pr 7 "$(V)" '[]'
run_case pr-dev         pr=7 workflow_run pr 7 "$(V OPEN dev)" '[]'
run_case pr-404         pr=7 workflow_run pr 7 "$(V)" '[]' review404
run_case pr-502         skip workflow_run pr 7 "$(V)" '[]' review502
run_case base-fail      skip workflow_run pr 7 "$(V)" '[]' basefail
run_case base-empty     skip workflow_run pr 7 "$(V OPEN '')" '[]' review404
run_case closed         skip workflow_run review 7 "$(V CLOSED)" '[]'
[ ! -s "$T/closed/writes" ] || fail "closed PR must skip before any round bump"
run_case no-label       skip workflow_run review 7 "$(V OPEN main abc '')" '[]'
run_case cap            skip workflow_run review 7 "$(V)" '[]' rounds3
run_case manual         pr=7 issue_comment "" 7 "$(V OPEN main x '')" '[]'

# No ${{ inside any run: block (single-line or block scalar).
python3 - "$f" <<'P' || fail "\${{ }} inside run:"
import re, sys
lines = open(sys.argv[1]).read().split("\n")
i = 0
while i < len(lines):
    m = re.match(r"^(\s*)(?:- )?run:\s*(.*)$", lines[i])
    if m:
        indent, rest = len(m.group(1)), m.group(2)
        if "${{" in rest:
            sys.exit(1)
        if rest[:1] in "|>":
            i += 1
            while i < len(lines) and (not lines[i].strip() or len(lines[i]) - len(lines[i].lstrip()) > indent):
                if "${{" in lines[i]:
                    sys.exit(1)
                i += 1
            continue
    i += 1
P
echo "auto-fix template OK"

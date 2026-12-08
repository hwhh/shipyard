#!/usr/bin/env bash
# PIN REACHABILITY block of pr-review.yml, run against a mocked `gh api repos/hwhh/shipyard/compare/...`. Also checks pr-ci.yml's copy of the block and how pr-ci.yml uses it.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORKFLOW="${WORKFLOW_FILE:-$ROOT/.github/workflows/pr-review.yml}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
REACH="${REACH_SCRIPT:-$TMP/reach.sh}"
[ -n "${REACH_SCRIPT:-}" ] || bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" "PIN REACHABILITY" > "$REACH" \
  || { echo "FAIL: cannot extract the PIN REACHABILITY block"; exit 1; }
SCOPE="${SCOPE_SCRIPT:-$TMP/scope.sh}"
[ -n "${SCOPE_SCRIPT:-}" ] || bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" "PIN-ONLY DETECTOR" > "$SCOPE" || exit 1
GATE="${GATE_SCRIPT:-$TMP/gate.sh}"
[ -n "${GATE_SCRIPT:-}" ] || bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" "REVIEW GATE" > "$GATE" || exit 1
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
failed=0
count=0
state="$TMP/state"
mkdir -p "$state"

hex() { printf "$1%.0s" $(seq 40); }
OLD=$(hex 1) NEW=$(hex 2) SIDE=$(hex 3)
W=hwhh/shipyard/.github/workflows/pr-review.yml
PR_CI=hwhh/shipyard/.github/workflows/pr-ci.yml
ACTION=hwhh/shipyard/.github/actions/agent-docs-check
CREDENTIAL=mock-app-token
NOT_PIN="not a 40-hex pin"

new_repo() { count=$((count + 1)); repo="$TMP/r$count"; git init -q "$repo"; mkdir -p "$repo/.github/workflows" "$repo/src" "$repo/tests"; }
commit() { git -C "$repo" add -A && git -C "$repo" commit -q --allow-empty -m "$1" && git -C "$repo" rev-parse HEAD; }
# workflow USES...: one reusable-workflow job per argument (j1, j2, ...)
workflow() {
  local i=0 uses
  printf 'name: x\njobs:\n'
  for uses in "$@"; do i=$((i + 1)); printf '  j%s:\n    uses: %s\n    secrets: inherit\n' "$i" "$uses"; done
}
composite() { printf 'name: c\nruns:\n  using: composite\n  steps:\n    - uses: %s\n      with: {x: 1}\n' "$1"; }
put() { mkdir -p "$(dirname "$repo/$1")"; printf '%s\n' "$2" > "$repo/$1"; }

# mock KEY=STATUS...: STATUS is a compare status, or 404, 403, garbage, nostatus. Unlisted comparisons are 404.
mock() {
  python3 - "$state/compare.json" "$@" <<'PY'
import json, sys
out = {}
for arg in sys.argv[2:]:
    key, spec = arg.rsplit("=", 1)
    if spec == "404":
        out[key] = {"error": "gh: Not Found (HTTP 404)"}
    elif spec == "403":
        out[key] = {"error": "gh: Resource not accessible by integration (HTTP 403)"}
    elif spec == "garbage":
        out[key] = {"raw": "<html>not json"}
    elif spec == "nostatus":
        out[key] = {"raw": '{"message":"ok"}'}
    else:
        out[key] = {"status": spec}
json.dump(out, open(sys.argv[1], "w"))
PY
  : > "$state/compares.log"
}

# run_reach: sets status and out from the block run with $CREDENTIAL (the word "unset" removes it).
run_reach() {
  : > "$TMP/output"
  local credential=(env GH_TOKEN="$CREDENTIAL")
  [ "$CREDENTIAL" != unset ] || credential=(env -u GH_TOKEN)
  (cd "$repo" && PATH="$ROOT/tests/fixtures/bin:$PATH" MOCK_GH_STATE="$state" BASE_SHA="$base" HEAD_SHA="$head" \
    MINT_OUTCOME=success GITHUB_OUTPUT="$TMP/output" "${credential[@]}" bash -e "$REACH" > "$TMP/out" 2>&1)
  status=$?
  out="$(<"$TMP/out")"
}

# expect NAME WANT_STATUS WANT_TEXT: a failure must name its cause and never write reachable=true
expect() {
  run_reach
  local reachable ok=1
  reachable="$(<"$TMP/output")"
  [ "$status" -eq "$2" ] || ok=0
  [[ "$out" == *"$3"* ]] || ok=0
  if [ "$2" -eq 0 ]; then [ "$reachable" = "reachable=true" ] || ok=0; else [ -z "$reachable" ] || ok=0; fi
  if [ "$ok" -eq 1 ]; then
    echo "PASS: $1"
  else
    echo "FAIL: $1 (status $status, want $2; want '$3'; output '$reachable'; got: $out)"
    failed=1
  fi
}
pass() { expect "$1" 0 "${2:-}"; }
fail_with() { expect "$1" 1 "$2"; }

calls() { wc -l < "$state/compares.log" | tr -d ' '; }
no_api_calls() {
  if [ "$(calls)" -eq 0 ]; then echo "PASS: $1 made no API call"; else echo "FAIL: $1 made $(calls) API calls"; failed=1; fi
}

# bump BASE_USES HEAD_USES: a single workflow whose uses: line changes
bump() {
  new_repo
  workflow "$1" > "$repo/.github/workflows/pr.yml"; base=$(commit base)
  workflow "$2" > "$repo/.github/workflows/pr.yml"; head=$(commit head)
}
# bump_at PATH BASE_YAML HEAD_YAML: one file written as given
bump_at() {
  new_repo
  put "$1" "$2"; base=$(commit base)
  put "$1" "$3"; head=$(commit head)
}
# add_at PATH YAML: a PR that adds one file to an otherwise pin-free repository
add_at() {
  new_repo
  echo 1 > "$repo/src/app.ts"; base=$(commit base)
  put "$1" "$2"; head=$(commit head)
}

# --- a pin that moves forward to a commit on main passes -----------------------------------------
bump "$W@$OLD" "$W@$NEW"
mock "$NEW...main=ahead" "$OLD...$NEW=ahead"
pass "bump to a descendant, main ahead of it"
mock "$NEW...main=identical" "$OLD...$NEW=identical"
pass "bump to main's tip, identical"
mock "$NEW...main=identical" "$OLD...$NEW=ahead"
pass "bump to main's tip, descendant of the old pin"

bump "$W@main" "$W@$NEW"
mock "$NEW...main=identical" "main...$NEW=ahead"
pass "first pin of a caller still on @main"
bump "$W@v1" "$W@$NEW"
mock "$NEW...main=identical" "v1...$NEW=ahead"
pass "first pin of a caller still on a tag"

new_repo; workflow "$PR_CI@$OLD" > "$repo/.github/workflows/pr.yml"; workflow "$W@$OLD" > "$repo/.github/workflows/review.yml"; base=$(commit base)
workflow "$PR_CI@$NEW" > "$repo/.github/workflows/pr.yml"; workflow "$W@$NEW" > "$repo/.github/workflows/review.yml"; head=$(commit head)
mock "$NEW...main=ahead" "$OLD...$NEW=ahead"
pass "two workflows bumped together"

new_repo; workflow "$W@$OLD" > "$repo/.github/workflows/pr.yml"; base=$(commit base)
echo 1 > "$repo/src/app.ts"; workflow "$W@$NEW" > "$repo/.github/workflows/pr.yml"; head=$(commit head)
mock "$NEW...main=ahead" "$OLD...$NEW=ahead"
pass "forward bump mixed with an unrelated code change"

new_repo; echo 1 > "$repo/src/app.ts"; base=$(commit base)
workflow "$W@$NEW" > "$repo/.github/workflows/review.yml"; head=$(commit head)
mock "$NEW...main=ahead"
pass "pin added with nothing to compare it with"

bump "$W@$OLD" "'$W@$NEW'"
mock "$NEW...main=ahead" "$OLD...$NEW=ahead"
pass "single-quoted pin"
bump_at .github/workflows/pr.yml "$(workflow "$W@$OLD")" "$(printf 'name: x\njobs:\n  j1: {uses: %s, secrets: inherit}\n' "$W@$NEW")"
mock "$NEW...main=ahead" "$OLD...$NEW=ahead"
pass "one-line flow mapping with a forward bump"
bump_at .github/workflows/pr.yml "$(workflow "$W@$OLD")" "$(printf 'name: x\njobs:\n  j1: {\n    uses:\n      %s,\n    secrets: inherit }\n' "$W@$NEW")"
pass "multi-line flow mapping with a forward bump"
bump "$W@$OLD" "\"$W\\x40$NEW\""
pass "a forward bump spelled with a \\x40 escape resolves to the pin"
bump "$W@$OLD" "\"hwhh/ship\\
      yard/.github/workflows/pr-review.yml@$NEW\""
pass "a forward bump spelled with an escaped line break resolves to the pin"
bump_at .github/workflows/pr.yml "$(workflow "$W@$OLD")" "$(workflow "$W@$NEW"; printf '  other:\n    uses: actions/checkout@v4\n')"
pass "other repositories' references are not pins"

# --- nothing to prove: still needs the credential, never calls the API ---------------------------
new_repo; echo 1 > "$repo/src/app.ts"; base=$(commit base)
echo 2 > "$repo/src/app.ts"; head=$(commit head)
mock
pass "code-only PR"
no_api_calls "a code-only PR"

new_repo; workflow "$W@$OLD" > "$repo/.github/workflows/pr.yml"; base=$(commit base)
rm "$repo/.github/workflows/pr.yml"; head=$(commit head)
mock
pass "workflow deleted"
no_api_calls "a deleted workflow"

new_repo; workflow "$W@$OLD" > "$repo/.github/workflows/pr.yml"; base=$(commit base)
printf '# the ref in hwhh/shipyard/...@<40 lowercase hex> is replaced\n' >> "$repo/.github/workflows/pr.yml"
printf 'hwhh/shipyard/.github/workflows/x.yml@main\n' > "$repo/tests/fixture.txt"; head=$(commit head)
mock
pass "prose and files outside .github are not pins"
no_api_calls "prose and files outside .github"

add_at docs/ci.yml "$(workflow "$W@main")"
mock
pass "a workflow-looking file that GitHub never loads is not read"
no_api_calls "a file that GitHub never loads"

bump_at .github/workflows/pr.yml "$(workflow "$W@$OLD" "$W@$OLD")" "$(workflow "$W@$OLD")"
mock
pass "a job removed adds no pin"
no_api_calls "a removed job"

new_repo; workflow "$W@$OLD" > "$repo/.github/workflows/pr.yml"; base=$(commit base)
workflow "$W@$OLD" > "$repo/.github/workflows/pr.yml"; echo "# comment" >> "$repo/.github/workflows/pr.yml"; head=$(commit head)
mock
pass "a workflow edit that leaves its pins alone"
no_api_calls "a workflow edit that leaves its pins alone"

new_repo; workflow "$W@$NEW" > "$repo/.github/workflows/pr.yml"; base=$(commit base)
git -C "$repo" mv .github/workflows/pr.yml .github/workflows/review.yml; head=$(commit moved)
mock "$NEW...main=ahead"
pass "an unchanged pin moved to another file"

# --- a pin that is not on main, or a missing credential, fails -----------------------------------
bump "$W@$OLD" "$W@$NEW"
mock "$NEW...main=behind" "$OLD...$NEW=ahead"
fail_with "pin ahead of main (on an unmerged branch)" "not a commit on Shipyard's main branch (compare says: behind)"
mock "$NEW...main=diverged" "$OLD...$NEW=ahead"
fail_with "pin diverged from main" "(compare says: diverged)"
mock "$OLD...$NEW=ahead"
fail_with "compare 404: commit unknown to Shipyard" "GitHub API error comparing $NEW...main"
mock "$NEW...main=403" "$OLD...$NEW=ahead"
fail_with "compare 403: token cannot read Shipyard" "Resource not accessible by integration"
mock "$NEW...main=garbage" "$OLD...$NEW=ahead"
fail_with "garbage JSON" "unreadable compare response"
mock "$NEW...main=nostatus" "$OLD...$NEW=ahead"
fail_with "JSON without a status" "unreadable compare response"

mock "$NEW...main=ahead" "$OLD...$NEW=ahead"
CREDENTIAL="" fail_with "empty credential" "pin-reachability: no Shipyard read credential"
CREDENTIAL="unset" fail_with "missing credential" "pin-reachability: no Shipyard read credential"
CREDENTIAL="unset" fail_with "the credential message names the client id variable" "SHIPYARD_APP_CLIENT_ID"
new_repo; echo 1 > "$repo/src/app.ts"; base=$(commit base); echo 2 > "$repo/src/app.ts"; head=$(commit head)
CREDENTIAL="" fail_with "empty credential, even for a code-only PR" "pin-reachability: no Shipyard read credential"

# A head pin that is not exactly a lowercase 40-hex pin of a workflow or action is refused before any API call.
for spelling in "main:pin moved to @main" "${NEW:0:12}:abbreviated SHA" "v1:tag" "$(hex A):upper-case SHA" "${NEW}-rc1:40-hex plus a suffix"; do
  bump "$W@$OLD" "$W@${spelling%%:*}"
  mock "$OLD...main=ahead"
  fail_with "${spelling#*:}" "$NOT_PIN"
  no_api_calls "${spelling#*:}"
done
bump_at .github/workflows/pr.yml "$(workflow "$W@$OLD")" "$(printf 'name: x\njobs:\n  j1: {uses: %s@main}\n' "$W")"
fail_with "flow-style pin to @main" "$NOT_PIN"
bump "$W@$OLD" "HWHH/SHIPYARD/.GITHUB/WORKFLOWS/PR-REVIEW.YML@$NEW"
mock "$NEW...main=ahead" "$OLD...$NEW=ahead"
fail_with "upper-case owner and path is not the canonical form" "$NOT_PIN"
bump "$W@$OLD" "$ACTION/../../x@$NEW"
fail_with "action path with .." "$NOT_PIN"
fail_with "the refusal names the file" "cannot read the Shipyard pins in .github/workflows/pr.yml"

# --- a pin must never move backwards, whatever else the PR does ----------------------------------
bump "$W@$NEW" "$W@$OLD"
mock "$OLD...main=ahead" "$NEW...$OLD=behind"
fail_with "pin-only downgrade" "moves from $NEW to $OLD, which is not a descendant (compare says: behind)"
mock "$OLD...main=ahead" "$NEW...$OLD=diverged"
fail_with "pin moved sideways" "(compare says: diverged)"
mock "$OLD...main=ahead"
fail_with "forward check cannot be read" "GitHub API error comparing $NEW...$OLD"

new_repo; workflow "$W@$NEW" > "$repo/.github/workflows/pr.yml"; echo 1 > "$repo/src/app.ts"; base=$(commit base)
echo 2 > "$repo/src/app.ts"; workflow "$W@$OLD" > "$repo/.github/workflows/pr.yml"; head=$(commit head)
mock "$OLD...main=ahead" "$NEW...$OLD=behind"
fail_with "downgrade mixed with an unrelated change" "which is not a descendant"

new_repo; workflow "$W@$NEW" "$W@$NEW" > "$repo/.github/workflows/pr.yml"; base=$(commit base)
workflow "$W@$OLD" "$W@$NEW" > "$repo/.github/workflows/pr.yml"; head=$(commit head)
mock "$OLD...main=ahead" "$NEW...$OLD=behind"
fail_with "downgrade of one of two jobs using the same pin" "which is not a descendant"

# X9: moving a job to a pin the same file already holds still adds that pin.
new_repo; workflow "$W@$NEW" "$W@$OLD" > "$repo/.github/workflows/pr.yml"; base=$(commit base)
workflow "$W@$OLD" "$W@$OLD" > "$repo/.github/workflows/pr.yml"; head=$(commit head)
mock "$OLD...main=ahead" "$NEW...$OLD=behind"
fail_with "X9 a job moved to an older pin already present in the same file" "moves from $NEW to $OLD, which is not a descendant"
new_repo; workflow "$W@$OLD" > "$repo/.github/workflows/pr.yml"; base=$(commit base)
workflow "$W@$OLD" "$W@$OLD" > "$repo/.github/workflows/pr.yml"; head=$(commit head)
mock "$OLD...main=ahead"
pass "a second job using the pin the file already has"
if [ "$(calls)" -eq 1 ]; then echo "PASS: the repeated pin is checked against main once"; else echo "FAIL: the repeated pin made $(calls) API calls, want 1"; failed=1; fi

new_repo; workflow "$W@$NEW" > "$repo/.github/workflows/pr.yml"; base=$(commit base)
workflow "$W@$OLD" > "$repo/.github/workflows/other.yml"; head=$(commit head)
mock "$OLD...main=ahead" "$NEW...$OLD=behind"
fail_with "old pin added as a copy in a new file" "which is not a descendant"

new_repo; workflow "$W@$NEW" > "$repo/.github/workflows/pr.yml"; base=$(commit base)
git -C "$repo" mv .github/workflows/pr.yml .github/workflows/review.yml; workflow "$W@$OLD" > "$repo/.github/workflows/review.yml"; head=$(commit moved)
mock "$OLD...main=ahead" "$NEW...$OLD=behind"
fail_with "downgrade while renaming the file" "which is not a descendant"

# X15: another file on the base holds the newer pin, so editing one file cannot move the workflow back.
new_repo; workflow "$W@$NEW" > "$repo/.github/workflows/review.yml"; workflow "$W@$OLD" > "$repo/.github/workflows/old.yml"; base=$(commit base)
workflow "$W@$OLD" > "$repo/.github/workflows/review.yml"; head=$(commit head)
mock "$OLD...main=ahead" "$NEW...$OLD=behind"
fail_with "X15 the newer of two base pins is moved back" "moves from $NEW to $OLD"

new_repo; workflow "$PR_CI@$NEW" > "$repo/.github/workflows/pr.yml"; base=$(commit base)
workflow "$W@$OLD" > "$repo/.github/workflows/review.yml"; head=$(commit head)
mock "$OLD...main=ahead"
pass "an older pin of a different workflow is not a downgrade"
new_repo; workflow "$ACTION@$NEW" > "$repo/.github/workflows/pr.yml"; base=$(commit base)
workflow "$W@$OLD" > "$repo/.github/workflows/review.yml"; head=$(commit head)
mock "$OLD...main=ahead"
pass "an older pin of a workflow is not compared with an action's pin"

bump "$W@release/1" "$W@$NEW"
mock "$NEW...main=ahead"
fail_with "base ref that cannot be compared" "cannot read the Shipyard pins in base:.github/workflows/pr.yml"

bump "$W@$OLD" "$W@$NEW"
mock "$NEW...main=ahead" "$OLD...$NEW=ahead"
base=$(hex 9) fail_with "unknown base commit" "no merge base"

# Criss-cross history: several merge bases tie, so the merge GitHub tests differs from merge_base..head.
new_repo; workflow "$W@$OLD" > "$repo/.github/workflows/pr.yml"; root=$(commit root)
echo on > "$repo/src/sec"; side=$(GIT_COMMITTER_DATE="1700000100 +0000" commit side)
git -C "$repo" checkout -q "$root"; echo x > "$repo/other"; main_tip=$(GIT_COMMITTER_DATE="1700000200 +0000" commit main)
git -C "$repo" merge -q --no-ff -m merge "$side"; base=$(git -C "$repo" rev-parse HEAD)
git -C "$repo" checkout -q "$main_tip"; git -C "$repo" merge -q --no-ff -s ours -m evil "$side"
workflow "$W@$NEW" > "$repo/.github/workflows/pr.yml"; head=$(commit bump)
mock "$NEW...main=ahead" "$OLD...$NEW=ahead"
fail_with "criss-cross merge bases" "no unique merge base"

# --- pins GitHub loads from files other than .github/workflows ------------------------------------
add_at .github/actions/x/action.yml "$(composite "$ACTION@$SIDE")"
mock "$SIDE...main=diverged"
fail_with "composite action under .github/actions: pin off main" "(compare says: diverged)"
add_at .github/actions/x/action.yml "$(composite "$ACTION@$NEW")"
mock "$NEW...main=ahead"
pass "composite action under .github/actions: pin on main"
add_at .github/actions/x/action.yml "$(composite "$ACTION@main")"
fail_with "composite action under .github/actions: floating ref" "$NOT_PIN"
add_at .github/ci/other.yml "$(workflow "$W@$SIDE")"
mock "$SIDE...main=diverged"
fail_with "reusable-workflow pin in a .github file outside workflows: pin off main" "(compare says: diverged)"
add_at .github/ci/other.yaml "$(workflow "$W@$SIDE")"
mock "$SIDE...main=diverged"
fail_with "a .yaml file under .github" "(compare says: diverged)"
add_at tools/ci/action.yml "$(composite "$ACTION@$SIDE")"
mock "$SIDE...main=diverged"
fail_with "composite action outside .github: pin off main" "(compare says: diverged)"
add_at tools/ci/action.yaml "$(composite "$ACTION@$SIDE")"
mock "$SIDE...main=diverged"
fail_with "action.yaml outside .github: pin off main" "(compare says: diverged)"
add_at action.yml "$(composite "$ACTION@$SIDE")"
mock "$SIDE...main=diverged"
fail_with "action.yml at the repository root: pin off main" "(compare says: diverged)"
add_at tools/ci/action.yml "$(composite "hwhh/shipyard@$NEW")"
fail_with "composite action outside .github: repository-root reference" "$NOT_PIN"
add_at tools/ci/action.yml "$(composite "$ACTION@$NEW")"
mock "$NEW...main=ahead"
pass "composite action outside .github: pin on main"
add_at tools/ci/notaction.yml "$(composite "$ACTION@$SIDE")"
mock
pass "a yml file outside .github that is not named action.yml is not loaded"
no_api_calls "a yml file outside .github"

new_repo; put .github/ci/other.yml "$(workflow "$W@$NEW")"; base=$(commit base)
put .github/ci/other.yml "$(workflow "$W@$OLD")"; head=$(commit head)
mock "$OLD...main=ahead" "$NEW...$OLD=behind"
fail_with "downgrade in a .github file outside workflows" "which is not a descendant"
new_repo; put tools/ci/action.yml "$(composite "$ACTION@$NEW")"; base=$(commit base)
put tools/ci/action.yml "$(composite "$ACTION@$OLD")"; head=$(commit head)
mock "$OLD...main=ahead" "$NEW...$OLD=behind"
fail_with "downgrade in a composite action outside .github" "which is not a descendant"
new_repo; put tools/ci/action.yml "$(composite "$W@$NEW")"; put .github/workflows/pr.yml "$(workflow "$W@$NEW")"; base=$(commit base)
put .github/workflows/pr.yml "$(workflow "$W@$OLD")"; head=$(commit head)
mock "$OLD...main=ahead" "$NEW...$OLD=behind"
fail_with "a base pin in an unchanged composite action blocks the downgrade of the same workflow" "which is not a descendant"
new_repo; put tools/ci/action.yml "$(composite "$ACTION@$NEW")"; put .github/workflows/pr.yml "$(workflow "$ACTION@$NEW")"; base=$(commit base)
put .github/workflows/pr.yml "$(workflow "$ACTION@$OLD")"; head=$(commit head)
mock "$OLD...main=ahead" "$NEW...$OLD=behind"
fail_with "an action pin is compared with the base pins of the same action" "which is not a descendant"

# --- changed files the loader or the checkout cannot vouch for ------------------------------------
add_at .github/workflows/notes.txt "uses: $W@main"
fail_with "a new non-YAML file under .github/workflows" "not YAML"
bump_at .github/workflows/README.md "hello" "hello world"
fail_with "an edited non-YAML file under .github/workflows" "not YAML"
new_repo; put .github/workflows/notes.txt "x"; base=$(commit base); rm "$repo/.github/workflows/notes.txt"; head=$(commit head)
fail_with "a deleted non-YAML file under .github/workflows" "not YAML"
add_at .github/workflows/pr.yml.bak "$(workflow "$W@$NEW")"
fail_with "a .yml.bak file under .github/workflows" "not YAML"

new_repo; workflow "$W@$NEW" > "$repo/.github/workflows/review.yml"; base=$(commit base)
workflow "$W@$SIDE" > "$repo/src/evil.yml"; ln -s ../../src/evil.yml "$repo/.github/workflows/evil.yml"; head=$(commit head)
mock "$SIDE...main=diverged"
fail_with "a workflow symlinked to a file outside .github" "is a symlink or special file"
new_repo; workflow "$W@$NEW" > "$repo/.github/workflows/review.yml"; base=$(commit base)
rm "$repo/.github/workflows/review.yml"; workflow "$W@$OLD" > "$repo/src/evil.yml"; ln -s ../../src/evil.yml "$repo/.github/workflows/review.yml"; head=$(commit head)
mock "$OLD...main=ahead" "$NEW...$OLD=behind"
fail_with "a workflow turned into a symlink" "is a symlink or special file"
new_repo; echo 1 > "$repo/src/app.ts"; base=$(commit base)
composite "$ACTION@$SIDE" > "$repo/src/a.yml"; mkdir -p "$repo/.github/actions/x"; ln -s ../../../src/a.yml "$repo/.github/actions/x/action.yml"; head=$(commit head)
mock "$SIDE...main=diverged"
fail_with "a composite action symlinked to another file" "is a symlink or special file"
new_repo; workflow "$W@$NEW" > "$repo/src/ci.yml"; ln -s ../../src/ci.yml "$repo/.github/workflows/old.yml"; workflow "$W@$NEW" > "$repo/.github/workflows/pr.yml"; base=$(commit base)
echo "# touch" >> "$repo/.github/workflows/pr.yml"; head=$(commit head)
fail_with "a symlinked workflow already on the base" "on the base is a symlink or special file"

# --- the strict loader's refusals reach the check ---------------------------------------------------
bump_at .github/workflows/pr.yml "$(workflow "$W@$OLD")" $'name: x\njobs:\n  j1:\n    uses: [\n'
fail_with "a head file that is not YAML" "cannot read the Shipyard pins in .github/workflows/pr.yml: pin-loader: not valid YAML"
no_api_calls "a head file that is not YAML"
bump_at .github/workflows/pr.yml "$(workflow "$W@$OLD")" "$(printf 'name: x\nx-pin: &p %s\njobs:\n  j1:\n    uses: *p\n' "$W@$OLD")"
fail_with "a pin hidden behind a YAML alias" "anchor or alias"
bump_at .github/workflows/pr.yml "$(workflow "$W@$OLD")" "$(printf 'name: x\njobs:\n  j1:\n    uses: %s\n    uses: %s\n' "$W@$OLD" "$W@$NEW")"
fail_with "a duplicate uses key" "duplicate mapping key"
bump_at .github/workflows/pr.yml "$(workflow "$W@$OLD")" "$(printf 'name: x\njobs:\n  j1:\n    <<: {uses: %s}\n' "$W@$OLD")"
fail_with "a merge key" "merge key"
bump_at .github/workflows/pr.yml "$(workflow "$W@$OLD")" "$(workflow "!!str $W@$NEW")"
fail_with "an explicit tag" "explicit YAML tag"
bump_at .github/workflows/pr.yml "$(workflow "$W@$OLD")" "$(workflow "$W@$NEW"; printf -- '---\nname: second\n')"
fail_with "a second document" "more than one YAML document"
bump_at .github/workflows/pr.yml "$(printf 'x: &p 1\n'; workflow "$W@$OLD")" "$(workflow "$W@$NEW")"
mock "$NEW...main=ahead"
fail_with "a changed base file the loader refuses blocks the PR" "cannot read the Shipyard pins in base:.github/workflows/pr.yml"
new_repo; put .github/workflows/old.yml "$(printf 'x: &p 1\n'; workflow "$W@$OLD")"; echo 1 > "$repo/src/app.ts"; base=$(commit base)
echo 2 > "$repo/src/app.ts"; head=$(commit head)
fail_with "an unchanged base file the loader refuses blocks the PR" "cannot read the Shipyard pins in base:.github/workflows/old.yml"

# Spellings of a pin that did not survive the old text matching.
for name_spelling in \
  "X4 repository-root form:hwhh/shipyard@$OLD" \
  "X5 path outside .github:hwhh/shipyard/.gitlab/x@$OLD" \
  "X6 ./ in the path:hwhh/shipyard/./.github/workflows/pr-review.yml@$OLD" \
  "X7 // in the path:hwhh/shipyard/.github/workflows//pr-review.yml@$OLD" \
  "a dot-dot in the path:hwhh/shipyard/.github/workflows/../workflows/pr-review.yml@$OLD"; do
  bump "$W@$NEW" "${name_spelling#*:}"
  mock "$OLD...main=ahead" "$NEW...$OLD=behind"
  fail_with "${name_spelling%%:*}" "$NOT_PIN"
  no_api_calls "${name_spelling%%:*}"
done

# Spellings that resolve to a canonical pin are read as that pin, so a downgrade cannot hide in them.
resolves() { # NAME YAML_USES: a downgrade of the pin through a spelling the YAML parser resolves
  bump "$W@$NEW" "$2"
  mock "$OLD...main=ahead" "$NEW...$OLD=behind"
  fail_with "$1" "moves from $NEW to $OLD, which is not a descendant"
}
resolves "X1 \\x40 escape for @" "\"$W\\x40$OLD\""
resolves "X2 escaped line break inside the quoted path" "\"hwhh/shipyard/.github/workflows/pr-rev\\
      iew.yml@$OLD\""
resolves "X3 \\u0068 escape for h" "\"\\u0068whh/shipyard/.github/workflows/pr-review.yml@$OLD\""
resolves "own: shipyard split by an escaped line break" "\"hwhh/ship\\
      yard/.github/workflows/pr-review.yml@$OLD\""
resolves "own: \\x73hipyard escape" "\"hwhh/\\x73hipyard/.github/workflows/pr-review.yml@$OLD\""
resolves "a folded scalar" ">-
      $W@$OLD"

# --- the whole chain: detector, pin check and gate agree --------------------------------------
# chain NAME WANT_GATE_STATUS: pin-only detector, then this block, then the review gate with a clean verdict
chain() {
  local pin_only reachable verdict gate_status
  : > "$TMP/scope-out"
  (cd "$repo" && BASE_SHA="$base" HEAD_SHA="$head" GITHUB_OUTPUT="$TMP/scope-out" bash -e "$SCOPE" 2> /dev/null)
  pin_only="$(sed -n 's/^pin_only=//p' "$TMP/scope-out")"
  run_reach
  reachable="$(sed -n 's/^reachable=//p' "$TMP/output")"
  verdict="{\"summary\":\"ok\",\"sha\":\"$head\",\"findings\":[]}"
  printf '%s' "$verdict" > "$TMP/review-verdict.json"
  RUNNER_TEMP="$TMP" REACHABLE="$reachable" PIN_ONLY="$pin_only" REVIEW_OUTCOME=success HEAD_SHA="$head" \
    PUBLISH_OUTCOME=success PUBLISH_STALE=false bash -e "$GATE" > /dev/null 2>&1
  gate_status=$?
  if [ "$gate_status" -eq "$2" ]; then
    echo "PASS: $1 (pin_only=${pin_only:-?} reachable=${reachable:-no} gate=$gate_status)"
  else
    echo "FAIL: $1 (pin_only=${pin_only:-?} reachable=${reachable:-no}; gate exited $gate_status, want $2)"
    failed=1
  fi
}

new_repo; workflow "$W@$NEW" > "$repo/.github/workflows/pr.yml"; echo 1 > "$repo/src/app.ts"; base=$(commit base)
echo 2 > "$repo/src/app.ts"; workflow "$W@$OLD" > "$repo/.github/workflows/pr.yml"; head=$(commit head)
mock "$OLD...main=ahead" "$NEW...$OLD=behind"
chain "downgrade + unrelated change + clean verdict is refused" 1
mock "$OLD...main=ahead" "$NEW...$OLD=ahead"
chain "control: the same diff passes once Shipyard says the pin is a descendant" 0

bump "$W@$NEW" "$W@$OLD"
mock "$OLD...main=ahead" "$NEW...$OLD=behind"
chain "pin-only downgrade is refused" 1
bump "$W@$OLD" "$W@$NEW"
mock "$NEW...main=ahead" "$OLD...$NEW=ahead"
chain "pin-only forward bump passes" 0
mock "$NEW...main=404" "$OLD...$NEW=ahead"
chain "pin-only bump with an API error is refused, not reviewed" 1
bump "$W@$OLD" "$W@$SIDE"
mock "$SIDE...main=diverged" "$OLD...$SIDE=ahead"
chain "pin-only bump to a side-branch commit is refused" 1

chain_spelling() { # NAME HEAD_USES: a base pin NEW whose head spelling is HEAD_USES, Shipyard history OLD < NEW = main
  bump "$W@$NEW" "$2"
  mock "$OLD...main=ahead" "$NEW...main=identical" "$NEW...$OLD=behind" "$OLD...$NEW=ahead"
  chain "$1" 1
}
chain_spelling "X1 \\x40 downgrade" "\"$W\\x40$OLD\""
chain_spelling "X2 escaped line break downgrade" "\"hwhh/shipyard/.github/workflows/pr-rev\\
      iew.yml@$OLD\""
chain_spelling "X3 \\u0068 downgrade" "\"\\u0068whh/shipyard/.github/workflows/pr-review.yml@$OLD\""
chain_spelling "X4 repository-root form" "hwhh/shipyard@$OLD"
chain_spelling "X5 path outside .github" "hwhh/shipyard/.gitlab/x@$OLD"
chain_spelling "X6 ./ in the path" "hwhh/shipyard/./.github/workflows/pr-review.yml@$OLD"
chain_spelling "X7 // in the path" "hwhh/shipyard/.github/workflows//pr-review.yml@$OLD"
chain_spelling "own: shipyard split by an escaped line break" "\"hwhh/ship\\
      yard/.github/workflows/pr-review.yml@$OLD\""
chain_spelling "own: \\x73hipyard escape" "\"hwhh/\\x73hipyard/.github/workflows/pr-review.yml@$OLD\""
bump "$W@$OLD" "\"$W\\x40$NEW\""
mock "$NEW...main=ahead" "$OLD...$NEW=ahead"
chain "control: a forward bump spelled with an escape passes" 0
bump_at .github/workflows/pr.yml "$(workflow "$W@$OLD")" "$(printf 'name: x\njobs:\n  j1: {uses: %s, secrets: inherit}\n' "$W@$NEW")"
mock "$NEW...main=ahead" "$OLD...$NEW=ahead"
chain "control: a forward bump in a one-line flow mapping passes" 0
bump_at .github/workflows/pr.yml "$(workflow "$W@$NEW")" "$(printf 'name: x\njobs:\n  j1: {uses: %s, secrets: inherit}\n' "$W@$OLD")"
mock "$OLD...main=ahead" "$NEW...$OLD=behind"
chain "a downgrade in a one-line flow mapping is refused" 1

new_repo; workflow "$W@$NEW" "$W@$OLD" > "$repo/.github/workflows/review.yml"; base=$(commit base)
workflow "$W@$OLD" "$W@$OLD" > "$repo/.github/workflows/review.yml"; head=$(commit head)
mock "$OLD...main=ahead" "$NEW...$OLD=behind"
chain "X9 a job moved to a pin the file already holds" 1

# X13: the pin-only detector and the pin check use one definition of a pin.
bump "hwhh/shipyard/./.github/workflows/pr-review.yml@$NEW" "hwhh/shipyard/./.github/workflows/pr-review.yml@$SIDE"
mock "$SIDE...main=diverged" "$NEW...$SIDE=ahead"
chain "X13 pin-only bump of a pin spelled with ./ to a side-branch commit" 1

# X15 and X16: a second file on the base holds the newer pin.
new_repo; workflow "$W@$NEW" > "$repo/.github/workflows/review.yml"; workflow "$W@$OLD" > "$repo/.github/workflows/old.yml"; base=$(commit base)
workflow "$W@$OLD" > "$repo/.github/workflows/review.yml"; head=$(commit head)
mock "$OLD...main=ahead" "$NEW...$OLD=behind"
chain "X15 the newer of two base pins moved back (pin-only)" 1
echo 1 > "$repo/src/a.ts"; head=$(commit "code too")
chain "X16 as X15 plus an unrelated code change" 1

# pr-ci.yml holds a byte-identical copy of the block, so every test above covers it too, and it skips its review
# only for a pin-only bump that the copy proved.
PR_CI_FILE="${PR_CI_WORKFLOW_FILE:-$ROOT/.github/workflows/pr-ci.yml}"
DECISION="          PIN_ONLY: \${{ steps.detect.outputs.pin_only == 'true' && steps.reach.outputs.reachable == 'true' }}"
check() { # NAME COMMAND...
  local name="$1"
  shift
  if "$@"; then echo "PASS: $name"; else echo "FAIL: $name"; failed=1; fi
}
pr_ci_block_matches() {
  bash "$ROOT/scripts/extract-inline-block.sh" "$PR_CI_FILE" "PIN REACHABILITY" > "$TMP/pr-ci-reach.sh" && cmp -s "$REACH" "$TMP/pr-ci-reach.sh"
}
pr_ci_decision_step_is_exact() {
  local step="      - name: Skip the review only for a proven pin-only bump"
  local want got
  want="$step"$'\n''        id: scope'$'\n''        env:'$'\n'"$DECISION"$'\n''        run: echo "pin_only=$PIN_ONLY" >> "$GITHUB_OUTPUT"'
  got=$(awk -v s="$step" '$0 == s { on = 1; print; next } on && /^      - name:/ { exit } on' "$PR_CI_FILE")
  [ "$got" = "$want" ] &&
    [ "$(grep -cxF -- "$step" "$PR_CI_FILE")" -eq 1 ] &&
    [ "$(grep -cxF -- '        id: scope' "$PR_CI_FILE")" -eq 1 ]
}
# Not `grep -q` at the end of a pipe: it exits early, the upstream grep gets SIGPIPE, and pipefail turns that into a pass.
pr_ci_reads_no_raw_detector() {
  local stray
  stray=$(grep -F 'steps.detect.outputs' "$PR_CI_FILE" | grep -vxF -e "$DECISION" -e "        if: \${{ steps.detect.outputs.pin_only == 'true' }}" || true)
  [ -z "$stray" ]
}
# pr-ci.yml's reviewer moved to pr-review.yml; the copy is only required while pr-ci.yml still has one.
if grep -q '^  claude-review:' "$PR_CI_FILE"; then
  check "pr-ci.yml's PIN REACHABILITY block is identical to the one under test" pr_ci_block_matches
  check "pr-ci.yml's decision step emits exactly the proven pin-only value" pr_ci_decision_step_is_exact
  check "nothing in pr-ci.yml but the decision and the proof steps reads the raw detector" pr_ci_reads_no_raw_detector
fi

exit "$failed"

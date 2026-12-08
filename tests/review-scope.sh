#!/usr/bin/env bash
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# pr-review.yml's pin-only detector is always tested; pr-ci.yml's copy only while it still has one.
if [ -z "${WORKFLOW_FILE:-}${SCOPE_SCRIPT:-}" ]; then
  rc=0
  for wf in pr-review.yml pr-ci.yml; do
    # The claude-review job, not the marker text, is the condition, so removing the markers while keeping the job still fails.
    [ "$wf" = pr-review.yml ] || grep -q '^  claude-review:' "$ROOT/.github/workflows/$wf" || continue
    echo "== $wf =="; WORKFLOW_FILE="$ROOT/.github/workflows/$wf" bash "$0" || rc=1
  done
  exit "$rc"
fi
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
SCOPE="${SCOPE_SCRIPT:-$TMP/scope.sh}"
[ -n "${SCOPE_SCRIPT:-}" ] || bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW_FILE" "PIN-ONLY DETECTOR" > "$SCOPE" \
  || { echo "FAIL: cannot extract the PIN-ONLY DETECTOR block"; exit 1; }
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
failed=0
count=0

hex() { printf "$1%.0s" $(seq 40); }
A=$(hex a) B=$(hex b) UPPER_A=$(hex A)
W=hwhh/shipyard/.github/workflows/pr-ci.yml
UPDATE_PINS="$ROOT/scripts/update-shipyard-pins.sh"
WF=.github/workflows/pr.yml

new_repo() { count=$((count + 1)); repo="$TMP/r$count"; git init -q "$repo"; mkdir -p "$repo/.github/workflows" "$repo/src"; }
commit() { git -C "$repo" add -A && git -C "$repo" commit -q --allow-empty -m "$1" && git -C "$repo" rev-parse HEAD; }
workflow() { printf 'name: pr\njobs:\n  ci:\n%s\n    secrets: inherit\n' "$1"; }

check() {
  local out expected="pin_only=$2"
  if [ "${EXPECT_ASSIGNMENT:-}" = true ]; then expected=$'assignment_required=true\n'"$expected"; fi
  : > "$TMP/output"
  (cd "$repo" && BASE_SHA="${3:-$base}" HEAD_SHA="${4:-$head}" GITHUB_OUTPUT="$TMP/output" bash -e "$SCOPE" 2> "$TMP/err")
  out="$(cat "$TMP/output")"
  if [ "$out" = "$expected" ]; then
    echo "PASS: $1 [$(head -n 1 "$TMP/err")]"
  else
    echo "FAIL: $1 (want $expected, got '$out'; $(tr '\n' ' ' < "$TMP/err"))"
    failed=1
  fi
}

# uses_case NAME WANT OLD_LINE NEW_LINE: a single workflow whose one `uses:` line changes.
uses_case() {
  new_repo
  workflow "$3" > "$repo/$WF"; base=$(commit base)
  workflow "$4" > "$repo/$WF"; head=$(commit head)
  check "$1" "$2"
}

# tree_case NAME WANT BASE_FN HEAD_FN: arbitrary fixture trees built by the two functions.
tree_case() {
  new_repo
  eval "$3"; base=$(commit base)
  eval "$4"; head=$(commit head)
  check "$1" "$2"
}

# --- pin-only bumps skip the review -----------------------------------------------------
uses_case "pin bump" true "    uses: $W@$A" "    uses: $W@$B"
# Use the literal enrollment data from the pinned production step.
if [[ "${WORKFLOW_FILE:-}" != */pr-ci.yml ]]; then
  policy_workflow="${WORKFLOW_FILE:-$ROOT/.github/workflows/pr-review.yml}"
  LATTICE_REVIEW_BRANCHES=$(ruby -ryaml -e 'puts YAML.safe_load(STDIN.read).fetch("jobs").fetch("claude-review")
    .fetch("steps").find { |s| s["id"] == "scope" }.fetch("env").fetch("LATTICE_REVIEW_BRANCHES")' < "$policy_workflow") || exit 1
  export LATTICE_REVIEW_BRANCHES
  PRIVATE_SAME_REPO_ID=1423606652 EVENT_HEAD_REF=codex/dispatch-lat-12 EXPECT_ASSIGNMENT=true check "native pin bump needs the signed review" false
  for ref in codex/dispatch-lat-0 codex/dispatch-lat-01 codex/dispatch-lat-12-fix codex/dispatch-abc-12 user/codex/dispatch-lat-12; do
    PRIVATE_SAME_REPO_ID=1423606652 EVENT_HEAD_REF="$ref" check "ordinary pin bump on $ref" true
  done
  for id in 234 ''; do
    PRIVATE_SAME_REPO_ID="$id" EVENT_HEAD_REF=codex/dispatch-lat-12 check "different repo or fork keeps the pin fast path" true
  done
  LATTICE_REVIEW_BRANCHES=$'1 dispatch-team-\n1 topic.x-' PRIVATE_SAME_REPO_ID=1 EVENT_HEAD_REF=topic.x-2 EXPECT_ASSIGNMENT=true \
    check "another literal qualified stem in the same repo" false
  LATTICE_REVIEW_BRANCHES='1 topic.x-' PRIVATE_SAME_REPO_ID=1 EVENT_HEAD_REF=topicZx-2 \
    check "the configured stem is literal" true
  unset LATTICE_REVIEW_BRANCHES
fi
uses_case "double-quoted pin bump" true "    uses: \"$W@$A\"" "    uses: \"$W@$B\""
uses_case "list-item pin bump" true "  - uses: $W@$A" "  - uses: $W@$B"
uses_case "pin bump keeps its trailing comment" true "    uses: $W@$A # pin" "    uses: $W@$B # pin"
uses_case "CRLF file, pin bump only" true "    uses: $W@$A"$'\r' "    uses: $W@$B"$'\r'

two_pins() { workflow "    uses: $W@$1" > "$repo/$WF"; workflow "    uses: hwhh/shipyard/.github/workflows/release-orchestrator.yml@$1" > "$repo/.github/workflows/release.yml"; }
tree_case "pin bump across two workflow files" true "two_pins $A" "two_pins $B"
rollout_repin="bash $UPDATE_PINS \$repo $B >/dev/null"
tree_case "output of the rollout script (update-shipyard-pins.sh)" true "two_pins $A" "$rollout_repin"
tree_case "first rollout of a consumer still on @main" false "two_pins main" "$rollout_repin"
no_final_newline() { printf 'uses: %s@%s' "$W" "$1" > "$repo/$WF"; }
tree_case "pin bump on a last line without a trailing newline" true "no_final_newline $A" "no_final_newline $B"

# --- anything else is reviewed ------------------------------------------------------------
uses_case "tag to tag" false "    uses: $W@v1" "    uses: $W@v2"
uses_case "branch to pin" false "    uses: $W@main" "    uses: $W@$B"
uses_case "pin to branch" false "    uses: $W@$A" "    uses: $W@main"
uses_case "another repo's pin" false "    uses: actions/checkout@$A" "    uses: actions/checkout@$B"
uses_case "lookalike repo" false "    uses: hwhh/shipyard-fork/x.yml@$A" "    uses: hwhh/shipyard-fork/x.yml@$B"
uses_case "different shipyard path" false "    uses: hwhh/shipyard/a.yml@$A" "    uses: hwhh/shipyard/b.yml@$B"
uses_case "second uses: later on the same line" false "    uses: $W@$A uses: $W@$A" "    uses: $W@$A uses: $W@$B"
uses_case "a pin-looking comment changes with the pin" false "    uses: $W@$A"$'\n'"    # was uses: $W@$A" "    uses: $W@$B"$'\n'"    # was uses: $W@$B"
uses_case "pin bump with an edited comment" false "    uses: $W@$A # old" "    uses: $W@$B # new"
uses_case "pin bump with a trailing suffix" false "    uses: $W@$A-rc1" "    uses: $W@$B-rc1"

# 40-hex refs must be lowercase; any other spelling is not a pin, so doubt means review.
uses_case "same sha, upper case" false "    uses: $W@$A" "    uses: $W@$UPPER_A"
uses_case "mixed-case ref" false "    uses: $W@$A" "    uses: $W@${A:0:39}F"
uses_case "41-hex ref" false "    uses: $W@${A}a" "    uses: $W@${B}b"

# Whitespace is preserved by the normaliser: it can move a key in the YAML tree.
uses_case "indentation only" false "    uses: $W@$A" "      uses: $W@$A"
uses_case "trailing space only" false "    uses: $W@$A" "    uses: $W@$A "
uses_case "extra space after the key only" false "    uses: $W@$A" "    uses:  $W@$A"
uses_case "CRLF conversion only" false "    uses: $W@$A" "    uses: $W@$A"$'\r'
uses_case "pin bump and trailing space" false "    uses: $W@$A" "    uses: $W@$B "

pin_plus_line() { workflow "    uses: $W@$1" | sed "s/inherit/$2/" > "$repo/$WF"; }
tree_case "pin bump plus another changed line" false "pin_plus_line $A inherit" "pin_plus_line $B none"
pin_plus_code() { pin_plus_line "$1" inherit; echo "$2" > "$repo/src/app.ts"; }
tree_case "pin bump plus a code change" false "pin_plus_code $A 1" "pin_plus_code $B 2"
tree_case "workflow change without a pin" false "pin_plus_line $A inherit" "pin_plus_line $A none"
blank_after_pin() { pin_plus_line "$1" inherit; [ "$2" = blank ] && echo >> "$repo/$WF"; return 0; }
tree_case "pin bump plus a trailing blank line" false "blank_after_pin $A none" "blank_after_pin $B blank"
tree_case "final newline added" false "no_final_newline $A" "no_final_newline $B; echo >> \$repo/$WF"
placeholder_text() { workflow "    uses: $W@$1" > "$repo/$WF"; }
tree_case "branch literally named like the placeholder" false "placeholder_text __SHIPYARD_PIN__" "placeholder_text $B"

# --- the YAML must load strictly and name Shipyard only through canonical pins ---------------------
# Each file below reads the same as its pin-bumped twin once the pin refs are masked, so only the YAML
# loader of pr-review.yml's detector can tell them from a plain bump.
parses_yaml=0
grep -q 'pin-loader.rb' "$SCOPE" && parses_yaml=1
yaml_tree_case() { [ "$parses_yaml" -eq 0 ] || tree_case "$@"; }
yaml_uses_case() { [ "$parses_yaml" -eq 0 ] || uses_case "$@"; }
pin_in_file() { printf '%b\njobs:\n  ci:\n    uses: %s@%s\n    secrets: inherit\n%b' "$1" "$W" "$2" "$3" > "$repo/$WF"; }
tree_case "pin bump with a harmless extra top-level key" true "pin_in_file 'name: pr' $A ''" "pin_in_file 'name: pr' $B ''"
yaml_tree_case "an anchor elsewhere in the file" false "pin_in_file 'x: &a 1' $A ''" "pin_in_file 'x: &a 1' $B ''"
yaml_tree_case "an explicit tag elsewhere in the file" false "pin_in_file 'x: !!str 1' $A ''" "pin_in_file 'x: !!str 1' $B ''"
yaml_tree_case "a merge key elsewhere in the file" false "pin_in_file 'x: {<<: {a: 1}}' $A ''" "pin_in_file 'x: {<<: {a: 1}}' $B ''"
yaml_tree_case "a duplicate key elsewhere in the file" false "pin_in_file 'x: 1\nx: 2' $A ''" "pin_in_file 'x: 1\nx: 2' $B ''"
yaml_tree_case "a second document" false "pin_in_file 'name: pr' $A '---\nname: two\n'" "pin_in_file 'name: pr' $B '---\nname: two\n'"
yaml_tree_case "a file that is not valid YAML" false "pin_in_file 'x: [' $A ''" "pin_in_file 'x: [' $B ''"
dup_uses() { printf 'name: pr\njobs:\n  ci:\n    uses: %s@%s\n    uses: %s@%s\n' "$W" "$1" "$W" "$1" > "$repo/$WF"; }
yaml_tree_case "two uses keys in one job" false "dup_uses $A" "dup_uses $B"
floating_sibling() { printf 'name: pr\njobs:\n  a:\n    uses: %s@main\n  b:\n    uses: %s@%s\n' "$W" "$W" "$1" > "$repo/$WF"; }
yaml_tree_case "another job still on @main" false "floating_sibling $A" "floating_sibling $B"
in_script() { printf 'name: pr\njobs:\n  ci:\n    run: |\n      uses: %s@%s\n' "$W" "$1" > "$repo/$WF"; }
yaml_tree_case "a pin-looking line inside a script" false "in_script $A" "in_script $B"
yaml_uses_case "X13 ./ in the path of the pin" false "    uses: hwhh/shipyard/./.github/workflows/pr-ci.yml@$A" "    uses: hwhh/shipyard/./.github/workflows/pr-ci.yml@$B"
yaml_uses_case "// in the path of the pin" false "    uses: hwhh/shipyard//.github/workflows/pr-ci.yml@$A" "    uses: hwhh/shipyard//.github/workflows/pr-ci.yml@$B"
yaml_uses_case "a path outside .github" false "    uses: hwhh/shipyard/.gitlab/x@$A" "    uses: hwhh/shipyard/.gitlab/x@$B"
yaml_uses_case "an unreadable pin spelled with a nested action path" false "    uses: hwhh/shipyard/.github/actions/a/b@$A" "    uses: hwhh/shipyard/.github/actions/a/b@$B"
action_pin() { printf 'name: pr\nruns:\n  using: composite\n  steps:\n    - uses: hwhh/shipyard/.github/actions/agent-docs-check@%s\n' "$1" > "$repo/$WF"; }
tree_case "pin bump of a Shipyard action" true "action_pin $A" "action_pin $B"
yaml_extension() { workflow "    uses: $W@$1" > "$repo/.github/workflows/pr.yaml"; }
tree_case "pin bump in a .yaml workflow" true "yaml_extension $A" "yaml_extension $B"
notes_file() { printf 'uses: %s@%s\n' "$W" "$1" > "$repo/.github/workflows/notes.txt"; }
yaml_tree_case "pin bump in a file that is not YAML" false "notes_file $A" "notes_file $B"

# --- structural changes: only in-place edits of regular files qualify -------------------------
before_move() { pin_plus_line "$1" inherit; cp "$repo/$WF" "$repo/src/ci.yml"; rm "$repo/$WF"; }
after_move_in() { pin_plus_line "$1" inherit; }
tree_case "rename into .github/workflows with a pin bump" false "before_move $A" "rm \$repo/src/ci.yml; after_move_in $B"
tree_case "rename out of .github/workflows with a pin bump" false "after_move_in $A" "rm \$repo/$WF; mkdir -p \$repo/src; workflow '    uses: $W@$B' > \$repo/src/ci.yml"
tree_case "rename within .github/workflows with a pin bump" false "pin_plus_line $A inherit" "rm \$repo/$WF; pin_plus_line $B inherit; mv \$repo/$WF \$repo/.github/workflows/renamed.yml"
tree_case "workflow added" false "true" "pin_plus_line $A inherit"
tree_case "workflow deleted" false "pin_plus_line $A inherit" "rm \$repo/$WF"
tree_case "pin bump plus mode change" false "pin_plus_line $A inherit" "pin_plus_line $B inherit; chmod +x \$repo/$WF"
binary_workflow() { printf 'uses: %s@%s\n\0\n' "$W" "$1" > "$repo/$WF"; }
tree_case "binary workflow file" false "binary_workflow $A" "binary_workflow $B"
tree_case "empty diff" false "pin_plus_line $A inherit" "true"

# --- diffs that cannot be trusted -------------------------------------------------------------
new_repo; workflow "    uses: $W@$A" > "$repo/$WF"; base=$(commit base)
workflow "    uses: $W@$B" > "$repo/$WF"; head=$(commit head)
check "valid fixture is pin-only" true
check "unknown base commit" false "$(hex 1)" "$head"

mkdir -p "$TMP/stub"
cat > "$TMP/stub/git" <<'STUB'
#!/usr/bin/env bash
if [[ " $* " == *" --raw "* ]]; then
  [ -z "${STUB_KEEP:-}" ] || "$REAL_GIT" "$@"
  printf '%b' "$STUB_RAW"
  exit 0
fi
exec "$REAL_GIT" "$@"
STUB
chmod +x "$TMP/stub/git"
stubbed() { # NAME WANT KEEP RAW: a git whose `diff --raw` output is replaced or extended
  REAL_GIT="$(command -v git)" STUB_KEEP="$3" STUB_RAW="$4" PATH="$TMP/stub:$PATH" check "$1" "$2"
}
record=":100644 100644 $(hex 1) $(hex 2) M"
stubbed "valid record followed by a record with no path" false 1 "$record\\0"
stubbed "valid record followed by an unterminated record" false 1 "$record"
stubbed "garbage diff" false "" "garbage\\0$WF\\0"
stubbed "record naming blobs that do not exist" false "" "$record\\0$WF\\0"

git -C "$repo" checkout -q --orphan unrelated && echo x > "$repo/other.txt" && git -C "$repo" add -A && git -C "$repo" commit -q -m orphan
check "unrelated histories" false "$(git -C "$repo" rev-parse HEAD)" "$head"

# Criss-cross history: re-merging the parents of an old merge with `-s ours` drops one side, so
# several merge bases tie and the merge GitHub tests differs from merge_base..head.
new_repo; workflow "    uses: $W@$A" > "$repo/$WF"; root=$(commit root)
# Fixed dates: a plain `git merge-base` picks the newer of the tied bases, so a mutant that drops --all is caught.
echo on > "$repo/src/sec"; side=$(GIT_COMMITTER_DATE="1700000100 +0000" commit side)
git -C "$repo" checkout -q "$root"; echo x > "$repo/other"; main_tip=$(GIT_COMMITTER_DATE="1700000200 +0000" commit main)
git -C "$repo" merge -q --no-ff -m merge "$side"; base=$(git -C "$repo" rev-parse HEAD)
git -C "$repo" checkout -q "$main_tip"; git -C "$repo" merge -q --no-ff -s ours -m evil "$side"
workflow "    uses: $W@$B" > "$repo/$WF"; head=$(commit bump)
check "criss-cross merge bases" false "$base" "$head"

# A stale PR whose base moved on after it branched is judged by its own changes.
new_repo; workflow "    uses: $W@$A" > "$repo/$WF"; root=$(commit root)
echo 1 > "$repo/src/app.ts"; moved_base=$(commit "base moved on")
git -C "$repo" checkout -q "$root"
workflow "    uses: $W@$B" > "$repo/$WF"; head=$(commit head)
check "stale PR: base moved on, head only bumps pins" true "$moved_base" "$head"

new_repo; echo 1 > "$repo/src/app.ts"; base=$(commit base)
printf 'x' > "$repo/src/$(printf 'a\n::error::injected')"; head=$(commit head)
check "path containing a newline is not pin-only" false
if grep -q '^::' "$TMP/err"; then echo "FAIL: a path injected a workflow command into the log"; failed=1; else echo "PASS: paths cannot inject workflow commands"; fi

exit "$failed"

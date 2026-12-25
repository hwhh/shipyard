#!/usr/bin/env bash
# Mutation check: weakening an inline block of pr-review.yml in a way that merges unreviewed code, leaks a
# secret or trusts the wrong commit or pin must fail its suite. Mutants run in parallel, and each suite is
# stopped soon after it prints its first failing assertion.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
JOBS="${MUTANT_JOBS:-$(getconf _NPROCESSORS_ONLN 2> /dev/null || echo 4)}"
total=0

# run_until_fail OUT COMMAND...: runs COMMAND to its first FAIL line (or its end); succeeds when it printed one
run_until_fail() {
  local out="$1" pid
  shift
  : > "$out"
  "$@" > "$out" 2>&1 &
  pid=$!
  while kill -0 "$pid" 2> /dev/null; do
    if grep -q '^FAIL' "$out"; then kill "$pid" 2> /dev/null; break; fi
    sleep 0.2
  done
  wait "$pid" 2> /dev/null
  grep -q '^FAIL' "$out"
}

# mutant NAME SUITE SCRIPT_VAR MUTANT_FILE [ENV=VALUE...]: the suite must fail an assertion, not crash.
# Starts the run in the background and records one result line per mutant.
mutant() {
  local name="$1" suite="$2" var="$3" file="$4" id
  shift 4
  [[ -z "${MUTANT_ONLY:-}" || "$name" == *"$MUTANT_ONLY"* ]] || return 0
  total=$((total + 1))
  id=$total
  while [ "$(jobs -rp | wc -l | tr -d ' ')" -ge "$JOBS" ]; do sleep 0.2; done
  (
    if run_until_fail "$TMP/out.$id" env "$var=$file" "$@" bash "$ROOT/tests/$suite.sh"; then
      echo "PASS: mutant killed: $name" > "$TMP/result.$id"
    else
      { echo "FAIL: mutant survived, or broke the suite without a failing assertion: $name"; tail -n 3 "$TMP/out.$id"; } > "$TMP/result.$id"
    fi
  ) &
}

# A target that no longer exists must fail the run, not silently weaken it.
missing_target() {
  total=$((total + 1))
  echo "FAIL: mutation target missing: $1" > "$TMP/result.$total"
}

# replace_first and replace_all TEXT FROM TO print inline blocks with a literal replacement. Prefix and suffix
# removal, not ${text/from/to}: bash 3.2 keeps the quotes of a quoted replacement, and bash 5.2 expands &.
replace_first() { printf '%s\n' "${1%%"$2"*}$3${1#*"$2"}"; }
replace_all() {
  local rest="$1" out=""
  while [[ "$rest" == *"$2"* ]]; do
    out+="${rest%%"$2"*}$3"
    rest="${rest#*"$2"}"
  done
  printf '%s\n' "$out$rest"
}

# block_mutant NAME SUITE SCRIPT_VAR TEXT REPLACE_FN FROM TO [ENV=VALUE...]: the block TEXT with FROM replaced by TO
block_mutant() {
  local name="$1" suite="$2" var="$3" text="$4" replace="$5" from="$6" to="$7" file="$TMP/mutant.$((total + 1))"
  shift 7
  if [[ "$text" != *"$from"* ]]; then
    missing_target "$from"
    return
  fi
  "$replace" "$text" "$from" "$to" > "$file"
  mutant "$name" "$suite" "$var" "$file" "$@"
}

# Whole workflows can exceed the argument size limit, and Bash's wildcard prefix/suffix removal
# takes quadratic time on long inputs. Keep the existing literal matches and final newline.
replace_workflow() { # METHOD FROM TO < WORKFLOW
  python3 -c '
import os
import sys

method = sys.argv[1]
old, new = map(os.fsencode, sys.argv[2:])
text = sys.stdin.buffer.read().rstrip(b"\n")
if not old or old not in text:
    sys.exit(3)
if method == "replace_first":
    result = text.replace(old, new, 1)
elif method == "replace_last":
    before, _, after = text.rpartition(old)
    result = before + new + after
elif method == "replace_all":
    result = text.replace(old, new)
else:
    raise ValueError(method)
sys.stdout.buffer.write(result + b"\n")
' "$@"
}

# workflow_mutant NAME SUITE WORKFLOW METHOD FROM TO [ENV_VAR]: pass the mutated workflow to the suite as ENV_VAR (WORKFLOW_FILE)
workflow_mutant() {
  local name="$1" suite="$2" workflow="$3" replace="$4" from="$5" to="$6" var="${7:-WORKFLOW_FILE}" file="$TMP/workflow-mutant.$((total + 1)).yml" status=0
  replace_workflow "$replace" "$from" "$to" < "$workflow" > "$file" || status=$?
  case "$status" in
    0) ;;
    3) missing_target "${workflow##*/}: $from"; return ;;
    *) echo "FAIL: cannot generate mutant: $name" >&2; exit "$status" ;;
  esac
  mutant "$name" "$suite" "$var" "$file"
}

# The gate and the pin-only detector are mutated in pr-review.yml and, while it still has them, in pr-ci.yml.
for name in pr-review pr-ci; do
  workflow="$ROOT/.github/workflows/$name.yml"
  # The claude-review job, not the marker text, is the condition, so removing the markers while keeping the job still fails.
  [ "$name" = pr-review ] || grep -q '^  claude-review:' "$workflow" || continue
  binds_head=1
  [ "$name" != pr-ci ] || binds_head=0
  bash "$ROOT/scripts/extract-inline-block.sh" "$workflow" "REVIEW GATE" > "$TMP/gate.$name" || exit 1
  bash "$ROOT/scripts/extract-inline-block.sh" "$workflow" "PIN-ONLY DETECTOR" > "$TMP/scope.$name" || exit 1
  scope_text="$(<"$TMP/scope.$name")"

  printf 'exit 0\n' > "$TMP/gate-exit-0.$name"
  mutant "$name: gate reverted to exit 0" review-gate GATE_SCRIPT "$TMP/gate-exit-0.$name" GATE_BINDS_HEAD=$binds_head

  sed 's/exit 1/exit 0/g' "$TMP/gate.$name" > "$TMP/gate-fail-open.$name"
  mutant "$name: gate fails open on missing verdicts and blocking findings" review-gate GATE_SCRIPT "$TMP/gate-fail-open.$name" GATE_BINDS_HEAD=$binds_head

  cat > "$TMP/scope-skip-workflows.$name" <<'MUTANT'
only=true changed=0
while IFS= read -r -d '' path; do
  changed=1
  case "$path" in .github/workflows/*) ;; *) only=false ;; esac
done < <(git diff --name-only -z "$BASE_SHA" "$HEAD_SHA")
[ "$changed" -eq 1 ] || only=false
echo "pin_only=$only" >> "$GITHUB_OUTPUT"
MUTANT
  mutant "$name: every workflow-only diff skips review" review-scope SCOPE_SCRIPT "$TMP/scope-skip-workflows.$name"

  echo 'echo pin_only=true >> "$GITHUB_OUTPUT"' > "$TMP/scope-always.$name"
  mutant "$name: every diff skips review" review-scope SCOPE_SCRIPT "$TMP/scope-always.$name"

  block_mutant "$name: uses: may match anywhere on the line" review-scope SCOPE_SCRIPT "$scope_text" replace_first '^([[:space:]]*(-' '^(.*(-'
  block_mutant "$name: criss-cross merge bases are not rejected" review-scope SCOPE_SCRIPT "$scope_text" replace_first 'merge-base --all' 'merge-base'

  # The real gate step fails open, but an untouched copy of the gate sits in a step that never runs.
  awk -v gate="$TMP/gate.$name" '
    $0 == "      - name: Detect pin-only Shipyard bump" {
      print "      - name: Decoy"; print "        if: ${{ false }}"; print "        run: |"
      print "          # BEGIN TESTABLE REVIEW GATE"
      while ((getline line < gate) > 0) print "          " line
      print "          # END TESTABLE REVIEW GATE"
    }
    /^      - name: / { in_gate = ($0 == "      - name: Enforce review gate") }
    in_gate { gsub(/exit 1/, "exit 0") }
    { print }
  ' "$workflow" > "$TMP/workflow-decoy.$name.yml"
  mutant "$name: decoy copy of the gate hides a fail-open gate" review-gate WORKFLOW_FILE "$TMP/workflow-decoy.$name.yml" GATE_BINDS_HEAD=$binds_head
done

# --- pr-review.yml only -------------------------------------------------------------------------
WORKFLOW="$ROOT/.github/workflows/pr-review.yml"
bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" "REVIEW GATE" > "$TMP/gate" || exit 1
bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" "PIN REACHABILITY" > "$TMP/reach" || exit 1
bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" "PIN-ONLY DETECTOR" > "$TMP/scope" || exit 1
gate_text="$(<"$TMP/gate")"
reach_text="$(<"$TMP/reach")"
scope_text="$(<"$TMP/scope")"
loader_text="$(awk '/^cat > "\$tmp\/pin-loader.rb" <<.RUBY.$/ { in_loader = 1; next } /^RUBY$/ { in_loader = 0 } in_loader' "$TMP/reach")"

gate_mutant() { block_mutant "pr-review: gate $1" review-gate GATE_SCRIPT "$gate_text" replace_first "$2" "$3"; }
gate_mutant "ignores a required native assignment" 'if [ "${ASSIGNMENT_REQUIRED:-}" = true ] && [ "${ASSIGNMENT_OUTCOME:-}" != success ]; then' 'if false; then'
gate_mutant "ignores unproven pin reachability" 'if [ "${REACHABLE:-}" != true ]; then' 'if false; then'
gate_mutant "skips the reachability proof for pin-only bumps" 'if [ "${REACHABLE:-}" != true ]; then' 'if [ "${REACHABLE:-}" != true ] && [ "${PIN_ONLY:-}" != true ]; then'
gate_mutant "passes a verdict for another commit" 'if [ "$verdict_sha" != "$HEAD_SHA" ]; then' 'if false; then'
gate_mutant "ignores failed or stale findings publication" 'if [ "${PUBLISH_OUTCOME:-}" != success ] || [ "${PUBLISH_STALE:-}" != false ]; then' 'if false; then'
gate_mutant "passes with an unresolved head commit" 'if [[ ! "${HEAD_SHA:-}" =~ ^[0-9a-f]{40}$ ]]; then' 'if false; then'
gate_mutant "accepts a second JSON value after the verdict" "jq -es 'length == 1 and (.[0] | type == \"object\")'" "jq -es 'true'"

ci_mutant() { workflow_mutant "review CI: $1" review-ci-evidence "$WORKFLOW" replace_first "$2" "$3"; }
ci_mutant "accepts another PR" 'str(link["number"]) == pr and' 'True and'
ci_mutant "accepts jobs from an old attempt" ' or job["run_attempt"] != attempt' ''
ci_mutant "ignores a fresh CI snapshot" ' and .[0].ci == .[1].ci' ''
ci_mutant "accepts copied receipts" 'if comment["author"] != "github-actions[bot]":' 'if False:'
ci_mutant "consumes a future-head fix" 'if revision != head and (kind == "false positive at" or subprocess.run(' 'if False and (kind == "false positive at" or subprocess.run('

# The pin-only detector's YAML step: a bump that reads the same as text but not as a document is reviewed.
scope_mutant() { block_mutant "pr-review: detector $1" review-scope SCOPE_SCRIPT "$scope_text" replace_first "$2" "$3"; }
scope_mutant "lets native pin bumps skip assignment" '[[ -n "$stem" &&' '[[ -z "$stem" &&'
scope_mutant "ignores a changed YAML document" 'cmp -s "$tmp/shape-old" "$tmp/shape-new" ||' 'true ||'
scope_mutant "ignores a YAML file the loader refuses" 'shape_of() { git cat-file blob "$1" | ruby "$tmp/pin-loader.rb" shape; }' 'shape_of() { git cat-file blob "$1" | ruby "$tmp/pin-loader.rb" shape || true; }'
scope_mutant "accepts a non-YAML file" '*) needs_review "not a YAML file" "$path"; return 1 ;;' '*) ;;'

reach_mutant() { block_mutant "pr-review: pin reachability $1" pin-reachability REACH_SCRIPT "$reach_text" "$2" "$3" "$4"; }
reach_mutant "drops the forward-only check" replace_first 'done < "$tmp/current"' 'done < /dev/null'
reach_mutant "accepts a pin that is behind its predecessor" replace_first 'ahead | identical) return 0' 'ahead | identical | behind) return 0'
reach_mutant "accepts a diverged pin" replace_first 'ahead | identical) return 0' 'ahead | identical | diverged) return 0'
reach_mutant "falls back to the review on failure (exit 0)" replace_first '; exit 1; }' '; exit 0; }'
reach_mutant "drops the on-main check" replace_first 'compare "$ref" "$SHIPYARD_BRANCH"' 'STATUS=ahead'
reach_mutant "drops the credential check" replace_first '[ -n "${GH_TOKEN:-}" ] ||' 'true ||'
reach_mutant "compares sets, not multisets, of pins" replace_first '| sort > "$4"' '| sort -u > "$4"'
reach_mutant "reads no pins from the base tree" replace_first 'done < "$tmp/tree"' 'done < /dev/null'
reach_mutant "reads only base workflows" replace_first $'  path="${entry#*"$tab"}"\n  yaml_path "$path" || continue' $'  path="${entry#*"$tab"}"\n  case "$path" in .github/workflows/*) ;; *) continue ;; esac'
reach_mutant "reads only .github/workflows" replace_first '.github/*.yml | .github/*.yaml | action.yml | action.yaml | */action.yml | */action.yaml) return 0' '.github/workflows/*.yml | .github/workflows/*.yaml) return 0'
reach_mutant "reads no action.yml outside .github" replace_first '.github/*.yml | .github/*.yaml | action.yml | action.yaml | */action.yml | */action.yaml) return 0' '.github/*.yml | .github/*.yaml) return 0'
reach_mutant "reads no .yaml file" replace_first '.github/*.yml | .github/*.yaml |' '.github/*.yml |'
reach_mutant "follows a changed symlink" replace_first 'regular "$mode_new" || die' 'true || die'
reach_mutant "follows a symlink on the base" replace_first 'regular "${meta%% *}" || die' 'true || die'
reach_mutant "reads a deleted file" replace_first '[ "$status" != D ] || continue' 'true'
reach_mutant "reads a new file's old side" replace_first 'if [ "$status" = A ]; then' 'if false; then'
reach_mutant "accepts several merge bases" replace_first '[[ "$merge_base" =~ ^[0-9a-f]{40,64}$ ]] ||' 'true ||'
reach_mutant "continues after an unreadable file" replace_first $'    || die "cannot read the Shipyard pins in' $'    || echo "cannot read the Shipyard pins in'
reach_mutant "allows floating refs in the head" replace_first 'pins_of head "$blob_new"' 'pins_of base "$blob_new"'
reach_mutant "compares pins of different workflows" replace_first 'if [ "$current_path" != "$path" ] || [ "$current" = "$new" ]; then continue; fi' 'if [ "$current" = "$new" ]; then continue; fi'
reach_mutant "compares a pin with itself" replace_first 'if [ "$current_path" != "$path" ] || [ "$current" = "$new" ]; then continue; fi' 'if [ "$current_path" != "$path" ]; then continue; fi'

# The loader both blocks embed. Its rules are mutated in the Ruby source; the copies are mutated in the workflow.
loader_mutant() { block_mutant "pin loader $1" pin-loader LOADER_SCRIPT "$loader_text" "${4:-replace_first}" "$2" "$3"; }
loader_mutant "matches a pin anywhere in the value (\\A)" '\Ahwhh/shipyard/(\.github/(?:workflows/#{NAME}\.yml|actions/#{NAME}))@([0-9a-f]{40})' 'hwhh/shipyard/(\.github/(?:workflows/#{NAME}\.yml|actions/#{NAME}))@([0-9a-f]{40})'
loader_mutant "matches a pin followed by more lines (\\z)" '@([0-9a-f]{40})\z}' '@([0-9a-f]{40})$}'
loader_mutant "accepts a longer sha" '@([0-9a-f]{40})\z}' '@([0-9a-f]{40,})\z}'
loader_mutant "accepts a shorter sha" '@([0-9a-f]{40})\z}' '@([0-9a-f]{39,40})\z}'
loader_mutant "accepts a name that starts with a dot" "NAME = '[A-Za-z0-9_-][A-Za-z0-9._-]*'" "NAME = '[A-Za-z0-9._-]+'"
loader_mutant "accepts a .yaml workflow" 'workflows/#{NAME}\.yml|' 'workflows/#{NAME}\.ya?ml|'
loader_mutant "accepts a nested action path" 'actions/#{NAME}))@([0-9a-f]{40})' 'actions/.+))@([0-9a-f]{40})'
loader_mutant "recognises Shipyard case-sensitively" '%r{hwhh/shipyard}i' '%r{hwhh/shipyard}'
loader_mutant "recognises only a repository-relative Shipyard" 'value.match?(%r{hwhh/shipyard}i)' 'value.match?(%r{\Ahwhh/shipyard/}i)'
loader_mutant "allows floating refs in every mode" 'MODE == :base &&' 'true &&'
loader_mutant "allows slashes in floating refs" '@([A-Za-z0-9._-]+)\z}' '@(.+)\z}'
loader_mutant "treats a uses key as case-sensitive" "key.value.downcase == 'uses'" "key.value == 'uses'" replace_all
loader_mutant "accepts two spellings of uses" "key.downcase == 'uses' } > 1" "key.downcase == 'uses' } > 99"
loader_mutant "accepts a uses that is not a scalar" "refuse 'a uses that is not a scalar' unless value.is_a?(Psych::Nodes::Scalar)" "nil"
loader_mutant "accepts a non-scalar key" "refuse 'a mapping key that is not a scalar' unless key.is_a?(Psych::Nodes::Scalar)" "nil"
loader_mutant "accepts a duplicate key" "unless keys.uniq.length == keys.length" "unless true"
loader_mutant "accepts a merge key" "if keys.include?('<<')" "if false"
loader_mutant "accepts anchors and aliases" "refuse 'a YAML anchor or alias' if node.anchor" "nil"
loader_mutant "accepts explicit tags" "refuse 'an explicit YAML tag' if node.tag" "nil"
loader_mutant "does not check a key's anchor or tag" "      check_plain(key)" "      nil"
loader_mutant "does not check the uses value's anchor or tag" "        check_plain(value)" "        nil"
loader_mutant "accepts a second document" "documents.length > 1" "documents.length > 99"
loader_mutant "accepts a YAML directive" "unless document.version.empty? && document.tag_directives.empty?" "unless true"
loader_mutant "accepts an oversized file" "if data.bytesize > MAX_BYTES" "if data.bytesize > 10 * MAX_BYTES"
loader_mutant "exits 0 on a refusal" "  exit 1" "  exit 0"
loader_mutant "keeps the ref in the shape" '"#{pin[0]}@__SHIPYARD_PIN__"' '"#{pin[0]}@#{pin[1]}"'
loader_mutant "reports no pins" "pins << pin if pin" "pins << pin if pin && false"
loader_mutant "ignores sequences" "node.children.map { |child| walk(child, pins) }" "[]"

# The embedded copies: one divergent copy is caught by the comparison, both by the loader's own suite.
workflow_mutant "pin loader: the copies differ" pin-loader "$WORKFLOW" replace_first "refuse 'a duplicate mapping key' unless keys.uniq.length == keys.length" "nil"
workflow_mutant "pin loader: both copies lose a rule" pin-loader "$WORKFLOW" replace_all "refuse 'a duplicate mapping key' unless keys.uniq.length == keys.length" "nil"

# pr-ci.yml skips its review only for a pin-only bump its copy of the reachability block proved (while it has one).
PR_CI="$ROOT/.github/workflows/pr-ci.yml"
pr_ci_mutant() { workflow_mutant "pr-ci: $1" pin-reachability "$PR_CI" replace_first "$2" "$3" PR_CI_WORKFLOW_FILE; }
if grep -q '^  claude-review:' "$PR_CI"; then
  pr_ci_mutant "skips the review without proving reachability" " && steps.reach.outputs.reachable == 'true'" ""
  pr_ci_mutant "the decision emits a constant" 'run: echo "pin_only=$PIN_ONLY"' 'run: echo "pin_only=true"'
  pr_ci_mutant "the review reads the raw detector" $'Claude review\n        id: review\n        if: ${{ steps.scope.outputs.pin_only' $'Claude review\n        id: review\n        if: ${{ steps.detect.outputs.pin_only'
  pr_ci_mutant "reachability copy accepts a diverged pin" 'ahead | identical) return 0' 'ahead | identical | diverged) return 0'
fi

workflow_mutant "pr-review: adjudication accepts incomplete blocker coverage" review-adjudication "$WORKFLOW" \
  replace_first '([.[].fingerprint] | sort) == $history[0].active_blockers' 'true'
workflow_mutant "pr-review: adjudication accepts a stale snapshot" review-adjudication "$WORKFLOW" \
  replace_first 'and .history_id == $history_id' ''
workflow_mutant "pr-review: follow-up accepts a human sticky root" review-history "$WORKFLOW" \
  replace_first 'select(.author == "github-actions[bot]" and (.body | startswith(sticky_mark + "\n")))' \
    'select(.body | startswith(sticky_mark + "\n"))'
workflow_mutant "pr-review: follow-up accepts a checkpoint outside the fixed field" review-history "$WORKFLOW" \
  replace_first '(.body // "" | split("\n")[1] // "")' '(.body // "" | split("\n")[-1] // "")'

workflow_mutant "pr-review: follow-up overwrites a checkpoint after a failed review" review-history "$WORKFLOW" \
  replace_first '[ "$DONE" = yes ] && [ "$REACHABLE" = true ] && [ "$PIN_ONLY" != true ]' '[ "$REACHABLE" = true ]'
workflow_mutant "pr-review: follow-up accepts a different PR target" review-history "$WORKFLOW" \
  replace_first '[ "$prev_target" = "$target" ]' 'true'
workflow_mutant "pr-review: follow-up accepts a changed merge base" review-history "$WORKFLOW" \
  replace_first '[ "$(git merge-base --all "$BASE_SHA" "$HEAD_SHA")" = "$prev_merge_base" ]' 'true'
workflow_mutant "pr-review: follow-up accepts a rewritten head" review-history "$WORKFLOW" \
  replace_first 'git merge-base --is-ancestor "$prev_head" "$HEAD_SHA"' 'true'
workflow_mutant "pr-review: follow-up accepts a rewritten base" review-history "$WORKFLOW" \
  replace_first 'git merge-base --is-ancestor "$prev_base" "$BASE_SHA"' 'true'
workflow_mutant "pr-review: stale discussion ignores archived inline roots" review-history "$WORKFLOW" \
  replace_first '[$roots[] | select(.kind == "inline") | .id]' '[$roots[] | select(.kind == "inline" and .active) | .id]'
workflow_mutant "pr-review: stale discussion ignores submitted reviews" review-history "$WORKFLOW" \
  replace_first '(.kind != "inline" and any(' '(.kind == "timeline" and any('
workflow_mutant "pr-review: stale discussion ignores finding permalinks" review-history "$WORKFLOW" \
  replace_first '$references | index($word)' '$active | index($word)'
workflow_mutant "pr-review: history regression accepts a rewritten base" review-history "$WORKFLOW" \
  replace_first 'git merge-base --is-ancestor "$event_base" "$live_base" || {' 'true || {'
workflow_mutant "pr-review: history regression accepts retargeting to another branch" review-history "$WORKFLOW" \
  replace_first 'and .base.ref == $ref' ''
workflow_mutant "pr-review: history regression accepts a different target repository" review-history "$WORKFLOW" \
  replace_first 'and (.base.repo.id | tostring) == $repo' ''
workflow_mutant "pr-review: history regression chooses an ambiguous live merge base" review-history "$WORKFLOW" \
  replace_first 'git merge-base --all "$live_base" "$event_head"' 'git merge-base "$live_base" "$event_head"'
workflow_mutant "pr-review: history regression accepts a changed merge base" review-history "$WORKFLOW" \
  replace_first '[ "$live_merge_base" = "$event_merge_base" ] || exit 2' 'true'
workflow_mutant "pr-review: approval bypasses comparison freshness" pr-review-shape "$WORKFLOW" \
  replace_first 'if ! bash "$RUNNER_TEMP/check-review-comparison.sh" "$EVENT_BASE_SHA" "$HEAD_SHA"; then' 'if false; then'

# The reviewer's shape: each property its security argument rests on must have a failing assertion.
shape_mutant() { workflow_mutant "pr-review: shape $1" pr-review-shape "$WORKFLOW" replace_first "$2" "$3"; }
shape_mutant "adds a job-level if" '    environment: review' $'    if: ${{ github.actor != \'dependabot[bot]\' }}\n    environment: review'
shape_mutant "drops the environment" '    environment: review' '    environment: build'
shape_mutant "falls back to a hosted runner" 'runs-on: [self-hosted, ci-fresh]' 'runs-on: ubuntu-24.04'
shape_mutant "moves onto a persistent runner" 'runs-on: [self-hosted, ci-fresh]' 'runs-on: [self-hosted, linux, x64, ci, ci-review]'
shape_mutant "takes the runner from an input" 'runs-on: [self-hosted, ci-fresh]' 'runs-on: ${{ fromJSON(inputs.review_runs_on) }}'
shape_mutant "checks out the PR head" 'with: { fetch-depth: 0 }' 'with: { fetch-depth: 0, ref: "${{ github.event.pull_request.head.sha }}" }'
shape_mutant "drops the event guard" '[ "$EVENT_NAME" != pull_request_target ]' 'false'
shape_mutant "gives the reviewer a shell" '--tools Read,Grep,Glob' '--tools Read,Grep,Glob,Bash'
shape_mutant "interpolates an expression into a script" 'data="$RUNNER_TEMP/pr-data"' 'data="$RUNNER_TEMP/pr-data-${{ github.event.pull_request.title }}"'
shape_mutant "feeds the gate a constant for reachability" $'          REACHABLE: ${{ steps.reach.outputs.reachable }}\n          PIN_ONLY' $'          REACHABLE: \'true\'\n          PIN_ONLY'
shape_mutant "lets the publisher bypass adjudication" "github.event.pull_request.number != '' && steps.adjudicate.outcome == 'success'" "github.event.pull_request.number != ''"
shape_mutant "lets the gate trust the raw reviewer outcome" 'REVIEW_OUTCOME: ${{ steps.adjudicate.outcome }}' 'REVIEW_OUTCOME: ${{ steps.review.outcome }}'
shape_mutant "fetches the PR without fsck" 'git -c transfer.fsckObjects=true fetch' 'git fetch'
shape_mutant "stops requiring the sha in the schema" '"required":["summary","findings","sha","base_sha","history_id","dispositions"]' '"required":["summary","findings","base_sha","history_id","dispositions"]'
shape_mutant "mints the token from the deprecated app id" 'client-id: ${{ vars.SHIPYARD_APP_CLIENT_ID }}' 'app-id: ${{ vars.SHIPYARD_APP_ID }}'
shape_mutant "installs a toolchain before the pin check" 'git cat-file blob "$2" | ruby' 'gem install psych; git cat-file blob "$2" | ruby'
shape_mutant "runs a second interpreter in the pin check" 'git cat-file blob "$1" | ruby' 'git cat-file blob "$1" | python3 -c pass | ruby'

# The router pipeline's shape: Codex confinement, the broker token's reach and the pin-only guard on every step.
shape_mutant "drops a Codex tool disable" '--disable shell_tool ' ''
shape_mutant "drops Codex's code-mode disable" '--disable code_mode_host ' ''
shape_mutant "lets Codex write the workspace" '--ignore-rules -s read-only' '--ignore-rules -s workspace-write'
shape_mutant "runs Codex unsandboxed" '--ignore-rules -s read-only' '--ignore-rules -s read-only --dangerously-bypass-approvals-and-sandbox'
shape_mutant "runs Codex with the job's environment" 'env -i HOME="$HOME" PATH=' 'env HOME="$HOME" PATH='
shape_mutant "enables Codex agent spawning" 'agents.enabled=false' 'agents.enabled=true'
shape_mutant "enables model web search" 'web_search="disabled"' 'web_search="live"'
shape_mutant "passes unbound history to the source action" 'history-path: ${{ runner.temp }}/pr-data/review-history.json' 'history-path: ${{ github.event.pull_request.body }}'
shape_mutant "makes the source server optional" 'mcp_servers.shipyard.required=true' 'mcp_servers.shipyard.required=false'
shape_mutant "allows another Claude MCP tool" '--allowedTools mcp__shipyard__source' '--allowedTools mcp__shipyard__source,mcp__github__create_issue'
shape_mutant "changes the Codex source executable" 'mcp_servers.shipyard.command="/usr/bin/env"' 'mcp_servers.shipyard.command="/bin/sh"'
shape_mutant "takes the group policy repository from the PR" 'policy-repo: ${{ vars.SHIPYARD_REVIEW_POLICY_REPO }}' 'policy-repo: ${{ github.event.pull_request.title }}'
shape_mutant "drops the policy repository from the source action" $'          policy-repo: ${{ vars.SHIPYARD_REVIEW_POLICY_REPO }}\n' ''
shape_mutant "reverts to a by-name source action pin" './.shipyard-self/.github/actions/review-source' 'hwhh/shipyard/.github/actions/review-source@aa40a7b7bbdc7b0a9b663dc198d2eecc1e3d2b09'
shape_mutant "checks the Shipyard source out at a moving ref" '          ref: ${{ job.workflow_sha }}' '          ref: main'
shape_mutant "persists the Shipyard checkout's credentials" $'          path: .shipyard-self\n          persist-credentials: false' $'          path: .shipyard-self\n          persist-credentials: true'
shape_mutant "drops the Shipyard checkout's read token" $'          token: ${{ steps.shipyard-token.outputs.token }}\n' ''
shape_mutant "drops the source action broker URL" $'          SHIPYARD_REVIEW_BROKER_URL: ${{ vars.SHIPYARD_REVIEW_BROKER_URL }}\n' ''
shape_mutant "mints the pin-reader token for the policy repository too" '          repositories: shipyard' $'          repositories: |\n            shipyard\n            ${{ steps.policy.outputs.name }}'
shape_mutant "mints the policy token for an unvalidated repository" '          repositories: ${{ steps.policy.outputs.name }}' '          repositories: ${{ vars.SHIPYARD_REVIEW_POLICY_REPO }}'
shape_mutant "mints the policy token for a hard-coded owner" '          owner: ${{ steps.policy.outputs.owner }}' '          owner: hwhh'
shape_mutant "mints the policy token for pin-only runs" " && steps.policy.outputs.name != '' }}" ' }}'
shape_mutant "mints the policy token without a validated name" "steps.scope.outputs.pin_only != 'true' && steps.policy.outputs.name != '' }}" "steps.scope.outputs.pin_only != 'true' }}"
shape_mutant "feeds the pin check the policy token" '          GH_TOKEN: ${{ steps.shipyard-token.outputs.token }}' '          GH_TOKEN: ${{ steps.policy-token.outputs.token }}'
shape_mutant "fetches group policy with the pin-reader token" 'policy-token: ${{ steps.policy-token.outputs.token }}' 'policy-token: ${{ steps.shipyard-token.outputs.token }}'
shape_mutant "disconnects the policy mint from the source step" 'id: policy-token' 'id: other-policy-token'
shape_mutant "names the policy repository without validating it" '[[ "$POLICY_REPO" =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$ ]]' 'true'
shape_mutant "fetches group policy with the context token" 'policy-token: ${{ steps.policy-token.outputs.token }}' 'policy-token: ${{ secrets.CONTEXT_REPO_TOKEN }}'
shape_mutant "uses a legacy PAT as the group broker identity" 'broker-token: ${{ secrets.SHIPYARD_REVIEW_BROKER_TOKEN }}' 'broker-token: ${{ secrets.CONTEXT_REPO_TOKEN }}'
shape_mutant "disconnects the group policy token from its mint step" 'id: shipyard-token' 'id: other-token'
shape_mutant "passes caller-selected related repositories to the source action" 'policy-repo: ${{ vars.SHIPYARD_REVIEW_POLICY_REPO }}' $'policy-repo: ${{ vars.SHIPYARD_REVIEW_POLICY_REPO }}\n          related-repos: ${{ inputs.related_repos }}'
shape_mutant "restores the related repositories workflow input" '      context_repo:' $'      related_repos:\n        type: string\n      context_repo:'
shape_mutant "hands Codex the broker token" $'          CODEX_EFFORT: ${{ steps.route.outputs.codex_effort }}' $'          CODEX_EFFORT: ${{ steps.route.outputs.codex_effort }}\n          SHIPYARD_REVIEW_BROKER_TOKEN: ${{ secrets.SHIPYARD_REVIEW_BROKER_TOKEN }}'
shape_mutant "prints Codex's stderr" '2> "$RUNNER_TEMP/codex.stderr"' '2>&1'
shape_mutant "gives the fallback another input" $'        timeout-minutes: 22\n        uses: anthropics/claude-code-action@1d6de8cb0c237e7c15e9e1bdf973826ebae490cc # v1.0.248\n        with:\n' $'        timeout-minutes: 22\n        uses: anthropics/claude-code-action@1d6de8cb0c237e7c15e9e1bdf973826ebae490cc # v1.0.248\n        with:\n          allowed_tools: Bash\n'
shape_mutant "removes the pin-only guard from the lease" $'        id: lease\n        # Codex goes first, or second after a Claude review that produced nothing.\n        if: ${{ steps.scope.outputs.pin_only != \'true\' && ' $'        id: lease\n        # Codex goes first, or second after a Claude review that produced nothing.\n        if: ${{ '
shape_mutant "removes the pin-only guard from the sizing" $'        id: size\n        if: ${{ steps.scope.outputs.pin_only != \'true\' }}' $'        id: size'
shape_mutant "Claude auth runs on pin-only changes" "steps.scope.outputs.pin_only != 'true' && (steps.route.outputs.first == 'claude' || steps.route.outputs.second == 'claude')" "(steps.route.outputs.first == 'claude' || steps.route.outputs.second == 'claude')"
shape_mutant "Claude auth skips fallback routes" "(steps.route.outputs.first == 'claude' || steps.route.outputs.second == 'claude')" "steps.route.outputs.first == 'claude'"
shape_mutant "Claude auth failure blocks Codex fallback" $'        continue-on-error: true\n        timeout-minutes: 1\n        env:' $'        continue-on-error: false\n        timeout-minutes: 1\n        env:'
shape_mutant "Claude primary uses legacy secret" 'claude_code_oauth_token: ${{ steps.claude_auth.outputs.token }}' 'claude_code_oauth_token: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}'
workflow_mutant "Claude fallback uses legacy secret" pr-review-shape "$WORKFLOW" replace_last 'claude_code_oauth_token: ${{ steps.claude_auth.outputs.token }}' 'claude_code_oauth_token: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}'
shape_mutant "Claude primary starts without authentication" " && steps.claude_auth.outcome == 'success' && steps.claude_auth.outputs.token != ''" ""
workflow_mutant "Claude fallback starts without authentication" pr-review-shape "$WORKFLOW" replace_last " && steps.claude_auth.outcome == 'success' && steps.claude_auth.outputs.token != ''" ""
shape_mutant "Claude auth exposes a shared environment credential" 'echo "token=$token" >> "$GITHUB_OUTPUT"' $'echo "token=$token" >> "$GITHUB_OUTPUT"\n          echo "CLAUDE_SETUP_TOKEN=$token" >> "$GITHUB_ENV"'
shape_mutant "Claude auth writes output before masking" $'          echo "::add-mask::$token"\n          echo "token=$token" >> "$GITHUB_OUTPUT"' $'          echo "token=$token" >> "$GITHUB_OUTPUT"\n          echo "::add-mask::$token"'
shape_mutant "Claude merge no longer receives the canary" 'CLAUDE_SETUP_TOKEN: ${{ steps.claude_auth.outputs.token }}' 'CLAUDE_SETUP_TOKEN: ""'
shape_mutant "names the Claude step as the verdict" $'        id: review\n        if: ${{ steps.scope.outputs.pin_only != \'true\' }}\n        continue-on-error: true   # a missing verdict' $'        id: merge\n        if: ${{ steps.scope.outputs.pin_only != \'true\' }}\n        continue-on-error: true   # a missing verdict'
shape_mutant "leases for any runner" '[[ "${RUNNER_NAME:-}" =~ ^fresh-[a-z0-9-]{1,80}$ ]]' '[[ "${RUNNER_NAME:-}" =~ ^.*$ ]]'

workflow_mutant "bounded review: accepts Claude without proof of primary coverage" pr-review-shape "$WORKFLOW" replace_first \
  " && (steps.prompt.outputs.verify_reads != 'true' || steps.claude_coverage.outputs.complete == 'true')" ""
workflow_mutant "bounded review: accepts Claude without proof of fallback coverage" pr-review-shape "$WORKFLOW" replace_first \
  'if [ "${VERIFY_READS:-}" = true ]; then' 'if false; then'
workflow_mutant "bounded review: accepts a mismatched piece receipt" review-bounded "$WORKFLOW" replace_first \
  'response.part_id === id,' 'true,'
workflow_mutant "bounded review: allows unexplained candidate omissions" review-bounded "$WORKFLOW" replace_first \
  'final.dismissed.length === omitted.size' 'true'
workflow_mutant "bounded review: allows an unknown dismissal" review-bounded "$WORKFLOW" replace_first \
  'omitted.delete(dismissal.fingerprint) &&' 'true &&'

# The leased Codex login stays out of the Claude reviewers' reach.
shape_mutant "leaves the login readable for the fallback" '[ ! -e "$auth" ] || chmod 000 "$auth"' '[ ! -e "$auth" ] || chmod 600 "$auth"'
shape_mutant "drops the lock" $'          for auth in "$HOME/.codex/auth.json" "$HOME/.codex/auth.leased.json"; do\n            [ ! -e "$auth" ] || chmod 000 "$auth"\n          done' '          true'
shape_mutant "locks only after a complete lease" "steps.lease.outcome != 'skipped' }}" "steps.lease.outputs.leased == 'true' }}"
shape_mutant "ignores a failed lock" $'        id: lock\n' $'        id: lock\n        continue-on-error: true\n'
workflow_mutant "pr-review: shape drops the login disallow from the fallback only" pr-review-shape "$WORKFLOW" replace_last $'            --disallowedTools \'Read(~/.codex/**)\'\n' ''
workflow_mutant "pr-review: shape drops the login disallow from both Claude steps" pr-review-shape "$WORKFLOW" replace_all $'            --disallowedTools \'Read(~/.codex/**)\'\n' ''

# Codex's output files, the broker token and the prompt's fences.
shape_mutant "prints Codex's stderr file" '          echo "codex exited $CODEX_EXIT"' $'          echo "codex exited $CODEX_EXIT"\n          cat "$RUNNER_TEMP/codex.stderr"'
shape_mutant "prints Codex's stdout file" '          echo "codex exited $CODEX_EXIT"' $'          echo "codex exited $CODEX_EXIT"\n          tail -n 20 "$RUNNER_TEMP/codex.stdout" >&2'
shape_mutant "writes the broker token to the lease outputs" '          echo "leased=true" >> "$GITHUB_OUTPUT"' $'          echo "leased=true" >> "$GITHUB_OUTPUT"\n          echo "token=$SHIPYARD_REVIEW_BROKER_TOKEN" >> "$GITHUB_OUTPUT"'
shape_mutant "exports the broker token to later steps" $'          echo \'{}\' > "$tmp/usage"' $'          echo \'{}\' > "$tmp/usage"\n          echo "SHIPYARD_REVIEW_BROKER_TOKEN=${SHIPYARD_REVIEW_BROKER_TOKEN:-}" >> "$GITHUB_ENV"'
BROKER_LINE=$(grep -m1 -E '^ +BROKER_URL="\$\{SHIPYARD_REVIEW_BROKER_URL:-\}"$' "$WORKFLOW")
shape_mutant "echoes the broker token" "$BROKER_LINE" "$BROKER_LINE"$'\n''          echo "$SHIPYARD_REVIEW_BROKER_TOKEN"'
shape_mutant "pipes the broker token to another command" $'| curl -sS --max-time 75 --max-filesize 65536 -H @- -H \'Content-Type' $'| tee /dev/stderr | curl -sS --max-time 75 --max-filesize 65536 -H @- -H \'Content-Type'
shape_mutant "leases after Claude succeeded" "(steps.claude.outcome != 'success' || steps.claude.outputs.structured_output == '' || (steps.prompt.outputs.verify_reads == 'true' && steps.claude_coverage.outputs.complete != 'true'))" "true"
shape_mutant "uses a fixed fence" 'fence="UNTRUSTED-PR-DATA-$(od -An -tx1 -N16 /dev/urandom | tr -d '"' \\n'"')"' 'fence="UNTRUSTED-PR-DATA-0"'
shape_mutant "ignores a prompt delimiter collision" 'if grep -qF -- "$delim" "$prompt"; then' 'if false; then'
shape_mutant "inlines the PR description into the Claude prompt" $'            printf \'%s\\n\\n\' "$REVIEW_PROMPT"\n' $'            printf \'%s\\n\\n\' "$REVIEW_PROMPT"\n            cat "$RUNNER_TEMP/pr-data/pr-description.md"\n'
shape_mutant "hands the prompt step the PR body" '          REVIEW_PROMPT: ${{ inputs.review_prompt }}' $'          REVIEW_PROMPT: ${{ inputs.review_prompt }}\n          PR_BODY: ${{ github.event.pull_request.body }}'
shape_mutant "passes a GITHUB_* variable to Codex" '            codex exec --skip-git-repo-check' '            GITHUB_REPOSITORY="$GITHUB_REPOSITORY" codex exec --skip-git-repo-check'
shape_mutant "passes the Claude verdict as an environment entry" 'steps.claude.outputs.execution_file' 'steps.claude.outputs.structured_output'
shape_mutant "passes the merged verdict as a gate environment entry" '          REVIEW_OUTCOME: ${{ steps.adjudicate.outcome }}' $'          REVIEW_OUTCOME: ${{ steps.adjudicate.outcome }}\n          OUTPUT: ${{ steps.review.outputs.structured_output }}'
shape_mutant "exports the publisher verdict" '          OUTPUT="$(<"$RUNNER_TEMP/review-verdict.json")"' '          export OUTPUT="$(<"$RUNNER_TEMP/review-verdict.json")"'

# The router, the lease, the Codex verdict check, the merge and the sizing (tests/review-router.sh).
bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" "REVIEW ROUTER" > "$TMP/router" || exit 1
bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" "REVIEW MERGE" > "$TMP/merge" || exit 1
bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" "REVIEW SIZING" > "$TMP/sizing" || exit 1
router_text="$(<"$TMP/router")"
merge_text="$(<"$TMP/merge")"
sizing_text="$(<"$TMP/sizing")"
bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" "CLAUDE AUTH" > "$TMP/claude-auth" || exit 1
claude_auth_text="$(<"$TMP/claude-auth")"
bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" "REVIEW LEASE" > "$TMP/lease" || exit 1
bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" "CODEX VERDICT" > "$TMP/verdict" || exit 1
lease_text="$(<"$TMP/lease")"
verdict_text="$(<"$TMP/verdict")"
bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" "REVIEW VERDICT VALIDATOR" > "$TMP/validator" || exit 1
validator_text="$(<"$TMP/validator")"
router_mutant() { block_mutant "router: $1" review-router ROUTER_SCRIPT "$router_text" replace_first "$2" "$3"; }
router_mutant "lets the writer review" 'if [ "$p" = "$writer" ]; then' 'if false; then'
router_mutant "ignores the environment's broker URL" 'BROKER_URL="${SHIPYARD_REVIEW_BROKER_URL:-}"' 'BROKER_URL=http://192.0.2.1:8787'
router_mutant "carries on without a valid broker URL" $'  echo "::error::SHIPYARD_REVIEW_BROKER_URL is not a valid http(s)://host[:port]"\n  exit 1' '  echo "::warning::no url"'
router_mutant "accepts any scheme" "'^https?://" "'^[a-z]+://"
router_mutant "accepts a path suffix" '(:[1-9][0-9]{0,4})?$'"'" '(:[1-9][0-9]{0,4})?'"'"
router_mutant "accepts userinfo" '[A-Za-z0-9.-]*[A-Za-z0-9])?|' '[A-Za-z0-9.@:-]*[A-Za-z0-9])?|'
router_mutant "allows port 0" '(:[1-9][0-9]{0,4})?$' '(:[0-9]{1,5})?$'
router_mutant "drops the port range" '((BASH_REMATCH[1] > 65535))' 'false'
router_mutant "uses the proxy environment" "--noproxy '*' " ''
router_mutant "follows redirects" 'curl -sS --max-time 75' 'curl -sSL --max-time 75'
router_mutant "allows any scheme on the wire" '--proto "=${BROKER_URL%%:*}"' '--proto "=http,https"'
router_mutant "puts the token on the command line" $'printf \'Authorization: Bearer %s\\n\' "$SHIPYARD_REVIEW_BROKER_TOKEN" \\\n    | curl -sS' $'true | curl -H "Authorization: Bearer $SHIPYARD_REVIEW_BROKER_TOKEN" -sS'
router_mutant "swaps the Claude model" 'claude_model=claude-opus-5-5' 'claude_model=claude-sonnet-5-5'
router_mutant "lowers the Claude effort" 'claude_effort=xhigh' 'claude_effort=high'
router_mutant "swaps the Codex model" 'codex_model=gpt-6.1-sol' 'codex_model=gpt-6-astra'
router_mutant "lowers the Codex effort" 'codex_effort=xhigh' 'codex_effort=high'
claude_auth_mutant() { block_mutant "Claude auth: $1" review-router CLAUDE_AUTH_SCRIPT "$claude_auth_text" replace_first "$2" "$3"; }
claude_auth_mutant "accepts a foreign origin" '!bearer?.startsWith(expected) || !/^[\w-]{43}$/.test(bearer.slice(expected.length))' '!/[\w-]{43}$/.test(bearer || "")'
claude_auth_mutant "accepts a non-repository identity" '!bearer?.startsWith(expected) || !/^[\w-]{43}$/.test(bearer.slice(expected.length))' 'false'
claude_auth_mutant "accepts a broker error response" '[ "$status" = 200 ] || unavailable "broker denied credential or is unavailable"' 'true'
claude_auth_mutant "accepts trailing newline" "fs.readFileSync(file, 'latin1')" "fs.readFileSync(file, 'latin1').trimEnd()"
claude_auth_mutant "accepts a short token" '{24,4096}$/.test(token)' '{1,4096}$/.test(token)'
claude_auth_mutant "accepts invalid token bytes" 'if (!/^sk[-]ant[-]oat01[-][A-Za-z0-9_-]{24,4096}$/.test(token)) process.exit(1);' ''
claude_auth_mutant "loads curl config" 'curl --disable -sS' 'curl -sS'
claude_auth_mutant "omits transport size cap" '--max-filesize 4109 ' ''
claude_auth_mutant "omits transport time cap" '--max-time 30 ' ''
claude_auth_mutant "uses proxy" "--noproxy '*' " ''
claude_auth_mutant "follows redirect" 'curl --disable -sS' 'curl --disable -sSL'
claude_auth_mutant "writes body world-readable" 'umask 077' 'umask 022'
claude_auth_mutant "masks no setup token" 'echo "::add-mask::$token"' 'true'
claude_auth_mutant "leaves temporary credential behind" "trap 'rm -rf -- \"\$tmp\"' EXIT" 'true'
merge_mutant() { block_mutant "merge: $1" review-router MERGE_SCRIPT "$merge_text" replace_first "$2" "$3"; }
merge_mutant "ignores Claude setup token canary" '"${CLAUDE_SETUP_TOKEN:-}" > "$tmp/tokens"' '"" > "$tmp/tokens"'
merge_mutant "drops the leak canary" 'grep -qF -f "$tmp/canaries" "$text" || found=$?' 'found=1'
merge_mutant "checks only the raw verdict" 'for text in "$verdict" "$tmp/strings"; do' 'for text in "$verdict"; do'
merge_mutant "fails open on a grep error" '*) reject "the leak check failed (grep exited $found)" ;;' '*) ;;'
merge_mutant "skips an unreadable login (-r)" '[ -e "$auth" ] || continue' '[ -r "$auth" ] || continue'
merge_mutant "checks only the live login" 'for auth in "$HOME/.codex/auth.json" "$HOME/.codex/auth.leased.json"; do' 'for auth in "$HOME/.codex/auth.json"; do'
merge_mutant "skips the id token" '(.access_token, .id_token)' '(.access_token)'
merge_mutant "canaries only a JWT refresh token's signature" '(.refresh_token | strings), ((.access_token, .id_token)' '((.access_token, .refresh_token, .id_token)'
merge_mutant "uses 25-character windows" 'i + 24 <= ${#token}; i++)); do printf '"'"'%s\n'"'"' "${token:i:24}"' 'i + 25 <= ${#token}; i++)); do printf '"'"'%s\n'"'"' "${token:i:25}"'
merge_mutant "accepts an unreadable auth file" '|| reject "cannot read $auth for the leak check"' '|| continue'
merge_mutant "accepts two JSON values" "jq -es 'length == 1 and" "jq -es 'length >= 1 and"
merge_mutant "accepts a failed Claude source connection" '.status == "connected"' 'true'
merge_mutant "accepts two Claude results" 'select(length == 1) | .[0]' 'select(length >= 1) | .[0]'
merge_mutant "accepts a failed Claude result" 'and .is_error == false' ''
merge_mutant "makes the chosen verdict group-readable" 'umask 077' 'umask 027'
merge_mutant "takes a failed Claude's output" 'if [ "${CLAUDE_OUTCOME:-}" = success ] && [ -n "${CLAUDE_FILE:-}" ]; then' 'if [ -n "${CLAUDE_FILE:-}" ]; then'
merge_mutant "passes with no verdict" 'reject "no reviewer succeeded' 'exit 0; reject "no reviewer succeeded'
lease_mutant() { block_mutant "lease: $1" review-router LEASE_SCRIPT "$lease_text" replace_first "$2" "$3"; }
lease_mutant "ignores the environment's broker URL" 'BROKER_URL="${SHIPYARD_REVIEW_BROKER_URL:-}"' 'BROKER_URL=http://192.0.2.1:8787'
lease_mutant "leases without a valid broker URL" 'not_leased "SHIPYARD_REVIEW_BROKER_URL is not a valid http(s)://host[:port]"' 'true'
lease_mutant "fails the step without a valid broker URL" 'not_leased "SHIPYARD_REVIEW_BROKER_URL is not a valid http(s)://host[:port]"' 'exit 1'
lease_mutant "accepts any scheme" "'^https?://" "'^[a-z]+://"
lease_mutant "accepts a path suffix" '(:[1-9][0-9]{0,4})?$'"'" '(:[1-9][0-9]{0,4})?'"'"
lease_mutant "accepts userinfo" '[A-Za-z0-9.-]*[A-Za-z0-9])?|' '[A-Za-z0-9.@:-]*[A-Za-z0-9])?|'
lease_mutant "allows port 0" '(:[1-9][0-9]{0,4})?$' '(:[0-9]{1,5})?$'
lease_mutant "drops the port range" '((BASH_REMATCH[1] > 65535))' 'false'
lease_mutant "uses the proxy environment" "--noproxy '*' " ''
lease_mutant "follows redirects" 'curl -sS --max-time 75' 'curl -sSL --max-time 75'
lease_mutant "allows any scheme on the wire" '--proto "=${BROKER_URL%%:*}"' '--proto "=http,https"'
lease_mutant "leases for any runner" '[[ "${RUNNER_NAME:-}" =~ ^fresh-[a-z0-9-]{1,80}$ ]] ||' 'true ||'
lease_mutant "puts the token on the command line" $'printf \'Authorization: Bearer %s\\n\' "$SHIPYARD_REVIEW_BROKER_TOKEN" \\\n    | curl -sS' $'true | curl -H "Authorization: Bearer $SHIPYARD_REVIEW_BROKER_TOKEN" -sS'
lease_mutant "writes the login world-readable" $'umask 077\n' $'umask 022\n'
lease_mutant "masks no token" 'echo "::add-mask::$secret"' 'true'
lease_mutant "masks only the refresh token" '(.access_token, .refresh_token, .id_token)' '(.refresh_token)'
lease_mutant "writes no leased copy" 'cp "$tmp/auth.json" "$HOME/.codex/auth.leased.json"' 'true'
verdict_mutant() { block_mutant "codex verdict: $1" review-router VERDICT_SCRIPT "$verdict_text" replace_first "$2" "$3"; }
verdict_mutant "ignores Codex's exit status" '[ "$CODEX_EXIT" -eq 0 ] || exit 1' 'true'
verdict_mutant "accepts any verdict" 'if ! bash "$RUNNER_TEMP/check-review-verdict.sh"' 'if false && bash "$RUNNER_TEMP/check-review-verdict.sh"'
validator_mutant() { block_mutant "verdict validator: $1" review-router VALIDATOR_SCRIPT "$validator_text" replace_first "$2" "$3"; }
validator_mutant "accepts another commit" '.sha == $head and .base_sha' '.base_sha'
validator_mutant "accepts any severity" '(.severity == "blocking")' '(.severity | type == "string")'
validator_mutant "accepts a second JSON value" 'length == 1 and ($history' 'length >= 1 and ($history'
sizing_mutant() { block_mutant "sizing: $1" review-router SIZING_SCRIPT "$sizing_text" replace_first "$2" "$3"; }
sizing_mutant "does not bump .github" '.github/*) bump=github ;;' '.github/*) ;;'
sizing_mutant "bumps sensitive names case-sensitively" "case \"\$(printf '%s' \"\$path\" | tr '[:upper:]' '[:lower:]')\" in" 'case "$path" in'
sizing_mutant "writes the path to the output" 'echo "bump=$bump"; }' 'echo "bump=$bump"; echo "path=$path"; }'

wait
failed=0
killed=0
for id in $(seq "$total"); do
  cat "$TMP/result.$id"
  case "$(<"$TMP/result.$id")" in PASS:*) killed=$((killed + 1)) ;; *) failed=1 ;; esac
done
echo "$killed/$total mutants killed"
exit "$failed"

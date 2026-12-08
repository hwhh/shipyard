#!/usr/bin/env bash
# Shipyard's own actions come from the revision a job was invoked at, never from a by-name pin: the pin would not
# survive a repository swap. Covers the workflows' remaining pins, the checkout verification step and the
# invariant guard's scan scope.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WF="${WORKFLOWS_DIR:-$ROOT/.github/workflows}"
GUARD="${GUARD_ACTION:-$ROOT/.github/actions/invariant-guard/action.yml}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
failed=0
# Fixture repositories commit under a fixed identity whatever the host has configured.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
result() { if [ "$2" = 1 ]; then echo "PASS: $1"; else echo "FAIL: $1 ($3)"; failed=1; fi; }

# --- no by-name action pin remains ---------------------------------------------------------------
pins="$(grep -rnE 'uses:[[:space:]]*hwhh/shipyard/\.github/actions/' "$WF" "$ROOT/.github/actions" || true)"
result "no workflow or action pins a Shipyard action by name" "$([ -z "$pins" ] && echo 1)" "$pins"

# --- every local use has its own checkout and verification, in the same job -------------------
for wf in pr-review pr-ci release-orchestrator; do
  file="$WF/$wf.yml"
  uses=$(grep -cE 'uses: \./\.shipyard-self/\.github/actions/[a-z-]+$' "$file")
  checkouts=$(grep -c 'path: \.shipyard-self$' "$file")
  verifies=$(grep -c -- '- name: Verify the Shipyard checkout$' "$file")
  result "$wf: each local Shipyard action has a checkout and a verification" "$([ "$uses" -ge 1 ] && [ "$uses" = "$checkouts" ] && [ "$uses" = "$verifies" ] && echo 1)" "uses $uses, checkouts $checkouts, verifies $verifies"
  # No other local action path and no checkout of anything but the invoked revision into that directory.
  other=$(grep -E 'uses: \./' "$file" | grep -vcE 'uses: \./\.shipyard-self/\.github/actions/[a-z-]+$')
  result "$wf: no other local action" "$([ "$other" = 0 ] && echo 1)" "$other"
  both=$(grep -c -E 'repository: \$\{\{ job\.workflow_repository \}\}$|ref: \$\{\{ job\.workflow_sha \}\}$' "$file")
  result "$wf: checkouts take the invoked repository and SHA" "$([ "$both" = "$((checkouts * 2))" ] && echo 1)" "$both of $((checkouts * 2))"
done

# --- a caller cannot hide a tree behind the guard's skipped path -------------------------------
# step_script FILE NAME N: the run block of the Nth step called NAME, de-indented
step_script() {
  awk -v name="- name: $2" -v n="$3" '
    in_run && /^ +- / { exit }
    $0 ~ /^ +- name: / { in_step = 0; sub(/^ +/, "", $0); if ($0 == name) { seen++; in_step = (seen == n) } }
    in_step && /^ +run: \|$/ { in_run = 1; next }
    in_run { sub(/^          /, ""); print }
    in_step && /^ +- / { exit }
  ' "$1"
}
for wf in pr-ci release-orchestrator; do
  guards=$(grep -c 'uses: \./\.shipyard-self/\.github/actions/invariant-guard$' "$WF/$wf.yml")
  # The step after each refusal is the Shipyard checkout, and every guard use follows its own refusal.
  next=$(awk '/^ +- name: / { if (prev) print $0; prev = ($0 ~ /Refuse a caller path at \.shipyard-self$/) }' "$WF/$wf.yml" | sort -u)
  refusals=$(grep -c -- '- name: Refuse a caller path at \.shipyard-self$' "$WF/$wf.yml")
  result "$wf: the guard's checkout is preceded by a refusal of a caller .shipyard-self" \
    "$([ "$guards" -ge 1 ] && [ "$refusals" = "$guards" ] && [ "$next" = "      - name: Check out the invoked Shipyard revision" ] && echo 1)" "guards $guards, refusals $refusals, next '$next'"
  for ((i = 1; i <= refusals; i++)); do
    script="$TMP/refuse.$wf.$i.sh"
    step_script "$WF/$wf.yml" 'Refuse a caller path at .shipyard-self' "$i" > "$script"
    caller="$TMP/caller.$wf.$i"
    mkdir -p "$caller/src"
    git -C "$caller" init -q || { result "$wf refusal $i: fixture repository" 0 "git init failed"; continue; }
    echo ordinary > "$caller/src/app.txt"
    git -C "$caller" add -A && git -C "$caller" commit -q -m clean || { result "$wf refusal $i: fixture commit" 0 "git commit failed"; continue; }
    (cd "$caller" && bash "$script" > "$TMP/refuse.log" 2>&1); ok=$?
    result "$wf refusal $i: a caller tree without the path passes" "$([ "$ok" = 0 ] && echo 1)" "exit $ok: $(cat "$TMP/refuse.log")"
    mkdir -p "$caller/src/.shipyard-self"; echo FORBIDDEN_CALL\( > "$caller/src/.shipyard-self/x.txt"
    (cd "$caller" && bash "$script" > "$TMP/refuse.log" 2>&1); ok=$?
    result "$wf refusal $i: a lookalike deeper in the tree is not the checkout path" "$([ "$ok" = 0 ] && echo 1)" "exit $ok"
    mkdir -p "$caller/.shipyard-self"; echo 'FORBIDDEN_CALL(' > "$caller/.shipyard-self/hidden.txt"
    git -C "$caller" add -A && git -C "$caller" commit -q -m tracked || { result "$wf refusal $i: tracked fixture commit" 0 "git commit failed"; continue; }
    (cd "$caller" && bash "$script" > "$TMP/refuse.log" 2>&1); bad=$?
    result "$wf refusal $i: a caller that tracks .shipyard-self is refused with an error" "$([ "$bad" != 0 ] && grep -q '^::error::' "$TMP/refuse.log" && echo 1)" "exit $bad: $(cat "$TMP/refuse.log")"
    git -C "$caller" rm -rq .shipyard-self; ln -s nowhere "$caller/.shipyard-self"
    [ -L "$caller/.shipyard-self" ] && [ ! -e "$caller/.shipyard-self" ] || { result "$wf refusal $i: dangling symlink fixture" 0 "not a dangling symlink"; continue; }
    (cd "$caller" && bash "$script" > "$TMP/refuse.log" 2>&1); bad=$?
    result "$wf refusal $i: a dangling symlink at .shipyard-self is refused" "$([ "$bad" != 0 ] && echo 1)" "exit $bad"
  done
done

# --- the verification step ---------------------------------------------------------------------
# verify_script FILE N: the run block of the Nth "Verify the Shipyard checkout" step, de-indented
verify_script() {
  awk -v n="$2" '
    /- name: Verify the Shipyard checkout$/ { seen++ }
    seen == n && /^ +run: \|$/ { in_run = 1; next }
    in_run && /^ +- / { exit }
    in_run { sub(/^          /, ""); print }
  ' "$1"
}
repo="$TMP/work"
mkdir -p "$repo/.shipyard-self"
git -C "$repo/.shipyard-self" init -q
git -C "$repo/.shipyard-self" commit -q --allow-empty -m one
HEAD_SHA="$(git -C "$repo/.shipyard-self" rev-parse HEAD)"
WRONG_SHA=$(printf '%040d' 1)
run_verify() { # SCRIPT_FILE EXPECTED
  (cd "$repo" && EXPECTED_SHA="$2" bash "$1" > "$TMP/verify.log" 2>&1)
}
n=0
for wf in pr-review pr-ci release-orchestrator; do
  count=$(grep -c -- '- name: Verify the Shipyard checkout$' "$WF/$wf.yml")
  for ((i = 1; i <= count; i++)); do
    n=$((n + 1))
    script="$TMP/verify.$n.sh"
    verify_script "$WF/$wf.yml" "$i" > "$script"
    [ -s "$script" ] || { result "$wf verify step $i has a run block" 0 "empty"; continue; }
    run_verify "$script" "$HEAD_SHA"; ok=$?
    result "$wf verify step $i: passes at the expected SHA" "$([ "$ok" = 0 ] && echo 1)" "exit $ok: $(cat "$TMP/verify.log")"
    run_verify "$script" "$WRONG_SHA"; bad=$?
    result "$wf verify step $i: fails at another SHA" "$([ "$bad" != 0 ] && grep -q '^::error::' "$TMP/verify.log" && echo 1)" "exit $bad: $(cat "$TMP/verify.log")"
    run_verify "$script" ""; none=$?
    result "$wf verify step $i: fails with no SHA reported" "$([ "$none" != 0 ] && echo 1)" "exit $none"
    run_verify "$script" "${HEAD_SHA:0:39}"; short=$?
    result "$wf verify step $i: fails with a short SHA" "$([ "$short" != 0 ] && echo 1)" "exit $short"
    mv "$repo/.shipyard-self" "$repo/gone"
    run_verify "$script" "$HEAD_SHA"; missing=$?
    run_verify "$script" ""; missing_none=$?
    mv "$repo/gone" "$repo/.shipyard-self"
    result "$wf verify step $i: fails with no checkout" "$([ "$missing" != 0 ] && [ "$missing_none" != 0 ] && echo 1)" "exit $missing, with no SHA $missing_none"
  done
done
result "the verification steps found" "$([ "$n" = 4 ] && echo 1)" "$n steps"

# --- the invariant guard skips the Shipyard checkout, not the caller ------------------------------
guard_script="$TMP/guard.sh"
awk '/^ +run: \|$/ { in_run = 1; next } in_run { sub(/^        /, ""); print }' "$GUARD" > "$guard_script"
ws="$TMP/ws"
action_dir="$ws/.shipyard-self/.github/actions/invariant-guard"
mkdir -p "$action_dir" "$ws/src"
echo "ordinary caller code" > "$ws/src/app.txt"
echo "FORBIDDEN_CALL(" > "$ws/.shipyard-self/note.txt"
run_guard() { # ACTION_PATH [SEARCH_PATH]
  (cd "$ws" && GITHUB_ACTION_PATH="$1" MUST_EXIST='' FORBIDDEN='FORBIDDEN_CALL\(' SEARCH_PATH="${2:-.}" bash "$guard_script" > "$TMP/guard.log" 2>&1)
}
run_guard "$action_dir"; status=$?
result "guard: a pattern only in the Shipyard checkout passes" "$([ "$status" = 0 ] && echo 1)" "exit $status: $(cat "$TMP/guard.log")"
echo "FORBIDDEN_CALL(" > "$ws/src/bad.txt"
run_guard "$action_dir"; status=$?
result "guard: the same pattern in the caller tree fails and names the file" "$([ "$status" != 0 ] && grep -q 'src/bad.txt' "$TMP/guard.log" && ! grep -q 'shipyard-self' "$TMP/guard.log" && echo 1)" "exit $status: $(cat "$TMP/guard.log")"
rm "$ws/src/bad.txt"
run_guard "$action_dir" src; status=$?
result "guard: a narrower search path still passes" "$([ "$status" = 0 ] && echo 1)" "exit $status"
# Only the checkout is skipped: a lookalike directory in the caller tree is scanned.
mkdir -p "$ws/src/.shipyard-self"; echo "FORBIDDEN_CALL(" > "$ws/src/.shipyard-self/x.txt"
run_guard "$action_dir"; status=$?
result "guard: a same-named directory elsewhere in the caller tree is scanned" "$([ "$status" != 0 ] && grep -q 'src/.shipyard-self/x.txt' "$TMP/guard.log" && echo 1)" "exit $status"
rm -rf "$ws/src/.shipyard-self"
# The guard run from outside the search path (a remote action) scans everything, so the exclusion is what lets the checkout pass.
mkdir -p "$TMP/elsewhere/.github/actions/invariant-guard"
run_guard "$TMP/elsewhere/.github/actions/invariant-guard"; status=$?
result "guard: with the action elsewhere, the checkout's pattern is found" "$([ "$status" != 0 ] && echo 1)" "exit $status"

exit "$failed"

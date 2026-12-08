#!/usr/bin/env bash
# Proves HEAD's tree is publishable: a one-commit snapshot of it passes scripts/publish_gate.py with only the
# listed allowlist entries, and the same snapshot with a planted term fails, so a pass is not vacuous.
# The gate is a pinned copy of Lattice scripts/publish_gate.py (see CONTRIBUTING.md); a real owner-term
# file is never read here, only a synthetic one.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir "$WORK/home" "$WORK/snap"
# Every git call runs with only this environment, so a caller's GIT_DIR, GIT_INDEX_FILE or GIT_WORK_TREE cannot
# redirect the snapshot into a real checkout (mirrors Lattice tests/reference/publish_tree.py).
NOREPLY=proof@users.noreply.github.com
git_clean() {
  env -i PATH="$PATH" LC_ALL=C HOME="$WORK/home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 \
    GIT_AUTHOR_NAME=proof GIT_AUTHOR_EMAIL=$NOREPLY GIT_COMMITTER_NAME=proof GIT_COMMITTER_EMAIL=$NOREPLY \
    git --no-replace-objects -c commit.gpgsign=false -c core.hooksPath=/dev/null "$@"
}
git_snap() { git_clean -C "$WORK/snap" "$@"; }

tree="$(git_clean -C "$ROOT" rev-parse 'HEAD^{tree}')"
git_clean -C "$ROOT" archive HEAD | tar -x -C "$WORK/snap"
git_snap init -q -b main
git_snap add -A
git_snap commit -q -m snapshot
# export-ignore would drop files from the archive unseen, so the snapshot must hold exactly HEAD's tree.
[ "$(git_snap rev-parse 'HEAD^{tree}')" = "$tree" ] || fail "the snapshot tree differs from HEAD's tree (export-ignore?)"
term="zq-proof""-term" # split so this file does not hold its own term
printf "%s\n" "$term" > "$WORK/terms"

gate() { python3 -I "$ROOT/scripts/publish_gate.py" --repo "$WORK/snap" --terms "$WORK/terms" --allow "$ROOT/docs/publish-allowlist.json" --expect-root "$(git_snap rev-parse HEAD)" --expect-tree "$1"; }

gate "$tree" || fail "the HEAD snapshot does not pass the publication gate"
pass_msg="PASS: HEAD's tree passes the publication gate as a one-commit snapshot"

printf "planted %s\n" "$term" > "$WORK/snap/planted.txt"
git_snap add -A
git_snap commit -q --amend -m snapshot # still one root commit, so only the term rule can fail
code=0
python3 -I "$ROOT/scripts/publish_gate.py" --repo "$WORK/snap" --terms "$WORK/terms" --allow "$ROOT/docs/publish-allowlist.json" \
  --expect-root "$(git_snap rev-parse HEAD)" --expect-tree "$(git_snap rev-parse 'HEAD^{tree}')" >"$WORK/out" 2>&1 || code=$?
[ "$code" = 1 ] || fail "a planted term did not fail the gate with exit 1 (exit $code)"
# Findings are tab-separated records (rule, location, excerpt); the summary line has no tab and is skipped.
awk -F'\t' '/^publish_gate: / { next } NF { n++; if ($1 != "term") bad++ } END { exit !(n > 0 && !bad) }' "$WORK/out" \
  || fail "a planted term did not fail the gate with only term findings"
echo "$pass_msg"
echo "PASS: a planted term fails the gate with exit 1"

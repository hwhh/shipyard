#!/usr/bin/env bash
set -euo pipefail

ROOT=${SHIPYARD_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/shipyard-auto-merge-test.XXXXXX")
trap 'rm -rf -- "$TEST_ROOT"' EXIT
mkdir -p "$TEST_ROOT/bin" "$TEST_ROOT/seed/.github/workflows"
git -C "$TEST_ROOT/seed" init -q -b main
git -C "$TEST_ROOT/seed" config user.name test
git -C "$TEST_ROOT/seed" config user.email test@example.com
printf '%s\n' 'jobs:' '  ci:' '    uses: hwhh/shipyard/.github/workflows/pr-ci.yml@main' \
  > "$TEST_ROOT/seed/.github/workflows/pr.yml"
git -C "$TEST_ROOT/seed" add .
git -C "$TEST_ROOT/seed" commit -qm base
git clone -q --bare "$TEST_ROOT/seed" "$TEST_ROOT/remote.git"
printf '["test/consumer"]\n' > "$TEST_ROOT/registry.json"

cat > "$TEST_ROOT/bin/gh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
case "$*" in
  'auth status'|'auth setup-git') ;;
  'api repos/test/consumer --jq '*)
    jq -nr --argjson auto_merge "${ALLOW_AUTO_MERGE:-true}" \
      '{default_branch:"main", allow_auto_merge:$auto_merge, allow_squash_merge:true} | '"$4" ;;
  'repo clone '*) git clone -q "file://$TEST_ROOT/remote.git" "$4" "${@:6}" ;;
  'api -X GET repos/test/consumer/pulls '*)
    if [ -f "$TEST_ROOT/pr" ]; then echo 7; fi ;;
  'api -X POST repos/test/consumer/pulls '*) touch "$TEST_ROOT/pr"; echo 7 ;;
  'api -X PATCH repos/test/consumer/pulls/7 '*) printf '%s\n' updated >> "$TEST_ROOT/pr-updates" ;;
  'pr merge '*)
    printf '%s\n' "$*" >> "$TEST_ROOT/merges"
    exit "${MERGE_EXIT:-0}" ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
SH
chmod +x "$TEST_ROOT/bin/gh"
export TEST_ROOT
export PATH="$TEST_ROOT/bin:$PATH"
export SHIPYARD_CONSUMERS_FILE="$TEST_ROOT/registry.json"
# CI checks out only the PR commit, so a scratch Shipyard repo holds the scripts and its own origin/main.
SHIPYARD="$TEST_ROOT/shipyard"
mkdir -p "$SHIPYARD/scripts" "$SHIPYARD/.github/workflows"
printf '%s\n' 'jobs:' '  claude-review:' '    runs-on: ubuntu-latest' > "$SHIPYARD/.github/workflows/pr-ci.yml"
git -C "$SHIPYARD" init -q -b main
git -C "$SHIPYARD" add .github
cp "$ROOT/scripts/rollout-consumers.sh" "$ROOT/scripts/update-shipyard-pins.sh" "$SHIPYARD/scripts/"
for message in older target; do
  git -C "$SHIPYARD" -c user.name=test -c user.email=test@example.com commit -q --allow-empty -m "$message"
done
git -C "$SHIPYARD" update-ref refs/remotes/origin/main HEAD
target=$(git -C "$SHIPYARD" rev-parse origin/main)
older=$(git -C "$SHIPYARD" rev-parse origin/main^)

"$SHIPYARD/scripts/rollout-consumers.sh" --sha "$older" --dry-run >/dev/null
test ! -f "$TEST_ROOT/pr"
test ! -f "$TEST_ROOT/merges"

"$SHIPYARD/scripts/rollout-consumers.sh" --sha "$older" >/dev/null
head_sha=$(git --git-dir="$TEST_ROOT/remote.git" rev-parse ci/shipyard-rollout)
expected="pr merge 7 --repo test/consumer --auto --squash --match-head-commit $head_sha"
test "$(cat "$TEST_ROOT/merges")" = "$expected"

# An unchanged rollout still re-arms auto-merge on the existing PR.
"$SHIPYARD/scripts/rollout-consumers.sh" --sha "$older" >/dev/null
test "$(wc -l < "$TEST_ROOT/merges" | tr -d ' ')" -eq 2
test "$(tail -n 1 "$TEST_ROOT/merges")" = "$expected"

# Disabling auto-merge prevents changes to an existing rollout branch or PR, even for a forward roll.
if ALLOW_AUTO_MERGE=false "$SHIPYARD/scripts/rollout-consumers.sh" --sha "$target" >"$TEST_ROOT/output" 2>&1; then
  echo 'rollout continued with auto-merge disabled' >&2
  exit 1
fi
grep -F 'Allow auto-merge' "$TEST_ROOT/output" >/dev/null
test "$(git --git-dir="$TEST_ROOT/remote.git" rev-parse ci/shipyard-rollout)" = "$head_sha"
test "$(cat "$TEST_ROOT/pr-updates")" = updated
test "$(wc -l < "$TEST_ROOT/merges" | tr -d ' ')" -eq 2

# A changed Shipyard target updates the existing PR and uses its new head.
"$SHIPYARD/scripts/rollout-consumers.sh" --sha "$target" >/dev/null
updated_head=$(git --git-dir="$TEST_ROOT/remote.git" rev-parse ci/shipyard-rollout)
test "$updated_head" != "$head_sha"
test "$(tail -n 1 "$TEST_ROOT/merges")" = \
  "pr merge 7 --repo test/consumer --auto --squash --match-head-commit $updated_head"

if MERGE_EXIT=1 "$SHIPYARD/scripts/rollout-consumers.sh" --sha "$target" >/dev/null 2>&1; then
  echo 'auto-merge failure was ignored' >&2
  exit 1
fi

git --git-dir="$TEST_ROOT/remote.git" update-ref refs/heads/main "$updated_head"
merge_count=$(wc -l < "$TEST_ROOT/merges")
"$SHIPYARD/scripts/rollout-consumers.sh" --sha "$target" >/dev/null
test "$(wc -l < "$TEST_ROOT/merges")" = "$merge_count"
echo 'consumer auto-merge tests passed'

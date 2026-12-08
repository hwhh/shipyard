#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORKFLOW="${WORKFLOW_FILE:-$ROOT/.github/workflows/pr-review.yml}"
REVIEW_NODE="$(command -v node || true)"
if [ -z "$REVIEW_NODE" ] && [ -n "${RUNNER_TEMP:-}" ]; then
  REVIEW_NODE="$RUNNER_TEMP/../../externals/node24/bin/node"
fi
if [ ! -x "$REVIEW_NODE" ]; then
  echo 'The bounded review fixture requires Node.js.' >&2
  exit 1
fi
export REVIEW_NODE
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export RUNNER_TEMP="$TMP/runner" HOME="$TMP/home"
export GITHUB_WORKSPACE="$TMP/repo" GITHUB_OUTPUT="$TMP/github-output"
export CODEX_MODEL=fixture CODEX_EFFORT=high REVIEW_PROMPT='Review the permission policy.'
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME=fixture GIT_COMMITTER_NAME=fixture
export GIT_AUTHOR_EMAIL=fixture@example.invalid GIT_COMMITTER_EMAIL=fixture@example.invalid
mkdir -p "$RUNNER_TEMP/pr-data" "$RUNNER_TEMP/review-context" "$HOME"
git init -q --template= "$GITHUB_WORKSPACE"
cd "$GITHUB_WORKSPACE"
# One edited file is deliberately larger than a request. Large patches are dominated by
# deletions, so exercise deletion records as well as the terminal change with a new finding.
python3 - <<'PY'
from pathlib import Path

with Path("policy.txt").open("w") as policy:
    for n in range(1700):
        policy.write(f"rule-{n:04d}: mandatory for owned resources " + "policy=private," * 32 + "\n")
PY
git add policy.txt
git commit -qm "baseline policy"
BASE_SHA="$(git rev-parse HEAD)"
python3 - <<'PY'
from pathlib import Path

with Path("policy.txt").open("w") as policy:
    for n in range(1700):
        policy.write(f"change-{n:04d}: updated permission " + "policy=tenant," * 32 + "\n")
    policy.write("fixture-terminal-public-override\n")
PY
git add policy.txt
git commit -qm "adjust policy"
HEAD_SHA="$(git rev-parse HEAD)"
export BASE_SHA HEAD_SHA
data="$RUNNER_TEMP/pr-data"
git diff --no-color --no-ext-diff --no-textconv --unified=30 "$BASE_SHA...$HEAD_SHA" > "$data/pr.diff"
git diff --name-status --no-ext-diff --no-textconv "$BASE_SHA...$HEAD_SHA" > "$data/changed-files.txt"
printf 'Update tenant policy entries.\n' > "$data/pr-description.md"
jq -cn --arg base "$BASE_SHA" --arg head "$HEAD_SHA" '{
  trees:[{tree:"base",status:"available",sha:$base},{tree:"head",status:"available",sha:$head}]
}' > "$RUNNER_TEMP/review-context/manifest.json"
printf '{"mcpServers":{"shipyard":{"command":"/usr/bin/env","args":["-i","PATH=/usr/bin:/bin"]}}}\n'   > "$RUNNER_TEMP/review-context/mcp.json"

extract() { bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" "$1"; }
extract 'REVIEW STICKY FORMAT' > "$RUNNER_TEMP/review-sticky.jq"
extract 'REVIEW VERDICT VALIDATOR' > "$RUNNER_TEMP/check-review-verdict.sh"
extract 'REVIEW PROMPT' > "$TMP/prompt"
extract 'REVIEW MERGE' > "$TMP/merge"
extract 'REVIEW ADJUDICATION' > "$TMP/adjudicate"
extract 'REVIEW GATE' > "$TMP/gate"

export REVIEWER_FIXTURE="$ROOT/tests/fixtures/bounded-reviewer.py"
ruby -ryaml -rjson -e 'puts JSON.generate(YAML.safe_load(STDIN.read).fetch("jobs").fetch("claude-review").fetch("steps"))'   < "$WORKFLOW" > "$TMP/steps"
# As in review-source-providers.sh, substitute only the provider executable. The inline
# code still chooses the requests and performs coverage checks, aggregation and validation.
jq -r '.[] | select(.id == "codex").run | sub("codex exec "; "python3 \"$REVIEWER_FIXTURE\" exec ")' "$TMP/steps" > "$TMP/codex"

history() {
  jq -cn --arg base "$BASE_SHA" --arg head "$HEAD_SHA" --argjson blockers "$1" --argjson comments "$2" '{
    base_sha:$base,head_sha:$head,active_blockers:$blockers,findings:[],comments:$comments
  }' > "$data/review-history.json"
}

gate() {
  REACHABLE=true PIN_ONLY=false REVIEW_OUTCOME="$1" PUBLISH_OUTCOME=success PUBLISH_STALE=false     bash "$TMP/gate" > "$TMP/gate-log" 2>&1
}

fail() { echo "FAIL: $*" >&2; exit 1; }
prepare() {
  printf '%s\n' "$1" > "$HOME/fixture-mode"
  printf '%s\n' "$data/review-history.json" > "$HOME/fixture-history"
  rm -f "$HOME/fixture-trace" "$RUNNER_TEMP/review-verdict.json" "$RUNNER_TEMP/codex-verdict.json"
  : > "$GITHUB_OUTPUT"
  bash "$TMP/prompt"
  grep -Fxq 'verify_reads=true' "$GITHUB_OUTPUT" || fail "large comparison did not select bounded review"
  : > "$GITHUB_OUTPUT"
}

run_codex() {
  bash "$TMP/codex" > "$TMP/codex-log" 2>&1
}

merge() {
  CODEX_OUTCOME="$1" bash "$TMP/merge" > "$TMP/merge-log" 2>&1
}

run_valid() {
  if ! run_codex; then
    cat "$TMP/codex-log" >&2
    if [ -f "$RUNNER_TEMP/codex.stderr" ]; then cat "$RUNNER_TEMP/codex.stderr" >&2; fi
    fail "bounded Codex review failed"
  fi
  grep -Fxq 'produced=true' "$GITHUB_OUTPUT" || fail "complete Codex verdict was unavailable"
  merge success || fail "complete Codex verdict did not reach merge"
  bash "$TMP/adjudicate" || fail "complete Codex verdict could not be adjudicated"
}

should_reject() {
  if run_codex; then fail "$1 reached the selected review"; fi
  if grep -Fxq 'produced=true' "$GITHUB_OUTPUT"; then fail "$1 advertised a complete verdict"; fi
  if merge failure; then fail "$1 produced a publisher input"; fi
  if gate failure; then fail "$1 passed the gate"; fi
  echo "PASS: $1"
}

for mode in missing mismatch failed; do
  history '[]' '[]'
  prepare "$mode"
  should_reject "$mode final part response stays unavailable"
  jq -es '.[-1].terminal == true' "$HOME/fixture-trace" >/dev/null || fail "$mode did not reach the final part"
done

history '[]' '[]'
prepare retain
run_valid
python3 - "$data/pr.diff" "$HOME/fixture-trace" <<'PY'
import hashlib
import json
from pathlib import Path
import sys

patch = Path(sys.argv[1]).read_bytes()
events = [json.loads(event) for event in Path(sys.argv[2]).read_text().splitlines()]
assert len(events) > 2 and events[-1] == {"synthesis": True}
cursor = 0
for event in events[:-1]:
    start, stop = event["start"], event["stop"]
    assert start == cursor and start < stop <= len(patch)
    piece = patch[start:stop]
    assert piece.endswith(b"\n")
    assert event["bytes"] == len(piece)
    assert event["digest"] == hashlib.sha256(piece).hexdigest()
    cursor = stop
assert cursor == len(patch)
PY
jq -e 'any(.findings[]; .fingerprint == "fixture-terminal-blocker" and .severity == "blocking")' \
  "$RUNNER_TEMP/review-verdict.json" > /dev/null || fail "synthesis silently dropped a part finding"
if gate success; then fail "a retained part blocker allowed approval"; fi
echo 'PASS: one large file is delivered exactly once, with its final blocker retained after synthesis'

history '[]' '[]'
prepare dismiss
run_valid
jq -e '.findings == []' "$RUNNER_TEMP/review-verdict.json" >/dev/null || fail "a disproved candidate survived synthesis"
gate success || fail "a reasoned dismissal was rejected"
echo 'PASS: a whole-PR dismissal clears a disproved candidate'

prepare additional
run_valid
jq -e '[.findings[].fingerprint] == ["cross-piece-bug"]' "$RUNNER_TEMP/review-verdict.json" >/dev/null ||
  fail "synthesis lost its newly demonstrated cross-piece defect"
if gate success; then fail "a new whole-PR blocker allowed approval"; fi
echo 'PASS: synthesis can raise a new material finding while dismissing a slice candidate'

for mode in omission missing-dismissed overlap duplicate unknown blank extra downgrade slice-nit overflow stale; do
  history '[]' '[]'
  prepare "$mode"
  should_reject "$mode cannot yield a clean verdict"
  case "$mode" in
    overflow)
      jq -es '[.[] | select(has("start"))] | length >= 2' "$HOME/fixture-trace" >/dev/null ||
        fail "overflow did not exceed the aggregate limit" ;;
    slice-nit)
      jq -es '.[-1].terminal == true' "$HOME/fixture-trace" >/dev/null || fail "slice-nit missed its candidate" ;;
    *)
      jq -es '.[-1].synthesis == true' "$HOME/fixture-trace" >/dev/null || fail "$mode did not reach synthesis" ;;
  esac
done

history '["fixture-prior-blocker"]' '[{"kind":"timeline","id":20,"body":"Rebuttal: the existing deny rule still applies."}]'
prepare rebuttal
run_valid
jq -e '.dispositions | any(.fingerprint == "fixture-prior-blocker" and .decision == "rebutted")' \
  "$RUNNER_TEMP/review-verdict.json" > /dev/null || fail "fresh rebuttal was not adjudicated"
gate success || fail "complete review with an adjudicated rebuttal was rejected"
echo 'PASS: whole-PR synthesis has fresh history and explicit dispositions'

python3 - "$data/review-history.json" "$data/pr-description.md" "$RUNNER_TEMP/review-context/manifest.json" <<'PY'
import json
from pathlib import Path
import sys

history_path, description, source_inventory = map(Path, sys.argv[1:])
history = json.loads(history_path.read_text())
history["comments"] = [{"kind": "timeline", "id": 30, "body": "h" * 250_000}]
history_path.write_text(json.dumps(history))
description.write_text("🌲" * 60_000)
inventory = json.loads(source_inventory.read_text())
inventory["official_references"] = [{"text_chunks": ["m" * 500] * 45} for _ in range(10)]
source_inventory.write_text(json.dumps(inventory))
PY
prepare common
should_reject 'an oversized shared envelope stays unavailable'
test ! -e "$HOME/fixture-trace" || fail "an oversized shared envelope invoked Codex"

BASE_SHA="$HEAD_SHA"
python3 - <<'PY'
from pathlib import Path
Path("overlong.txt").write_text("x" * 710_000 + "\n")
PY
git add overlong.txt
git commit -qm "add one long line"
HEAD_SHA="$(git rev-parse HEAD)"
git diff --no-color --no-ext-diff --no-textconv --unified=30 "$BASE_SHA...$HEAD_SHA" > "$data/pr.diff"
git diff --name-status --no-ext-diff --no-textconv "$BASE_SHA...$HEAD_SHA" > "$data/changed-files.txt"
printf 'Add a permission manifest.\n' > "$data/pr-description.md"
jq -cn --arg base "$BASE_SHA" --arg head "$HEAD_SHA" '{
  trees:[{tree:"base",status:"available",sha:$base},{tree:"head",status:"available",sha:$head}]
}' > "$RUNNER_TEMP/review-context/manifest.json"
history '[]' '[]'
prepare overlong
should_reject 'an overlong patch line stays unavailable'
if [ -f "$HOME/fixture-trace" ]; then
  jq -es 'all(.[]; has("start") and has("synthesis") == false)' "$HOME/fixture-trace" >/dev/null ||
    fail "an overlong patch line reached synthesis"
fi

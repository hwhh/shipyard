#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORKFLOW="${WORKFLOW_FILE:-$ROOT/.github/workflows/pr-review.yml}"
SOURCE_NODE="$(command -v node || true)"
if [ -z "$SOURCE_NODE" ] && [ -n "${RUNNER_TEMP:-}" ]; then
  SOURCE_NODE="$RUNNER_TEMP/../../externals/node24/bin/node"
fi
if [ ! -x "$SOURCE_NODE" ]; then
  echo 'The provider source fixture requires Node.js.' >&2
  exit 1
fi

TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
# shellcheck source=tests/fixtures/review-source-checkout.sh
source "$ROOT/tests/fixtures/review-source-checkout.sh"
stage_review_source "$ROOT" "$TMP/release"
SOURCE_HELPER="$TMP/release/.github/actions/review-source/source.cjs"
export RUNNER_TEMP="$TMP/runner" HOME="$TMP/home"
export GITHUB_OUTPUT="$TMP/output" REVIEW_PROMPT='Review the JSONL change.'
export PYTHONDONTWRITEBYTECODE=1 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
mkdir -p "$RUNNER_TEMP/pr-data" "$HOME"
repo="$TMP/repo"
git init -q --template= "$repo"
git -C "$repo" config user.name fixture
git -C "$repo" config user.email fixture@example.invalid
cat > "$repo/stage.py" <<'PYTHON'
import json

def build_result(message):
    return {"summary": message}

def emit_review_event(message):
    return json.dumps(build_result(message), ensure_ascii=True) + "\n"
PYTHON
cat > "$repo/adapter.py" <<'PYTHON'
from decoder import records
from stage import emit_review_event

def publish(message):
    return {"output": records(emit_review_event(message))}
PYTHON
mkdir -p "$repo/.github" "$TMP/references"
python3 - "$TMP/references" "$repo/.github/review-references.json" <<'PYTHON'
import json
from pathlib import Path
import sys

catalog = []
for name, sample in [("wire.md", "The wire format uses LF as its record separator.\n"),
                     ("escaping.md", 'Quoted "field"\t\\\r\n'),
                     ("unicode.md", "a" * 511 + "🌲")]:
    pattern = sample.encode()
    repeats, padding = divmod(24 * 1024, len(pattern))
    Path(sys.argv[1], name).write_bytes(pattern * repeats + b"." * padding)
    catalog.append({"url": "https://github.com/fixture/format-docs/blob/0123456789abcdef0123456789abcdef01234567/" + name,
                    "attribution": "Fixture authors", "paths": ["stage.py"]})
Path(sys.argv[2]).write_text(json.dumps(catalog))
PYTHON
# The owner nominated this earlier version. The current base, head and working
# tree all contain different text, so a lookup against any of them is observable.
python3 - "$TMP/north-star" <<'PYTHON'
import sys
from pathlib import Path
Path(sys.argv[1]).write_bytes(("Protect each recording 🌲 without changing its contents.\r\n" + "evidence " * 120 + "\n").encode())
PYTHON
cp "$TMP/north-star" "$repo/GOAL [recording].md"
git -C "$repo" add -- ':(literal)GOAL [recording].md'
git -C "$repo" commit -qm nomination
plan_sha=$(git -C "$repo" rev-parse HEAD)
printf 'Different current goal\n' > "$repo/GOAL [recording].md"
git -C "$repo" add .
git -C "$repo" commit -qm base
BASE_SHA="$(git -C "$repo" rev-parse HEAD)"
sed 's/ensure_ascii=True/ensure_ascii=False/' "$repo/stage.py" > "$TMP/stage.py"
mv "$TMP/stage.py" "$repo/stage.py"
git -C "$repo" commit -qam head
HEAD_SHA="$(git -C "$repo" rev-parse HEAD)"
export BASE_SHA HEAD_SHA
data="$RUNNER_TEMP/pr-data"
git -C "$repo" diff --no-ext-diff -U30 "$BASE_SHA" "$HEAD_SHA" > "$data/pr.diff"
git -C "$repo" diff --name-status "$BASE_SHA" "$HEAD_SHA" > "$data/changed-files.txt"
printf 'Keep Unicode in the JSONL recording. This rolls out with the decoder revision linked in the review discussion.\n' > "$data/pr-description.md"
jq -cn --arg base "$BASE_SHA" --arg head "$HEAD_SHA" \
  '{pull_request:{number:1,base:{sha:$base,repo:{full_name:"fixture/lattice"}},head:{sha:$head},body:""}}' > "$TMP/event"

peer="$TMP/peer"
git init -q --template= "$peer"
git -C "$peer" config user.name fixture
git -C "$peer" config user.email fixture@example.invalid
cat > "$peer/decoder.py" <<'PYTHON'
import json

def records(raw):
    return [json.loads(line) for line in raw.split("\n") if line]
PYTHON
git -C "$peer" add decoder.py
git -C "$peer" commit -qm decoder
git -C "$peer" rev-parse HEAD > "$TMP/peer-default"
git -C "$peer" checkout -q --detach
sed 's/split("\\n")/splitlines()/' "$peer/decoder.py" > "$TMP/decoder.py"
mv "$TMP/decoder.py" "$peer/decoder.py"
git -C "$peer" commit -qam decoder-update
git -C "$peer" rev-parse HEAD > "$TMP/peer-2"
git -C "$peer" update-ref refs/pull/2/head HEAD
git -C "$peer" checkout -q --detach "$(cat "$TMP/peer-default")"
sed 's/if line]/if line.strip()]/' "$peer/decoder.py" > "$TMP/decoder.py"
mv "$TMP/decoder.py" "$peer/decoder.py"
git -C "$peer" commit -qam decoder-update
git -C "$peer" rev-parse HEAD > "$TMP/peer-3"
git -C "$peer" update-ref refs/pull/3/head HEAD

policy="$TMP/policy"
groups=review-groups
git init -q --template= "$policy"
mkdir -p "$policy/$groups" "$TMP/bin"
printf '%s\n' '- fixture/lattice' '- fixture/wire' > "$policy/$groups/fixture.yml"
git -C "$policy" add .
git -C "$policy" -c user.name=fixture -c user.email=fixture@example.invalid commit -qm policy
policy_sha="$(git -C "$policy" rev-parse HEAD)"
printf '%s' "$policy_sha" > "$TMP/policy-head"
command -v git > "$TMP/git-path"
cat > "$TMP/bin/git" <<'BASH'
#!/usr/bin/env bash
set -euo pipefail
root="$(dirname "$0")/.."
args=()
for arg in "$@"; do
  if [[ "$arg" == https://github.com/fixture/policy.git ]]; then arg="file://$root/policy"; fi
  if [[ "$arg" == https://github.com/fixture/wire.git ]]; then arg="file://$root/peer"; fi
  args+=("$arg")
done
exec "$(cat "$root/git-path")" "${args[@]}"
BASH
cat > "$TMP/bin/curl" <<'BASH'
#!/usr/bin/env bash
set -euo pipefail
root="$(dirname "$0")/.."
credential="$(cat)"
url="${!#}"
if [[ "$url" == https://raw.githubusercontent.com/fixture/format-docs/0123456789abcdef0123456789abcdef01234567/* ]]; then
  [[ -z "$credential" ]]
  cat "$root/references/${url##*/}"
elif [[ "$url" == https://api.github.com/repos/fixture/policy* ]]; then
  [[ "$credential" == 'Authorization: Bearer fixture-policy' ]]
  case "$url" in
    */policy) printf '{"private":true,"full_name":"fixture/policy"}\n' ;;
    */policy/commits/HEAD) cat "$root/policy-head"; echo ;;
    *) exit 1 ;;
  esac
elif [[ "$url" == http://broker.example.test:8787/source/token ]]; then
  [[ "$credential" == 'Authorization: Bearer v1.601.Zml4dHVyZS9sYXR0aWNl.'* ]]
  while [[ $1 != --data-binary ]]; do shift; done
  [[ "$2" == '{"repositories":["fixture/wire"]}' ]]
  printf '{"token":"fixture-issued"}\n'
else
  [[ "$credential" == 'Authorization: Bearer fixture-issued' ]]
  case "$url" in
    https://api.github.com/repos/fixture/wire) printf '{"private":true,"full_name":"fixture/wire"}\n' ;;
    https://api.github.com/repos/fixture/wire/commits/HEAD) cat "$root/peer-default" ;;
    https://api.github.com/repos/fixture/wire/pulls/[23])
      printf '{"number":%s,"base":{"repo":{"full_name":"fixture/wire"}},"head":{"sha":"%s"}}\n' \
        "${url##*/}" "$(cat "$root/peer-${url##*/}")" ;;
    *) exit 1 ;;
  esac
fi
printf '\n200'
BASH
chmod +x "$TMP/bin/git" "$TMP/bin/curl"

# Export pinned Git objects through the real action, while the worktree has different bytes.
printf 'wrong worktree\n' > "$repo/adapter.py"
manifest="$RUNNER_TEMP/review-context/manifest.json"

extract() { bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" "$1"; }
extract 'REVIEW STICKY FORMAT' > "$RUNNER_TEMP/review-sticky.jq"
extract 'REVIEW VERDICT VALIDATOR' > "$RUNNER_TEMP/check-review-verdict.sh"
extract 'REVIEW PROMPT' > "$TMP/prompt"
extract 'REVIEW MERGE' > "$TMP/merge"
extract 'REVIEW ADJUDICATION' > "$TMP/adjudicate"
extract 'REVIEW GATE' > "$TMP/gate"

# Substitute only the external reviewer executable. Use the production step, schema, flags and stdin.
extract 'REVIEW COMPARISON' > "$RUNNER_TEMP/check-review-comparison.sh"
export GITHUB_WORKSPACE="$repo" CODEX_MODEL=fixture CODEX_EFFORT=high
export REVIEWER_FIXTURE="$ROOT/tests/fixtures/source-reviewer.py"
ruby -ryaml -rjson -e 'puts JSON.generate(YAML.safe_load(STDIN.read).fetch("jobs").fetch("claude-review").fetch("steps"))' \
  < "$WORKFLOW" > "$TMP/steps"
jq -r '.[] | select(.id == "codex").run | sub("codex exec "; "python3 \"$REVIEWER_FIXTURE\" exec ")' "$TMP/steps" > "$TMP/codex"
jq -r '.[] | select(.id == "claude").with.claude_args' "$TMP/steps" > "$TMP/claude.args"

# Only the controller key and the GitHub API are fixtures. Both signed intake
# and the goal lookup run through the production history step.
# shellcheck source=tests/fixtures/lattice-review-assignment.sh
source "$ROOT/tests/fixtures/lattice-review-assignment.sh"
ssh-keygen -q -t ed25519 -N '' -f "$TMP/controller"
LATTICE_REVIEW_SIGNER=$(cat "$TMP/controller.pub")
export LATTICE_REVIEW_SIGNER ASSIGNMENT_REQUIRED=true REPO=fixture/lattice PR=1 EVENT_BASE_REF=main EVENT_BASE_REPO_ID=601
mkdir "$TMP/api"
jq -c '.pull_request | .base.ref="main" | .base.repo += {id:601,private:true} | .head.repo=.base.repo' \
  "$TMP/event" > "$TMP/api/pr"
jq -anc --arg head "$HEAD_SHA" --arg commit "$plan_sha" \
  '{repository:"fixture/lattice",repository_id:601,pr:1,head:$head,base_ref:"main",revision:5,
    task:{title:"Preserve each JSONL recording",description:("Round-trip all valid Unicode.\n" + ("Long original line 🌲" * 50))},
    chunk:{title:"Remove ASCII escaping",demo:"Read the emitted file",files:["stage.py"],gate_cmd:"python test.py",
      criteria:[{id:"k1",check:"Unicode visible",fails_at_base:"ASCII escapes",bad_input:"U+2028",runtime:true}]},
    north_star:{path:"GOAL [recording].md",commit:$commit,available:true}}' > "$TMP/native-line"
sign_lattice_fixture "$TMP/native-line" "$TMP/body"
lattice_fixture_submission "$TMP/body" "$HEAD_SHA" 77 > "$TMP/api/submission"
printf '[]\n' > "$TMP/api/inline"
cat > "$TMP/bin/gh" <<'BASH'
#!/usr/bin/env bash
set -euo pipefail
root="$(dirname "$0")/../api"
case "${!#}" in
  repos/fixture/lattice/pulls/1) cat "$root/pr" ;;
  repos/fixture/lattice/issues/1/comments*) cat "$root/timeline" ;;
  repos/fixture/lattice/pulls/1/comments*) cat "$root/inline" ;;
  repos/fixture/lattice/pulls/1/reviews*) cat "$root/submission" ;;
  *) exit 2 ;;
esac
BASH
chmod +x "$TMP/bin/gh"
jq -r '.[] | select(.id == "history").run' "$TMP/steps" > "$TMP/history"
jq -r '.[] | select(.id == "assignment").run' "$TMP/steps" > "$TMP/attest"

gate() {
  ASSIGNMENT_OUTCOME=success REACHABLE=true PIN_ONLY=false REVIEW_OUTCOME="$1" PUBLISH_OUTCOME=success PUBLISH_STALE=false \
    bash "$TMP/gate" > "$TMP/gate-log" 2>&1
}

review_case() {
  local number="$1" expected="$2" provider
  rm -rf "$RUNNER_TEMP/review-context" "$RUNNER_TEMP/review-source"
  jq -cn --arg number "$number" '[{id:1,user:{login:"fixture-user"},created_at:"t",updated_at:"t",
    body:("Please use the [pending decoder](https://github.com/fixture/wire/pull/" + $number + "#issuecomment-7).")}]' > "$TMP/api/timeline"
  (cd "$repo"; FIXER_TOKEN='' PATH="$TMP/bin:$PATH" bash "$TMP/history")
  local digest
  digest=$(sha256sum < "$TMP/native-line" | cut -d' ' -f1)
  grep -qxF -- "assignment=$digest" "$GITHUB_OUTPUT"
  env -i PATH="$TMP/bin:$PATH" RUNNER_TEMP="$RUNNER_TEMP" GITHUB_WORKSPACE="$repo" GITHUB_OUTPUT="$GITHUB_OUTPUT" \
    SHIPYARD_REVIEW_BROKER_URL=http://broker.example.test:8787 INPUT_POLICY-REPO=fixture/policy INPUT_POLICY-TOKEN=fixture-policy "INPUT_HISTORY-PATH=$data/review-history.json" \
    "INPUT_BROKER-TOKEN=v1.601.Zml4dHVyZS9sYXR0aWNl.$(printf 'a%.0s' {1..43})" \
    GITHUB_EVENT_PATH="$TMP/event" GITHUB_REPOSITORY=fixture/lattice GITHUB_REPOSITORY_ID=601 "$SOURCE_NODE" "$SOURCE_HELPER"
  jq -e --arg tree "pull/fixture/wire/$number" --arg sha "$(cat "$TMP/peer-$number")" --arg default "$(cat "$TMP/peer-default")" '
    ($sha != $default) and any(.trees[]; .tree == $tree and .status == "available" and .sha == $sha)
    and any(.trees[]; .tree == "related/fixture/wire" and .status == "available" and .sha == $default)
  ' "$manifest" >/dev/null
  bash "$TMP/prompt"
  : > "$GITHUB_OUTPUT"
  if ! bash "$TMP/codex"; then cat "$RUNNER_TEMP/codex.stderr" >&2; exit 1; fi
  test "$(cat "$GITHUB_OUTPUT")" = 'produced=true'
  python3 "$REVIEWER_FIXTURE" claude "$TMP/claude.args" < "$RUNNER_TEMP/review-prompt.md" > "$RUNNER_TEMP/claude-execution-output.json"

  grep -Fxq "$manifest" "$RUNNER_TEMP/required-review-reads"
  "$SOURCE_NODE" "$RUNNER_TEMP/check-claude-coverage.cjs" "$RUNNER_TEMP/claude-execution-output.json"
  cp "$RUNNER_TEMP/claude-execution-output.json" "$TMP/complete"
  jq '[.[] | select(.type == "system" or .type == "result")]' "$TMP/complete" > "$RUNNER_TEMP/claude-execution-output.json"
  if "$SOURCE_NODE" "$RUNNER_TEMP/check-claude-coverage.cjs" "$RUNNER_TEMP/claude-execution-output.json"; then
    echo 'A managed Claude verdict with no inventory read reached attestation' >&2; exit 1
  fi
  mv "$TMP/complete" "$RUNNER_TEMP/claude-execution-output.json"

  # A successful publication outcome stands in for the GitHub boundary.
  jq -e --slurpfile codex "$RUNNER_TEMP/codex-verdict.json" '.[-1].structured_output == $codex[0]' \
    "$RUNNER_TEMP/claude-execution-output.json" >/dev/null
  for provider in codex claude; do
    : > "$GITHUB_OUTPUT"
    if [ "$provider" = codex ]; then
      CODEX_OUTCOME=success bash "$TMP/merge"
    else
      CLAUDE_OUTCOME=success CLAUDE_FILE="$RUNNER_TEMP/claude-execution-output.json" bash "$TMP/merge"
    fi
    test "$(cat "$GITHUB_OUTPUT")" = "provider=$provider"
    bash "$TMP/adjudicate"
    (cd "$repo"; PATH="$TMP/bin:$PATH" EXPECTED_DIGEST="$digest" bash "$TMP/attest")
    if [ "$expected" = blocking ]; then
      if gate success; then echo 'A blocking fixture verdict passed the gate' >&2; exit 1; fi
      grep -Fq 'reviewer found 1 blocking issue(s)' "$TMP/gate-log"
    else
      gate success
    fi
  done
}
review_case 2 blocking
review_case 3 compatible
printf '[]\n' > "$TMP/api/submission"
if (cd "$repo"; PATH="$TMP/bin:$PATH" EXPECTED_DIGEST=$(sha256sum < "$TMP/native-line" | cut -d' ' -f1) bash "$TMP/attest"); then
  echo 'A deleted receipt acquired a successful attestation' >&2; exit 1
fi
echo 'PASS: both provider transports read the exact linked Git revisions and adjudicate the oracle-backed fixture verdicts'

cp "$manifest" "$TMP/manifest"
for invalid in 'del(.trees[] | select(.tree == "base"))' '(.trees[] | select(.tree == "head")).sha = ("0" * 40)'; do
  jq "$invalid" "$TMP/manifest" > "$TMP/invalid-manifest"
  mv "$TMP/invalid-manifest" "$manifest"
  : > "$GITHUB_OUTPUT"
  if bash "$TMP/prompt" > "$TMP/prompt-log" 2>&1; then echo 'Accepted unavailable core source' >&2; exit 1; fi
  grep -Fq 'complete source at the reviewed head and base is unavailable' "$TMP/prompt-log"
  test ! -s "$GITHUB_OUTPUT"
  if gate failure; then echo 'Gate accepted unavailable core source' >&2; exit 1; fi
done
echo 'PASS: missing base and mismatched head prevent a review prompt and leave the gate closed'

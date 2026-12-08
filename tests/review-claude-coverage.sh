#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORKFLOW="${WORKFLOW_FILE:-$ROOT/.github/workflows/pr-review.yml}"
SOURCE_NODE="${SOURCE_NODE:-$(command -v node || true)}"
if [ -z "$SOURCE_NODE" ] && [ -n "${RUNNER_TEMP:-}" ]; then
  SOURCE_NODE="$RUNNER_TEMP/../../externals/node24/bin/node"
fi
test -x "$SOURCE_NODE"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export RUNNER_TEMP="$tmp" HOME="$tmp/home" SOURCE_NODE GITHUB_OUTPUT="$tmp/output"
export BASE_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa HEAD_SHA=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
export REVIEW_PROMPT='Review the fixture comparison.'
mkdir -p "$RUNNER_TEMP/pr-data" "$RUNNER_TEMP/review-context" "$HOME"
extract() { bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" "$1"; }
extract 'REVIEW STICKY FORMAT' > "$RUNNER_TEMP/review-sticky.jq"
extract 'REVIEW PROMPT' > "$tmp/prompt"
extract 'REVIEW MERGE' > "$tmp/merge"
ruby -ryaml -e 'print YAML.safe_load(STDIN.read).fetch("jobs").fetch("claude-review").fetch("steps").find { |step| step["id"] == "claude_coverage" }.fetch("run")' \
  < "$WORKFLOW" > "$tmp/verify-primary"
jq -cn --arg base "$BASE_SHA" --arg head "$HEAD_SHA" '{trees:[{tree:"base",status:"available",sha:$base},{tree:"head",status:"available",sha:$head}]}' \
  > "$RUNNER_TEMP/review-context/manifest.json"
printf '{"comments":[]}\n' > "$RUNNER_TEMP/pr-data/review-history.json"
touch "$RUNNER_TEMP/pr-data/pr-description.md" "$RUNNER_TEMP/pr-data/changed-files.txt"

transcript="$RUNNER_TEMP/claude-execution-output.json"
"$SOURCE_NODE" - "$RUNNER_TEMP" <<'JS'
const fs = require('node:fs');
const path = require('node:path');
const root = process.argv[2];
const diff = path.join(root, 'pr-data', 'pr.diff');
const lines = ['diff --git a/file b/file', '@@ -1,500 +1,2 @@', ' stable context',
  ...Array.from({length: 498}, (_, index) => `-removed behavior ${index}: ${'delete'.repeat(85)}`),
  '-último eliminado', '+replacement'];
fs.writeFileSync(diff, lines.join('\n') + '\n');

const messages = [{type: 'system', subtype: 'init', tools: ['Read', 'mcp__shipyard__source'],
  mcp_servers: [{name: 'shipyard', status: 'connected'}]}];
const final = {type: 'result', subtype: 'success', is_error: false, structured_output: {findings: []}};
const addPage = (offset, length) => {
  const page = lines.slice(offset - 1, offset - 1 + length);
  const id = `read-${offset}`;
  messages.push({type: 'assistant', message: {content: [{type: 'tool_use', name: 'Read', id,
    input: {file_path: diff, offset, limit: length}}]}});
  messages.push({type: 'user', message: {content: [{type: 'tool_result', tool_use_id: id,
    content: [{type: 'text', text: page.map((line, i) => `${offset + i}\t${line}`).join('\n')}]}]},
    tool_use_result: {type: 'text', file: {filePath: diff, content: page.join('\n'),
      startLine: offset, numLines: page.length, totalLines: lines.length + 1}}});
};
const save = (name, rows) => fs.writeFileSync(path.join(root, name), JSON.stringify([...rows, final]));
addPage(1, 200);
addPage(201, 200);
save('incomplete.json', messages);
addPage(401, lines.length - 400);
save('complete.json', messages);
messages.at(-1).message.content[0].content[0].text = `401\t${lines[400]}`;
save('clipped.json', messages);
JS

bash "$tmp/prompt"
grep -Fxq 'verify_reads=true' "$GITHUB_OUTPUT"
test -f "$RUNNER_TEMP/check-claude-coverage.cjs"

check_coverage() { "$SOURCE_NODE" "$RUNNER_TEMP/check-claude-coverage.cjs" "$transcript"; }
use_transcript() { cp "$tmp/$1.json" "$transcript"; }
merge_fallback() {
  CLAUDE_OUTCOME=skipped CODEX_OUTCOME=failure FALLBACK_OUTCOME=success FALLBACK_FILE="$transcript" \
    VERIFY_READS="$1" bash "$tmp/merge" > "$tmp/merge-log" 2>&1
}

use_transcript complete
check_coverage
: > "$GITHUB_OUTPUT"
CLAUDE_FILE="$transcript" bash "$tmp/verify-primary"
grep -Fxq 'complete=true' "$GITHUB_OUTPUT"
: > "$GITHUB_OUTPUT"
merge_fallback true
grep -Fxq 'provider=claude' "$GITHUB_OUTPUT"

use_transcript incomplete
if check_coverage; then echo 'Incomplete transcript was accepted' >&2; exit 1; fi
: > "$GITHUB_OUTPUT"
CLAUDE_FILE="$transcript" bash "$tmp/verify-primary" > "$tmp/primary-log"
test ! -s "$GITHUB_OUTPUT"
: > "$GITHUB_OUTPUT"
if merge_fallback true; then echo 'Incomplete Claude verdict reached merge' >&2; exit 1; fi
test ! -s "$GITHUB_OUTPUT"
if grep -q 'último eliminado' "$tmp/merge-log"; then echo 'Transcript content reached the log' >&2; exit 1; fi
merge_fallback ''
grep -Fxq 'provider=claude' "$GITHUB_OUTPUT"

use_transcript clipped
if check_coverage; then echo 'Clipped transcript was accepted' >&2; exit 1; fi
echo 'Claude coverage validates complete reads and rejects missing or clipped late pages.'

#!/usr/bin/env bash
# pr-ci.yml no longer runs the reviewer (it moved to pr-review.yml via a consumer's review.yml), but
# callers still pass its inputs and secrets, and an undeclared one is an error, so they stay as no-ops.
set -euo pipefail

workflow="${1:-${WORKFLOW_FILE:-.github/workflows/pr-ci.yml}}"

if grep -q '^  claude-review:' "$workflow"; then
  echo "pr-ci.yml still has a claude-review job" >&2
  exit 1
fi
for marker in 'BEGIN TESTABLE REVIEW GATE' 'BEGIN TESTABLE PIN-ONLY DETECTOR' 'BEGIN TESTABLE PIN REACHABILITY' 'anthropics/claude-code-action' 'steps.review.' 'claude-opus' 'shipyard-finding:'; do
  if grep -qF -- "$marker" "$workflow"; then
    echo "pr-ci.yml still carries reviewer content: $marker" >&2
    exit 1
  fi
done

grep -qF -- "group: \${{ github.workflow }}-pr-\${{ inputs.prepared_context != '' && format('run-{0}', github.run_id) || github.event.pull_request.number || github.ref }}" "$workflow"
grep -qF -- 'cancel-in-progress: true' "$workflow"

# Keys of one mapping under on.workflow_call (inputs or secrets).
declared() {
  awk -v section="    $1:" '
    $0 == section { in_s = 1; next }
    in_s && /^    [^ ]/ { exit }
    in_s && /^      [A-Za-z_]+:$/ { sub(/^ +/, ""); sub(/:$/, ""); print }
  ' "$workflow"
}
inputs="$(declared inputs)"
secrets="$(declared secrets)"
for input in review_prompt review_runs_on context_repo; do
  grep -qx "$input" <<<"$inputs" || { echo "pr-ci.yml no longer declares input $input" >&2; exit 1; }
done
for secret in CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_API_KEY FIXER_TOKEN SHIPYARD_APP_PRIVATE_KEY; do
  grep -qx "$secret" <<<"$secrets" || { echo "pr-ci.yml no longer declares secret $secret" >&2; exit 1; }
done

# A consumer's pin must fix the gate's behaviour, so no Shipyard self-reference may float.
root="$(cd "$(dirname "$0")/.." && pwd)"
floating="$(grep -hE '^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*["'\'']?hwhh/shipyard/' "$workflow" "$root"/.github/workflows/*.yml "$root"/.github/actions/*/action.yml \
  | grep -vE '@[0-9a-f]{40}([[:space:]"'\'']|$)' || true)"
if [ -n "$floating" ]; then
  echo "a Shipyard self-reference is not pinned to a 40-hex commit: $floating" >&2
  exit 1
fi
echo "PASS: pr-ci.yml has no reviewer and still declares the no-op inputs and secrets"

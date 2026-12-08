#!/usr/bin/env bash
# Require the shipyard PR checks on main (auto-merge stays OFF — a human clicks Merge).
#
# Run this AFTER the first PR has run the workflow once, so the check contexts exist —
# then confirm the names: reusable-workflow checks appear as "<caller-job-id> / <job>",
# i.e. with a caller job named `ci`: "ci / dependency-context", "ci / gate",
# "ci / invariant-guard", "ci / semgrep", "ci / claude-review". Pass custom names
# as extra args to override.
#
# Auto-merge is left OFF: branch protection keeps the Merge button disabled until the
# agent's review + checks are green, then a human clicks it. (If you ever enable
# auto-merge, arm it per-PR only AFTER these checks exist, or it merges instantly.)
# Checks are loose: they must pass, but an unrelated merge to main does not invalidate them.
set -euo pipefail
REPO="${1:?usage: setup-branch-protection.sh <owner/repo> [check names...]}"
shift || true
CHECKS=("$@")
[ ${#CHECKS[@]} -eq 0 ] && CHECKS=("ci / dependency-context" "ci / gate" "ci / invariant-guard" "ci / semgrep" "ci / claude-review")

gh api -X PATCH "repos/$REPO" -F allow_auto_merge=false >/dev/null
echo "auto-merge disabled on $REPO (a human clicks Merge)"

ctx=$(printf '%s\n' "${CHECKS[@]}" | python3 -c "import sys,json;print(json.dumps([l.strip() for l in sys.stdin if l.strip()]))")
gh api -X PUT "repos/$REPO/branches/main/protection" \
  -H "Accept: application/vnd.github+json" --input - <<JSON
{
  "required_status_checks": { "strict": false, "contexts": $ctx },
  "enforce_admins": false,
  "required_pull_request_reviews": null,
  "restrictions": null,
  "required_linear_history": true,
  "allow_force_pushes": false,
  "allow_deletions": false
}
JSON
echo "branch protection on $REPO/main requires: ${CHECKS[*]}"

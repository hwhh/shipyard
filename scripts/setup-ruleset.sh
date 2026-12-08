#!/usr/bin/env bash
# Create shipyard's required-checks RULESET on a repo's default branch.
#
# Shipyard standardizes on repo RULESETS (not classic branch protection) — that's what
# every onboarded repo actually uses. Idempotent: a ruleset named 'shipyard-gate' is
# reconciled to the requested checks. Auto-merge is enabled only by --allow-auto-merge; without it the setting is left as is.
# The repository owner gets a PR-only break-glass bypass: they can explicitly bypass
# the checks from the PR merge box, but cannot use it to push directly to the branch.
#
#   setup-ruleset.sh <owner/repo> [--allow-auto-merge] [check contexts...]
#
# Default required checks (reusable pr-ci, called by a job named `ci`):
#   "ci / dependency-context"  "ci / gate"  "ci / invariant-guard"
#   "ci / semgrep"  "ci / claude-review"
#
# NOTE: create the ruleset only AFTER the onboarding PR has merged, so the check
# contexts exist and the workflow is on the default branch (claude-review only runs
# once pr.yml is on the default branch — it silently skips on the PR that adds it).
#
# `ci / ui-evidence` is deliberately NOT in this set — it's an ADVISORY nudge (always
# passes), enforced via the iso-runtime/open-pr skills, not a blocking gate. Don't add it.
# Required checks are deliberately loose: they must pass for the PR's latest commit, but
# an unrelated default-branch merge does not invalidate every open PR. The owner bypass
# is deliberately limited to the pull-request merge flow.
set -euo pipefail

REPO="${1:?usage: setup-ruleset.sh <owner/repo> [--allow-auto-merge] [check contexts...]}"; shift || true
if [ "${1:-}" = --allow-auto-merge ]; then
  ALLOW_AUTO_MERGE=true
  shift
else
  ALLOW_AUTO_MERGE=
fi
CHECKS=("$@")
[ ${#CHECKS[@]} -eq 0 ] && CHECKS=("ci / dependency-context" "ci / gate" "ci / invariant-guard" "ci / semgrep" "ci / claude-review")

IFS=$'\t' read -r owner_type owner_id < <(
  gh api "repos/$REPO" --jq '[.owner.type, .owner.id] | @tsv'
)
case "$owner_type" in
  User)
    [[ "$owner_id" =~ ^[0-9]+$ ]] || { echo "could not resolve owner id for $REPO" >&2; exit 1; }
    bypass_actors="[{\"actor_id\":$owner_id,\"actor_type\":\"User\",\"bypass_mode\":\"pull_request\"}]"
    ;;
  Organization)
    bypass_actors='[{"actor_id":null,"actor_type":"OrganizationAdmin","bypass_mode":"pull_request"}]'
    ;;
  *)
    echo "unsupported repository owner type '$owner_type' for $REPO" >&2
    exit 1
    ;;
esac

req=$(printf '%s\n' "${CHECKS[@]}" \
  | python3 -c 'import sys,json; print(json.dumps([{"context":l.strip()} for l in sys.stdin if l.strip()]))')

ruleset_id=$(gh api "repos/$REPO/rulesets" --jq '.[] | select(.name == "shipyard-gate" or .name == "shipyard-required-checks") | .id' 2>/dev/null | head -n 1)
method=POST
endpoint="repos/$REPO/rulesets"
target='"target": "branch",'
if [ -n "$ruleset_id" ]; then
  method=PUT
  endpoint="repos/$REPO/rulesets/$ruleset_id"
  target=""
fi

gh api -X "$method" "$endpoint" --input - >/dev/null <<JSON
{
  "name": "shipyard-gate",
  $target
  "enforcement": "active",
  "bypass_actors": $bypass_actors,
  "conditions": { "ref_name": { "include": ["~DEFAULT_BRANCH"], "exclude": [] } },
  "rules": [
    { "type": "required_status_checks",
      "parameters": {
        "do_not_enforce_on_create": false,
        "strict_required_status_checks_policy": false,
        "required_status_checks": $req
      } }
  ]
}
JSON
# Without the flag the repo's existing auto-merge setting is left untouched.
[ -z "$ALLOW_AUTO_MERGE" ] || gh api -X PATCH "repos/$REPO" -F "allow_auto_merge=$ALLOW_AUTO_MERGE" >/dev/null
echo "reconciled shipyard-gate ruleset on $REPO → requires: ${CHECKS[*]} (owner PR bypass enabled)"

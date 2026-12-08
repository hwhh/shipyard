#!/usr/bin/env bash
set -euo pipefail

ROOT=${SHIPYARD_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}
TEST_TMP=$(mktemp -d)
trap 'rm -rf -- "$TEST_TMP"' EXIT
mkdir -p "$TEST_TMP/bin"

cat > "$TEST_TMP/bin/gh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail

if [[ "$*" == *"allow_auto_merge=true"* ]]; then
  test -s "$GH_CAPTURE" # The ruleset must be configured before enabling auto-merge.
fi
if [[ "$*" == *"allow_auto_merge="* ]]; then
  printf '%s\n' "$*" > "$GH_CAPTURE.auto-merge"
fi
if [[ "$*" == *"/rulesets --jq"* ]]; then
  exit 0
fi
if [[ "$1" == "api" && "$2" == repos/hwhh/* && "$3" == "--jq" ]]; then
  printf 'User\t42\n'
  exit 0
fi
if [[ "$1" == "api" && "$2" == "repos/acme/example" && "$3" == "--jq" ]]; then
  printf 'Organization\t84\n'
  exit 0
fi
if [[ "$*" == *"--input -"* ]]; then
  cat > "$GH_CAPTURE"
fi
SH
chmod +x "$TEST_TMP/bin/gh"

GH_CAPTURE="$TEST_TMP/ruleset.json" PATH="$TEST_TMP/bin:$PATH" \
  "$ROOT/scripts/setup-ruleset.sh" hwhh/example >/dev/null
GH_CAPTURE="$TEST_TMP/branch-protection.json" PATH="$TEST_TMP/bin:$PATH" \
  "$ROOT/scripts/setup-branch-protection.sh" hwhh/example >/dev/null
GH_CAPTURE="$TEST_TMP/org-ruleset.json" PATH="$TEST_TMP/bin:$PATH" \
  "$ROOT/scripts/setup-ruleset.sh" acme/example >/dev/null
GH_CAPTURE="$TEST_TMP/auto-ruleset.json" PATH="$TEST_TMP/bin:$PATH" \
  "$ROOT/scripts/setup-ruleset.sh" hwhh/example --allow-auto-merge 'custom gate' >/dev/null

[ ! -e "$TEST_TMP/ruleset.json.auto-merge" ]  # no flag: the existing auto-merge setting is not PATCHed
grep -F 'allow_auto_merge=true' "$TEST_TMP/auto-ruleset.json.auto-merge" >/dev/null
jq -e '.rules[0].parameters.required_status_checks == [{"context":"custom gate"}]' \
  "$TEST_TMP/auto-ruleset.json" >/dev/null

python3 - "$TEST_TMP/ruleset.json" "$TEST_TMP/branch-protection.json" "$TEST_TMP/org-ruleset.json" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    ruleset = json.load(handle)
with open(sys.argv[2], encoding="utf-8") as handle:
    protection = json.load(handle)
with open(sys.argv[3], encoding="utf-8") as handle:
    org_ruleset = json.load(handle)

status_rule = next(rule for rule in ruleset["rules"] if rule["type"] == "required_status_checks")
assert status_rule["parameters"]["strict_required_status_checks_policy"] is False
assert status_rule["parameters"]["required_status_checks"][0]["context"] == "ci / dependency-context"
assert ruleset["bypass_actors"] == [
    {"actor_id": 42, "actor_type": "User", "bypass_mode": "pull_request"}
]
assert protection["required_status_checks"]["strict"] is False
assert protection["required_status_checks"]["contexts"][0] == "ci / dependency-context"
assert org_ruleset["bypass_actors"] == [
    {"actor_id": None, "actor_type": "OrganizationAdmin", "bypass_mode": "pull_request"}
]
PY

echo "required checks stay loose and give the owner a PR-only bypass"

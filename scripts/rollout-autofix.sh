#!/usr/bin/env bash
# Add the optional auto-fixer to an ALREADY-onboarded repo: opens a PR adding
# .github/workflows/auto-fix.yml and creates the `auto-fix` label.
#
#   rollout-autofix.sh <owner/repo>
#
# Inert until you set the FIXER_TOKEN secret (Contents R+W + Pull requests R+W). Then:
#   - comment `@claude fix` on a PR (owner/member/collaborator only), or
#   - label a PR `auto-fix` for autonomous fixing after a red review (3-round cap).
# (For a NEW repo, bootstrap-project.sh already includes auto-fix.yml — use this for
# repos onboarded before that, or to re-sync the template.)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO="${1:?usage: rollout-autofix.sh <owner/repo>}"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

git clone --depth 1 "https://github.com/$REPO.git" "$TMP/repo" -q
cd "$TMP/repo"
git checkout -q -b ci/auto-fix
mkdir -p .github/workflows
cp "$ROOT/templates/auto-fix.yml" .github/workflows/auto-fix.yml
python3 -c "import yaml; yaml.safe_load(open('.github/workflows/auto-fix.yml'))"

git add .github/workflows/auto-fix.yml
git commit -q -m "ci: add optional auto-fix workflow (@claude fix / auto-fix label)" \
  -m "Inert until FIXER_TOKEN is set. Co-Authored-By: Claude <noreply@anthropic.com>"
git push -q -u origin ci/auto-fix
gh pr create -R "$REPO" --base main --head ci/auto-fix \
  --title "ci: add optional auto-fix workflow" \
  --body "Adds the shipyard auto-fixer. Inert until \`FIXER_TOKEN\` is set; then \`@claude fix\` (owner-gated) or the \`auto-fix\` label converges the reviewer's comments."

gh label create auto-fix -R "$REPO" --color FBCA04 \
  --description "Let the autonomous fixer address the reviewer's comments" 2>/dev/null \
  || echo "(auto-fix label already exists)"
echo "opened auto-fix PR on $REPO + ensured the auto-fix label"

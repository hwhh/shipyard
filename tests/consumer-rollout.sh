#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/shipyard-consumer-rollout-test.XXXXXX")
trap 'rm -rf -- "$TEST_ROOT"' EXIT

# Exercise the VM path where Docker is present and host Ruby is absent.
mkdir "$TEST_ROOT/no-ruby"
ln -s "$(command -v bash)" "$TEST_ROOT/no-ruby/bash"
cat > "$TEST_ROOT/no-ruby/docker" <<'DOCKER'
#!/usr/bin/env bash
set -euo pipefail
expected=(run --rm --interactive --network none --read-only --cap-drop ALL
  "$PINNED_CI_RUBY" ruby -e 'print STDIN.read')
[[ "$*" == "${expected[*]}" ]]
IFS= read -r fixture
printf '%s\n' "$fixture"
DOCKER
chmod +x "$TEST_ROOT/no-ruby/docker"
pinned_ruby=$(awk '$1 ~ /^ruby:.*@sha256:/ { print $1; exit }' "$ROOT/scripts/rollout-ruby.sh")
test "$(PINNED_CI_RUBY="$pinned_ruby" PATH="$TEST_ROOT/no-ruby" \
  "$ROOT/scripts/rollout-ruby.sh" -e 'print STDIN.read' <<< 'workflow bytes')" = 'workflow bytes'

consumer=$TEST_ROOT/consumer
mkdir -p "$consumer/.github/workflows"
git -C "$consumer" init -q
git -C "$consumer" config user.name test
git -C "$consumer" config user.email test@example.com

cat > "$consumer/.github/workflows/pr.yml" <<'YAML'
jobs:
  ci:
    uses: hwhh/shipyard/.github/workflows/pr-ci.yml@main
  prepare:
    uses: hwhh/shipyard/.github/workflows/build-context.yml@main
  quoted:
    uses: "hwhh/shipyard/.github/workflows/bug-sweep.yml@4596738d5d4daefe281230fe7522650be28efc55"
  unrelated:
    uses: actions/checkout@11d5960a326750d5838078e36cf38b85af677262
YAML
cat > "$consumer/.github/workflows/release.yaml" <<'YAML'
jobs:
  release:
    uses: hwhh/shipyard/.github/workflows/release-orchestrator.yml@ba931098706a5acb55f67ced797abbae75b741b4 # retained comment
YAML
cat > "$consumer/.github/workflows/xcode.yml" <<'YAML'
jobs:
  prepare:
    uses: hwhh/shipyard/.github/workflows/build-context.yml@main
YAML
# The updater visits consumer repositories. Only Shipyard owns the stable worker pin.
wrapper="$ROOT/.github/workflows/build-context.yml"
# The wrapper calls the producer from its own pinned tree, so consumer pins never reach it.
inner=$(sed -n 's|^    uses: hwhh/shipyard/\.github/workflows/prepare-build-source\.yml@||p' "$wrapper")
[[ "$inner" =~ ^[0-9a-f]{40}$ ]] || { echo 'build-context must pin a published producer SHA' >&2; exit 1; }
git -C "$consumer" add .github/workflows
git -C "$consumer" commit -qm base

target=1111111111111111111111111111111111111111
"$ROOT/scripts/update-shipyard-pins.sh" "$consumer" "$target" >/dev/null
test "$(grep -REo "hwhh/shipyard/[^[:space:]\"]+@$target" "$consumer/.github/workflows" | wc -l | tr -d ' ')" -eq 5
grep -F 'uses: actions/checkout@11d5960a326750d5838078e36cf38b85af677262' "$consumer/.github/workflows/pr.yml" >/dev/null
for workflow in pr.yml xcode.yml; do
  grep -F -- "hwhh/shipyard/.github/workflows/build-context.yml@$target" "$consumer/.github/workflows/$workflow" >/dev/null
done
grep -F '# retained comment' "$consumer/.github/workflows/release.yaml" >/dev/null

git -C "$consumer" add .github/workflows
git -C "$consumer" commit -qm normalized
"$ROOT/scripts/update-shipyard-pins.sh" "$consumer" "$target" >/dev/null
git -C "$consumer" diff --quiet

printf '%s\n' 'jobs:' '  broken:' '    uses: hwhh/shipyard/.github/workflows/pr-ci.yml' \
  > "$consumer/.github/workflows/broken.yml"
if "$ROOT/scripts/update-shipyard-pins.sh" "$consumer" "$target" >/dev/null 2>&1; then
  echo "a malformed Shipyard caller passed normalization" >&2
  exit 1
fi

# --- rollout-consumers.sh against fakes: GitHub and SSH are process boundaries; remotes are local bare repos ---
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
FX=$TEST_ROOT/fx
mkdir -p "$FX/bin" "$FX/api" "$FX/remotes" "$FX/work" "$FX/tmp"
export FX GH_LOG=$FX/gh.log

cat > "$FX/bin/gh" <<'GH'
#!/usr/bin/env bash
args="$*"
echo "${args//$'\n'/ }" >> "$GH_LOG"
case "$1 $2" in
  "auth status" | "auth setup-git" | "pr merge") exit 0 ;;
  "repo clone")
    git clone -q "$FX/remotes/${3//\//-}.git" "$4" --branch main
    exit ;;
esac
[ "$1" = api ] || { echo "fake gh: unsupported: $*" >&2; exit 2; }
shift
method=GET expr=. endpoint=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -X) method=$2; shift 2 ;;
    -f | -F) shift 2 ;;
    --jq) expr=$2; shift 2 ;;
    -*) shift ;;
    *) endpoint=$1; shift ;;
  esac
done
case "$method" in
  POST) echo '{"number":7}' | jq -r "$expr"; exit ;;
  PATCH) exit 0 ;;
esac
file=$FX/api/${endpoint//\//_}.json
[ -f "$file" ] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
jq -r "$expr" "$file"
GH
chmod +x "$FX/bin/gh"

cat > "$FX/bin/ssh" <<'SH'
#!/usr/bin/env bash
set -eu
[[ "$*" == *"ops@review.example.com"*"shipyard-fresh-pool.service"*"ci-fresh-pool.py ready" ]] || exit 2
IFS= read -r repo
test -f "$FX/api/pool_${repo//\//_}"
SH
chmod +x "$FX/bin/ssh"

# Shipyard: A still has the reviewer in pr-ci.yml, B (S2-shaped) does not, C's pr-review.yml is not on ci-fresh.
sy=$FX/shipyard
git init -q "$sy"
# Consumers start at OLD, an ancestor of every target, so the no-downgrade check lets them advance.
git -C "$sy" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m old
OLD=$(git -C "$sy" rev-parse HEAD)
mkdir -p "$sy/.github/workflows" "$sy/templates"
# Historical templates inherited every secret. Current generators must apply the named allowlist.
template="$sy/templates/consumer-review.yml"
old_template="$FX/old-caller.yml"
historical_template="$FX/historical-caller.yml"
awk '/^    secrets:$/ { print; print "      CLAUDE_CODE_OAUTH_TOKEN: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}"; next } { print }' \
  "$ROOT/templates/consumer-review.yml" > "$historical_template"
sed -e '/^    permissions:/,/^      actions: read$/d' \
  -e '/^jobs:/i\
permissions:\
  contents: read\
  pull-requests: write\
  issues: write\
' "$historical_template" > "$old_template"
awk 'BEGIN { print "# Révision historique" } /^    secrets:$/ { print "    secrets: inherit"; next } !/^      [A-Z_]+:/' \
  "$old_template" > "$template"
commit_sy() { git -C "$sy" add -A && git -C "$sy" -c user.name=t -c user.email=t@example.com commit -qm "$1" && git -C "$sy" rev-parse HEAD; }
# First ci-fresh contract (#68), before the provider broker existed.
cat > "$sy/.github/workflows/pr-review.yml" <<'YAML'
on:
  workflow_call:
    secrets: {CLAUDE_CODE_OAUTH_TOKEN: {}, SHIPYARD_APP_PRIVATE_KEY: {}, FIXER_TOKEN: {}, CONTEXT_REPO_TOKEN: {}}
jobs:
  claude-review:
    runs-on: [self-hosted, ci-fresh]
    env:
      CLAUDE_CODE_OAUTH_TOKEN: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}
      APP_KEY: ${{ secrets.SHIPYARD_APP_PRIVATE_KEY }}
      GH_TOKEN: ${{ secrets.CONTEXT_REPO_TOKEN || github.token }}
      REVIEW_THREAD_TOKEN: ${{ secrets.FIXER_TOKEN || github.token }}
YAML
printf 'jobs:\n  gate:\n    runs-on: x\n  claude-review:\n    runs-on: y\n' > "$sy/.github/workflows/pr-ci.yml"
SHA_A=$(commit_sy a)
# The provider broker arrived in #73. The first named template in #84 kept the PAT and broker.
sed 's/FIXER_TOKEN: {}/SHIPYARD_REVIEW_BROKER_TOKEN: {}, FIXER_TOKEN: {}/' "$sy/.github/workflows/pr-review.yml" > "$FX/legacy-review.yml"
echo '      BROKER: ${{ secrets.SHIPYARD_REVIEW_BROKER_TOKEN }}' >> "$FX/legacy-review.yml"
cp "$FX/legacy-review.yml" "$sy/.github/workflows/pr-review.yml"
SHA_INHERIT=$(commit_sy inherit-with-broker)
awk '/^      FIXER_TOKEN:/ { print "      CONTEXT_REPO_TOKEN: ${{ secrets.CONTEXT_REPO_TOKEN }}" } { print }' \
  "$old_template" > "$template"
SHA_NAMED=$(commit_sy named-pat)
printf 'jobs:\n  gate:\n    runs-on: x\n' > "$sy/.github/workflows/pr-ci.yml"
# The App contract still declares the legacy PAT for existing callers but no longer consumes it.
sed '/^      GH_TOKEN:/d' "$FX/legacy-review.yml" > "$FX/broker-review.yml"
cp "$FX/broker-review.yml" "$sy/.github/workflows/pr-review.yml"
cp "$old_template" "$template"
SHA_B=$(commit_sy b)
printf 'jobs:\n  claude-review:\n    runs-on: [self-hosted, linux]\n' > "$sy/.github/workflows/pr-review.yml"
SHA_C=$(commit_sy c)
sed '/^    env:/i\
    permissions:\
      actions: read
' "$FX/broker-review.yml" > "$sy/.github/workflows/pr-review.yml"
cp "$historical_template" "$template"
SHA_ACTIONS=$(commit_sy actions-read)
# The policy-reading workflow also needs the policy repository and broker URL variables in the review environment.
printf '      POLICY: ${{ vars.SHIPYARD_REVIEW_POLICY_REPO }}\n      BROKER_URL: ${{ vars.SHIPYARD_REVIEW_BROKER_URL }}\n' >> "$sy/.github/workflows/pr-review.yml"
SHA_POLICY=$(commit_sy policy-vars)
grep -vF 'CLAUDE_CODE_OAUTH_TOKEN: ${{' "$sy/.github/workflows/pr-review.yml" > "$FX/central-review.yml"
cp "$FX/central-review.yml" "$sy/.github/workflows/pr-review.yml"
cp "$ROOT/templates/consumer-review.yml" "$template"
SHA_CENTRAL=$(commit_sy central-claude)
git -C "$sy" update-ref refs/remotes/origin/main "$SHA_CENTRAL"

REPOS="hwhh/app-50 hwhh/app-16 hwhh/plain hwhh/s2-ok hwhh/s2-no-review hwhh/s2-nocaller hwhh/s2-nocaller-ok hwhh/s2-escaped hwhh/s2-pr-ci-ref hwhh/s2-local-ref"
REPOS="$REPOS hwhh/s2-flow hwhh/s2-upper hwhh/s2-flow-review"
REPOS="$REPOS hwhh/default-prompt hwhh/default-prompt-ctx hwhh/scalar-prompt hwhh/flow-with hwhh/odd-context hwhh/template-comments hwhh/commented-prompt"
REPOS="$REPOS hwhh/bad-prompt hwhh/bad-context hwhh/bad-context-esc hwhh/bad-context-hex hwhh/quoted-context hwhh/single-context hwhh/context-cr hwhh/prompt-cr hwhh/prompt-nel hwhh/prompt-ls hwhh/prompt-ps hwhh/bad-review hwhh/no-caller hwhh/two-callers hwhh/ignored"
REPOS="$REPOS hwhh/actions-inherited hwhh/actions-override hwhh/actions-empty hwhh/actions-other-file"
REPOS="$REPOS hwhh/actions-shared-map hwhh/actions-unrelated-aliases hwhh/actions-aliased-review"
REPOS="$REPOS hwhh/newer-main hwhh/newer-branch hwhh/unordered hwhh/current hwhh/current-pending"
for r in $REPOS; do printf '%s\n' "$r"; done | jq -R . | jq -s . > "$FX/consumers.json"
export SHIPYARD_GIT=$sy SHIPYARD_CONSUMERS_FILE=$FX/consumers.json TMPDIR=$FX/tmp PATH=$FX/bin:$PATH
export SHIPYARD_REVIEW_HOST=ops@review.example.com

api_set() { printf '%s\n' "$2" > "$FX/api/${1//\//_}.json"; }
names_json() { local kind=$1; shift; jq -nc --arg k "$kind" '{($k): ($ARGS.positional | map({name: .}))}' --args "$@"; }
provision() { # REPO: every remote prerequisite of --add-review is met
  touch "$FX/api/pool_${1//\//_}"
  api_set "repos/$1" '{"default_branch":"main","allow_auto_merge":true,"allow_squash_merge":true}'
  api_set "repos/$1/pulls" '[]'
  api_set "repos/$1/environments/review" '{"name":"review","deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}'
  api_set "repos/$1/environments/review/deployment-branch-policies" '{"branch_policies":[{"name":"main","type":"branch"}]}'
  api_set "repos/$1/environments/review/secrets" "$(names_json secrets CLAUDE_CODE_OAUTH_TOKEN SHIPYARD_APP_PRIVATE_KEY SHIPYARD_REVIEW_BROKER_TOKEN)"
  api_set "repos/$1/environments/review/variables" "$(names_json variables SHIPYARD_APP_CLIENT_ID)"
}
pr_workflow() { # JOB PIN
  printf 'name: pr\non: [pull_request]\njobs:\n  %s:\n    uses: hwhh/shipyard/.github/workflows/pr-ci.yml@%s\n    secrets: inherit\n    with:\n      stack: python-uv\n      review_prompt: |\n        You review this repo.\n' "$1" "$2"
}
publish() { # REPO: the workflows written to $W become the consumer's main, served from a bare remote
  git -C "$W" init -q -b main
  git -C "$W" add -A
  git -C "$W" -c user.name=t -c user.email=t@example.com commit -qm base
  git clone -q --bare "$W" "$FX/remotes/${1//\//-}.git"
  provision "$1"
}
new_consumer() { W=$FX/work/${1//\//-}; mkdir -p "$W/.github/workflows"; }

new_consumer hwhh/app-50
cat > "$W/.github/workflows/pr.yml" <<YAML
name: pr
on: [pull_request]
jobs:
  ci:
    uses: hwhh/shipyard/.github/workflows/pr-ci.yml@$OLD
    secrets: inherit
    with:
      stack: python-uv
      review_prompt: |
        You review Golf Kit.

        Mind the money maths.
        Literal escapes: \r \u0085 \u2028 \u2029.
      context_repo: hwhh/golf-shared
      other_key: after-the-prompt
  bump:
    uses: hwhh/shipyard/.github/workflows/bug-sweep.yml@$OLD
YAML
publish hwhh/app-50

new_consumer hwhh/app-16
{ pr_workflow pr-ci "$OLD"; printf '\n\n'; } > "$W/.github/workflows/pr.yml"
publish hwhh/app-16

new_consumer hwhh/bad-prompt
pr_workflow ci "$OLD" | sed 's/You review this repo\./Review ${{ github.event.pull_request.title }}./' > "$W/.github/workflows/pr.yml"
publish hwhh/bad-prompt

new_consumer hwhh/bad-context
{ pr_workflow ci "$OLD"; echo '      context_repo: ${{ github.event.pull_request.head.repo.full_name }}'; } > "$W/.github/workflows/pr.yml"
publish hwhh/bad-context

new_consumer hwhh/bad-context-esc
{ pr_workflow ci "$OLD"; echo '      context_repo: "${{ github.event.pull_request.head.repo.full_name }}"'; } > "$W/.github/workflows/pr.yml"
publish hwhh/bad-context-esc

new_consumer hwhh/bad-context-hex
{ pr_workflow ci "$OLD"; echo '      context_repo: "\x24{{ github.event.pull_request.head.repo.full_name }}"'; } > "$W/.github/workflows/pr.yml"
publish hwhh/bad-context-hex

new_consumer hwhh/quoted-context
{ pr_workflow ci "$OLD"; echo '      context_repo: "hwhh/other" # the shared repo'; } > "$W/.github/workflows/pr.yml"
publish hwhh/quoted-context

new_consumer hwhh/single-context
{ pr_workflow ci "$OLD"; echo "      context_repo: 'hwhh/other' # the shared repo"; } > "$W/.github/workflows/pr.yml"
publish hwhh/single-context

# Callers that leave review_prompt to pr-ci.yml's default, and one whose prompt is a scalar, not a block.
new_consumer hwhh/default-prompt
pr_workflow pr-ci "$OLD" | sed -e '/review_prompt: |/,$d' > "$W/.github/workflows/pr.yml"
publish hwhh/default-prompt

new_consumer hwhh/default-prompt-ctx
{ pr_workflow ci "$OLD" | sed -e '/review_prompt: |/,$d'; echo '      context_repo: "hwhh/other" # the shared repo'; } > "$W/.github/workflows/pr.yml"
publish hwhh/default-prompt-ctx

new_consumer hwhh/template-comments
{ pr_workflow ci "$OLD" | sed -e '/review_prompt: |/i\
      # context_repo can print the exact commit pinned by this consumer;\
      # otherwise ordinary PRs use context_repo'"'"'s exact default-branch SHA.\
      # context_repo: hwhh/app-46'; } > "$W/.github/workflows/pr.yml"
publish hwhh/template-comments

new_consumer hwhh/commented-prompt
{ pr_workflow ci "$OLD" | sed -e '/review_prompt: |/,$d'; echo '      # review_prompt: |'; } > "$W/.github/workflows/pr.yml"
publish hwhh/commented-prompt

new_consumer hwhh/flow-with
printf 'jobs:\n  ci:\n    uses: hwhh/shipyard/.github/workflows/pr-ci.yml@%s\n    with: {context_repo: hwhh/other}\n' "$OLD" > "$W/.github/workflows/pr.yml"
publish hwhh/flow-with

new_consumer hwhh/odd-context
{ pr_workflow ci "$OLD" | sed -e '/review_prompt: |/,$d'; echo '      "context_repo": hwhh/other'; } > "$W/.github/workflows/pr.yml"
publish hwhh/odd-context

new_consumer hwhh/scalar-prompt
{ pr_workflow ci "$OLD" | sed -e '/review_prompt: |/,$d'; echo '      review_prompt: "You review this repo."'; } > "$W/.github/workflows/pr.yml"
publish hwhh/scalar-prompt

# YAML recognizes these breaks even though the line-based copier sees one LF-delimited line.
new_consumer hwhh/context-cr
{ pr_workflow ci "$OLD"; printf '      context_repo: hwhh/other # comment\r  injected:\r    uses: evil/workflow@main\r    with:\n'; } > "$W/.github/workflows/pr.yml"
publish hwhh/context-cr
for break in cr nel ls ps; do
  case "$break" in
    cr) separator=$'\r' ;;
    nel) separator=$'\302\205' ;;
    ls) separator=$'\342\200\250' ;;
    ps) separator=$'\342\200\251' ;;
  esac
  new_consumer "hwhh/prompt-$break"
  pr_workflow ci "$OLD" | sed '$d' > "$W/.github/workflows/pr.yml"
  printf '        Review this repo.%s  injected:%s    runs-on: ubuntu-latest%s    steps: []\n' "$separator" "$separator" "$separator" >> "$W/.github/workflows/pr.yml"
  publish "hwhh/prompt-$break"
done

new_consumer hwhh/bad-review
pr_workflow ci "$OLD" > "$W/.github/workflows/pr.yml"
printf 'jobs:\n  ci:\n    uses: hwhh/shipyard/.github/workflows/pr-ci.yml@%s\n' "$OLD" > "$W/.github/workflows/review.yml"
publish hwhh/bad-review

new_consumer hwhh/no-caller
printf 'jobs:\n  bump:\n    uses: hwhh/shipyard/.github/workflows/bug-sweep.yml@%s\n' "$OLD" > "$W/.github/workflows/pr.yml"
publish hwhh/no-caller

new_consumer hwhh/two-callers
pr_workflow ci "$OLD" > "$W/.github/workflows/pr.yml"
pr_workflow other "$OLD" > "$W/.github/workflows/other.yml"
publish hwhh/two-callers

new_consumer hwhh/ignored
pr_workflow ci "$OLD" > "$W/.github/workflows/pr.yml"
echo '.github/workflows/review.yml' > "$W/.gitignore"
publish hwhh/ignored

# S2 guard fixtures: a pr-ci caller with and without a pr-review review.yml, and one with no pr-ci caller.
review_yml() { printf 'jobs:\n  ci:\n    uses: %s@%s\n' "$1" "$OLD"; }
new_consumer hwhh/s2-ok
pr_workflow ci "$OLD" > "$W/.github/workflows/pr.yml"
review_yml hwhh/shipyard/.github/workflows/pr-review.yml > "$W/.github/workflows/review.yml"
publish hwhh/s2-ok
new_consumer hwhh/s2-no-review
pr_workflow ci "$OLD" > "$W/.github/workflows/pr.yml"
publish hwhh/s2-no-review
new_consumer hwhh/s2-nocaller
printf 'jobs:\n  bump:\n    uses: hwhh/shipyard/.github/workflows/bug-sweep.yml@%s\n' "$OLD" > "$W/.github/workflows/pr.yml"
publish hwhh/s2-nocaller
new_consumer hwhh/s2-nocaller-ok
printf 'jobs:\n  bump:\n    uses: hwhh/shipyard/.github/workflows/bug-sweep.yml@%s\n' "$OLD" > "$W/.github/workflows/pr.yml"
review_yml hwhh/shipyard/.github/workflows/pr-review.yml > "$W/.github/workflows/review.yml"
publish hwhh/s2-nocaller-ok
new_consumer hwhh/s2-escaped
printf 'jobs:\n  ci:\n    uses: "hwhh/shipyard/.github/workflows/pr-ci\\x2eyml@%s"\n' "$OLD" > "$W/.github/workflows/pr.yml"
publish hwhh/s2-escaped
new_consumer hwhh/s2-pr-ci-ref
pr_workflow ci "$OLD" > "$W/.github/workflows/pr.yml"
review_yml hwhh/shipyard/.github/workflows/pr-ci.yml > "$W/.github/workflows/review.yml"
publish hwhh/s2-pr-ci-ref
new_consumer hwhh/s2-local-ref
pr_workflow ci "$OLD" > "$W/.github/workflows/pr.yml"
review_yml ./.github/workflows/pr-review.yml > "$W/.github/workflows/review.yml"
publish hwhh/s2-local-ref
new_consumer hwhh/s2-flow
printf 'jobs:\n  ci: {uses: "hwhh/shipyard/.github/workflows/pr-ci.yml@%s", secrets: inherit}\n' "$OLD" > "$W/.github/workflows/pr.yml"
publish hwhh/s2-flow
new_consumer hwhh/s2-upper
pr_workflow ci "$OLD" | sed 's#hwhh/shipyard/#HWHH/Shipyard/#' > "$W/.github/workflows/pr.yml"
publish hwhh/s2-upper
new_consumer hwhh/s2-flow-review
pr_workflow ci "$OLD" > "$W/.github/workflows/pr.yml"
printf 'jobs:\n  ci: {uses: "hwhh/shipyard/.github/workflows/pr-review.yml@%s"}\n' "$OLD" > "$W/.github/workflows/review.yml"
publish hwhh/s2-flow-review
new_consumer hwhh/plain
pr_workflow ci "$OLD" > "$W/.github/workflows/pr.yml"
publish hwhh/plain

for layout in inherited override empty other-file; do
  new_consumer "hwhh/actions-$layout"
  pr_workflow ci "$OLD" > "$W/.github/workflows/pr.yml"
  {
    printf 'permissions:\n  contents: write\n  pull-requests: write\njobs:\n  other:\n    runs-on: ubuntu-latest\n    steps: []\n  ci:\n'
    case "$layout" in
      override) printf '    permissions:\n      contents: read # keep the stricter grant\n' ;;
      empty) printf '    permissions: {}\n' ;;
      other-file) printf '    permissions: {actions: read}\n' ;;
    esac
    printf '    uses: hwhh/shipyard/.github/workflows/pr-review.yml@%s\n' "$SHA_B"
  } > "$W/.github/workflows/review.yml"
  if [ "$layout" = other-file ]; then
    review_yml hwhh/shipyard/.github/workflows/pr-review.yml > "$W/.github/workflows/another.yaml"
  fi
  publish "hwhh/actions-$layout"
done

new_consumer hwhh/actions-shared-map
cat > "$W/.github/workflows/review.yml" <<YAML
jobs:
  ci:
    uses: hwhh/shipyard/.github/workflows/pr-review.yml@$SHA_B
    permissions: &scopes
      contents: read
  other:
    runs-on: ubuntu-latest
    permissions: *scopes
    steps: []
YAML
publish hwhh/actions-shared-map

new_consumer hwhh/actions-unrelated-aliases
cat > "$W/.github/workflows/review.yml" <<YAML
permissions: &scopes
  actions: read
jobs:
  ci:
    uses: hwhh/shipyard/.github/workflows/pr-review.yml@$SHA_B
    permissions: *scopes
  harmless: &ordinary
    runs-on: ubuntu-latest
    env:
      RELEASE_DATE: 2026-11-29
      RELEASE_TIMESTAMP: 2026-11-29T05:12:03Z
      BUILD_LABEL: :nightly
    steps: []
  copied: *ordinary
YAML
publish hwhh/actions-unrelated-aliases

new_consumer hwhh/actions-aliased-review
{
  printf 'permissions: {actions: read}\n'
  review_yml hwhh/shipyard/.github/workflows/pr-review.yml
} > "$W/.github/workflows/review.yml"
cat > "$W/.github/workflows/another.yaml" <<YAML
name: &reviewer hwhh/shipyard/.github/workflows/pr-review.yml@$SHA_ACTIONS
jobs:
  check:
    uses: *reviewer
    permissions: {contents: read}
YAML
publish hwhh/actions-aliased-review

# No downgrade: SHA_NAMED is newer than SHA_A; UNORDERED is not in Shipyard's history.
UNORDERED=3333333333333333333333333333333333333333
new_consumer hwhh/newer-main; pr_workflow ci "$SHA_NAMED" > "$W/.github/workflows/pr.yml"; publish hwhh/newer-main
new_consumer hwhh/newer-branch; pr_workflow ci "$OLD" > "$W/.github/workflows/pr.yml"; publish hwhh/newer-branch
new_consumer hwhh/unordered; pr_workflow ci "$UNORDERED" > "$W/.github/workflows/pr.yml"; publish hwhh/unordered
new_consumer hwhh/current; pr_workflow ci "$SHA_A" > "$W/.github/workflows/pr.yml"; publish hwhh/current
new_consumer hwhh/current-pending; pr_workflow ci "$SHA_A" > "$W/.github/workflows/pr.yml"; publish hwhh/current-pending

failed=0
RC=0
run() { # ARGS...: runs rollout-consumers.sh, leaving the status in RC and its output in $FX/out and $FX/err
  : > "$GH_LOG"
  RC=0
  bash "$ROOT/scripts/rollout-consumers.sh" "$@" > "$FX/out" 2> "$FX/err" || RC=$?
}
check() { # NAME COMMAND...
  local name=$1
  shift
  "$@" || { echo "FAIL: $name (status $RC)" >&2; sed 's/^/  err: /' "$FX/err" >&2; failed=1; }
}
status_is() { [ "$RC" -eq "$1" ]; }
err_has() { grep -qF -- "$1" "$FX/err"; }
out_has() { grep -qF -- "$1" "$FX/out"; }
log_lacks() { ! grep -qE -- "$1" "$GH_LOG"; }
log_has() { grep -qE -- "$1" "$GH_LOG"; }
WRITES=' -X (POST|PATCH)|^pr merge'
branches() { git -C "$FX/remotes/${1//\//-}.git" for-each-ref --format='%(refname:short)' refs/heads | paste -sd, -; }
remote_file() { git -C "$FX/remotes/${1//\//-}.git" show "$2:$3"; }
refused() { # NAME REPO WANT_CAUSE: exit 1 naming repo and cause, nothing pushed, no PR written
  check "$1: exit 1" status_is 1
  check "$1: names the repo" err_has "$2"
  check "$1: names the cause" err_has "$3"
  check "$1: nothing pushed" test "$(branches "$2")" = main
  check "$1: no PR write" log_lacks "$WRITES"
}

# --add-review needs its review host from the environment, as a plain SSH destination
SHIPYARD_REVIEW_HOST='' run --sha "$SHA_A" --add-review --repo hwhh/current
check "review host unset: exit 1" status_is 1
check "review host unset: names the variable" err_has SHIPYARD_REVIEW_HOST
check "review host unset: nothing ran" log_lacks '^(api|repo clone)'
SHIPYARD_REVIEW_HOST='-oProxyCommand=x' run --sha "$SHA_A" --add-review --repo hwhh/current
check "review host option-like: exit 1" status_is 1
check "review host option-like: names the variable" err_has SHIPYARD_REVIEW_HOST
no_host_error() { ! grep -qF 'must be a plain' "$FX/err"; }
for bad_host in 'ops@' '@review.example.com' 'a@b@c' 'ops@-x' 'ops@[2001:db8::1]'; do
  SHIPYARD_REVIEW_HOST=$bad_host run --sha "$SHA_A" --add-review --repo hwhh/current
  check "review host '$bad_host': exit 1" status_is 1
  check "review host '$bad_host': rejected as a destination" err_has 'must be a plain'
done
# IPv6 literals are passed to ssh bare; they pass validation and fail later at the fake pool host
for good_host in 'ops@2001:db8::1' '2001:db8::1'; do
  SHIPYARD_REVIEW_HOST=$good_host run --sha "$SHA_A" --add-review --repo hwhh/current
  check "review host '$good_host': passes validation" no_host_error
done

# --add-review, remote prerequisites: refused before any clone
prereq_case() { # NAME CAUSE SHA MUTATION...
  local name=$1 cause=$2 sha=$3
  shift 3
  provision hwhh/app-50
  "$@"
  run --sha "$sha" --add-review --repo hwhh/app-50
  refused "prereq: $name" hwhh/app-50 "$cause"
  check "prereq: $name: no clone" log_lacks '^repo clone'
}
prereq_case "repository unavailable to the host pool" "fresh review pool cannot serve hwhh/app-50" "$SHA_A" \
  rm "$FX/api/pool_hwhh_app-50"
prereq_case "no review environment" "no environment review" "$SHA_A" \
  rm "$FX/api/repos_hwhh_app-50_environments_review.json"
prereq_case "branch policy is not exactly main" "deployment branches" "$SHA_A" \
  api_set repos/hwhh/app-50/environments/review/deployment-branch-policies '{"branch_policies":[{"name":"main"},{"name":"dev"}]}'
prereq_case "a tag policy named main" "deployment branches" "$SHA_A" \
  api_set repos/hwhh/app-50/environments/review/deployment-branch-policies '{"branch_policies":[{"name":"main","type":"tag"}]}'
prereq_case "environment without custom branch policies" "custom branch policies" "$SHA_A" \
  api_set repos/hwhh/app-50/environments/review '{"name":"review","deployment_branch_policy":{"protected_branches":true,"custom_branch_policies":false}}'
prereq_case "no branch policy" "deployment branches" "$SHA_A" \
  api_set repos/hwhh/app-50/environments/review/deployment-branch-policies '{"branch_policies":[]}'
for missing in CLAUDE_CODE_OAUTH_TOKEN SHIPYARD_APP_PRIVATE_KEY SHIPYARD_REVIEW_BROKER_TOKEN; do
  have=$(printf '%s\n' CLAUDE_CODE_OAUTH_TOKEN SHIPYARD_APP_PRIVATE_KEY SHIPYARD_REVIEW_BROKER_TOKEN | grep -vx "$missing")
  # shellcheck disable=SC2086
  prereq_case "secret $missing missing" "no secret $missing" "$SHA_A" \
    api_set repos/hwhh/app-50/environments/review/secrets "$(names_json secrets $have)"
done
prereq_case "variable missing" "no variable SHIPYARD_APP_CLIENT_ID" "$SHA_A" \
  api_set repos/hwhh/app-50/environments/review/variables '{"variables":[]}'
for missing in SHIPYARD_REVIEW_POLICY_REPO SHIPYARD_REVIEW_BROKER_URL; do
  have=$(printf '%s\n' SHIPYARD_APP_CLIENT_ID SHIPYARD_REVIEW_POLICY_REPO SHIPYARD_REVIEW_BROKER_URL | grep -vx "$missing")
  # shellcheck disable=SC2086
  prereq_case "variable $missing missing" "no variable $missing" "$SHA_POLICY" \
    api_set repos/hwhh/app-50/environments/review/variables "$(names_json variables $have)"
done
provision hwhh/app-50
api_set repos/hwhh/app-50/environments/review/secrets "$(names_json secrets SHIPYARD_APP_PRIVATE_KEY SHIPYARD_REVIEW_BROKER_TOKEN)"
api_set repos/hwhh/app-50/environments/review/variables "$(names_json variables SHIPYARD_APP_CLIENT_ID SHIPYARD_REVIEW_POLICY_REPO SHIPYARD_REVIEW_BROKER_URL)"
run --sha "$SHA_CENTRAL" --add-review --dry-run --repo hwhh/app-50
check "central pin without old secret: exit 0" status_is 0
check "central pin omits old Claude secret" bash -c '! grep -Fq CLAUDE_CODE_OAUTH_TOKEN "$1"' _ "$FX/out"
check "central pin forwards broker credential" out_has 'SHIPYARD_REVIEW_BROKER_TOKEN: ${{ secrets.SHIPYARD_REVIEW_BROKER_TOKEN }}'
check "central pin dry run does not push" test "$(branches hwhh/app-50)" = main
for missing in SHIPYARD_APP_PRIVATE_KEY SHIPYARD_REVIEW_BROKER_TOKEN; do
  have=$(printf '%s\n' SHIPYARD_APP_PRIVATE_KEY SHIPYARD_REVIEW_BROKER_TOKEN | grep -vx "$missing")
  # shellcheck disable=SC2086
  prereq_case "central pin secret $missing missing" "no secret $missing" "$SHA_CENTRAL" \
    api_set repos/hwhh/app-50/environments/review/secrets "$(names_json secrets $have)"
done
prereq_case "sha whose pr-review.yml is not on ci-fresh" "does not run on [self-hosted, ci-fresh]" "$SHA_C" true

# --add-review, file contents: refused in the clone, nothing pushed
provision hwhh/bad-prompt
run --sha "$SHA_A" --add-review --repo hwhh/bad-prompt
refused "prompt with an expression" hwhh/bad-prompt 'review_prompt contains ${{'
provision hwhh/bad-context
run --sha "$SHA_A" --add-review --repo hwhh/bad-context
refused "context_repo with an expression" hwhh/bad-context 'context_repo must be a plain owner/repo'
provision hwhh/bad-context-esc
run --sha "$SHA_A" --add-review --repo hwhh/bad-context-esc
refused "context_repo with a quoted expression" hwhh/bad-context-esc 'context_repo must be a plain owner/repo'
provision hwhh/bad-context-hex
run --sha "$SHA_A" --add-review --repo hwhh/bad-context-hex
refused "context_repo with a YAML escape" hwhh/bad-context-hex 'context_repo must be a plain owner/repo'
for break in cr nel ls ps; do
  run --sha "$SHA_A" --add-review --repo "hwhh/prompt-$break"
  refused "prompt with YAML break $break" "hwhh/prompt-$break" 'review_prompt contains a YAML line break or control character'
done
run --sha "$SHA_A" --add-review --repo hwhh/bad-review
refused "review.yml not calling pr-review" hwhh/bad-review "does not call pr-review.yml"
run --sha "$SHA_A" --add-review --repo hwhh/no-caller
refused "no pr-ci caller" hwhh/no-caller "exactly one job calling pr-ci.yml"
run --sha "$SHA_A" --add-review --repo hwhh/two-callers
refused "two pr-ci callers" hwhh/two-callers "exactly one job calling pr-ci.yml"
run --sha "$SHA_A" --add-review --repo hwhh/s2-flow
refused "a flow-mapping pr-ci caller" hwhh/s2-flow "exactly one job calling pr-ci.yml"

run --sha "$SHA_A" --add-review --repo hwhh/ignored
refused "a change that is not exactly review.yml" hwhh/ignored "not exactly .github/workflows/review.yml"

review_secret_block() { sed -n '/^    with:/q; /^    secrets:/,$p'; }
expected_secrets=$(review_secret_block < "$historical_template")
legacy_secrets=$(grep -vF '      SHIPYARD_REVIEW_BROKER_TOKEN:' <<< "$expected_secrets")

for pin in "$SHA_INHERIT" "$SHA_NAMED"; do
  LC_ALL=C run --sha "$pin" --add-review --dry-run --repo hwhh/default-prompt
  check "PAT and broker pin: exit 0" status_is 0
  check "PAT and broker pin: preserves the named reviewer credentials" test \
    "$(review_secret_block < "$FX/out" | grep -vF '      CONTEXT_REPO_TOKEN:')" = "$expected_secrets"
  check "PAT and broker pin: forwards the named legacy PAT" grep -qxF '      CONTEXT_REPO_TOKEN: ${{ secrets.CONTEXT_REPO_TOKEN }}' "$FX/out"
done

# --add-review, no review_prompt: pr-review.yml's default applies, so none is emitted
LC_ALL=C run --sha "$SHA_A" --add-review --repo hwhh/default-prompt
check "default prompt: exit 0" status_is 0
review=$(remote_file hwhh/default-prompt ci/shipyard-add-review .github/workflows/review.yml)
check "C locale: preserves the pinned template's UTF-8 text" grep -qxF '# Révision historique' <<< "$review"
check "default prompt: no with: and no review_prompt" bash -c '! grep -qE "^ *(with:|review_prompt|context_repo)" <<< "$1"' _ "$review"
check "default prompt: exactly one job, keyed pr-ci" test "$(sed -n '/^jobs:/,$p' <<< "$review" | grep -E '^  [A-Za-z0-9_-]+:')" = '  pr-ci:'
check "default prompt: preserves the template's secret map" test "$(review_secret_block <<< "$review" | grep -vF '      CONTEXT_REPO_TOKEN:')" = "$legacy_secrets"
check "older pin: forwards the named legacy context secret" grep -qxF '      CONTEXT_REPO_TOKEN: ${{ secrets.CONTEXT_REPO_TOKEN }}' <<< "$review"
check "default prompt: pinned" grep -qxF "    uses: hwhh/shipyard/.github/workflows/pr-review.yml@$SHA_A" <<< "$review"
check "default prompt: auto-merge is not armed" log_lacks '^pr merge'
run --sha "$SHA_B" --add-review --repo hwhh/default-prompt-ctx
check "default prompt with context: exit 0" status_is 0
review=$(remote_file hwhh/default-prompt-ctx ci/shipyard-add-review .github/workflows/review.yml)
check "current pin: forwards exactly the current reviewer secret names" test "$(review_secret_block <<< "$review")" = "$expected_secrets"
check "default prompt with context: with: holds only context_repo" test "$(sed -n '/^    with:/,$p' <<< "$review")" = "$(printf '    with:\n      context_repo: hwhh/other')"
run --sha "$SHA_A" --add-review --repo hwhh/template-comments
check "commented context_repo guidance: exit 0" status_is 0
review=$(remote_file hwhh/template-comments ci/shipyard-add-review .github/workflows/review.yml)
check "commented context_repo guidance: no active context_repo" bash -c '! grep -qE "^ *context_repo:" <<< "$1"' _ "$review"
check "commented context_repo guidance: real prompt copied" grep -qF 'You review this repo.' <<< "$review"
run --sha "$SHA_A" --add-review --repo hwhh/commented-prompt
check "commented review_prompt: exit 0" status_is 0
review=$(remote_file hwhh/commented-prompt ci/shipyard-add-review .github/workflows/review.yml)
check "commented review_prompt: default-prompt path, no with:" bash -c '! grep -qE "^ *(with:|review_prompt|context_repo)" <<< "$1"' _ "$review"
run --sha "$SHA_A" --add-review --repo hwhh/flow-with
refused "a flow-mapping with:" hwhh/flow-with 'inline with: value'
run --sha "$SHA_A" --add-review --repo hwhh/odd-context
refused "a context_repo that is not a block key" hwhh/odd-context 'mentions context_repo but not as a block key'
run --sha "$SHA_A" --add-review --repo hwhh/scalar-prompt
refused "a scalar review_prompt" hwhh/scalar-prompt 'has no review_prompt block'

# --add-review, dry run: prints the file and the PR, writes nothing remote
run --sha "$SHA_A" --add-review --dry-run --repo hwhh/app-50
check "dry run: exit 0" status_is 0
check "dry run: prints the generated file" out_has "uses: hwhh/shipyard/.github/workflows/pr-review.yml@$SHA_A"
check "dry run: names the target PR" out_has "from ci/shipyard-add-review into main"
check "dry run: nothing pushed" test "$(branches hwhh/app-50)" = main
check "dry run: no PR write" log_lacks "$WRITES"

# --add-review, large pr-review.yml: the runs-on line is at the top, so grep -q on a pipe would exit
# before git finished writing and pipefail would report a false "does not run on ci-fresh"
{ cat "$FX/broker-review.yml"; awk 'BEGIN { for (i = 0; i < 5000; i++) print "# padding to exceed the pipe buffer" }'; } > "$sy/.github/workflows/pr-review.yml"
SHA_BIG=$(commit_sy big)
git -C "$sy" update-ref refs/remotes/origin/main "$SHA_BIG"
provision hwhh/app-50
run --sha "$SHA_BIG" --add-review --dry-run --repo hwhh/app-50
check "large pr-review.yml: passes the preflight" status_is 0
git -C "$sy" update-ref refs/remotes/origin/main "$SHA_ACTIONS"

# --add-review, real run
expected_tail() { printf '%s\n' '      context_repo: hwhh/golf-shared' '      review_prompt: |' '        You review Golf Kit.' '' '        Mind the money maths.' '        Literal escapes: \r \u0085 \u2028 \u2029.'; }
run --sha "$SHA_A" --add-review --repo hwhh/app-50
check "add-review: exit 0" status_is 0
check "add-review: only the add-review branch is new" test "$(branches hwhh/app-50)" = ci/shipyard-add-review,main
check "add-review: the diff is exactly review.yml" test "$(git -C "$FX/remotes/hwhh-app-50.git" diff --name-only main ci/shipyard-add-review)" = .github/workflows/review.yml
review=$(remote_file hwhh/app-50 ci/shipyard-add-review .github/workflows/review.yml)
check "add-review: pinned to --sha under the caller's job key" grep -qxF "    uses: hwhh/shipyard/.github/workflows/pr-review.yml@$SHA_A" <<< "$review"
check "add-review: preserves the template's secret map" test "$(review_secret_block <<< "$review" | grep -vF '      CONTEXT_REPO_TOKEN:')" = "$legacy_secrets"
check "add-review: job key ci" grep -qx '  ci:' <<< "$review"
check "add-review: the template's triggers survive" grep -qx '  pull_request_target:' <<< "$review"
check "add-review: context_repo and the whole prompt, nothing after it" test "$(sed -n '/^      context_repo:/,$p' <<< "$review")" = "$(expected_tail)"
check "add-review: other pr-ci keys are not copied" bash -c '! grep -qE "^ *(stack|other_key):" <<< "$1"' _ "$review"
check "add-review: pr.yml is byte-identical" git -C "$FX/remotes/hwhh-app-50.git" diff --quiet main ci/shipyard-add-review -- .github/workflows/pr.yml
check "add-review: one PR is opened from the add-review branch" log_has '^api -X POST repos/hwhh/app-50/pulls .*head=ci/shipyard-add-review'
check "add-review: auto-merge is not armed" log_lacks '^pr merge'

# a rerun after the PR merged: nothing is written
git -C "$FX/remotes/hwhh-app-50.git" update-ref refs/heads/main refs/heads/ci/shipyard-add-review
branch_before=$(git -C "$FX/remotes/hwhh-app-50.git" rev-parse ci/shipyard-add-review)
run --sha "$SHA_A" --add-review --repo hwhh/app-50
check "rerun: exit 0" status_is 0
check "rerun: says so" out_has "hwhh/app-50 already has review.yml"
check "rerun: no write API" log_lacks "$WRITES"
check "rerun: no push" test "$(git -C "$FX/remotes/hwhh-app-50.git" rev-parse ci/shipyard-add-review)" = "$branch_before"

# a caller whose job key is not ci, and a prompt that is the last key followed by blank lines
run --sha "$SHA_A" --add-review --repo hwhh/app-16
check "pr-ci job key: exit 0" status_is 0
review=$(remote_file hwhh/app-16 ci/shipyard-add-review .github/workflows/review.yml)
check "pr-ci job key: review.yml uses the caller's key" grep -qx '  pr-ci:' <<< "$review"
check "pr-ci job key: no leftover ci job" test -z "$(grep -x '  ci:' <<< "$review")"
check "pr-ci job key: no context_repo when the caller has none" test -z "$(grep -E '^      context_repo:' <<< "$review")"
check "pr-ci job key: the prompt ends the file" test "$(tail -n 2 <<< "$review")" = "$(printf '      review_prompt: |\n        You review this repo.')"

# Valid quoting/comments preserve the semantic repo, without carrying raw YAML into the generated caller.
run --sha "$SHA_A" --add-review --repo hwhh/quoted-context
check "quoted context_repo: exit 0" status_is 0
review=$(remote_file hwhh/quoted-context ci/shipyard-add-review .github/workflows/review.yml)
check "quoted context_repo: canonical literal" grep -qxF '      context_repo: hwhh/other' <<< "$review"
no_line_breaks() { # TEXT: none of CR, NEL (U+0085), LS (U+2028), PS (U+2029)
  ! grep -q $'\r' <<< "$1" && ! grep -qF -e $'\302\205' -e $'\342\200\250' -e $'\342\200\251' <<< "$1"
}
no_injected() { ! grep -qF injected <<< "$1"; }
for repo in hwhh/single-context hwhh/context-cr; do
  run --sha "$SHA_A" --add-review --repo "$repo"
  check "$repo: exit 0" status_is 0
  review=$(remote_file "$repo" ci/shipyard-add-review .github/workflows/review.yml)
  check "$repo: canonical literal" grep -qxF '      context_repo: hwhh/other' <<< "$review"
  check "$repo: no CR, NEL, LS or PS" no_line_breaks "$review"
  check "$repo: ci is the only job" test "$(awk '/^jobs:/ { f = 1; next } f && /^  [A-Za-z0-9_-]+:$/ { print $1 }' <<< "$review")" = ci:
  check "$repo: no injected content" no_injected "$review"
done

# --- the S2 guard: a pin that removes pr-ci's reviewer needs review.yml in every repo ---
guarded() { # NAME REPO
  run --sha "$SHA_B" --repo "$2"
  refused "$1" "$2" "would remove $2's reviewer; run --add-review first"
}
guarded "guard: no review.yml" hwhh/s2-no-review
guarded "guard: review.yml whose only reference is pr-ci.yml" hwhh/s2-pr-ci-ref
guarded "guard: flow-mapping pr-ci caller without review.yml" hwhh/s2-flow
guarded "guard: upper-case HWHH/Shipyard pr-ci caller without review.yml" hwhh/s2-upper
guarded "guard: review.yml with a flow-mapping pr-review.yml reference" hwhh/s2-flow-review
guarded "guard: review.yml with a local pr-review.yml reference" hwhh/s2-local-ref
guarded "guard: escaped-slash pr-ci caller without review.yml" hwhh/s2-escaped
guarded "guard: no pr-ci caller and no review.yml" hwhh/s2-nocaller

run --sha "$SHA_A" --repo hwhh/plain
check "guard: a pin that keeps the reviewer needs no review.yml" status_is 0
check "guard: ...and pushes the rollout branch" test "$(branches hwhh/plain)" = ci/shipyard-rollout,main

api_set repos/hwhh/s2-nocaller-ok '{"default_branch":"main","allow_auto_merge":false,"allow_squash_merge":true}'
run --sha "$SHA_B" --repo hwhh/s2-nocaller-ok --dry-run
check "disabled auto-merge: dry run still previews the pin change" status_is 0
check "disabled auto-merge: preview names the repo" out_has "hwhh/s2-nocaller-ok changes:"
check "disabled auto-merge: no dry run writes" log_lacks "$WRITES"
run --sha "$SHA_B" --repo hwhh/s2-nocaller-ok
refused "disabled auto-merge: rollout refuses before writes" hwhh/s2-nocaller-ok "Allow auto-merge"

api_set repos/hwhh/s2-nocaller-ok '{"default_branch":"main","allow_auto_merge":true,"allow_squash_merge":false}'
run --sha "$SHA_B" --repo hwhh/s2-nocaller-ok
refused "disabled squash merging: rollout refuses before writes" hwhh/s2-nocaller-ok "Allow squash merging"

api_set repos/hwhh/s2-nocaller-ok '{"default_branch":"main","allow_auto_merge":true,"allow_squash_merge":true}'
run --sha "$SHA_B" --repo hwhh/s2-nocaller-ok
check "guard: a repo with no pr-ci caller but a review.yml rolls out" status_is 0
check "guard: ...and is pushed" test "$(branches hwhh/s2-nocaller-ok)" = ci/shipyard-rollout,main
check "guard: a review-only pin update arms auto-merge" log_has '^pr merge 7 --repo hwhh/s2-nocaller-ok --auto'

run --sha "$SHA_B" --repo hwhh/s2-ok
check "guard: with review.yml present" status_is 0
rollout_files=$(git -C "$FX/remotes/hwhh-s2-ok.git" diff --name-only main ci/shipyard-rollout | paste -sd, -)
check "guard: both pins move" test "$rollout_files" = .github/workflows/pr.yml,.github/workflows/review.yml
check "guard: in one commit" test "$(git -C "$FX/remotes/hwhh-s2-ok.git" rev-list --count main..ci/shipyard-rollout)" -eq 1
check "guard: auto-merge is armed for a pin bump" log_has '^pr merge 7 --repo hwhh/s2-ok --auto'

run --sha "$SHA_ACTIONS" --repo hwhh/actions-inherited
refused "Actions guard: inherited map without Actions read" hwhh/actions-inherited "use owner-run --add-review"
run --sha "$SHA_ACTIONS" --repo hwhh/actions-other-file
refused "Actions guard: unsafe call outside review.yml" hwhh/actions-other-file "another.yaml"
run --sha "$SHA_ACTIONS" --add-review --repo hwhh/actions-empty
refused "Actions migration: empty custom permissions" hwhh/actions-empty "reviewed manual PR"
run --sha "$SHA_ACTIONS" --add-review --repo hwhh/actions-shared-map
refused "Actions migration: shared permissions would change another job" hwhh/actions-shared-map "reviewed manual PR"
run --sha "$SHA_ACTIONS" --repo hwhh/actions-unrelated-aliases
check "Actions guard: unrelated job aliases and scalar values work with scope aliases" status_is 0
check "Actions guard: compatible caller's pin advances" test "$(branches hwhh/actions-unrelated-aliases)" = ci/shipyard-rollout,main
run --sha "$SHA_ACTIONS" --repo hwhh/actions-aliased-review
refused "Actions guard: unsafe aliased reviewer is discovered" hwhh/actions-aliased-review "another.yaml"

run --sha "$SHA_B" --add-review --repo hwhh/actions-inherited
check "old pin: grants are unchanged" out_has 'already has review.yml'
check "old pin: no PR write" log_lacks "$WRITES"
check "old pin: no branch" test "$(branches hwhh/actions-inherited)" = main

run --sha "$SHA_ACTIONS" --add-review --dry-run --repo hwhh/actions-inherited
check "Actions migration: dry run shows its only new grant" out_has '+      actions: read'
check "Actions migration: dry run writes no PR" log_lacks "$WRITES"
check "Actions migration: dry run leaves branch alone" test "$(branches hwhh/actions-inherited)" = main

remote="$FX/remotes/hwhh-actions-inherited.git"
run --sha "$SHA_B" --repo hwhh/actions-inherited
check "old pin: normal pin-only rollout remains eligible for auto-merge" log_has '^pr merge 7 --repo hwhh/actions-inherited --auto'
before_rollout=$(git -C "$remote" rev-parse ci/shipyard-rollout)
run --sha "$SHA_ACTIONS" --repo hwhh/actions-inherited
check "Actions guard: new target is blocked while the grant is absent" status_is 1
check "Actions guard: leaves the armed pin-only branch at its old head" test "$(git -C "$remote" rev-parse ci/shipyard-rollout)" = "$before_rollout"
check "Actions guard: does not modify the armed pin-only PR" log_lacks "$WRITES"

for layout in inherited override; do
  repo="hwhh/actions-$layout"
  remote="$FX/remotes/hwhh-actions-$layout.git"
  run --sha "$SHA_ACTIONS" --add-review --repo "$repo"
  check "Actions migration ($layout): exit 0" status_is 0
  check "Actions migration ($layout): no auto-merge" log_lacks '^pr merge'
  check "Actions migration ($layout): only review.yml changes" test \
    "$(git -C "$remote" diff --name-only main ci/shipyard-add-review)" = .github/workflows/review.yml
  original=$(remote_file "$repo" main .github/workflows/review.yml)
  migrated=$(remote_file "$repo" ci/shipyard-add-review .github/workflows/review.yml)
  check "Actions migration ($layout): keeps the original pin" grep -qF "pr-review.yml@$SHA_B" <<< "$migrated"
  check "Actions migration ($layout): workflow and unrelated job permissions are equivalent" \
    "$ROOT/scripts/rollout-ruby.sh" -ryaml -e 'a,b=ARGV.map { |yaml| YAML.safe_load(yaml) }; exit(a["permissions"] == b["permissions"] && a.dig("jobs","other") == b.dig("jobs","other"))' "$original" "$migrated"
  if [ "$layout" = inherited ]; then
    expected='{"contents":"write","pull-requests":"write","actions":"read"}'
  else
    expected='{"contents":"read","actions":"read"}'
    check "Actions migration: preserves the stricter map comment" grep -qF '# keep the stricter grant' <<< "$migrated"
  fi
  check "Actions migration ($layout): changes only the effective Actions scope" \
    "$ROOT/scripts/rollout-ruby.sh" -ryaml -rjson -e 'exit(YAML.safe_load(STDIN.read).dig("jobs","ci","permissions") == JSON.parse(ARGV[0]))' "$expected" <<< "$migrated"
done

remote="$FX/remotes/hwhh-actions-inherited.git"
before_armed=$(git -C "$remote" rev-parse ci/shipyard-add-review)
api_set repos/hwhh/actions-inherited/pulls '[{"number":7,"auto_merge":{"merge_method":"squash"}}]'
run --sha "$SHA_ACTIONS" --add-review --repo hwhh/actions-inherited
check "Actions migration: refuses a pre-armed PR" status_is 1
check "Actions migration: pre-armed PR unchanged" log_lacks "$WRITES"
check "Actions migration: pre-armed branch unchanged" test "$(git -C "$remote" rev-parse ci/shipyard-add-review)" = "$before_armed"
api_set repos/hwhh/actions-inherited/pulls '[]'
git -C "$remote" update-ref refs/heads/main "$before_armed"
run --sha "$SHA_ACTIONS" --repo hwhh/actions-inherited
check "Actions guard: migrated caller can take a pin-only update" status_is 0
check "Actions guard: pin update keeps the merged grant" test \
  "$(remote_file hwhh/actions-inherited ci/shipyard-rollout .github/workflows/review.yml)" = \
  "$(remote_file hwhh/actions-inherited main .github/workflows/review.yml | sed "s/@$SHA_B/@$SHA_ACTIONS/")"
check "Actions guard: auto-merge only for the pin update" log_has '^pr merge 7 --repo hwhh/actions-inherited --auto'

run --sha "$SHA_ACTIONS" --add-review --dry-run --repo hwhh/app-16
check "Actions caller: template for the new pin carries its job scope" out_has '      actions: read'
check "Actions caller: template processing succeeded" status_is 0

# --- no downgrade: a newer pin on the default branch or the pending rollout branch is never replaced ---
skipped() { # NAME REPO WANT_OUT: exit 0 with WANT_OUT, no PR write
  check "$1: exit 0" status_is 0
  check "$1: says why" out_has "$3"
  check "$1: no PR write" log_lacks "$WRITES"
}
run --sha "$SHA_A" --repo hwhh/newer-main
skipped "no downgrade (default branch)" hwhh/newer-main "skip: hwhh/newer-main is at newer Shipyard $SHA_NAMED"
check "no downgrade (default branch): nothing pushed" test "$(branches hwhh/newer-main)" = main
run --sha "$SHA_A" --repo hwhh/newer-main --allow-downgrade
check "allow-downgrade (default branch): exit 0" status_is 0
check "allow-downgrade (default branch): rewrites to the target" \
  grep -qF "pr-ci.yml@$SHA_A" <<< "$(remote_file hwhh/newer-main ci/shipyard-rollout .github/workflows/pr.yml)"
check "allow-downgrade (default branch): arms auto-merge" log_has '^pr merge 7 --repo hwhh/newer-main --auto'

run --sha "$SHA_NAMED" --repo hwhh/newer-branch
check "pending newer PR: opened at SHA_NAMED" status_is 0
pending=$(git -C "$FX/remotes/hwhh-newer-branch.git" rev-parse ci/shipyard-rollout)
run --sha "$SHA_A" --repo hwhh/newer-branch
skipped "no downgrade (pending PR)" hwhh/newer-branch "skip: hwhh/newer-branch is at newer Shipyard $SHA_NAMED"
check "no downgrade (pending PR): branch unchanged" \
  test "$(git -C "$FX/remotes/hwhh-newer-branch.git" rev-parse ci/shipyard-rollout)" = "$pending"
run --sha "$SHA_A" --repo hwhh/newer-branch --allow-downgrade
check "allow-downgrade (pending PR): exit 0" status_is 0
check "allow-downgrade (pending PR): rewrites the branch to the target" \
  grep -qF "pr-ci.yml@$SHA_A" <<< "$(remote_file hwhh/newer-branch ci/shipyard-rollout .github/workflows/pr.yml)"

run --sha "$SHA_A" --repo hwhh/unordered
skipped "unorderable pin" hwhh/unordered "skip: cannot order $UNORDERED"
check "unorderable pin: nothing pushed" test "$(branches hwhh/unordered)" = main

run --sha "$SHA_A" --repo hwhh/current
skipped "already current" hwhh/current "hwhh/current is already pinned to $SHA_A"
check "already current: nothing pushed" test "$(branches hwhh/current)" = main

run --sha "$SHA_NAMED" --repo hwhh/current-pending
check "current with pending newer PR: opened at SHA_NAMED" status_is 0
pending=$(git -C "$FX/remotes/hwhh-current-pending.git" rev-parse ci/shipyard-rollout)
run --sha "$SHA_A" --repo hwhh/current-pending --allow-downgrade
check "allow-downgrade to the current pin with a pending newer PR: exit 1" status_is 1
check "allow-downgrade to the current pin with a pending newer PR: names the branch and pin" \
  err_has "pending ci/shipyard-rollout branch pins $SHA_NAMED"
check "allow-downgrade to the current pin with a pending newer PR: no success line" \
  test -z "$(grep "already pinned" "$FX/out")"
check "allow-downgrade to the current pin with a pending newer PR: branch unchanged" \
  test "$(git -C "$FX/remotes/hwhh-current-pending.git" rev-parse ci/shipyard-rollout)" = "$pending"
check "allow-downgrade to the current pin with a pending newer PR: no PR write" log_lacks "$WRITES"

run --sha "$SHA_A" --add-review --allow-downgrade --repo hwhh/current
check "--allow-downgrade with --add-review: exit 1" status_is 1
check "--allow-downgrade with --add-review: usage" err_has "usage: rollout-consumers.sh"
check "--allow-downgrade with --add-review: no GitHub call" test ! -s "$GH_LOG"

printf '["example-org/app-one"]\n["example-org/app-two"]\n' > "$FX/two-docs.json"
SHIPYARD_CONSUMERS_FILE=$FX/two-docs.json run --sha "$SHA_A" --dry-run
check "two-document roster: exit 1" status_is 1
check "two-document roster: invalid registry" err_has "invalid consumer registry"
check "two-document roster: no GitHub call" test ! -s "$GH_LOG"

printf '["example-org/app-one","Example-Org/APP-one"]\n' > "$FX/dup-consumers.json"
SHIPYARD_CONSUMERS_FILE=$FX/dup-consumers.json run --sha "$SHA_A" --dry-run
check "duplicate roster entries (case-insensitive): exit 1" status_is 1
check "duplicate roster entries: invalid registry" err_has "invalid consumer registry"
check "duplicate roster entries: no GitHub call" test ! -s "$GH_LOG"

[ "$failed" -eq 0 ] || exit 1


grep -F 'diff --quiet "$remote_tracking_ref" -- .github/workflows' "$ROOT/scripts/rollout-consumers.sh" >/dev/null
grep -F "grep -Ev '^\\.github/workflows/'" "$ROOT/scripts/rollout-consumers.sh" >/dev/null
echo "consumer rollout tests passed"

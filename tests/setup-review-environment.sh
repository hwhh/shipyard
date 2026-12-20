#!/usr/bin/env bash
# Exercise the operator entry points with real checkouts and a stateful GitHub API boundary.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export T GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
# shellcheck source=tests/fixtures/bootstrap-git.sh
source "$ROOT/tests/fixtures/bootstrap-git.sh"
# shellcheck source=tests/fixtures/review-source-checkout.sh
source "$ROOT/tests/fixtures/review-source-checkout.sh"
stage_review_source "$ROOT" "$T/release"
cp "$ROOT/scripts/"{bootstrap-project.sh,check-review-inputs.py,check-review-source.cjs,setup-review-environment.sh} "$T/release/scripts/"
cp -R "$ROOT/templates" "$T/release/"
mkdir "$T/bin"
export PATH="$T/bin:$PATH"
git init -q "$T/consumer"
git -C "$T/consumer" remote add origin git@github.com:acme/demo.git
cat > "$T/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
case "$1" in
api)
  shift; [[ $1 == --hostname && $2 == github.com ]] || exit 85; shift 2
  case "$*" in
    'user --jq .login') echo "${VIEWER:-acme}" ;;
    'repos/acme/demo') echo "{\"id\":${REPO_ID:-352},\"full_name\":\"acme/demo\",\"owner\":{\"login\":\"acme\"},\"private\":${PRIVATE:-true},\"default_branch\":\"${BRANCH:-main}\",\"permissions\":{\"admin\":${ADMIN:-true}}}" ;;
    repos/example-org/review-policy) echo "{\"full_name\":\"Example-Org/Review-Policy\",\"private\":${POLICY_PRIVATE:-true}}" ;;
    'repos/example-org/review-policy/commits/HEAD --jq .sha') echo "${TEST_PIN:-$BOOTSTRAP_TEST_PIN}" ;;
    graphql*)
      [[ $* == *"expression=$BOOTSTRAP_TEST_PIN:review-groups"* && $* == *'-f owner=example-org -f name=review-policy'* ]] || exit 89
      jq -n --arg group "${GROUP:-"- acme/demo
- acme/library"}" '{data:{repository:{object:{entries:[{mode:33188,name:"group.yml",object:{text:$group,isTruncated:false}}]}}}}' ;;
    'repos/acme/library/pulls?state=all&per_page=1 --jq .[0].number // empty') [[ -e "$T/empty-peer" ]] || echo 23 ;;
    '--paginate repos/acme/demo/environments --jq '*)
      [[ ! -e "$T/env" ]] || echo review ;;
    '-X PUT repos/acme/demo/environments/review -F deployment_branch_policy[protected_branches]=false -F deployment_branch_policy[custom_branch_policies]=true --silent')
      echo create >> "$T/writes"; echo '{"name":"review","deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}' > "$T/env" ;;
    "--include -X POST repos/acme/demo/environments/review/deployment-branch-policies -f name=${BRANCH:-main} -f type=branch")
      if [[ -n ${POLICY_STATUS:-} ]]; then echo "HTTP/2.0 $POLICY_STATUS"; exit 1; fi
      echo policy >> "$T/writes"; echo "[{\"branch_policies\":[{\"name\":\"${BRANCH:-main}\",\"type\":\"branch\"}]}]" > "$T/policies" ;;
    repos/acme/demo/environments/review) cat "$T/env" ;;
    '--paginate --slurp repos/acme/demo/environments/review/deployment-branch-policies') cat "$T/policies" ;;
    *) exit 86 ;;
  esac ;;
pr) [[ $2 == create && -d "$T/origin.git" ]] ;;
secret|variable)
  kind=$1; op=$2; shift 2
  if [[ $op == list && $kind == variable ]]; then
    # One response carries every variable's name and value; a lookup failure is an error, never an empty list.
    [[ "$*" == '-R github.com/acme/demo --env review --json name,value' && -e "$T/env" && ${DENY_LIST:-} != variable ]] || exit 98
    jq -Rn '[inputs | select(length > 0) | {name: ., value: (if . == "SHIPYARD_REVIEW_POLICY_REPO" then ($ENV.POLICY_STORED // "example-org/review-policy") elif . == "SHIPYARD_REVIEW_BROKER_URL" then ($ENV.BROKER_STORED // "http://broker.example.test:8787") else "x" end)} | select(.name != "")] | unique_by(.name)' "$T/variable"
  elif [[ $op == list ]]; then
    [[ "$*" == '-R github.com/acme/demo --env review --json name --jq .[].name' && ${DENY_LIST:-} != "$kind" ]] || exit 98
    cat "$T/$kind"
  else
    if [[ $1 == SHIPYARD_REVIEW_BROKER_URL ]]; then
      [[ $op == set && $# == 7 && $2 == -R && $3 == github.com/acme/demo && $4 == --env && $5 == review && $6 == --body && $7 == http://broker.example.test:8787 ]] || exit 88
    elif [[ $1 == SHIPYARD_REVIEW_POLICY_REPO ]]; then
      # The validated slug travels as --body, never as the input file.
      [[ $op == set && $# == 7 && $2 == -R && $3 == github.com/acme/demo && $4 == --env && $5 == review && $6 == --body && $7 == example-org/review-policy ]] || exit 88
    else
      [[ $op == set && ${3:-} == github.com/acme/demo && $2 == -R && $4 == --env && $5 == review && $# == 5 ]] || exit 88
      expected="$T/input"
      [[ $1 != SHIPYARD_REVIEW_BROKER_TOKEN || ! -e "$T/enrolling" ]] || expected="$T/candidate"
      cmp -s - "$expected" || exit 87
    fi
    echo "$1" >> "$T/$kind"; echo "$kind $1" >> "$T/writes"
  fi ;;
*) exit 86 ;;
esac
GH
chmod +x "$T/bin/gh"
: > "$T/writes"; : > "$T/secret"; : > "$T/variable"
printf 'fixture line one\nfixture line two\n' > "$T/input"
printf 'example-org/review-policy\n' > "$T/policy-input"
printf 'http://broker.example.test:8787\n' > "$T/broker-input"
setup_env() { "$T/release/scripts/setup-review-environment.sh" --path "$T/consumer" --repo acme/demo "$@"; }
bootstrap() { "$T/release/scripts/bootstrap-project.sh" --path "$T/consumer" --stack swift-spm --repo acme/demo "$@"; }
reject() {
  local message=$1
  shift
  if "$@" > "$T/out" 2>&1; then echo "unexpected success ($message)" >&2; exit 1; fi
  grep -Fq "$message" "$T/out" || { echo "missing diagnostic ($message)" >&2; cat "$T/out" >&2; exit 1; }
}
names=(SHIPYARD_APP_PRIVATE_KEY SHIPYARD_REVIEW_BROKER_TOKEN SHIPYARD_APP_CLIENT_ID SHIPYARD_REVIEW_POLICY_REPO SHIPYARD_REVIEW_BROKER_URL)
inputs=()
for name in "${names[@]}"; do
  file="$T/input"
  [[ $name != SHIPYARD_REVIEW_POLICY_REPO ]] || file="$T/policy-input"
  [[ $name != SHIPYARD_REVIEW_BROKER_URL ]] || file="$T/broker-input"
  inputs+=(--input "$name" "$file")
done

# Source locations are checked before the generator touches a destination or calls GitHub.
mkdir -p "$T/consumer/.github/workflows"
local_input="$T/consumer/.github/workflows/review.yml"
printf 'fixture only\n' > "$local_input"
cp "$local_input" "$T/original-input"
ln -s "$local_input" "$T/alias"
for file in "$local_input" "$T/alias"; do
  reject 'outside the consumer checkout' bootstrap --setup-review --push --input SHIPYARD_APP_PRIVATE_KEY "$file"
  reject 'outside the consumer checkout' setup_env --input SHIPYARD_APP_PRIVATE_KEY "$file"
done
ln "$local_input" "$T/hardlink"
reject 'single hard link' bootstrap --setup-review --push --input SHIPYARD_APP_PRIVATE_KEY "$T/hardlink"
[[ ! -e "$T/consumer/.github/workflows/pr.yml" && ! -s "$T/writes" ]]
cmp -s "$local_input" "$T/original-input"
rm "$local_input"
ln -s "$T/input" "$local_input"
reject 'invalid workflow destination' bootstrap --setup-review --input SHIPYARD_APP_PRIVATE_KEY "$T/input"
[[ ! -e "$T/consumer/.github/workflows/pr.yml" && ! -s "$T/writes" ]]
rm "$local_input"
bootstrap > /dev/null
reject 'SHIPYARD_REVIEW_POLICY_REPO is required' setup_env --check
reject 'SHIPYARD_REVIEW_POLICY_REPO is required' setup_env
policy_arg=(--input SHIPYARD_REVIEW_POLICY_REPO "$T/policy-input" --input SHIPYARD_REVIEW_BROKER_URL "$T/broker-input")
reject 'checkout origin differs' "$T/release/scripts/setup-review-environment.sh" --path "$T/consumer" --repo acme/other
git -C "$T/consumer" remote set-url origin https://elsewhere.example/github.com/acme/demo.git
reject 'origin must be' setup_env
git -C "$T/consumer" remote set-url origin https://github.com/acme/demo.git
# The branch becomes a deployment-branch pattern, so pattern characters must not widen it.
for bad in PRIVATE=false VIEWER=unrelated ADMIN=false 'BRANCH={main,dev}' 'BRANCH=ma*'; do
  (export "${bad?}"; reject 'owner login and admin access' setup_env "${inputs[@]}")
done
GROUP='- acme/other' reject 'no registered review peer' bootstrap --setup-review --require-group "${inputs[@]}"
TEST_PIN=not-a-sha reject 'cannot confirm the head of example-org/review-policy' bootstrap --setup-review "${policy_arg[@]}"
GROUP='- ../../invalid' reject 'cannot verify review groups' setup_env "${policy_arg[@]}"
reject 'takes no credential inputs' setup_env --check "${inputs[@]}"
reject 'setup-review-environment.sh --path' setup_env --input SHIPYARD_APP_PRIVATE_KEY --check
reject 'setup-review-environment.sh --path' setup_env --input CLAUDE_CODE_OAUTH_TOKEN "$T/input"
reject 'setup-review-environment.sh --path' setup_env --input FIXER_TOKEN "$T/input"
[[ ! -s "$T/writes" ]]

# A failed second creation call can leave an empty selected-branches environment. No input
# may reach it, including on a rerun that sees it as an existing environment.
echo '[{"branch_policies":[]}]' > "$T/policies"
POLICY_STATUS=403 reject 'could not add the main branch rule' setup_env "${inputs[@]}"
[[ $(cat "$T/writes") == create ]]
reject 'only the branch main' setup_env "${inputs[@]}"
[[ $(cat "$T/writes") == create ]]
rm "$T/env"
POLICY_STATUS=422 reject 'only the branch main' setup_env "${inputs[@]}"
rm "$T/env"
: > "$T/writes"
reject 'Missing SHIPYARD_APP_PRIVATE_KEY' setup_env "${policy_arg[@]}"
for name in "${names[@]}"; do
  [[ $name != SHIPYARD_REVIEW_POLICY_REPO && $name != SHIPYARD_REVIEW_BROKER_URL ]] || continue
  grep -Fxq "Missing $name" "$T/out"
done
# The run writes the two variables it was given before reporting the missing credentials.
[[ $(cat "$T/writes") == $'create\npolicy\nvariable SHIPYARD_REVIEW_POLICY_REPO\nvariable SHIPYARD_REVIEW_BROKER_URL' ]]
# GitHub rejected a duplicate create, but the desired rule exists. Verify it before proceeding.
rm "$T/env"
POLICY_STATUS=409 reject 'Missing SHIPYARD_APP_PRIVATE_KEY' setup_env "${policy_arg[@]}"
: > "$T/writes"
cp "$T/env" "$T/good-env"
cp "$T/policies" "$T/good-policies"
jq '.deployment_branch_policy = null | .protection_rules = [{"type":"required_reviewers"}]' "$T/good-env" > "$T/env"
reject 'selected branches' setup_env "${inputs[@]}"
jq '.protection_rules = [{"type":"required_reviewers"}]' "$T/good-env" > "$T/env"
cp "$T/env" "$T/protected-env"
for policy in '[{"branch_policies":[{"name":"main","type":"tag"}]}]' \
  '[{"branch_policies":[{"name":"main","type":"branch"}]},{"branch_policies":[{"name":"*","type":"branch"}]}]'; do
  echo "$policy" > "$T/policies"
  reject 'only the branch main' setup_env "${inputs[@]}"
done
cp "$T/good-policies" "$T/policies"
if DENY_LIST=variable setup_env "${inputs[@]}" > "$T/out" 2>&1; then exit 1; fi
reject 'nonempty file for SHIPYARD_APP_PRIVATE_KEY' setup_env --input SHIPYARD_APP_PRIVATE_KEY "$T/absent"
[[ ! -s "$T/writes" && ! -s "$T/secret" ]]
# The action reads the policy through an installation token, so a public repository is refused before any write.
POLICY_PRIVATE=false reject 'must be an existing private repository' setup_env "${inputs[@]}"
[[ ! -s "$T/writes" ]]
# A failed variables lookup on an existing environment stops setup. It must not fall back to the input file,
# which could validate a different policy from the one stored.
printf 'other-org/other\n' > "$T/other-policy"
DENY_LIST=variable reject 'cannot list the review environment variables' setup_env --input SHIPYARD_REVIEW_POLICY_REPO "$T/other-policy"
[[ ! -s "$T/writes" ]]
# The stored value is validated exactly as GitHub returns it, before any shell trimming: a trailing newline,
# an empty value and a malformed one are each refused, and the input file never replaces a stored value.
for bad in $'example-org/review-policy\n' '' 'not-a-slug' 'example-org/a/b' ' example-org/review-policy' 'example-org/..'; do
  POLICY_STORED="$bad" reject 'stored SHIPYARD_REVIEW_POLICY_REPO' setup_env "${inputs[@]}"
  [[ ! -s "$T/writes" ]] || exit 1
done
# A stored value wins over a different input file: the groups are read from the stored policy repository.
setup_env --require-group --input SHIPYARD_REVIEW_POLICY_REPO "$T/other-policy" > "$T/out" 2>&1 || true
grep -Fq 'Review peers at' "$T/out"
[[ ! -s "$T/writes" ]]
# The policy repository is a slug the reviewer later trusts: anything else is refused before any write.
for bad in 'not-a-slug' 'a/b/c' 'example-org/..' 'https://example.com/o/r' '-x/y' 'o/r;id'; do
  printf '%s\n' "$bad" > "$T/bad-policy"
  reject 'single owner/name repository slug line' setup_env --input SHIPYARD_REVIEW_POLICY_REPO "$T/bad-policy"
  [[ ! -s "$T/writes" ]] || exit 1
done
# The file must be exactly one slug line: extra lines, a NUL byte and surrounding whitespace are refused.
printf 'example-org/review-policy\nother-org/other\n' > "$T/policy-two-lines"
printf 'example-org/review-policy\n\n' > "$T/policy-blank-line"
printf 'example-org/review-policy\0\n' > "$T/policy-nul"
printf 'example-org/review-policy  \n' > "$T/policy-trailing-spaces"
printf '  example-org/review-policy\n' > "$T/policy-leading-spaces"
for bad in policy-two-lines policy-blank-line policy-nul policy-trailing-spaces policy-leading-spaces; do
  reject 'single owner/name repository slug line' setup_env --input SHIPYARD_REVIEW_POLICY_REPO "$T/$bad"
  [[ ! -s "$T/writes" ]] || exit 1
done
# The broker URL is a required variable handled like the policy: a missing one is refused by setup and --check,
# a malformed stored or supplied one is refused, and none of these write anything.
cp "$T/variable" "$T/variable.keep"
sed '/^SHIPYARD_REVIEW_BROKER_URL$/d' "$T/variable.keep" > "$T/variable"
reject 'SHIPYARD_REVIEW_BROKER_URL is required' setup_env --check
reject 'SHIPYARD_REVIEW_BROKER_URL is required' setup_env "${inputs[@]:0:12}"
[[ ! -s "$T/writes" ]] || exit 1
cp "$T/variable.keep" "$T/variable"
for bad in $'http://broker.example.test:8787\n' '' 'ftp://broker.example.test' 'http://broker.example.test/path' 'http://user@broker.example.test' 'http://broker.example.test:0' 'http://broker.example.test:65536' 'http://[::1]:99999'; do
  BROKER_STORED="$bad" reject 'stored SHIPYARD_REVIEW_BROKER_URL' setup_env "${inputs[@]}"
  [[ ! -s "$T/writes" ]] || exit 1
done
for bad in 'http://broker.example.test:65536' 'http://broker.example.test:0' 'broker.example.test:8787' 'https://broker.example.test:8787/x' 'http://broker.example.test:8787 x' 'http://a b'; do
  printf '%s\n' "$bad" > "$T/bad-broker"
  reject 'single http(s)://host[:port] line' setup_env --input SHIPYARD_REVIEW_BROKER_URL "$T/bad-broker"
  [[ ! -s "$T/writes" ]] || exit 1
done
printf 'http://broker.example.test:8787\nhttp://other.example.test\n' > "$T/broker-two-lines"
reject 'single http(s)://host[:port] line' setup_env --input SHIPYARD_REVIEW_BROKER_URL "$T/broker-two-lines"
[[ ! -s "$T/writes" ]] || exit 1
# First-time setup: a malformed slug is refused before the environment or its branch rule is created.
cp "$T/env" "$T/env.first"; cp "$T/policies" "$T/policies.first"; rm "$T/env"
reject 'single owner/name repository slug line' setup_env --input SHIPYARD_REVIEW_POLICY_REPO "$T/policy-two-lines"
[[ ! -s "$T/writes" && ! -e "$T/env" ]] || { echo "environment or rule written for a malformed policy slug" >&2; exit 1; }
mv "$T/env.first" "$T/env"; mv "$T/policies.first" "$T/policies"

bootstrap --setup-review --require-group "${inputs[@]}" > "$T/out" 2>&1
grep -Fxq acme/library "$T/out"
if grep -Fq 'fixture line' "$T/out"; then exit 1; fi
# The earlier refusal runs already set the policy variable, so three credentials remain to write.
[[ $(wc -l < "$T/writes") -eq 3 ]] || exit 1
: > "$T/writes"
setup_env --require-group "${inputs[@]}" > /dev/null
setup_env --check --require-group > "$T/out"
grep -Fq 'all required review environment names present and SHIPYARD_REVIEW_POLICY_REPO.' "$T/out"
GROUP='- acme/other' setup_env --check > "$T/out"
grep -Fq 'No registered review peers' "$T/out"
[[ ! -s "$T/writes" ]] || exit 1
# An environment without the policy variable is refused: the groups cannot be read.
cp "$T/variable" "$T/variable.keep"
sed '/^SHIPYARD_REVIEW_POLICY_REPO$/d' "$T/variable.keep" > "$T/variable"
reject 'SHIPYARD_REVIEW_POLICY_REPO is required' setup_env --check --require-group
[[ ! -s "$T/writes" ]] || exit 1
cp "$T/variable.keep" "$T/variable"
# A repository whose default branch is not main gets, and is held to, that branch alone.
cp "$T/env" "$T/env.keep"; cp "$T/policies" "$T/policies.keep"; rm "$T/env"
(export BRANCH=fabric-port; setup_env --require-group "${inputs[@]}" > /dev/null; setup_env --check > /dev/null
 jq -e '.[0].branch_policies == [{"name":"fabric-port","type":"branch"}]' "$T/policies" > /dev/null
 cp "$T/policies.keep" "$T/policies"; reject 'only the branch fabric-port' setup_env --check)
mv "$T/env.keep" "$T/env"; mv "$T/policies.keep" "$T/policies"; : > "$T/writes"
# Exercise the real operator preflight against SSH, curl, gh and Git boundaries.
if ! command -v node >/dev/null && [[ ${GITHUB_ACTIONS:-} == true && -n ${RUNNER_TEMP:-} ]]; then
  export PATH="$RUNNER_TEMP/../../externals/node24/bin:$PATH"
fi
touch "$T/enrolling"
export SHIPYARD_REVIEW_HOST=ops@review.example.com SHIPYARD_REVIEW_BROKER_URL=http://broker.example.test:8787
: > "$T/ssh-hosts"
echo 'v1.352.YWNtZS9kZW1v.aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' > "$T/candidate"
cat > "$T/bin/ssh" <<'SSH'
#!/usr/bin/env bash
set -euo pipefail
echo "$4" >> "$T/ssh-hosts"
[[ "$1 $2 $3 $4" == '-T -o BatchMode=yes ops@review.example.com' && $# == 5 ]] || exit 89
case "$5" in
  # Relative to the remote login's home, so it follows whichever account the review host destination names.
  'shipyard-ci/broker/scripts/review-broker.sh source-identity acme/demo 352')
    if [[ -e "$T/wrong-identity" ]]; then sed 's/^v1\.352\./v1.353./' "$T/candidate"; exit; fi
    if [[ -e "$T/space-identity" ]]; then printf '%s \n' "$(cat "$T/candidate")"; exit; fi
    if [[ -e "$T/cr-identity" ]]; then printf '%s\r\n' "$(cat "$T/candidate")"; exit; fi
    if [[ -e "$T/shared-identity" ]]; then echo fixture-shared; exit; fi
    if [[ -e "$T/foreign-slug" ]]; then sed 's/YWNtZS9kZW1v/YWNtZS9vdGhlcg/' "$T/candidate"; exit; fi
    if [[ -e "$T/tampered-identity" ]]; then sed 's/aaa$/aab/' "$T/candidate"; exit; fi
    if [[ -e "$T/no-host" ]]; then cat "$T/candidate"; exit 1; fi
    cat "$T/candidate" ;;
  "curl "*) bash -c "$5" ;;
  *) exit 90 ;;
esac
SSH
cat > "$T/bin/curl" <<'CURL'
#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
auth=$(cat)
url=${!#}
status=200
echo "$url" >> "$here/curl-urls"
if [[ $url == http://broker.example.test:8787/claude/token ]]; then
  [[ " $* " == *' --head --output /dev/null '* && " $* " == *' --header @- '* ]]
  [[ " $* " != *'Authorization:'* && " $* " != *'v1.352.'* ]]
  status=204
  if [[ "$auth" != "Authorization: Bearer $(cat "$here/candidate")" ]]; then status=401
  elif [[ -e "$here/claude-disabled" ]]; then status=503
  elif [[ -e "$here/claude-denied" ]]; then status=403
  elif [[ -e "$here/claude-wrong-status" ]]; then status=200; fi
elif [[ $url == http://broker.example.test:8787/source/token ]]; then
  [[ " $* " == *' --data-binary {"repositories":["acme/library"]} '* && "$auth" == "Authorization: Bearer $(cat "$here/candidate")" ]]
  if [[ -e "$here/no-install" ]]; then status=403; echo '{"error":"installation_unavailable","repository":"acme/library"}'
  elif [[ -e "$here/no-policy-install" ]]; then status=403; echo '{"error":"installation_unavailable","repository":"Example-Org/Review-Policy"}'
  else echo '{"token":"fixture-issued"}'; fi
else
  [[ "$auth" == 'Authorization: Bearer fixture-issued' ]]
  case "$url" in
    https://api.github.com/repos/acme/library) echo '{"full_name":"acme/library","private":true}' ;;
    https://api.github.com/repos/acme/library/commits/HEAD) printf '%040d' 123 ;;
    'https://api.github.com/repos/acme/library/pulls?state=all&per_page=1')
      [[ ! -e "$here/deny-pulls" ]] || status=403
      echo '[]' ;;
    https://api.github.com/repos/acme/library/pulls/23)
      if [[ -e "$here/hidden-pull" ]]; then status=404
      else printf '{"number":23,"head":{"sha":"%040d"},"base":{"repo":{"full_name":"ACME/library"}}}' 234; fi ;;
    *) exit 91 ;;
  esac
fi
printf '\n%s' "$status"
CURL
type -P git > "$T/real-git"
cat > "$T/bin/git" <<'GIT'
#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
if [[ $* == *' ls-remote --exit-code https://github.com/acme/library.git '* ]]; then
  [[ "$GIT_CONFIG_VALUE_0" == "Authorization: Basic $(printf %s x-access-token:fixture-issued | base64)" ]]
  case ${!#} in
    HEAD) printf '%040d\tHEAD\n' 123 ;;
    refs/pull/23/head)
      n=234; [[ ! -e "$here/moved-head" ]] || n=235
      printf '%040d\trefs/pull/23/head\n' "$n" ;;
    *) exit 94 ;;
  esac
else exec "$(cat "$here/real-git")" "$@"; fi
GIT
chmod +x "$T/bin/"{ssh,curl,git}
reject 'requires setup mode' setup_env --enroll-broker --check
reject 'requires setup mode' setup_env --enroll-broker --input SHIPYARD_REVIEW_BROKER_TOKEN "$T/input"
REPO_ID=null reject 'cannot confirm GitHub repository ID' setup_env --enroll-broker
# The enrollment host is required, plain and the only one used.
(unset SHIPYARD_REVIEW_HOST; reject 'needs SHIPYARD_REVIEW_HOST' setup_env --enroll-broker)
for bad in -oProxyCommand=x 'ops@' 'a b' 'ops@@host' 'host;id'; do
  (export SHIPYARD_REVIEW_HOST="$bad"; reject 'SHIPYARD_REVIEW_HOST must be a plain' setup_env --enroll-broker)
done
[[ ! -s "$T/ssh-hosts" && ! -s "$T/writes" ]]
# The operator preflight rejects a bad host itself, before any request leaves.
if SHIPYARD_REVIEW_HOST=-oProxyCommand=x node "$T/release/scripts/check-review-source.cjs" acme/demo 352 acme/library \
    < "$T/candidate" > "$T/out" 2>&1; then exit 1; fi
grep -Fq 'review-host-unavailable' "$T/out"
[[ ! -s "$T/ssh-hosts" ]]
# The operator preflight also refuses an unset or malformed broker origin before any request leaves.
for bad in '' 'ftp://broker.example.test' 'http://u:p@broker.example.test' 'http://broker.example.test/path'; do
  if SHIPYARD_REVIEW_BROKER_URL="$bad" node "$T/release/scripts/check-review-source.cjs" acme/demo 352 acme/library \
      < "$T/candidate" > "$T/out" 2>&1; then exit 1; fi
  grep -Fq 'review-broker-unavailable' "$T/out"
  [[ ! -s "$T/ssh-hosts" ]]
done
for item in 'wrong-identity:invalid-origin-identity' 'foreign-slug:invalid-origin-identity' 'space-identity:invalid-origin-identity' 'cr-identity:invalid-origin-identity' 'shared-identity:source-identity-required' 'tampered-identity:claude-auth-unavailable' 'claude-disabled:claude-auth-unavailable' 'claude-denied:claude-auth-unavailable' 'claude-wrong-status:claude-auth-unavailable' 'no-host:could not derive' 'no-install:installation-unavailable' 'no-policy-install:installation-unavailable' 'deny-pulls:pull-list-access-unavailable' \
    'hidden-pull:pull-not-found' 'moved-head:git-ref-mismatch'; do
  flag=${item%%:*}; touch "$T/$flag"
  : > "$T/curl-urls"
  reject "${item#*:}" setup_env --enroll-broker
  case $flag in
    wrong-identity|foreign-slug|space-identity|cr-identity|shared-identity|no-host) [[ ! -s "$T/curl-urls" ]] ;;
    tampered-identity|claude-disabled|claude-denied|claude-wrong-status) [[ $(cat "$T/curl-urls") == http://broker.example.test:8787/claude/token ]] ;;
  esac
  if [[ $flag == no-install ]]; then grep -Fq 'select acme/library' "$T/out"; fi
  if [[ $flag == no-policy-install ]]; then grep -Fq 'select example-org/review-policy' "$T/out"; fi
  rm "$T/$flag"
done
# The preflight uses the resolved broker URL, not the shell's: a stale stored value must fail enrollment even
# though the exported one works, and the broker secret is never replaced.
if BROKER_STORED=http://stale.example.test:8787 setup_env --enroll-broker > "$T/out" 2>&1; then echo "enrolled against a stale stored broker URL" >&2; exit 1; fi
[[ ! -s "$T/writes" ]] || exit 1
# A rejected grant also prevents other supplied credentials from being written during onboarding.
cp "$T/secret" "$T/existing-secrets"
sed '/^SHIPYARD_APP_PRIVATE_KEY$/d' "$T/existing-secrets" > "$T/secret"
touch "$T/no-install"
reject 'installation-unavailable' setup_env --enroll-broker --input SHIPYARD_APP_PRIVATE_KEY "$T/input"
rm "$T/no-install"
cp "$T/existing-secrets" "$T/secret"
[[ ! -s "$T/writes" ]]
: > "$T/ssh-hosts"
bootstrap --setup-review --enroll-broker > "$T/out" 2>&1
# The identity, Claude readiness, and peer grant requests used the configured host.
[[ $(wc -l < "$T/ssh-hosts") -eq 3 && $(sort -u "$T/ssh-hosts") == ops@review.example.com ]]
grep '^review-enrollment ' "$T/out" | cut -d' ' -f2- | jq -e '.repository=="acme/library" and .pull.number==23 and (.pull.sha|endswith("234"))' >/dev/null
[[ $(cat "$T/writes") == 'secret SHIPYARD_REVIEW_BROKER_TOKEN' ]]
if grep -qE 'v1\.352|fixture-issued' "$T/out"; then exit 1; fi
touch "$T/empty-peer"
setup_env --enroll-broker > "$T/out"
grep '^review-enrollment ' "$T/out" | cut -d' ' -f2- | jq -e '.pull==null' >/dev/null
cmp -s "$T/env" "$T/protected-env"

# A peerless origin needs its own central credential, but no private-source grant.
: > "$T/writes"; : > "$T/curl-urls"; : > "$T/ssh-hosts"
GROUP='- acme/other' setup_env --enroll-broker > "$T/out"
[[ $(cat "$T/curl-urls") == http://broker.example.test:8787/claude/token ]]
[[ $(wc -l < "$T/ssh-hosts") -eq 2 && $(cat "$T/writes") == 'secret SHIPYARD_REVIEW_BROKER_TOKEN' ]]
! grep -qF 'review-enrollment ' "$T/out"
: > "$T/writes"; : > "$T/ssh-hosts"; : > "$T/curl-urls"
GROUP='- acme/other' reject 'no registered review peer' setup_env --enroll-broker --require-group
[[ ! -s "$T/writes" && ! -s "$T/ssh-hosts" && ! -s "$T/curl-urls" ]]

# Denied central readiness or denied peer grants on first enrollment must not even create the environment.
cp "$T/env" "$T/env.before-enroll"; cp "$T/policies" "$T/policies.before-enroll"
rm "$T/env"
for flag in claude-disabled no-install; do
  touch "$T/$flag"
  reject 'Review broker enrollment failed' setup_env --enroll-broker "${policy_arg[@]}"
  [[ ! -e "$T/env" && ! -s "$T/writes" ]]
  rm "$T/$flag"
done
# An entirely new standalone reviewer can enroll with only the pin-reader and public metadata inputs.
cp "$T/secret" "$T/secret.before-enroll"; cp "$T/variable" "$T/variable.before-enroll"
: > "$T/secret"; : > "$T/variable"; : > "$T/curl-urls"
GROUP='- acme/other' setup_env --enroll-broker --input SHIPYARD_APP_PRIVATE_KEY "$T/input" \
  --input SHIPYARD_APP_CLIENT_ID "$T/input" "${policy_arg[@]}" > "$T/out"
[[ $(cat "$T/curl-urls") == http://broker.example.test:8787/claude/token ]]
[[ $(sort "$T/secret") == $'SHIPYARD_APP_PRIVATE_KEY\nSHIPYARD_REVIEW_BROKER_TOKEN' ]]
GROUP='- acme/other' setup_env --check > /dev/null
mv "$T/secret.before-enroll" "$T/secret"; mv "$T/variable.before-enroll" "$T/variable"
mv "$T/env.before-enroll" "$T/env"; mv "$T/policies.before-enroll" "$T/policies"

# Run a real onboarding commit and push into a local bare repository. User files and staged
# changes must stay out of the commit even when they live under .github.
git init -q --bare "$T/origin.git"
git -C "$T/consumer" remote set-url --push origin "$T/origin.git"
git -C "$T/consumer" config user.name Fixture
git -C "$T/consumer" config user.email fixture@example.test
git -C "$T/consumer" commit -q --allow-empty -m base
echo unrelated > "$T/consumer/.github/local-notes"
echo staged > "$T/consumer/unrelated-staged"
echo custom > "$T/consumer/.github/pull_request_template.md"
git -C "$T/consumer" add -- unrelated-staged
bootstrap --setup-review --push "${inputs[@]}" > "$T/out" 2>&1
committed=$(git --git-dir="$T/origin.git" ls-tree -r --name-only ci/shipyard-onboard)
[[ $committed == $'.github/workflows/auto-fix.yml\n.github/workflows/pr.yml\n.github/workflows/review.yml' ]]
[[ $(git -C "$T/consumer" diff --cached --name-only) == unrelated-staged ]]

# The documented generate-first, push-later path must also publish its stock template.
git init -q "$T/retry"
git init -q --bare "$T/retry.git"
git -C "$T/retry" remote add origin "$T/retry.git"
git -C "$T/retry" -c user.name=Fixture -c user.email=fixture@example.test commit -q --allow-empty -m base
retry_bootstrap() {
  GIT_AUTHOR_NAME=Fixture GIT_COMMITTER_NAME=Fixture GIT_AUTHOR_EMAIL=fixture@example.test GIT_COMMITTER_EMAIL=fixture@example.test \
    "$ROOT/scripts/bootstrap-project.sh" --path "$T/retry" --stack swift-spm --repo acme/demo "$@"
}
retry_bootstrap >/dev/null
retry_bootstrap --push > "$T/out" 2>&1
git --git-dir="$T/retry.git" show ci/shipyard-onboard:.github/pull_request_template.md | cmp - "$ROOT/templates/pull_request_template.md"
echo "setup-review-environment: passed (bootstrap, standalone, rerun, read-only check and refused destinations)"

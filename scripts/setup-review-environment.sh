#!/usr/bin/env bash
# Set up one private github.com repository's review environment. Run as its owner.
set +x
set -euo pipefail
export GH_HOST=github.com GH_DEBUG='' GH_PROMPT_DISABLED=1

die() { echo "error: $*" >&2; exit 1; }
usage() { die "setup-review-environment.sh --path DIR --repo OWNER/REPO [--check | --enroll-broker] [--require-group] [--input NAME FILE]..."; }
path_dir='' repo='' check=0 require_group=0 enroll_broker=0
names=(SHIPYARD_APP_PRIVATE_KEY SHIPYARD_REVIEW_BROKER_TOKEN SHIPYARD_APP_CLIENT_ID SHIPYARD_REVIEW_POLICY_REPO SHIPYARD_REVIEW_BROKER_URL)
files=('' '' '' '' '')
is_variable() { [[ $1 == SHIPYARD_APP_CLIENT_ID || $1 == SHIPYARD_REVIEW_POLICY_REPO || $1 == SHIPYARD_REVIEW_BROKER_URL ]]; }
# The workflow hands this to the source action, whose check this mirrors: http(s)://host[:port], nothing else.
broker_url_re='^https?://([A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?|\[[0-9A-Fa-f:]+\])(:[1-9][0-9]{0,4})?$'
# The regex bounds the port's length; an explicit port must also fit 1..65535.
broker_url_ok() { [[ $1 =~ $broker_url_re ]] && { [[ ! $1 =~ :([0-9]+)$ ]] || ((BASH_REMATCH[1] <= 65535)); }; }
while (($#)); do
  case $1 in
    --path) path_dir=${2:?missing path}; shift 2 ;;
    --repo) repo=${2:?missing repo}; shift 2 ;;
    --check) check=1; shift ;;
    --enroll-broker) enroll_broker=1; shift ;;
    --require-group) require_group=1; shift ;;
    --input)
      (($# >= 3)) || usage
      for i in "${!names[@]}"; do [[ ${names[i]} != "$2" ]] || break; done
      [[ ${names[i]} == "$2" && -z ${files[i]} && -n $3 && $3 != --* ]] || usage
      files[i]=$3; shift 3 ;;
    *) usage ;;
  esac
done
[[ -n $path_dir && $repo =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$ && ${repo#*/} != . && ${repo#*/} != .. ]] || usage
if [[ $enroll_broker == 1 && ( $check == 1 || -n ${files[1]} ) ]]; then
  die "--enroll-broker derives the broker credential and requires setup mode"
fi
if [[ $enroll_broker == 1 ]]; then
  [[ -n ${SHIPYARD_REVIEW_HOST:-} ]] || die "--enroll-broker needs SHIPYARD_REVIEW_HOST set to the review pool's SSH destination"
  # [user@]host or bare IPv6, never an ssh option: the same rule as rollout-consumers.sh.
  [[ $SHIPYARD_REVIEW_HOST =~ ^([A-Za-z0-9_][A-Za-z0-9_.-]*@)?([A-Za-z0-9][A-Za-z0-9.-]*|[0-9A-Fa-f]*:[0-9A-Fa-f:]*)$ ]] ||
    die "SHIPYARD_REVIEW_HOST must be a plain [user@]host or bare IPv6 SSH destination"
fi
for file in "${files[@]}"; do
  [[ -n $file ]] || continue
  [[ $check == 0 ]] || die "--check takes no credential inputs"
  checkout_root=$(git -C "$path_dir" rev-parse --show-toplevel) || die "expected a Git worktree"
  python3 -I "$(dirname "${BASH_SOURCE[0]}")/check-review-inputs.py" "$checkout_root" "${files[@]}"
  break
done
# Validate the policy slug before any GitHub call can create the environment or its branch rule.
# Exactly one slug line, an optional final newline and nothing else (no NUL, extra lines or spaces).
policy_repo=''
if [[ -n ${files[3]} ]]; then
  [[ -f ${files[3]} && -s ${files[3]} && -r ${files[3]} ]] || die "expected a readable, nonempty file for SHIPYARD_REVIEW_POLICY_REPO"
  policy_repo=$(<"${files[3]}")
  [[ $policy_repo =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$ && ${policy_repo#*/} != . && ${policy_repo#*/} != .. ]] &&
    { cmp -s "${files[3]}" <(printf '%s' "$policy_repo") || cmp -s "${files[3]}" <(printf '%s\n' "$policy_repo"); } ||
    die "SHIPYARD_REVIEW_POLICY_REPO must be a single owner/name repository slug line"
fi
broker_url=''
if [[ -n ${files[4]} ]]; then
  [[ -f ${files[4]} && -s ${files[4]} && -r ${files[4]} ]] || die "expected a readable, nonempty file for SHIPYARD_REVIEW_BROKER_URL"
  broker_url=$(<"${files[4]}")
  broker_url_ok "$broker_url" &&
    { cmp -s "${files[4]}" <(printf '%s' "$broker_url") || cmp -s "${files[4]}" <(printf '%s\n' "$broker_url"); } ||
    die "SHIPYARD_REVIEW_BROKER_URL must be a single http(s)://host[:port] line"
fi
script_dir=$(cd "$(dirname "$0")" && pwd)
api() { gh api --hostname github.com "$@"; }

origin=$(git -C "$path_dir" remote get-url origin) || die "cannot resolve checkout origin"
case $origin in
  https://github.com/*) origin=${origin#https://github.com/} ;;
  git@github.com:*) origin=${origin#git@github.com:} ;;
  ssh://git@github.com/*) origin=${origin#ssh://git@github.com/} ;;
  *) die "origin must be a github.com repository" ;;
esac
shopt -s nocasematch
[[ ${origin%.git} == "$repo" ]] || die "checkout origin differs from --repo"
viewer=$(api user --jq .login)
metadata=$(api "repos/$repo")
jq -e --arg repo "$repo" --arg viewer "$viewer" '
  (.full_name | ascii_downcase) == ($repo | ascii_downcase) and
  (.owner.login | ascii_downcase) == ($viewer | ascii_downcase) and
  .private == true and (.default_branch | type == "string" and test("^[A-Za-z0-9._/-]+$")) and .permissions.admin == true
' <<< "$metadata" >/dev/null || die "expected the owner login and admin access to the named private repository"
repo=$(jq -r .full_name <<< "$metadata")
# pr-review runs on pull_request_target, so its job ref is the PR base: only the default branch may use review.
branch=$(jq -r .default_branch <<< "$metadata")
shopt -u nocasematch

# The review groups live in the required policy repository. A variable already set wins over the input file,
# as for every other name. One successful response gives both the stored value and the names that exist; only an
# environment that does not exist yet has none, and any other lookup failure stops setup.
env_api="repos/$repo/environments/review"
existing=$(api --paginate "repos/$repo/environments" --jq '.environments[] | select((.name | ascii_downcase) == "review") | .name')
variables_json='[]'
if [[ -n $existing ]]; then
  variables_json=$(gh variable list -R "github.com/$repo" --env review --json name,value) ||
    die "cannot list the review environment variables"
fi
# A stored value is checked exactly as returned (jq's \A and \z, not the shell's trimming) and never replaced by the file.
if jq -e 'any(.[]; .name == "SHIPYARD_REVIEW_POLICY_REPO")' <<< "$variables_json" >/dev/null; then
  jq -e '.[] | select(.name == "SHIPYARD_REVIEW_POLICY_REPO") | .value |
    (type == "string") and test("\\A[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+\\z") and (split("/")[1] | . != "." and . != "..")' \
    <<< "$variables_json" >/dev/null || die "stored SHIPYARD_REVIEW_POLICY_REPO is not a single owner/name slug; correct the variable and rerun"
  policy_repo=$(jq -r '.[] | select(.name == "SHIPYARD_REVIEW_POLICY_REPO") | .value' <<< "$variables_json")
fi
[[ $policy_repo =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$ && ${policy_repo#*/} != . && ${policy_repo#*/} != .. ]] ||
  die "SHIPYARD_REVIEW_POLICY_REPO is required: pass --input SHIPYARD_REVIEW_POLICY_REPO FILE with the private owner/name policy repository"
# The broker URL is handled the same way: the stored value is checked as returned and wins over the input file.
if jq -e 'any(.[]; .name == "SHIPYARD_REVIEW_BROKER_URL")' <<< "$variables_json" >/dev/null; then
  jq -e '.[] | select(.name == "SHIPYARD_REVIEW_BROKER_URL") | .value |
    (type == "string") and test("\\Ahttps?://([A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?|\\[[0-9A-Fa-f:]+\\])(:[1-9][0-9]{0,4})?\\z")' \
    <<< "$variables_json" >/dev/null || die "stored SHIPYARD_REVIEW_BROKER_URL is not a single http(s)://host[:port] value; correct the variable and rerun"
  broker_url=$(jq -r '.[] | select(.name == "SHIPYARD_REVIEW_BROKER_URL") | .value' <<< "$variables_json")
  broker_url_ok "$broker_url" || die "stored SHIPYARD_REVIEW_BROKER_URL has a port outside 1-65535; correct the variable and rerun"
fi
broker_url_ok "$broker_url" ||
  die "SHIPYARD_REVIEW_BROKER_URL is required: pass --input SHIPYARD_REVIEW_BROKER_URL FILE with the review broker's http(s)://host[:port]"
# The action reads the policy through an installation token, which needs the exact private repository.
policy_meta=$(api "repos/$policy_repo")
jq -e --arg slug "$policy_repo" '(.full_name | ascii_downcase) == ($slug | ascii_downcase) and .private == true' \
  <<< "$policy_meta" >/dev/null || die "$policy_repo must be an existing private repository (SHIPYARD_REVIEW_POLICY_REPO)"
# Read the group directory at the policy repository's default-branch head in one request, without using
# the consumer checkout or treating an optional CI context alias as membership.
pin=$(api "repos/$policy_repo/commits/HEAD" --jq .sha)
[[ $pin =~ ^[0-9a-f]{40}$ ]] || die "cannot confirm the head of $policy_repo"
groups=$(api graphql -f expression="$pin:review-groups" -f owner="${policy_repo%%/*}" -f name="${policy_repo#*/}" -f query='
  query($expression:String!, $owner:String!, $name:String!) { repository(owner:$owner, name:$name) {
    object(expression:$expression) { ... on Tree { entries { name mode object { ... on Blob { text isTruncated } } } } }
  } }')
peers_json=$(jq -ce '
  select(.errors == null) | .data.repository.object.entries | select(type == "array" and length > 0) |
  map(if ((.mode == 33188 or .mode == 33261) and (.name | test("\\.ya?ml$")) and
          (.object.isTruncated == false) and (.object.text | type == "string"))
      then .object.text else error("invalid group file") end)
' <<< "$groups" | ruby "$script_dir/review-group-peers.rb" "$repo" 2>/dev/null) || die "cannot verify review groups at $pin"
peers=$(jq -r '.[]' <<< "$peers_json")
if [[ -n $peers ]]; then
  printf 'Review peers at %s:\n%s\n' "$pin" "$peers"
  echo "Verify private source and linked PR reads from the consumer review job after enrollment."
elif [[ $require_group == 1 ]]; then
  die "$repo has no registered review peer at $pin"
else
  echo "No registered review peers at $pin."
fi

if [[ $enroll_broker == 1 ]]; then
  id=$(jq -er '.id | select(type == "number" and . > 0 and . <= 9007199254740991 and floor == .)' <<< "$metadata") ||
    die "cannot confirm GitHub repository ID"
  [[ $id =~ ^[1-9][0-9]*$ ]] || die "invalid GitHub repository ID"
  # Only the checked slug and numeric ID enter the remote shell. Keep the returned credential
  # in this shell until the issuer and all private peers have accepted it.
  identity=$(ssh -T -o BatchMode=yes "$SHIPYARD_REVIEW_HOST" "shipyard-ci/broker/scripts/review-broker.sh source-identity $repo $id") ||
    die "could not derive an identity on $SHIPYARD_REVIEW_HOST"
  peer_args=()
  if [[ -n $peers ]]; then
    while IFS= read -r peer; do peer_args+=("$peer"); done <<< "$peers"
  fi
  printf '%s\n' "$identity" | SHIPYARD_REVIEW_POLICY_REPO=$policy_repo SHIPYARD_REVIEW_BROKER_URL=$broker_url node "$script_dir/check-review-source.cjs" "$repo" "$id" ${peer_args[@]+"${peer_args[@]}"}
fi

if [[ -z $existing ]]; then
  [[ $check == 0 ]] || die "$repo has no review environment"
  api -X PUT "$env_api" -F 'deployment_branch_policy[protected_branches]=false' \
    -F 'deployment_branch_policy[custom_branch_policies]=true' --silent
  # Another setup may have just added the same rule. For a conflict/validation response,
  # the subsequent GETs decide whether the complete effective policy is safe.
  if ! status=$(api --include -X POST "$env_api/deployment-branch-policies" -f name="$branch" -f type=branch \
      2>/dev/null | awk 'NR == 1 {print $2}'); then
    [[ $status == 409 || $status == 422 ]] || die "could not add the $branch branch rule. In Settings → Environments → review, select only branch $branch and rerun."
  fi
elif [[ $existing != review ]]; then
  die "expected the environment name review"
fi
environment=$(api "$env_api")
jq -e '.name == "review" and .deployment_branch_policy == {protected_branches:false,custom_branch_policies:true}' \
  <<< "$environment" >/dev/null || die "review must restrict deployments to selected branches"
policies=$(api --paginate --slurp "$env_api/deployment-branch-policies")
jq -e --arg branch "$branch" '[.[].branch_policies[] | {name,type}] == [{name:$branch,type:"branch"}]' \
  <<< "$policies" >/dev/null || die "review must allow only the branch $branch. In Settings → Environments → review, select only branch $branch and rerun."

# List just names and confirm both API grants before opening any input file.
secrets=$(gh secret list -R "github.com/$repo" --env review --json name --jq '.[].name')
variables=$(jq -r '.[].name' <<< "$variables_json")
missing=0 policy_note=''
for i in "${!names[@]}"; do
  name=${names[i]}
  if [[ $name == SHIPYARD_REVIEW_BROKER_TOKEN && $enroll_broker == 1 ]]; then continue; fi
  existing=$secrets
  ! is_variable "$name" || existing=$variables
  if grep -Fxq "$name" <<< "$existing"; then
    files[i]=''
    [[ $name != SHIPYARD_REVIEW_POLICY_REPO ]] || policy_note=" and $name"
  elif [[ -z ${files[i]} ]]; then
    echo "Missing $name" >&2
    missing=1
  elif [[ ! -f ${files[i]} || ! -s ${files[i]} || ! -r ${files[i]} ]]; then
    die "expected a readable, nonempty file for $name"
  elif [[ $name == SHIPYARD_REVIEW_POLICY_REPO ]]; then
    policy_note=" and $name"
  fi
done
if [[ $enroll_broker == 1 && $missing != 0 ]]; then exit 1; fi
for i in "${!names[@]}"; do
  [[ -n ${files[i]} ]] || continue
  name=${names[i]}
  kind=secret
  ! is_variable "$name" || kind=variable
  if [[ $name == SHIPYARD_REVIEW_BROKER_URL ]]; then
    gh variable set "$name" -R "github.com/$repo" --env review --body "$broker_url" >/dev/null 2>&1 || die "could not set $name"
    echo "Set $name"
    continue
  fi
  if [[ $name == SHIPYARD_REVIEW_POLICY_REPO ]]; then
    # Send the validated slug, not the file; it is public repository metadata, not a credential.
    gh variable set "$name" -R "github.com/$repo" --env review --body "$policy_repo" >/dev/null 2>&1 || die "could not set $name"
    echo "Set $name"
    continue
  fi
  # gh reads stdin directly, including multiline PEMs. Never expose the input to logs or argv.
  gh "$kind" set "$name" -R "github.com/$repo" --env review < "${files[i]}" >/dev/null 2>&1 || die "could not set $name"
  echo "Set $name"
done
if [[ $enroll_broker == 1 ]]; then
  printf '%s\n' "$identity" | gh secret set SHIPYARD_REVIEW_BROKER_TOKEN -R "github.com/$repo" --env review >/dev/null 2>&1 ||
    die "could not set SHIPYARD_REVIEW_BROKER_TOKEN"
  unset identity
  echo "Enrolled $repo. Verify a substantive consumer review before rolling out other callers."
fi
[[ $missing == 0 ]] || exit 1
echo "Verified $repo review environment: $branch branch only, all required review environment names present$policy_note."

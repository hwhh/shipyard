#!/usr/bin/env bash
set -euo pipefail

rg() { grep "$@"; }

workflow="${1:-.github/workflows/pr-ci.yml}"

extract_run_step() {
  local step_name="$1"
  awk -v target="      - name: $step_name" '
    $0 == target { in_step = 1; next }
    in_step && /^      - name:/ { exit }
    in_step && $0 == "        run: |" { in_run = 1; next }
    in_run && $0 !~ /^          / && $0 !~ /^[[:space:]]*$/ { exit }
    in_run {
      sub(/^          /, "")
      print
    }
  ' "$workflow"
}

resolve_step="$(extract_run_step "Resolve cross-repo dependency")"
revision_step="$(extract_run_step "Read pinned context revision")"
order_step="$(extract_run_step "Validate cross-repo dependency order")"
pin_step="$(extract_run_step "Reject floating Swift dependency pins")"
clone_step="$(extract_run_step "Check out cross-repo contract context")"

test -n "$resolve_step"
test -n "$revision_step"
test -n "$order_step"
test -n "$pin_step"
test -n "$clone_step"
rg -F -- 'cross_repo_contract_command:' "$workflow" >/dev/null
rg -F -- 'context_revision_command:' "$workflow" >/dev/null
rg -F -- 'reject_floating_dependency_pins:' "$workflow" >/dev/null
if rg -E 'CONTEXT_REPO_TOKEN|DEP_REPO_TOKEN' "$workflow" >/dev/null; then
  echo "shared builds still reference legacy peer credentials" >&2
  exit 1
fi
ruby -ryaml -e '
  jobs = YAML.safe_load(STDIN.read).fetch("jobs")
  resolver = jobs.fetch("dependency-context").fetch("steps").find { |step| step["id"] == "resolve" }
  abort "native lookup must use the caller token" unless resolver.fetch("env").fetch("GH_TOKEN") == "${{ github.token }}"
  gate = jobs.fetch("gate").fetch("steps").find { |step| step["name"] == "Run project gate" }
  abort "package credential is missing" unless gate.fetch("env").fetch("NODE_AUTH_TOKEN") == "${{ secrets.NODE_AUTH_TOKEN }}"
' < "$workflow"

scratch="$(mktemp -d "${TMPDIR:-/tmp}/shipyard-dependency-test.XXXXXX")"
trap 'rm -rf -- "$scratch"' EXIT

gh() {
  [ "$GH_TOKEN" = native ] || return 1
  case "$*" in
    *repos/test/repo/pulls/7*)
      printf '%s\n' "${GH_CURRENT_STATE:-open}"
      ;;
    *repos/public/project/pulls/13*)
      printf '%s\n' '{"head":{"sha":"1111111111111111111111111111111111111111"},"merged_at":null}'
      ;;
    *repos/public/project/commits/main*)
      printf '%s\n' '{"sha":"2222222222222222222222222222222222222222"}'
      ;;
    *repos/public/project/commits/5555555555555555555555555555555555555555*)
      printf '%s\n' '{"sha":"5555555555555555555555555555555555555555"}'
      ;;
    *repos/public/project*)
      printf '%s\n' '{"default_branch":"main"}'
      ;;
    *repos/test/repo/pulls/20*)
      printf '%s\n' '{"head":{"sha":"4444444444444444444444444444444444444444"},"merged_at":null}'
      ;;
    *) return 1 ;;
  esac
}
export -f gh
export CURRENT_REPO=test/repo
export CURRENT_PR=7
export GH_TOKEN=native
export GH_CURRENT_STATE=open

revision_output="$scratch/revision.out"
PR_BODY='' CONTEXT_REVISION_COMMAND='printf "%s\n" 5555555555555555555555555555555555555555' \
  GITHUB_OUTPUT="$revision_output" bash -euo pipefail -c "$revision_step"
rg -Fx -- 'sha=5555555555555555555555555555555555555555' "$revision_output" >/dev/null

if PR_BODY='' CONTEXT_REVISION_COMMAND='printf "%s\n" not-a-commit' \
  GITHUB_OUTPUT="$revision_output" bash -euo pipefail -c "$revision_step"; then
  echo "an invalid pinned context revision was accepted" >&2
  exit 1
fi

: > "$revision_output"
PR_BODY='Depends-On: public/project#13' CONTEXT_REVISION_COMMAND='exit 99' \
  GITHUB_OUTPUT="$revision_output" bash -euo pipefail -c "$revision_step"
rg -Fx -- 'sha=' "$revision_output" >/dev/null

output_file="$scratch/resolved.out"
PR_BODY='Depends-On: public/project#13' CONTEXT_REPO='' GITHUB_OUTPUT="$output_file" bash -euo pipefail -c "$resolve_step"
rg -F -- 'source=depends-on' "$output_file" >/dev/null
rg -F -- 'is_open=true' "$output_file" >/dev/null
rg -F -- 'repo=public/project' "$output_file" >/dev/null
rg -F -- 'number=13' "$output_file" >/dev/null
rg -F -- 'sha=1111111111111111111111111111111111111111' "$output_file" >/dev/null
rg -F -- 'merged=false' "$output_file" >/dev/null

: > "$output_file"
PR_BODY='Depends-On: test/repo#20' CONTEXT_REPO='' \
  GITHUB_OUTPUT="$output_file" bash -euo pipefail -c "$resolve_step"
rg -F -- 'repo=test/repo' "$output_file" >/dev/null
rg -F -- 'number=20' "$output_file" >/dev/null
rg -F -- 'sha=4444444444444444444444444444444444444444' "$output_file" >/dev/null
rg -F -- 'error=' "$output_file" >/dev/null

: > "$output_file"
PR_BODY=$'Depends-On: public/project#13\nDepends-On: public/project#14' CONTEXT_REPO='' GITHUB_OUTPUT="$output_file" \
  bash -euo pipefail -c "$resolve_step"
rg -F -- 'error=multiple Depends-On lines; declare exactly one dependency' "$output_file" >/dev/null

: > "$output_file"
PR_BODY='Depends-On:' CONTEXT_REPO='' GITHUB_OUTPUT="$output_file" bash -euo pipefail -c "$resolve_step"
rg -F -- 'error=invalid Depends-On value; expected owner/repo#123' "$output_file" >/dev/null

: > "$output_file"
export GH_CURRENT_STATE=closed
PR_BODY='Depends-On: public/project#13' CONTEXT_REPO='' GITHUB_OUTPUT="$output_file" \
  bash -euo pipefail -c "$resolve_step"
rg -F -- 'is_open=false' "$output_file" >/dev/null
if rg -F -- 'source=depends-on' "$output_file" >/dev/null; then
  echo "a closed PR still resolved cross-repo work" >&2
  exit 1
fi
export GH_CURRENT_STATE=open

if DEPENDENCY_SOURCE=depends-on DEPENDENCY_ERROR='' DEPENDENCY_REPO=public/project DEPENDENCY_PR=13 DEPENDENCY_MERGED=false \
  bash -euo pipefail -c "$order_step"; then
  echo "an unmerged dependency passed the merge-order gate" >&2
  exit 1
fi
DEPENDENCY_SOURCE=depends-on DEPENDENCY_ERROR='' DEPENDENCY_REPO=public/project DEPENDENCY_PR=13 DEPENDENCY_MERGED=true \
  bash -euo pipefail -c "$order_step"

# Exercise contract fetches and SHA checks with a real pull ref and a distinct default HEAD.
upstream="$scratch/upstream"
git init -q "$upstream"
git -C "$upstream" -c user.name=fixture -c user.email=fixture@example.com commit --allow-empty -qm dependency
pull_sha=$(git -C "$upstream" rev-parse HEAD)
git -C "$upstream" update-ref refs/pull/13/head "$pull_sha"
git -C "$upstream" -c user.name=fixture -c user.email=fixture@example.com commit --allow-empty -qm default
default_sha=$(git -C "$upstream" rev-parse HEAD)
git clone -q "file://$upstream" "$scratch/current"
git config --file "$scratch/host.gitconfig" "url.file://$upstream.insteadOf" https://github.com/private/peer.git

contract_checkout() (
  cd "$scratch/current"
  export DEPENDENCY_SOURCE="$1" DEPENDENCY_REPO="$2" DEPENDENCY_SHA="$3" DEPENDENCY_ERROR='' DEPENDENCY_PR=''
  [ "$DEPENDENCY_SOURCE" != depends-on ] || DEPENDENCY_PR=13
  export RUNNER_TEMP="$scratch" GITHUB_REPOSITORY=test/repo GITHUB_ENV="$scratch/contract.env" GITHUB_TOKEN=fixture-token
  # The host config can read the private fixture. The anonymous fetch must ignore it.
  export GIT_CONFIG_GLOBAL="$scratch/host.gitconfig"
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$upstream.insteadOf"
  export GIT_CONFIG_VALUE_0=https://github.com/public/project.git GIT_ALLOW_PROTOCOL=file
  : > "$GITHUB_ENV"
  bash -euo pipefail -c "$clone_step"
)
check_contract() {
  contract_checkout "$@"
  local directory
  directory=$(sed -n 's/^DEPENDENCY_DIR=//p' "$scratch/contract.env")
  test "$(git -C "$directory" rev-parse HEAD)" = "$3"
}
check_contract depends-on public/project "$pull_sha"
check_contract context-revision public/project "$default_sha"
check_contract depends-on TEST/Repo "$pull_sha"
# The same-repo fetch takes the job token for that command only; nothing lands in git config.
if git -C "$scratch/current" config --get-regexp 'extraheader'; then
  echo "the same-repo fetch persisted its token in git config" >&2
  exit 1
fi
if contract_checkout depends-on public/project "$default_sha" || contract_checkout context-repo private/peer "$default_sha"; then
  echo "unavailable or moved contract source was accepted" >&2
  exit 1
fi

mkdir -p "$scratch/floating"
printf '%s\n' 'dependencies: [.package(url: "x", .branch("feature"))]' > "$scratch/floating/Package.swift"
if (cd "$scratch/floating" && bash -euo pipefail -c "$pin_step"); then
  echo "a floating Swift branch dependency passed the pin gate" >&2
  exit 1
fi
printf '%s\n' 'dependencies: [.package(url: "x", from: "1.2.3")]' > "$scratch/floating/Package.swift"
(cd "$scratch/floating" && bash -euo pipefail -c "$pin_step")
rm "$scratch/floating/Package.swift"
printf '%s\n' 'packages:' '  GolfKit:' '    branch: feature' > "$scratch/floating/project.yml"
if (cd "$scratch/floating" && bash -euo pipefail -c "$pin_step"); then
  echo "an XcodeGen branch dependency passed the pin gate" >&2
  exit 1
fi
printf '%s\n' 'branch: documentation-only' > "$scratch/floating/project.yml"
(cd "$scratch/floating" && bash -euo pipefail -c "$pin_step")

: > "$output_file"
PR_BODY='' CONTEXT_REPO=public/project GITHUB_OUTPUT="$output_file" bash -euo pipefail -c "$resolve_step"
rg -F -- 'source=context-repo' "$output_file" >/dev/null
rg -F -- 'sha=2222222222222222222222222222222222222222' "$output_file" >/dev/null

: > "$output_file"
PR_BODY='' CONTEXT_REPO=public/project \
  CONTEXT_REVISION=5555555555555555555555555555555555555555 \
  GITHUB_OUTPUT="$output_file" bash -euo pipefail -c "$resolve_step"
rg -F -- 'source=context-revision' "$output_file" >/dev/null
rg -F -- 'sha=5555555555555555555555555555555555555555' "$output_file" >/dev/null

: > "$output_file"
PR_BODY='' CONTEXT_REPO='' \
  CONTEXT_REVISION=5555555555555555555555555555555555555555 \
  GITHUB_OUTPUT="$output_file" bash -euo pipefail -c "$resolve_step"
rg -F -- 'source=context-revision' "$output_file" >/dev/null
rg -F -- 'error=context_revision_command requires context_repo' "$output_file" >/dev/null

if DEPENDENCY_SOURCE=context-revision DEPENDENCY_ERROR='could not resolve pinned context' \
  DEPENDENCY_REPO=public/project DEPENDENCY_PR='' DEPENDENCY_MERGED=false \
  bash -euo pipefail -c "$order_step"; then
  echo "an unresolved pinned context revision passed the invariant gate" >&2
  exit 1
fi

: > "$output_file"
template_body="$(< templates/pull_request_template.md)"
PR_BODY="$template_body" CONTEXT_REPO='' GITHUB_OUTPUT="$output_file" bash -euo pipefail -c "$resolve_step"
rg -Fx -- 'source=' "$output_file" >/dev/null
rg -Fx -- 'is_open=true' "$output_file" >/dev/null
rg -Fx -- 'error=' "$output_file" >/dev/null

# Missing optional context may warn. A declared dependency must be verifiable.
: > "$output_file"
PR_BODY='' CONTEXT_REPO=private/peer GITHUB_OUTPUT="$output_file" bash -euo pipefail -c "$resolve_step"
error=$(sed -n 's/^error=//p' "$output_file")
test -n "$error"
DEPENDENCY_SOURCE=context-repo DEPENDENCY_ERROR="$error" bash -euo pipefail -c "$order_step"
: > "$output_file"
PR_BODY='Depends-On: private/peer#13' CONTEXT_REPO='' GITHUB_OUTPUT="$output_file" bash -euo pipefail -c "$resolve_step"
error=$(sed -n 's/^error=//p' "$output_file")
test -n "$error"
if DEPENDENCY_SOURCE=depends-on DEPENDENCY_ERROR="$error" DEPENDENCY_MERGED=true bash -euo pipefail -c "$order_step"; then
  echo "an inaccessible explicit dependency passed the invariant" >&2
  exit 1
fi

# Enrolled callers always pass the complete sibling job, even if its outputs are empty.
prepared_step="$(extract_run_step "Validate prepared dependency")"
test -n "$prepared_step"
export GITHUB_SHA=7777777777777777777777777777777777777777
export GITHUB_REPOSITORY=hwhh/app-49 EXPECTED_REPO=hwhh/app-50 REQUIRE_CHECKOUT=false
export GH_CURRENT_STATE=open
merge_order_sha=3333333333333333333333333333333333333333
mkdir "$scratch/bin"
cat > "$scratch/bin/gh" <<'GH'
#!/usr/bin/env bash
set -eu
[ "$1 $2 $3 $4" = "api repos/$GITHUB_REPOSITORY/pulls/$CURRENT_PR --jq .state" ]
echo "$GH_CURRENT_STATE"
GH
chmod +x "$scratch/bin/gh"
export PATH="$scratch/bin:$PATH" GITHUB_OUTPUT="$scratch/prepared.out"
open_result=$(jq -nc --arg caller "$GITHUB_SHA" --arg sha "$merge_order_sha" --arg repo "$EXPECTED_REPO" \
  '{is_open:true,caller_sha:$caller,source:"depends-on",repo:$repo,number:"13",sha:$sha,merged:true}')
checkout_sha=5555555555555555555555555555555555555555
digest=ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff
with_checkout=$(jq -c --arg sha "$checkout_sha" '. + {checkout_repo:.repo, checkout_sha:$sha, ref:"refs/tags/v0.3.0", tag:"v0.3.0"}' <<< "$open_result")

prepare() {
  local job_result="$1" metadata="$2" artifact_id="${3:-}" payload_sha256="${4:-}" envelope
  envelope=$(jq -nc --arg status "$job_result" --arg result "$metadata" --arg id "$artifact_id" --arg digest "$payload_sha256" \
    '{result:$status,outputs:{result:$result,artifact_id:$id,payload_sha256:$digest}}')
  : > "$GITHUB_OUTPUT"
  PREPARED_CONTEXT="$envelope" python3 -I -c "$prepared_step"
}
reject_prepared() {
  if "$@" > "$scratch/rejection.log" 2>&1; then
    echo "Expected the required dependency-context check to fail" >&2
    exit 1
  fi
  test ! -s "$GITHUB_OUTPUT"
}

for status in skipped failure cancelled; do reject_prepared prepare "$status" ''; done
reject_prepared prepare success 'not-json'
# A queued result must agree with the native live PR state before releasing source.
GH_CURRENT_STATE=open reject_prepared prepare success '{"is_open":false}'
GH_CURRENT_STATE=closed prepare success '{"is_open":false}'
test "$(cat "$GITHUB_OUTPUT")" = 'is_open=false'
GH_CURRENT_STATE=closed prepare success "$with_checkout" 12 "$digest"
test "$(cat "$GITHUB_OUTPUT")" = 'is_open=false'
GH_CURRENT_STATE=unknown reject_prepared prepare success "$open_result"
GH_CURRENT_STATE=closed reject_prepared prepare failure "$open_result"
reject_prepared prepare success "$(jq -c '.repo="hwhh/lattice"' <<< "$open_result")"
reject_prepared prepare success "$(jq -c '.caller_sha=.sha' <<< "$open_result")"
REQUIRE_CHECKOUT=true reject_prepared prepare success "$open_result"
# A caller requesting private context must receive either metadata or a checkout.
empty_metadata=$(jq -c '. + {source:"",repo:"",number:"",sha:"",merged:false}' <<< "$open_result")
reject_prepared prepare success "$empty_metadata"
# app-40 consumes the pinned checkout directly in its release image job.
checkout_only=$(jq -c --argjson metadata "$empty_metadata" '. + $metadata' <<< "$with_checkout")
prepare success "$checkout_only" 12 "$digest"
rg -Fx -- "checkout_sha=$checkout_sha" "$GITHUB_OUTPUT" >/dev/null
reject_prepared prepare success "$with_checkout" '' "$digest"
reject_prepared prepare success "$with_checkout" '12,13' "$digest"
reject_prepared prepare success "$with_checkout" 12 'bad-digest'
reject_prepared prepare success "$(jq -c '.checkout_sha="main"' <<< "$with_checkout")" 12 "$digest"

# A same-repository Depends-On remains valid with the native caller identity.
prepare success "$(jq -c --arg repo "$GITHUB_REPOSITORY" '.repo=$repo' <<< "$open_result")"
rg -Fx -- "repo=$GITHUB_REPOSITORY" "$GITHUB_OUTPUT" >/dev/null
# The merge-order SHA and the lock checkout SHA have different consumers.
REQUIRE_CHECKOUT=true prepare success "$with_checkout" 12 "$digest"
rg -Fx -- "is_open=true" "$GITHUB_OUTPUT" >/dev/null
rg -Fx -- "sha=$merge_order_sha" "$GITHUB_OUTPUT" >/dev/null
rg -Fx -- "checkout_sha=$checkout_sha" "$GITHUB_OUTPUT" >/dev/null
rg -Fx -- "artifact_id=12" "$GITHUB_OUTPUT" >/dev/null
rg -Fx -- "payload_sha256=$digest" "$GITHUB_OUTPUT" >/dev/null
rg -Fx -- "tag=v0.3.0" "$GITHUB_OUTPUT" >/dev/null

#!/usr/bin/env bash
# Static shape of the base-branch reviewer: the properties its security argument rests on.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORKFLOW="${WORKFLOW_FILE:-$ROOT/.github/workflows/pr-review.yml}"
TEMPLATE="$ROOT/templates/consumer-review.yml"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
failed=0

# check NAME CONDITION...: the condition is a command that must succeed
check() {
  local name="$1"
  shift
  if "$@" > /dev/null 2>&1; then
    echo "PASS: $name"
  else
    echo "FAIL: $name"
    failed=1
  fi
}
contains() { grep -qF -- "$2" "$1"; }
contains_line() { grep -qxF -- "$2" "$1"; }
# No pipe: with pipefail, grep -q closing the pipe early would turn a match into a pass.
lacks() { local code; code="$(grep -vE '^[[:space:]]*#' "$1")"; ! grep -qE -- "$2" <<< "$code"; }

# --- the reusable workflow ---------------------------------------------------------------------
job="$TMP/job"
awk '/^  claude-review:$/ { in_job = 1; next } in_job && /^  [^ ]/ { exit } in_job' "$WORKFLOW" > "$job"
mkdir "$TMP/steps"
awk -v dir="$TMP/steps" '/^    steps:$/ { in_steps = 1; next } in_steps && /^      - / { n++ } in_steps && n { print > (dir "/" sprintf("%02d", n)) }' "$job"
step_file() { grep -lF -- "$1" "$TMP"/steps/* | head -n 1; }
step_id() { grep -lxF -- "        id: $1" "$TMP"/steps/* | head -n 1; }
step_named() { grep -lxF -- "      - name: $1" "$TMP"/steps/* | head -n 1; }
step_index() { basename "$(step_file "$1")"; }
run_lines() {
  awk '
    /^[[:space:]]*(- )?run:[[:space:]]*[|>][-+]?[[:space:]]*$/ { match($0, /^[[:space:]]*/); indent = RLENGTH; in_run = 1; next }
    /^[[:space:]]*(- )?run:[[:space:]]*[^|>[:space:]]/ { print; next }
    in_run { match($0, /^[[:space:]]*/); if ($0 !~ /^[[:space:]]*$/ && RLENGTH <= indent) in_run = 0; else { print; next } }
  ' "$@"
}
env_keys() { awk '/^        env:$/ { in_env = 1; next } in_env && /^          [A-Z_]+:/ { sub(/:.*/, ""); sub(/^ +/, ""); print; next } in_env { exit }' "$1" | paste -sd' ' -; }
triggers() { awk '/^on:/ { in_on = 1; next } in_on && /^[^ ]/ { exit } in_on' "$1"; }
top_level_keys() { awk -v parent="$2" '$0 == parent ":" { in_block = 1; next } in_block && /^[^ ]/ { exit } in_block && /^  [A-Za-z_-]+:/ { sub(/:.*/, ""); sub(/^  /, ""); print }' "$1"; }

check "the workflow is callable and has no other trigger" test "$(triggers "$WORKFLOW" | grep -E '^  [a-z_]+:')" = "  workflow_call:"
check "one job, claude-review (check name ci / claude-review)" test "$(top_level_keys "$WORKFLOW" jobs)" = claude-review
check "no job-level if (a skipped job reports success)" lacks "$job" '^    if:'
check "no job-level needs" lacks "$job" '^    needs:'
check "environment: review" contains_line "$job" "    environment: review"
check "fresh-lane runner hard-coded" contains_line "$job" "    runs-on: [self-hosted, ci-fresh]"
check "no other runner, no runner input" test "$(grep -vE '^[[:space:]]*#' "$WORKFLOW" | grep -cE 'runs-on|runs_on|self-hosted|fromJSON')" -eq 1
check "per-PR concurrency group" contains "$job" 'group: claude-review-${{ github.event.pull_request.number }}'
job_minutes=$(sed -n 's/^    timeout-minutes: \([0-9][0-9]*\)$/\1/p' "$job")
check "review job timeout" test "$job_minutes" = 96
check "the reviewer has exactly Actions read and the existing permissions" test "$(sed -n '/^    permissions:/,/^    env:/p' "$job" | sed '1d;$d' | paste -sd, -)" = \
  "      actions: read,      contents: read,      pull-requests: write,      issues: write"
check "no id-token permission" lacks "$WORKFLOW" 'id-token'
check "no actor guard that would skip the job" lacks "$WORKFLOW" 'github\.actor|claude\[bot\]'

check "the event guard is the first step" test "$(step_index 'EVENT_NAME: ${{ github.event_name }}')" = 01
check "the event guard fails unless pull_request_target" grep -qF '[ "$EVENT_NAME" != pull_request_target ]' "$TMP/steps/01"

checkout="$(step_file 'uses: actions/checkout@')"
check "exactly two checkouts (the base branch, the invoked Shipyard revision), both pinned by SHA" test "$(cat "$TMP"/steps/* | grep -c 'uses: actions/checkout@[0-9a-f]\{40\} ')" -eq 2 -a "$(cat "$TMP"/steps/* | grep -c 'uses: actions/checkout')" -eq 2
check "checkout takes neither ref nor repository (the base branch)" test "$(cat "$checkout")" = "$(printf '%s\n%s' \
  '      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1' '        with: { fetch-depth: 0 }')"
check "the guard precedes the checkout" test "$(basename "$checkout")" = 02

fetch="$(step_named 'Fetch the PR head as data')"
check "the PR is fetched with fsck" contains "$fetch" 'git -c transfer.fsckObjects=true fetch --no-tags origin "+refs/pull/$PR_NUMBER/head:refs/pr-review/head"'
check "the fetched head is asserted against the event" contains "$fetch" '[ "$(git rev-parse refs/pr-review/head)" != "$HEAD_SHA" ]'
check "the data lands in RUNNER_TEMP/pr-data" contains "$fetch" 'data="$RUNNER_TEMP/pr-data"'
check "the PR is never checked out or archived" lacks "$WORKFLOW" 'git (checkout|switch|archive|worktree|merge|pull|apply)[[:space:]]'

check "no expression inside any run: script" test -z "$(run_lines "$WORKFLOW" | grep -F '${{')"

mint="$(step_named 'Mint a read-only Shipyard token')"
check "the policy token is minted by the Shipyard App step" test "$mint" = "$(step_id shipyard-token)" -a -n "$mint"
check "App token action pinned by SHA" grep -qE 'uses: actions/create-github-app-token@[0-9a-f]{40} # v' "$mint"
check "the pin-reader token is scoped to shipyard alone, contents read" test "$(grep -cxE '          (owner: hwhh|repositories: shipyard|permission-contents: read)' "$mint")" -eq 3
policy_step="$(step_named 'Name the review policy repository')"
check "the policy name is output only for a valid slug read through env" test "$(grep -cxF -e '          POLICY_REPO: ${{ vars.SHIPYARD_REVIEW_POLICY_REPO }}' -e '          if [[ "$POLICY_REPO" =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$ ]]; then' -e '            echo "owner=${POLICY_REPO%%/*}" >> "$GITHUB_OUTPUT"' -e '            echo "name=${POLICY_REPO#*/}" >> "$GITHUB_OUTPUT"' "$policy_step")" -eq 4
policy_name() { # run the step's script with $1 as the variable; print what it outputs
  local out="$TMP/policy-output"
  : > "$out"
  POLICY_REPO="$1" GITHUB_OUTPUT="$out" bash -c "$(run_lines "$policy_step")"
  cat "$out"
}
check "an unset policy variable names no repository, so a pin-only run still mints" test -z "$(policy_name '')"
check "a malformed policy slug names no repository" test -z "$(policy_name 'a/b c')$(policy_name 'a/../b')$(policy_name 'a/b/c')$(policy_name '-a/b')"
check "a valid policy slug names its repository" test "$(policy_name 'example-org/review-policy')" = $'owner=example-org\nname=review-policy'
policy_mint="$(step_id policy-token)"
check "the policy token is minted by its own pinned App step" grep -qE 'uses: actions/create-github-app-token@[0-9a-f]{40} # v' "$policy_mint"
check "the policy mint runs only for source preparation with a validated name" contains_line "$policy_mint" "        if: \${{ steps.scope.outputs.pin_only != 'true' && steps.policy.outputs.name != '' }}"
check "the policy token is scoped to the validated owner and name alone, contents read" test "$(grep -cxE '          (owner: \$\{\{ steps.policy.outputs.owner \}\}|repositories: \$\{\{ steps.policy.outputs.name \}\}|permission-contents: read)' "$policy_mint")" -eq 3
check "the policy mint has no continue-on-error" lacks "$policy_mint" 'continue-on-error'
check "the policy name is validated before the policy mint" test "$(step_index 'id: policy')" '<' "$(step_index 'id: policy-token')"
check "only the source step reads the policy token, so a pin-only run never depends on its mint" test "$(grep -c 'steps\.policy-token' "$WORKFLOW")" -eq 1 -a "$(grep -c 'steps\.policy-token' "$(step_id source)")" -eq 1
check "App client id and key come from the review environment names" test "$(grep -cE 'client-id: \$\{\{ vars.SHIPYARD_APP_CLIENT_ID \}\}|private-key: \$\{\{ secrets.SHIPYARD_APP_PRIVATE_KEY \}\}' "$mint")" -eq 2
check "the deprecated app-id input is not used" lacks "$mint" 'app-id'
check "no step installs a toolchain: the loader runs on the runner image's Ruby" lacks "$WORKFLOW" 'setup-ruby|setup-python|gem install|pip install|apt(-get)? install|bundle install'
check "the runner image's Ruby is the only interpreter the pin checks call" test "$(run_lines "$(step_id scope)" "$(step_id reach)" | grep -oE '(^|[[:space:];|])(ruby|python3?|node|yq)[[:space:]]' | wc -l | tr -d ' ')" -eq 2
check "a failed mint is reported by the pin check, not skipped" contains "$mint" "continue-on-error: true"

reach="$(step_named 'Verify Shipyard pins')"
check "pin check reads the minted token and the event commits" test "$(grep -cxF -e '          GH_TOKEN: ${{ steps.shipyard-token.outputs.token }}' -e '          BASE_SHA: ${{ github.event.pull_request.base.sha }}' -e '          HEAD_SHA: ${{ github.event.pull_request.head.sha }}' "$reach")" -eq 3
check "pin check runs before the review" test "$(step_index 'id: reach')" '<' "$(step_index 'id: size')"
check "pin check has no condition or continue-on-error" lacks "$reach" '^        (if|continue-on-error):'

scope="$(step_named 'Detect pin-only Shipyard bump')"
check "detector reads the event commits" test "$(grep -cxF -e '          BASE_SHA: ${{ github.event.pull_request.base.sha }}' -e '          HEAD_SHA: ${{ github.event.pull_request.head.sha }}' "$scope")" -eq 2

check "only a private same-repo PR can match native enrollment" contains_line "$scope" \
  "          PRIVATE_SAME_REPO_ID: \${{ github.event.repository.private && github.event.pull_request.head.repo.id == github.event.pull_request.base.repo.id && github.event.pull_request.base.repo.id || '' }}"
check "native matching uses the event head branch" contains_line "$scope" '          EVENT_HEAD_REF: ${{ github.event.pull_request.head.ref }}'

review="$(step_named 'Claude review')"
fallback="$(step_named 'Claude review (fallback)')"
check "action pinned to the SHA ai-skills uses" contains "$review" 'uses: anthropics/claude-code-action@1d6de8cb0c237e7c15e9e1bdf973826ebae490cc # v1.0.248'
image_action_rev=$(sed -n 's/^CLAUDE_ACTION_REV=//p' "$ROOT/scripts/ci-fresh-image.sh")
check "the image warms the pinned review action's dependencies" contains "$review" "uses: anthropics/claude-code-action@$image_action_rev #"
check "Claude uses the image's executable" contains_line "$review" '          path_to_claude_code_executable: /usr/local/bin/claude'
check "Bun uses the image's executable" contains_line "$review" '          path_to_bun_executable: /usr/local/bin/bun'
check "the job token, not the OIDC exchange" contains_line "$review" '          github_token: ${{ github.token }}'
check "Claude reviews when routed first" contains_line "$review" "        if: \${{ steps.scope.outputs.pin_only != 'true' && steps.route.outputs.first == 'claude' && steps.claude_auth.outcome == 'success' && steps.claude_auth.outputs.token != '' }}"
check "the Claude fallback runs only after Codex produced nothing" contains_line "$fallback" "        if: \${{ steps.scope.outputs.pin_only != 'true' && steps.route.outputs.first == 'codex' && steps.route.outputs.second == 'claude' && steps.codex.outputs.produced != 'true' && steps.claude_auth.outcome == 'success' && steps.claude_auth.outputs.token != '' }}"
check "both Claude actions receive only the broker setup token" contains_line "$review" '          claude_code_oauth_token: ${{ steps.claude_auth.outputs.token }}'
check "the legacy caller secret is optional and never consumed" test "$(sed -n '/^      CLAUDE_CODE_OAUTH_TOKEN:$/,+2p' "$WORKFLOW" | tail -n 1)" = '        required: false'
check "the legacy caller secret has no runtime reference" lacks "$WORKFLOW" 'secrets[.]CLAUDE_CODE_OAUTH_TOKEN'
check "provider failures reach the gate" contains "$review" "continue-on-error: true"
check "read-only tool allowlist" contains_line "$review" '            --tools Read,Grep,Glob'
check "the .git directory is unreadable" contains_line "$review" "            --disallowedTools 'Read(./.git/**)'"
check "a leased Codex login is unreadable to Claude" contains_line "$review" "            --disallowedTools 'Read(~/.codex/**)'"
check "the PR data is the only added directory besides the context" test "$(grep -cE -- '--add-dir ' "$review")" -eq 2
check "the PR data directory is added" contains_line "$review" '            --add-dir ${{ runner.temp }}/pr-data'
check "user settings only" contains_line "$review" '            --setting-sources user'
check "Claude loads only explicit MCP servers" contains_line "$review" '            --strict-mcp-config'
check "model and effort come from the router" contains_line "$review" '            --model ${{ steps.route.outputs.claude_model }} --effort ${{ steps.route.outputs.claude_effort }} --max-turns 200'
sed -n '/claude_args: |/,$p' "$review" | grep -E '^            --' | grep -v -e '--json-schema' > "$TMP/flags"
check "Claude approves only the source tool" test "$(grep -- '--allowedTools' "$TMP/flags")" = '            --allowedTools mcp__shipyard__source'
check "Claude loads the protected action's config" test "$(grep -- '--mcp-config' "$TMP/flags")" = '            --mcp-config "${{ runner.temp }}/review-context/mcp.json"'
check "Claude cannot read the private source store" contains_line "$review" "            --disallowedTools 'Read(/\${{ runner.temp }}/review-source/**)'"
check "Claude adds only the public source inventory and PR data" contains_line "$review" '            --add-dir ${{ runner.temp }}/review-context'
check "no extra native tools, shell or web access" lacks "$TMP/flags" '^            --(dangerously|permission-mode)|Bash|Web|Edit|Write'
check "the Claude schema requires both commits and the history" contains "$review" '"required":["summary","findings","sha","base_sha","history_id","dispositions"]'
check "the schema constrains the sha" contains "$review" '"sha":{"type":"string","pattern":"^[0-9a-f]{40}$"'
from_uses() { sed -n '/^        uses: /,$p' "$1"; }
check "the fallback is the same action with the same inputs" test "$(from_uses "$review")" = "$(from_uses "$fallback")" -a -n "$(from_uses "$review")"

prompt="$(step_named 'Write the review prompt')"
check "the prompt hands over both commits and the history ID" contains "$prompt" 'Head commit: %s\nBase commit: %s\nHistory ID: %s'
check "the head commit comes from the event" contains_line "$prompt" '          HEAD_SHA: ${{ github.event.pull_request.head.sha }}'
check "the prompt marks the PR data untrusted" contains "$prompt" 'untrusted data written by'
check "Claude reads the prompt step's text" contains_line "$review" '          prompt: ${{ steps.prompt.outputs.text }}'
# By design Claude reads the PR data as files; only the Codex prompt carries it inline, between random fences.
check "the prompt step gets only the caller prompt and SHAs" test "$(env_keys "$prompt")" = "REVIEW_PROMPT BASE_SHA HEAD_SHA"
claude_prompt="$(awk '$0 == "          prompt=\"$RUNNER_TEMP/review-prompt.md\"" { p = 1 } p { print } p && $0 == "          } > \"$prompt\"" { exit }' "$prompt")"
check "the Claude prompt is found" grep -qF 'Head commit: %s' <<< "$claude_prompt"
history_instruction='          Read `__RUNNER_TEMP__/pr-data/review-history.json` for the complete bounded history of'
check "the Claude prompt names its history file" grep -qxF "$history_instruction" <<< "$claude_prompt"
delta_instruction='          For a verified follow-up, read `__RUNNER_TEMP__/pr-data/follow-up.diff`. This file'
check "the Claude prompt names its follow-up diff" grep -qxF "$delta_instruction" <<< "$claude_prompt"
check "the Claude prompt inlines no PR data" lacks <(grep -vxF -e "$history_instruction" -e "$delta_instruction" <<< "$claude_prompt") '^[[:space:]]*(cat|head|tail|tee|dd)[[:space:]]|pr-data/|PR_BODY|PR_TITLE'
check "the Codex prompt's fence is random" contains_line "$prompt" '          fence="UNTRUSTED-PR-DATA-$(od -An -tx1 -N16 /dev/urandom | tr -d '"' \\n'"')"'
check "the Codex prompt states the publisher's limits" contains "$prompt" 'at most 25 findings, each with a unique fingerprint matching ^[a-z0-9][a-z0-9-]{2,79}$'
check "the output delimiter is random" contains_line "$prompt" '          delim="EOF_$(od -An -tx1 -N16 /dev/urandom | tr -d '"' \\n'"')"'
check "a prompt holding its output delimiter fails the step" contains_line "$prompt" '          if grep -qF -- "$delim" "$prompt"; then'

# Every step of the reviewer pipeline is skipped for a pin-only bump, so the gate's pin-only pass is unchanged.
for id in source size route history prompt claude_auth claude lease codex lock claude_fallback review adjudicate; do
  check "step $id is skipped for a pin-only bump" grep -qE "^        if: \\$\\{\\{ steps\\.scope\\.outputs\\.pin_only != 'true'( &&| \\}\\}$)" "$(step_id "$id")"
done
check "the pipeline runs in order" test "$(for id in reach size route history source prompt claude_auth claude claude_coverage lease codex lock claude_fallback review adjudicate head publish-findings assignment; do basename "$(step_id "$id")"; done | paste -sd' ' -)" = \
  "$(for id in reach size route history source prompt claude_auth claude claude_coverage lease codex lock claude_fallback review adjudicate head publish-findings assignment; do basename "$(step_id "$id")"; done | sort | paste -sd' ' -)"

broker='${{ secrets.SHIPYARD_REVIEW_BROKER_TOKEN }}'
route="$(step_id route)"
check "routing uses the event branch and exact commits" test "$(grep -cxF \
  -e '          EVENT_HEAD_REF: ${{ github.event.pull_request.head.ref }}' \
  -e '          BASE_SHA: ${{ github.event.pull_request.base.sha }}' \
  -e '          HEAD_SHA: ${{ github.event.pull_request.head.sha }}' "$route")" -eq 3
lease="$(step_id lease)"
claude_auth="$(step_id claude_auth)"
codex="$(step_id codex)"
merge="$(step_id review)"
check "only source, route, Claude auth and lease receive the broker token" test "$(grep -cF -- "$broker" "$WORKFLOW")" -eq 4 -a "$(grep -cF -- "$broker" "$route")" -eq 1 -a "$(grep -cF -- "$broker" "$lease")" -eq 1 -a "$(grep -cF -- "$broker" "$claude_auth")" -eq 1
check "Claude auth fetches once only when a review route includes Claude" contains_line "$claude_auth" "        if: \${{ steps.scope.outputs.pin_only != 'true' && (steps.route.outputs.first == 'claude' || steps.route.outputs.second == 'claude') }}"
check "Claude auth only receives the broker credential, URL and trusted Node" test "$(env_keys "$claude_auth")" = "SHIPYARD_REVIEW_BROKER_TOKEN SHIPYARD_REVIEW_BROKER_URL SOURCE_NODE"
check "Claude auth uses trusted Node" contains_line "$claude_auth" '          SOURCE_NODE: ${{ steps.source.outputs.node-path }}'
check "Claude auth failure can fall through to Codex" contains_line "$claude_auth" '        continue-on-error: true'
check "only both Claude actions and merge can consume the setup token" test "$(grep -cF 'steps.claude_auth.outputs.token' "$WORKFLOW")" = 5
check "Claude token never goes into the shared step environment" lacks "$claude_auth" 'GITHUB_ENV|GITHUB_PATH'
check "Claude token is masked before setting the single output" test "$(run_lines "$claude_auth" | grep -E 'add-mask|GITHUB_OUTPUT')" = $'          echo "::add-mask::$token"\n          echo "token=$token" >> "$GITHUB_OUTPUT"'
check "the lease step gets only the broker token and URL" test "$(env_keys "$lease")" = "SHIPYARD_REVIEW_BROKER_TOKEN SHIPYARD_REVIEW_BROKER_URL"
check "Codex step gets only model, effort, comparison and trusted Node" test "$(env_keys "$codex" | tr ' ' '\n' | sort | paste -sd' ' -)" = "BASE_SHA CODEX_EFFORT CODEX_MODEL HEAD_SHA REVIEW_NODE"
# The bearer token is only ever piped to curl's -H @- (stdin); other uses are local identity or emptiness checks.
broker_uses() {
  run_lines "$WORKFLOW" | awk '
    /^[[:space:]]*#/ { next }
    after_printf { if ($0 !~ /^[[:space:]]*\| curl .* -H @- /) bad = 1; after_printf = 0 }
    index($0, "SHIPYARD_REVIEW_BROKER_TOKEN") {
      line = $0; sub(/^[[:space:]]+/, "", line)
      if (line ~ /^(elif ! )?status="\$\(printf .Authorization: Bearer %s\\n. "\$SHIPYARD_REVIEW_BROKER_TOKEN" \\$/) { printfs++; after_printf = 1 }
      else if (line == "if [ -z \"${SHIPYARD_REVIEW_BROKER_TOKEN:-}\" ]; then" || line == "[ -n \"${SHIPYARD_REVIEW_BROKER_TOKEN:-}\" ] || not_leased \"no broker token\"") tests++
      else if (line == "const { GITHUB_REPOSITORY_ID: id, GITHUB_REPOSITORY: slug, SHIPYARD_REVIEW_BROKER_TOKEN: bearer } = process.env;") identity++
      else bad = 1
    }
    END { exit !(printfs == 3 && tests == 2 && identity == 1 && !bad) }'
}
check "the broker token reaches only curl stdin and the local identity check" broker_uses
check "the lease runs only when Codex is first, or second after Claude failed to produce a complete review" contains_line "$lease" "        if: \${{ steps.scope.outputs.pin_only != 'true' && (steps.route.outputs.first == 'codex' || (steps.route.outputs.first == 'claude' && steps.route.outputs.second == 'codex' && (steps.claude.outcome != 'success' || steps.claude.outputs.structured_output == '' || (steps.prompt.outputs.verify_reads == 'true' && steps.claude_coverage.outputs.complete != 'true')))) }}"
broker_url_pair() { # the same broker URL rule in every broker request step
  local pat='BROKER_URL="\$\{SHIPYARD_REVIEW_BROKER_URL:-\}"$' re='^ +broker_url_re=' use='if \[\[ ! "\$BROKER_URL" =~ \$broker_url_re \]\] \|\| \{ \[\[ "\$BROKER_URL" =~ :\(\[0-9\]\+\)\$ \]\] && \(\(BASH_REMATCH\[1\] > 65535\)\); \}; then$'
  [ "$(grep -cE "$pat" "$route")" = 1 ] && [ "$(grep -cE "$pat" "$lease")" = 1 ] && [ "$(grep -cE "$pat" "$claude_auth")" = 1 ] || return 1
  [ "$(grep -cE "$use" "$route")" = 1 ] && [ "$(grep -cE "$use" "$lease")" = 1 ] && [ "$(grep -cE "$use" "$claude_auth")" = 1 ] || return 1
  [ "$(grep -cE "$re" "$route")" = 1 ] && [ "$(grep -hE "$re" "$route")" = "$(grep -hE "$re" "$lease")" ] && [ "$(grep -hE "$re" "$route")" = "$(grep -hE "$re" "$claude_auth")" ] || return 1
  [ "$(grep -c 'SHIPYARD_REVIEW_BROKER_URL: ${{ vars.SHIPYARD_REVIEW_BROKER_URL }}$' "$WORKFLOW")" = 4 ]
}
check "route, Claude auth and lease take the broker URL from the review environment and accept only what setup accepts before any bearer is sent" broker_url_pair
curl_hardened() { # each step's one curl takes no proxy and no redirect, and the request scheme is the URL's own
  local f
  for f in "$route" "$lease" "$claude_auth"; do
    [ "$(grep -cF -- "--noproxy '*' --proto \"=\${BROKER_URL%%:*}\"" "$f")" = 1 ] || return 1
    ! grep -qE -- ' -[a-zA-Z]*L|--location' "$f" || return 1
  done
}
check "route, Claude auth and lease curl take no proxy and follow no redirect" curl_hardened
check "no literal broker address anywhere in the workflow" lacks "$WORKFLOW" 'BROKER_URL=http://[0-9]'

check "the lease is only for a fresh runner" contains "$lease" '[[ "${RUNNER_NAME:-}" =~ ^fresh-[a-z0-9-]{1,80}$ ]]'
check "the Codex login is written owner-only" contains_line "$lease" '          umask 077'
check "every leased token is masked" contains "$lease" 'echo "::add-mask::$secret"'
codex_cmd="$(run_lines "$codex" | sed -n '/env -i /,/codex.stderr/p')"
check "Codex starts from an empty environment" grep -qxF '          env -i HOME="$HOME" PATH=/usr/local/bin:/usr/bin:/bin CODEX_HOME="$HOME/.codex" LANG=C.UTF-8 \' <<< "$codex_cmd"
check "Codex runs read-only, without user config or rules" grep -qF 'codex exec --skip-git-repo-check --ephemeral --ignore-user-config --ignore-rules -s read-only ' <<< "$codex_cmd"
check "Codex is never given write or unsandboxed access" lacks <(printf '%s\n' "$codex_cmd") 'danger|full-auto|workspace-write|bypass|--yolo'
disables="$(grep -oE -- '--disable [a-z_]+' <<< "$codex_cmd" | sed 's/--disable //' | sort | paste -sd' ' -)"
check "Codex disables its native tools" test "$disables" = "$(printf '%s\n' shell_tool unified_exec unified_exec_tty code_mode_host view_image apps plugins remote_plugin plugin_sharing \
  plugin_discovery_prefetch browser_use browser_use_external browser_use_full_cdp_access in_app_browser computer_use image_generation \
  multi_agent hooks skill_mcp_dependency_install skill_search tool_suggest sleep_tool workspace_dependencies shell_snapshot goals | sort | paste -sd' ' -)"
check "Codex disables model web search" grep -qF -- 'web_search="disabled"' <<< "$codex_cmd"
check "Codex disables agent spawning from the model catalog" contains "$codex" '-c agents.enabled=false'
check "Codex returns the final structured verdict" grep -qF -- '--output-schema "$RUNNER_TEMP/review-schema.json" -o "$RUNNER_TEMP/codex-verdict.json"' <<< "$codex_cmd"
check "only oversized prompts use bounded review" contains "$codex" '[ "$(wc -c < "$RUNNER_TEMP/codex-prompt.md")" -le "$(cat "$RUNNER_TEMP/review-input-limit")" ]'
check "bounded review uses the source action's Node" contains_line "$codex" '          REVIEW_NODE: ${{ steps.source.outputs.node-path }}'
check "bounded review executes the pinned runner's Node" contains "$codex" "\"\$REVIEW_NODE\" - <<'BOUNDED'"
check "Codex output stays in files" grep -qF '< "$RUNNER_TEMP/codex-prompt.md" > "$RUNNER_TEMP/codex.stdout" 2> "$RUNNER_TEMP/codex.stderr"' <<< "$codex_cmd"
check "Codex's output files are named only by its redirect" test "$(grep -c 'codex\.std' "$WORKFLOW")" -eq 1
check "Codex gets no GITHUB_*, ACTIONS_* or RUNNER_* variable" lacks <(printf '%s\n' "$codex_cmd") '(^|[[:space:]])(GITHUB|ACTIONS|RUNNER)_[A-Za-z0-9_]*='
check "the final reply is checked before leaving the Codex step" contains_line "$codex" '          # BEGIN TESTABLE CODEX VERDICT'
check "Codex loads the arguments from the protected action's server" contains "$codex" "source_args=\$(jq -ce '.mcpServers.shipyard | select(.command == \"/usr/bin/env\") | .args' \"\$RUNNER_TEMP/review-context/mcp.json\")"
check "Codex launches the same server as Claude" contains "$codex" "-c 'mcp_servers.shipyard.command=\"/usr/bin/env\"' -c \"mcp_servers.shipyard.args=\$source_args\""
check "Codex requires and enables only the source tool" contains "$codex" "-c 'mcp_servers.shipyard.enabled_tools=[\"source\"]' -c mcp_servers.shipyard.required=true"
check "Codex exposes source directly with tool search disabled" contains "$codex" 'mcp_servers.shipyard.omit_tools_from=["deferred","code_mode"]'
check "Codex configures a single MCP server" test "$(grep -oE 'mcp_servers\.[a-zA-Z_0-9-]+' <<< "$codex_cmd" | sort -u)" = mcp_servers.shipyard
source_step="$(step_id source)"
check "source action is the local copy from the invoked Shipyard revision" contains_line "$source_step" '        uses: ./.shipyard-self/.github/actions/review-source'
self_checkout="$(step_named 'Check out the invoked Shipyard revision')"
self_verify="$(step_named 'Verify the Shipyard checkout')"
check "the Shipyard checkout takes the invoked repository and SHA, into its own directory, without persisted credentials" test "$(sed -n '/^        with:$/,$p' "$self_checkout")" = \
  '        with:
          repository: ${{ job.workflow_repository }}
          ref: ${{ job.workflow_sha }}
          path: .shipyard-self
          persist-credentials: false
          token: ${{ steps.shipyard-token.outputs.token }}'
check "the Shipyard checkout, its verification and the source action run in that order" test "$(step_index 'Check out the invoked Shipyard revision')" -lt "$(step_index 'Verify the Shipyard checkout')" -a "$(step_index 'Verify the Shipyard checkout')" -lt "$(step_index 'id: source')"
check "the checkout and its verification skip exactly when the source action does" test "$(grep -F '        if:' "$self_checkout")" = "$(grep -F '        if:' "$source_step")" -a "$(grep -F '        if:' "$self_verify")" = "$(grep -F '        if:' "$source_step")"
check "the source action gets its broker URL from the review environment" contains_line "$source_step" '          SHIPYARD_REVIEW_BROKER_URL: ${{ vars.SHIPYARD_REVIEW_BROKER_URL }}'
check "group policy comes from the configured policy repository and its scoped token" test "$(sed -n '/^        with:$/,$p' "$source_step")" = \
  '        with:
          github-token: ${{ github.token }}
          broker-token: ${{ secrets.SHIPYARD_REVIEW_BROKER_TOKEN }}
          history-path: ${{ runner.temp }}/pr-data/review-history.json
          context-repo: ${{ inputs.context_repo }}
          policy-repo: ${{ vars.SHIPYARD_REVIEW_POLICY_REPO }}
          policy-token: ${{ steps.policy-token.outputs.token }}'
check "the workflow exposes no caller-supplied membership input" lacks "$WORKFLOW" 'related[-_]repos'
for provider_step in "$review" "$fallback"; do
  check "Claude ignores automatic instructions from extra source directories" contains_line "$provider_step" "          CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD: '0'"
done
lock="$(step_id lock)"
# Whenever the lease ran, not only after it wrote leased=true: it writes the login files first, then the output.
check "the leased login is locked whenever the lease ran" contains_line "$lock" "        if: \${{ steps.scope.outputs.pin_only != 'true' && steps.lease.outcome != 'skipped' }}"
check "the lock makes both login files unreadable" test "$(run_lines "$lock" | sed 's/^ *//' | paste -sd'|' -)" = \
  'set -euo pipefail|for auth in "$HOME/.codex/auth.json" "$HOME/.codex/auth.leased.json"; do|[ ! -e "$auth" ] || chmod 000 "$auth"|done'
check "a failed lock is not ignored" lacks "$lock" 'continue-on-error'
# Reserve eight minutes for setup and publication after the CI wait and either provider chain.
ci_wait_seconds=$(awk '$1 == "bash" && $2 == "\"$RUNNER_TEMP/collect-review-history.sh\"" { print $NF }' "$(step_id history)")
step_timeout() { sed -n 's/^        timeout-minutes: \([0-9][0-9]*\)$/\1/p' "$(step_id "$1")"; }
chain_fits() {
  local id minutes sum=0
  [[ "$ci_wait_seconds" =~ ^[1-9][0-9]*$ && "$job_minutes" =~ ^[1-9][0-9]*$ ]] || return 1
  for id; do minutes="$(step_timeout "$id")"; [ -n "$minutes" ] || return 1; sum=$((sum + minutes)); done
  ((ci_wait_seconds + (sum + 8) * 60 <= job_minutes * 60))
}
# A final busy response can leave one retry pause and a full broker request.
check "the lease step can finish the final request after the six-minute wait" test "$(step_timeout lease)" -ge 8
check "Claude, lease and Codex fit the job" chain_fits claude_auth claude lease codex
check "lease, Codex and the fallback fit the job" chain_fits claude_auth lease codex claude_fallback
check "the merge is the step the gate reads" grep -qxF '        id: review' "$merge"
check "the merge reads provider outcomes and the Claude execution file paths" test "$(env_keys "$merge")" = "CLAUDE_SETUP_TOKEN CLAUDE_OUTCOME CLAUDE_FILE CODEX_OUTCOME FALLBACK_OUTCOME FALLBACK_FILE VERIFY_READS SOURCE_NODE"
check "merge receives the same token for the leak canary" contains_line "$merge" '          CLAUDE_SETUP_TOKEN: ${{ steps.claude_auth.outputs.token }}'
check "Claude's verdict reaches the merge by its execution file" contains_line "$merge" "          CLAUDE_FILE: \${{ steps.claude.outputs.structured_output != '' && (steps.prompt.outputs.verify_reads != 'true' || steps.claude_coverage.outputs.complete == 'true') && steps.claude.outputs.execution_file || '' }}"
coverage="$(step_id claude_coverage)"
check "Claude coverage runs only after a successful primary review requiring read evidence" contains_line "$coverage" "        if: \${{ steps.prompt.outputs.verify_reads == 'true' && steps.claude.outcome == 'success' && steps.claude.outputs.structured_output != '' }}"
check "Claude coverage uses exactly the primary execution file and pinned runner Node" test "$(env_keys "$coverage")" = "CLAUDE_FILE SOURCE_NODE"
check "Claude coverage receives the execution file path" contains_line "$coverage" '          CLAUDE_FILE: ${{ steps.claude.outputs.execution_file }}'
check "Claude coverage uses the source action's Node process" contains_line "$coverage" '          SOURCE_NODE: ${{ steps.source.outputs.node-path }}'
check "the coverage result comes from the local validator" contains "$coverage" 'if "$SOURCE_NODE" "$RUNNER_TEMP/check-claude-coverage.cjs" "$CLAUDE_FILE"; then'
check "the bounded fallback checks coverage before providing a verdict" contains "$merge" '"$SOURCE_NODE" "$RUNNER_TEMP/check-claude-coverage.cjs" "$FALLBACK_FILE" || reject'
check "Claude fallback verifies required reads" contains "$merge" 'if [ "${VERIFY_READS:-}" = true ]; then'
check "the merge gets the required-read decision from the prompt step" contains_line "$merge" '          VERIFY_READS: ${{ steps.prompt.outputs.verify_reads }}'
check "the merge uses the source action's Node process" contains_line "$merge" '          SOURCE_NODE: ${{ steps.source.outputs.node-path }}'
check "the Claude fallback's verdict reaches the merge by its execution file" contains_line "$merge" "          FALLBACK_FILE: \${{ steps.claude_fallback.outputs.structured_output != '' && steps.claude_fallback.outputs.execution_file || '' }}"
check "provider output is used only to decide availability" test "$(grep -cE 'steps\.[a-z_]+\.outputs\.structured_output' "$job")" -eq 4
check "the merged verdict is never an Actions output reference" lacks "$job" 'steps\.review\.outputs\.structured_output'
check "a missing verdict reaches the gate" contains "$merge" "continue-on-error: true"

gate="$(step_named 'Enforce review gate')"
check "the gate runs unless cancelled" contains_line "$gate" '        if: ${{ !cancelled() }}'
check "the gate reads every verdict input from a step" test "$(grep -cxF \
  -e '          REACHABLE: ${{ steps.reach.outputs.reachable }}' \
  -e '          PIN_ONLY: ${{ steps.scope.outputs.pin_only }}' \
  -e '          REVIEW_OUTCOME: ${{ steps.adjudicate.outcome }}' \
  -e '          HEAD_SHA: ${{ steps.head.outputs.sha }}' \
  -e '          PUBLISH_OUTCOME: ${{ steps.publish-findings.outcome }}' \
  -e '          PUBLISH_STALE: ${{ steps.publish-findings.outputs.stale }}' "$gate")" -eq 6
history="$(step_id history)"
adjudicate="$(step_id adjudicate)"
publisher="$(step_id publish-findings)"
assignment="$(step_id assignment)"
for step in "$history" "$publisher" "$assignment" "$gate"; do
  check "native requirement reaches $(basename "$step")" contains_line "$step" '          ASSIGNMENT_REQUIRED: ${{ steps.scope.outputs.assignment_required }}'
done
check "the gate requires the final attestation" contains_line "$gate" '          ASSIGNMENT_OUTCOME: ${{ steps.assignment.outcome }}'
check "attestation names the authenticated receipt" contains_line "$assignment" '      - name: Lattice assignment ${{ steps.history.outputs.assignment }}'
check "attestation requires current published adjudication" contains_line "$assignment" "        if: \${{ success() && steps.history.outputs.assignment != '' && steps.adjudicate.outcome == 'success' && steps.publish-findings.outcome == 'success' && steps.publish-findings.outputs.stale == 'false' }}"
check "history reads base/head from the same event as the diff" test "$(grep -cxF \
  -e '          BASE_SHA: ${{ github.event.pull_request.base.sha }}' \
  -e '          HEAD_SHA: ${{ github.event.pull_request.head.sha }}' "$history")" -eq 2
check "only a successful selected reviewer can be adjudicated" contains "$adjudicate" "steps.review.outcome == 'success'"
check "the publisher runs only after adjudication succeeds" contains "$publisher" "steps.adjudicate.outcome == 'success'"
check "only the publisher receives the thread mutation token" test "$(grep -c 'REVIEW_THREAD_TOKEN: ' "$job")" -eq 1
check "publisher clears any inherited export before reading the verdict file" contains_line "$publisher" '          unset OUTPUT'
check "publisher keeps the verdict out of child process environments" lacks "$publisher" '^[[:space:]]*(export OUTPUT|OUTPUT:)'
check "publisher checks freshness before its first mutation" test "$(grep -n 'END TESTABLE REVIEW HISTORY FRESHNESS' "$publisher" | cut -d: -f1)" \
  -lt "$(grep -n 'BEGIN TESTABLE REVIEW FINDINGS PUBLISHER' "$publisher" | cut -d: -f1)"

# The sticky comment and the approval name the provider that wrote the verdict, labelled by its own usage.
sticky="$(step_named 'Post review summary (sticky comment)')"
approve="$(step_named 'Approve review with no blocking findings')"
check "the sticky step reads the writer from routing" contains_line "$sticky" '          WRITER: ${{ steps.route.outputs.writer }}'
check "the sticky step reads the verdict's author and each provider's usage" test "$(grep -cxF \
  -e '          PROVIDER: ${{ steps.review.outputs.provider }}' \
  -e '          CLAUDE_USAGE: ${{ steps.route.outputs.claude_usage }}' \
  -e '          CODEX_USAGE: ${{ steps.route.outputs.codex_usage }}' "$sticky")" -eq 3
check "the approval reads the verdict's author" contains_line "$approve" '          PROVIDER: ${{ steps.review.outputs.provider }}'
mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "$GH_LOG"
case " $* " in
  ' api repos/o/r/pulls/1 ')
    [ "${FAIL_COMPARISON:-false}" != true ] || exit 1
    jq -cn --arg base "$LIVE_BASE_SHA" --arg head "$LIVE_HEAD_SHA" --arg ref "$LIVE_BASE_REF" \
      '{base:{sha:$base,ref:$ref,repo:{id:123}},head:{sha:$head}}'
    ;;
  *" --paginate "*) printf '%s\n' '[{"id":99,"user":{"login":"github-actions[bot]"},"body":"<!-- shipyard-review -->\nLegacy summary"}]' ;;
esac
MOCK
chmod +x "$TMP/bin/gh"
comparison_repo="$TMP/comparison"
git init -q "$comparison_repo"
git -C "$comparison_repo" -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm base --allow-empty
BASE_SHA="$(git -C "$comparison_repo" rev-parse HEAD)"
git -C "$comparison_repo" -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm head --allow-empty
SHA="$(git -C "$comparison_repo" rev-parse HEAD)"
ADVANCED_BASE_SHA="$(git -C "$comparison_repo" -c user.name=Fixture -c user.email=fixture@example.invalid \
  commit-tree "$BASE_SHA^{tree}" -p "$BASE_SHA" -m base-advance)"
bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" 'REVIEW COMPARISON' > "$TMP/check-review-comparison.sh"
bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" 'REVIEW STICKY FORMAT' > "$TMP/review-sticky.jq"
default_verdict="$TMP/default-verdict.json"
jq -cn --arg sha "$SHA" '{summary:"ok",sha:$sha,findings:[]}' > "$default_verdict"
# run_step STEP VERDICT [ENV=VALUE...]: uses a private runner fixture file and fake gh logging its arguments.
run_step() {
  local step="$1" verdict="$2"
  shift 2
  run_lines "$step" > "$TMP/step.sh"
  cp "$verdict" "$TMP/review-verdict.json" || return
  : > "$TMP/gh.log"
  (cd "$comparison_repo" && env RUNNER_TEMP="$TMP" PATH="$TMP/bin:$PATH" GH_LOG="$TMP/gh.log" \
    PR=1 REPO=o/r HEAD_SHA="$SHA" REACHABLE=true PIN_ONLY=false EVENT_BASE_REF=main EVENT_BASE_REPO_ID=123 \
    EVENT_BASE_SHA="$BASE_SHA" EVENT_HEAD_SHA="$SHA" LIVE_BASE_REF=main LIVE_BASE_SHA="$BASE_SHA" LIVE_HEAD_SHA="$SHA" \
    REVIEW_OUTCOME=success PUBLISH_OUTCOME=success RUN_URL=https://example.invalid "$@" bash "$TMP/step.sh") > /dev/null 2>&1
}
# sticky_says WANT ENV=VALUE...: LAST_RESORT and USAGE describe the provider routed first, as the router writes them
sticky_says() { local want="$1"; shift; run_step "$sticky" "$default_verdict" "$@"; grep -qF -- "✅ **Reviewed by $want.** ok" "$TMP/gh.log"; }
sticky_writer() {
  sticky_says "Codex" PROVIDER=codex CLAUDE_USAGE=headroom CODEX_USAGE=headroom WRITER="$1" &&
    grep -qxF "Writer: $1" "$TMP/gh.log"
}
check "sticky: known writer alongside actual reviewer" sticky_writer claude
check "sticky: mixed writers are explicit" sticky_writer mixed
check "sticky: unknown writer is explicit" sticky_writer unknown
check "sticky: Codex reviewing a Codex writer labels fallback and actual usage" \
  sticky_says "Codex (low headroom) — same-family fallback" PROVIDER=codex WRITER=codex CLAUDE_USAGE=headroom CODEX_USAGE=low
check "sticky: Claude reviewing a Claude writer labels fallback" \
  sticky_says "Claude — same-family fallback" PROVIDER=claude WRITER=claude CLAUDE_USAGE=headroom CODEX_USAGE=unknown
check "sticky: Codex low after an unknown Claude is labelled low" \
  sticky_says "Codex (low headroom)" PROVIDER=codex CLAUDE_USAGE=unknown CODEX_USAGE=low LAST_RESORT=true USAGE=unknown
check "sticky: Codex unknown after a low Claude is labelled unknown" \
  sticky_says "Codex (usage unknown)" PROVIDER=codex CLAUDE_USAGE=low CODEX_USAGE=unknown LAST_RESORT=true USAGE=low
check "sticky: Codex low after a Claude with headroom is labelled low" \
  sticky_says "Codex (low headroom)" PROVIDER=codex CLAUDE_USAGE=headroom CODEX_USAGE=low LAST_RESORT=false USAGE=headroom
check "sticky: a Claude fallback with headroom has no label" \
  sticky_says "Claude" PROVIDER=claude CLAUDE_USAGE=headroom CODEX_USAGE=headroom LAST_RESORT=false USAGE=headroom
sticky_disposition() {
  jq -cn --arg sha "$SHA" '{summary:"ok",sha:$sha,findings:[],
    dispositions:[{fingerprint:"off-diff",decision:"rebutted",reason:"The caller resets state before reading."},
      {fingerprint:"old-output",decision:"downgraded",reason:("Inspection shows cosmetic output. The author reports CI run 42 passed at "+$sha+" (unverified).")}]}' > "$TMP/disposition-verdict"
  run_step "$sticky" "$TMP/disposition-verdict" PROVIDER=claude CLAUDE_USAGE=headroom CODEX_USAGE=unknown
  grep -Fq -- '- `off-diff` **rebutted** — The caller resets state before reading.' "$TMP/gh.log" &&
    grep -Fq -- "The author reports CI run 42 passed at $SHA (unverified)." "$TMP/gh.log"
}
check "sticky: the published summary explains a prior blocker disposition" sticky_disposition
sticky_rejects_nit() {
  jq -cn --arg sha "$SHA" '{summary:"ok",sha:$sha,findings:[
    {fingerprint:"inline-nit",severity:"nit",path:"changed.txt",line:2,body:"Inline advisory."}
  ]}' > "$TMP/nits-verdict"
  run_step "$sticky" "$TMP/nits-verdict" PROVIDER=claude CLAUDE_USAGE=headroom CODEX_USAGE=unknown &&
    grep -Fq 'No reviewer returned a valid structured verdict' "$TMP/gh.log" &&
    ! grep -Fq 'Inline advisory.' "$TMP/gh.log"
}
check "sticky: a fresh nit cannot appear in a completed report" sticky_rejects_nit
sticky_large() {
  local profile="$1" location locations
  jq -cn --arg sha "$SHA" --arg profile "$profile" '
    ($profile == "unicode") as $unicode
    | {summary:(if $unicode then "🛰" * 1000 else "ok" end),sha:$sha,
       dispositions:(if $unicode then [range(50) | {fingerprint:"prior-\(.)",decision:"fixed",reason:("🛰" * 2000)}] else [] end),
       findings:[range(25) | {
         fingerprint:"finding-\(.)", severity:"blocking",
         path:((if $unicode then "🛰" * 493 else "" end) + "file-\(.)"),
         line:(. + 1), body:(if $unicode then "🛰" * 4000 else "a" * 1800 end)
       }]}
  ' > "$TMP/large-sticky-verdict" || return 1
  run_step "$sticky" "$TMP/large-sticky-verdict" PROVIDER=codex CLAUDE_USAGE=headroom CODEX_USAGE=headroom || return 1
  grep -Fq 'link to the original finding' "$TMP/gh.log" &&
    grep -Fq 'link to your reply in the PR description' "$TMP/gh.log" || return 1
  locations=$(jq -r '.findings[] | "- **[\(.severity)]** `\(.path):\(.line)`"' "$TMP/large-sticky-verdict") || return 1
  while IFS= read -r location; do
    grep -Fq -- "$location" "$TMP/gh.log" || return 1
  done <<< "$locations"
  if [ "$profile" = unicode ]; then
    grep -Fxq '**Prior blockers**' "$TMP/gh.log" &&
      grep -Fq -- '- `prior-0` **fixed** — ' "$TMP/gh.log" &&
      grep -Fq 'Additional review details omitted from this summary.' "$TMP/gh.log" || return 1
  fi
  [ "$(wc -c < "$TMP/gh.log")" -lt 65536 ]
}
check "sticky: all 25 locations survive long finding bodies" sticky_large ascii
check "sticky: all 25 locations and prior blockers fit with multibyte paths and bodies" sticky_large unicode
# With no verdict the merge names no provider, so the headline names none.
headline_says() { local want="$1"; shift; run_step "$sticky" "$default_verdict" PUBLISH_OUTCOME=failure PROVIDER= CLAUDE_USAGE=low CODEX_USAGE=unknown "$@"; grep -qF -- "⚠️ **$want**" "$TMP/gh.log" && ! grep -q Claude "$TMP/gh.log"; }
check "sticky: a failed review names no provider" headline_says "Review unavailable — no reviewer produced a verdict." REVIEW_OUTCOME=failure
check "sticky: an invalid verdict names no provider" headline_says "No reviewer returned a valid structured verdict for this commit." REVIEW_OUTCOME=success
# A collector failure leaves the publisher's stale output unset. The sticky step must verify the comparison itself.
sticky_untouched() {
  run_step "$sticky" "$default_verdict" PUBLISH_OUTCOME=failure PROVIDER= CLAUDE_USAGE=low CODEX_USAGE=unknown REVIEW_OUTCOME=success "$@"
  grep -qxF 'repos/o/r/pulls/1' "$TMP/gh.log" &&
    ! grep -qxF -e 'PATCH' -e 'comment' "$TMP/gh.log"
}
check "sticky: a stale base cannot overwrite a newer summary after freshness fails" \
  sticky_untouched LIVE_BASE_SHA=0000000000000000000000000000000000000000
check "sticky: a stale head cannot overwrite a newer summary after freshness fails" \
  sticky_untouched LIVE_HEAD_SHA=0000000000000000000000000000000000000000
check "sticky: comparison API failure leaves the existing summary alone" sticky_untouched FAIL_COMPARISON=true
approval_says() { local want="$1"; shift; run_step "$approve" "$default_verdict" "$@"; grep -qxF -- "body=$want review found no blocking issues at ${SHA:0:7}." "$TMP/gh.log"; }
check "approval: a Codex verdict is approved as Codex's" approval_says Codex PROVIDER=codex
check "approval: a Claude verdict is approved as Claude's" approval_says Claude PROVIDER=claude
check "sticky: advances with the same merge base still publish" \
  sticky_says "Claude" PROVIDER=claude CLAUDE_USAGE=headroom LIVE_BASE_SHA="$ADVANCED_BASE_SHA"
check "approval: advances with the same merge base still approve" \
  approval_says Claude PROVIDER=claude LIVE_BASE_SHA="$ADVANCED_BASE_SHA"
approval_untouched() {
  ! run_step "$approve" "$default_verdict" PROVIDER=claude "$@" &&
    grep -qxF 'repos/o/r/pulls/1' "$TMP/gh.log" &&
    ! grep -qxF 'event=APPROVE' "$TMP/gh.log"
}
check "approval: a changed merge base cannot approve" approval_untouched LIVE_BASE_SHA="$SHA"
check "approval: a retarget cannot approve" approval_untouched LIVE_BASE_REF=release
check "approval: an unavailable comparison cannot approve" approval_untouched FAIL_COMPARISON=true

head_step="$(step_named 'Resolve the current PR head')"
check "the current head comes from the API" contains "$head_step" 'gh api "repos/$REPO/pulls/$PR_NUMBER" --jq .head.sha'
check "the head is resolved before the gate" test "$(basename "$head_step")" '<' "$(basename "$gate")"

bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" 'REVIEW PROMPT' 2>/dev/null | tr -s '[:space:]' ' ' > "$TMP/review-prompt"
prompt_once() { test "$(grep -oF -- "$1" "$TMP/review-prompt" | wc -l)" -eq 1; }
check "the review prompt bars implausible inputs from blocking, exactly once" prompt_once 'plausible bad input to it'
check "the review prompt says an excluded input cannot block, exactly once" prompt_once 'cannot block unless the PR or task names it'
check "the review prompt downgrades a remaining defect that fails the bar, exactly once" prompt_once 'whose defect remains but fails this bar is `downgraded`'
check "the review prompt keeps out-of-purpose input advice in the summary" prompt_once 'out-of-purpose input advice belongs'
check "every third-party action is pinned by SHA" test -z "$(grep -hE '^[[:space:]]*(- )?uses:' "$WORKFLOW" | grep -vE '@[0-9a-f]{40}( |$)|uses: \./\.shipyard-self/')"
check "every testable block is present once" bash -c '
  for block in "PIN-ONLY DETECTOR" "PIN REACHABILITY" "REVIEW FINDINGS PUBLISHER" "REVIEW GATE" "REVIEW SIZING" "REVIEW ROUTER" "CLAUDE AUTH" "REVIEW LEASE" "CODEX VERDICT" "REVIEW MERGE" "REVIEW HISTORY" "REVIEW COMPARISON" "REVIEW PROMPT" "REVIEW ADJUDICATION" "REVIEW VERDICT VALIDATOR" "REVIEW HISTORY FRESHNESS" "REVIEW CI EVIDENCE" "REVIEW ANSWER PUBLISHER" "REVIEW STICKY" "REVIEW STICKY FORMAT"; do
    bash "$0" "$1" "$block" > /dev/null || exit 1
  done' "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW"

# --- the callers ---------------------------------------------------------------------------------
caller_shape() { # NAME FILE USES_PREFIX
  local name="$1" file="$2" uses="$3"
  check "$name: pull_request_target only, main only" test "$(triggers "$file")" = "$(printf '  pull_request_target:\n    types: [opened, synchronize, reopened, edited]\n    branches: [main]')"
  check "$name: one job, ci" test "$(top_level_keys "$file" jobs)" = ci
  check "$name: calls the reusable workflow" contains_line "$file" "    uses: $uses"
  check "$name: no runner of its own" lacks "$file" 'runs-on'
}

consumer_permissions() {
  ruby -ryaml -e '
    file = YAML.safe_load(STDIN.read)
    expected = {"actions"=>"read", "contents"=>"read", "pull-requests"=>"write", "issues"=>"write"}
    exit(!file.key?("permissions") && file.dig("jobs", "ci", "permissions") == expected)
  ' < "$1"
}

consumer_secrets() {
  ruby -ryaml -e '
    expected = %w[SHIPYARD_APP_PRIVATE_KEY SHIPYARD_REVIEW_BROKER_TOKEN FIXER_TOKEN]
      .to_h { |name| [name, "${{ secrets.#{name} }}"] }
    exit(YAML.safe_load(STDIN.read).dig("jobs", "ci", "secrets") == expected)
  ' < "$1"
}

template_uses="$(grep -E '^    uses: hwhh/shipyard/.github/workflows/pr-review.yml@main   # ' "$TEMPLATE" | sed -E 's/^    uses: //; s/ +#.*//')"
check "template pins pr-review.yml" test "$template_uses" = hwhh/shipyard/.github/workflows/pr-review.yml@main
caller_shape "consumer-review.yml" "$TEMPLATE" "$template_uses   # the rollout pins this to an exact commit"
check "consumer-review.yml: Actions read is scoped to the reviewer" consumer_permissions "$TEMPLATE"
check "consumer-review.yml: maps only the reviewer secrets by name" consumer_secrets "$TEMPLATE"

# --- what bootstrap emits ---------------------------------------------------------------------
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
# shellcheck source=tests/fixtures/bootstrap-git.sh
source "$ROOT/tests/fixtures/bootstrap-git.sh"

bootstrap_pins() {
  ruby -ryaml -e '
    pin, *files = ARGV
    jobs = files.flat_map { |path| YAML.safe_load(File.read(path)).fetch("jobs").values }
    calls = jobs.map { |job| job["uses"] }.compact.grep(%r{\Ahwhh/shipyard/})
    exit(calls.include?("hwhh/shipyard/.github/workflows/pr-ci.yml@#{pin}") &&
      calls.include?("hwhh/shipyard/.github/workflows/pr-review.yml@#{pin}") &&
      calls.all? { |call| call.end_with?("@#{pin}") })
  ' "$BOOTSTRAP_TEST_PIN" "$1"/.github/workflows/*.yml
}

reject_unresolved_bootstrap() {
  local repo="$TMP/unresolved" output
  git init -q "$repo" || return
  if output=$(BOOTSTRAP_TEST_PIN=main bash "$ROOT/scripts/bootstrap-project.sh" \
    --path "$repo" --stack expo-yarn --repo acme/demo 2>&1); then
    return 1
  fi
  [[ "$output" == *"could not resolve an exact commit for Shipyard main"* && ! -e "$repo/.github" ]]
}
check "bootstrap rejects a malformed main response before writing files" reject_unresolved_bootstrap

for stack in python-uv expo-npm expo-yarn java-gradle static-cfpages node-spa swift-vapor swift-spm; do
  repo="$TMP/$stack"
  git init -q "$repo"
  bash "$ROOT/scripts/bootstrap-project.sh" --path "$repo" --stack "$stack" --repo acme/demo --context-repo acme/api > /dev/null 2>&1
  out="$repo/.github/workflows/review.yml"
  check "bootstrap $stack: review.yml shares the template's triggers" test "$(triggers "$out")" = "$(triggers "$TEMPLATE")"
  check "bootstrap $stack: every Shipyard caller pins the resolved commit" bootstrap_pins "$repo"
  check "bootstrap $stack: review.yml maps only the reviewer secrets by name" consumer_secrets "$out"
  check "bootstrap $stack: review.yml scopes Actions read to the reviewer" consumer_permissions "$out"
  check "bootstrap $stack: review.yml has the context repo" contains_line "$out" "      context_repo: acme/api"
  check "bootstrap $stack: review.yml carries the stack's review prompt" test "$(sed -n '/^      review_prompt: |/,$p' "$out")" = "$(sed -n '/^      review_prompt: |/,$p' "$repo/.github/workflows/pr.yml")"
  check "bootstrap $stack: pr.yml ends with the review prompt, the block review.yml copies" test "$(sed -n '/^      review_prompt: |/,$p' "$repo/.github/workflows/pr.yml" | grep -cE '^      [a-z_]+:')" -eq 1
done

exit "$failed"

#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SHIPYARD_GIT=${SHIPYARD_GIT:-$ROOT}
REGISTRY=${SHIPYARD_CONSUMERS_FILE:-}
[ -n "$REGISTRY" ] && [ -f "$REGISTRY" ] && [ -s "$REGISTRY" ] && [ -r "$REGISTRY" ] || {
  echo "error: SHIPYARD_CONSUMERS_FILE must name the operator's non-empty consumer roster (a JSON array of owner/repo)" >&2
  exit 1
}
BRANCH=ci/shipyard-rollout
remote_tracking_ref=refs/remotes/origin/shipyard-rollout
TARGET_SHA=
TARGET_REPO=
DRY_RUN=0
ADD_REVIEW=0
ALLOW_DOWNGRADE=0
PR_CI_USES='^[[:space:]]*uses:[[:space:]]*["'\'']?hwhh/shipyard/\.github/workflows/pr-ci\.yml@'
PR_REVIEW_USES='^[[:space:]]*uses:[[:space:]]*["'\'']?hwhh/shipyard/\.github/workflows/pr-review\.yml@'

usage() {
  echo "usage: rollout-consumers.sh --sha <40-character-main-sha> [--repo owner/repo] [--dry-run] [--add-review | --allow-downgrade]" >&2
  echo "  --add-review also needs SHIPYARD_REVIEW_HOST set to the review pool's SSH destination ([user@]host or a bare IPv6 address)" >&2
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --sha) TARGET_SHA=${2:-}; shift 2 ;;
    --repo) TARGET_REPO=${2:-}; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --add-review) ADD_REVIEW=1; shift ;;
    --allow-downgrade) ALLOW_DOWNGRADE=1; shift ;;
    *) usage; exit 1 ;;
  esac
done
if [ "$ADD_REVIEW" -eq 1 ] && [ "$ALLOW_DOWNGRADE" -eq 1 ]; then usage; exit 1; fi
if [ "$ADD_REVIEW" -eq 1 ]; then
  [ -n "${SHIPYARD_REVIEW_HOST:-}" ] || {
    echo "error: SHIPYARD_REVIEW_HOST is required by --add-review (the SSH destination of the review pool host)" >&2
    exit 1
  }
  # [user@]host or [user@]IPv6 (ssh takes a bare IPv6 literal, not brackets); no leading dash, empty part or second @.
  [[ "$SHIPYARD_REVIEW_HOST" =~ ^([A-Za-z0-9_][A-Za-z0-9_.-]*@)?([A-Za-z0-9][A-Za-z0-9.-]*|[0-9A-Fa-f]*:[0-9A-Fa-f:]*)$ ]] || {
    echo "error: SHIPYARD_REVIEW_HOST must be a plain [user@]host or bare IPv6 SSH destination" >&2
    exit 1
  }
fi

[[ "$TARGET_SHA" =~ ^[0-9a-f]{40}$ ]] || {
  echo "error: --sha must be a full 40-character lowercase commit SHA" >&2
  exit 1
}
# Slurped, so a file holding more than one JSON document is refused.
jq -se 'length == 1 and (.[0] | type == "array" and length > 0 and all(.[]; type == "string" and test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"))
    and (map(ascii_downcase) | unique | length) == length)' \
  "$REGISTRY" >/dev/null || {
  echo "error: invalid consumer registry: $REGISTRY" >&2
  exit 1
}
git -C "$SHIPYARD_GIT" cat-file -e "$TARGET_SHA^{commit}" 2>/dev/null || {
  echo "error: Shipyard commit $TARGET_SHA is not present in this checkout" >&2
  exit 1
}
git -C "$SHIPYARD_GIT" rev-parse --verify refs/remotes/origin/main >/dev/null 2>&1 || {
  echo "error: origin/main is unavailable; fetch the full Shipyard history first" >&2
  exit 1
}
git -C "$SHIPYARD_GIT" merge-base --is-ancestor "$TARGET_SHA" refs/remotes/origin/main || {
  echo "error: $TARGET_SHA is not reachable from Shipyard's origin/main" >&2
  exit 1
}

if [ -n "$TARGET_REPO" ]; then
  jq -e --arg repo "$TARGET_REPO" 'index($repo) != null' "$REGISTRY" >/dev/null || {
    echo "error: $TARGET_REPO is not registered in $REGISTRY" >&2
    exit 1
  }
fi

if [ "$ADD_REVIEW" -eq 1 ]; then
  BRANCH=ci/shipyard-add-review
else
  # Once pr-ci.yml has no reviewer, a consumer without review.yml would lose its only ci / claude-review.
  pr_ci_text=$(git -C "$SHIPYARD_GIT" show "$TARGET_SHA:.github/workflows/pr-ci.yml") || {
    echo "error: $TARGET_SHA has no .github/workflows/pr-ci.yml" >&2
    exit 1
  }
  PR_CI_HAS_REVIEWER=0
  if grep -q '^  claude-review:' <<< "$pr_ci_text"; then PR_CI_HAS_REVIEWER=1; fi
fi

# Check the selected reusable workflow, not the checked-out template. Older pins have no Actions grant.
REVIEW_NEEDS_ACTIONS_READ=0
if git -C "$SHIPYARD_GIT" cat-file -e "$TARGET_SHA:.github/workflows/pr-review.yml" 2>/dev/null; then
  REVIEW_NEEDS_ACTIONS_READ=$(git -C "$SHIPYARD_GIT" show "$TARGET_SHA:.github/workflows/pr-review.yml" |
    "$ROOT/scripts/rollout-ruby.sh" -ryaml -e '
      permissions = YAML.safe_load(STDIN.read).dig("jobs", "claude-review", "permissions")
      puts(permissions.is_a?(Hash) && permissions["actions"] == "read" ? 1 : 0)
    ')
fi

gh auth status >/dev/null
gh auth setup-git >/dev/null

WORK_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/shipyard-rollout.XXXXXX")
trap 'rm -rf -- "$WORK_ROOT"' EXIT

upsert_rollout_pr() {
  local repo=$1 default_branch=$2 title=$3 body=$4 head_sha=$5 pr_number
  pr_number=$(gh api -X GET "repos/$repo/pulls" -f state=open \
    -f head="${repo%%/*}:$BRANCH" -f base="$default_branch" --jq '.[0].number // empty')
  if [ -n "$pr_number" ]; then
    gh api -X PATCH "repos/$repo/pulls/$pr_number" -f title="$title" -f body="$body" >/dev/null
    echo "updated https://github.com/$repo/pull/$pr_number"
  else
    pr_number=$(gh api -X POST "repos/$repo/pulls" -f title="$title" -f body="$body" \
      -f head="$BRANCH" -f base="$default_branch" --jq .number)
    echo "created https://github.com/$repo/pull/$pr_number"
  fi
  [ "$ADD_REVIEW" -eq 0 ] || return 0
  gh pr merge "$pr_number" --repo "$repo" --auto --squash --match-head-commit "$head_sha"
}

# commit_and_open_pr REPO REPO_DIR DEFAULT_BRANCH TITLE BODY COMMIT_MESSAGE: commits the workflow changes
# in the clone onto the rollout branch, pushes it and opens or updates the PR.
commit_and_open_pr() {
  local repo=$1 repo_dir=$2 default_branch=$3 title=$4 body=$5 message=$6 unexpected_paths
  if [ "$ADD_REVIEW" -eq 1 ]; then
    local armed
    armed=$(gh api -X GET "repos/$repo/pulls" -f state=open \
      -f head="${repo%%/*}:$BRANCH" --jq 'any(.[]; .auto_merge != null)')
    [ "$armed" = false ] || {
      echo "error: $repo: $BRANCH has auto-merge armed; disarm it before running --add-review" >&2
      return 1
    }
  fi
  if [ -n "$remote_branch_sha" ]; then
    unexpected_paths=$(git -C "$repo_dir" diff-tree --no-commit-id --name-only -r "$remote_tracking_ref" \
      | grep -Ev '^\.github/workflows/' || true)
    if [ -n "$unexpected_paths" ]; then
      echo "error: refusing to overwrite $repo's $BRANCH branch because its latest commit changes non-workflow files" >&2
      printf '%s\n' "$unexpected_paths" >&2
      return 1
    fi
    if git -C "$repo_dir" diff --quiet "$remote_tracking_ref" -- .github/workflows; then
      echo "$repo $BRANCH already has this change"
      upsert_rollout_pr "$repo" "$default_branch" "$title" "$body" "$(git -C "$repo_dir" rev-parse "$remote_tracking_ref")"
      return 0
    fi
  fi

  git -C "$repo_dir" config user.name "github-actions[bot]"
  git -C "$repo_dir" config user.email "41898282+github-actions[bot]@users.noreply.github.com"
  git -C "$repo_dir" add .github/workflows
  git -C "$repo_dir" commit -q -m "$message"

  if [ -n "$remote_branch_sha" ]; then
    git -C "$repo_dir" push origin "HEAD:refs/heads/$BRANCH" \
      --force-with-lease="refs/heads/$BRANCH:$remote_branch_sha"
  else
    git -C "$repo_dir" push origin "HEAD:refs/heads/$BRANCH"
  fi

  upsert_rollout_pr "$repo" "$default_branch" "$title" "$body" "$(git -C "$repo_dir" rev-parse HEAD)"
}

# REPO: sets default_branch, repo_dir and remote_branch_sha, checks out the rollout branch and fetches its
# remote copy, if any, to remote_tracking_ref
clone_repo() {
  default_branch=$(gh api "repos/$1" --jq .default_branch)
  test -n "$default_branch" || {
    echo "error: could not resolve the default branch for $1" >&2
    return 1
  }
  repo_dir="$WORK_ROOT/$1"
  gh repo clone "$1" "$repo_dir" -- --depth 1 --branch "$default_branch" --single-branch
  git -C "$repo_dir" checkout -q -b "$BRANCH"
  remote_branch_sha=$(git -C "$repo_dir" ls-remote --heads origin "refs/heads/$BRANCH" | awk '{print $1}')
  [ -z "$remote_branch_sha" ] || git -C "$repo_dir" fetch -q --depth 1 origin "refs/heads/$BRANCH:$remote_tracking_ref"
}

# Shipyard refs pinned at each GIT_REF, read with update-shipyard-pins.sh's own pattern, so they are exactly
# the references the rollout rewrites. Fails if a GIT_REF cannot be read.
pinned_refs() { # REPO_DIR GIT_REF...
  local dir=$1 ref
  shift
  for ref in "$@"; do
    git -C "$dir" grep -hoE "uses:[[:space:]]*[\"']?hwhh/shipyard/[^@[:space:]\"']+@[^[:space:]#\"']+" "$ref" \
      -- '.github/workflows/*.yml' '.github/workflows/*.yaml' || [ $? -eq 1 ] || exit 1
  done | sed 's/.*@//' | sort -u
}

# Never move a pin backwards: every 40-hex Shipyard pin on the default branch and on the pending rollout
# branch must be the target or an ancestor of it. A branch or tag ref (such as @main) is not a pin, so the
# rollout replaces it as before.
pins_not_newer() { # REPO REPO_DIR
  local repo=$1 refs ref
  refs=$(pinned_refs "$2" HEAD ${remote_branch_sha:+"$remote_tracking_ref"}) \
    || { echo "error: $repo: cannot read its Shipyard pins" >&2; exit 1; }
  while IFS= read -r ref; do
    [[ "$ref" =~ ^[0-9a-f]{40}$ ]] && [ "$ref" != "$TARGET_SHA" ] || continue
    if git -C "$SHIPYARD_GIT" cat-file -e "$ref^{commit}" 2>/dev/null; then
      if git -C "$SHIPYARD_GIT" merge-base --is-ancestor "$ref" "$TARGET_SHA"; then continue; fi
      if git -C "$SHIPYARD_GIT" merge-base --is-ancestor "$TARGET_SHA" "$ref"; then
        echo "skip: $repo is at newer Shipyard $ref"
        return 1
      fi
    fi
    echo "skip: cannot order $ref against $TARGET_SHA in $repo"
    return 1
  done <<< "$refs"
}

# Lines of FILE_OR_DIR that call a Shipyard reusable workflow (PATTERN is PR_CI_USES or PR_REVIEW_USES).
callers() {
  grep -REn --include='*.yml' --include='*.yaml' "$1" "$2" || true
}

# Read effective permissions from YAML. Job-level permissions replace the workflow-level map.
# For a generated caller, insert only the job grant and leave all other YAML bytes in place.
review_actions_permissions() { # check|migrate NAME < WORKFLOW
  "$ROOT/scripts/rollout-ruby.sh" -rpsych -e "$(cat <<'RUBY'
mode, file = ARGV
def alias_targets(root)
  anchors = {}
  aliases = {}
  pending = [root]
  until pending.empty?
    node = pending.pop
    if node.is_a?(Psych::Nodes::Alias)
      aliases[node] = anchors[node.anchor]
    elsif node.anchor
      anchors[node.anchor] = node
    end
    node.children&.reverse_each { |child| pending << child }
  end
  aliases
end

def resolved(node, aliases)
  return node unless node.is_a?(Psych::Nodes::Alias)
  aliases[node] || raise('undefined YAML alias')
end

def mapping(node)
  unless node.is_a?(Psych::Nodes::Mapping) && !node.tag
    raise 'expected a YAML mapping'
  end
  keys = node.children.each_slice(2).to_a
  names = keys.map do |key, _|
    raise 'unsupported YAML key' unless key.is_a?(Psych::Nodes::Scalar) && !key.tag
    key.value.downcase
  end
  raise 'ambiguous YAML mapping' if names.include?('<<') || names.uniq != names
  names.zip(keys).to_h
end

def scalar(node)
  node.value if node.is_a?(Psych::Nodes::Scalar) && !node.tag
end

begin
  yaml = STDIN.read
  documents = Psych.parse_stream(yaml).children
  raise 'expected one YAML document' unless documents.length == 1
  root_node = documents.first.root
  root = mapping(root_node)
  aliases = alias_targets(root_node)
  jobs_node = resolved(root.fetch('jobs').last, aliases)
  callers = mapping(jobs_node).values.map do |_, node|
    job_node = resolved(node, aliases)
    job = mapping(job_node)
    uses = scalar(resolved(job.dig('uses', 1), aliases))
    [job_node, job, uses]
  end.select do |_, _, uses|
    uses.to_s.match?(%r{\Ahwhh/shipyard/\.github/workflows/pr-review\.yml@}i)
  end
  if mode == 'migrate'
    raise 'expected exactly one review caller' unless callers.length == 1
    pin = callers.first.last
    raise 'the reviewer must be pinned to an exact commit' unless pin.match?(/@[0-9a-f]{40}\z/)
  end
  callers.each do |job_node, job, _|
    own = job.key?('permissions')
    scope_node = (own ? job : root).dig('permissions', 1)
    scopes = resolved(scope_node, aliases)
    next if %w[read-all write-all].include?(scalar(scopes))
    if scopes.is_a?(Psych::Nodes::Mapping)
      actions = resolved(mapping(scopes).dig('actions', 1), aliases)
      next if %w[read write].include?(scalar(actions))
    end
    raise 'the review job is missing actions: read' unless mode == 'migrate'

    # Only edit ordinary block mappings. Detect custom shapes before writing anything.
    entries = mapping(scope_node)
    shared_nodes = [root_node, jobs_node, job_node]
    shared_nodes << scope_node if own
    raise 'review permissions may be shared through a YAML anchor' if shared_nodes.any?(&:anchor)

    uses_key, uses_node = job.fetch('uses')
    anchor = own ? entries.values.first&.first : uses_key
    unless anchor && scalar(uses_node) && !entries.key?('actions') && scope_node.style == Psych::Nodes::Mapping::BLOCK
      raise 'unsupported permissions layout'
    end
    lines = yaml.lines
    indent = ' ' * anchor.start_column
    unless lines.fetch(anchor.start_line).match?(/\A#{indent}\S/) &&
           (!own || anchor.start_column > uses_key.start_column)
      raise 'unsupported permissions indentation'
    end
    addition = []
    unless own
      addition << "#{indent}permissions:"
      indent += '  '
      entries.each do |name, (_, node)|
        level = scalar(node)
        unless name.match?(/\A[a-z]+(?:-[a-z]+)*\z/) && %w[read write none].include?(level)
          raise 'unsupported inherited permission'
        end
        addition << "#{indent}#{name}: #{level}"
      end
    end
    addition << "#{indent}actions: read"
    ending = lines.fetch(anchor.start_line).end_with?("\r\n") ? "\r\n" : "\n"
    lines.insert(anchor.start_line, *addition.map { |line| line + ending })
    STDOUT.write(lines.join)
  end
rescue KeyError, IndexError, Psych::Exception, RuntimeError => e
  abort "error: #{File.basename(file)}: #{e.message}"
end
RUBY
)" "$@"
}

rollout_repo() {
  local repo=$1 default_branch repo_dir remote_branch_sha short_sha title body workflows merge_allowed
  clone_repo "$repo"
  if [ "$ALLOW_DOWNGRADE" -eq 0 ] && ! pins_not_newer "$repo" "$repo_dir"; then return 0; fi
  workflows=$repo_dir/.github/workflows

  # A pr-ci caller cannot be detected reliably from text (a double-quoted YAML escape resolves to pr-ci.yml yet
  # evades any grep), and the pin bump below still rewrites it. So without a pr-ci reviewer, a strict review.yml is
  # the only test: every repo needs one.
  if [ "$PR_CI_HAS_REVIEWER" -eq 0 ] \
    && [ -z "$(callers "$PR_REVIEW_USES" "$workflows/review.yml" 2>/dev/null)" ]; then
    echo "error: would remove $repo's reviewer; run --add-review first" >&2
    return 1
  fi
  "$ROOT/scripts/update-shipyard-pins.sh" "$repo_dir" "$TARGET_SHA"
  if [ "$REVIEW_NEEDS_ACTIONS_READ" -eq 1 ]; then
    local workflow
    while IFS= read -r -d '' workflow; do
      review_actions_permissions check "$workflow" < "$workflow" || {
        echo "error: $repo: use owner-run --add-review to prepare the reviewer Actions read grant, or update a custom caller in a reviewed manual PR" >&2
        return 1
      }
    done < <(find "$workflows" -type f \( -name '*.yml' -o -name '*.yaml' \) -print0)
  fi

  if git -C "$repo_dir" diff --quiet -- .github/workflows; then
    # Nothing to push, so a pending rollout branch pinning another ref would stay open and armed.
    local pending=
    if [ -n "$remote_branch_sha" ]; then
      pending=$(pinned_refs "$repo_dir" "$remote_tracking_ref") \
        || { echo "error: $repo: cannot read its Shipyard pins" >&2; exit 1; }
    fi
    if [ -n "$pending" ] && [ "$pending" != "$TARGET_SHA" ]; then
      echo "error: $repo is already pinned to $TARGET_SHA but its pending $BRANCH branch pins ${pending//$'\n'/ }; close its PR and delete the branch first" >&2
      return 1
    fi
    echo "$repo is already pinned to $TARGET_SHA"
    return 0
  fi

  echo "$repo changes:"
  git -C "$repo_dir" diff --stat -- .github/workflows
  if [ "$DRY_RUN" -eq 1 ]; then
    return 0
  fi

  merge_allowed=$(gh api "repos/$repo" --jq '.allow_auto_merge == true and .allow_squash_merge == true')
  if [ "$merge_allowed" != true ]; then
    echo "error: $repo: the rollout requires Allow auto-merge and Allow squash merging in repository settings" >&2
    return 1
  fi

  short_sha=${TARGET_SHA:0:12}
  title="ci: update Shipyard workflows to $short_sha"
  body=$(printf '%s\n\n- Source: https://github.com/hwhh/shipyard/commit/%s\n- Target: exact commit `%s`\n- Scope: every `hwhh/shipyard` reusable-workflow reference under `.github/workflows`\n\nThis stable rollout branch is updated in place if a newer Shipyard merge lands before this PR is merged. GitHub squash merges after all required checks and reviews pass.\n' \
    'Automated Shipyard rollout.' "$TARGET_SHA" "$TARGET_SHA")
  commit_and_open_pr "$repo" "$repo_dir" "$default_branch" "$title" "$body" "ci: update Shipyard workflow pins to $short_sha"
}

# Remote prerequisites of the box reviewer; they need the owner's gh scopes, so this mode never runs in CI.
review_preflight() {
  local repo=$1 environment policies workflow=$WORK_ROOT/pr-review.yml
  fail() { echo "error: $repo: $1" >&2; return 1; }

  git -C "$SHIPYARD_GIT" show "$TARGET_SHA:.github/workflows/pr-review.yml" > "$workflow" \
    || fail "$TARGET_SHA has no .github/workflows/pr-review.yml"
  grep -qxF '    runs-on: [self-hosted, ci-fresh]' "$workflow" \
    || fail "$TARGET_SHA's pr-review.yml does not run on [self-hosted, ci-fresh]"
  # Use the caller shipped at the pin. Before #84 it used inherit; those immutable reviewers
  # bound their credentials directly in env/with, so emit only the named bindings they used.
  git -C "$SHIPYARD_GIT" show "$TARGET_SHA:templates/consumer-review.yml" | awk '
    FILENAME != "-" { if ($1 ~ /:$/ && $2 == "${{") used[$3] = 1; next }
    $0 == "    secrets: inherit" {
      print "    secrets:"
      n = split("CLAUDE_CODE_OAUTH_TOKEN SHIPYARD_APP_PRIVATE_KEY SHIPYARD_REVIEW_BROKER_TOKEN CONTEXT_REPO_TOKEN FIXER_TOKEN", names)
      for (i = 1; i <= n; i++) {
        ref = "secrets." names[i]
        if (ref in used) print "      " names[i] ": ${{ " ref " }}"
      }
      next
    }
    { print }
  ' "$workflow" - > "$WORK_ROOT/consumer-review.yml" ||
    fail "cannot read the reviewer secret contract at $TARGET_SHA"
  # Enrollment is checked on the scheduler even when no job needs a guest.
  printf '%s\n' "$repo" | ssh -o BatchMode=yes "$SHIPYARD_REVIEW_HOST" \
    'systemctl --user is-active --quiet shipyard-fresh-pool.service && ~/.local/lib/shipyard-pool/ci-fresh-pool.py ready' \
    || fail "fresh review pool cannot serve $repo"
  environment=$(gh api "repos/$repo/environments/review" 2>/dev/null) || fail "no environment review"
  jq -e '.deployment_branch_policy.custom_branch_policies == true' <<< "$environment" >/dev/null \
    || fail "environment review does not restrict deployments to custom branch policies"
  policies=$(gh api "repos/$repo/environments/review/deployment-branch-policies" --jq '[.branch_policies[] | {name, type}]' | jq -c .)
  jq -e '. == [{"name":"main","type":"branch"}]' <<< "$policies" >/dev/null \
    || fail "environment review deployment branches are $policies, want only the branch main"
  names_include() { # KIND NAME...
    local kind=$1 have name
    shift
    have=$(gh api --paginate "repos/$repo/environments/review/$kind" --jq ".${kind}[].name")
    for name in "$@"; do
      grep -qxF "$name" <<< "$have" || fail "environment review has no ${kind%s} $name"
    done
  }
  names_include secrets SHIPYARD_APP_PRIVATE_KEY SHIPYARD_REVIEW_BROKER_TOKEN
  # Historical immutable reviewers consume their own Claude credential. New reviewers use the broker.
  ! grep -qF "secrets.CLAUDE_CODE_OAUTH_TOKEN" "$workflow" || names_include secrets CLAUDE_CODE_OAUTH_TOKEN
  names_include variables SHIPYARD_APP_CLIENT_ID
  # A workflow that reads the policy repository and broker URL from the environment cannot review without them.
  for name in SHIPYARD_REVIEW_POLICY_REPO SHIPYARD_REVIEW_BROKER_URL; do
    ! grep -qF "vars.$name" "$workflow" || names_include variables "$name"
  done
}

add_review_repo() {
  local repo=$1 default_branch repo_dir remote_branch_sha workflows matches file job prompt ctx title body
  review_preflight "$repo"
  clone_repo "$repo"
  workflows=$repo_dir/.github/workflows

  if [ -e "$workflows/review.yml" ]; then
    if [ -n "$(callers "$PR_REVIEW_USES" "$workflows/review.yml")" ]; then
      local migrated=
      if [ "$REVIEW_NEEDS_ACTIONS_READ" -eq 1 ]; then
        migrated=$WORK_ROOT/review-migrated.yml
        review_actions_permissions migrate "$workflows/review.yml" \
          < "$workflows/review.yml" > "$migrated" || {
          echo "error: $repo: add actions: read to the existing review job in a reviewed manual PR" >&2
          return 1
        }
      fi
      if [ ! -s "$migrated" ]; then
        echo "$repo already has review.yml"
        return 0
      fi
      cat "$migrated" > "$workflows/review.yml"
      title="ci: grant Actions read access to the Shipyard reviewer"
      if [ "$DRY_RUN" -eq 1 ]; then
        git -C "$repo_dir" diff -- .github/workflows/review.yml
        return 0
      fi
      body='Adds Actions read access to the reviewer job to prepare for a Shipyard pin that reads CI results. Review and merge this permission change manually, then roll out the pin.'
      commit_and_open_pr "$repo" "$repo_dir" "$default_branch" "$title" "$body" "$title"
      return
    fi
    echo "error: $repo has a review.yml that does not call pr-review.yml; migrate it by hand" >&2
    return 1
  fi

  matches=$(callers "$PR_CI_USES" "$workflows")
  if [ -z "$matches" ] || [ "$(wc -l <<< "$matches" | tr -d ' ')" -ne 1 ]; then
    echo "error: $repo needs exactly one job calling pr-ci.yml, found: ${matches:-none}" >&2
    return 1
  fi
  file=${matches%%:*} line=${matches#*:}
  job=$(awk -v n="${line%%:*}" -F: 'NR < n && /^  [A-Za-z0-9_-]+:/ { key = $1 } NR == n { sub(/^ +/, "", key); print key; exit }' "$file")
  [ -n "$job" ] || { echo "error: $repo: cannot find the job key of the pr-ci caller in $file" >&2; return 1; }

  prompt=$WORK_ROOT/prompt ctx=$WORK_ROOT/context_repo mentioned=$WORK_ROOT/review_prompt_mentioned
  ctx_mentioned=$WORK_ROOT/context_repo_mentioned inline_with=$WORK_ROOT/inline_with
  : > "$prompt"; : > "$ctx"; : > "$mentioned"; : > "$ctx_mentioned"; : > "$inline_with"
  awk -v job="$job" -v prompt="$prompt" -v ctx="$ctx" -v mentioned="$mentioned" -v ctx_mentioned="$ctx_mentioned" -v inline_with="$inline_with" '
    $0 ~ "^  " job ":" { in_job = 1; next }
    in_job && /^  [A-Za-z0-9_-]+:/ { exit }
    in_prompt {
      if ($0 ~ /^[[:space:]]*$/) { blanks = blanks "\n"; next }
      match($0, /^ */)
      if (RLENGTH > 6) { printf "%s", blanks > prompt; blanks = ""; print > prompt; next }
      in_prompt = 0
    }
    # Whole-line comments (commented guidance in the template) are not keys; trailing comments still count.
    in_job && $0 !~ /^[[:space:]]*#/ && /review_prompt/ { print > mentioned }
    in_job && $0 !~ /^[[:space:]]*#/ && /context_repo/ { print > ctx_mentioned }
    in_job && /^    with:/ && !/^    with:([[:space:]]+#.*|[[:space:]]*)$/ { print > inline_with }
    in_job && /^      context_repo:/ { print > ctx }
    in_job && /^      review_prompt: \|[[:space:]]*$/ { in_prompt = 1; print > prompt }
  ' "$file"
  # An inline `with:` (a flow mapping) hides its keys from the block extraction, so they would be dropped silently.
  if [ -s "$inline_with" ]; then
    echo "error: $repo: job $job has an inline with: value; use a block mapping so review_prompt and context_repo can be copied" >&2
    return 1
  fi
  if [ -s "$ctx_mentioned" ] && [ ! -s "$ctx" ]; then
    echo "error: $repo: job $job mentions context_repo but not as a block key; it would be lost" >&2
    return 1
  fi
  # No review_prompt at all: the caller uses pr-ci.yml's default, which pr-review.yml's input matches, so emit none.
  # Any other mention that is not a copyable block (scalar, flow mapping, empty block) is still refused.
  if [ -s "$mentioned" ] && [ "$(wc -l < "$prompt" | tr -d ' ')" -le 1 ]; then
    echo "error: $repo: job $job has no review_prompt block" >&2
    return 1
  fi
  if grep -qF '${{' "$prompt"; then
    echo "error: $repo: review_prompt contains \${{; PR text must never be expanded into the reviewer's prompt" >&2
    return 1
  fi
  # YAML recognizes more line breaks than awk: copying them could escape the prompt block.
  if LC_ALL=C grep -qE $'[\001-\010\013-\037\177]|\302\205|\342\200[\250\251]' "$prompt"; then
    echo "error: $repo: review_prompt contains a YAML line break or control character" >&2
    return 1
  fi
  # review.yml runs on pull_request_target: validate literal owner/repo bytes, then emit only that value.
  # Copying quotes or comments could retain YAML escapes or CR-separated extra jobs.
  slug='[A-Za-z0-9-]+/[A-Za-z0-9._-]+'
  ctx_re="^      context_repo:[[:space:]]+(($slug)|\"$slug\"|'$slug')([[:space:]]*|[[:space:]]+#.*)\$"
  if [ -s "$ctx" ] && { [ "$(wc -l < "$ctx" | tr -d ' ')" -ne 1 ] || ! [[ $(cat "$ctx") =~ $ctx_re ]]; }; then
    echo "error: $repo: context_repo must be a plain owner/repo (optionally quoted, with a trailing comment); a pull_request_target caller must not let the PR choose the context repo" >&2
    return 1
  fi
  if [ -s "$ctx" ]; then
    local context_repo=${BASH_REMATCH[1]}
    context_repo=${context_repo//\"/}
    context_repo=${context_repo//\'/}
    printf '      context_repo: %s\n' "$context_repo" > "$ctx"
  fi

  {
    if [ -s "$prompt" ]; then
      sed -e '/^      review_prompt: |/,$d' -e "s/^  ci:\$/  $job:/" \
        -e "s|^    uses: .*|    uses: hwhh/shipyard/.github/workflows/pr-review.yml@$TARGET_SHA|" "$WORK_ROOT/consumer-review.yml"
      cat "$ctx" "$prompt"
    else
      # Without a prompt the template's `with:` and its EDIT comments no longer apply.
      sed -e '/^    with:/,$d' -e "s/^  ci:\$/  $job:/" \
        -e "s|^    uses: .*|    uses: hwhh/shipyard/.github/workflows/pr-review.yml@$TARGET_SHA|" "$WORK_ROOT/consumer-review.yml"
      if [ -s "$ctx" ]; then printf '    with:\n'; cat "$ctx"; fi
    fi
  } > "$workflows/review.yml"
  if [ "$REVIEW_NEEDS_ACTIONS_READ" -eq 1 ]; then
    review_actions_permissions check "$workflows/review.yml" < "$workflows/review.yml"
  fi
  git -C "$repo_dir" add -A
  [ "$(git -C "$repo_dir" diff --cached --name-only)" = .github/workflows/review.yml ] || {
    echo "error: $repo: the change is not exactly .github/workflows/review.yml" >&2
    return 1
  }

  title="ci: add the Shipyard base-branch reviewer (review.yml)"
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "$repo: would open '$title' from $BRANCH into $default_branch with .github/workflows/review.yml:"
    cat "$workflows/review.yml"
    return 0
  fi
  body=$(printf '%s\n\n- Source: https://github.com/hwhh/shipyard/commit/%s\n- Adds only `.github/workflows/review.yml`, calling `pr-review.yml` pinned to that exact commit; `%s` is untouched.\n- Auto-merge is not armed: a new `pull_request_target` workflow is not a pin bump, so review it and wait for its checks.\n' \
    'Adds the base-branch Shipyard reviewer, generated from templates/consumer-review.yml and this repo'"'"'s own review prompt.' "$TARGET_SHA" "${file#"$repo_dir"/}")
  commit_and_open_pr "$repo" "$repo_dir" "$default_branch" "$title" "$body" "ci: add review.yml calling Shipyard pr-review at ${TARGET_SHA:0:12}"
}

run_repo() {
  if [ "$ADD_REVIEW" -eq 1 ]; then add_review_repo "$1"; else rollout_repo "$1"; fi
}

if [ -n "$TARGET_REPO" ]; then
  run_repo "$TARGET_REPO"
else
  while IFS= read -r repo; do
    run_repo "$repo"
  done < <(jq -r '.[]' "$REGISTRY")
fi

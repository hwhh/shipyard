#!/usr/bin/env bash
# Onboard a repo to the shipyard pipeline — preset-driven, so the generated workflows are
# ~90% done (the right gate, deploy, force-triggers and gotchas for the stack baked in).
#
#   bootstrap-project.sh --path <repo-dir> --stack <preset> [options]
#
# Stacks:   python-uv | expo-npm | expo-yarn | java-gradle | static-cfpages | node-spa
#           swift-vapor | swift-spm
# Options:
#   --context-repo <owner/repo>   cross-repo review context (e.g. the backend a client calls)
#   --repo <owner/repo>           repository name (auto-detected from git remote otherwise)
#   --setup-ci <01-ssh> <02-ssh>  verify both disposable pools and provision the trusted Box02 CI runner
#   --setup-review                provision the owner's private repo's review environment
#   --enroll-source               enroll the protected broker identity with --setup-review
#   --require-group               require a pinned review group peer (with --setup-review)
#   --input NAME FILE             supply one missing review credential (with --setup-review)
#   --push                        commit on ci/shipyard-onboard, push, and open the onboarding PR
#
# Writes into <repo-dir>/.github/: workflows/pr.yml, workflows/review.yml, workflows/release.yml (or
# deploy.yml for static), workflows/auto-fix.yml, pull_request_template.md. See docs/ONBOARDING.md.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

PATH_DIR=""; STACK=""; CONTEXT_REPO=""; REPO=""; PUSH=0; SETUP_REVIEW=0
CI_HOST_01=""; CI_HOST_02=""
review_args=()
input_files=()
die() { echo "error: $*" >&2; exit 1; }
while [ $# -gt 0 ]; do case "$1" in
  --path) PATH_DIR="$2"; shift 2;;
  --stack) STACK="$2"; shift 2;;
  --context-repo) CONTEXT_REPO="$2"; shift 2;;
  --repo) REPO="$2"; shift 2;;
  --setup-ci)
    [[ -z $CI_HOST_01 && $# -ge 3 ]] || die "--setup-ci requires two SSH destinations"
    ssh_destination='^([a-zA-Z0-9_][a-zA-Z0-9_.-]*@)?[a-zA-Z0-9][a-zA-Z0-9_.-]*$'
    [[ $2 =~ $ssh_destination && $3 =~ $ssh_destination && $2 != "$3" ]] ||
      die "--setup-ci requires two distinct SSH aliases or user@host destinations"
    CI_HOST_01="$2"; CI_HOST_02="$3"; shift 3;;
  --setup-review) SETUP_REVIEW=1; shift;;
  --require-group|--enroll-source) review_args+=("$1"); shift;;
  --input) review_args+=(--input "${2:?missing credential name}" "${3:?missing credential file}"); input_files+=("$3"); shift 3;;
  --push) PUSH=1; shift;;
  *) echo "unknown arg: $1" >&2; exit 1;;
esac; done

if [[ $SETUP_REVIEW == 0 && ${#review_args[@]} != 0 ]]; then
  echo "error: review inputs and group checks require --setup-review" >&2; exit 1
fi
[ -n "$PATH_DIR" ] || { echo "error: --path <repo-dir> required" >&2; exit 1; }
[ -n "$STACK" ]    || { echo "error: --stack required (python-uv|expo-npm|expo-yarn|java-gradle|static-cfpages|node-spa|swift-vapor|swift-spm)" >&2; exit 1; }
checkout_root=$(git -C "$PATH_DIR" rev-parse --show-toplevel 2>/dev/null) \
  || { echo "error: $PATH_DIR is not a git work tree" >&2; exit 1; }
if ((${#input_files[@]})); then
  python3 -I "$ROOT/scripts/check-review-inputs.py" "$checkout_root" "${input_files[@]}"
fi
github_repo_from_url() {
  local url=$1
  case $url in
    https://github.com/*) url=${url#https://github.com/} ;;
    git@[g]ithub.com:*) url=${url#git@[g]ithub.com:} ;;
    ssh://git@[g]ithub.com/*) url=${url#ssh://git@[g]ithub.com/} ;;
    *) return 1 ;;
  esac
  printf '%s\n' "${url%.git}"
}
if [[ -n $CI_HOST_01 ]]; then
  [[ $(cd "$PATH_DIR" && pwd -P) == "$(cd "$checkout_root" && pwd -P)" ]] ||
    die "--setup-ci requires the checkout root"
  origin=$(git -C "$PATH_DIR" remote get-url origin) || die "cannot resolve checkout origin"
  origin=$(github_repo_from_url "$origin") || die "origin must be a github.com repository"
  [[ $origin =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$ && ${origin#*/} != . && ${origin#*/} != .. ]] ||
    die "origin must name a github.com repository"
  REPO=${REPO:-$origin}
  shopt -s nocasematch
  [[ $origin == "$REPO" ]] || die "checkout origin differs from --repo"
  if [[ $PUSH == 1 ]]; then
    push_url=$(git -C "$PATH_DIR" remote get-url --push --all origin | awk 'NR == 1 {print} END {exit NR != 1}') ||
      die "expected exactly one push destination"
    push_repo=$(github_repo_from_url "$push_url") || die "push destination must be the same github.com repository"
    [[ $push_repo == "$origin" ]] || die "push destination must be the same github.com repository"
  fi
  shopt -u nocasematch
  REPO=$(gh api --hostname github.com "repos/$REPO" | jq -er --arg repo "$REPO" '
    select((.full_name | ascii_downcase) == ($repo | ascii_downcase) and
      .private == true and .visibility == "private" and .archived == false and
      .default_branch == "main" and .permissions.admin == true) |
    .full_name
  ') || die "expected admin access to the named private, non-archived GitHub repository with default branch main"
else
  [ -n "$REPO" ] || REPO="$(git -C "$PATH_DIR" remote get-url origin 2>/dev/null | sed -E 's#.*github.com[:/]##; s#\.git$##')"
fi

shipyard_main_pattern=$'^([0-9a-f]{40})\trefs/heads/main$'
if ! shipyard_ref=$(git ls-remote --exit-code --refs https://github.com/hwhh/shipyard.git refs/heads/main) ||
   ! [[ "$shipyard_ref" =~ $shipyard_main_pattern ]]; then
  echo "error: could not resolve an exact commit for Shipyard main" >&2
  exit 1
fi
SHIPYARD_SHA=${BASH_REMATCH[1]}

pin_workflow() {
  sed -E "s|^(    uses: hwhh/shipyard/\.github/workflows/[a-z-]+\.yml)@main( +#.*)?$|\\1@$SHIPYARD_SHA|"
}

# Generate in isolation: the files emitted by this preset are exactly the paths to install and commit.
WF=$(mktemp -d)
trap 'rm -rf -- "$WF"' EXIT
ctx_line=""
if [ -n "$CONTEXT_REPO" ]; then
  # shellcheck disable=SC2016 # Emit the runtime variable literally into the caller YAML.
  ctx_line=$(printf '%s\n' \
    "      context_repo: $CONTEXT_REPO" \
    '      # If this consumer pins that repo, print the exact 40-character commit:' \
    '      # context_revision_command: |' \
    '      #   ./scripts/print-context-revision.sh' \
    '      # Paired PRs add an uncommented Depends-On: owner/repo#123 line to the PR body.' \
    '      # Run the consumer-specific deterministic check against $DEPENDENCY_DIR:' \
    '      # cross_repo_contract_command: |' \
    '      #   ./scripts/check-cross-repo-contract.sh "$DEPENDENCY_DIR"')
fi

pr_header() { cat > "$WF/pr.yml" <<YAML
# Generated by shipyard bootstrap (stack: $STACK). Tweak the EDIT lines for this repo.
name: pr
on:
  pull_request:
    types: [opened, synchronize, reopened, edited, closed]
permissions:
  contents: read
  # Must be a superset of what pr-ci.yml declares: a called workflow asking for a
  # permission the caller withheld fails the run at startup, before any job, with only
  # "this run likely failed because of a workflow file issue" to go on. packages:read
  # arrived in pr-ci with the NODE_AUTH_TOKEN work and every existing consumer was
  # hand-patched, so the generator kept emitting a caller that cannot start.
  packages: read
  pull-requests: write
  issues: write
jobs:
  ci:
    uses: hwhh/shipyard/.github/workflows/pr-ci.yml@$SHIPYARD_SHA
YAML
  case "$STACK" in
    expo-npm|expo-yarn|static-cfpages|node-spa)
      cat >> "$WF/pr.yml" <<'YAML'
    secrets:
      NODE_AUTH_TOKEN: ${{ secrets.GITHUB_TOKEN }}
YAML
      ;;
  esac
  cat >> "$WF/pr.yml" <<'YAML'
    with:
      ci_runs_on: '["self-hosted","ci-fresh"]'
YAML
}

case "$STACK" in
  python-uv)
    pr_header; cat >> "$WF/pr.yml" <<YAML
$ctx_line
      gate_command: |
        python3 -m venv "\$RUNNER_TEMP/shipyard-tools"
        export PATH="\$RUNNER_TEMP/shipyard-tools/bin:\$PATH"
        pip install --quiet --upgrade uv
        # EDIT: cd into your package dir if not at repo root
        uv run ruff check .
        uv run --all-extras pyright
        uv run --all-extras pytest -q
      semgrep_config: "p/python"
      review_prompt: |
        # EDIT: what this service is + top review priorities (correctness, security, data-loss).
YAML
    ;;
  expo-npm)
    pr_header; cat >> "$WF/pr.yml" <<YAML
$ctx_line
      node_version: "22.15.0"   # EDIT: match .nvmrc
      gate_command: |
        npm ci
        npm run lint
      semgrep_config: "p/typescript"
      review_prompt: |
        # EDIT: React Native app. Flag money/auth/crash bugs; RN has no error boundary so any
        # unhandled throw in a screen crashes the app — flag unguarded array access / non-null
        # assertions on network data / missing loading+error states.
YAML
    ;;
  expo-yarn)
    pr_header; cat >> "$WF/pr.yml" <<YAML
$ctx_line
      node_version: "22.15.0"   # EDIT: match .nvmrc; Yarn 4 via corepack needs Node 20+
      gate_command: |
        corepack enable
        yarn install --immutable
        yarn tsc --noEmit
        yarn lint
        yarn test --ci
      semgrep_config: "p/typescript"
      review_prompt: |
        # EDIT: React Native app. Money/auth/crash priorities (see expo-npm preset).
YAML
    ;;
  java-gradle)
    pr_header; cat >> "$WF/pr.yml" <<YAML
$ctx_line
      java_version: "21"   # EDIT: match .java-version / build.gradle languageVersion
      # Compile-only gate — broaden to './gradlew test' once CI has the test infra (testcontainers).
      gate_command: |
        ./gradlew compileJava compileTestJava --no-daemon
      semgrep_config: "p/java"
      review_prompt: |
        # EDIT: backend service. Priorities: correctness, security (authz on every endpoint),
        # money/idempotency if it moves money, reactive/concurrency races, API contracts.
YAML
    ;;
  static-cfpages|node-spa)
    pr_header; cat >> "$WF/pr.yml" <<YAML
$ctx_line
      node_version: "22.15.0"   # EDIT: match .nvmrc
      gate_command: |
        npm ci
        npm run build
      semgrep_config: "p/javascript"
      review_prompt: |
        # EDIT: what this site/app is + top review priorities.
YAML
    ;;
  swift-vapor)
    pr_header; cat >> "$WF/pr.yml" <<YAML
$ctx_line
      gate_runs_on: '["self-hosted","ci-fresh-vm"]'
      # Swift runs in the official container rather than on the runner: there is no
      # first-party setup-swift action, and the container is the deploy target anyway,
      # so the gate compiles against the same libc the service will actually run on.
      gate_command: |
        set -euo pipefail
        docker run --rm --user "\$(id -u):\$(id -g)" -e HOME=/tmp \\
          -v "\$PWD":/src -w /src \\
          swift:6.2-noble bash -c 'swift build && swift test'
      reject_floating_dependency_pins: true
      semgrep_config: "p/swift"
      review_prompt: |
        # EDIT: backend service. Priorities: correctness, security (authz on every route),
        # secret/PII leakage into logs, upstream error mapping, API contract drift.
YAML
    ;;
  swift-spm)
    pr_header; cat >> "$WF/pr.yml" <<YAML
$ctx_line
      # No compile gate: Swift for Apple platforms needs macOS, and GitHub-hosted macOS
      # minutes bill at a 10x multiplier on private repos (~200 min/month on the free
      # tier). The reviewer, Semgrep and the invariant guard still run on every PR.
      #
      # The light PR checks still use the shared Linux CI pool.
      # EDIT the runner labels if using an isolated self-hosted Mac, then enable ONE gate:
      gate_runs_on: '["macos-latest"]'        # or ["self-hosted","macos","ci"]
      #   SwiftPM package:  swift test
      #   xcodegen app:     brew install xcodegen && xcodegen generate &&
      #                     xcodebuild -scheme NAME -destination 'generic/platform=iOS Simulator' build
      gate_command: ""
      reject_floating_dependency_pins: true
      semgrep_config: "p/swift"
      review_prompt: |
        # EDIT: what this package/app is + top review priorities.
YAML
    ;;
  *) echo "error: unknown stack '$STACK'" >&2; exit 1;;
esac

case "$STACK" in
  expo-npm)
    pin_workflow > "$WF/release.yml" <<'YAML'
# Generated by shipyard bootstrap (expo-npm). Builds the production iOS app via EAS cloud.
name: release
on:
  push: { branches: [main] }
  workflow_dispatch:
    inputs:
      force_ios: { description: "Build even with no app-code change", type: boolean, default: true }
jobs:
  release:
    uses: hwhh/shipyard/.github/workflows/release-orchestrator.yml@main
    secrets:
      EXPO_TOKEN: ${{ secrets.EXPO_TOKEN }}
      NODE_AUTH_TOKEN: ${{ secrets.NODE_AUTH_TOKEN }}
    with:
      force_ios: ${{ github.event_name == 'workflow_dispatch' && inputs.force_ios }}
      paths_filters: |
        ios:
          - 'src/**'
          - 'assets/**'
          - 'app.config.*'
          - 'app.json'
          - 'eas.json'
          - 'package.json'
          - 'package-lock.json'
      ios_runs_on: '["self-hosted","ci-deploy-vm-02"]'
      ios_steps: |
        set -euo pipefail
        npm ci   # MUST install deps before eas build (it reads app config, which imports `expo`)
        eas build --platform ios --profile production --non-interactive --no-wait
        # NEVER auto-submit: `eas submit` to App Store/TestFlight stays a manual step.
YAML
    pin_workflow > "$WF/submit.yml" <<'YAML'
# Manual "Submit to TestFlight" button: Actions → submit-ios → Run workflow → tick confirm.
name: submit-ios
on:
  workflow_dispatch:
    inputs:
      confirm: { description: "Submit the LATEST iOS build to TestFlight?", type: boolean, default: false }
jobs:
  submit:
    if: ${{ inputs.confirm }}
    uses: hwhh/shipyard/.github/workflows/submit-ios.yml@main
    secrets:
      EXPO_TOKEN: ${{ secrets.EXPO_TOKEN }}
      NODE_AUTH_TOKEN: ${{ secrets.NODE_AUTH_TOKEN }}
    with:
      install_cmd: "npm ci"
YAML
    ;;
  expo-yarn)
    pin_workflow > "$WF/release.yml" <<'YAML'
# Generated by shipyard bootstrap (expo-yarn). Builds the production iOS app via EAS cloud.
name: release
on:
  push: { branches: [main] }
  workflow_dispatch:
    inputs:
      force_ios: { description: "Build even with no app-code change", type: boolean, default: true }
jobs:
  release:
    uses: hwhh/shipyard/.github/workflows/release-orchestrator.yml@main
    secrets:
      EXPO_TOKEN: ${{ secrets.EXPO_TOKEN }}
      NODE_AUTH_TOKEN: ${{ secrets.NODE_AUTH_TOKEN }}
    with:
      force_ios: ${{ github.event_name == 'workflow_dispatch' && inputs.force_ios }}
      ios_node_version: "22.15.0"   # EDIT: match .nvmrc
      paths_filters: |
        ios:
          - 'src/**'
          - 'app.json'
          - 'eas.json'
          - 'package.json'
          - 'yarn.lock'
      ios_runs_on: '["self-hosted","ci-deploy-vm-02"]'
      ios_steps: |
        set -euo pipefail
        corepack enable
        yarn install --immutable   # MUST install deps before eas build
        eas build --platform ios --profile production --non-interactive --no-wait
YAML
    pin_workflow > "$WF/submit.yml" <<'YAML'
# Manual "Submit to TestFlight" button: Actions → submit-ios → Run workflow → tick confirm.
name: submit-ios
on:
  workflow_dispatch:
    inputs:
      confirm: { description: "Submit the LATEST iOS build to TestFlight?", type: boolean, default: false }
jobs:
  submit:
    if: ${{ inputs.confirm }}
    uses: hwhh/shipyard/.github/workflows/submit-ios.yml@main
    secrets:
      EXPO_TOKEN: ${{ secrets.EXPO_TOKEN }}
      NODE_AUTH_TOKEN: ${{ secrets.NODE_AUTH_TOKEN }}
    with:
      node_version: "22.15.0"   # EDIT: match .nvmrc
      install_cmd: |
        corepack enable
        yarn install --immutable
YAML
    ;;
  static-cfpages)
    cat > "$WF/deploy.yml" <<'YAML'
# Generated by shipyard bootstrap (static-cfpages). Push → live on Cloudflare Pages.
# Needs CLOUDFLARE_API_TOKEN (Pages: Edit). Skips green until that secret is set.
name: deploy
on:
  push: { branches: [main] }
  workflow_dispatch:
jobs:
  deploy:
    environment: production
    runs-on: [self-hosted, ci-deploy-vm-02]
    env: { CF_API_TOKEN: '${{ secrets.CLOUDFLARE_API_TOKEN }}' }
    steps:
      - uses: actions/checkout@11d5960a326750d5838078e36cf38b85af677262 # v4
      - uses: actions/setup-node@49933ea5288caeca8642d1e84afbd3f7d6820020 # v4
        with: { node-version: 22 }
      - run: npm ci && npm run build
      - name: Deploy to Cloudflare Pages
        if: ${{ env.CF_API_TOKEN != '' }}
        uses: cloudflare/wrangler-action@v3
        with:
          apiToken: ${{ secrets.CLOUDFLARE_API_TOKEN }}
          accountId: __CLOUDFLARE_ACCOUNT_ID__   # EDIT: your CF account id (not a secret)
          command: pages deploy   # reads wrangler.toml for project + dist
      - name: Skip notice
        if: ${{ env.CF_API_TOKEN == '' }}
        run: echo "::warning::CLOUDFLARE_API_TOKEN not set — skipping deploy."
YAML
    ;;
  swift-spm)
    # No release workflow. A Swift package ships by git tag, and an Xcode app ships through
    # Xcode Cloud / TestFlight — neither is a push-to-main deploy, so generating one would
    # only be a file to delete.
    ;;
  python-uv|java-gradle|swift-vapor)
    pin_workflow > "$WF/release.yml" <<'YAML'
# Generated by shipyard bootstrap. On-prem deploy via the orchestrator + a self-hosted runner.
# This repo needs its OWN self-hosted runner on the box (see register-runner.sh) — on a USER
# account runners are repo-scoped. Then fill in the EDIT lines below.
name: release
on:
  push: { branches: [main] }
  workflow_dispatch:
    inputs:
      force_onprem: { description: "Deploy even with no matching change", type: boolean, default: true }
jobs:
  release:
    uses: hwhh/shipyard/.github/workflows/release-orchestrator.yml@main
    secrets: inherit
    with:
      force_onprem: ${{ github.event_name == 'repository_dispatch' || (github.event_name == 'workflow_dispatch' && inputs.force_onprem) }}
      paths_filters: |
        onprem:
          - '**'   # EDIT: narrow to the source/Docker paths that should trigger a deploy
      # EDIT (if there's a must-keep invariant): invariant_must_exist / invariant_forbidden.
      onprem_runs_on: '["self-hosted","onprem"]'   # this repo's own runner label
      onprem_steps: |
        set -euo pipefail
        cd __DEPLOY_PATH__        # EDIT: checkout path on the box, e.g. ~/app
        git pull --ff-only
        # EDIT: your deploy command. Gotchas we've hit: docker compose profiles need
        #   --profile <name>, and ${VAR} interpolation needs --env-file <path>.
        docker compose up -d --build
        # EDIT: liveness/healthcheck; nonzero exit triggers onprem_rollback below.
      onprem_rollback: |
        set -euo pipefail
        cd __DEPLOY_PATH__ && docker compose up -d   # relaunch last-good
YAML
    ;;
  node-spa)
    cat > "$WF/release.yml" <<'YAML'
# Generated by shipyard bootstrap (node-spa). If this SPA is bundled into ANOTHER repo's
# deploy (e.g. built into a backend image), it can't deploy itself — trigger that repo's
# deploy instead. Needs DEPLOY_DISPATCH_TOKEN (Contents R+W on the target repo).
name: release
on:
  push:
    branches: [main]
    paths: ['src/**', 'public/**', 'index.html', 'package.json', 'package-lock.json', 'vite.config.*']
  workflow_dispatch:
jobs:
  trigger:
    environment: production
    runs-on: [self-hosted, ci-deploy-vm-02]
    steps:
      - name: Trigger the backend's on-prem deploy
        env: { GH_TOKEN: '${{ secrets.DEPLOY_DISPATCH_TOKEN }}' }
        run: |
          if [ -z "$GH_TOKEN" ]; then echo "::warning::DEPLOY_DISPATCH_TOKEN not set — skipping."; exit 0; fi
          gh api -X POST repos/__TARGET_REPO__/dispatches -f event_type=deploy-onprem   # EDIT target repo
YAML
    ;;
esac

# review.yml: the base-branch reviewer caller, carrying this stack's review prompt (the last key of the pr.yml above).
{
  sed '/^      review_prompt: |/,$d' "$ROOT/templates/consumer-review.yml"
  [ -z "$CONTEXT_REPO" ] || printf '      context_repo: %s\n' "$CONTEXT_REPO"
  sed -n '/^      review_prompt: |/,$p' "$WF/pr.yml"
} | pin_workflow > "$WF/review.yml"

cp "$ROOT/templates/auto-fix.yml" "$WF/auto-fix.yml"

# PyYAML is not in the stdlib and a Homebrew python is externally managed, so it is absent
# as often as not; macOS always ships a ruby with psych. Fall back rather than skip — an
# unparseable workflow otherwise fails on GitHub instead of here.
if python3 -c "import yaml" 2>/dev/null; then
  yaml_check() { python3 -c "import yaml,sys; yaml.safe_load(open(sys.argv[1]))" "$1"; }
elif command -v ruby >/dev/null 2>&1; then
  yaml_check() { ruby -ryaml -e "YAML.unsafe_load_file(ARGV[0]) rescue YAML.load_file(ARGV[0])" "$1"; }
else
  echo "warning: no YAML parser (python3+pyyaml or ruby) — skipping validation" >&2
  yaml_check() { :; }
fi
for f in "$WF"/*.yml; do yaml_check "$f" \
  || { echo "error: generated $f is invalid YAML" >&2; exit 1; }; done

if [[ $PUSH == 1 ]]; then
  if [[ -n $CI_HOST_01 ]] &&
     ! git -C "$PATH_DIR" show-ref --verify --quiet refs/heads/ci/shipyard-onboard &&
     git -C "$PATH_DIR" show-ref --verify --quiet refs/remotes/origin/ci/shipyard-onboard; then
    git -C "$PATH_DIR" checkout --track -b ci/shipyard-onboard refs/remotes/origin/ci/shipyard-onboard
  else
    git -C "$PATH_DIR" checkout -b ci/shipyard-onboard 2>/dev/null || git -C "$PATH_DIR" checkout ci/shipyard-onboard
  fi
fi
workflow_dir="$PATH_DIR/.github/workflows"
generated=()
for dir in "$PATH_DIR/.github" "$workflow_dir"; do
  [[ ! -L $dir && ( ! -e $dir || -d $dir ) ]] || die "invalid workflow directory"
done
for f in "$WF"/*.yml; do
  dest=.github/workflows/${f##*/}
  [[ ! -L "$PATH_DIR/$dest" && ( ! -e "$PATH_DIR/$dest" || -f "$PATH_DIR/$dest" ) ]] || { echo "error: invalid workflow destination: $dest" >&2; exit 1; }
  if [[ -n $CI_HOST_01 && -f "$PATH_DIR/$dest" ]] && ! cmp -s "$f" "$PATH_DIR/$dest"; then
    die "existing $dest differs from bootstrap output. Keep the existing workflow and reconcile it before rerunning --setup-ci."
  fi
  generated+=("$dest")
done

if [[ -n $CI_HOST_01 ]]; then
  printf '%s\n' "$REPO" | ssh -o BatchMode=yes "$CI_HOST_01" \
    'systemctl --user is-active --quiet shipyard-fresh-pool.service && ~/.local/lib/shipyard-pool/ci-fresh-pool.py ready' \
    || die "the installed Box01 pool cannot serve $REPO"
  if [[ $STACK == swift-vapor ]]; then
    # Docker jobs require the fingerprint the worker actually boots.
    ssh -o BatchMode=yes "$CI_HOST_01" 'bash -se' <<'CHECK_IMAGE' || die "the installed Box01 Docker VM image is unavailable or invalid"
set -o pipefail
fp=$(cat ~/.config/shipyard-fresh/vm-image)
[[ $fp =~ ^[a-f0-9]{64}$ ]] || exit 1
incus query "/1.0/images/$fp" | jq -e --arg fp "$fp" \
  '.fingerprint == $fp and .type == "virtual-machine" and .architecture == "x86_64"' >/dev/null
CHECK_IMAGE
  fi
  # All presets install the auto-fixer, including Swift SPM which has no release workflow.
  printf '%s\n' "$REPO" | ssh -o BatchMode=yes "$CI_HOST_02" \
    'systemctl --user is-active --quiet shipyard-deploy-pool.service && ~/.local/lib/shipyard-deploy-pool/ci-fresh-pool.py --deploy ready' \
    || die "the installed Box02 deploy pool cannot serve $REPO"
  "$ROOT/scripts/register-runner.sh" "$REPO" "$CI_HOST_02" --ensure --guest ci-build-02 --labels self-hosted,linux,x64,ci-main-02
fi
mkdir -p "$workflow_dir"
for dest in "${generated[@]}"; do
  if [[ -z $CI_HOST_01 ]]; then
    cp "$WF/${dest##*/}" "$PATH_DIR/$dest"
    continue
  fi
  target="$PATH_DIR/$dest"
  if [[ -e $target || -L $target ]]; then
    [[ ! -L $target && -f $target ]] && cmp -s "$WF/${dest##*/}" "$target" ||
      die "existing $dest changed during setup. Keep the existing workflow and reconcile it before rerunning --setup-ci."
  else
    (set -o noclobber; cat "$WF/${dest##*/}" > "$target")
  fi
done
template=.github/pull_request_template.md
if [[ ! -e "$PATH_DIR/$template" && ! -L "$PATH_DIR/$template" ]]; then
  cp "$ROOT/templates/pull_request_template.md" "$PATH_DIR/$template"
fi
# A previous generate-only run can leave the shipped template untracked.
if [[ -f "$PATH_DIR/$template" && ! -L "$PATH_DIR/$template" ]] &&
   cmp -s "$ROOT/templates/pull_request_template.md" "$PATH_DIR/$template"; then
  generated+=("$template")
fi

echo "✔ Generated into $PATH_DIR/.github/ (stack: $STACK):"
ls "$WF" | sed 's/^/    workflows\//'
echo "    pull_request_template.md"
[ -n "$CONTEXT_REPO" ] && echo "  cross-repo context: $CONTEXT_REPO"

if [[ $SETUP_REVIEW == 1 ]]; then
  "$ROOT/scripts/setup-review-environment.sh" --path "$PATH_DIR" --repo "$REPO" \
    ${review_args[@]+"${review_args[@]}"}
fi

if [ "$PUSH" = 1 ]; then
  git -C "$PATH_DIR" add -- "${generated[@]}"
  if [[ -z $CI_HOST_01 ]] || ! git -C "$PATH_DIR" diff --cached --quiet -- "${generated[@]}"; then
    git -C "$PATH_DIR" commit --only -q -m "ci: onboard to shipyard pipeline ($STACK)" \
      -m "Co-Authored-By: Claude <noreply@anthropic.com>" -- "${generated[@]}"
  fi
  git -C "$PATH_DIR" push -u origin ci/shipyard-onboard
  pr_repo="$REPO"
  existing_pr=""
  if [[ -n $CI_HOST_01 ]]; then
    pr_repo="github.com/$REPO"
    existing_pr=$(gh api --hostname github.com --paginate -X GET "repos/$REPO/pulls" \
      -f state=open -f base=main -f head="${REPO%%/*}:ci/shipyard-onboard" |
      jq -r --arg repo "$REPO" '.[] | select(.head.repo.full_name == $repo) | .html_url')
  fi
  if [[ -n $existing_pr ]]; then
    printf 'Onboarding PR already open: %s\n' "$existing_pr"
  else
    gh pr create -R "$pr_repo" --base main --head ci/shipyard-onboard \
      --title "ci: onboard to shipyard pipeline" \
      --body "Adds Shipyard PR checks and on-prem review, plus release and the optional auto-fixer. The reviewer starts once review.yml is on the default branch." || [[ -z $CI_HOST_01 ]]
  fi
fi

cat <<NEXT

Finalize ($REPO) — see docs/ONBOARDING.md:
  1. Edit the EDIT lines in .github/workflows/* (gate, deploy path/command, versions, review_prompt).
  2. Set release credentials in the repository's production environment, restricted to its default branch:
       expo-*         → EXPO_TOKEN
       static-cfpages → CLOUDFLARE_API_TOKEN
       node-spa       → DEPLOY_DISPATCH_TOKEN
     Optional repository credentials:
       auto-fixer     → FIXER_TOKEN (Contents R+W + Pull requests R+W) and CLAUDE_CODE_OAUTH_TOKEN
     For an approved private build dependency, see "Private build dependencies" in docs/ONBOARDING.md.
     Verify the protected review environment with:
       scripts/setup-review-environment.sh --path "$PATH_DIR" --repo "$REPO" --check
     Use the same command without --check to set it up. See docs/ONBOARDING.md for credential inputs.
     Before enabling these workflows, enroll their exact events and job names in the installed Box02
     policy and verify both pools. See the preset enrollment table in docs/ONBOARDING.md.
  3. Open + MERGE the onboarding PR ($([ "$PUSH" = 1 ] && echo "opened above" || echo "commit the generated files and open a PR")).
       (The on-prem reviewer starts once review.yml is on the default branch.)
  4. scripts/setup-ruleset.sh $REPO --allow-auto-merge   # run AFTER step 3
     Confirm squash merging is enabled for future Shipyard pin rollouts.
  5. on-prem deploy?  scripts/register-runner.sh $REPO <ssh-host>   # this repo's own runner
  6. Add this repo to your consumer roster (SHIPYARD_CONSUMERS_FILE) and grant the rollout token access.
     See docs/CONSUMER_ROLLOUT.md.
  7. (optional) ~/Projects/ai-skills/install.sh   # open-pr / review-loop / iso-runtime skills
NEXT

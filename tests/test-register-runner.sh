#!/usr/bin/env bash
set -euo pipefail
export RH=/home/runner

ROOT=${SHIPYARD_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
export FIXTURE_ROOT="$scratch/fixture" REMOTE_HOME="$scratch/remote" CALLS="$scratch/calls"
mkdir -p "$scratch/bin" "$FIXTURE_ROOT/bin" "$REMOTE_HOME"
export PATH="$scratch/bin:$PATH"

cat > "$scratch/bin/gh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf 'gh %s\n' "$*" >> "$CALLS"
case "$*" in
  'api --hostname github.com repos/hwhh/app-40') cat "$REPO_METADATA" ;;
  'api --hostname github.com --paginate repos/hwhh/app-40/actions/runners') cat "$RUNNER_PAGES" ;;
  *registration-token*) printf 'fixture-registration-token-not-real\n' ;;
  *actions/runners*)
    [ "${RUNNER_API_ERROR:-0}" = 0 ] || exit 23
    printf '%s\n' "${EXISTING_RUNNER:-}"
    ;;
  *releases/latest*) printf 'v2.999.0\n' ;;
  'pr list -R github.com/hwhh/app-40 --base main --head ci/shipyard-onboard --json url --jq .[0].url // empty')
    cat "$FORK_ONBOARDING_PR" "$ONBOARDING_PR" | sed -n '1p' ;;
  'api --hostname github.com --paginate -X GET repos/hwhh/app-40/pulls -f state=open -f base=main -f head=hwhh:ci/shipyard-onboard')
    jq -Rn '[inputs | {html_url: ., head: {repo: {full_name: "hwhh/app-40"}}}]' < "$ONBOARDING_PR" ;;
  'pr create -R github.com/hwhh/app-40 --base main --head ci/shipyard-onboard '*)
    printf '%s\n' 'https://github.com/hwhh/app-40/pull/10' > "$ONBOARDING_PR" ;;
  *) exit 24 ;;
esac
SH
cat > "$scratch/bin/ssh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ $1 != -o ]] || { test "$2" = BatchMode=yes; shift 2; }
host=$1
shift
printf 'ssh\n' >> "$CALLS"
if [[ -n ${BOOTSTRAP_HOSTS:-} ]]; then
  if [[ "$1" == 'systemctl --user is-active --quiet shipyard-fresh-pool.service && ~/.local/lib/shipyard-pool/ci-fresh-pool.py ready' ]]; then
    read -r repo
    printf 'pool ready %s %s\n' "$host" "$repo" >> "$CALLS"
    [[ $host == app-38 && $repo == hwhh/app-40 && ${POOL_READY:-1} == 1 && $host != "${FAIL_HOST:-}" ]]
    exit
  fi
  if [[ "$1" == 'systemctl --user is-active --quiet shipyard-deploy-pool.service && ~/.local/lib/shipyard-deploy-pool/ci-fresh-pool.py --deploy ready' ]]; then
    read -r repo
    printf 'deploy ready %s %s\n' "$host" "$repo" >> "$CALLS"
    [[ $host == ops@192.0.2.2 && $repo == hwhh/app-40 && ${DEPLOY_READY:-1} == 1 && $host != "${FAIL_HOST:-}" ]]
    exit
  fi
  printf 'ssh host %s\n' "$host" >> "$CALLS"
  [[ $host != "${FAIL_HOST:-}" ]] || exit 255
  REMOTE_HOME="$BOOTSTRAP_HOSTS/$host"
  export REMOTE_HOME
fi
if [[ "$1" == *'setsid bash'* ]]; then
  printf 'legacy-start\n' >> "$CALLS"
  exit 0
fi
env HOME="$REMOTE_HOME" bash -c "$1"
SH
cat > "$scratch/bin/curl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
: > runner.tgz
SH
cat > "$scratch/bin/tar" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
cp -R "$FIXTURE_ROOT/." .
SH
cat > "$FIXTURE_ROOT/config.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
test "${ACTIONS_RUNNER_INPUT_TOKEN:-}" = fixture-registration-token-not-real
for arg in "$@"; do
  test "$arg" != --token
  test "$arg" != fixture-registration-token-not-real
done
if [[ " $* " == *' ci,ci-review '* ]]; then
  test -x runsvc.sh
  for service in shipyard-review-*.service; do test -f "$service"; done
fi
printf '%s\n' "$@" > config.args
printf '%s\n' "$HOME" > config-home
printf 'configured\n' > .runner
SH
cat > "$FIXTURE_ROOT/bin/runsvc.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
# Stands in for `incus exec`: logs the flags, then runs the script like a guest-side bash would.
# svc.sh install leaves the unit name in .service; the root `sh -c` drop-in script runs against a fake /etc.
cat > "$scratch/bin/incus" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
all=$*
if [[ $1 == query && -n ${BOOTSTRAP_IMAGE:-} ]]; then
  jq -n --arg fp "${2##*/}" --arg type "$BOOTSTRAP_IMAGE" \
    '{fingerprint:$fp,type:$type,architecture:"x86_64"}'
  exit
fi
printf 'incus %s\n' "$*" >> "$CALLS"
if [[ " $* " == *' -- ./svc.sh install runner '* ]]; then
  dir=${all#*--cwd "$RH"/}; dir=${dir%% *}
  echo "actions.runner.$dir.service" > "$REMOTE_HOME/$dir/.service"
fi
if [[ -n ${BOOTSTRAP_HOSTS:-} && " $* " == *' -- ./svc.sh start '* ]]; then
  dir=${all#*--cwd "$RH"/}; dir=${dir%% *}
  conf="$REMOTE_HOME/$dir/config.args"
  name=$(grep -A1 -Fx -- --name "$conf" | tail -1)
  labels=$(grep -A1 -Fx -- --labels "$conf" | tail -1)
  # GitHub reports the built-in runner labels with canonical platform casing.
  labels=${labels/linux/Linux}; labels=${labels/x64/X64}
  jq -nc --arg name "$name" --arg labels "$labels" --arg status "${RUNNER_START_STATUS:-online}" \
    '{runners:[{name:$name,status:$status,labels:($labels|split(",")|map({name:.}))}]}' >> "$RUNNER_PAGES"
fi
if [[ " $* " == *' -- sh -c '* ]]; then
  dir=${all#*--cwd "$RH"/}; dir=${dir%% *}
  for last; do :; done
  last=${last//\/etc\/systemd\/system/$REMOTE_HOME/systemd}; last=${last// -o runner -g runner/}
  (cd "$REMOTE_HOME/$dir" && bash -c "$last")
fi
if [[ " $* " == *' --user 1000 --group 1000 --cwd /home/runner --env HOME=/home/runner -- bash -c '* ]]; then
  for last; do :; done
  env HOME="$REMOTE_HOME" bash -c "$last"
fi
SH
cat > "$scratch/bin/sleep" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
test "$*" = 5
if [[ ${ONLINE_AFTER_SLEEP:-0} == 1 ]]; then
  jq -c '.runners[].status = "online"' "$RUNNER_PAGES" > "$RUNNER_PAGES.next"
  mv "$RUNNER_PAGES.next" "$RUNNER_PAGES"
fi
SH
printf '#!/usr/bin/env bash\nprintf "systemctl %%s\\n" "$*" >> "$CALLS"\n' > "$scratch/bin/systemctl"
chmod +x "$scratch/bin/"* "$FIXTURE_ROOT/config.sh" "$FIXTURE_ROOT/bin/runsvc.sh"

register() {
  bash "$ROOT/scripts/register-runner.sh" hwhh/app-40 example-host "$@"
}
reject() {
  if register "$@" > "$scratch/rejected.out" 2>&1; then
    echo "registration unexpectedly accepted: $*" >&2
    exit 1
  fi
}

register --prepare-review-service --name review-01 --dir runner-one > "$scratch/review.out"
register --prepare-review-service --name review-02 --dir runner-two > "$scratch/review-two.out"
for pair in 'review-01 runner-one' 'review-02 runner-two'; do
  read -r name directory <<< "$pair"
  runner="$REMOTE_HOME/$directory"
  unit="$runner/shipyard-review-app-40-$name.service"
  test -x "$runner/runsvc.sh"
  test -d "$runner/.home"
  test -d "$runner/_work-$name"
  test "$(cat "$runner/config-home")" = "$runner/.home"
  grep -Fx -- 'ci,ci-review' "$runner/config.args" >/dev/null
  if grep -Fx -- --replace "$runner/config.args" >/dev/null; then exit 1; fi
  grep -Fx "User=$(id -un)" "$unit" >/dev/null
  grep -Fx "WorkingDirectory=$runner" "$unit" >/dev/null
  grep -Fx "ExecStart=$runner/runsvc.sh" "$unit" >/dev/null
  grep -Fx "Environment=HOME=$runner/.home" "$unit" >/dev/null
  grep -Fx 'PrivateTmp=yes' "$unit" >/dev/null
  grep -Fx 'KillMode=process' "$unit" >/dev/null
  grep -Fx 'KillSignal=SIGTERM' "$unit" >/dev/null
  grep -Fx 'TimeoutStopSec=5min' "$unit" >/dev/null
  grep -Fx 'Restart=always' "$unit" >/dev/null
  grep -Fx 'WantedBy=multi-user.target' "$unit" >/dev/null
done
grep -F 'Activate with:' "$scratch/review.out" >/dev/null
if grep -Fx legacy-start "$CALLS" >/dev/null; then exit 1; fi

reject --prepare-review-service --name another-name --dir runner-one
EXISTING_RUNNER=review-01 reject --prepare-review-service --name review-01 --dir untouched
test ! -e "$REMOTE_HOME/untouched"
RUNNER_API_ERROR=1 reject --prepare-review-service --name fresh --dir api-failed
test ! -e "$REMOTE_HOME/api-failed"
for invalid in . .. -bad 'bad name' 'bad;name'; do
  reject --prepare-review-service --name "$invalid"
  reject --prepare-review-service --name fresh --dir "$invalid"
done
reject --prepare-review-service --name fresh --labels ci,ci-review,app-38
if bash "$ROOT/scripts/register-runner.sh" 'bad;owner/repo' example-host \
  --prepare-review-service --name fresh > "$scratch/invalid-repo.out" 2>&1; then exit 1; fi

register --name legacy --dir legacy > "$scratch/legacy.out"
grep -Fx -- --replace "$REMOTE_HOME/legacy/config.args" >/dev/null
grep -Fx 'self-hosted,onprem' "$REMOTE_HOME/legacy/config.args" >/dev/null
grep -Fx legacy-start "$CALLS" >/dev/null
test ! -e "$REMOTE_HOME/legacy/runsvc.sh"
register --guest ci-build-01 --name build-app-40 --dir guest-dir --labels self-hosted,linux,x64,ci,app-38 > "$scratch/guest.out"
grep -Fx self-hosted,linux,x64,ci,app-38 "$REMOTE_HOME/guest-dir/config.args" >/dev/null
flags='incus exec ci-build-01 --user 1000 --group 1000 --cwd /home/runner --env HOME=/home/runner -- bash -c'
test "$(grep -cF "$flags" "$CALLS")" = 2
# the runner's .NET libraries go in before the token is fetched for config.sh, which fails without them
deps=$(grep -nFx "incus exec ci-build-01 --cwd $RH/guest-dir -- ./bin/installdependencies.sh" "$CALLS" | cut -d: -f1)
test -n "$deps" && test "$deps" -lt "$(grep -n registration-token "$CALLS" | tail -1 | cut -d: -f1)"
grep -Fx "incus exec ci-build-01 --cwd $RH/guest-dir -- ./svc.sh install runner" "$CALLS" >/dev/null
grep -Fx "incus exec ci-build-01 --cwd $RH/guest-dir -- ./svc.sh start" "$CALLS" >/dev/null
grep -Fx build-app-40 "$REMOTE_HOME/guest-dir/config.args" >/dev/null
if grep -F fixture-registration-token-not-real "$CALLS" >/dev/null; then exit 1; fi
# every guest listener restarts when its supervisor dies; a build one gets nothing more, a review one
# its own HOME and PrivateTmp, all before it starts
restart="$(printf '[Service]\nRestart=always\nRestartSec=5s')"
test "$(cat "$REMOTE_HOME/systemd/actions.runner.guest-dir.service.d/restart.conf")" = "$restart"
test "$(ls "$REMOTE_HOME/systemd/actions.runner.guest-dir.service.d")" = restart.conf
test ! -e "$REMOTE_HOME/guest-dir/.home"
register --guest ci-build-01 --name review-guest --dir guest-review --labels self-hosted,Linux,X64,ci,ci-review > "$scratch/guest-review.out"
dropin="$REMOTE_HOME/systemd/actions.runner.guest-review.service.d/review.conf"
test "$(cat "$dropin")" = "$(printf '[Service]\nEnvironment=HOME=%s/guest-review/.home\nPrivateTmp=yes' "$RH")"
test "$(cat "$REMOTE_HOME/systemd/actions.runner.guest-review.service.d/restart.conf")" = "$restart"
test -d "$REMOTE_HOME/guest-review/.home"
start=$(grep -nFx "incus exec ci-build-01 --cwd $RH/guest-review -- ./svc.sh start" "$CALLS" | cut -d: -f1)
build_start=$(grep -nFx "incus exec ci-build-01 --cwd $RH/guest-dir -- ./svc.sh start" "$CALLS" | cut -d: -f1)
# the drop-ins are loaded (one daemon-reload each) between a listener's install and its start
for pair in "guest-dir:$build_start" "guest-review:$start"; do
  install=$(grep -nFx "incus exec ci-build-01 --cwd $RH/${pair%%:*} -- ./svc.sh install runner" "$CALLS" | cut -d: -f1)
  test "$(grep -nFx 'systemctl daemon-reload' "$CALLS" | cut -d: -f1 | awk -v a="$install" -v b="${pair#*:}" '$1 > a && $1 < b' | wc -l | tr -d " ")" = 1
done
register --guest ci-build-01 --dir guest-default --labels ci,app-38 > "$scratch/guest-default.out"
grep -Fx ci-build-01-app-40 "$REMOTE_HOME/guest-default/config.args" >/dev/null

before=$(wc -l < "$CALLS")
reject --guest 'x;rm -rf ~' --labels ci
grep -F 'invalid guest instance' "$scratch/rejected.out" >/dev/null
reject --guest Upper --labels ci
grep -F 'invalid guest instance' "$scratch/rejected.out" >/dev/null
reject --guest x --prepare-review-service --name fresh
grep -F -- '--guest cannot be combined with --prepare-review-service' "$scratch/rejected.out" >/dev/null
reject --guest x --name no-labels
reject --guest '' --name empty --labels ci
reject --guest x --name deploy --labels self-hosted,ONPREM
test "$(wc -l < "$CALLS")" = "$before"

# Exercise the new bootstrap through Git, GitHub and SSH boundaries. The first
# runner is visible only on a later API page when the second box fails to connect.
# shellcheck source=tests/fixtures/bootstrap-git.sh
source "$ROOT/tests/fixtures/bootstrap-git.sh"
export BOOTSTRAP_HOSTS="$scratch/hosts" RUNNER_PAGES="$scratch/runner-pages"
export REPO_METADATA="$scratch/repo-metadata" ONBOARDING_PR="$scratch/onboarding-pr"
export FORK_ONBOARDING_PR="$scratch/fork-onboarding-pr"
host01=app-38
host02=ops@192.0.2.2
mkdir -p "$BOOTSTRAP_HOSTS/$host01" "$BOOTSTRAP_HOSTS/$host02"
checkout="$scratch/checkout"
git init -q -b main "$checkout"
git -C "$checkout" remote add origin ssh://git@""github.com/hwhh/app-40.git
git -C "$checkout" -c user.name=Fixture -c user.email=fixture@example.test commit -q --allow-empty -m base
printf '%s\n' '{"runners":[]}' > "$RUNNER_PAGES"
printf '%s\n' '{"full_name":"hwhh/app-40","private":true,"visibility":"private","archived":false,"default_branch":"main","permissions":{"admin":true}}' > "$REPO_METADATA"
cp "$REPO_METADATA" "$scratch/private-repo"
touch "$ONBOARDING_PR" "$FORK_ONBOARDING_PR"
bootstrap() {
  bash "$ROOT/scripts/bootstrap-project.sh" --path "$checkout" --stack "${BOOTSTRAP_STACK:-python-uv}" "$@"
}
bootstrap_reject() {
  if bootstrap "$@" > "$scratch/bootstrap-rejected.out" 2>&1; then
    echo "bootstrap unexpectedly accepted: $*" >&2
    exit 1
  fi
}
runner_writes() { awk '/^incus exec|registration-token/ { n++ } END { print n+0 }' "$CALLS"; }
writes=$(runner_writes)
ssh_before=$(grep -cFx ssh "$CALLS")
bootstrap_reject --setup-ci "$host01" --push
bootstrap_reject --setup-ci "$host01" 'host;true'
bootstrap_reject --setup-ci "$host01" "$host01"
bootstrap_reject --setup-ci "$host01" "$host02" --repo hwhh/other
git -C "$checkout" remote set-url origin https://elsewhere.example/github.com/hwhh/app-40.git
bootstrap_reject --setup-ci "$host01" "$host02"
git -C "$checkout" remote set-url origin git@""github.com:hwhh/app-40.git
git -C "$checkout" remote set-url --push origin git@""github.com:hwhh/other.git
bootstrap_reject --setup-ci "$host01" "$host02" --push
git -C "$checkout" remote set-url --push origin git@""github.com:hwhh/app-40.git
git -C "$checkout" remote set-url --add --push origin git@""github.com:hwhh/other.git
bootstrap_reject --setup-ci "$host01" "$host02" --push
git -C "$checkout" config --unset-all remote.origin.pushurl
for change in '.private = false | .visibility = "public"' '.visibility = "internal"' \
  '.archived = true' '.default_branch = "develop"' '.permissions.admin = false' '.full_name = "hwhh/other"'; do
  jq "$change" "$scratch/private-repo" > "$REPO_METADATA"
  bootstrap_reject --setup-ci "$host01" "$host02"
done
cp "$scratch/private-repo" "$REPO_METADATA"
test "$(grep -cFx ssh "$CALLS")" = "$ssh_before"
test "$(runner_writes)" = "$writes"
test ! -e "$checkout/.github"

home01="$BOOTSTRAP_HOSTS/$host01/actions-runner-app-40"
home02="$BOOTSTRAP_HOSTS/$host02/actions-runner-app-40"
POOL_READY=0 bootstrap_reject --setup-ci "$host01" "$host02"
test ! -e "$home01" && test ! -e "$home02" && test ! -e "$checkout/.github"
# A project may already use another job name for the same workflow path.
(
  checkout="$scratch/existing-dispatch"
  git clone -q "$scratch/checkout" "$checkout"
  git -C "$checkout" remote set-url origin git@""github.com:hwhh/app-40.git
  mkdir -p "$checkout/.github/workflows"
  printf '%s\n' 'jobs:' '  trigger-onprem:' '    runs-on: [self-hosted, ci-deploy-vm-02]' > "$checkout/.github/workflows/release.yml"
  cp "$checkout/.github/workflows/release.yml" "$scratch/original-dispatch.yml"
  before_ssh=$(grep -cFx ssh "$CALLS")
  BOOTSTRAP_STACK=node-spa bootstrap_reject --setup-ci "$host01" "$host02"
  cmp "$scratch/original-dispatch.yml" "$checkout/.github/workflows/release.yml"
  test ! -e "$checkout/.github/workflows/auto-fix.yml"
  test "$(grep -cFx ssh "$CALLS")" = "$before_ssh"
)
# Even the preset without a release emits an isolated auto-fixer.
DEPLOY_READY=0 BOOTSTRAP_STACK=swift-spm bootstrap_reject --setup-ci "$host01" "$host02"
grep -Fx "deploy ready $host02 hwhh/app-40" "$CALLS" >/dev/null
test "$(runner_writes)" = "$writes"
test ! -e "$checkout/.github"
image_dir="$BOOTSTRAP_HOSTS/$host01/.config/shipyard-fresh"
mkdir -p "$image_dir"
echo malformed > "$image_dir/vm-image"
BOOTSTRAP_STACK=swift-vapor BOOTSTRAP_IMAGE=virtual-machine bootstrap_reject --setup-ci "$host01" "$host02"
printf '%064d\n' 1 > "$image_dir/vm-image"
BOOTSTRAP_STACK=swift-vapor BOOTSTRAP_IMAGE=container bootstrap_reject --setup-ci "$host01" "$host02"
test ! -e "$home01" && test ! -e "$home02" && test ! -e "$checkout/.github"
FAIL_HOST=$host02 bootstrap_reject --setup-ci "$host01" "$host02"
test ! -e "$home01" && test ! -e "$home02" && test ! -e "$checkout/.github"
tokens=$(grep -c 'registration-token' "$CALLS")
RUNNER_START_STATUS=offline ONLINE_AFTER_SLEEP=1 bootstrap --setup-ci "$host01" "$host02" > "$scratch/bootstrap.out"
jq -es 'any(.[].runners[]; .name == "ci-build-02-app-40" and .status == "online")' "$RUNNER_PAGES" >/dev/null
test ! -e "$home01"
test "$(grep -c 'registration-token' "$CALLS")" = "$((tokens+1))"
grep -Fx 'ci-build-02-app-40' "$home02/config.args" >/dev/null
grep -Fx 'self-hosted,linux,x64,ci-main-02' "$home02/config.args" >/dev/null
if grep -Fx -- --replace "$home02/config.args" >/dev/null; then exit 1; fi
test -f "$checkout/.github/workflows/pr.yml"
writes=$(runner_writes)
bootstrap --setup-ci "$host01" "$host02" > "$scratch/bootstrap.out"
test "$(runner_writes)" = "$writes"

# Use a separate clean worktree to verify the real Swift image gate permits a valid local VM.
(
  checkout="$scratch/swift-checkout"
  git clone -q "$scratch/checkout" "$checkout"
  git -C "$checkout" remote set-url origin git@""github.com:hwhh/app-40.git
  BOOTSTRAP_STACK=swift-vapor BOOTSTRAP_IMAGE=virtual-machine bootstrap --setup-ci "$host01" "$host02" > "$scratch/swift.out"
  test -f "$checkout/.github/workflows/pr.yml"
)
cp "$RUNNER_PAGES" "$scratch/healthy-runners"
for change in '.status = "offline"' '.labels += [{name:"app-38"}]' \
  '.labels += [{name:"onprem"}]' '.name = "ci-build-02-App-40"'; do
  jq -c "(.runners[] | select(.name == \"ci-build-02-app-40\")) |= ($change)" "$scratch/healthy-runners" > "$RUNNER_PAGES"
  bootstrap_reject --setup-ci "$host01" "$host02"
  test "$(runner_writes)" = "$writes"
done
# A directory left before registration needs inspection. The claim must refuse
# before fetching a token or touching any of that directory's original files.
jq -c '.runners |= map(select(.name != "ci-build-02-app-40"))' "$scratch/healthy-runners" > "$RUNNER_PAGES"
cp "$home02/config.args" "$scratch/runner-config"
tokens=$(grep -c 'registration-token' "$CALLS")
bootstrap_reject --setup-ci "$host01" "$host02"
cmp "$home02/config.args" "$scratch/runner-config"
test "$(grep -c 'registration-token' "$CALLS")" = "$tokens"
cp "$scratch/healthy-runners" "$RUNNER_PAGES"

git init -q --bare -b main "$scratch/push.git"
git -C "$checkout" push -q "$scratch/push.git" main
export BOOTSTRAP_TEST_PUSH_DESTINATION="$scratch/push.git"
# A started service that stays offline must leave workflows and the PR unpublished.
(
  export BOOTSTRAP_HOSTS="$scratch/offline-hosts" RUNNER_PAGES="$scratch/offline-runners"
  mkdir -p "$BOOTSTRAP_HOSTS/$host01" "$BOOTSTRAP_HOSTS/$host02"
  printf '%s\n' '{"runners":[]}' > "$RUNNER_PAGES"
  checkout="$scratch/offline"
  git clone -q -c user.name=Fixture -c user.email=fixture@example.test "$scratch/push.git" "$checkout"
  git -C "$checkout" remote set-url origin git@""github.com:hwhh/app-40.git
  RUNNER_START_STATUS=offline bootstrap_reject --setup-ci "$host01" "$host02" --push
  jq -es 'any(.[].runners[]; .name == "ci-build-02-app-40" and .status == "offline")' "$RUNNER_PAGES" >/dev/null
  test ! -e "$checkout/.github"
  test ! -s "$ONBOARDING_PR"
  test -z "$(git --git-dir="$scratch/push.git" branch --list ci/shipyard-onboard)"
)
git -C "$checkout" config user.name Fixture
git -C "$checkout" config user.email fixture@example.test
writes=$(runner_writes)
# A fork can already have an open PR from a branch with the same name.
printf '%s\n' 'https://github.com/hwhh/app-40/pull/9' > "$FORK_ONBOARDING_PR"
bootstrap --setup-ci "$host01" "$host02" --push > "$scratch/bootstrap.out" 2>&1
if [[ ! -s $ONBOARDING_PR ]]; then
  cat "$scratch/bootstrap.out" >&2
  echo 'bootstrap skipped creating the same-repository PR when only a fork PR existed' >&2
  exit 1
fi
head=$(git --git-dir="$scratch/push.git" rev-parse ci/shipyard-onboard)
bootstrap --setup-ci "$host01" "$host02" --push > "$scratch/bootstrap.out" 2>&1
grep -Fx "Onboarding PR already open: $(cat "$ONBOARDING_PR")" "$scratch/bootstrap.out" >/dev/null
test "$(git --git-dir="$scratch/push.git" rev-parse ci/shipyard-onboard)" = "$head"
test "$(grep -c '^gh pr create ' "$CALLS")" = 1
test "$(runner_writes)" = "$writes"

workflow="$checkout/.github/workflows/pr.yml"
printf '%s\n' '# local gate changes' >> "$workflow"
cp "$workflow" "$scratch/edited-pr.yml"
bootstrap_reject --setup-ci "$host01" "$host02" --push
cmp "$workflow" "$scratch/edited-pr.yml"
test "$(git --git-dir="$scratch/push.git" rev-parse ci/shipyard-onboard)" = "$head"
test "$(runner_writes)" = "$writes"

checkout="$scratch/retry"
git clone -q -c user.name=Fixture -c user.email=fixture@example.test "$scratch/push.git" "$checkout"
git -C "$checkout" remote set-url origin git@""github.com:hwhh/app-40.git
test "$(git -C "$checkout" rev-parse refs/remotes/origin/ci/shipyard-onboard)" = "$head"
test -z "$(git -C "$checkout" branch --list ci/shipyard-onboard)"
# Give a wrongly recreated onboarding commit a different identity.
GIT_COMMITTER_NAME=Fresh-clone bootstrap --setup-ci "$host01" "$host02" --push > "$scratch/bootstrap.out" 2>&1 ||
  { cat "$scratch/bootstrap.out" >&2; exit 1; }
test "$(git -C "$checkout" rev-parse HEAD)" = "$head"
test "$(git -C "$checkout" rev-parse --symbolic-full-name '@{upstream}')" = refs/remotes/origin/ci/shipyard-onboard
test "$(git --git-dir="$scratch/push.git" rev-parse ci/shipyard-onboard)" = "$head"
test "$(grep -c '^gh pr create ' "$CALLS")" = 1
test "$(runner_writes)" = "$writes"

echo 'runner registration: isolated services, guest wrapping, fresh-pool onboarding, safe reruns and refusals passed'

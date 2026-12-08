#!/usr/bin/env bash
# Register a per-repo self-hosted runner on a box, over SSH.
#
# WHY per-repo: on a GitHub USER account (not an org) self-hosted runners are scoped to a
# single repo — they cannot be shared. So each repo that deploys to the same box gets its
# own runner instance. (If you move to an org, use org-level runner groups instead.)
#
# By default this mirrors the hand-rolled pattern shipyard uses: a dedicated
# ~/actions-runner-<slug> directory, kept alive by an @reboot cron + nohup.
#
#   register-runner.sh <owner/repo> <ssh-host> [--name NAME] [--labels L1,L2] [--dir DIR]
#     [--prepare-review-service | --guest INSTANCE [--ensure]]
#
# Defaults: labels "self-hosted,onprem"; name "<box>-<repo-slug>"; dir "actions-runner-<repo-slug>".
# --guest INSTANCE runs every step inside that Incus VM on the box, as its uid-1000 `runner` user
# (guest root installs the runner's dependencies and service), so the runner has no access to the host. It needs
# --labels, which may not include onprem. With the ci-review label the service also gets its own HOME and /tmp,
# as --prepare-review-service does on the host.
# --ensure accepts an online guest listener with the exact name and labels or starts a new one
# and waits for it to come online.
# It refuses an offline, mismatched or partially configured listener instead of replacing it.
# The registration token is fetched via gh and piped over stdin — never printed, never on a
# command line (kept out of shell history and the box's process list).
set +x
set -euo pipefail
RUNNER_HOME=/home/runner

REPO="${1:?usage: register-runner.sh <owner/repo> <ssh-host> [opts]}"
HOST="${2:?need an ssh host, e.g. sysmgr@box.example.com}"; shift 2
NAME=""; LABELS="self-hosted,onprem"; DIR=""; PREPARE_REVIEW_SERVICE=0; LABELS_SET=0; GUEST=""; ENSURE=0
while [ $# -gt 0 ]; do case "$1" in
  --name)   NAME="$2";   shift 2;;
  --labels) LABELS="$2"; LABELS_SET=1; shift 2;;
  --dir)    DIR="$2";    shift 2;;
  --prepare-review-service) PREPARE_REVIEW_SERVICE=1; shift;;
  --guest)  GUEST="$2";  [ -n "$GUEST" ] || { echo "--guest needs an instance" >&2; exit 1; }; shift 2;;
  --ensure) ENSURE=1; shift;;
  *) echo "unknown arg: $1" >&2; exit 1;;
esac; done
if [[ $ENSURE == 1 && -z $GUEST ]]; then
  echo "--ensure requires --guest" >&2
  exit 1
fi
if [ -n "$GUEST" ]; then
  [[ "$GUEST" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || { echo "invalid guest instance: $GUEST" >&2; exit 1; }
  [ "$PREPARE_REVIEW_SERVICE" -eq 0 ] || { echo "--guest cannot be combined with --prepare-review-service" >&2; exit 1; }
  [[ ",$(echo "$LABELS" | tr '[:upper:]' '[:lower:]')," != *,onprem,* ]] ||
    { echo "--guest needs --labels without the deploy-only onprem label (the default)" >&2; exit 1; }
fi

api=(gh api)
SLUG="$(echo "${REPO##*/}" | tr '[:upper:]' '[:lower:]')"
if [ "$PREPARE_REVIEW_SERVICE" -eq 1 ]; then
  [ -n "$NAME" ] || { echo "--prepare-review-service requires --name" >&2; exit 1; }
  [ "$LABELS_SET" -eq 0 ] || { echo "--prepare-review-service fixes labels to ci,ci-review; omit --labels" >&2; exit 1; }
  [[ "$REPO" =~ ^[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+$ ]] || { echo "invalid repository: $REPO" >&2; exit 1; }
  [[ "$NAME" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || { echo "invalid review runner name: $NAME" >&2; exit 1; }
  LABELS="ci,ci-review"
  [ -n "$DIR" ] || DIR="actions-runner-$SLUG-$NAME"
  [[ "$DIR" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || { echo "invalid review runner directory: $DIR" >&2; exit 1; }
  WORK="_work-$NAME"
  UNIT="shipyard-review-$SLUG-$NAME.service"

  EXISTING_NAMES=$("${api[@]}" --paginate "repos/$REPO/actions/runners" --jq '.runners[].name')
  if grep -Fxq "$NAME" <<< "$EXISTING_NAMES"; then
    echo "refusing existing GitHub runner: $NAME" >&2
    exit 1
  fi
  # shellcheck disable=SC2029
  ssh "$HOST" "set -euo pipefail
    if [ -e \"\$HOME/$DIR/.runner\" ] || [ -e \"\$HOME/$DIR/.credentials\" ]; then
      echo 'refusing already configured runner directory: ~/$DIR' >&2
      exit 1
    fi"
else
  [ -n "$NAME" ] || NAME="$(echo "${GUEST:-$HOST}" | sed 's/.*@//; s/[^a-zA-Z0-9]/-/g')-$SLUG"
  [ -n "$DIR" ]  || DIR="actions-runner-$SLUG"
  WORK="_work"
fi

runner_state() {
  "${api[@]}" --paginate "repos/$REPO/actions/runners" | jq -ers --arg name "$NAME" --arg labels "$LABELS" '
    if length == 0 or any(.[]; (.runners | type) != "array") then error("invalid runner list") else . end |
    (($labels | ascii_downcase | split(",")) + ["self-hosted", "linux", "x64"] | unique) as $want |
    [.[].runners[] | select((.name | ascii_downcase) == ($name | ascii_downcase))] |
    if length == 0 then "missing"
    elif length != 1 or .[0].name != $name or
      ([.[0].labels[].name | ascii_downcase] | sort) != $want then "conflict"
    elif .[0].status == "online" then "ready"
    elif .[0].status == "offline" then "offline"
    else "conflict"
    end
  '
}

if [[ $ENSURE == 1 ]]; then
  ssh_destination='^([a-zA-Z0-9_][a-zA-Z0-9_.-]*@)?[a-zA-Z0-9][a-zA-Z0-9_.-]*$'
  [[ $HOST =~ $ssh_destination &&
     $REPO =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$ && ${REPO#*/} != . && ${REPO#*/} != .. &&
     $NAME =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ && $DIR =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ &&
     $LABELS =~ ^[A-Za-z0-9_-]+(,[A-Za-z0-9_-]+)*$ ]] ||
    { echo "invalid runner host, repository, name, directory or labels" >&2; exit 1; }
  api+=(--hostname github.com)
  export GH_DEBUG='' GH_PROMPT_DISABLED=1
  state=$(runner_state)
  case "$state" in
    ready) echo "Runner $NAME is already online with the expected labels"; exit 0;;
    offline|conflict)
      echo "refusing existing runner $NAME: check its status, exact name and labels in $REPO" >&2
      exit 1;;
  esac
fi

# remote SCRIPT: run on the box, or as the runner user inside the guest. stdin passes through.
GUEST_EXEC="incus exec $GUEST --user 1000 --group 1000 --cwd /home/runner --env HOME=/home/runner --"
remote() {
  if [ -z "$GUEST" ]; then ssh "$HOST" "$1"; else ssh "$HOST" "$GUEST_EXEC bash -c $(printf '%q' "$1")"; fi
}

VER=$("${api[@]}" repos/actions/runner/releases/latest --jq .tag_name | sed 's/^v//')
echo "Registering runner $VER on $HOST:~/$DIR"
echo "  repo=$REPO  name=$NAME  labels=$LABELS"

# 1) download + extract the runner
mkdir_flags="-p"
if [[ $ENSURE == 1 ]]; then
  mkdir_flags=""
fi
remote "set -euo pipefail
  mkdir $mkdir_flags \"\$HOME/$DIR\" || {
    echo 'cannot create runner directory: inspect ~/$DIR on $HOST ($GUEST) before rerunning' >&2
    exit 1
  }
  cd \"\$HOME/$DIR\"
  if [ ! -x ./config.sh ]; then
    curl -fsSL -o runner.tgz https://github.com/actions/runner/releases/download/v$VER/actions-runner-linux-x64-$VER.tar.gz
    tar xzf runner.tgz && rm -f runner.tgz
  fi
  echo '  binary ready'"

if [ -n "$GUEST" ]; then
  # as guest root: the cloud image lacks the runner's .NET libraries (libicu), so config.sh would fail
  ssh "$HOST" "incus exec $GUEST --cwd $RUNNER_HOME/$DIR -- ./bin/installdependencies.sh >/dev/null && echo '  dependencies ready'"
fi

if [ "$PREPARE_REVIEW_SERVICE" -eq 1 ]; then
  # shellcheck disable=SC2029
  ssh "$HOST" "set -euo pipefail
    cd \"\$HOME/$DIR\"
    RUNNER_ROOT=\"\$PWD\"
    RUNNER_USER=\"\$(id -un)\"
    mkdir -p '$WORK' .home
    install -m 0755 bin/runsvc.sh runsvc.sh
    printf '%s\n' \
      '[Unit]' \
      'Description=GitHub Actions review runner $NAME' \
      'After=network-online.target' \
      'Wants=network-online.target' \
      '' \
      '[Service]' \
      'Type=simple' \
      \"User=\$RUNNER_USER\" \
      \"WorkingDirectory=\$RUNNER_ROOT\" \
      \"ExecStart=\$RUNNER_ROOT/runsvc.sh\" \
      \"Environment=HOME=\$RUNNER_ROOT/.home\" \
      'PrivateTmp=yes' \
      'KillMode=process' \
      'KillSignal=SIGTERM' \
      'TimeoutStopSec=5min' \
      'Restart=always' \
      'RestartSec=5' \
      '' \
      '[Install]' \
      'WantedBy=multi-user.target' > '$UNIT'
    echo '  service unit prepared: ~/$DIR/$UNIT'"
fi

# 2) register (short-lived token via stdin; never echoed)
CONFIG_HOME=""
# shellcheck disable=SC2016
[ "$PREPARE_REVIEW_SERVICE" -eq 0 ] || CONFIG_HOME='HOME="$PWD/.home"'
replace=""
if [[ $PREPARE_REVIEW_SERVICE == 0 && $ENSURE == 0 ]]; then
  replace=--replace
fi
REG=$("${api[@]}" -X POST "repos/$REPO/actions/runners/registration-token" --jq .token)
printf '%s\n' "$REG" | remote "set -euo pipefail
  cd \"\$HOME/$DIR\"
  IFS= read -r T
  $CONFIG_HOME \
    ACTIONS_RUNNER_INPUT_TOKEN=\"\$T\" ./config.sh --url https://github.com/$REPO \
    --name '$NAME' --labels '$LABELS' --work '$WORK' --unattended \
    $replace >/dev/null
  echo '  registered'"
unset REG

if [ "$PREPARE_REVIEW_SERVICE" -eq 1 ]; then
  ACTIVATE="sudo install -m 0644 \"\$HOME/$DIR/$UNIT\" \"/etc/systemd/system/$UNIT\" && sudo systemctl daemon-reload && sudo systemctl enable --now \"$UNIT\""
  printf 'Activate with:\n  ssh -t %q %q\n' "$HOST" "$ACTIVATE"
elif [ -n "$GUEST" ]; then
  # 3) systemd service inside the guest, installed by guest root for the runner user
  RUNNER_EXEC="incus exec $GUEST --cwd $RUNNER_HOME/$DIR --"
  ssh "$HOST" "$RUNNER_EXEC ./svc.sh install runner"
  # svc.sh names the unit in .service. restart.conf revives a listener whose supervisor died; the
  # host's build units had it by hand. A review listener also gets its own HOME and PrivateTmp, since
  # concurrent review jobs write settings under HOME and use a fixed /tmp buffer.
  DROPIN="set -eu
    d=/etc/systemd/system/\$(cat .service).d
    mkdir -p \"\$d\"
    printf '%s\\n' '[Service]' 'Restart=always' 'RestartSec=5s' > \"\$d/restart.conf\""
  if [[ ",$LABELS," == *,ci-review,* ]]; then
    DROPIN+="
    install -d -o runner -g runner .home
    printf '%s\\n' '[Service]' 'Environment=HOME=$RUNNER_HOME/$DIR/.home' 'PrivateTmp=yes' > \"\$d/review.conf\""
  fi
  DROPIN+="
    systemctl daemon-reload"
  ssh "$HOST" "$RUNNER_EXEC sh -c $(printf '%q' "$DROPIN")"
  ssh "$HOST" "$RUNNER_EXEC ./svc.sh start"
else
  # 3) start detached + persist across reboots (idempotent cron line)
  # shellcheck disable=SC2029
  ssh "$HOST" "set -euo pipefail
    cd \"\$HOME/$DIR\"
    setsid bash -c 'cd \"\$HOME/$DIR\" && exec ./run.sh >> runner.log 2>&1' </dev/null >/dev/null 2>&1 &
    if ! crontab -l 2>/dev/null | grep -qF '$DIR'; then
      ( crontab -l 2>/dev/null; echo '@reboot cd \$HOME/$DIR && nohup ./run.sh >> \$HOME/$DIR/runner.log 2>&1 &' ) | crontab -
      echo '  @reboot cron added'
    fi
    sleep 4
    pgrep -af Runner.Listener | grep -q '$DIR' && echo '  runner started' || echo '  WARN: listener not detected — check ~/$DIR/runner.log'"
fi

if [[ $ENSURE == 1 ]]; then
  for ((attempt=1; attempt<=24; attempt++)); do
    state=$(runner_state)
    case "$state" in
      ready) echo "Runner $NAME is online with the expected labels"; exit 0;;
      conflict)
        echo "runner $NAME has unexpected GitHub registration details in $REPO" >&2
        exit 1;;
    esac
    ((attempt == 24)) || sleep 5
  done
  echo "runner $NAME did not come online in $REPO. Inspect its service in $GUEST on $HOST before rerunning." >&2
  exit 1
fi

echo "Verify online:  gh api repos/$REPO/actions/runners --jq '.runners[]|\"\(.name): \(.status)\"'"

#!/usr/bin/env bash
# Real worker entry points with synthetic GitHub, Incus and broker process boundaries.
set -euo pipefail
export RH=/home/runner
umask 077
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf -- "$T"' EXIT
export S="$T/s" CALLS="$T/calls" FRESH_CFG_DIR="$T/cfg" FRESH_CLOCK="$T/clock" FRESH_POLL_SECONDS=1
export ADMIN_TOKEN=synthetic-admin BROKER_TOKEN=synthetic-broker BROKER_KEY=synthetic-key JIT_CFG=synthetic-jit
export NAME=fresh-pool-123-aabbcc
REPO=hwhh/app-16
CLAIM=$T/claim
SCRIPT=$ROOT/scripts/ci-fresh-job.sh
mkdir "$T/bin"
export PATH="$T/bin:$PATH"
openssl genrsa -out "$T/queue-app.pem" 2048 2>/dev/null
cat > "$T/clock" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = boot ]; then cat "$S/boot" 2>/dev/null || echo boot-a; exit; fi
if [ -f "$S/fixed-time" ]; then cat "$S/fixed-time"; exit; fi
n=$(cat "$S/clock" 2>/dev/null || echo 0)
echo $((n + ${FAKE_TICK:-300})) | tee "$S/clock"
SH
cat > "$T/bin/sleep" <<'SH'
#!/usr/bin/env bash
echo "sleep $*" >> "$CALLS"
if [ "$1" = 60 ] && [ -e "$S/after_pickup" ]; then
  jq -f "$S/after_pickup" "$S/reg" > "$S/reg.tmp" && mv "$S/reg.tmp" "$S/reg" || exit 1
fi
echo x >> "$S/sleeps"
[ "$(wc -l < "$S/sleeps")" -lt 200 ] || { touch "$S/unknown"; exit 1; }
exec /bin/sleep 0.03
SH
cat > "$T/bin/lscpu" <<'SH'
#!/usr/bin/env bash
[[ $* == "-p=CPU --online" ]] || exit 1
printf '%s\n' '# CPU' 0 2 4 6 8 10 "${FAKE_CPU_ROW:-# end}"
SH
cat > "$T/bin/id" <<'SH'
#!/usr/bin/env bash
[ "$*" = -u ] && echo "${FAKE_UID:-1000}"
SH
cat > "$T/bin/head" <<'SH'
#!/usr/bin/env bash
[ -z "${FAKE_HEAD_FAIL:-}" ] || { printf trunc; cat > /dev/null; exit 1; }
exec /usr/bin/head "$@"
SH
cat > "$T/bin/incus" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
echo "incus $*" >> "$CALLS"
C=$S/c
[ -z "${FAKE_FAIL_CMD:-}" ] || [[ "$*" != "$FAKE_FAIL_CMD"* ]] || { echo "Error: injected failure" >&2; exit 1; }
unknown() { echo "fake incus: unexpected $*" >&2; touch "$S/unknown"; exit 2; }
if [ "$1" != exec ]; then  # a read from a non-/dev/null stdin hangs over non-interactive ssh
  [ "$(ls -Li /dev/fd/0 | awk '{print $1}')" = "$(ls -Li /dev/null | awk '{print $1}')" ] || { echo "stdin is not /dev/null: $*" >&2; touch "$S/unknown"; exit 2; }
fi
need() { [ -e "$C/$1" ] || { echo "Error: Instance not found" >&2; exit 1; }; }
case "$1 ${2:-} ${3:-}" in
  "network get ci-fresh0") [ -z "${FAKE_GW_BAD:-}" ] || { echo "Error: network not found" >&2; exit 1; }; echo "198.51.100.1/24" ;;
  "list --all-projects --format")
    [ "$4" = json ] || unknown "$@"
    echo "${FAKE_ALL_PROJECTS:-${FAKE_INVENTORY:-[]}}" ;;
  "list --format json")
    [ -z "${FAKE_LIST_FAIL:-}" ] || exit 1
    [ -z "${FAKE_INVENTORY:-}" ] || { echo "$FAKE_INVENTORY"; exit; }
    out='[]'
    for f in "$C"/*; do
      [ -e "$f" ] || continue
      out=$(jq -c --arg n "$(basename "$f")" --arg s "$(cat "$f")" --arg r "$(cat "$S/owners/${f##*/}" 2>/dev/null || true)" '. + [{name:$n,status:$s,config:{"user.shipyard.repository":$r}}]' <<< "$out")
    done
    echo "$out" ;;
  "stop --force "*)
    need "$3"
    if [ -n "${FAKE_STOP_FAIL_RE:-}" ] && [[ "$3" =~ $FAKE_STOP_FAIL_RE ]]; then echo "Error: stop failed" >&2; exit 1; fi
    [ "$(cat "$C/$3")" = Running ] || { echo "Error: The instance is already stopped" >&2; exit 1; }
    echo Stopped > "$C/$3" ;;
  "delete "*)
    d=$2; [ "$d" != --force ] || d=$3
    need "$d"
    [ -z "${FAKE_DELETE_FAIL:-}" ] || exit 1
    rm "$C/$d" ;;
  "init shipyard-fresh "*|"init $VM_IMAGE "*)
    mkdir -p "$C" "$S/auth"
    echo "${!#}" | sed 's/^user.shipyard.repository=//' > "$S/owners/$3"
    echo Stopped > "$C/$3"
    [ ! -e "$S/auth_template" ] || cp "$S/auth_template" "$S/auth/$3" ;;
  "config device set"|"config device add") need "$4" ;;
  "start "*) need "$2"; echo Running > "$C/$2" ;;
  "wait $NAME agent") need "$2"; [ "$4" = --timeout ] ;;
  "exec $NAME --")
    need "$2"
    if [ "$4" = cloud-init ]; then [ "$*" = "exec $NAME -- cloud-init status --wait" ]; exit; fi
    [[ "$4" = /bin/sh && "$5" = -c && "$6" = *"/usr/bin/pgrep -x Runner.Worker"* ]] || unknown "$@"
    [ ! -e "$S/probe_unavailable" ] || exit 1
    [ ! -e "$S/probe_error" ] || { rm "$S/probe_error"; exit 1; }
    if [ -e "$S/active-worker" ]; then echo busy; touch "$S/busy-probed"; else echo idle; fi ;;
  "exec "*)
    need "$2"
    if [ "$*" = "exec $2 --user 1000 --group 1000 -- tee $RH/.npmrc" ]; then  # the cache's user config
      cat | tee "$S/npmrc"
      exit
    fi
    cat > "$S/exec_stdin"
    [ -z "${FAKE_EXEC_FAIL:-}" ] || { echo "Error: runner failed" >&2; exit 1; }
    while [ ! -e "$S/job_done" ]; do
      [ "$(cat "$C/$2")" = Running ] || { echo stopped > "$S/exec_end"; exit 137; }
      /bin/sleep 0.02
    done
    echo done > "$S/exec_end" ;;
  "file pull "*)
    n=${3%%/*}; need "$n"
    [ "$(cat "$C/$n")" = Stopped ] || { echo "Error: pull from a running guest" >&2; exit 1; }
    [ -z "${FAKE_PULL_FAIL:-}" ] || { echo "Error: connection refused" >&2; exit 1; }
    [ "$3" = "$n$RH/.codex/auth.json" ] && [ "$4" = - ] || unknown "$@"
    [ -e "$S/auth/$n" ] || { echo "Error: file does not exist" >&2; exit 1; }
    if [ -n "${FAKE_PULL_BIG:-}" ]; then  # a hostile guest: dies of SIGPIPE unless the reader takes all 3 MB
      head -c 3000000 /dev/zero | tr '\0' x
      touch "$S/pull_complete"
    else
      cat "$S/auth/$n"
    fi ;;
  *) unknown "$@" ;;
esac
SH
cat > "$T/bin/curl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [ "${!#}" = https://api.github.com/app/installations/7/access_tokens ]; then
  # The App mint: a signed JWT on stdin and a one-repository Administration write request.
  # The reader passes curl only PATH, so this boundary finds the test state from its own path.
  echo "github POST access_tokens" >> "${0%/bin/curl}/calls"
  [[ $(cat) =~ ^Authorization:\ Bearer\ [A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$ ]] || exit 22
  args=("$@"); body=""
  for i in "${!args[@]}"; do [ "${args[$i]}" != --data-binary ] || body=${args[$((i + 1))]}; done
  jq -e '. == {repositories:["app-16"],permissions:{administration:"write"}}' <<< "$body" > /dev/null || exit 22
  expires=$(python3 -c 'import datetime as d; print((d.datetime.now(d.timezone.utc) + d.timedelta(minutes=55)).isoformat())')
  jq -nc --arg t synthetic-admin --arg e "$expires" '{token:$t,expires_at:$e,
    permissions:{administration:"write",metadata:"read"},repositories:[{full_name:"hwhh/app-16",private:true}]}'
  printf 201
  exit
fi
echo "curl $*" >> "$CALLS"
if [ "${!#}" = http://198.51.100.1:8888/-/healthz ]; then
  # The worker's cache probe: only a bounded probe is answered, with the status FAKE_CACHE names.
  [[ " $* " = *" --max-time 2 "* ]] || { echo "fake curl: unbounded cache probe" >&2; touch "$S/unknown"; exit 2; }
  case ${FAKE_CACHE:-down} in
    timeout) printf 000; exit 28 ;;
    200-timeout) printf 200; exit 28 ;;
    down) printf 000; exit 7 ;;
    *) printf '%s' "$FAKE_CACHE" ;;
  esac
  exit
fi
method=GET; hdr=""; data=""; url=""
while [ $# -gt 1 ]; do
  case "$1" in
    -X) method=$2; shift ;;
    -H) case "$2" in @*) hdr=${2#@} ;; esac; shift ;;
    --data-binary) data=$2; shift ;;
    --url) url=$2; shift ;;
  esac
  shift
done
[ "$(cat "$hdr")" = "$(printf 'Authorization: Bearer %s\nX-Shipyard-Slot-Key: %s' "$BROKER_TOKEN" "$BROKER_KEY")" ] ||
  { echo "bad broker auth" >&2; exit 22; }
case "$method $url" in
  "GET http://broker.test/codex/lease?slot="*)
    [ "$url" = "http://broker.test/codex/lease?slot=pool-123" ] || exit 2
    case "${FAKE_LEASE:-none}" in
      none) echo '{"holder":null}' ;;
      self) jq -nc --arg h "$NAME" '{holder:$h}' ;;
      other) echo '{"holder":"fresh-pool-321-cccccc"}' ;;
      fail) exit 22 ;;
      empty) ;;
      obj) echo '{}' ;;
      msg) echo '{"message":"x"}' ;;
      junk) echo 'upstream unavailable' ;;
      num) echo '{"holder":5}' ;;
      odd) echo '{"holder":"../x"}' ;;
      any)
        h=""
        for f in "$S"/c/"$NAME"; do [ ! -e "$f" ] || h=$(basename "$f"); done
        jq -nc --arg h "$h" '{holder:(if $h == "" then null else $h end)}' ;;
    esac ;;
  "POST http://broker.test/codex/settle")
    [ "$data" = @- ] || exit 2
    mkdir -p "$S/settle"; n=$(( $(ls "$S/settle" | wc -l) + 1 ))
    cat > "$S/settle/$n.json"
    [ -z "${FAKE_SETTLE_FAIL:-}" ] || exit 22
    echo '{"released":true}' ;;
  *) echo "fake curl: unexpected $method $url" >&2; touch "$S/unknown"; exit 2 ;;
esac
SH
cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
echo "gh $*" >> "$CALLS"
[ "${GH_TOKEN:-}" = "$ADMIN_TOKEN" ] || exit 1
case "$*" in
  "api -X POST repos/hwhh/app-16/actions/runners/generate-jitconfig --input -")
    cat > "$S/body"
    n=$(jq -r .name "$S/body")
    jq -c '{id:4242,name,status:"offline",busy:false,labels:[.labels[] | {name:.,type:"read-only"}]}' "$S/body" > "$S/reg"
    case ${FAKE_JIT:-ok} in
      lost) exit 1 ;;
      wrong) n=unrelated ;;
    esac
    jq -nc --arg n "$n" --arg cfg "$JIT_CFG" '{runner:{id:4242,name:$n},encoded_jit_config:$cfg}' ;;
  "api -X POST repos/hwhh/app-16/actions/runners/4242/labels --input -")
    [ "$(cat runner-id)" = 4242 ] || exit 1
    label=$(jq -er '.labels | select(length == 1) | .[0] | select(. == "ci-fresh" or . == "ci-fresh-vm" or . == "ci-deploy-vm-02")') || exit 1
    kind=custom
    case ${FAKE_LABEL:-} in
      denied) exit 1 ;;
      flaky)
        if [ ! -e "$S/label_tried" ]; then touch "$S/label_tried"; exit 1; fi ;;
      readonly) kind=read-only ;;
    esac
    jq --arg t "$kind" --arg label "$label" 'if any(.labels[]; .name==$label) then .
      else .labels += [{name:$label,type:$t}] end' "$S/reg" > "$S/reg.tmp"
    mv "$S/reg.tmp" "$S/reg"
    [ "${FAKE_LABEL:-}" != lost ] || exit 1
    jq -c '.labels | {total_count:length,labels:.}' "$S/reg" ;;
  "api repos/hwhh/app-16/actions/runners?per_page=100 --paginate")
    if [ -e "$S/exec_stdin" ] && [ ! -e "$S/exec_end" ] && [ -f "$S/polls" ]; then
      n=$(( $(cat "$S/poll_n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$S/poll_n"
      poll=$(sed -n "${n}p" "$S/polls")
      case ${poll:-idle} in
        busy|idle) [ ! -e "$S/reg" ] || { jq --arg p "$poll" '.busy=($p=="busy") | .status="online"' "$S/reg" > "$S/reg.tmp"; mv "$S/reg.tmp" "$S/reg"; } ;;
        absent) rm -f "$S/reg" ;;
        unknown) exit 1 ;;
        finish) touch "$S/job_done"; rm -f "$S/reg" ;;
      esac
    fi
    [ -z "${FAKE_LIST_REG_FAIL:-}" ] || exit 1
    if [ -e "$S/reg_pages" ]; then cat "$S/reg_pages"; exit; fi
    for f in "$S/reg" "$S/sibling"; do [ ! -e "$f" ] || cat "$f"; done | jq -cs '{total_count:length,runners:.}'
    if [ -e "$S/assign_after_list" ]; then
      rm "$S/assign_after_list"; touch "$S/active-worker"
    fi
    [ -z "${FAKE_POST_DELETE_LIST_FAIL:-}" ] || [ -e "$S/reg" ] || exit 1 ;;
  "api -X DELETE repos/hwhh/app-16/actions/runners/4242/labels/ci-fresh"|"api -X DELETE repos/hwhh/app-16/actions/runners/4242/labels/ci-fresh-vm"|"api -X DELETE repos/hwhh/app-16/actions/runners/4242/labels/ci-deploy-vm-02")
    label=${4##*/}
    jq -e --arg label "$label" '.id==4242 and any(.labels[]; .name==$label and .type=="custom")' "$S/reg" >/dev/null || exit 1
    [ ! -e "$S/keep_label" ] || exit 0
    jq --arg label "$label" '.labels |= map(select(.name!=$label))' "$S/reg" > "$S/reg.tmp"; mv "$S/reg.tmp" "$S/reg" ;;
  "api -X DELETE repos/hwhh/app-16/actions/runners/"*)
    [ -s "$S/reg" ] && jq -e --argjson id "${4##*/}" '.id==$id' "$S/reg" >/dev/null || exit 1
    [ -z "${FAKE_DELETE_REG_FAIL:-}" ] || exit 1
    [ ! -e "$S/assign_on_delete" ] || touch "$S/active-worker"
    [ -n "${FAKE_DELETE_REG_IGNORED:-}" ] || rm "$S/reg" ;;
  *) touch "$S/unknown"; exit 2 ;;
esac
SH
chmod +x "$T/bin/"* "$T/clock"

export VM_IMAGE=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef

vm_claim() {
  jq --arg label "${1:-ci-fresh-vm}" 'del(.cpu_ids) | .runner_label = $label |
    if $label == "ci-deploy-vm-02" then .cpus=2 | .memory_gib=4 else .memory_gib=6 end' "$CLAIM/claim.json" > "$CLAIM/new"
  mv "$CLAIM/new" "$CLAIM/claim.json"
  echo "$VM_IMAGE" > "$FRESH_CFG_DIR/vm-image"
}

reset() {
  [ ! -e "$S/unknown" ] || fail "unexpected process call"
  rm -rf "$S" "$CLAIM" "$FRESH_CFG_DIR"
  mkdir -p "$S/c" "$S/owners" "$S/settle" "$CLAIM" "$FRESH_CFG_DIR"
  : > "$CALLS"; : > "$T/out"; touch "$S/job_done"
  install -m 600 "$T/queue-app.pem" "$FRESH_CFG_DIR/queue-app.pem"
  echo '{"client_id":"IvTest","installation_id":7}' > "$FRESH_CFG_DIR/queue-app.json"
  jq -nc --arg r "$REPO" --arg n "$NAME" \
    '{repository:$r,name:$n,job_id:123,run_id:99,attempt:1,cpus:4,memory_gib:4,cpu_ids:[0,2,6,10]}' > "$CLAIM/claim.json"
  unset FAKE_UID FAKE_LIST_FAIL FAKE_INVENTORY FAKE_JIT FAKE_LABEL FAKE_LIST_REG_FAIL FAKE_DELETE_REG_FAIL FAKE_DELETE_REG_IGNORED FAKE_POST_DELETE_LIST_FAIL \
    FAKE_FAIL_CMD FAKE_LEASE FAKE_SETTLE_FAIL FAKE_PULL_FAIL FAKE_PULL_BIG FAKE_HEAD_FAIL FAKE_STOP_FAIL_RE FAKE_TICK FAKE_CACHE
}
broker_on() {
  echo "$BROKER_TOKEN" > "$FRESH_CFG_DIR/broker-token"; echo "$BROKER_KEY" > "$FRESH_CFG_DIR/broker-admin.key"
  echo http://broker.test > "$FRESH_CFG_DIR/broker-url"
}
seed_reg() { jq -nc --arg n "${1:-$NAME}" --argjson b "${2:-false}" '{name:$n,id:4242,status:"online",busy:$b,labels:[{name:"ci-fresh",type:"custom"}]}' > "$S/reg"; }
guest() { echo "$2" > "$S/c/$1"; echo "${3:-$REPO}" > "$S/owners/$1"; }
started() { echo "${1:-standalone}" > "$CLAIM/started"; }
script() {
  RC=0; bash "$SCRIPT" "$1" "${2:-$CLAIM}" > "$T/out" 2>&1 || RC=$?
  [ ! -e "$S/unknown" ] || fail "unexpected process call"
  if grep -qF -e "$ADMIN_TOKEN" -e "$BROKER_TOKEN" -e "$BROKER_KEY" -e "$JIT_CFG" "$CALLS" "$T/out"; then
    echo 'synthetic credential exposed' >&2; exit 1
  fi
}
fail() { echo "ci-fresh-job test: $*" >&2; tail -10 "$T/out" "$CALLS" >&2; exit 1; }
check() { local msg=$1; shift; "$@" || fail "$msg"; }
has() { grep -qF -- "$1" "$CALLS"; }
lacks() { ! has "$1"; }
count() { grep -cF -- "$1" "$CALLS" || true; }
before() {
  local a b
  a=$(grep -nF -- "$1" "$CALLS" | sed -n '1s/:.*//p'); b=$(grep -nF -- "$2" "$CALLS" | sed -n '1s/:.*//p')
  [[ -n $a && -n $b && $a -lt $b ]]
}
ok() { [ "$RC" = 0 ] && [ -f "$CLAIM/done" ]; }
held() { [ "$RC" != 0 ] && [ ! -e "$CLAIM/done" ]; }

echo "one-shot JIT, isolated guest, credential settlement, unrelated resources"
reset; broker_on; export FAKE_LEASE=any
guest fresh-pool-321-cccccc Running
printf 'synthetic-auth' > "$S/auth_template"
script run
check "job finished" ok
check "runner id" test "$(cat "$CLAIM/runner-id")" = 4242
check "JIT request" test "$(jq -c '[.name,.runner_group_id,.labels,.work_folder]' "$S/body")" = '["fresh-pool-123-aabbcc",1,["self-hosted"],"_work"]'
LABEL_POST="gh api -X POST repos/$REPO/actions/runners/4242/labels --input -"
check "custom label added before guest exists" before "$LABEL_POST" "incus init"
check "custom label removed on withdrawal" has "api -X DELETE repos/$REPO/actions/runners/4242/labels/ci-fresh"
check "limited guest" has "incus init shipyard-fresh $NAME --no-profiles -s ci -c boot.autostart=false -c limits.cpu=0,2,6,10 -c limits.memory=4GiB -c security.idmap.isolated=true -c security.nesting=false -c raw.lxc=lxc.proc.oom_score_adj=1000 -c user.shipyard.repository=$REPO"
check "limited root" has "incus config device set $NAME root size=10GiB"
check "isolated nic" has "incus config device add $NAME eth0 nic network=ci-fresh0 security.mac_filtering=true security.ipv4_filtering=true security.port_isolation=true"
check "guest user" has "incus exec $NAME --user 1000 --group 1000 --cwd /home/runner --env HOME=/home/runner -- /usr/local/bin/shipyard-jit-run"
check "JIT delivered on stdin" test "$(cat "$S/exec_stdin")" = "$JIT_CFG"
check "fenced before pull" before "incus stop --force $NAME" "incus file pull $NAME"
check "exact lease" test "$(jq -r '[.slot,.holder,.auth]|join("|")' "$S/settle/1.json")" = "pool-123|$NAME|synthetic-auth"
check "settled before delete" before "codex/settle" "incus delete $NAME"
check "unrelated guest intact" test "$(cat "$S/c/fresh-pool-321-cccccc")" = Running
: > "$CALLS"; script run; script recover
check "finished claim is inert" test ! -s "$CALLS"

echo "npm registry user config only after the LAN cache answers 200 within 2 s"
RUNNER_EXEC="--user 1000 --group 1000 --cwd /home/runner --env HOME=/home/runner -- /usr/local/bin/shipyard-jit-run"
reset; export FAKE_CACHE=200; script run
check "cache job finished" ok
check "corepack registry env for the runner" has "incus exec $NAME --env COREPACK_NPM_REGISTRY=http://198.51.100.1:8888 $RUNNER_EXEC"
check "registry is a user config, not env" lacks "_registry="
check "audit is a user config, not env" lacks npm_config_audit
check "user config is the registry and audit=false" test "$(cat "$S/npmrc")" = "registry=http://198.51.100.1:8888/
audit=false"
check "user config written before the runner starts" before "tee $RH/.npmrc" /usr/local/bin/shipyard-jit-run
check "probed before the user config" before "--max-time 2 --url http://198.51.100.1:8888/-/healthz" "tee $RH/.npmrc"
check "cache mode logged" grep -qF "npm registry for $NAME: LAN cache http://198.51.100.1:8888" "$T/out"
for answer in timeout 200-timeout down 500 503 404 301; do
  reset; export FAKE_CACHE=$answer; script run
  check "$answer job finished" ok
  check "$answer probed" has "--url http://198.51.100.1:8888/-/healthz"
  check "$answer starts with direct upstream" has "incus exec $NAME $RUNNER_EXEC"
  check "$answer writes no user config" test ! -e "$S/npmrc"
  check "$answer writes no corepack registry" lacks COREPACK_NPM_REGISTRY
  check "$answer direct mode logged" grep -qF "npm registry for $NAME: direct upstream" "$T/out"
done
reset; vm_claim; export FAKE_CACHE=200; script run
check "VM settled with the cache up" ok
check "VM lane neither probes nor gets the fresh-bridge registry" lacks "198.51.100.1:8888"

echo "invalid input, stale service startup, and ownership"
for field in '.repository="../other"' '.repository="hwhh/.."' '.job_id=0' '.run_id="99"' '.attempt=false' \
  '.name="fresh-pool-999-aabbcc"' 'del(.cpu_ids)' '.cpu_ids=4' '.cpu_ids=[0,2,4]' '.cpu_ids=[0,2,4,4]' \
  '.cpu_ids=[0,2,4,7]' '.cpu_ids=[0,2,4,true]' '.cpu_ids=[0,2,4,"6"]' '.cpus=8' \
  '.memory_gib=2' '.memory_gib=6' '.memory_gib="4"' 'del(.memory_gib)'; do
  reset; jq "$field" "$CLAIM/claim.json" > "$S/bad"; mv "$S/bad" "$CLAIM/claim.json"
  script run; check "$field refused" held; check "no side effects" test ! -s "$CALLS"
done
for row in 2 bad; do
  reset; FAKE_CPU_ROW=$row script run
  check "invalid online CPUs refused" held; check "no side effects" test ! -s "$CALLS"
done
reset; chmod 0755 "$CLAIM"; script run; check "shared claim refused" held; check "no side effects" test ! -s "$CALLS"
reset; chmod 0666 "$CLAIM/claim.json"; script run; check "untrusted claim refused" held
reset; mv "$CLAIM/claim.json" "$S/outside"; ln -s "$S/outside" "$CLAIM/claim.json"; script run; check "symlink refused" held
reset; export FAKE_UID=0; script run; check "root refused" held
reset; jq 'del(.cpu_ids) | .memory_gib=2' "$CLAIM/claim.json" > "$S/legacy"; mv "$S/legacy" "$CLAIM/claim.json"
script recover; check "unstarted legacy claim recovered" ok; script run; check "delayed unit cannot mint" lacks generate-jitconfig
rm -rf "$CLAIM"; script run; check "removed claim stays removed" test ! -e "$CLAIM"
reset; guest "$NAME" Running other/repo; started; script recover
check "foreign guest held" held; check "foreign guest untouched" lacks "incus stop"
reset; guest "$NAME" Running; script run; check "collision prevents mint" held; script recover
check "unissued collision retained" held; check "unissued collision untouched" lacks "incus stop"

reset; vm_claim; broker_on; script run
check "VM settled" ok
check "boots qualified VM" has "incus init $VM_IMAGE $NAME --vm --no-profiles -s ci -d root,size=24GiB"
check "VM budget" has "limits.cpu=4 -c limits.memory=6GiB"
check "VM uses build bridge" has "eth0 nic network=ci-build0"
check "waits for VM agent" before "incus wait $NAME agent" "runuser -u runner -- /usr/local/bin/shipyard-jit-run"
check "VM label withdrawn" has "labels/ci-fresh-vm"
check "VM avoids broker" lacks "curl "
old_name=$NAME
NAME=deploy-pool-123-aabbcc
reset; vm_claim ci-deploy-vm-02; script run
check "deploy VM settled" ok
check "deploy VM budget" has "limits.cpu=2 -c limits.memory=4GiB"
check "deploy VM uses the dedicated 02 bridge" has "eth0 nic network=ci-fresh0"
check "deploy label withdrawn" has "labels/ci-deploy-vm-02"
check "deploy VM avoids broker" lacks "curl "
reset; vm_claim ci-deploy-vm-02
export FAKE_ALL_PROJECTS='[{"project":"other","expanded_devices":{"eth0":{"type":"nic","parent":"ci-fresh0"}}}]'
script run
check "deploy bridge rejects unisolated cross-project peer" lacks generate-jitconfig
unset FAKE_ALL_PROJECTS
NAME=$old_name
reset; vm_claim ci-deploy-vm-02; script run
check "cross-host claim rejected" lacks generate-jitconfig
reset; vm_claim; echo latest > "$FRESH_CFG_DIR/vm-image"; script run
check "mutable image reference rejected before mint" lacks generate-jitconfig
reset; vm_claim
export FAKE_INVENTORY='[{"name":"persistent","expanded_devices":{"eth0":{"type":"nic","network":"ci-build0"}}}]'
script run
check "unisolated peer rejected before mint" lacks generate-jitconfig
reset; vm_claim
export FAKE_ALL_PROJECTS='[{"project":"other","expanded_devices":{"eth0":{"type":"nic","parent":"ci-build0"}}}]'
script run
check "unisolated peer in another project rejected before mint" lacks generate-jitconfig
unset FAKE_ALL_PROJECTS
for failure in "config device add" "start $NAME" "wait $NAME agent" "exec $NAME -- cloud-init"; do
  reset; vm_claim; export FAKE_FAIL_CMD="$failure"; script run
  check "launch stopped at $failure" held
  check "JIT withheld after $failure" lacks /usr/local/bin/shipyard-jit-run
  unset FAKE_FAIL_CMD; script recover; check "failed VM launch recovered" ok
done

echo "lost mint, launch failure, and identity recovery"
for issue in lost wrong; do
  reset; export FAKE_JIT=$issue; script run
  check "uncertain mint held" held; check "guest never launched" lacks "incus init"
  script run; check "no second mint" test "$(count generate-jitconfig)" = 1
  script recover; check "exact registration recovered" ok
  check "exact runner id recovered" test "$(cat "$CLAIM/runner-id")" = 4242
done
reset; export FAKE_LABEL=flaky; script run
check "transient custom label failure retries and succeeds" ok
check "flaky label retried once" test "$(count "$LABEL_POST")" = 2
for issue in denied lost readonly; do
  reset; export FAKE_LABEL=$issue; script run
  check "$issue custom route held" held; check "no guest for unconfirmed route" lacks "incus init"
  check "label requested for recorded runner" has "$LABEL_POST"
  check "exact JIT id retained" test "$(cat "$CLAIM/runner-id")" = 4242
  if [ "$issue" = lost ]; then check "label write landed before lost response" jq -e 'any(.labels[]; .name=="ci-fresh" and .type=="custom")' "$S/reg"; fi
  script recover; check "unused registration recovered" ok
  check "exact registration removed" has "api -X DELETE repos/$REPO/actions/runners/4242"
  check "registration absent" test ! -e "$S/reg"
done
reset; export FAKE_FAIL_CMD='config device add'; script run; check "launch failure held" held
script recover; check "partial launch cleaned" ok; check "partial guest deleted" has "incus delete $NAME"
for bad in repos unknown-busy truncated wrong-id wrong-name duplicate; do
  reset; started; guest "$NAME" Running; seed_reg; echo 4242 > "$CLAIM/runner-id"
  case $bad in
    repos) export FAKE_LIST_REG_FAIL=1 ;;
    unknown-busy) jq 'del(.busy)' "$S/reg" > "$S/tmp"; mv "$S/tmp" "$S/reg" ;;
    truncated) echo '{"total_count":1,"runners":[]}' > "$S/reg_pages" ;;
    wrong-id) echo 3333 > "$CLAIM/runner-id" ;;
    wrong-name) seed_reg other-name ;;
    duplicate) jq -cs '{total_count:2,runners:(.+.)}' "$S/reg" > "$S/reg_pages" ;;
  esac
  script recover; check "$bad held" held; check "$bad untouched" lacks 'incus stop'; check "$bad registration intact" lacks 'api -X DELETE'
done
reset; started; seed_reg "$NAME" true; guest "$NAME" Running; touch "$CLAIM/withdraw"; script recover
check "busy retained" held; check "busy guest untouched" lacks "incus stop"; check "busy runner untouched" lacks "-X DELETE"
for f in FAKE_DELETE_REG_FAIL FAKE_DELETE_REG_IGNORED FAKE_POST_DELETE_LIST_FAIL; do
  reset; started; seed_reg; guest "$NAME" Running; export "$f=1"; script recover
  check "unconfirmed DELETE held" held; check "guest still running" test "$(cat "$S/c/$NAME")" = Running
done
reset; started; export FAKE_INVENTORY='{}'; script recover; check "bad inventory held" held
reset; started; export FAKE_LIST_FAIL=1; script recover; check "unavailable inventory held" held

echo "late assignment, uncertain guest activity, and restart during withdrawal"
DELETE="gh api -X DELETE repos/$REPO/actions/runners/4242"
for fault in assign_after_list probe_error keep_label assign_on_delete; do
  reset; started; seed_reg; guest "$NAME" Running
  touch "$S/$fault"; script recover
  check "$fault retained the guest" held; check "guest kept running" lacks "incus stop"
  if [ "$fault" != assign_on_delete ]; then check "no forced deregistration" test "$(grep -cxF "$DELETE" "$CALLS" || true)" = 0; fi
done
# The earlier DELETE succeeded while local work was starting. Recover must wait for it to finish.
script recover; check "missing registration with active job held" held
rm "$S/active-worker"; script recover; check "completed job recovered" ok
reset; started; seed_reg; guest "$NAME" Running; touch "$S/assign_after_list"; script recover
check "routing removed before waiting out assignment" before "$DELETE/labels/ci-fresh" "sleep 60"
check "time passed before checking guest" before "sleep 60" "/usr/bin/pgrep -x Runner.Worker"
check "label gone" jq -e '.labels == []' "$S/reg"
rm "$S/active-worker"; script recover; check "already-unlabelled runner recovered" ok
for changed in '.busy=true' '.id=999' '.labels=[{name:"ci-fresh"}]'; do
  reset; started; seed_reg; guest "$NAME" Running; echo "$changed" > "$S/after_pickup"
  script recover; check "changed routing or runner state after pickup held" held
  check "no forced deregistration after state changed" test "$(grep -cxF "$DELETE" "$CALLS" || true)" = 0
  check "guest left alone" lacks "incus stop"
done
reset; started; seed_reg; script recover; check "pre-guest loss recovered" ok
check "no pickup delay for missing guest" lacks "sleep 60"
check "no label mutation for missing guest" lacks "/labels/"

echo "reboot, missing guest, and credential boundaries"
reset; broker_on; started broker; export FAKE_LEASE=self
guest "$NAME" Stopped; mkdir "$S/auth"; echo refreshed > "$S/auth/$NAME"; script recover
check "stopped guest recovered" ok; check "no second stop" lacks 'incus stop'
check "refreshed auth returned" test "$(jq -r .auth "$S/settle/1.json")" = refreshed
reset; broker_on; started broker; export FAKE_LEASE=self; script recover
check "proven missing exact holder released" ok; check "missing auth" jq -e '.auth == null' "$S/settle/1.json"
reset; broker_on; started broker; export FAKE_LEASE=other; script recover
check "another guest owns global lease" ok; check "foreign lease untouched" lacks codex/settle
for mode in empty obj msg junk num odd fail; do
  reset; broker_on; started broker; export FAKE_LEASE=$mode; guest "$NAME" Stopped; script recover
  check "$mode unknown lease retained" held; check "guest intact" test -f "$S/c/$NAME"; check "no settle" lacks codex/settle
done
reset; started broker; guest "$NAME" Stopped; script recover; check "disappeared broker held" held
reset; broker_on; rm "$FRESH_CFG_DIR/broker-token"; script run; check "partial broker blocks mint" held; check "no mint" lacks generate-jitconfig
reset; broker_on; echo '-K/etc/other' > "$FRESH_CFG_DIR/broker-url"; script run; check "bad URL refused" held; check "no curl" lacks 'curl '
for fault in FAKE_PULL_FAIL FAKE_HEAD_FAIL FAKE_SETTLE_FAIL; do
  reset; broker_on; started broker; export FAKE_LEASE=self "$fault=1"; guest "$NAME" Stopped
  mkdir "$S/auth"; echo refreshed > "$S/auth/$NAME"; script recover
  check "$fault held" held; check "$fault retained credential disk" test -f "$S/c/$NAME"
done
for size in missing 65536 65537 stream; do
  reset; broker_on; started broker; export FAKE_LEASE=self; guest "$NAME" Stopped; mkdir "$S/auth"
  case $size in
    missing) ;;
    stream) touch "$S/auth/$NAME"; export FAKE_PULL_BIG=1 ;;
    *) head -c "$size" /dev/zero | tr '\0' x > "$S/auth/$NAME" ;;
  esac
  script recover; check "$size settled" ok
  if [ "$size" = 65536 ]; then check "at limit accepted" jq -e '.auth | length == 65536' "$S/settle/1.json"
  else check "missing/oversized settled null" jq -e '.auth == null' "$S/settle/1.json"; fi
  check "oversized stream cut off" test ! -e "$S/pull_complete"
done

echo "a live claim is exclusive, and withdrawal never stops a busy job"
reset; rm "$S/job_done"
bash "$SCRIPT" run "$CLAIM" > "$T/worker" 2>&1 & worker=$!
for _ in $(seq 100); do [ ! -e "$S/exec_stdin" ] || break; /bin/sleep 0.03; done
check "worker started" test -e "$S/exec_stdin"
script recover; check "active claim locked" held; check "active runner undisturbed" lacks 'api -X DELETE'
script run; check "one mint" test "$(count generate-jitconfig)" = 1
seed_reg "$NAME" true; printf '%s\n' busy busy finish > "$S/polls"; touch "$CLAIM/withdraw"
wait "$worker" || fail "normal completion during withdraw failed"
check "busy runner was allowed to finish" test "$(cat "$S/exec_end")" = "done"
check "runner left by itself" lacks "api -X DELETE"

echo "a late job on the live listener and its sibling both survive withdrawal"
reset; rm "$S/job_done"
guest fresh-pool-321-cccccc Running
jq -nc '{name:"fresh-pool-321-cccccc",id:777,status:"online",busy:true,labels:[{name:"ci-fresh"}]}' > "$S/sibling"
bash "$SCRIPT" run "$CLAIM" > "$T/worker" 2>&1 & worker=$!
for _ in $(seq 100); do [ ! -e "$S/exec_stdin" ] || break; /bin/sleep 0.03; done
touch "$S/assign_after_list" "$CLAIM/withdraw"
for _ in $(seq 100); do [ ! -e "$S/busy-probed" ] || break; /bin/sleep 0.03; done
check "guest activity observed despite stale idle API" test -e "$S/busy-probed"
check "no premature stop" lacks "incus stop"
check "no premature forced deregistration" test "$(grep -cxF "$DELETE" "$CALLS" || true)" = 0
rm "$S/reg" "$S/active-worker"; touch "$S/job_done"
wait "$worker" || fail "late job did not finish normally"
check "normal runner exit" test "$(cat "$S/exec_end")" = "done"
check "claim settled" test -e "$CLAIM/done"
check "sibling retains routing and active registration" jq -e '.busy and .labels[0].name=="ci-fresh"' "$S/sibling"
check "sibling guest still running" test "$(cat "$S/c/fresh-pool-321-cccccc")" = Running

echo "orphaned runner recovery across worker restarts"
for probe in active-worker probe_unavailable; do
  reset; started broker; broker_on; export FAKE_LEASE=other
  guest "$NAME" Running; touch "$S/$probe"; echo 1000 > "$S/fixed-time"
  script recover; check "first absence preserves a possible late job" held
  echo 23499 > "$S/fixed-time"; script recover; check "full job lifetime allowed" held
  check "no early stop" lacks "incus stop"
  echo 23500 > "$S/fixed-time"; script recover; check "guest reclaimed after its job lifetime" ok
  check "one cleanup" test "$(count "incus stop --force $NAME")" = 1
  check "different holder's lease untouched" lacks "codex/settle"
done

for interruption in busy unknown reboot; do
  reset; started; guest "$NAME" Running; touch "$S/active-worker"; echo 1000 > "$S/fixed-time"
  script recover; check "first absence held" held
  echo 30000 > "$S/fixed-time"
  case $interruption in
    busy) seed_reg "$NAME" true ;;
    unknown) export FAKE_LIST_REG_FAIL=1 ;;
    reboot) echo boot-b > "$S/boot" ;;
  esac
  script recover; check "$interruption prevents expired deadline" held
  rm -f "$S/reg"; unset FAKE_LIST_REG_FAIL
  # Busy/unknown may last longer than a job. The first subsequent absence starts a new clock.
  next=60000; [ "$interruption" != reboot ] || next=30001
  echo "$next" > "$S/fixed-time"; script recover; check "$interruption resets absence interval" held
  check "registration positive, unknown, or on new boot never stops early" lacks "incus stop"
  echo $((next + 22500)) > "$S/fixed-time"; script recover; check "new absent interval eventually expires" ok
done

echo "idle withdrawal and watchdog after assignment"
for scenario in idle probe-retry busy gone orphan; do
  reset; rm "$S/job_done"; export FAKE_TICK=8000
  case $scenario in
    idle) printf 'idle\n' > "$S/polls" ;;
    probe-retry)
      touch "$S/probe_error"
      # Let a stuck listener exit normally after twelve idle polls so regression failure is bounded.
      { for _ in $(seq 12); do echo idle; done; echo finish; } > "$S/polls" ;;
    busy) printf '%s\n' busy busy busy busy > "$S/polls" ;;
    gone) printf '%s\n' absent unknown absent absent > "$S/polls" ;;
    orphan)
      touch "$S/probe_unavailable"
      { for _ in $(seq 12); do echo absent; done; echo finish; } > "$S/polls" ;;
  esac
  bash "$SCRIPT" run "$CLAIM" > "$T/out" 2>&1 & worker=$!
  for _ in $(seq 100); do [ ! -e "$S/exec_stdin" ] || break; /bin/sleep 0.03; done
  case $scenario in idle|probe-retry) touch "$CLAIM/withdraw" ;; esac
  wait "$worker" && fail "$scenario should stop the listener"
  check "$scenario listener was stopped" test "$(cat "$S/exec_end")" = stopped
  check "$scenario single fence" test "$(count 'incus stop --force')" = 1
  case $scenario in
    busy) check "watchdog preserves still-busy registration" test ! -e "$CLAIM/done"; check "busy registration intact" lacks "api -X DELETE" ;;
    orphan) check "live watchdog reclaims absent runner with unavailable activity" test -f "$CLAIM/done" ;;
    gone) check "error reset disappearance grace" test "$(cat "$S/poll_n")" -ge 4; check "gone claim completed" test -f "$CLAIM/done" ;;
    probe-retry) check "both attempts waited out pickup" test "$(count 'sleep 60')" = 2; check "recovered withdrawal settled" test -f "$CLAIM/done" ;;
    idle) check "idle deregistered before fence" before "api -X DELETE" "incus stop"; check "idle claim completed" test -f "$CLAIM/done" ;;
  esac
done

echo "an absent or group-readable App key mints nothing and registers nothing"
reset; rm "$FRESH_CFG_DIR/queue-app.pem"; script run
check "missing key held" held; check "missing key no mint" lacks "github POST"; check "missing key no JIT" lacks generate-jitconfig
reset; chmod 640 "$FRESH_CFG_DIR/queue-app.pem"; script run
check "shared key held" held; check "shared key no mint" lacks "github POST"; check "shared key no JIT" lacks generate-jitconfig

echo "the cache gateway comes from the ci-fresh0 bridge, looked up before anything is registered or started"
reset; FAKE_GW_BAD=1 script recover; check "recover without the bridge" ok
reset; vm_claim; broker_on; FAKE_GW_BAD=1 script run; check "VM job without ci-fresh0" ok
reset; export FAKE_CACHE=200; FAKE_GW_BAD=1 script run
[ "$RC" = 1 ] && grep -q 'ci-fresh0 has no usable IPv4 address' "$T/out" || fail "container job ran without the ci-fresh0 address"
check "no registration" lacks "github POST"; check "no JIT" lacks generate-jitconfig
check "no Incus mutation" lacks "incus init"; check "no guest start" lacks "incus start"; check "no guest delete" lacks "incus delete"

echo "ci-fresh-job test: ok"

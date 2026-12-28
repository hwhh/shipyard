#!/usr/bin/env bash
# One repo-scoped JIT registration and Incus guest for a scheduler-owned claim.
set -euo pipefail
umask 077

SYSMGR_HOME=/home/sysmgr RUNNER_HOME=/home/runner
CFG=${FRESH_CFG_DIR:-$SYSMGR_HOME/.config/shipyard-fresh}
HERE=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
AUTH=$RUNNER_HOME/.codex/auth.json
MAX_AUTH_BYTES=65536
BUSY_LIMIT=22500  # 6h15m of API-reported busy time, or confirmed absence with unresolved guest activity
GRACE=600
# The read-only LAN npm cache (GET/HEAD, plus uncached npm audit POSTs) as fresh containers reach it on ci-fresh0 (setup-ci-cache.sh).

# The container path's npm cache answers on the ci-fresh0 bridge's own address, read from Incus before anything starts.
set_cache() {
  local o='(0|[1-9][0-9]?|1[0-9][0-9]|2[0-4][0-9]|25[0-5])' addr
  addr=$(incus network get ci-fresh0 ipv4.address < /dev/null 2> /dev/null) || addr=
  [[ $addr =~ ^$o\.$o\.$o\.$o/[0-9]{1,2}$ ]] || die "ci-fresh0 has no usable IPv4 address"
  CACHE=http://${addr%/*}:8888
}

log() { echo "ci-fresh-job: $*" >&2; }
die() { log "$*"; exit 1; }
WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT

open_claim() {
  [ ! -L "$1" ] || die "refusing symlinked claim directory"
  cd -P -- "$1" || die "cannot open claim directory"
  # Linux/BSD flock belongs to the open file description; fd 9 stays open in this shell.
  # Pin the directory itself so a late worker cannot create files in a removed claim.
  exec 9< .
  cpu_ids=$(python3 - "$2" <<'PY'
import fcntl, json, os, re, stat, subprocess, sys

fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)
directory = os.fstat(9)
claim = os.lstat("claim.json")
if (directory.st_uid != os.geteuid() or directory.st_mode & 0o077 or
    not stat.S_ISREG(claim.st_mode) or claim.st_uid != directory.st_uid or
    claim.st_mode & 0o022 or claim.st_size > 65536):
    raise SystemExit(1)
with open("claim.json") as f:
    c = json.load(f)
label = c.get("runner_label", "ci-fresh") if isinstance(c, dict) else None
prefix = "deploy" if label == "ci-deploy-vm-02" else "fresh"
if (not isinstance(c, dict) or
    label not in ("ci-fresh", "ci-fresh-vm", "ci-deploy-vm-02") or
    not all(type(c.get(k)) is int and c[k] > 0 for k in ("job_id", "run_id", "attempt")) or
    not re.fullmatch(r"hwhh/[A-Za-z0-9._-]{1,100}", c.get("repository", "")) or
    c["repository"].split("/")[1] in (".", "..") or
    not re.fullmatch(rf"{prefix}-pool-{c['job_id']}-[0-9a-f]{{6}}", c.get("name", ""))):
    raise SystemExit(1)
if sys.argv[1] == "run" and label == "ci-fresh":
    ids = c.get("cpu_ids")
    if (not isinstance(ids, list) or len(ids) != 4 or
        not all(type(i) is int and i >= 0 for i in ids) or len(set(ids)) != 4 or
        any(type(c.get(k)) is not int for k in ("cpus", "memory_gib")) or
        c["cpus"] != 4 or c["memory_gib"] != 4):
        raise SystemExit(1)
    rows = subprocess.check_output(["lscpu", "-p=CPU", "--online"], text=True, timeout=30)
    online = [s for s in rows.splitlines() if not s.startswith("#")]
    if (not all(re.fullmatch(r"[0-9]+", s) for s in online) or
        len(set(map(int, online))) != len(online) or not all(str(i) in online for i in ids)):
        raise SystemExit(1)
    print(",".join(map(str, ids)))
PY
  ) || die "claim locked, malformed, or not privately owned"
  repo=$(jq -r .repository claim.json)
  name=$(jq -r .name claim.json)
  label=$(jq -r '.runner_label // "ci-fresh"' claim.json)
  slot=${name#fresh-}; slot=${slot%-??????}
}

# fsync both data and rename before the next external effect, including publishing done.
record() {
  python3 - "$1" "${2:-}" <<'PY'
import os, sys

path, value = sys.argv[1:]
with open("." + path + ".tmp", "w") as f:
    f.write(value + "\n")
    f.flush()
    os.fsync(f.fileno())
os.replace("." + path + ".tmp", path)
os.fsync(9)
PY
}

# Each call mints a short-lived App token that can only administer this claim's repository.
ghx() {
  local token
  token=$(python3 "$HERE/ci_fresh_reader.py" admin-token "$CFG" "$repo") || return 1
  GH_TOKEN=$token GH_PROMPT_DISABLED=1 gh "$@"
}

# All three files or none. A missing broker after a broker-backed mint is always unknown.
broker_mode() {
  if [ "$label" != ci-fresh ]; then echo standalone; return; fi
  local f present=0
  for f in broker-token broker-url broker-admin.key; do
    if [ -e "$CFG/$f" ] || [ -L "$CFG/$f" ]; then
      [ -f "$CFG/$f" ] && [ -s "$CFG/$f" ] || return 1
      present=$((present + 1))
    fi
  done
  case $present in
    0) echo standalone ;;
    3) echo broker ;;
    *) return 1 ;;
  esac
}

broker() {  # METHOD PATH; the POST body is stdin
  local hdr=$WORK/broker-hdr url token key
  url=$(< "$CFG/broker-url") && [[ $url =~ ^https?://[^[:space:]]+$ ]] || return 1
  token=$(< "$CFG/broker-token") && key=$(< "$CFG/broker-admin.key") || return 1
  [[ -n $token && -n $key && $token != *[[:space:]]* && $key != *[[:space:]]* ]] || return 1
  printf 'Authorization: Bearer %s\nX-Shipyard-Slot-Key: %s\n' "$token" "$key" > "$hdr" || return 1
  if [ "$1" = POST ]; then
    curl -fsS --max-time 30 -X POST -H @"$hdr" -H 'Content-Type: application/json' --data-binary @- --url "$url$2"
  else
    curl -fsS --max-time 30 -H @"$hdr" --url "$url$2" < /dev/null
  fi
}

lease_holder() {
  local mode
  mode=$(broker_mode) || return 1
  if [ "$mode" = standalone ]; then
    [ ! -f started ] || [ "$(< started)" != broker ] || return 1
    return 0
  fi
  broker GET "/codex/lease?slot=$slot" | jq -ers '
    if length == 1 and (.[0] | type == "object" and has("holder") and
      (.holder == null or (.holder | type == "string" and test("^fresh-[a-z0-9-]{1,80}\\z"))))
    then .[0].holder // "" else error("invalid lease response") end'
}

settle() {
  if [ -n "${1:-}" ]; then
    jq -nc --arg slot "$slot" --arg holder "$name" --rawfile auth "$1" '{slot:$slot,holder:$holder,auth:$auth}'
  else
    jq -nc --arg slot "$slot" --arg holder "$name" '{slot:$slot,holder:$holder,auth:null}'
  fi | broker POST /codex/settle | jq -es 'length == 1 and (.[0].released == true or .[0].ignored == true)' > /dev/null
}

settle_guest() {  # Already stopped, or proven absent. Only our exact holder can be released.
  local holder size st=(0 0) f=$WORK/auth.json err=$WORK/pull-err
  holder=$(lease_holder) || return 1
  [ "$holder" = "$name" ] || return 0
  [ "$1" != absent ] || { settle; return; }
  incus file pull "$name$AUTH" - 2> "$err" < /dev/null | head -c $((MAX_AUTH_BYTES + 1)) > "$f" || st=("${PIPESTATUS[@]}")
  [ "${st[1]}" -eq 0 ] || return 1
  size=$(wc -c < "$f") || return 1
  if [ "$size" -gt "$MAX_AUTH_BYTES" ]; then settle; return; fi
  if [ "${st[0]}" -eq 0 ]; then settle "$f"; return; fi
  # A transport error can hide the only refreshed login; only a missing guest file permits null.
  grep -Eiq '(^Error: |: )file does not exist\.?$' "$err" && settle
}

guest_state() {
  incus list --format json < /dev/null | jq -ers --arg n "$name" --arg repo "$repo" '
    if length != 1 or (.[0] | type != "array" or any(.[]; (.name | type) != "string"))
      then error("invalid guest inventory") else .[0] end |
    map(select(.name == $n)) |
    if length == 0 then "absent"
    elif length == 1 and .[0].config["user.shipyard.repository"] == $repo and
         (.[0].status == "Running" or .[0].status == "Stopped") then .[0].status
    else error("unknown guest owner or state") end'
}

# A GET-by-id 404 can mean revoked access. Only a complete authenticated list can prove absence.
list_registration() {
  local id=0
  if [ -e runner-id ]; then
    id=$(< runner-id)
    [[ $id =~ ^[1-9][0-9]*$ ]] || return 1
  fi
  ghx api "repos/$repo/actions/runners?per_page=100" --paginate < /dev/null 2>/dev/null |
    jq -ers --arg name "$name" --argjson id "$id" --arg routing "${1:-any}" '
      def positive: type == "number" and . == floor and . > 0;
      if length == 0 or any(.[]; (.runners | type) != "array") then error("invalid runner pages") else . end |
      [.[].runners[]] as $all |
      if any(.[]; .total_count != ($all | length)) or
         any($all[]; (.name | type) != "string" or (.id | positive | not)) or
         ($all | map(.id) | unique | length) != ($all | length)
        then error("incomplete runner inventory") else $all end |
      map(select(.name == $name or .id == $id)) |
      if length == 0 then "absent"
      elif $routing == "drained" and (.[0].labels | type != "array" or
           any(.[]; (.name | type) != "string" or ((.name | ascii_downcase) == "ci-fresh" or (.name | ascii_downcase) == "ci-fresh-vm" or (.name | ascii_downcase) == "ci-deploy-vm-02")))
        then error("routing label still present or unknown")
      elif length == 1 and .[0].name == $name and ($id == 0 or .[0].id == $id) and
           (.[0].status == "online" or .[0].status == "offline") and (.[0].busy | type) == "boolean"
        then .[0] | (if .busy then "busy" else "idle" end) + " " + (.id | tostring)
      else error("runner identity or state changed") end'
}

# Persist the first complete absence for this boot. A failed or nonempty lookup
# breaks the interval, even if this worker exits before the next recovery.
registration() {
  local state prior="" now
  state=$(list_registration "$@") || state=unknown
  [ ! -f absent-since ] || prior=$(< absent-since)
  if [ "$state" = absent ] && [ -f started ]; then
    if [[ $prior != "$boot "* ]]; then
      now=$(clock) || return 1
      [[ $now =~ ^[0-9]{1,12}$ ]] || return 1
      record absent-since "$boot $now" || return 1
    fi
  elif [ -n "$prior" ]; then
    record absent-since || return 1
  fi
  [ "$state" != unknown ] || return 1
  echo "$state"
}

orphan_expired() {
  local reg previous_boot since now
  reg=$(registration) && [ "$reg" = absent ] || return 1
  read -r previous_boot since < absent-since || return 1
  now=$(clock) || return 1
  [[ $previous_boot = "$boot" && $since =~ ^[0-9]{1,12}$ && $now =~ ^[0-9]{1,12}$ ]] &&
    (( 10#$now - 10#$since >= BUSY_LIMIT ))
}

# Runner.Listener starts Runner.Worker for a job. Distinguish a successful negative
# probe inside the guest from Incus/pgrep failure, which can also exit with status 1.
guest_idle() {
  timeout -k 2 15 incus exec "$name" -- /bin/sh -c '
    /usr/bin/pgrep -x Runner.Worker >/dev/null
    case $? in 0) echo busy ;; 1) echo idle ;; *) exit 2 ;; esac' < /dev/null 2>/dev/null |
    cmp -s - <(printf 'idle\n')
}

withdraw() {
  local id=$1 reg st
  st=$(guest_state) || return 1
  if [ "$st" = Running ]; then
    # DELETE runner forces removal. Disable matching first, including any assignment in transit.
    # A prior attempt may already have removed the label; only the authenticated list proves it.
    if ! ghx api -X DELETE "repos/$repo/actions/runners/$id/labels/$label" < /dev/null > /dev/null 2>&1; then
      log "checking whether $name routing label was already removed"
    fi
    reg=$(registration drained) || return 1
    [[ $reg = "idle $id" || $reg = absent ]] || return 1
    sleep 60 || return 1  # GitHub's assignment pickup window
    reg=$(registration drained) || return 1
    [ "$reg" != absent ] || return 0
    [ "$reg" = "idle $id" ] && guest_idle || return 1
  fi
  ghx api -X DELETE "repos/$repo/actions/runners/$id" < /dev/null > /dev/null 2>&1 || return 1
  reg=$(registration) && [ "$reg" = absent ]
}

fence() {
  local st
  st=$(guest_state) || return 1
  [ "$st" = Running ] || return 0
  if [ "${1:-}" != busy-timeout ] && ! guest_idle; then
    if ! orphan_expired; then
      log "active job or unknown guest activity on $name; keeping it running"
      return 2
    fi
    log "registration absent for a full job lifetime; stopping $name"
  fi
  incus stop --force "$name" < /dev/null || return 1
}

finish() {
  local st reg
  st=$(guest_state) || die "cannot establish guest ownership and state for $name"
  reg=$(registration) || die "cannot establish registration ownership and state for $name"
  case $(< started) in unissued|standalone|broker) ;; *) die "invalid start record for $name" ;; esac
  if [ "$(< started)" = unissued ]; then
    local holder
    holder=$(lease_holder) || die "lease ownership unknown for $name"
    [ "$st" = absent ] && [ "$reg" = absent ] && [ "$holder" != "$name" ] ||
      die "resources already exist for unissued claim $name"
    record "done"
    return
  fi
  if [ "${1:-}" = recover ] && [ "$reg" = absent ] && [ "$st" = Running ]; then
    # A worker can die between withdrawing the runner and fencing its still-running guest.
    sleep 60
    reg=$(registration) && [ "$reg" = absent ] || die "registration absence unconfirmed for $name"
  fi
  case $reg in
    busy*) die "$name is busy; claim retained" ;;
    idle*)
      [ -f runner-id ] || record runner-id "${reg#* }"
      withdraw "${reg#* }" || die "withdrawal of $name unconfirmed; claim retained" ;;
  esac
  [ "$st" != Running ] || fence || die "cannot stop $name; claim retained"
  settle_guest "$st" || die "cannot settle $name; claim retained"
  [ "$st" = absent ] || incus delete "$name" < /dev/null || die "cannot delete $name; claim retained"
  record "done"
}

# The cache's HTTP status; anything but a bare 200 when curl does not complete within 2 s. Probed from the
# host, which reaches the same proxy device and nginx as the guest, so the guest has no say in which registry
# it gets.
cache_status() {
  local code
  code=$(curl -sS -o /dev/null -w '%{http_code}' --connect-timeout 1 --max-time 2 --url "$CACHE/-/healthz" \
    < /dev/null 2>/dev/null) || code="${code:-000} (curl exit $?)"
  echo "$code"
}

clock() {
  if [ -n "${FRESH_CLOCK:-}" ]; then "$FRESH_CLOCK" "$@"
  elif [ "${1:-}" = boot ]; then cat /proc/sys/kernel/random/boot_id
  else awk '{print int($1)}' /proc/uptime; fi
}

watch() {
  local pid=$1 poll=${FRESH_POLL_SECONDS:-300} busy=0 gone="" last now tick reg withdrawn=0
  last=$(clock)
  while kill -0 "$pid" 2>/dev/null; do
    tick=0
    while [ "$tick" -lt "$poll" ] && kill -0 "$pid" 2>/dev/null; do sleep 1; tick=$((tick + 1)); done
    kill -0 "$pid" 2>/dev/null || break
    now=$(clock)
    reg=$(registration) || reg=unknown
    if [ "$reg" = absent ]; then
      [ -n "$gone" ] || gone=$now
    else
      gone=""
    fi
    case $reg in
      busy*) busy=$((busy + now - last)) ;;
      idle*)
        if [ -e withdraw ]; then
          if withdraw "${reg#* }"; then
            withdrawn=1
          else
            log "withdrawal of $name unconfirmed; monitoring runner"
          fi
        fi ;;
    esac
    last=$now
    if [ "$busy" -gt "$BUSY_LIMIT" ]; then
      log "watchdog stopping $name (busy ${busy}s)"
      fence busy-timeout || die "watchdog cannot stop $name"
      return
    fi
    if [ "$withdrawn" = 1 ] || { [ -n "$gone" ] && [ $((now - gone)) -ge "$GRACE" ]; }; then
      if fence; then return; elif [ "$?" != 2 ]; then die "cannot stop $name"; fi
      withdrawn=0
    fi
  done
}

run() {
  local st reg holder mode id cfg resp vm_image network vm_cpus=4 vm_memory=6GiB rc=0
  local -a runner=(--user 1000 --group 1000 --cwd "$RUNNER_HOME" --env "HOME=$RUNNER_HOME" --)
  [ ! -e started ] && [ ! -e runner-id ] || die "claim already started; use recover"
  [ ! -e withdraw ] || { record started unissued; finish; return; }
  [ "$label" != ci-fresh ] || set_cache
  st=$(guest_state) && [ "$st" = absent ] || die "guest inventory unavailable or $name already exists"
  reg=$(registration) && [ "$reg" = absent ] || die "runner inventory unavailable or $name already registered"
  holder=$(lease_holder) && [ "$holder" != "$name" ] || die "lease ownership unknown or $name already holds lease"
  mode=$(broker_mode) || die "incomplete broker configuration"
  network=ci-fresh0
  if [ "$label" = ci-fresh-vm ]; then network=ci-build0; fi
  if [ "$label" != ci-fresh ]; then
    vm_image=$(< "$CFG/vm-image")
    [[ $vm_image =~ ^[a-f0-9]{64}$ ]] || die "invalid VM image fingerprint"
    # Incus port isolation only separates two isolated ports. Refuse a shared bridge
    # with any unisolated peer, including a stopped VM that could subsequently boot.
    incus list --all-projects --format json < /dev/null | jq -e --arg network "$network" '
      type == "array" and all(.[]; (.expanded_devices | type == "object") and
        all(.expanded_devices[]; .type != "nic" or ((.network // .parent) != $network) or
          .["security.port_isolation"] == "true"))' > /dev/null || die "VM bridge has an unisolated or unknown peer"
  fi
  record started "$mode"
  resp=$(jq -nc --arg n "$name" '{name:$n,runner_group_id:1,labels:["self-hosted"],work_folder:"_work"}' |
    ghx api -X POST "repos/$repo/actions/runners/generate-jitconfig" --input - 2>/dev/null) ||
    die "JIT request unconfirmed for $name; recover by exact name"
  id=$(printf '%s' "$resp" | jq -ers --arg n "$name" '
    if length == 1 and .[0].runner.name == $n and (.[0].runner.id | type == "number" and . == floor and . > 0) and
      (.[0].encoded_jit_config | type == "string" and length > 0 and (test("[[:space:]]") | not))
    then .[0].runner.id else error("invalid JIT response") end') || die "invalid JIT response for $name"
  record runner-id "$id"
  # JIT labels are read-only. Add the routing label as custom so withdrawal can remove it.
  # Concurrent admissions can briefly hit GitHub's secondary rate limit; POST /labels is idempotent.
  local label_resp="" label_ok=0 attempt
  for attempt in 1 2 3; do
    if label_resp=$(jq -nc --arg label "$label" '{labels:[$label]}' |
      ghx api -X POST "repos/$repo/actions/runners/$id/labels" --input - 2>/dev/null); then
      if printf '%s' "$label_resp" | jq -es --arg label "$label" 'length == 1 and (.[0].labels | type == "array" and
        [.[] | select((.name | ascii_downcase) == $label) | .type] == ["custom"])' > /dev/null; then
        label_ok=1
      fi
      break
    fi
    if [ "$attempt" -lt 3 ]; then
      log "retrying custom routing label for $name (attempt $attempt)"
      sleep $((attempt * 2))
    fi
  done
  [ "$label_ok" = 1 ] || die "custom routing label unconfirmed for $name; recover this claim"
  cfg=$(printf '%s' "$resp" | jq -r .encoded_jit_config)
  unset resp
  # Keep the disk after stop for settlement. No guest receives the host's JIT administration credential.
  if [ "$label" != ci-fresh ]; then
    if [ "$label" = ci-deploy-vm-02 ]; then vm_cpus=2 vm_memory=4GiB; fi
    incus init "$vm_image" "$name" --vm --no-profiles -s ci -d root,size=24GiB \
      -c boot.autostart=false -c "limits.cpu=$vm_cpus" -c "limits.memory=$vm_memory" \
      -c "user.shipyard.repository=$repo" < /dev/null
  else
    incus init shipyard-fresh "$name" --no-profiles -s ci -c boot.autostart=false \
      -c "limits.cpu=$cpu_ids" -c limits.memory=4GiB \
      -c security.idmap.isolated=true -c security.nesting=false -c raw.lxc=lxc.proc.oom_score_adj=1000 \
      -c "user.shipyard.repository=$repo" < /dev/null
    incus config device set "$name" root size=10GiB < /dev/null
  fi
  incus config device add "$name" eth0 nic "network=$network" security.mac_filtering=true security.ipv4_filtering=true \
    security.port_isolation=true < /dev/null
  incus start "$name" < /dev/null
  if [ "$label" != ci-fresh ]; then
    incus wait "$name" agent --timeout 300 < /dev/null
    timeout 300 incus exec "$name" -- cloud-init status --wait < /dev/null
    # runuser initializes the supplementary docker group inside the VM.
    runner=(--cwd "$RUNNER_HOME" --env "HOME=$RUNNER_HOME" -- runuser -u runner --)
  else
    local cache
    cache=$(cache_status)
    if [ "$cache" = 200 ]; then
      log "npm registry for $name: LAN cache $CACHE"
      # A user-level ~/.npmrc, which npm and pnpm 12 both read, ranks below a repository's own `.npmrc` registry
      # (env config would outrank it); corepack only reads its own env, and appends /<package> itself.
      # Install-time audit is off to save an uncached upstream POST per install; an explicit `npm audit` still works.
      printf 'registry=%s/\naudit=false\n' "$CACHE" |
        incus exec "$name" --user 1000 --group 1000 -- tee "$RUNNER_HOME/.npmrc" > /dev/null
      runner=(--env "COREPACK_NPM_REGISTRY=$CACHE" "${runner[@]}")
    else
      log "npm registry for $name: direct upstream (cache answered ${cache:-nothing})"
    fi
  fi
  printf '%s\n' "$cfg" | incus exec "$name" "${runner[@]}" /usr/local/bin/shipyard-jit-run > /dev/null 2>&1 &
  local pid=$!
  unset cfg
  watch "$pid"
  wait "$pid" || rc=$?
  log "runner of $name exited with $rc"
  finish
  return "$rc"
}

case ${1:-} in
  run|recover)
    [ "$#" = 2 ] || die "usage: $1 CLAIMDIR"
    [ "$(id -u)" != 0 ] || die "run as the unprivileged worker account"
    open_claim "$2" "$1"
    [ ! -f "done" ] || exit 0
    boot=$(clock boot) && [[ $boot =~ ^[A-Za-z0-9-]+$ ]] || die "host boot identity unavailable"
    if [ "$1" = run ]; then run
    else
      [ -f started ] || record started unissued
      finish recover
    fi ;;
  *) die "usage: ci-fresh-job.sh {run|recover} CLAIMDIR" ;;
# A long-running worker must never read appended script bytes after its command finishes.
esac; exit $?

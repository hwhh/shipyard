#!/usr/bin/env bash
# Run review-broker.sh against fake incus, curl, sha256sum and sleep (the process boundaries).
# The fake incus keeps ci-broker (config, devices, status) and pushed files as state, refuses a non-/dev/null stdin
# and anything it does not implement; the fake curl answers as the broker would, from the token and slot key that
# were pushed into the container.
set -euo pipefail
BH=/home/broker
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
REAL_HOME=$HOME
trap 'rm -rf -- "$T"' EXIT
export S="$T/s" CALLS="$T/calls" FIX="$T/fix" HOME="$T/h"
export CFG="$HOME/.config/shipyard-fresh"
mkdir -p "$T/bin" "$FIX" "$T/repo/scripts"
export PATH="$T/bin:$PATH"

# The installer validates the operator's inputs with node on the operator host. CI has none, so without one the same pinned
# image tests/review-broker.sh runs in stands in for it (no network, read-only, only the paths named in argv mounted).
if ! command -v node > /dev/null; then
  NODE_IMAGE=$(sed -n 's/^FROM \(node:[^ ]*\) AS node$/\1/p' "$ROOT/tests/review-broker.sh")
  [ -n "$NODE_IMAGE" ] || { echo "review-broker-install test: node image not found" >&2; exit 1; }
  cat > "$T/bin/node" <<SH
#!/usr/bin/env bash
mounts=(); for a in "\$@"; do [[ \$a == /* ]] && mounts+=("\$(dirname "\$a")"); done
args=(); for d in \$(printf '%s\\n' "\${mounts[@]}" | sort -u); do args+=(-v "\$d:\$d:ro"); done
export DOCKER_CONFIG=\${DOCKER_CONFIG:-$REAL_HOME/.docker}
exec docker run --rm --network none --read-only --cap-drop ALL --user "\$(id -u):\$(id -g)" "\${args[@]}" $NODE_IMAGE node "\$@"
SH
  chmod +x "$T/bin/node"
fi

hash() { shasum -a 256 "$1" | cut -d' ' -f1; }
printf 'node-fixture\n' > "$FIX/node"
SCRIPT="$T/repo/scripts/review-broker.sh"
sed "s/^NODE_SHA=.*/NODE_SHA=$(hash "$FIX/node")/" "$ROOT/scripts/review-broker.sh" > "$SCRIPT"
cp -R "$ROOT/scripts/broker-oidc" "$T/repo/scripts/"
cp "$ROOT/scripts/claude-setup-token.mjs" "$ROOT/scripts/build-source-access.mjs" "$ROOT/scripts/check-broker-inputs.mjs" "$ROOT/scripts/review-broker.mjs" "$ROOT/scripts/review-source-access.mjs" "$ROOT/scripts/review-group-peers.rb" "$ROOT/scripts/probe-review-providers.mjs" "$T/repo/scripts/"
const() { sed -n "s/^$1=//p" "$ROOT/scripts/review-broker.sh"; }
SDK_SHA=$(const SDK_SHA) CLAUDE_SHA=$(const CLAUDE_SHA) CODEX_SHA=$(const CODEX_SHA) CLAUDE_BINDING=$(const CLAUDE_BINDING) CODEX_BINDING=$(const CODEX_BINDING)
export SDK_SHA CLAUDE_SHA CODEX_SHA CLAUDE_BINDING CODEX_BINDING
[ ${#CLAUDE_SHA} = 64 ] && [ ${#CODEX_SHA} = 64 ] && [ ${#CLAUDE_BINDING} = 64 ] && [ ${#CODEX_BINDING} = 64 ] ||
  { echo "review-broker-install test: constants not found" >&2; exit 1; }
# The frozen hashes are the documented ones.
grep -qF "$CLAUDE_SHA" "$ROOT/docs/REVIEW_POOL_CAPABILITIES.md" && grep -qF "$CODEX_SHA" "$ROOT/docs/REVIEW_POOL_CAPABILITIES.md" && grep -qF "$SDK_SHA" "$ROOT/docs/REVIEW_POOL_CAPABILITIES.md" ||
  { echo "review-broker-install test: binary hashes differ from docs/REVIEW_POOL_CAPABILITIES.md" >&2; exit 1; }

cat > "$T/bin/sha256sum" <<'SH'
#!/usr/bin/env bash
exec shasum -a 256 "$@"
SH
cat > "$T/bin/sleep" <<'SH'
#!/usr/bin/env bash
echo "sleep $*" >> "$CALLS"
SH
cat > "$T/bin/curl" <<'SH'
#!/usr/bin/env bash
# Logs argv with whether broker-url existed at that moment.
echo "curl $* url-present=$([ -e "$CFG/broker-url" ] && echo yes || echo no)" >> "$CALLS"
out="" fmt="" hdr="" url=""
while [ $# -gt 0 ]; do
  case $1 in
    -o) out=$2; shift ;;
    -w) fmt=$2; shift ;;
    -H) hdr=${2#@}; shift ;;
    --url) url=$2; shift ;;
    http*) url=$1 ;;
  esac
  shift
done
case $url in
  https://nodejs.org/*)
    [ -z "${FAKE_BAD_NODE:-}" ] && cp "$FIX/node" "$out" || echo tampered > "$out"
    exit 0 ;;
esac
E=$S/fs/etc/shipyard-broker
authed() { [ -n "$hdr" ] && [ -s "$E/token" ] && grep -qxF "Authorization: Bearer $(cat "$E/token")" "$hdr"; }
keyed() { authed && grep -qxF "X-Shipyard-Slot-Key: $(cat "$E/slot.key")" "$hdr"; }
code=200 body='{}'
case ${url#http://198.51.100.1:8787} in
  /usage)
    if ! authed; then code=${FAKE_NOAUTH_CODE:-401}; body='{"error":"unauthorized"}'
    else
      code=${FAKE_USAGE_CODE:-200}
      body=${FAKE_USAGE_BODY:-}
      [ -n "$body" ] || body='{"schema":1,"observedAt":"2026-11-05T00:00:00Z","providers":{"claude":{"quota":{"state":"reported","windows":[{"kind":"weekly_all","state":"reported","usedPercent":82,"resetsAt":1793912400}]}},"codex":{"quota":{"state":"unknown","reason":"probe_failed"},"lease":{"held":false}}}}'
    fi ;;
  "/codex/lease?slot="*)
    if ! keyed; then code=403; body='{"error":"forbidden"}'
    else code=${FAKE_LEASE_CODE:-200}; body=$(jq -nc --arg h "${FAKE_HOLDER:-}" '{holder: (if $h == "" then null else $h end)}'); fi ;;
  *) echo "fake curl: unexpected $url" >&2; touch "$S/unknown"; exit 2 ;;
esac
[ -z "$out" ] || printf '%s' "$body" > "$out"
[ "$fmt" != '%{http_code}' ] || printf '%s' "$code"
SH
cat > "$T/bin/incus" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
echo "incus $*" >> "$CALLS"
I=$S/inst.json
unknown() { echo "fake incus: unexpected $*" >&2; touch "$S/unknown"; exit 2; }
# A read from a non-/dev/null stdin hangs over non-interactive ssh, and nothing secret may travel on it.
[ "$(ls -Li /dev/fd/0 | awk '{print $1}')" = "$(ls -Li /dev/null | awk '{print $1}')" ] ||
  { echo "stdin is not /dev/null: $*" >&2; touch "$S/unknown"; exit 2; }
need() { [ -e "$I" ] || { echo "Error: Instance not found" >&2; exit 1; }; }
edit() { jq "$@" "$I" > "$I.new"; mv "$I.new" "$I"; }
kv() { jq -n 'reduce $ARGS.positional[] as $p ({}; . + {($p | split("=")[0]): ($p | split("=")[1:] | join("="))})' --args "$@"; }
case "$1 ${2:-}" in
  "network get") if [ -n "${FAKE_GW_BAD:-}" ]; then echo "none"; else echo "198.51.100.1/24"; fi ;;
  "network list") [ -n "${FAKE_NO_NET:-}" ] && echo '[{"name":"lxdbr0"}]' || echo '[{"name":"lxdbr0"},{"name":"ci-fresh0"}]' ;;
  "storage list") [ -n "${FAKE_NO_POOL:-}" ] && echo '[{"name":"default"}]' || echo '[{"name":"default"},{"name":"ci"}]' ;;
  # As incus does: profile devices and config under the local ones, and its own volatile.* and image.* keys.
  "list --format")
    if [ -e "$I" ]; then
      jq -c '[{name:"other",status:"Running",config:{},devices:{}}, (. + {profiles: (.profiles // []),
        expanded_config: ((.profile_config // {}) + .config + {"volatile.base_image": "f00d", "image.os": "Ubuntu"}),
        expanded_devices: ((.profile_devices // {}) + .devices)} | del(.profile_config, .profile_devices))]' "$I"
    else echo '[]'; fi ;;
  "init images:ubuntu/24.04")
    [ ! -e "$I" ] || { echo "Error: exists" >&2; exit 1; }
    [ "$3 $4 $5 $6" = "ci-broker --no-profiles -s ci" ] || unknown "$@"
    shift 6; pairs=()
    while [ $# -gt 0 ]; do [ "$1" = -c ] || unknown "$@"; pairs+=("$2"); shift 2; done
    jq -n --argjson c "$(kv "${pairs[@]}")" '{name:"ci-broker",status:"Stopped",config:$c,
      devices:{root:{type:"disk",path:"/",pool:"ci"}}}' > "$I" ;;
  "config device")
    need; [ "$4" = ci-broker ] || unknown "$@"
    case $3 in
      set) edit --arg d "$5" --argjson kv "$(kv "${@:6}")" '.devices[$d] += $kv' ;;
      add) edit --arg d "$5" --argjson kv "$(kv "type=$6" "${@:7}")" '.devices[$d] = $kv' ;;
      *) unknown "$@" ;;
    esac ;;
  "config set") need; [ "$3" = ci-broker ] || unknown "$@"; edit --argjson kv "$(kv "${@:4}")" '.config += $kv' ;;
  "start ci-broker") need; [ "$(jq -r .status "$I")" != Running ] || { echo "Error: already running" >&2; exit 1; }; edit '.status="Running"' ;;
  "stop ci-broker") need; [ "$(jq -r .status "$I")" = Running ] || { echo "Error: already stopped" >&2; exit 1; }; edit '.status="Stopped"' ;;
  "file push")
    need; shift 2; uid=0 gid=0 mode=0644
    while [ "${1#--}" != "$1" ]; do
      case $1 in --uid) uid=$2 ;; --gid) gid=$2 ;; --mode) mode=$2 ;; *) unknown "$@" ;; esac
      shift 2
    done
    [ "${2%%/*}" = ci-broker ] || unknown "$@"
    p=/${2#ci-broker/}
    [ "${FAKE_PUSH_FAIL:-}" != "$(basename "$p")" ] || { echo "Error: push failed" >&2; exit 1; }
    mkdir -p "$S/fs$(dirname "$p")"; cp "$1" "$S/fs$p"
    echo "$p $uid $gid $mode" >> "$S/meta" ;;
  "exec ci-broker")
    need; [ "$(jq -r .status "$I")" = Running ] || { echo "Error: Instance is not running" >&2; exit 1; }
    shift 2; user="" group="" home=""
    while [ "$1" != -- ]; do
      case $1 in
        --user) user=$2 ;; --group) group=$2 ;; --cwd) ;;
        --env) [ "${2%%=*}" != HOME ] || home=${2#HOME=} ;;
        *) unknown "$@" ;;
      esac
      shift 2
    done
    shift
    case "$*" in
      "sha256sum "*/claude) [ "${FAKE_BAD_BIN:-}" = claude ] && echo "${CLAUDE_SHA%?}0  $2" || echo "$CLAUDE_SHA  $2" ;;
      "test -d /opt/shipyard-broker/runtime") [ -f "$S/providers-installed" ] ;;
      "sh -c rm -rf /opt/shipyard-broker/runtime && mv "*) touch "$S/providers-installed" ;;
      "sha256sum "*/sdk.mjs) [ "${FAKE_BAD_BIN:-}" = sdk.mjs ] && echo "wrong  $2" || echo "$SDK_SHA  $2" ;;
      "cat "*/claude-agent-sdk/package.json) jq -nc --arg v "${FAKE_SDK_VERSION:-0.3.296}" '{version:$v}' ;;
      "sha256sum "*/codex) [ "${FAKE_BAD_BIN:-}" = codex ] && echo "${CODEX_SHA%?}0  $2" || echo "$CODEX_SHA  $2" ;;
      "mv -f -- /etc/shipyard-broker/source-app."*|"mv -f -- /etc/shipyard-broker/build-producer."*|"mv -fT -- /etc/shipyard-broker/claude-setup-token."*) mv "$S/fs$4" "$S/fs$5" ;;
      "rm -f -- /etc/shipyard-broker/source-app."*|"rm -f -- /etc/shipyard-broker/build-producer.sha"|"rm -f -- /etc/shipyard-broker/claude-setup-token"*) rm -f "$S/fs$4" ;;
      "/opt/node/bin/node /opt/shipyard-broker/review-source-access.mjs check-config "*)
        jq -e '.clientId == "123" and .installation == 456 and .privateKey == "fixture-data"' "$S/fs$4" >/dev/null ;;
      "/opt/node/bin/node /opt/shipyard-broker/review-source-access.mjs identity "*)
        [[ "$4 $5 $6" == "/etc/shipyard-broker/broker.json example-org/demo 17" ]] || exit 1
        echo fixture-identity-received ;;
      "id -u broker") echo 999 ;;
      "id -g broker") echo 998 ;;
      "systemctl is-active shipyard-broker") echo active ;;
      "/opt/node/bin/node --version") echo v24.18.1 ;;
      "sh -c "*/var/lib/shipyard-broker/lease.json*)
        # The persisted lease, read as root; logged with whether the host broker config was still in place.
        echo "lease-read url-present=$([ -e "$CFG/broker-url" ] && echo yes || echo no)" >> "$CALLS"
        [ -z "${FAKE_LEASE_UNREADABLE:-}" ] || { echo "cat: Permission denied" >&2; exit 1; }
        L=$S/fs/var/lib/shipyard-broker/lease.json
        if [ -e "$L" ]; then echo present; cat "$L"; else echo absent; fi ;;
      "npm ls --depth=0 --json") echo '{"dependencies":{"@openai/codex":{"version":"0.166.0"}}}' ;;
      "/opt/node/bin/node /opt/shipyard-broker/probe-review-providers.mjs --discover --config "*)
        # The probe runs as the broker user with its HOME; anything else would read another login.
        [ "$user:$group:$home" = "999:998:/home/broker" ] || { echo '{"schema":1,"error":"absent_login"}'; exit 1; }
        p=$(jq -r .provider "$S/fs$5")
        mode=$(eval "echo \${FAKE_$(tr a-z A-Z <<< "$p")_DISCOVER:-match}")
        expected=$(eval "echo \$$(tr a-z A-Z <<< "$p")_BINDING")
        case $mode in
          match) jq -nc --arg b "$expected" '{schema:1,mode:"discovery",observedAccountBinding:$b,models:[]}' ;;
          other) jq -nc '{schema:1,mode:"discovery",observedAccountBinding:("ab" * 32),models:[]}' ;;
          error) echo '{"schema":1,"error":"absent_login","adoption":"deferred"}'; exit 1 ;;
        esac ;;
      *) ;;  # provisioning commands (apt, tar, npm install, systemctl ...) are asserted from the call log
    esac ;;
  *) unknown "$@" ;;
esac
SH
chmod +x "$T/bin/"*

fail() { echo "review-broker-install test: $*" >&2; cat "$T/out" >&2; exit 1; }
reset() {
  rm -rf "$S" "$HOME"; mkdir -p "$S" "$HOME" "$HOME/.config/shipyard-broker"; : > "$CALLS"; SEEDED=""
  printf '%s\n' '{"example-org/app-one":{"id":"1001","peer":"example-org/peer-lib","peerId":2001}}' > "$HOME/.config/shipyard-broker/build-origins.json"
  printf '%s\n' example-org/policy-repo > "$HOME/.config/shipyard-broker/policy-repo"
  printf '%s\n' example-org/review-policy > "$HOME/.config/shipyard-broker/review-policy-repo"
  unset FAKE_NO_NET FAKE_NO_POOL FAKE_BAD_NODE FAKE_BAD_BIN FAKE_SDK_VERSION FAKE_USAGE_CODE FAKE_NOAUTH_CODE FAKE_LEASE_CODE FAKE_HOLDER \
    FAKE_CLAUDE_DISCOVER FAKE_CODEX_DISCOVER FAKE_USAGE_BODY FAKE_PUSH_FAIL FAKE_LEASE_UNREADABLE
}
rb() {
  local rc=0
  : > "$CALLS"
  bash "$SCRIPT" "$@" < /dev/null > "$T/out" 2>&1 || rc=$?
  [ ! -e "$S/unknown" ] || fail "forbidden call"
  return "$rc"
}
ok() { rb "$@" || fail "$* failed"; }
ko() { rb "$@" && fail "$* succeeded"; return 0; }
called() { grep -qE -- "$1" "$CALLS" || fail "missing call: $1"; }
not_called() { ! grep -qE -- "$1" "$CALLS" || fail "unexpected call: $1"; }
said() { grep -qE -- "$1" "$T/out" || fail "output lacks: $1"; }
line_of() { grep -nE -- "$1" "$CALLS" | head -1 | cut -d: -f1; }
before() { [ "$(line_of "$1")" -lt "$(line_of "$2")" ] || fail "'$1' not before '$2'"; }
meta() { grep -qxF "$1" "$S/meta" || fail "no push '$1' in: $(cat "$S/meta" 2>/dev/null)"; }
inst() { jq -r "$1" "$S/inst.json"; }
no_mutation() {
  not_called '^incus (init|config|start|stop|file push|exec)'
  [ ! -e "$S/inst.json" ] || [ "$(cat "$S/inst.json")" = "$SEEDED" ] || fail "instance changed"
}
nothing_new_on_host() { [ ! -e "$CFG/broker-pending" ] && [ ! -e "$CFG/broker-url" ] || fail "host files written: $(ls -A "$CFG")"; }
secret_free() {  # no token or key value in any fake's argv, nor in the output
  local f v
  for f in "$CFG/broker-token" "$CFG/broker-admin.key" "$CFG/broker-pending/broker-token" "$CFG/broker-pending/broker-admin.key"; do
    [ -s "$f" ] || continue
    v=$(cat "$f")
    ! grep -qF "$v" "$CALLS" "$T/out" || fail "secret from $(basename "$f") leaked to argv or output"
  done
}
host_files() { (cd "$CFG" && ls -A | tr '\n' ' '); }
installed() { reset; ok install; }

# ---- install ----

installed
secret_free
called '^incus network list --format json'; called '^incus storage list --format json'
before '^incus storage list' '^curl -fsSL -o .* https://nodejs.org/dist/v24.18.1/node-v24.18.1-linux-x64.tar.gz'
before 'nodejs.org' '^incus init'
called '^incus init images:ubuntu/24.04 ci-broker --no-profiles -s ci -c boot.autostart=true -c limits.cpu=1 -c limits.memory=1GiB -c security.idmap.isolated=true -c security.nesting=false$'
called '^incus config device set ci-broker root size=6GiB$'
called '^incus config device add ci-broker eth0 nic network=ci-fresh0 security.mac_filtering=true security.ipv4_filtering=true security.port_isolation=true$'
called '^incus config device add ci-broker broker proxy listen=tcp:198.51.100.1:8787 connect=tcp:127.0.0.1:8787 bind=host$'
called 'apt-get install -y --no-install-recommends ca-certificates ruby$'
called 'useradd --system --create-home --shell /usr/sbin/nologin broker'
called '^incus exec ci-broker --cwd /opt/shipyard-broker/runtime.new .* -- npm install --omit=peer --ignore-scripts --save-exact --no-audit --no-fund @anthropic-ai/claude-agent-sdk@0.3.296 @anthropic-ai/claude-code@2.1.296 @openai/codex@0.166.0$'
for manifest in package.json package-lock.json; do
  cmp "$ROOT/scripts/broker-oidc/$manifest" "$S/fs/opt/shipyard-broker/oidc.new/$manifest"
done
called '^incus exec ci-broker --cwd /opt/shipyard-broker/oidc.new .* -- npm ci --ignore-scripts --no-audit --no-fund$'
called 'mv /opt/shipyard-broker/oidc.new/node_modules /opt/shipyard-broker/node_modules'
meta '/opt/shipyard-broker/build-source-access.mjs 0 0 0644'
called 'sha256sum /opt/shipyard-broker/runtime.new/node_modules/@anthropic-ai/claude-code-linux-x64/claude$'
called 'sha256sum /opt/shipyard-broker/runtime.new/node_modules/@openai/codex-linux-x64/vendor/x86_64-unknown-linux-musl/bin/codex$'
before 'sha256sum .*/codex$' 'mv /opt/shipyard-broker/runtime.new /opt/shipyard-broker/runtime'
before 'mv /opt/shipyard-broker/runtime.new' '^incus exec ci-broker -- systemctl restart shipyard-broker$'
called 'install -d -o 0 -g 998 -m 0750 /etc/shipyard-broker && install -d -o 999 -g 998 -m 0700 /var/lib/shipyard-broker && install -d -o 999 -g 998 -m 0700 '"$BH"'/.codex'
[ "$(inst '.status + " " + .config["boot.autostart"]')" = "Running true" ] || fail "container not running with autostart"
cmp -s "$FIX/node" "$S/fs/tmp/node.tgz" || fail "pushed node differs from the verified download"
meta "/etc/shipyard-broker/token 0 998 0640"; meta "/etc/shipyard-broker/slot.key 0 998 0640"
meta "/etc/shipyard-broker/broker.json 0 998 0640"; meta "/etc/systemd/system/shipyard-broker.service 0 0 0644"
meta "/opt/shipyard-broker/claude-setup-token.mjs 0 0 0644"; meta "/opt/shipyard-broker/review-broker.mjs 0 0 0644"; meta "/opt/shipyard-broker/probe-review-providers.mjs 0 0 0644"
cmp -s "$ROOT/scripts/review-broker.mjs" "$S/fs/opt/shipyard-broker/review-broker.mjs" || fail "review-broker.mjs differs"
cmp -s "$HOME/.config/shipyard-broker/build-origins.json" "$S/fs/etc/shipyard-broker/build-origins.json" || fail "build origins differ from the operator's file"
meta "/etc/shipyard-broker/build-origins.json 0 998 0640"
cmp -s "$ROOT/scripts/probe-review-providers.mjs" "$S/fs/opt/shipyard-broker/probe-review-providers.mjs" || fail "probe differs"
cmp -s "$CFG/broker-token" "$S/fs/etc/shipyard-broker/token" || fail "container token is not the host's"
cmp -s "$CFG/broker-admin.key" "$S/fs/etc/shipyard-broker/slot.key" || fail "container slot key is not the host's"
grep -qE '^[0-9a-f]{64}$' "$CFG/broker-token" && grep -qE '^[0-9a-f]{64}$' "$CFG/broker-admin.key" || fail "secrets not 32 random bytes hex"
cmp -s "$CFG/broker-token" "$CFG/broker-admin.key" && fail "token and slot key are equal"
[ "$(stat -c '%a' "$CFG/broker-token" 2>/dev/null || stat -f '%Lp' "$CFG/broker-token")" = 600 ] || fail "token not 0600"
[ "$(cat "$CFG/broker-url")" = http://198.51.100.1:8787 ] || fail "broker-url: $(cat "$CFG/broker-url")"
[ "$(host_files)" = "broker-admin.key broker-token broker-url " ] || fail "host files: $(host_files)"
jq -e '. == {listen:{host:"127.0.0.1",port:8787},policyRepo:"example-org/policy-repo",reviewPolicyRepo:"example-org/review-policy",buildOrigins:"/etc/shipyard-broker/build-origins.json",buildPinFile:"/etc/shipyard-broker/build-producer.sha",sourceConfigFile:"/etc/shipyard-broker/source-app.json",tokenFile:"/etc/shipyard-broker/token",slotKeyFile:"/etc/shipyard-broker/slot.key",
  node:"/opt/node/bin/node",probe:"/opt/shipyard-broker/probe-review-providers.mjs",
  probeConfigs:{claude:"/etc/shipyard-broker/probe-claude.json",codex:"/etc/shipyard-broker/probe-codex.json"},
  claudeTokenFile:"/etc/shipyard-broker/claude-setup-token",codexAuth:"'"$BH"'/.codex/auth.json",stateDir:"/var/lib/shipyard-broker"}' "$S/fs/etc/shipyard-broker/broker.json" > /dev/null ||
  fail "broker.json: $(cat "$S/fs/etc/shipyard-broker/broker.json")"
U=$S/fs/etc/systemd/system/shipyard-broker.service
for l in User=broker 'ExecStart=/opt/node/bin/node /opt/shipyard-broker/review-broker.mjs /etc/shipyard-broker/broker.json' \
  Restart=always RestartSec=5 NoNewPrivileges=yes PrivateTmp=yes ProtectSystem=strict \
  'ReadWritePaths=/var/lib/shipyard-broker /home/broker' WantedBy=multi-user.target; do
  grep -qxF "$l" "$U" || fail "unit lacks $l"
done
called '^incus exec ci-broker -- systemctl enable shipyard-broker$'
# The live check runs before broker-url exists: with the bearer in a header file, then without any header.
called '^curl -sS --max-time 150 -o .* -w %\{http_code\} -H @[^ ]+ --url http://198.51.100.1:8787/usage .*url-present=no$'
called '^curl -sS --max-time 30 -o /dev/null -w %\{http_code\} --url http://198.51.100.1:8787/usage .*url-present=no$'
not_called 'url-present=yes'
before 'systemctl restart shipyard-broker' '^curl -sS'
# A rerun on the correct container is the update path: no new container or devices, same secrets, files re-pushed, restart.
TOKEN_BEFORE=$(cat "$CFG/broker-token"); : > "$S/meta"
ok install
not_called '^incus (init|config device)'; not_called '^incus start'
called '^incus exec ci-broker -- systemctl restart shipyard-broker$'
not_called 'npm install --omit=peer'
called 'sha256sum /opt/shipyard-broker/runtime/node_modules/.*/claude$'
called 'sha256sum /opt/shipyard-broker/runtime/node_modules/.*/codex$'
called 'sha256sum /opt/shipyard-broker/runtime/node_modules/.*/sdk.mjs$'
called 'cat /opt/shipyard-broker/runtime/node_modules/@anthropic-ai/claude-agent-sdk/package.json$'
meta "/opt/shipyard-broker/review-broker.mjs 0 0 0644"
[ "$(cat "$CFG/broker-token")" = "$TOKEN_BEFORE" ] || fail "rerun replaced the token"
secret_free

# The operator places the App key once. Ordinary updates preserve both signing keys and never print them.
SLOT_BEFORE=$(cat "$CFG/broker-admin.key")
ko configure-source 123 456; said 'owner must place'
printf %s fixture-data > "$CFG/review-source-app.pem"
chmod 0644 "$CFG/review-source-app.pem"
ko configure-source 123 456; said 'mode 0600'
chmod 0600 "$CFG/review-source-app.pem"
ok configure-source 123 456
! grep -qF fixture-data "$T/out" "$CALLS" || fail "App key reached output or argv"
jq -e '.installation == 456' "$S/fs/etc/shipyard-broker/source-app.json" >/dev/null || fail "source config absent"
grep -qE '^/etc/shipyard-broker/source-app\.[^ ]+ 0 998 0640$' "$S/meta" || fail "source config ownership"
meta '/opt/shipyard-broker/review-source-access.mjs 0 0 0644'; meta '/opt/shipyard-broker/review-group-peers.rb 0 0 0644'
printf %s bad > "$CFG/review-source-app.pem"
ko configure-source 123 456; said 'invalid source App'
ok install; not_called 'file push .*source-app.json'
jq -e '.privateKey == "fixture-data"' "$S/fs/etc/shipyard-broker/source-app.json" >/dev/null || fail "update changed App key"
[ "$(cat "$CFG/broker-admin.key")" = "$SLOT_BEFORE" ] || fail "update changed broker signing key"
ok source-identity example-org/demo 17; said '^fixture-identity-received$'; secret_free


# Only the reviewed configure command installs a pin. A bad update and normal reinstall preserve it.
PIN="$S/fs/etc/shipyard-broker/build-producer.sha"
[ ! -e "$PIN" ] || fail "install enabled builds"
ko configure-build main; not_called '^incus'
sha=0123456789abcdef0123456789abcdef01234567
ok configure-build "$sha"; not_called 'systemctl'
grep -qE '^/etc/shipyard-broker/build-producer\.[^ ]+ 0 998 0640$' "$S/meta" || fail "build pin ownership"
[ "$(cat "$PIN")" = "$sha" ] || fail "build pin missing"
ko configure-build "${sha}0"; not_called '^incus'
# A producer set is one to eight lowercase hex SHAs, one per line; anything else exits 2 naming the problem and touches nothing.
ko configure-build; said '1 to 8'; not_called '^incus'
ko configure-build "$sha" "$sha" "$sha" "$sha" "$sha" "$sha" "$sha" "$sha" "$sha"; said '1 to 8'; not_called '^incus'
ko configure-build "$sha" "$(tr a-f A-F <<< "$sha")"; said 'producer SHA is not 40 lowercase hex'; not_called '^incus'
ko configure-build "$sha" nothex; said 'producer SHA is not 40 lowercase hex'; not_called '^incus'
ko configure-build "$sha" ""; said 'producer SHA is not 40 lowercase hex'; not_called '^incus'
[ "$(cat "$PIN")" = "$sha" ] || fail "a refused set replaced the build pin"
set8=(); for i in 1 2 3 4 5 6 7 8; do set8+=("$(printf '%d' "$i" | awk '{ s=""; for (i=0;i<40;i++) s = s $1; print s }')"); done
ok configure-build "${set8[@]}"; [ "$(wc -l < "$PIN" | tr -d ' ')" = 8 ] && [ "$(cat "$PIN")" = "$(printf '%s\n' "${set8[@]}")" ] || fail "eight-producer set not written one per line"
ok configure-build "$sha"; [ "$(cat "$PIN")" = "$sha" ] || fail "one-producer set not written"
ok install
[ "$(cat "$PIN")" = "$sha" ] || fail "reinstall replaced the build pin"
ok disable-build; not_called 'systemctl|source-app|lease.json'
[ ! -e "$PIN" ] || fail "build pin survived disable"

# Claude issuance uses a separate owner-only file, never the full login or Codex lease.
CLAUDE_INPUT="$CFG/claude-setup-token"
CLAUDE_STORE="$S/fs/etc/shipyard-broker/claude-setup-token"
[ ! -e "$CLAUDE_STORE" ] || fail "install enabled Claude issuance"
ko configure-claude; not_called '^incus'
setup_fixture='sk-ant-oat01-canary-fixture-only-token-value'
printf '%s\n' "$setup_fixture" > "$CLAUDE_INPUT"
chmod 0644 "$CLAUDE_INPUT"
ko configure-claude; not_called '^incus'; said 'mode 0600'
chmod 0600 "$CLAUDE_INPUT"
mv "$CLAUDE_INPUT" "$T/real-token"; ln -s "$T/real-token" "$CLAUDE_INPUT"
ko configure-claude; not_called '^incus'
rm "$CLAUDE_INPUT"; mv "$T/real-token" "$CLAUDE_INPUT"
ok configure-claude
not_called 'systemctl|lease.json|source-app|build-producer'
grep -qE '^/etc/shipyard-broker/claude-setup-token\.[^ ]+ 0 998 0640$' "$S/meta" || fail "Claude token staging ownership"
before '^incus file push .*claude-setup-token\.' '^incus exec .* mv -fT -- /etc/shipyard-broker/claude-setup-token\.'
[ "$(cat "$CLAUDE_STORE")" = "$setup_fixture" ] || fail "setup token was not stored"
! grep -qF "$setup_fixture" "$CALLS" "$T/out" || fail "setup token leaked"
for bad in 'sk-ant-oat01-short' "$setup_fixture " "$setup_fixture"$'\n\n' "$setup_fixture"$'\r\n'; do
  printf '%s' "$bad" > "$CLAUDE_INPUT"
  ko configure-claude; not_called '^incus'
  [ "$(cat "$CLAUDE_STORE")" = "$setup_fixture" ] || fail "invalid token replaced the store"
  ! grep -qF "$setup_fixture" "$CALLS" "$T/out" || fail "invalid setup token leaked"
done
printf '%s' "$setup_fixture-replacement" > "$CLAUDE_INPUT"
ok configure-claude
[ "$(cat "$CLAUDE_STORE")" = "$setup_fixture-replacement" ] || fail "replacement token was not stored"
ok install
[ "$(cat "$CLAUDE_STORE")" = "$setup_fixture-replacement" ] || fail "reinstall replaced token"
# A held lease must not prevent disabling Claude or be affected by it.
LEASE="$S/fs/var/lib/shipyard-broker/lease.json"
mkdir -p "$(dirname "$LEASE")"; printf '%s' '{"holder":"fresh-held-1"}' > "$LEASE"
ko disable-claude extra; not_called '^incus'
ok disable-claude; not_called 'systemctl|lease.json|source-app|build-producer'
[ ! -e "$CLAUDE_STORE" ] || fail "Claude token survived disable"
[ -e "$LEASE" ] || fail "Codex lease was removed"
! grep -qF "$setup_fixture" "$CALLS" "$T/out" || fail "setup token leaked"

# Malformed operator inputs change nothing, before pending credentials, provisioning or a runtime swap, on a running install...
installed
BROKER_BEFORE=$(cat "$S/fs/etc/shipyard-broker/broker.json"); ORIGINS_BEFORE=$(cat "$S/fs/etc/shipyard-broker/build-origins.json"); CODE_BEFORE=$(cat "$S/fs/opt/shipyard-broker/review-broker.mjs")
IN=$HOME/.config/shipyard-broker
refused() {  # a bad input: install fails before any incus change, curl or host file
  ko install; said 'invalid policy-repo, review-policy-repo or build-origins.json'; said 'nothing was changed'
  not_called '^incus (init|config|start|stop|file push|exec)'; not_called '^curl'; not_called 'systemctl'
}
for bad in '[]' '{' '{"example-org/app-one":null}'; do
  printf '%s\n' "$bad" > "$IN/build-origins.json"; refused
done
printf '%s\n' '{"example-org/app-one":{"id":"1001","peer":"example-org/peer-lib","peerId":2001}}' > "$IN/build-origins.json"
for bad in 'not-a-slug\n' '.example/policy-repo\n' '-x/y\n' 'x-/y\n' 'example-org/policy-repo\n\n' 'example-org/policy-repo \n' ' example-org/policy-repo\n'; do
  printf '%b' "$bad" > "$IN/policy-repo"; refused
done
printf '%s\n' example-org/policy-repo > "$IN/policy-repo"
# The review policy repository has the same strict shape, and must share the producer repository's owner.
for bad in 'not-a-slug\n' '.example/review-policy\n' 'example-org/review-policy\n\n' ' example-org/review-policy\n' 'other-org/review-policy\n'; do
  printf '%b' "$bad" > "$IN/review-policy-repo"; refused
done
printf '%s\n' example-org/review-policy > "$IN/review-policy-repo"
[ "$(cat "$S/fs/etc/shipyard-broker/broker.json")" = "$BROKER_BEFORE" ] && [ "$(cat "$S/fs/etc/shipyard-broker/build-origins.json")" = "$ORIGINS_BEFORE" ] ||
  fail "a bad input changed the installed config"
[ "$(cat "$S/fs/opt/shipyard-broker/review-broker.mjs")" = "$CODE_BEFORE" ] || fail "a bad input replaced the installed code"
# ...and on a fresh host: no container, no pending credentials, no host files.
reset; printf '%s\n' '{' > "$IN/build-origins.json"; refused; nothing_new_on_host; [ ! -e "$CFG/broker-pending" ] || fail "pending credentials created"
reset; printf 'example-org/policy-repo\n\n' > "$IN/policy-repo"; refused; nothing_new_on_host; [ ! -e "$CFG/broker-pending" ] || fail "pending credentials created"
# A single trailing newline, or none, is the file's terminator and publishes a broker.json that passes startup.
reset; printf 'example-org/policy-repo' > "$IN/policy-repo"; ok install
jq -e '.policyRepo == "example-org/policy-repo"' "$S/fs/etc/shipyard-broker/broker.json" > /dev/null || fail "unterminated policy-repo not published as the slug"

# ---- install refusals: nothing is created ----

reset
rm -f "$HOME/.config/shipyard-broker/build-origins.json"
ko install; said 'owner must place .*build-origins.json'; no_mutation; not_called '^curl'; nothing_new_on_host
reset; rm -f "$HOME/.config/shipyard-broker/policy-repo"
ko install; said 'owner must place .*policy-repo'; no_mutation; not_called '^curl'; nothing_new_on_host
reset; rm -f "$HOME/.config/shipyard-broker/review-policy-repo"
ko install; said 'owner must place .*review-policy-repo'; no_mutation; not_called '^curl'; nothing_new_on_host
reset
FAKE_NO_NET=1 ko install; said 'network ci-fresh0 is missing'; no_mutation; not_called '^curl'; nothing_new_on_host
reset; FAKE_NO_POOL=1 ko install; said 'storage pool ci is missing'; no_mutation; not_called '^curl'; nothing_new_on_host
for partial in broker-url "broker-url broker-admin.key" "broker-url broker-token" "broker-token broker-admin.key"; do
  reset; mkdir -p "$CFG"
  for f in $partial; do echo x > "$CFG/$f"; done
  ko install; said 'partial broker config'; no_mutation; not_called '^curl'
done
# An empty file is not set, as the slot loop counts it.
reset; mkdir -p "$CFG"; echo a > "$CFG/broker-token"; echo b > "$CFG/broker-admin.key"; : > "$CFG/broker-url"
ko install; said 'partial broker config'; no_mutation

# An existing ci-broker of another shape is the owner's call.
shaped() {  # jq edit of a correctly installed instance
  installed; edit_to=$(jq "$1" "$S/inst.json"); echo "$edit_to" > "$S/inst.json"; SEEDED=$(cat "$S/inst.json"); : > "$S/meta"
}
shaped 'del(.devices.eth0["security.port_isolation"])'
ko install; said 'different shape'; said 'device eth0 key security.port_isolation'; no_mutation
# Only names are printed, never values.
shaped '.devices.broker.listen = "tcp:0.0.0.0:8787"'
ko install; said 'different shape'; said 'device broker key listen'; no_mutation
grep -qF '0.0.0.0' "$T/out" && fail "value printed"
shaped 'del(.devices.broker)'
ko install; said 'different shape'; no_mutation
shaped '.config["security.nesting"] = "true"'
ko install; said 'different shape'; no_mutation
# The effective config counts, profiles included, and no credential reaches a container that widens the boundary.
shaped '.config["security.privileged"] = "true"'
ko install; said 'key security.privileged'; no_mutation; not_called 'nodejs.org'
shaped '.profile_devices = {host: {type: "disk", source: "/", path: "/mnt/host"}}'
ko install; said 'device host$'; no_mutation; not_called 'nodejs.org'
shaped '.profile_config = {"raw.lxc": "lxc.apparmor.profile=unconfined"}'
ko install; said 'key raw.lxc$'; no_mutation; not_called 'nodejs.org'
grep -qF 'unconfined' "$T/out" && fail "value printed"
shaped '.profiles = ["default"]'
ko install; said 'profile default$'; no_mutation; not_called 'nodejs.org'

# A node tarball that fails its hash installs nothing and creates nothing.
reset; FAKE_BAD_NODE=1 ko install; said 'SHA-256 mismatch for https://nodejs.org'; no_mutation; nothing_new_on_host

# A native binary that fails its hash is never swapped in, started or announced.
for b in claude codex sdk.mjs; do
  reset; FAKE_BAD_BIN=$b ko install; said "SHA-256 mismatch for .*$b\$"
  not_called 'mv /opt/shipyard-broker/runtime.new /opt/shipyard-broker/runtime'; not_called 'systemctl (enable|restart)'
  not_called '/opt/shipyard-broker/runtime( |$)'  # nothing touched the live runtime
  [ ! -e "$CFG/broker-url" ] || fail "broker-url written after a bad $b binary"
done

# A mismatched installed SDK version prevents reuse, and a mismatched replacement never goes live.
installed
FAKE_SDK_VERSION=0.0.0 ko install; called 'npm install --omit=peer'
not_called 'mv /opt/shipyard-broker/runtime.new /opt/shipyard-broker/runtime|systemctl (enable|restart)'

# A failed live check leaves broker-url unwritten and the secrets pending, so the slot loop sees no broker at all.
for c in "FAKE_USAGE_CODE=401" "FAKE_USAGE_CODE=500" "FAKE_NOAUTH_CODE=200" 'FAKE_USAGE_BODY={"schema":2}'; do
  reset; export "${c?}"
  ko install; said 'live check failed'
  [ "$(host_files)" = "broker-pending " ] || fail "$c: host files $(host_files)"
  unset FAKE_USAGE_CODE FAKE_NOAUTH_CODE FAKE_USAGE_BODY
done
# ...and the next install reuses those pending secrets and completes.
PENDING_TOKEN=$(cat "$CFG/broker-pending/broker-token")
ok install
[ "$(cat "$CFG/broker-token")" = "$PENDING_TOKEN" ] || fail "retry did not reuse the pending token"
[ "$(host_files)" = "broker-admin.key broker-token broker-url " ] || fail "after retry: $(host_files)"

# A stray file in broker-pending/ only makes the final rmdir warn: all three files are still in place and install exits 0.
reset; FAKE_USAGE_CODE=401 ko install; unset FAKE_USAGE_CODE
echo stray > "$CFG/broker-pending/stray"
ok install
for f in broker-token broker-admin.key broker-url; do [ -s "$CFG/$f" ] || fail "stray pending file: $f missing"; done
[ -e "$CFG/broker-pending/stray" ] || fail "stray file was removed"

# ---- bind ----

P=$S/fs/etc/shipyard-broker
installed; : > "$S/meta"
ok bind
said '^claude: matched yes$'; said '^codex: matched yes$'
called '^incus exec ci-broker --user 999 --group 998 --cwd /opt/shipyard-broker/empty --env HOME=/home/broker -- /opt/node/bin/node /opt/shipyard-broker/probe-review-providers.mjs --discover --config /etc/shipyard-broker/discover-claude.json$'
meta "/etc/shipyard-broker/probe-claude.json 0 998 0640"; meta "/etc/shipyard-broker/probe-codex.json 0 998 0640"
jq -e --arg b "$CLAUDE_BINDING" '. == {provider:"claude",
  executable:"/opt/shipyard-broker/runtime/node_modules/@anthropic-ai/claude-code-linux-x64/claude",
  home:"/home/broker",cwd:"/opt/shipyard-broker/empty",
  sdkModule:"/opt/shipyard-broker/runtime/node_modules/@anthropic-ai/claude-agent-sdk/sdk.mjs",sdkVersion:"0.3.296",
  accountBinding:$b,model:"sonnet",effort:"medium"}' "$P/probe-claude.json" > /dev/null || fail "probe-claude.json: $(cat "$P/probe-claude.json")"
jq -e --arg b "$CODEX_BINDING" '. == {provider:"codex",
  executable:"/opt/shipyard-broker/runtime/node_modules/@openai/codex-linux-x64/vendor/x86_64-unknown-linux-musl/bin/codex",
  home:"/home/broker",cwd:"/opt/shipyard-broker/empty",accountBinding:$b,model:"gpt-6.1-sol",effort:"medium"}' "$P/probe-codex.json" > /dev/null ||
  fail "probe-codex.json: $(cat "$P/probe-codex.json")"
# The probe accepts exactly these configs: discovery keys only, then the full selection.
DC=$(jq -c 'del(.accountBinding, .model, .effort)' "$P/probe-claude.json")
[ "$DC" = "$(jq -c . "$P/discover-claude.json")" ] || fail "discover config is not the probe config minus selection"

# A Claude mismatch binds Codex only and fails; nothing is written for Claude.
installed; FAKE_CLAUDE_DISCOVER=other ko bind
said '^claude: matched no$'; said '^codex: matched yes$'
[ ! -e "$P/probe-claude.json" ] || fail "probe-claude.json written on a mismatch"
[ -e "$P/probe-codex.json" ] || fail "codex not bound beside a Claude mismatch"
grep -qF "$(printf 'ab%.0s' $(seq 32))" "$T/out" && fail "observed binding printed"
# A discovery error fails with its code and writes nothing for that provider.
installed; FAKE_CODEX_DISCOVER=error ko bind
said '^codex: discovery failed \(absent_login\)$'; said '^claude: matched yes$'
[ ! -e "$P/probe-codex.json" ] || fail "probe-codex.json written on a discovery error"
# A failed push for one provider fails the command without claiming a match; the other is still bound.
installed; FAKE_PUSH_FAIL=probe-claude.json ko bind
grep -q '^claude: matched yes$' "$T/out" && fail "claude reported matched after a failed push"
said '^codex: matched yes$'; [ -e "$P/probe-codex.json" ] || fail "codex not bound beside a failed Claude push"
installed; FAKE_PUSH_FAIL=discover-codex.json ko bind
grep -q '^codex: matched yes$' "$T/out" && fail "codex reported matched after a failed push"
not_called '--discover --config /etc/shipyard-broker/discover-codex.json$'; said '^claude: matched yes$'
reset; ko bind; said 'not running'

# ---- status ----

installed
echo 'AUTH_CANARY_RT' > "$T/auth-canary"; mkdir -p "$S/fs$BH/.codex"; cp "$T/auth-canary" "$S/fs$BH/.codex/auth.json"
ok status
secret_free; ! grep -q AUTH_CANARY "$T/out" || fail "status printed auth contents"
said '^container: Running autostart=true$'; said '^service: active$'; said '^node: v24.18.1$'; said '^  @openai/codex@0.166.0$'
said '^broker-url: http://198.51.100.1:8787$'; said '^claude: quota reported$'; said '^  weekly_all reported used=82% resets=2026-'
said '^codex: quota unknown \(probe_failed\)$'; said '^  lease held: false$'; said '^lease holder: none$'
FAKE_HOLDER=fresh-shipyard-1-abc123 ok status; said '^lease holder: fresh-shipyard-1-abc123$'
reset; ok status; said '^container: missing$'; said '^broker-url: none'

# ---- rollback ----

LEASE=$S/fs/var/lib/shipyard-broker/lease.json
leased() { installed; mkdir -p "$(dirname "$LEASE")"; printf '%s' "$1" > "$LEASE"; }
# The service stops before the persisted lease is read, so no lease can be taken after the read; a held lease restarts
# it and changes nothing else.
refused_rollback() {  # message
  said "$1"
  [ "$(host_files)" = "broker-admin.key broker-token broker-url " ] || fail "refused rollback moved files: $(host_files)"
  before '^incus exec ci-broker -- systemctl stop shipyard-broker$' '^lease-read url-present=yes$'
  before '^lease-read' '^incus exec ci-broker -- systemctl start shipyard-broker$'
  not_called '^incus (stop|config set)'
  [ "$(inst '.status + " " + .config["boot.autostart"]')" = "Running true" ] || fail "refused rollback changed the container"
}
leased '{"holder":"fresh-shipyard-1-abc123","since":"2026-11-05T00:00:00Z"}'; ko rollback
refused_rollback 'held by fresh-shipyard-1-abc123'
not_called '^curl'  # the lease is read from its file, not over HTTP
# A lease file that cannot be read, or that names no valid holder, counts as held; an odd holder is not printed.
installed; FAKE_LEASE_UNREADABLE=1 ko rollback; refused_rollback 'cannot be read'
leased 'not json'; ko rollback; refused_rollback 'cannot be read'
leased '{"holder":"evil$(id)","since":"x"}'; ko rollback; refused_rollback 'cannot be read'
! grep -qF 'evil' "$T/out" || fail "odd holder printed"
leased ''; ko rollback; refused_rollback 'cannot be read'
installed
TOKEN_BEFORE=$(cat "$CFG/broker-token")
ok rollback
[ "$(host_files)" = "$(cd "$CFG" && ls -d broker-disabled-*) " ] || fail "after rollback: $(host_files)"
D=$(cd "$CFG" && ls -d broker-disabled-*)
[ "$(cd "$CFG/$D" && ls -A | tr '\n' ' ')" = "broker-admin.key broker-token broker-url " ] || fail "not all three moved together"
[ "$(cat "$CFG/$D/broker-token")" = "$TOKEN_BEFORE" ] || fail "moved token changed"
before '^incus exec ci-broker -- systemctl stop shipyard-broker$' '^lease-read url-present=yes$'
called '^incus stop ci-broker$'; not_called 'systemctl start'
[ "$(inst '.status + " " + .config["boot.autostart"]')" = "Stopped false" ] || fail "container not stopped with autostart off"
[ -e "$S/fs/etc/shipyard-broker/token" ] || fail "rollback removed container data"
# A second rollback has nothing to move and is harmless; install then brings the broker back with fresh secrets.
ok rollback
ok install
[ "$(inst '.status + " " + .config["boot.autostart"]')" = "Running true" ] || fail "reinstall after rollback"
[ "$(cat "$CFG/broker-token")" != "$TOKEN_BEFORE" ] || fail "reinstall reused the disabled token"
reset; mkdir -p "$CFG"; echo x > "$CFG/broker-url"; ko rollback; said 'partial broker config'

ko bogus
# The gateway is read from the existing ci-fresh0 bridge: missing or malformed refuses (source-identity runs the
# same preflight, so :330 covers it), and rollback never asks for it.
for sub in install bind status; do
  reset; FAKE_GW_BAD=1 ko "$sub"; said 'ci-fresh0 has no usable IPv4 address'; not_called '^curl'
done
reset; rc=0; FAKE_GW_BAD=1 bash "$SCRIPT" rollback < /dev/null > "$T/out" 2>&1 || rc=$?
! grep -q 'ci-fresh0 has no usable' "$T/out" || fail "rollback asked for the gateway"
# An installed broker-url that is not the bridge's gateway gets no credential request.
for sub in status bind; do
  installed; printf '%s\n' http://203.0.113.9:8787 > "$CFG/broker-url"; : > "$CALLS"
  ko "$sub"; said 'broker-url differs from the ci-fresh0 gateway'; not_called '^curl'
done
echo "review-broker-install: ok"

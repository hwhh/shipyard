#!/usr/bin/env bash
# The credential broker container ci-broker on the CI box (docs/REVIEW_BROKER.md). Run as sysmgr (incus-admin), no sudo.
#   review-broker.sh install | configure-claude | disable-claude | bind | status | rollback
set -euo pipefail
umask 077

REPO=$(cd "$(dirname "$0")/.." && pwd)
CFG=$HOME/.config/shipyard-fresh
# Secrets of an install that has not passed its live check. They move into $CFG only with broker-url, because the
# fresh worker treats a partial set of broker files in $CFG as a configuration error.
PENDING=$CFG/broker-pending
# The operator places these two here (not in $CFG, which the fresh worker reads); install pushes them and wires them into broker.json.
INPUTS=$HOME/.config/shipyard-broker
ORIGINS=$INPUTS/build-origins.json
POLICY_REPO=$INPUTS/policy-repo
REVIEW_POLICY_REPO=$INPUTS/review-policy-repo
CT=ci-broker
BROKER_HOME=/home/broker
NODE_VERSION=24.18.1
NODE_SHA=9f5eb6ac21845a66c493c91a253b1da32fd684e89e9b7202d4936982336be4ca
NODE_URL=https://nodejs.org/dist/v$NODE_VERSION/node-v$NODE_VERSION-linux-x64.tar.gz
SDK_VERSION=0.3.296
PACKAGES=("@anthropic-ai/claude-agent-sdk@$SDK_VERSION" @anthropic-ai/claude-code@2.1.296 @openai/codex@0.166.0)
OPT=/opt/shipyard-broker
RUNTIME=$OPT/runtime
EMPTY=$OPT/empty
ETC=/etc/shipyard-broker
# --ignore-scripts leaves node_modules/.bin/claude a placeholder stub; the native binaries are used directly.
CLAUDE_BIN=node_modules/@anthropic-ai/claude-code-linux-x64/claude
CODEX_BIN=node_modules/@openai/codex-linux-x64/vendor/x86_64-unknown-linux-musl/bin/codex
SDK_MODULE=node_modules/@anthropic-ai/claude-agent-sdk/sdk.mjs
# Frozen hashes: docs/REVIEW_POOL_CAPABILITIES.md, "Frozen candidate executable bytes".
CLAUDE_SHA=24972e3bc859fab2b46ed4c1e51f7d6130f06d3bd550811a114640de3370d0de
CODEX_SHA=b8a11fedf24b2dfb59a70c9e52b030f9a508dcd49cd2dd0d41956f4c785156b8
SDK_SHA=5cf6f15237f9c84e6e5b724a10180478732457168921d7aa3e02632037cce299
# Expected account bindings, established out of band (docs/REVIEW_POOL_CAPABILITIES.md, spike k1).
CLAUDE_BINDING=100d7680949bcf672e9554cc1ffc36c71ea2fe50c42f057530be8110d414c6e1
CODEX_BINDING=66df727467698c15c4ee06591bb7758245b0ad60102ca27f5fd3bceff3f0e8c5

die() { echo "review-broker: $*" >&2; exit 1; }
bx() { incus exec "$CT" -- "$@" < /dev/null; }

WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT

# ---- host state ----------------------------------------------------------------------------------------------

# Prints all, none or partial, by the slot loop's own rule: a file counts only when non-empty.
host_config() {
  local f present=0 set=0
  for f in broker-token broker-admin.key broker-url; do
    [ ! -e "$CFG/$f" ] || present=$((present + 1))
    [ ! -s "$CFG/$f" ] || set=$((set + 1))
  done
  if [ "$set" -eq 3 ]; then echo all; elif [ "$present" -eq 0 ]; then echo none; else echo partial; fi
}

instance() {  # the ci-broker entry of incus list, or empty
  local out
  out=$(incus list --format json < /dev/null) || die "cannot list instances"
  jq -c --arg n "$CT" '.[] | select(.name == $n)' <<< "$out"
}

# What makes an existing ci-broker differ from the effective shape install creates, by name only: profiles, expanded
# devices, and expanded config other than incus's own volatile.* and image.* keys. boot.autostart is left out because
# rollback turns it off and install back on; security.nesting and security.privileged may be absent or false.
shape_diff() {
  jq -r --argjson want "$(expected_shape)" '
    (.profiles // [] | .[] | "profile " + .),
    ((.expanded_devices // {}) as $have | $want.devices as $w | ($have + $w) | keys[] as $d |
      if $have[$d] == null or $w[$d] == null then "device " + $d
      else ($have[$d] + $w[$d]) | keys[] | select($have[$d][.] != $w[$d][.]) | "device " + $d + " key " + . end),
    ((.expanded_config // {}) | with_entries(select(
        (.key | test("^(volatile|image)[.]") or . == "boot.autostart") or
        ((.key == "security.nesting" or .key == "security.privileged") and .value == "false") | not))) as $have |
      $want.config as $w | ($have + $w) | keys[] | select($have[.] != $w[.]) | "key " + .'
}
expected_shape() {
  cat <<JSON
{"config": {"limits.cpu": "1", "limits.memory": "1GiB", "security.idmap.isolated": "true"},
 "devices": {
   "root": {"type": "disk", "path": "/", "pool": "ci", "size": "6GiB"},
   "eth0": {"type": "nic", "network": "ci-fresh0", "security.mac_filtering": "true", "security.ipv4_filtering": "true",
            "security.port_isolation": "true"},
   "broker": {"type": "proxy", "listen": "tcp:$FRESH_GW:8787", "connect": "tcp:127.0.0.1:8787", "bind": "host"}}}
JSON
}

broker_ids() {  # sets BUID and BGID, the broker user inside the container
  BUID=$(bx id -u broker) || die "no broker user in $CT"
  BGID=$(bx id -g broker) || die "no broker group in $CT"
}

push() {  # src dest uid gid mode
  incus file push --uid "$3" --gid "$4" --mode "$5" "$1" "$CT$2" < /dev/null
}

# GET from the broker with the bearer (and the slot key) in a header file, never argv. Body to $WORK/body; prints the code.
# The broker listens on the existing ci-fresh0 bridge's own address; read it from Incus, fail closed if absent.
gateway() {
  local o='(0|[1-9][0-9]?|1[0-9][0-9]|2[0-4][0-9]|25[0-5])' addr
  addr=$(incus network get ci-fresh0 ipv4.address < /dev/null 2> /dev/null) || addr=
  [[ $addr =~ ^$o\.$o\.$o\.$o/[0-9]{1,2}$ ]] || die "ci-fresh0 has no usable IPv4 address"
  FRESH_GW=${addr%/*}
  URL=http://$FRESH_GW:8787
}
# Credentials go only to the gateway URL: an installed broker-url that differs is refused before any request.
installed_url_matches() {
  [ "$(cat "$CFG/broker-url")" = "$URL" ] || die "the installed broker-url differs from the ci-fresh0 gateway URL $URL; reinstall"
}
get() {  # path [key]
  local hdr=$WORK/hdr code
  { printf 'Authorization: Bearer %s\n' "$(cat "$TOKEN")"
    [ -z "${2:-}" ] || printf 'X-Shipyard-Slot-Key: %s\n' "$(cat "$KEY")"; } > "$hdr"
  code=$(curl -sS --max-time 150 -o "$WORK/body" -w '%{http_code}' -H @"$hdr" --url "$URL$1" < /dev/null) || code=000
  rm -f "$hdr"
  echo "$code"
}

lease_holder() {  # prints the holder, empty if none; fails if the broker cannot say
  [ "$(get "/codex/lease?slot=$1" key)" = 200 ] || return 1
  jq -e 'type == "object" and has("holder") and (.holder == null or (.holder | type == "string"))' "$WORK/body" > /dev/null 2>&1 ||
    return 1
  jq -r '.holder // ""' "$WORK/body"
}

# ---- install ---------------------------------------------------------------------------------------------------

preflight() {  # every refusal comes before anything is created
  local out inst bad
  out=$(incus network list --format json < /dev/null) || die "cannot list networks"
  jq -e 'any(.[]; .name == "ci-fresh0")' <<< "$out" > /dev/null || die "network ci-fresh0 is missing (ci-box-host.sh)"
  gateway
  out=$(incus storage list --format json < /dev/null) || die "cannot list storage pools"
  jq -e 'any(.[]; .name == "ci")' <<< "$out" > /dev/null || die "storage pool ci is missing"
  [ "$(host_config)" != partial ] ||
    die "partial broker config in $CFG: broker-token, broker-admin.key and broker-url must all be set or all be absent"
  inst=$(instance)
  [ -n "$inst" ] || return 0
  bad=$(shape_diff <<< "$inst") || die "cannot read the $CT config"
  [ -z "$bad" ] || die "$CT exists with a different shape; the owner decides what to do with it: ${bad//$'\n'/, }"
}

secrets() {  # sets TOKEN and KEY: the live ones on an update, else pending ones, created once
  local f
  if [ "$(host_config)" = all ]; then TOKEN=$CFG/broker-token KEY=$CFG/broker-admin.key; return; fi
  mkdir -p -- "$PENDING"
  for f in broker-token broker-admin.key; do
    [ -s "$PENDING/$f" ] || od -An -N32 -tx1 /dev/urandom | tr -d ' \n' > "$PENDING/$f"
  done
  TOKEN=$PENDING/broker-token KEY=$PENDING/broker-admin.key
}

create() {
  incus init images:ubuntu/24.04 "$CT" --no-profiles -s ci -c boot.autostart=true -c limits.cpu=1 -c limits.memory=1GiB \
    -c security.idmap.isolated=true -c security.nesting=false < /dev/null
  incus config device set "$CT" root size=6GiB < /dev/null
  incus config device add "$CT" eth0 nic network=ci-fresh0 security.mac_filtering=true security.ipv4_filtering=true \
    security.port_isolation=true < /dev/null
  # Guests and the host reach the broker only here; it listens on loopback inside.
  incus config device add "$CT" broker proxy listen=tcp:$FRESH_GW:8787 connect=tcp:127.0.0.1:8787 bind=host < /dev/null
}

check_bin() {  # path sha
  local got
  got=$(bx sha256sum "$1" | cut -d' ' -f1) || return 1
  [ "$got" = "$2" ] || { echo "review-broker: SHA-256 mismatch for $1" >&2; return 1; }
}

check_providers() {  # installed or candidate runtime
  check_bin "$1/$CLAUDE_BIN" "$CLAUDE_SHA" || return 1
  check_bin "$1/$CODEX_BIN" "$CODEX_SHA" || return 1
  check_bin "$1/$SDK_MODULE" "$SDK_SHA" || return 1
  bx cat "$1/${SDK_MODULE%/*}/package.json" | jq -e --arg v "$SDK_VERSION" '.version == $v' > /dev/null ||
    { echo "review-broker: SDK version mismatch" >&2; return 1; }
}

write_files() {
  jq -n --arg etc "$ETC" --arg opt "$OPT" --arg home "$BROKER_HOME" --rawfile policy "$WORK/policy-repo" --rawfile review "$WORK/review-policy-repo" '{
    policyRepo: ($policy | rtrimstr("\n")), reviewPolicyRepo: ($review | rtrimstr("\n")), buildOrigins: "\($etc)/build-origins.json",
    listen: {host: "127.0.0.1", port: 8787},
    buildPinFile: "\($etc)/build-producer.sha", sourceConfigFile: "\($etc)/source-app.json", tokenFile: "\($etc)/token", slotKeyFile: "\($etc)/slot.key",
    node: "/opt/node/bin/node", probe: "\($opt)/probe-review-providers.mjs",
    probeConfigs: {claude: "\($etc)/probe-claude.json", codex: "\($etc)/probe-codex.json"},
    claudeTokenFile: "\($etc)/claude-setup-token", codexAuth: "\($home)/.codex/auth.json", stateDir: "/var/lib/shipyard-broker"}' > "$WORK/broker.json"
  cat > "$WORK/shipyard-broker.service" <<EOF
[Unit]
Description=Shipyard review credential broker
After=network-online.target
Wants=network-online.target

[Service]
User=broker
ExecStart=/opt/node/bin/node $OPT/review-broker.mjs $ETC/broker.json
Restart=always
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ReadWritePaths=/var/lib/shipyard-broker /home/broker

[Install]
WantedBy=multi-user.target
EOF
}

# The broker answers /usage with schema 1 to the bearer, and 401 without it.
live_check() {
  local code i
  for i in $(seq 30); do
    code=$(get /usage)
    [ "$code" = 000 ] || break  # no HTTP answer yet: the service is starting
    [ "$i" -eq 30 ] || sleep 2
  done
  [ "$code" = 200 ] || { echo "review-broker: GET /usage answered $code" >&2; return 1; }
  jq -e '.schema == 1' "$WORK/body" > /dev/null 2>&1 || { echo "review-broker: GET /usage is not schema 1" >&2; return 1; }
  code=$(curl -sS --max-time 30 -o /dev/null -w '%{http_code}' --url "$URL/usage" < /dev/null) || code=000
  [ "$code" = 401 ] || { echo "review-broker: GET /usage without the bearer answered $code" >&2; return 1; }
}

# Snapshots the operator's two inputs once and validates the snapshots with the broker's own validators, before anything
# else changes. Everything published later comes from these snapshots, never from the live files.
snapshot_inputs() {
  [ -s "$ORIGINS" ] || die "owner must place $ORIGINS (build origins)"
  [ -s "$POLICY_REPO" ] || die "owner must place $POLICY_REPO (the owner/name slug of the build producer repository)"
  [ -s "$REVIEW_POLICY_REPO" ] || die "owner must place $REVIEW_POLICY_REPO (the owner/name slug of the private repository holding review-groups/)"
  command -v node > /dev/null || die "node is required to validate the broker inputs"
  cp -- "$ORIGINS" "$WORK/build-origins.json"
  cp -- "$POLICY_REPO" "$WORK/policy-repo"
  cp -- "$REVIEW_POLICY_REPO" "$WORK/review-policy-repo"
  node "$REPO/scripts/check-broker-inputs.mjs" "$WORK/policy-repo" "$WORK/build-origins.json" "$WORK/review-policy-repo" ||
    die "invalid policy-repo, review-policy-repo or build-origins.json; nothing was changed"
}

do_install() {
  local inst got
  snapshot_inputs
  preflight
  # Verified before anything is created: a bad tarball installs nothing.
  curl -fsSL -o "$WORK/node.tgz" "$NODE_URL" || die "download failed: $NODE_URL"
  got=$(sha256sum "$WORK/node.tgz" | cut -d' ' -f1)
  [ "$got" = "$NODE_SHA" ] || die "SHA-256 mismatch for $NODE_URL"
  secrets

  inst=$(instance)
  [ -n "$inst" ] || create
  incus config set "$CT" boot.autostart=true < /dev/null
  [ "$(jq -r '.status // ""' <<< "$inst")" = Running ] || incus start "$CT" < /dev/null
  for _ in $(seq 30); do bx getent hosts archive.ubuntu.com > /dev/null 2>&1 && break; sleep 2; done
  bx apt-get update
  bx env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates ruby
  bx sh -c 'id broker >/dev/null 2>&1 || useradd --system --create-home --shell /usr/sbin/nologin broker'
  broker_ids

  # Node and the runtime are staged and swapped in only once verified, so the service never runs unverified bytes.
  incus file push "$WORK/node.tgz" "$CT/tmp/node.tgz" < /dev/null
  bx sh -c 'rm -rf /opt/node.new && mkdir -p /opt/node.new && tar -xzf /tmp/node.tgz -C /opt/node.new --strip-components=1 &&
    rm -f /tmp/node.tgz && rm -rf /opt/node && mv /opt/node.new /opt/node'
  # Reinstalling unchanged providers exhausts the broker's 1 GiB memory. Reuse only verified bytes.
  if [ -z "$inst" ] || ! bx test -d "$RUNTIME" || ! check_providers "$RUNTIME"; then
    bx sh -c "rm -rf $RUNTIME.new && mkdir -p $RUNTIME.new $EMPTY"
    incus exec "$CT" --cwd "$RUNTIME.new" --env HOME=/root --env PATH=/opt/node/bin:/usr/bin:/bin -- \
      npm install --omit=peer --ignore-scripts --save-exact --no-audit --no-fund "${PACKAGES[@]}" < /dev/null
    check_providers "$RUNTIME.new"
    bx sh -c "rm -rf $RUNTIME && mv $RUNTIME.new $RUNTIME"
  fi

  bx sh -c "rm -rf $OPT/oidc.new && mkdir -p $OPT/oidc.new"
  for manifest in package.json package-lock.json; do
    push "$REPO/scripts/broker-oidc/$manifest" "$OPT/oidc.new/$manifest" 0 0 0644
  done
  incus exec "$CT" --cwd "$OPT/oidc.new" --env HOME=/root --env PATH=/opt/node/bin:/usr/bin:/bin -- \
    npm ci --ignore-scripts --no-audit --no-fund < /dev/null
  bx sh -c "rm -rf $OPT/node_modules && mv $OPT/oidc.new/node_modules $OPT/node_modules && rm -rf $OPT/oidc.new"
  push "$REPO/scripts/build-source-access.mjs" "$OPT/build-source-access.mjs" 0 0 0644
  push "$REPO/scripts/review-group-peers.rb" "$OPT/review-group-peers.rb" 0 0 0644
  push "$REPO/scripts/review-source-access.mjs" "$OPT/review-source-access.mjs" 0 0 0644
  push "$REPO/scripts/claude-setup-token.mjs" "$OPT/claude-setup-token.mjs" 0 0 0644
  push "$REPO/scripts/review-broker.mjs" "$OPT/review-broker.mjs" 0 0 0644
  push "$REPO/scripts/probe-review-providers.mjs" "$OPT/probe-review-providers.mjs" 0 0 0644

  bx sh -c "install -d -o 0 -g $BGID -m 0750 $ETC && install -d -o $BUID -g $BGID -m 0700 /var/lib/shipyard-broker && install -d -o $BUID -g $BGID -m 0700 $BROKER_HOME/.codex"
  push "$TOKEN" "$ETC/token" 0 "$BGID" 0640
  push "$KEY" "$ETC/slot.key" 0 "$BGID" 0640
  write_files
  push "$WORK/build-origins.json" "$ETC/build-origins.json" 0 "$BGID" 0640
  push "$WORK/broker.json" "$ETC/broker.json" 0 "$BGID" 0640
  push "$WORK/shipyard-broker.service" /etc/systemd/system/shipyard-broker.service 0 0 0644
  bx systemctl daemon-reload
  bx systemctl enable shipyard-broker
  bx systemctl restart shipyard-broker

  live_check || die "live check failed; broker-url not written"
  local promoted=0
  if [ "$TOKEN" = "$PENDING/broker-token" ]; then
    mv -- "$PENDING/broker-admin.key" "$PENDING/broker-token" "$CFG/"
    promoted=1
  fi
  # Last, right after the secrets move (nothing that can fail in between): with broker-url the slot loop starts using the broker.
  printf '%s\n' "$URL" > "$CFG/broker-url"
  [ "$promoted" = 0 ] || rmdir -- "$PENDING" 2> /dev/null || echo "review-broker: warning: $PENDING is not empty; left in place" >&2
  echo "review-broker: installed; $URL answers"
}

# The source App and broker login have independent lifecycles. Only configure-source replaces the stored App.
configure_source() {
  local pem=$CFG/review-source-app.pem stage
  [[ "$#" = 2 && "$1" =~ ^(Iv[A-Za-z0-9]{1,80}|[1-9][0-9]{0,15})$ && "$2" =~ ^[1-9][0-9]{0,15}$ ]] ||
    die "configure-source requires the public App/client ID and installation ID"
  [[ -f "$pem" && ! -L "$pem" && -O "$pem" ]] || die "owner must place review-source-app.pem"
  [ "$(stat -c '%a' "$pem" 2>/dev/null || stat -f '%Lp' "$pem")" = 600 ] ||
    die "review-source-app.pem requires mode 0600"
  preflight
  [ "$(host_config)" = all ] || die "install the broker before configuring source"
  broker_ids
  jq -n --arg id "$1" --argjson install "$2" --rawfile key "$pem" \
    '{clientId:$id,installation:$install,privateKey:$key}' > "$WORK/source-app.json"
  stage="$ETC/source-app.${WORK##*/}"
  push "$WORK/source-app.json" "$stage" 0 "$BGID" 0640
  if ! bx /opt/node/bin/node "$OPT/review-source-access.mjs" check-config "$stage"; then
    bx rm -f -- "$stage"
    die "invalid source App configuration"
  fi
  bx mv -f -- "$stage" "$ETC/source-app.json"
  echo "review-broker: source App configured"
}

# The inference token has its own lifecycle, independent of the provider logins and Codex lease.
configure_claude() {
  [ "$#" = 0 ] || die "configure-claude takes no arguments"
  command -v node > /dev/null || die "node is required to validate the Claude setup token"
  node "$REPO/scripts/claude-setup-token.mjs" "$CFG/claude-setup-token" > "$WORK/claude-setup-token" ||
    die "Claude setup token was not changed"
  preflight
  [ "$(host_config)" = all ] || die "install the broker before configuring Claude"
  broker_ids
  local stage="$ETC/claude-setup-token.${WORK##*/}"
  if ! push "$WORK/claude-setup-token" "$stage" 0 "$BGID" 0640 || ! bx mv -fT -- "$stage" "$ETC/claude-setup-token"; then
    bx rm -f -- "$stage"
    die "Claude setup token was not changed"
  fi
  echo "review-broker: Claude setup token configured"
}

disable_claude() {
  [ "$#" = 0 ] || die "disable-claude takes no arguments"
  preflight
  [ "$(host_config)" = all ] || die "install the broker before configuring Claude"
  bx rm -f -- "$ETC/claude-setup-token"
  echo "review-broker: Claude setup token disabled"
}

configure_build() {
  local sha stage="$ETC/build-producer.${WORK##*/}"
  [[ "$#" -ge 1 && "$#" -le 8 ]] || { echo "review-broker: configure-build requires 1 to 8 reviewed producer commit SHAs" >&2; exit 2; }
  for sha; do
    [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "review-broker: producer SHA is not 40 lowercase hex" >&2; exit 2; }
  done
  preflight
  [ "$(host_config)" = all ] || die "install the broker before configuring build access"
  broker_ids
  printf '%s\n' "$@" > "$WORK/build-producer.sha"
  push "$WORK/build-producer.sha" "$stage" 0 "$BGID" 0640
  bx mv -f -- "$stage" "$ETC/build-producer.sha"
}

disable_build() {
  [ "$#" = 0 ] || die "disable-build takes no arguments"
  preflight
  [ "$(host_config)" = all ] || die "install the broker before configuring build access"
  bx rm -f -- "$ETC/build-producer.sha"
}

source_identity() {
  [ "$#" = 2 ] || die "source-identity requires the canonical owner/repo and numeric repository ID"
  [ ! -t 1 ] || die "source-identity requires a pipe to the protected GitHub secret"
  preflight
  [ "$(host_config)" = all ] || die "install the broker before enrolling a repository"
  bx /opt/node/bin/node "$OPT/review-source-access.mjs" identity "$ETC/broker.json" "$1" "$2"
}

# ---- bind ------------------------------------------------------------------------------------------------------

discover_config() {  # provider
  local exe=$RUNTIME/$CLAUDE_BIN
  [ "$1" = claude ] || exe=$RUNTIME/$CODEX_BIN
  jq -n --arg p "$1" --arg exe "$exe" --arg sdk "$RUNTIME/$SDK_MODULE" --arg version "$SDK_VERSION" --arg cwd "$EMPTY" '
    {provider: $p, executable: $exe, home: "/home/broker", cwd: $cwd} +
    if $p == "claude" then {sdkModule: $sdk, sdkVersion: $version} else {} end'
}

# Binds one provider: its probe config is written only when the logged-in account is the expected one.
# It runs under `|| rc=1`, where errexit is off, so every step returns on failure explicitly.
bind_one() {  # provider expected-binding model effort
  local p=$1 out observed err rc=0
  discover_config "$p" > "$WORK/discover-$p.json" || return 1
  push "$WORK/discover-$p.json" "$ETC/discover-$p.json" 0 0 0644 || return 1
  out=$(incus exec "$CT" --user "$BUID" --group "$BGID" --cwd "$EMPTY" --env HOME=/home/broker -- \
    /opt/node/bin/node "$OPT/probe-review-providers.mjs" --discover --config "$ETC/discover-$p.json" < /dev/null) || rc=$?
  observed=$(jq -r 'select(type == "object") | .observedAccountBinding | select(type == "string")' <<< "$out" 2> /dev/null) ||
    observed=""
  if [ "$rc" -ne 0 ] || [ -z "$observed" ]; then
    err=$(jq -r 'select(type == "object") | .error | select(type == "string" and test("^[a-z_]{1,64}$"))' <<< "$out" 2> /dev/null) ||
      err=""
    echo "$p: discovery failed (${err:-no result})"
    return 1
  fi
  if [ "$observed" != "$2" ]; then
    echo "$p: matched no"
    return 1
  fi
  jq --arg b "$2" --arg m "$3" --arg e "$4" '. + {accountBinding: $b, model: $m, effort: $e}' "$WORK/discover-$p.json" \
    > "$WORK/probe-$p.json" || return 1
  push "$WORK/probe-$p.json" "$ETC/probe-$p.json" 0 "$BGID" 0640 || return 1
  echo "$p: matched yes"
}

# Each provider is bound on its own: a mismatch for one leaves the other bound, and fails the command.
do_bind() {
  gateway
  [ "$(host_config)" != all ] || installed_url_matches
  local inst rc=0
  inst=$(instance)
  [ "$(jq -r '.status // ""' <<< "$inst")" = Running ] || die "$CT is not running (install first)"
  broker_ids
  bind_one claude "$CLAUDE_BINDING" sonnet medium || rc=1
  bind_one codex "$CODEX_BINDING" gpt-6.1-sol medium || rc=1
  return "$rc"
}

# ---- status and rollback ---------------------------------------------------------------------------------------

do_status() {
  gateway
  local inst holder
  inst=$(instance)
  if [ -z "$inst" ]; then echo "container: missing"; else
    jq -r '"container: \(.status) autostart=\(.config["boot.autostart"] // "unset")"' <<< "$inst"
  fi
  if [ "$(jq -r '.status // ""' <<< "$inst")" = Running ]; then
    echo "service: $(bx systemctl is-active shipyard-broker 2> /dev/null || true)"
    echo "node: $(bx /opt/node/bin/node --version 2> /dev/null || echo unknown)"
    echo "packages:"
    incus exec "$CT" --cwd "$RUNTIME" --env HOME=/root --env PATH=/opt/node/bin:/usr/bin:/bin -- npm ls --depth=0 --json \
      < /dev/null 2> /dev/null | jq -r '.dependencies // {} | to_entries[] | "  \(.key)@\(.value.version)"' 2> /dev/null || true
  fi
  case $(host_config) in
    none) echo "broker-url: none (broker disabled)"; return 0 ;;
    partial) echo "broker-url: partial config in $CFG"; return 1 ;;
  esac
  echo "broker-url: $(cat "$CFG/broker-url")"
  installed_url_matches
  TOKEN=$CFG/broker-token KEY=$CFG/broker-admin.key
  if [ "$(get /usage)" = 200 ]; then
    jq -r '.providers | to_entries[] |
      "\(.key): quota \(.value.quota.state)\(if .value.quota.reason then " (\(.value.quota.reason))" else "" end)",
      (.value.quota.windows // [] | .[] | "  \(.kind // .bucket // "window") \(.state) used=\(.usedPercent // "-")% resets=\(
        if (.resetsAt | type) == "number" then (.resetsAt | todate) else "-" end)"),
      (if .value.lease then "  lease held: \(.value.lease.held)" else empty end)' "$WORK/body"
  else
    echo "usage: unavailable"
  fi
  if holder=$(lease_holder status); then echo "lease holder: ${holder:-none}"; else echo "lease holder: unknown"; fi
}

# A guest holding the lease has the only refreshed Codex login: without a broker the slot loop would delete it.
# The service is stopped first, so no lease can be taken after the persisted one is read; a held lease restarts it.
stop_unleased() {
  local state holder
  [ "$(jq -r '.status // ""' <<< "$(instance)")" = Running ] || die "$CT is not running, so its Codex lease cannot be read; nothing changed"
  bx systemctl stop shipyard-broker
  # "absent", or "present" then the file: anything else, a failed read included, counts as held.
  state=$(bx sh -c 'f=/var/lib/shipyard-broker/lease.json; if [ -e "$f" ] || [ -L "$f" ]; then echo present; cat "$f"; else echo absent; fi') ||
    state=""
  [ "$state" != absent ] || return 0
  bx systemctl start shipyard-broker
  holder=$(sed 1d <<< "$state" | jq -r 'select(type == "object") | .holder | select(type == "string")' 2> /dev/null) || holder=""
  [[ $holder =~ ^fresh-[a-z0-9-]{1,80}$ ]] || die "the Codex lease is held or its file cannot be read; broker restarted, nothing changed"
  die "the Codex lease is held by $holder; broker restarted, nothing changed"
}

do_rollback() {
  local inst d
  case $(host_config) in
    partial) die "partial broker config in $CFG; fix it by hand" ;;
    all)
      stop_unleased
      d=$CFG/broker-disabled-$(date -u +%Y%m%dT%H%M%SZ)
      mkdir -- "$d"
      mv -- "$CFG/broker-url" "$CFG/broker-token" "$CFG/broker-admin.key" "$d/"
      echo "review-broker: broker config moved to $d" ;;
  esac
  inst=$(instance)
  [ -n "$inst" ] || return 0
  if [ "$(jq -r '.status' <<< "$inst")" = Running ]; then
    bx systemctl stop shipyard-broker
    incus stop "$CT" < /dev/null
  fi
  incus config set "$CT" boot.autostart=false < /dev/null
}

case "${1:-}" in
  install) do_install ;;
  configure-source) shift; configure_source "$@" ;;
  configure-claude) shift; configure_claude "$@" ;;
  disable-claude) shift; disable_claude "$@" ;;
  configure-build) shift; configure_build "$@" ;;
  disable-build) shift; disable_build "$@" ;;
  source-identity) shift; source_identity "$@" ;;
  bind) do_bind ;;
  status) do_status ;;
  rollback) do_rollback ;;
  *) echo "usage: review-broker.sh install|configure-source|configure-build|disable-build|configure-claude|disable-claude|source-identity|bind|status|rollback" >&2; exit 1 ;;
esac

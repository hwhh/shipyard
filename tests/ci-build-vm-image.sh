#!/usr/bin/env bash
# Exercise both image builders' shared pin and the candidate publication boundary without Incus in CI.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/bin" "$work/scripts" "$work/guest-bin"
export GUEST_BIN="$work/guest-bin"
export PATH="$work/bin:$PATH" STATE="$work/state"
cp "$root/scripts/ci-build-vm-image.sh" "$work/scripts/"
# Fixture downloads for the shared pins, and the fresh image script pinned to their hashes.
export FIX="$work/fixtures"
mkdir "$FIX"
for tool in runner uv node; do printf '%s-fixture' "$tool" > "$FIX/$tool"; done
hash() { shasum -a 256 "$FIX/$1" | cut -d' ' -f1; }
sed -e "s/^RUNNER_SHA=.*/RUNNER_SHA=$(hash runner)/" -e "s/^UV_SHA=.*/UV_SHA=$(hash uv)/" -e "s/^NODE_SHA=.*/NODE_SHA=$(hash node)/" \
  "$root/scripts/ci-fresh-image.sh" > "$work/scripts/ci-fresh-image.sh"
cat > "$work/bin/curl" <<'STUB'
#!/usr/bin/env bash
set -eu
[[ $1 = -fsSL && $2 = -o ]]
case $4 in
  https://github.com/actions/runner/releases/*) tool=runner ;;
  https://github.com/astral-sh/uv/releases/download/0.13.6/uv-x86_64-unknown-linux-gnu.tar.gz) tool=uv ;;
  https://nodejs.org/dist/v24.22.0/node-v24.22.0-linux-x64.tar.gz) tool=node ;;
  *) exit 2 ;;
esac
if [ "${BAD:-}" = "$tool" ]; then echo tampered > "$3"; else cp "$FIX/$tool" "$3"; fi
STUB
cat > "$work/bin/sha256sum" <<'STUB'
#!/bin/sh
exec shasum -a 256 "$@"
STUB
cat > "$work/bin/timeout" <<'STUB'
#!/bin/sh
shift
exec "$@"
STUB
cat > "$GUEST_BIN/id" <<'STUB'
#!/bin/sh
[ "$1" = ubuntu ] && [ "${FAIL:-}" = clone_login ]
STUB
cat > "$GUEST_BIN/sudo" <<'STUB'
#!/bin/sh
case "$*" in
  '-n -l -U runner')
    if [ "${FAIL:-}" = clone_sudo ]; then echo '    (root) /usr/bin/date'
    else echo "User runner is not allowed to run sudo on $(hostname)."; fi ;;
  '-n true') exit 1 ;;
  *) exit 2 ;;
esac
STUB
cat > "$GUEST_BIN/runuser" <<'STUB'
#!/bin/sh
shift 3
exec "$@"
STUB
chmod +x "$GUEST_BIN/"*
cat > "$work/bin/incus" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
fp=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
case "$1 $2" in
  'remote get-default') echo local ;;
  'project get-current') echo default ;;
  'network get') echo "${FAKE_BUILD-192.0.2.1/24}" ;;
  'init '*)
    [[ $* = *'limits.cpu=2 '* && $* = *'limits.memory=2GiB '* ]]
    if [ "${FAIL:-}" = collision ]; then
      echo "$3" > "$STATE/foreign"
      echo other-owner > "$STATE/$3"
      exit 1
    fi
    if [[ $2 = images:* || $2 = 17ede1f1c38e8d4fb7a091f6fd63bdf7ee944e3b32df67d55585c051d6492253 ]]; then
      if [ "${LOCAL_BASE:-}" = 1 ]; then
        [[ $2 = 17ede1f1c38e8d4fb7a091f6fd63bdf7ee944e3b32df67d55585c051d6492253 ]]
      else
        [[ $2 = images:17ede1f1c38e8d4fb7a091f6fd63bdf7ee944e3b32df67d55585c051d6492253 ]]
      fi
      [[ $* = *'--vm --no-profiles'* && $* = *'cloud-init.user-data=#cloud-config'* && $* = *'  - default'* && $* != *'usermod -aG docker runner'* ]]
      echo "$3" > "$STATE/build"
    else
      [[ $2 = "$fp" && -f "$STATE/image" && $* != *cloud-init.user-data* ]]
      echo "$3" > "$STATE/check"
    fi
    touch "$STATE/$3" ;;
  'config device') [[ $* = *'network=ci-build0 '* && $* = *security.port_isolation=true* ]] ;;
  'exec '*)
    case "$*" in
      *'/etc/passwd')
        if [ "${FAIL:-}" = wrong_owner ]; then echo 'another 1000 1001 /home/another'
        elif [[ $2 = *-check ]]; then echo 'runner 1000 1001 /home/runner'
        else echo 'ubuntu 1000 1001 /home/ubuntu'; fi ;;
      *'-- id -g ubuntu') echo 1001 ;;
      *'/etc/group')
        if [ "${FAIL:-}" = wrong_group ]; then echo 'other:'
        elif [[ $2 = *-check ]]; then echo 'runner:'
        else echo 'ubuntu:'; fi ;;
      *'if id ubuntu '*) PATH="$GUEST_BIN:$PATH" bash -ec "$6" ;;
      *'userdel --remove ubuntu'*)
        [[ $6 = *'datasource_list: [ NoCloud, None ]'* && $6 = *'systemctl mask apt-daily.service apt-daily-upgrade.service unattended-upgrades.service'* ]]
        touch "$STATE/fastboot" ;;
      *'shipyard-cache.gradle'*)
        [[ $6 = *'http://192.0.2.1:5000'* && $6 = *'http://192.0.2.1:8888/healthz'* && $6 = *'GRYPE_DB_UPDATE_URL'* ]]
        touch "$STATE/cache" ;;
      *'-- cat /etc/machine-id')
        if [[ $2 = *-check && ${FAIL:-} != identity ]]; then printf '%032d\n' 2; else printf '%032d\n' 1; fi ;;
      *'Runner.Listener --version') sed -n 's/^RUNNER_VERSION=//p' "$SCRIPT_DIR/ci-fresh-image.sh" ;;
      *'/usr/local/bin/shipyard-jit-run') exit 64 ;;
      *'-- /tmp/shipyard-toolchains install') touch "$STATE/toolchains" ;;
      *'-- /tmp/shipyard-toolchains smoke')
        [ -f "$STATE/toolchains" ] && [ "${FAIL:-}" != toolchain_smoke ] || exit 1
        touch "$STATE/toolchains-smoked" ;;
      *'bash -se')
        check=$(cat)
        [[ $* = *'runuser -u runner'* && $check = *'docker buildx build'* && $check = *'google-chrome --headless'* && $check != *--no-sandbox* ]]
        [ "${FAIL:-}" != qualification ] ;;
    esac ;;
  'publish '*)
    [ -f "$STATE/toolchains-smoked" ] || { echo "published before the toolchain smoke" >&2; exit 1; }
    [[ -f "$STATE/$2" && $* != *--alias* && $* != *--public* && $* = *"shipyard.build=$2"* ]]
    touch "$STATE/image"; echo "Instance published with fingerprint: $fp" ;;
  'query /1.0/images/17ede1f1c38e8d4fb7a091f6fd63bdf7ee944e3b32df67d55585c051d6492253')
    [ "${LOCAL_BASE:-}" = 1 ] ;;
  'query /1.0/images/'*) jq -n --arg b "$(cat "$STATE/build")" '{public:false, aliases:[], properties:{"shipyard.build":$b}}' ;;
  'image delete') [ "$3" = "$fp" ]; rm "$STATE/image" ;;
  'delete '*) name=${*: -1}; rm "$STATE/$name" ;;
  'file push')
    shift 2; [ "$1" != --mode ] || shift 2
    mkdir -p "$STATE/pushed"; cp "$1" "$STATE/pushed/${2##*/}" ;;
  'start '*|'wait '*|'stop '*) ;;
  *) echo "unexpected incus operation: $*" >&2; exit 1 ;;
esac
STUB
chmod +x "$work/bin/"*
export SCRIPT_DIR="$work/scripts"
bake() { bash "$SCRIPT_DIR/ci-build-vm-image.sh" build > "$work/result" 2>&1; }
mkdir "$STATE"
bake || { cat "$work/result"; exit 1; }
grep -q '^Qualified VM image a\{64\}' "$work/result"
[[ -f "$STATE/image" && -f "$STATE/fastboot" && -f "$STATE/cache" && ! -e "$STATE/$(cat "$STATE/build")" && ! -e "$STATE/$(cat "$STATE/check")" ]]
# The VM gets the fresh image's SHA-256-verified uv and Node and its toolchain script, smoke-checked before publish.
cmp "$FIX/uv" "$STATE/pushed/uv.tgz"
cmp "$FIX/node" "$STATE/pushed/node.tgz"
[ "$(sed -n 3p "$STATE/pushed/shipyard-toolchains")" = "UV_VERSION=0.13.6 NODE_VERSION=24.22.0 PNPM_VERSION=12.8.2 PYTHON_VERSION=3.15.2" ]
# shellcheck disable=SC2016 # the guest script's own variable
grep -qxF 'node=$runner_home/actions-runner/_work/_tool/node/$NODE_VERSION/x64' "$STATE/pushed/shipyard-toolchains"
grep -qF 'exec unshare --net runuser -u runner' "$STATE/pushed/shipyard-toolchains"
rm -rf "$STATE"; mkdir "$STATE"
LOCAL_BASE=1 bake || { cat "$work/result"; exit 1; }
grep -q '^Qualified VM image a\{64\}' "$work/result"
[[ -f "$STATE/image" && -f "$STATE/fastboot" && -f "$STATE/cache" && ! -e "$STATE/$(cat "$STATE/build")" && ! -e "$STATE/$(cat "$STATE/check")" ]]
for bad in identity qualification wrong_owner wrong_group clone_login clone_sudo collision toolchain_smoke; do
  rm -rf "$STATE"; mkdir "$STATE"
  if FAIL=$bad bake; then echo "accepted $bad" >&2; exit 1; fi
  [ "$bad" != toolchain_smoke ] || grep -q 'toolchain smoke check failed' "$work/result"
  [ ! -e "$STATE/image" ]
  if [ "$bad" = collision ]; then
    [ "$(cat "$STATE/$(cat "$STATE/foreign")")" = other-owner ]
  else
    [ -z "$(find "$STATE" -name 'shipyard-vm-image-*' -print)" ]
  fi
done
# A corrupt download stops the bake before any builder starts, so no image can be published.
for tool in runner uv node; do
  rm -rf "$STATE"; mkdir "$STATE"
  if BAD=$tool bake; then echo "accepted corrupt $tool" >&2; exit 1; fi
  grep -q 'SHA-256 mismatch' "$work/result"
  [ ! -e "$STATE/build" ]
  [ ! -e "$STATE/image" ]
done
for bad in '' none 192.0.256.1/24 192.0.2.1; do
  if FAKE_BUILD=$bad bake; then echo "ran with ci-build0 address '$bad'" >&2; exit 1; fi
  grep -q 'ci-build0 has no usable IPv4 address' "$work/result"
  [ ! -e "$STATE/build" ] && [ ! -e "$STATE/image" ]
done
echo 'VM candidate accepted clean clone and rejected corrupt runner, uv or Node, a failed toolchain smoke, reused identity, failed qualification and name collision'

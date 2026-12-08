#!/usr/bin/env bash
# setup-ci-cache.sh reads both bridge addresses from Incus and refuses a missing or malformed one before it changes anything.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf -- "$T"' EXIT
mkdir "$T/bin"
cat > "$T/bin/incus" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
case "$*" in
  "remote get-default") echo local ;;
  "project get-current") echo default ;;
  "network get ci-build0 ipv4.address") echo "${FAKE_BUILD-192.0.2.1/24}" ;;
  "network get ci-fresh0 ipv4.address") echo "${FAKE_FRESH-198.51.100.1/24}" ;;
  "info ci-cache") exit "${FAKE_CACHE_EXISTS-0}" ;;
  "delete --force ci-cache") ;;
  *) exit 90 ;;
esac
SH
chmod +x "$T/bin/incus"
export CALLS="$T/calls" PATH="$T/bin:$PATH"
fail() { echo "setup-ci-cache: $*" >&2; cat "$T/out" >&2; exit 1; }
run() { : > "$CALLS"; rc=0; env "$@" bash "$ROOT/scripts/setup-ci-cache.sh" > "$T/out" 2>&1 || rc=$?; }
refused() { # message, env...: exit 1, the message, and nothing deleted or created
  local msg=$1; shift
  run "$@"
  [ "$rc" = 1 ] && grep -q -- "$msg" "$T/out" || fail "not refused: $msg ($*)"
  ! grep -qE '^(delete|init|config device|start)' "$CALLS" || fail "changed Incus before refusing: $msg ($*)"
}
refused 'ci-build0 has no usable IPv4 address' FAKE_BUILD=
refused 'ci-build0 has no usable IPv4 address' FAKE_BUILD=192.0.256.1/24
refused 'ci-fresh0 has no usable IPv4 address' FAKE_FRESH=none
refused 'ci-fresh0 has no usable IPv4 address' FAKE_FRESH=198.51.100.1
run FAKE_BUILD=192.0.2.1/24
grep -qx 'info ci-cache' "$CALLS" || fail "valid bridges did not get past validation"
grep -qx 'delete --force ci-cache' "$CALLS" && grep -q '^init ' "$CALLS" || fail "valid bridges did not reach delete and init"
echo "setup-ci-cache: refuses a missing or malformed bridge address before changing Incus"

#!/usr/bin/env bash
# The shipyard-fresh Incus image for the fresh review lane on the CI box. Run as sysmgr (incus-admin), no sudo.
#   ci-fresh-image.sh build | rollback | status
set -euo pipefail

IMAGE=images:ubuntu/24.04
ALIAS=shipyard-fresh
PREV=shipyard-fresh-prev
NEXT=shipyard-fresh-next
# Not under XDG_*: ssh logins and cron/sudo/systemd runs set them differently and would not exclude each other.
LOCK=$HOME/.cache/shipyard-fresh-image.lock
RUNNER_VERSION=2.338.2
RUNNER_SHA=baebf204307bac6193480852732f0aba2ae97b6c5597c244f4d5558390147c40
RUNNER_URL=https://github.com/actions/runner/releases/download/v$RUNNER_VERSION/actions-runner-linux-x64-$RUNNER_VERSION.tar.gz
CODEX_VERSION=0.166.0
CODEX_SHA=a0bf572d2f93f056c6712a6da348e96078dc84f3885fd7be67807ef389cb3978
CODEX_URL=https://github.com/openai/codex/releases/download/rust-v$CODEX_VERSION/codex-x86_64-unknown-linux-musl.tar.gz
# Match claude-code-action's src/entrypoints/run.ts and action.yml when its review pin changes.
CLAUDE_ACTION_REV=1d6de8cb0c237e7c15e9e1bdf973826ebae490cc
CLAUDE_ACTION_SHA=053f32cc4a355f09a4df8237bb5d0a707843ce4a513d9f2b1364ffbf05c81617
CLAUDE_ACTION_URL=https://codeload.github.com/anthropics/claude-code-action/tar.gz/$CLAUDE_ACTION_REV
CLAUDE_VERSION=2.1.296
CLAUDE_SHA=24972e3bc859fab2b46ed4c1e51f7d6130f06d3bd550811a114640de3370d0de
BUN_VERSION=1.3.14
BUN_SHA=951ee2aee855f08595aeec6225226a298d3fea83a3dcd6465c09cbccdf7e848f
BUN_URL=https://github.com/oven-sh/bun/releases/download/bun-v$BUN_VERSION/bun-linux-x64.zip
CHROME_VERSION=158.0.8127.88
CHROME_SHA=a656b2db00a8cb7f13a1d754f6aad91f84014906452c6dfb7f3ead93035da03b
CHROME_URL=https://dl.google.com/linux/chrome/deb/pool/main/g/google-chrome-stable/google-chrome-stable_${CHROME_VERSION}-1_amd64.deb
UV_VERSION=0.13.6
UV_SHA=f29c3e94ffabd7e6f3ba521dba169a9b7ec12100bf3257087f0f24f6123f3645
UV_URL=https://github.com/astral-sh/uv/releases/download/$UV_VERSION/uv-x86_64-unknown-linux-gnu.tar.gz
# SHA-256 from https://nodejs.org/dist/v24.22.0/SHASUMS256.txt.
NODE_VERSION=24.22.0
NODE_SHA=28ea0a438de9a13bd7891fd758eee6c7819ee8af5442dfd8d45bd65e56d4228c
NODE_URL=https://nodejs.org/dist/v$NODE_VERSION/node-v$NODE_VERSION-linux-x64.tar.gz
PNPM_VERSION=12.8.2
PYTHON_VERSION=3.15.2
SEMGREP_VERSION=1.173.0
SEMGREP_EXCLUDE_NEWER=2026-08-14T00:00:00Z
RUBY_VERSION=3.2.3
# Not fresh-*: the slot loop deletes every fresh-* guest, and the pid keeps concurrent builds apart.
BUILDER=shipyard-image-build-$$

die() { echo "ci-fresh-image: $*" >&2; exit 1; }
RUNNER_HOME=/home/runner
bx() { incus exec "$BUILDER" -- "$@" < /dev/null; }
bu() { incus exec "$BUILDER" --user 1000 --group 1000 --cwd /home/runner --env HOME=/home/runner -- "$@" < /dev/null; }

# One build or rollback at a time: both retarget the live aliases.
lock() {
  mkdir -p -- "$(dirname "$LOCK")"
  exec 9> "$LOCK"
  flock -n 9 || die "another build or rollback is running"
}

# Fingerprint alias $1 points at; empty if it does not exist. A failed query dies, never reads as "missing":
# callers assign $(target ...) to a variable, since a failing substitution inside [ ] does not stop set -e.
target() {
  local out
  out=$(incus query "/1.0/images/aliases?recursion=1" < /dev/null) || die "cannot list image aliases"
  jq -r --arg n "$1" '.[] | select(.name == $n) | .target' <<< "$out"
}

# Point alias $1 at image $2 in place, so a live alias is never undefined; create it only if missing.
# Callers use it after ||, where set -e is off, so every step returns explicitly.
point() {
  local body existing
  existing=$(target "$1") || return 1
  if [ -n "$existing" ]; then
    body=$(jq -nc --arg t "$2" '{target:$t,description:""}')
    incus query -X PUT "/1.0/images/aliases/$1" --data "$body" < /dev/null || return 1
  else
    body=$(jq -nc --arg n "$1" --arg t "$2" '{name:$n,target:$t,description:""}')
    incus query -X POST /1.0/images/aliases --data "$body" < /dev/null || return 1
  fi
}

# An interrupted build leaves $NEXT behind; its image goes too unless a live alias still uses it.
drop_stale_next() {
  local fp cur prev
  fp=$(target "$NEXT")
  [ -n "$fp" ] || return 0
  cur=$(target "$ALIAS")
  prev=$(target "$PREV")
  incus image alias delete "$NEXT"
  if [ "$fp" != "$cur" ] && [ "$fp" != "$prev" ]; then incus image delete "$fp"; fi
}

# Install downloads only if their SHA-256 matches the pin.
fetch() {  # url sha file
  curl -fsSL -o "$3" "$1" || die "download failed: $1"
  [ "$(sha256sum "$3" | cut -d' ' -f1)" = "$2" ] || die "SHA-256 mismatch for $1"
}

# Stage the same verified release and stdin-only JIT launcher for both image builders.
runner_files() {
  mkdir -m 0700 -- "$1"
  fetch "$RUNNER_URL" "$RUNNER_SHA" "$1/runner.tgz"
  printf '%s\n' "$RUNNER_VERSION" > "$1/version"
  cat > "$1/shipyard-jit-run" <<'SH'
#!/bin/bash
IFS= read -r cfg || true
[ -n "$cfg" ] || { echo "shipyard-jit-run: no JIT config on stdin" >&2; exit 64; }
export ACTIONS_RUNNER_INPUT_JITCONFIG=$cfg
exec "$HOME/actions-runner/run.sh"
SH
}

# Stage verified uv and Node and the guest script both image builders run to install and check them.
toolchain_files() {
  mkdir -m 0700 -- "$1"
  fetch "$UV_URL" "$UV_SHA" "$1/uv.tgz"
  fetch "$NODE_URL" "$NODE_SHA" "$1/node.tgz"
  {
    printf '#!/bin/bash\nset -euo pipefail\nUV_VERSION=%s NODE_VERSION=%s PNPM_VERSION=%s PYTHON_VERSION=%s\n' \
      "$UV_VERSION" "$NODE_VERSION" "$PNPM_VERSION" "$PYTHON_VERSION"
    cat <<'SH'
# install: as root, from /tmp/uv.tgz and /tmp/node.tgz. smoke: as root, drops the network and checks as the runner.
# Node goes where actions/setup-node's tool-cache lookup finds it: the runner's default RUNNER_TOOL_CACHE is
# <runner>/_work/_tool for the JIT work folder _work, and a version counts only beside its .complete marker.
runner_home=/home/runner
node=$runner_home/actions-runner/_work/_tool/node/$NODE_VERSION/x64
as_runner() { runuser -u runner -- env HOME=$runner_home PATH="$node/bin:$PATH" "$@"; }
want() { [ "$2" = "$3" ] || { echo "shipyard-toolchains: $1 is '$2', want '$3'" >&2; exit 1; }; }
cd "$runner_home"
case ${1:-} in
  install)
    tar -xzf /tmp/uv.tgz -C /tmp
    install -m 0755 /tmp/uv-x86_64-unknown-linux-gnu/uv /usr/local/bin/uv
    mkdir -p "$node"
    tar -xzf /tmp/node.tgz -C "$node" --strip-components=1 --no-same-owner
    : > "$node.complete"
    chown -R runner:runner "$runner_home/actions-runner/_work"
    rm -rf /tmp/uv.tgz /tmp/uv-x86_64-unknown-linux-gnu /tmp/node.tgz
    # Corepack checks pnpm's signature; uv checks Python against the hashes built into the pinned uv.
    # uv's default managed-Python directory for the job user is where a job's uv python find looks.
    as_runner corepack install -g "pnpm@$PNPM_VERSION"
    # That caches only pnpm's JS wrapper: its first run fetches the native binary (signature-checked by get-pnpm)
    # to pnpm-native beside it in corepack's cache, so run it once online.
    w=$(mktemp -d); chown runner "$w"
    printf '{"packageManager":"pnpm@%s"}\n' "$PNPM_VERSION" > "$w/package.json"
    out=$(cd "$w" && as_runner corepack pnpm --version); want pnpm "$out" "$PNPM_VERSION"
    rm -rf -- "$w"
    as_runner uv python install --no-config "$PYTHON_VERSION"
    rm -rf "$runner_home/.cache/uv" ;;
  smoke) exec unshare --net runuser -u runner -- env HOME=/home/runner "$0" offline ;;
  offline)
    d=$(mktemp -d)
    trap 'rm -rf -- "$d"' EXIT
    cd "$d"
    if curl -fsS --max-time 5 -o /dev/null https://nodejs.org/; then echo "shipyard-toolchains: upstream reachable" >&2; exit 1; fi
    v=$(uv --version); want uv "${v%% (*}" "uv $UV_VERSION"
    py=$(uv python find "$PYTHON_VERSION")
    case $py in "$runner_home"/.local/share/uv/python/cpython-"$PYTHON_VERSION"-*) ;; *) want "Python path" "$py" "uv-managed cpython-$PYTHON_VERSION" ;; esac
    # Assign first: set -e makes a failing version command fatal, which `want "$(cmd)"` would hide.
    out=$("$py" --version); want Python "$out" "Python $PYTHON_VERSION"
    [ -e "$node.complete" ] || want "Node tool-cache marker" missing "$node.complete"
    out=$("$node/bin/node" --version); want Node "$out" "v$NODE_VERSION"
    printf '{"packageManager":"pnpm@%s"}\n' "$PNPM_VERSION" > package.json
    out=$(PATH="$node/bin:$PATH" corepack pnpm --version); want pnpm "$out" "$PNPM_VERSION" ;;
  *) echo "usage: shipyard-toolchains install|smoke" >&2; exit 64 ;;
esac
SH
  } > "$1/shipyard-toolchains"
}

smoke() {  # description, then the check as arguments
  local what=$1; shift
  "$@" || die "smoke check failed: $what"
}

# --no-sandbox: the host sets kernel.apparmor_restrict_unprivileged_userns=1, which denies the user namespaces Chrome's
# sandbox needs inside these unprivileged containers. The container is the isolation, so jobs pass --no-sandbox too.
chrome_headless_works() {
  local dom
  dom=$(bu google-chrome --headless=new --no-sandbox --disable-gpu --no-first-run --dump-dom 'data:text/html,<p>chrome-ok</p>') || return 1
  [[ $dom == *chrome-ok* ]]
}

jit_run_refuses_empty_stdin() {
  local rc=0
  bu /usr/local/bin/shipyard-jit-run || rc=$?
  [ "$rc" -eq 64 ]
}

build() {
  lock
  drop_stale_next
  tmp=$(mktemp -d)  # global: the EXIT trap runs after this function returns
  trap 'incus delete --force "$BUILDER" >/dev/null 2>&1 || true; rm -rf -- "$tmp"' EXIT

  runner_files "$tmp/runner"
  fetch "$CODEX_URL" "$CODEX_SHA" "$tmp/codex.tgz"
  fetch "$CLAUDE_ACTION_URL" "$CLAUDE_ACTION_SHA" "$tmp/claude-action.tgz"
  fetch "$BUN_URL" "$BUN_SHA" "$tmp/bun.zip"
  fetch "$CHROME_URL" "$CHROME_SHA" "$tmp/chrome.deb"
  toolchain_files "$tmp/toolchains"

  incus launch "$IMAGE" "$BUILDER" -s ci -n ci-fresh0 < /dev/null
  for _ in $(seq 30); do bx getent hosts archive.ubuntu.com >/dev/null 2>&1 && break; sleep 2; done
  bx apt-get update
  bx env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ca-certificates curl git jq ruby gh sudo unzip zip python3-venv
  # Passwordless sudo gives hosted-image parity; isolation rests on the container, not on the user.
  bx sh -c 'if id ubuntu >/dev/null 2>&1; then userdel -r ubuntu; fi; useradd -m -u 1000 -s /bin/bash runner'
  bx sh -c 'echo "runner ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/runner && chmod 440 /etc/sudoers.d/runner'

  incus file push "$tmp/runner/runner.tgz" "$BUILDER/tmp/runner.tgz"
  bx sh -c 'mkdir -p "$1/actions-runner" && tar -xzf /tmp/runner.tgz -C "$1/actions-runner" &&
    chown -R runner:runner "$1" && rm /tmp/runner.tgz' _ "$RUNNER_HOME"
  bx "$RUNNER_HOME/actions-runner/bin/installdependencies.sh"
  incus file push "$tmp/codex.tgz" "$BUILDER/tmp/codex.tgz"
  bx sh -c 'tar -xzf /tmp/codex.tgz -C /tmp && install -m 0755 /tmp/codex-x86_64-unknown-linux-musl /usr/local/bin/codex &&
    rm -f /tmp/codex.tgz /tmp/codex-x86_64-unknown-linux-musl'
  incus file push "$tmp/bun.zip" "$BUILDER/tmp/bun.zip"
  bx sh -c 'unzip -p /tmp/bun.zip bun-linux-x64/bun > /usr/local/bin/bun && chmod 0755 /usr/local/bin/bun && rm /tmp/bun.zip'
  incus file push "$tmp/chrome.deb" "$BUILDER/tmp/chrome.deb"
  bx env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends /tmp/chrome.deb
  bx rm -f /tmp/chrome.deb
  incus file push --mode 0644 "$tmp/claude-action.tgz" "$BUILDER/tmp/claude-action.tgz"
  # Install as the job user so Bun can reuse its cache in every new action directory.
  bu sh -ec 'mkdir claude-action
    cd claude-action
    tar -xzf /tmp/claude-action.tgz --strip-components=1
    /usr/local/bin/bun install --production --frozen-lockfile
    test -x node_modules/@anthropic-ai/claude-agent-sdk-linux-x64-musl/claude'
  # The SDK already downloaded the standalone release. A root-owned hard link would
  # prevent the runner from linking the cached file into future installs.
  bx cp --reflink=auto "$RUNNER_HOME/claude-action/node_modules/@anthropic-ai/claude-agent-sdk-linux-x64/claude" /usr/local/bin/claude
  bx chmod 0755 /usr/local/bin/claude
  smoke "Claude SHA-256" test "$(bx sha256sum /usr/local/bin/claude)" = "$CLAUDE_SHA  /usr/local/bin/claude"
  bx rm -rf "$RUNNER_HOME/claude-action" /tmp/claude-action.tgz
  incus file push "$tmp/toolchains/uv.tgz" "$BUILDER/tmp/uv.tgz"
  incus file push "$tmp/toolchains/node.tgz" "$BUILDER/tmp/node.tgz"
  incus file push --mode 0755 "$tmp/toolchains/shipyard-toolchains" "$BUILDER/tmp/shipyard-toolchains"
  bx /tmp/shipyard-toolchains install
  bx env UV_CACHE_DIR=/tmp/uv-cache UV_TOOL_DIR=/opt/shipyard-semgrep/tools \
    UV_PYTHON_INSTALL_DIR=/opt/shipyard-semgrep/python UV_TOOL_BIN_DIR=/usr/local/bin \
    UV_MANAGED_PYTHON=true /usr/local/bin/uv tool install --no-config \
    --exclude-newer "$SEMGREP_EXCLUDE_NEWER" --python 3.13 "semgrep==$SEMGREP_VERSION"
  bx chmod -R a+rX /opt/shipyard-semgrep
  bx rm -rf /tmp/uv-cache
  incus file push --mode 0755 "$tmp/runner/shipyard-jit-run" "$BUILDER/usr/local/bin/shipyard-jit-run"

  smoke "Python virtual environment" bu python3 -m venv /tmp/shipyard-venv
  smoke "pip in the virtual environment" bu /tmp/shipyard-venv/bin/python -m pip --version
  bu rm -r /tmp/shipyard-venv
  smoke "ruby $RUBY_VERSION" test "$(bx ruby -e 'print RUBY_VERSION')" = "$RUBY_VERSION"
  smoke "runner $RUNNER_VERSION" test "$(bu actions-runner/bin/Runner.Listener --version)" = "$RUNNER_VERSION"
  smoke "codex path" test "$(bu env PATH=/usr/local/bin:/usr/bin:/bin sh -c 'command -v codex')" = /usr/local/bin/codex
  smoke "codex $CODEX_VERSION" test "$(bu /usr/local/bin/codex --version)" = "codex-cli $CODEX_VERSION"
  smoke "claude $CLAUDE_VERSION" test "$(bu /usr/local/bin/claude --version)" = "$CLAUDE_VERSION (Claude Code)"
  smoke "bun $BUN_VERSION" test "$(bu /usr/local/bin/bun --version)" = "$BUN_VERSION"
  # google-chrome --version ends with a space.
  smoke "chrome $CHROME_VERSION" test "$(bu google-chrome --version | sed 's/ *$//')" = "Google Chrome $CHROME_VERSION"
  smoke "chrome headless" chrome_headless_works
  smoke "toolchains offline" bx /tmp/shipyard-toolchains smoke
  bx rm /tmp/shipyard-toolchains
  smoke "semgrep $SEMGREP_VERSION" test "$(bu /usr/local/bin/semgrep --version)" = "$SEMGREP_VERSION"
  smoke "no docker" bx sh -c '! command -v docker'
  # Existing workflow pins still use setup-bun's zip extraction.
  # shellcheck disable=SC2016 # the quoted script runs in the guest
  smoke "setup-bun zip extraction" bu sh -c 'cd "$(mktemp -d)" && echo ok > f && zip -q b.zip f && unzip -o -q b.zip -d out && test -f out/f'
  smoke "shipyard-jit-run refuses empty stdin" jit_run_refuses_empty_stdin
  bx apt-get clean
  bx sh -c ': > /etc/machine-id'
  smoke "empty /etc/machine-id" bx sh -c 'test ! -s /etc/machine-id'
  incus stop "$BUILDER"

  incus publish "$BUILDER" --alias "$NEXT" "runner=$RUNNER_VERSION" "codex=$CODEX_VERSION" \
    "claude=$CLAUDE_VERSION" "bun=$BUN_VERSION" "chrome=$CHROME_VERSION" "ruby=$RUBY_VERSION" \
    "uv=$UV_VERSION" "semgrep=$SEMGREP_VERSION" "node=$NODE_VERSION" "pnpm=$PNPM_VERSION" "python=$PYTHON_VERSION" ||
    die "publish failed"
  local new cur old
  new=$(target "$NEXT")
  [ -n "$new" ] || die "published image has no $NEXT alias"
  cur=$(target "$ALIAS")
  old=$(target "$PREV")
  if [ -n "$cur" ]; then point "$PREV" "$cur" || die "could not retarget $PREV"; fi
  point "$ALIAS" "$new" || die "could not retarget $ALIAS"
  incus image alias delete "$NEXT"
  if [ -n "$cur" ] && [ -n "$old" ] && [ "$old" != "$new" ] && [ "$old" != "$cur" ]; then incus image delete "$old"; fi
}

rollback() {
  lock
  local cur prev
  cur=$(target "$ALIAS")
  prev=$(target "$PREV")
  [ -n "$prev" ] || die "no $PREV to roll back to"
  [ -n "$cur" ] || die "no $ALIAS to swap with $PREV"
  point "$PREV" "$cur" || die "could not retarget $PREV"
  point "$ALIAS" "$prev" || die "could not retarget $ALIAS"
}

status() {
  local a fp
  for a in "$ALIAS" "$PREV"; do
    fp=$(target "$a")
    if [ -z "$fp" ]; then
      echo "$a: missing"
      continue
    fi
    incus query "/1.0/images/$fp" | jq -r --arg a "$a" \
      '"\($a): \(.fingerprint[0:12]) runner=\(.properties.runner) codex=\(.properties.codex) claude=\(.properties.claude) bun=\(.properties.bun) chrome=\(.properties.chrome) ruby=\(.properties.ruby) uv=\(.properties.uv) semgrep=\(.properties.semgrep) node=\(.properties.node) pnpm=\(.properties.pnpm) python=\(.properties.python)"'
  done
}

case "${1:-}" in
  runner-files) [ "$#" = 2 ] || die "usage: runner-files NEW_DIRECTORY"; runner_files "$2" ;;
  toolchain-files) [ "$#" = 2 ] || die "usage: toolchain-files NEW_DIRECTORY"; toolchain_files "$2" ;;
  build) build ;;
  rollback) rollback ;;
  status) status ;;
  *) echo "usage: ci-fresh-image.sh {build|rollback|status} or runner-files|toolchain-files NEW_DIRECTORY" >&2; exit 1 ;;
esac

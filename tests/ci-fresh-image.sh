#!/usr/bin/env bash
# Run ci-fresh-image.sh against fake incus, curl, sha256sum and flock (the process boundaries).
# The fake incus keeps aliases (name -> fingerprint) and images as state, implements only the calls the
# script makes (anything else exits 2 and fails the test) and flags any moment shipyard-fresh is undefined.
set -euo pipefail
RH=/home/runner
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf -- "$T"' EXIT
export STATE="$T/state" CALLS="$T/calls" FIX="$T/fixtures" LOCKED="$T/locked" HOME="$T/h"
unset XDG_RUNTIME_DIR XDG_CACHE_HOME
mkdir -p "$T/bin" "$FIX" "$T/script"
export PATH="$T/bin:$PATH"

# Fixture downloads, and a copy of the script pinned to their hashes so its real comparison runs.
for tool in runner codex claude-action bun chrome uv node; do echo "$tool-fixture" > "$FIX/$tool"; done
hash() { shasum -a 256 "$1" | cut -d' ' -f1; }
SCRIPT="$T/script/ci-fresh-image.sh"
sed -e "s/^RUNNER_SHA=.*/RUNNER_SHA=$(hash "$FIX/runner")/" -e "s/^CODEX_SHA=.*/CODEX_SHA=$(hash "$FIX/codex")/" \
  -e "s/^CLAUDE_ACTION_SHA=.*/CLAUDE_ACTION_SHA=$(hash "$FIX/claude-action")/" -e "s/^BUN_SHA=.*/BUN_SHA=$(hash "$FIX/bun")/" \
  -e "s/^CHROME_SHA=.*/CHROME_SHA=$(hash "$FIX/chrome")/" -e "s/^UV_SHA=.*/UV_SHA=$(hash "$FIX/uv")/" \
  -e "s/^NODE_SHA=.*/NODE_SHA=$(hash "$FIX/node")/" \
  "$ROOT/scripts/ci-fresh-image.sh" > "$SCRIPT"
RUNNER_VERSION=$(sed -n 's/^RUNNER_VERSION=//p' "$SCRIPT"); CODEX_VERSION=$(sed -n 's/^CODEX_VERSION=//p' "$SCRIPT")
CHROME_VERSION=$(sed -n 's/^CHROME_VERSION=//p' "$SCRIPT")
UV_VERSION=$(sed -n 's/^UV_VERSION=//p' "$SCRIPT"); SEMGREP_VERSION=$(sed -n 's/^SEMGREP_VERSION=//p' "$SCRIPT")
NODE_VERSION=$(sed -n 's/^NODE_VERSION=//p' "$SCRIPT")
export RUNNER_VERSION CODEX_VERSION CHROME_VERSION UV_VERSION SEMGREP_VERSION NODE_VERSION
CLAUDE_SHA=$(sed -n 's/^CLAUDE_SHA=//p' "$SCRIPT")
export CLAUDE_SHA
# The versions the pinned claude-code-action would otherwise install.
export CLAUDE_VERSION=2.1.296 BUN_VERSION=1.3.14

cat > "$T/bin/curl" <<'SH'
#!/usr/bin/env bash
echo "curl $*" >> "$CALLS"
while [ "$1" != -o ]; do shift; done
case "$3" in
  *actions-runner*) tool=runner ;;
  *codex-x86_64-unknown-linux-musl.tar.gz) tool=codex ;;
  https://codeload.github.com/anthropics/claude-code-action/tar.gz/*) tool=claude-action ;;
  */bun-v"$BUN_VERSION"/bun-linux-x64.zip) tool=bun ;;
  https://dl.google.com/linux/chrome/deb/pool/main/g/google-chrome-stable/google-chrome-stable_"$CHROME_VERSION"-1_amd64.deb) tool=chrome ;;
  https://github.com/astral-sh/uv/releases/download/"$UV_VERSION"/uv-x86_64-unknown-linux-gnu.tar.gz) tool=uv ;;
  https://nodejs.org/dist/v"$NODE_VERSION"/node-v"$NODE_VERSION"-linux-x64.tar.gz) tool=node ;;
  *) exit 2 ;;
esac
if [ "${FAKE_BAD:-}" = "$tool" ]; then echo tampered > "$2"; else cp "$FIX/$tool" "$2"; fi
SH
cat > "$T/bin/sha256sum" <<'SH'
#!/usr/bin/env bash
exec shasum -a 256 "$@"
SH
cat > "$T/bin/flock" <<'SH'
#!/usr/bin/env bash
# Fd 9 must be the lock file under $HOME/.cache, else the script locked a path other runs would not share.
# (Compared by inode: -ef also checks the device, which differs for /dev/fd on macOS.)
[ "$(ls -Li /dev/fd/9 | awk '{print $1}')" = "$(ls -i "$HOME/.cache/shipyard-fresh-image.lock" | awk '{print $1}')" ] || exit 1
[ ! -e "$LOCKED" ]
SH
cat > "$T/bin/incus" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
a="$*"
echo "incus $a" >> "$CALLS"
A=$STATE/aliases I=$STATE/images
# shipyard-fresh, once it existed, must always exist and point at a real image.
live() {
  [ ! -e "$A/shipyard-fresh" ] || touch "$STATE/existed"
  [ ! -e "$STATE/existed" ] || { [ -e "$A/shipyard-fresh" ] && [ -e "$I/$(cat "$A/shipyard-fresh")" ]; } ||
    echo "shipyard-fresh undefined or dangling after: $a" >> "$STATE/violations"
}
trap live EXIT
unknown() { echo "$a" >> "$STATE/unknown"; echo "fake incus: unexpected $a" >&2; exit 2; }
body_field() { jq -r ".$1" <<< "$2"; }
case "$1 ${2:-} ${3:-}" in
  "exec "*)
    if [ -n "${FAKE_MISSING_CLIENT:-}" ] && [[ "$a" == *"-- /usr/local/bin/$FAKE_MISSING_CLIENT --version" ]]; then exit 127; fi
    case "$a" in
      *"-- /tmp/shipyard-venv/bin/python -m pip --version") [ -z "${FAKE_NO_VENV_PIP:-}" ] ;;
      *"ruby -e"*) echo "${FAKE_RUBY:-3.2.3}" ;;
      *Runner.Listener*) echo "${FAKE_RUNNER_OUT:-$RUNNER_VERSION}" ;;
      *"--user 1000 --group 1000 "*"-- env PATH=/usr/local/bin:/usr/bin:/bin sh -c command -v codex") echo "${FAKE_CODEX_PATH:-/usr/local/bin/codex}" ;;
      *"--user 1000 --group 1000 "*"-- /usr/local/bin/codex --version") echo "codex-cli ${FAKE_CODEX_OUT:-$CODEX_VERSION}" ;;
      *"--user 1000 --group 1000 "*"-- /usr/local/bin/claude --version") echo "${FAKE_CLAUDE_OUT:-$CLAUDE_VERSION} (Claude Code)" ;;
      *"--user 1000 --group 1000 "*"-- /usr/local/bin/bun --version") echo "${FAKE_BUN_OUT:-$BUN_VERSION}" ;;
      *"-- sha256sum /usr/local/bin/claude") echo "${FAKE_SDK_SHA:-$CLAUDE_SHA}  /usr/local/bin/claude" ;;
      *"/usr/local/bin/bun install --production --frozen-lockfile"*) [ -z "${FAKE_CACHE_FAILURE:-}" ] || exit 1 ;;
      *"-- google-chrome --version"*) [ -z "${FAKE_NO_CHROME:-}" ] || exit 127; echo "Google Chrome ${FAKE_CHROME_OUT:-$CHROME_VERSION} " ;;
      *"-- google-chrome --headless=new --no-sandbox"*) [ -z "${FAKE_NO_CHROME:-}" ] || exit 127; echo "<html><body>${FAKE_CHROME_DOM-<p>chrome-ok</p>}</body></html>" ;;
      *"-- /tmp/shipyard-toolchains smoke") [ -z "${FAKE_TOOLCHAIN_SMOKE_FAIL:-}" ] || exit 1 ;;
      *"--user 1000 --group 1000 "*"-- /usr/local/bin/semgrep --version") echo "${FAKE_SEMGREP_OUT:-$SEMGREP_VERSION}" ;;
      *"/usr/local/bin/uv tool install "*) [ -z "${FAKE_SEMGREP_INSTALL_FAIL:-}" ] || exit 1 ;;
      *"command -v docker"*) [ -z "${FAKE_DOCKER:-}" ] || exit 1 ;;
      *"unzip -o -q"*) [ -z "${FAKE_NO_UNZIP:-}" ] || exit 1 ;;
      *"test ! -s /etc/machine-id"*) [ -z "${FAKE_MACHINE_ID_FULL:-}" ] || exit 1 ;;
      *shipyard-jit-run) exit "${FAKE_JIT_RC:-64}" ;;
    esac ;;
  "launch "*)  # incus launch reads stdin when it is not /dev/null, which hangs over non-interactive ssh
    if IFS= read -r -n1 _; then echo "launch read stdin" >&2; exit 1; fi ;;
  "stop "*|"delete --force"*) ;;
  "file push"*)
    shift 2; [ "$1" != --mode ] || shift 2
    mkdir -p "$STATE/pushed"; cp "$1" "$STATE/pushed/$(basename "$2")" ;;
  "query /1.0/images/aliases?recursion=1 "*)
    n=$(( $(cat "$STATE/lists" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$STATE/lists"  # per script run
    [ "${FAKE_LIST_FAIL_AT:-0}" != "$n" ] || { echo "Error: server unavailable" >&2; exit 1; }
    out='[]'
    for f in "$A"/*; do
      [ -e "$f" ] || continue
      out=$(jq -c --arg n "$(basename "$f")" --arg t "$(cat "$f")" '. + [{name:$n,target:$t,description:""}]' <<< "$out")
    done
    echo "$out" ;;
  "query -X PUT")
    n=${4##*/}; t=$(body_field target "$6")
    [ "${FAKE_PUT_FAIL:-}" != "$n" ] && [ -e "$A/$n" ] && [ -e "$I/$t" ] || exit 1
    echo "$t" > "$A/$n" ;;
  "query -X POST")
    n=$(body_field name "$6"); t=$(body_field target "$6")
    [ "${FAKE_POST_FAIL:-}" != "$n" ] && [ ! -e "$A/$n" ] && [ -e "$I/$t" ] || exit 1
    echo "$t" > "$A/$n" ;;
  "image alias delete") [ -e "$A/$4" ] && rm "$A/$4" ;;
  "image delete "*)  # like Incus, an image's aliases go with it
    [ -e "$I/$3" ] || exit 1
    rm "$I/$3"
    for f in "$A"/*; do [ ! -e "$f" ] || [ "$(cat "$f")" != "$3" ] || rm "$f"; done ;;
  "publish "*)
    [ -z "${FAKE_PUBLISH_FAIL:-}" ] || exit 1
    [ "$2" = --alias ] || [ "$3" = --alias ] || unknown
    n=$4; [ ! -e "$A/$n" ] || exit 1
    seq=$(( $(cat "$STATE/seq" 2>/dev/null || echo 0) + 1 )); echo "$seq" > "$STATE/seq"
    touch "$I/new$seq"; echo "new$seq" > "$A/$n" ;;
  "query /1.0/images/aliases/"*) unknown ;;  # aliases are only read through the listing
  "query /1.0/images/"*)
    jq -n --arg f "${2##*/}" '{fingerprint:($f + "0123456789abcdef"), properties:{runner:"r", codex:"c", claude:"a", bun:"b", chrome:"h", ruby:"u", uv:"v", semgrep:"s", node:"n", pnpm:"p", python:"y"}}' ;;
  *) unknown ;;
esac
SH
chmod +x "$T/bin/"*

fail() { echo "ci-fresh-image test: $*" >&2; cat "$T/out" >&2; exit 1; }
reset() {
  rm -rf "$STATE" "$LOCKED" "$HOME/.cache"; mkdir -p "$STATE/aliases" "$STATE/images"; : > "$CALLS"
  unset FAKE_NO_VENV_PIP FAKE_BAD FAKE_RUBY FAKE_RUNNER_OUT FAKE_CODEX_OUT FAKE_CLAUDE_OUT FAKE_BUN_OUT FAKE_TOOLCHAIN_SMOKE_FAIL FAKE_SEMGREP_OUT FAKE_SEMGREP_INSTALL_FAIL FAKE_DOCKER FAKE_NO_UNZIP FAKE_MACHINE_ID_FULL FAKE_JIT_RC \
    FAKE_CODEX_PATH FAKE_NO_CHROME FAKE_CHROME_OUT FAKE_CHROME_DOM FAKE_MISSING_CLIENT FAKE_SDK_SHA FAKE_CACHE_FAILURE FAKE_PUBLISH_FAIL FAKE_PUT_FAIL FAKE_POST_FAIL FAKE_LIST_FAIL_AT STDIN
}
seed() {  # image fingerprints, then alias=fingerprint pairs, as "A B C -- shipyard-fresh=B ..."
  local x
  for x in "$@"; do
    case $x in
      --) ;;
      *=*) echo "${x#*=}" > "$STATE/aliases/${x%%=*}" ;;
      *) touch "$STATE/images/$x" ;;
    esac
  done
  ! [ -e "$STATE/aliases/shipyard-fresh" ] || touch "$STATE/existed"
}
snap() {  # the whole store on one line
  local f out=""
  for f in "$STATE"/aliases/*; do [ ! -e "$f" ] || out="$out $(basename "$f")=$(cat "$f")"; done
  out="$out |"
  for f in "$STATE"/images/*; do [ ! -e "$f" ] || out="$out $(basename "$f")"; done
  echo "${out# }"
}
state_is() { [ "$(snap)" = "$1" ] || fail "store is '$(snap)', expected '$1'"; }
# STDIN is the file the script's stdin reads; the fake launch fails if it can read a byte from it.
img() {
  local rc=0
  rm -f "$STATE/lists"
  bash "$SCRIPT" "$@" < "${STDIN:-/dev/null}" > "$T/out" 2>&1 || rc=$?
  [ ! -s "$STATE/violations" ] || fail "shipyard-fresh was undefined: $(cat "$STATE/violations")"
  [ ! -s "$STATE/unknown" ] || fail "forbidden call: $(cat "$STATE/unknown")"
  return "$rc"
}
called() { grep -qE -- "$1" "$CALLS" || fail "missing call: $1"; }
not_called() { ! grep -qE -- "$1" "$CALLS" || fail "unexpected call: $1"; }
line_of() { grep -nE -- "$1" "$CALLS" | head -1 | cut -d: -f1; }
no_mutation() { not_called '^incus (image delete|image alias delete|query -X)'; }
ok() { img "$@" || fail "$* failed"; }
ko() { img "$@" && fail "$* succeeded"; return 0; }
# A rejected build exits non-zero before it publishes, leaves the store as seeded and deletes its builder.
rejected() {
  local before; before=$(snap)
  ko build
  not_called "^incus publish"; no_mutation; state_is "$before"
  called '^incus delete --force shipyard-image-build-'
}

# A good build installs from the verified tarballs, smoke-checks, publishes, then retargets.
reset; seed A B -- shipyard-fresh=B shipyard-fresh-prev=A
ok build
called "^curl .*actions-runner-linux-x64-$RUNNER_VERSION.tar.gz"; called "^curl .*codex-x86_64-unknown-linux-musl.tar.gz"
called '^incus launch images:ubuntu/24.04 shipyard-image-build-[0-9]+ -s ci -n ci-fresh0$'
called 'apt-get install .* python3-venv'
called '--user 1000 --group 1000 .* -- python3 -m venv /tmp/shipyard-venv$'
called 'apt-get install .* unzip'; called 'bin/installdependencies.sh$'; called 'Runner.Listener --version'
called 'shipyard-jit-run$'; called 'codex --version'; called 'apt-get install .* /tmp/chrome.deb'; called 'rm -f /tmp/chrome.deb'; called 'unzip -o -q'; called ': > /etc/machine-id'
called '^incus file push --mode 0644 .* shipyard-image-build-[0-9]+/tmp/claude-action.tgz$'
called '--user 1000 --group 1000 --cwd /home/runner --env HOME=/home/runner -- sh -ec mkdir claude-action'
called '/usr/local/bin/bun install --production --frozen-lockfile'
called 'test -x node_modules/@anthropic-ai/claude-agent-sdk-linux-x64-musl/claude'
called "cp --reflink=auto $RH/claude-action/node_modules/@anthropic-ai/claude-agent-sdk-linux-x64/claude /usr/local/bin/claude"
called "rm -rf $RH/claude-action /tmp/claude-action.tgz"
called 'unzip -p /tmp/bun.zip bun-linux-x64/bun > /usr/local/bin/bun && chmod 0755 /usr/local/bin/bun'
called '^incus file push .* shipyard-image-build-[0-9]+/tmp/uv.tgz$'; called '^incus file push .* shipyard-image-build-[0-9]+/tmp/node.tgz$'
called '^incus file push --mode 0755 .* shipyard-image-build-[0-9]+/tmp/shipyard-toolchains$'
called '-- /tmp/shipyard-toolchains install$'; called '-- rm /tmp/shipyard-toolchains$'
called "/usr/local/bin/uv tool install --no-config --exclude-newer 2026-08-14T00:00:00Z --python 3.13 semgrep==$SEMGREP_VERSION"
not_called 'cloud-init'
[ "$(line_of 'bin/installdependencies.sh$')" -lt "$(line_of 'Runner.Listener --version')" ] || fail "listener smoke before installdependencies"
[ "$(line_of 'Runner.Listener --version')" -lt "$(line_of '^incus publish')" ] || fail "published before smoke checks"
[ "$(line_of 'shipyard-toolchains install$')" -lt "$(line_of 'uv tool install')" ] || fail "semgrep installed before uv"
[ "$(line_of 'shipyard-toolchains install$')" -lt "$(line_of 'shipyard-toolchains smoke$')" ] || fail "toolchains smoke before install"
[ "$(line_of 'shipyard-toolchains smoke$')" -lt "$(line_of '^incus publish')" ] || fail "published before the toolchains smoke"
[ "$(line_of '^incus publish')" -lt "$(line_of '^incus query -X')" ] || fail "retargeted before publish"
called "^incus publish shipyard-image-build-[0-9]+ --alias shipyard-fresh-next runner=$RUNNER_VERSION codex=$CODEX_VERSION claude=$CLAUDE_VERSION bun=$BUN_VERSION chrome=$CHROME_VERSION ruby=3.2.3 uv=$UV_VERSION semgrep=$SEMGREP_VERSION node=24.22.0 pnpm=12.8.2 python=3.15.2$"
called '^incus delete --force shipyard-image-build-'
state_is "shipyard-fresh=new1 shipyard-fresh-prev=B | B new1"

# Three builds from an empty store: the image prev used to point at goes, nothing live does.
reset
ok build
state_is "shipyard-fresh=new1 | new1"; not_called '^incus image delete'
ok build
state_is "shipyard-fresh=new2 shipyard-fresh-prev=new1 | new1 new2"; not_called '^incus image delete'
ok build
state_is "shipyard-fresh=new3 shipyard-fresh-prev=new2 | new2 new3"
called '^incus image delete new1$'; [ "$(grep -c '^incus image delete' "$CALLS")" = 1 ] || fail "deleted more than the old prev"

# Failures leave shipyard-fresh on a valid image (img checks it after every fake call too).
reset; seed A B -- shipyard-fresh=B shipyard-fresh-prev=A
FAKE_PUBLISH_FAIL=1 ko build
state_is "shipyard-fresh=B shipyard-fresh-prev=A | A B"; no_mutation
reset; seed A B -- shipyard-fresh=B shipyard-fresh-prev=A
FAKE_PUT_FAIL=shipyard-fresh-prev ko build
state_is "shipyard-fresh=B shipyard-fresh-next=new1 shipyard-fresh-prev=A | A B new1"; grep -q 'could not retarget shipyard-fresh-prev' "$T/out" || fail "no retarget message"
reset; seed A B -- shipyard-fresh=B shipyard-fresh-prev=A
FAKE_PUT_FAIL=shipyard-fresh ko build
state_is "shipyard-fresh=B shipyard-fresh-next=new1 shipyard-fresh-prev=B | A B new1"
reset; seed B -- shipyard-fresh=B
FAKE_POST_FAIL=shipyard-fresh-prev ko build
state_is "shipyard-fresh=B shipyard-fresh-next=new1 | B new1"

# rollback swaps the two aliases; without prev or without shipyard-fresh it changes nothing.
reset; seed A B -- shipyard-fresh=B shipyard-fresh-prev=A
ok rollback
state_is "shipyard-fresh=A shipyard-fresh-prev=B | A B"
reset; seed B -- shipyard-fresh=B
ko rollback; state_is "shipyard-fresh=B | B"; no_mutation
reset; seed A -- shipyard-fresh-prev=A
ko rollback; state_is "shipyard-fresh-prev=A | A"; no_mutation

# One build or rollback at a time.
reset; seed A B -- shipyard-fresh=B shipyard-fresh-prev=A; touch "$LOCKED"
ko build; grep -q 'another build or rollback is running' "$T/out" || fail "build: no lock message"
ko rollback; grep -q 'another build or rollback is running' "$T/out" || fail "rollback: no lock message"
[ ! -s "$CALLS" ] || fail "incus called while locked: $(cat "$CALLS")"
state_is "shipyard-fresh=B shipyard-fresh-prev=A | A B"

# A build interrupted after publish leaves shipyard-fresh-next; the next build removes it, and its image
# unless shipyard-fresh or prev still uses it.
reset; seed A B C -- shipyard-fresh=B shipyard-fresh-prev=A shipyard-fresh-next=C
ok build
state_is "shipyard-fresh=new1 shipyard-fresh-prev=B | B new1"; called '^incus image delete C$'
reset; seed A B -- shipyard-fresh=B shipyard-fresh-prev=A shipyard-fresh-next=B
ok build
state_is "shipyard-fresh=new1 shipyard-fresh-prev=B | B new1"
reset; seed A B -- shipyard-fresh=B shipyard-fresh-prev=A shipyard-fresh-next=A
ok build
state_is "shipyard-fresh=new1 shipyard-fresh-prev=B | B new1"; not_called '^incus image delete B'
# ...and a failed build after that interruption must not delete prev's image, the only rollback.
reset; seed A B -- shipyard-fresh=B shipyard-fresh-prev=A shipyard-fresh-next=A
FAKE_RUBY=3.1.2 ko build
state_is "shipyard-fresh=B shipyard-fresh-prev=A | A B"; not_called '^incus image delete'

# After a failed shipyard-fresh retarget both aliases share an image; the next build keeps it as prev.
reset; seed B -- shipyard-fresh=B shipyard-fresh-prev=B
ok build
state_is "shipyard-fresh=new1 shipyard-fresh-prev=B | B new1"; not_called '^incus image delete'

# With prev but no shipyard-fresh, prev is not moved, so its image is the only rollback and must stay.
reset; seed A -- shipyard-fresh-prev=A
ok build
state_is "shipyard-fresh=new1 shipyard-fresh-prev=A | A new1"; not_called '^incus image delete'

# A failing alias list is not "alias missing": nothing is deleted or retargeted, even right after an
# interruption that left shipyard-fresh-next and shipyard-fresh on the same image.
reset; seed A B -- shipyard-fresh=B shipyard-fresh-prev=A shipyard-fresh-next=B
FAKE_LIST_FAIL_AT=1 ko build
no_mutation; not_called '^incus launch'; state_is "shipyard-fresh=B shipyard-fresh-next=B shipyard-fresh-prev=A | A B"
FAKE_LIST_FAIL_AT=1 ko rollback
no_mutation; state_is "shipyard-fresh=B shipyard-fresh-next=B shipyard-fresh-prev=A | A B"
grep -q 'cannot list image aliases' "$T/out" || fail "no list failure message"

# A listing that fails later, inside point(), stops the script right there: only the builder is deleted after it.
# The Nth listing: build 5 is point's first (first-ever build, then a build with no prev); rollback 3 is its first.
halted_at_list() {  # N: the Nth listing was the last call, bar the builder cleanup
  local last
  [ "$(grep -c 'recursion=1' "$CALLS")" = "$1" ] || fail "expected $1 listings: $(cat "$CALLS")"
  last=$(grep -n 'recursion=1' "$CALLS" | tail -1 | cut -d: -f1)
  ! tail -n +$((last + 1)) "$CALLS" | grep -v '^incus delete --force' >/dev/null || fail "calls after failed listing: $(cat "$CALLS")"
  grep -q 'cannot list image aliases' "$T/out" || fail "no list failure message"
}
reset
FAKE_LIST_FAIL_AT=5 ko build; halted_at_list 5; no_mutation; state_is "shipyard-fresh-next=new1 | new1"
reset; seed A -- shipyard-fresh=A
FAKE_LIST_FAIL_AT=5 ko build; halted_at_list 5; no_mutation; state_is "shipyard-fresh=A shipyard-fresh-next=new1 | A new1"
reset; seed A -- shipyard-fresh=A
FAKE_LIST_FAIL_AT=6 ko build; halted_at_list 6; state_is "shipyard-fresh=A shipyard-fresh-next=new1 shipyard-fresh-prev=A | A new1"
reset; seed A B -- shipyard-fresh=B shipyard-fresh-prev=A
FAKE_LIST_FAIL_AT=3 ko rollback; halted_at_list 3; no_mutation; state_is "shipyard-fresh=B shipyard-fresh-prev=A | A B"

# One lock path for every context: a build under an ssh login's XDG_RUNTIME_DIR and a rollback without it share it.
reset; seed A B -- shipyard-fresh=B shipyard-fresh-prev=A
mkdir -p "$T/xr" "$T/xc"
XDG_RUNTIME_DIR="$T/xr" XDG_CACHE_HOME="$T/xc" ok build
ok rollback
[ -e "$HOME/.cache/shipyard-fresh-image.lock" ] || fail "lock not at \$HOME/.cache"
[ -z "$(find "$T/xr" "$T/xc" -mindepth 1)" ] || fail "lock under an XDG dir: $(find "$T/xr" "$T/xc" -mindepth 1)"

# incus launch gets /dev/null for stdin: the fake fails it if it can read a byte.
reset; seed B -- shipyard-fresh=B; printf 'ssh session input\n' > "$T/stdin"
STDIN="$T/stdin" ok build
state_is "shipyard-fresh=new1 shipyard-fresh-prev=B | B new1"

# Tools are installed only on a SHA-256 match, and the bytes pushed are the bytes downloaded.
cmp -s "$FIX/runner" "$STATE/pushed/runner.tgz" || fail "pushed runner differs from download"
cmp -s "$FIX/codex" "$STATE/pushed/codex.tgz" || fail "pushed codex differs from download"
cmp -s "$FIX/claude-action" "$STATE/pushed/claude-action.tgz" || fail "pushed Claude action differs from download"
cmp -s "$FIX/bun" "$STATE/pushed/bun.zip" || fail "pushed Bun differs from download"
cmp -s "$FIX/chrome" "$STATE/pushed/chrome.deb" || fail "pushed Chrome differs from download"
cmp -s "$FIX/uv" "$STATE/pushed/uv.tgz" || fail "pushed uv differs from download"
cmp -s "$FIX/node" "$STATE/pushed/node.tgz" || fail "pushed Node differs from download"
# The guest script both image builders run: pinned versions, Node where setup-node's tool-cache lookup finds
# it (the runner's default RUNNER_TOOL_CACHE for work folder _work, plus the .complete marker), pnpm through
# corepack and Python through the pinned uv as the job user, then checks as that user with no network.
grep -qE '^NODE_SHA=[0-9a-f]{64}$' "$ROOT/scripts/ci-fresh-image.sh" || fail "Node is not SHA-256 pinned"
TC="$STATE/pushed/shipyard-toolchains"
[ "$(sed -n 3p "$TC")" = "UV_VERSION=0.13.6 NODE_VERSION=24.22.0 PNPM_VERSION=12.8.2 PYTHON_VERSION=3.15.2" ] ||
  fail "toolchain pins: $(sed -n 3p "$TC")"
has() { grep -qxF -- "$1" "$TC" || fail "shipyard-toolchains lacks: $1"; }
# shellcheck disable=SC2016 # the guest script's own variables
{
  has 'node=$runner_home/actions-runner/_work/_tool/node/$NODE_VERSION/x64'
  has '    tar -xzf /tmp/node.tgz -C "$node" --strip-components=1 --no-same-owner'
  has '    : > "$node.complete"'
  has '    install -m 0755 /tmp/uv-x86_64-unknown-linux-gnu/uv /usr/local/bin/uv'
  has '    as_runner corepack install -g "pnpm@$PNPM_VERSION"'
  # pnpm's native binary is fetched on first run, so install warms it online as the runner before the smoke.
  has '    out=$(cd "$w" && as_runner corepack pnpm --version); want pnpm "$out" "$PNPM_VERSION"'
  install_end=$(grep -n '^  smoke)' "$TC" | cut -d: -f1)
  [ "$(grep -nF 'as_runner corepack pnpm --version' "$TC" | cut -d: -f1)" -lt "$install_end" ] ||
    fail "pnpm warm-up is not in install"
  has '    as_runner uv python install --no-config "$PYTHON_VERSION"'
  has '  smoke) exec unshare --net runuser -u runner -- env HOME=/home/runner "$0" offline ;;'
  has '    py=$(uv python find "$PYTHON_VERSION")'
  has '    out=$("$node/bin/node" --version); want Node "$out" "v$NODE_VERSION"'
  has '    out=$(PATH="$node/bin:$PATH" corepack pnpm --version); want pnpm "$out" "$PNPM_VERSION" ;;'
}
grep -q 'https://nodejs.org/; then echo "shipyard-toolchains: upstream reachable"' "$TC" || fail "smoke does not prove the network is down"
bash -n "$TC" || fail "shipyard-toolchains does not parse"

# Run the generated offline check against stand-ins under a fake /home/runner: a version command that prints the
# right version but exits 1 must fail it (a failure inside $(...) as a `want` argument used to be ignored).
SMK="$T/smoke"; SH_HOME=$SMK$RH; rm -rf "$SMK"; mkdir -p "$SMK/bin" "$SH_HOME/.local/share/uv/python/cpython-3.15.2-x/bin" \
  "$SH_HOME/actions-runner/_work/_tool/node/24.22.0/x64/bin"
sed "s#/home/runner#$SMK/home/runner#g" "$TC" > "$SMK/tc"
stand_in() {  # path, version line: prints it, then exits 1 when FAIL_TOOL names this file
  printf '#!/bin/bash\n[ "${1:-}" != python ] || { echo "%s/.local/share/uv/python/cpython-3.15.2-x/bin/python"; exit; }\n[ "${1:-}" != pnpm ] || shift\necho "%s"\n[ "${FAIL_TOOL:-}" != "%s" ] || exit 1\n' \
    "$SH_HOME" "$2" "${1##*/}" > "$1"; chmod +x "$1"
}
printf '#!/bin/bash\nexit 6\n' > "$SMK/bin/curl"; chmod +x "$SMK/bin/curl"
stand_in "$SMK/bin/uv" "uv 0.13.6 (stand-in)"
stand_in "$SMK/bin/corepack" "12.8.2"
stand_in "$SH_HOME/.local/share/uv/python/cpython-3.15.2-x/bin/python" "Python 3.15.2"
stand_in "$SH_HOME/actions-runner/_work/_tool/node/24.22.0/x64/bin/node" "v24.22.0"
: > "$SH_HOME/actions-runner/_work/_tool/node/24.22.0/x64.complete"
offline() { PATH="$SMK/bin:$PATH" FAIL_TOOL=${1:-} bash "$SMK/tc" offline >"$SMK/out" 2>&1; }
offline || fail "stand-in toolchains failed the offline check: $(cat "$SMK/out")"
for tool in python node corepack; do
  ! offline "$tool" || fail "$tool printing the right version but exiting 1 passed the offline check"
done

for tool in runner codex claude-action bun chrome uv node; do
  reset; seed B -- shipyard-fresh=B
  FAKE_BAD=$tool rejected; grep -q 'SHA-256 mismatch' "$T/out" || fail "no $tool mismatch message"; not_called '^incus launch'
done

# Smoke check failures publish nothing.
for tool in codex claude bun semgrep; do
  reset; seed B -- shipyard-fresh=B
  FAKE_MISSING_CLIENT=$tool rejected
  grep -q "smoke check failed: $tool " "$T/out" || fail "missing $tool did not fail its smoke check"
done
reset; seed B -- shipyard-fresh=B; FAKE_TOOLCHAIN_SMOKE_FAIL=1 rejected
grep -q "smoke check failed: toolchains offline" "$T/out" || fail "failed toolchain smoke did not fail the build"
reset; seed B -- shipyard-fresh=B; FAKE_SEMGREP_OUT=1.0.0 rejected
reset; seed B -- shipyard-fresh=B; FAKE_SEMGREP_INSTALL_FAIL=1 rejected
reset; seed B -- shipyard-fresh=B; FAKE_NO_VENV_PIP=1 rejected
reset; seed B -- shipyard-fresh=B; FAKE_RUBY=3.1.2 rejected
reset; seed B -- shipyard-fresh=B; FAKE_RUNNER_OUT=2.0.0 rejected
reset; seed B -- shipyard-fresh=B; FAKE_CODEX_PATH=/usr/bin/codex rejected
reset; seed B -- shipyard-fresh=B; FAKE_CODEX_OUT=0.1.0 rejected
reset; seed B -- shipyard-fresh=B; FAKE_CLAUDE_OUT=2.0.0 rejected
reset; seed B -- shipyard-fresh=B; FAKE_SDK_SHA=wrong rejected
reset; seed B -- shipyard-fresh=B; FAKE_CACHE_FAILURE=1 rejected
reset; seed B -- shipyard-fresh=B; FAKE_BUN_OUT=1.0.0 rejected
reset; seed B -- shipyard-fresh=B; FAKE_CHROME_OUT=1.0.0 rejected
grep -q "smoke check failed: chrome $CHROME_VERSION" "$T/out" || fail "wrong Chrome version did not fail its smoke check"
reset; seed B -- shipyard-fresh=B; FAKE_NO_CHROME=1 rejected
grep -q "smoke check failed: chrome $CHROME_VERSION" "$T/out" || fail "missing Chrome did not fail its smoke check"
reset; seed B -- shipyard-fresh=B; FAKE_CHROME_DOM='' rejected
grep -q "smoke check failed: chrome headless" "$T/out" || fail "headless launch without marker did not fail its smoke check"
reset; seed B -- shipyard-fresh=B; FAKE_DOCKER=1 rejected
reset; seed B -- shipyard-fresh=B; FAKE_NO_UNZIP=1 rejected
reset; seed B -- shipyard-fresh=B; FAKE_JIT_RC=0 rejected
reset; seed B -- shipyard-fresh=B; FAKE_MACHINE_ID_FULL=1 rejected

# The installed shipyard-jit-run: no JIT config on stdin exits 64; one line becomes the runner's env, no argv.
reset; ok build
WRAP="$STATE/pushed/shipyard-jit-run"; [ -s "$WRAP" ] || fail "shipyard-jit-run not pushed"
H="$T/wrap-home"; mkdir -p "$H/actions-runner"
cat > "$H/actions-runner/run.sh" <<'SH'
#!/bin/bash
printf '%s|%s\n' "$#" "$ACTIONS_RUNNER_INPUT_JITCONFIG" > "$HOME/ran"
SH
chmod +x "$H/actions-runner/run.sh"
rc=0; HOME=$H bash "$WRAP" < /dev/null 2> "$T/wrap-err" || rc=$?
[ "$rc" = 64 ] && [ ! -e "$H/ran" ] || fail "empty stdin: rc=$rc, run.sh ran=$([ -e "$H/ran" ] && echo yes || echo no)"
echo abc | HOME=$H bash "$WRAP" || fail "wrapper with config failed"
[ "$(cat "$H/ran")" = "0|abc" ] || fail "run.sh saw '$(cat "$H/ran")', expected '0|abc'"

# status shows both aliases with the pinned versions; unknown commands exit 1.
reset; seed A B -- shipyard-fresh=B shipyard-fresh-prev=A
ok status
grep -q '^shipyard-fresh: .* runner=' "$T/out" || fail "status: shipyard-fresh line"
grep -q '^shipyard-fresh-prev: ' "$T/out" || fail "status: shipyard-fresh-prev line"
ko bogus

# status on a store with only shipyard-fresh: no stderr noise for the missing prev, and a failed listing is fatal.
reset; seed B -- shipyard-fresh=B
bash "$SCRIPT" status < /dev/null > "$T/out" 2> "$T/err" || fail "status failed"
[ ! -s "$T/err" ] || fail "status wrote stderr: $(cat "$T/err")"
[ "$(cat "$T/out")" = "shipyard-fresh: B0123456789a runner=r codex=c claude=a bun=b chrome=h ruby=u uv=v semgrep=s node=n pnpm=p python=y
shipyard-fresh-prev: missing" ] || fail "status output: $(cat "$T/out")"
FAKE_LIST_FAIL_AT=1 ko status; grep -q 'cannot list image aliases' "$T/out" || fail "status: no list failure message"
echo "ci-fresh-image: ok"

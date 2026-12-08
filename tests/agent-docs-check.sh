#!/usr/bin/env bash
set -uo pipefail

CHECK="$(cd "$(dirname "$0")/.." && pwd)/.github/actions/agent-docs-check/check.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
failed=0

new_repo() {
  repo="$TMP/$1"
  mkdir -p "$repo"
  git -C "$repo" init -q
}

commit_all() { git -C "$repo" add -A; }

lines() { for _ in $(seq "$1"); do echo "x"; done; }

expect() {
  local name="$1" want_status="$2" want_msg="$3" out status
  out="$(bash "$CHECK" "$repo" 2>&1)"; status=$?
  if [ "$status" -eq "$want_status" ] && [[ "$out" == *"$want_msg"* ]]; then
    echo "PASS: $name"
  else
    echo "FAIL: $name (status $status, want $want_status; want '$want_msg'; got: $out)"
    failed=1
  fi
}

compliant() { echo "rules" > "$repo/AGENTS.md"; echo "@AGENTS.md" > "$repo/CLAUDE.md"; }

new_repo ok; compliant; commit_all
expect "compliant repo passes" 0 "agent-docs-check: OK (2 files)"

new_repo bytes; compliant; head -c 10241 /dev/zero | tr '\0' 'a' > "$repo/AGENTS.md"; commit_all
expect "root AGENTS.md over byte cap fails" 1 "AGENTS.md: too many bytes (10241 > 10240)"

new_repo lines; compliant; lines 101 > "$repo/AGENTS.md"; commit_all
expect "root AGENTS.md over line cap fails" 1 "AGENTS.md: too many lines (101 > 100)"

new_repo nested; compliant; mkdir "$repo/sub"
lines 51 > "$repo/sub/AGENTS.md"; echo "@AGENTS.md" > "$repo/sub/CLAUDE.md"; commit_all
expect "nested AGENTS.md over line cap fails" 1 "sub/AGENTS.md: too many lines (51 > 50)"

new_repo nested-bytes; compliant; mkdir "$repo/sub"
head -c 4097 /dev/zero | tr '\0' 'a' > "$repo/sub/AGENTS.md"; echo "@AGENTS.md" > "$repo/sub/CLAUDE.md"; commit_all
expect "nested AGENTS.md over byte cap fails" 1 "sub/AGENTS.md: too many bytes (4097 > 4096)"

new_repo nosibling; echo "rules" > "$repo/AGENTS.md"; commit_all
expect "missing sibling CLAUDE.md fails" 1 "AGENTS.md: missing sibling CLAUDE.md"

new_repo extra; compliant; printf '@AGENTS.md\nmore\n' > "$repo/CLAUDE.md"; commit_all
expect "CLAUDE.md with extra content fails" 1 "CLAUDE.md: must contain exactly @AGENTS.md"

new_repo orphan; mkdir "$repo/sub"; echo "@AGENTS.md" > "$repo/sub/CLAUDE.md"; commit_all
expect "orphan CLAUDE.md fails" 1 "sub/CLAUDE.md: no sibling AGENTS.md"

new_repo untracked; compliant; commit_all; mkdir "$repo/sub"; head -c 20000 /dev/zero | tr '\0' 'a' > "$repo/sub/AGENTS.md"
expect "untracked oversized AGENTS.md ignored" 0 "agent-docs-check: OK (2 files)"

new_repo empty
expect "repo with no files passes" 0 "agent-docs-check: OK (0 files)"

if command -v shellcheck >/dev/null; then
  if shellcheck "$CHECK" "$0"; then echo "PASS: shellcheck"; else echo "FAIL: shellcheck"; failed=1; fi
fi

exit "$failed"

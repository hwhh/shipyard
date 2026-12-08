#!/usr/bin/env bash
# local-review-watcher.sh <branch> — block (NO polling) until that branch's PR review
# finishes on a `mac-notify` runner, then print the verdict and EXIT so the Claude Code
# harness re-invokes the waiting agent. Run it as a background task in place of
# `gh pr checks --watch` once the optional local-notify runner is set up (docs/LOCAL_NOTIFY.md).
# Needs fswatch (brew install fswatch); degrades to a 5s sleep if absent.
set -euo pipefail
BR="${1:?usage: local-review-watcher.sh <branch>}"
DIR="$HOME/.shipyard/signals"; mkdir -p "$DIR"

_match() { grep -l "^branch=${BR}$" "$DIR"/*.signal 2>/dev/null | head -1; }

while :; do
  hit="$(_match || true)"
  if [ -n "$hit" ]; then
    cat "$hit"
    rm -f "$hit"
    exit 0
  fi
  if command -v fswatch >/dev/null 2>&1; then
    fswatch -1 "$DIR" >/dev/null   # blocks until the dir changes, then re-checks
  else
    sleep 5
  fi
done

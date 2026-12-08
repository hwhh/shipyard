#!/usr/bin/env bash
set -euo pipefail

if command -v ruby >/dev/null 2>&1; then
  exec ruby "$@"
fi

# The rollout VM has Docker but no host Ruby. Use the same image as Shipyard CI.
exec docker run --rm --interactive --network none --read-only --cap-drop ALL \
  ruby:3.2.3-slim@sha256:0d7326044980c6c4707af9a4de7c441df38794d35ca8e69eebc84983c578646b ruby "$@"

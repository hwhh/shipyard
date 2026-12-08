#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
ruby -rpsych -rjson -e 'puts JSON.generate(Psych.safe_load(STDIN.read))' \
  < "$root/.github/workflows/prepare-build-source.yml" > "$tmp/workflow.json"
python3 "$root/tests/fixtures/build-source-preparation.py" "$tmp"

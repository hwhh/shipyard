#!/usr/bin/env bash
set -euo pipefail

ROOT_MAX_LINES=100
ROOT_MAX_BYTES=10240
NESTED_MAX_LINES=50
NESTED_MAX_BYTES=4096

root="${1:-.}"
violations=0
count=0

fail() { echo "$1"; violations=$((violations + 1)); }

while IFS= read -r path; do
  [ -n "$path" ] || continue
  count=$((count + 1))
  file="$root/$path"
  dir="$(dirname "$path")"
  sibling_prefix=""
  [ "$dir" = "." ] || sibling_prefix="$dir/"

  case "$path" in
    */CLAUDE.md|CLAUDE.md)
      [ -f "$root/${sibling_prefix}AGENTS.md" ] || fail "$path: no sibling AGENTS.md; content belongs in AGENTS.md"
      ;;
    *)
      if [ "$dir" = "." ]; then max_lines=$ROOT_MAX_LINES; max_bytes=$ROOT_MAX_BYTES
      else max_lines=$NESTED_MAX_LINES; max_bytes=$NESTED_MAX_BYTES; fi
      lines=$(wc -l < "$file" | tr -d ' ')
      bytes=$(wc -c < "$file" | tr -d ' ')
      [ "$lines" -le "$max_lines" ] || fail "$path: too many lines ($lines > $max_lines)"
      [ "$bytes" -le "$max_bytes" ] || fail "$path: too many bytes ($bytes > $max_bytes)"
      sibling="$root/${sibling_prefix}CLAUDE.md"
      if [ ! -f "$sibling" ]; then
        fail "$path: missing sibling CLAUDE.md"
      elif [ "$(tr -d '[:space:]' < "$sibling")" != "@AGENTS.md" ]; then
        fail "${sibling_prefix}CLAUDE.md: must contain exactly @AGENTS.md"
      fi
      ;;
  esac
done < <(git -C "$root" ls-files '*AGENTS.md' '*CLAUDE.md' | grep -E '(^|/)(AGENTS|CLAUDE)\.md$' || true)

[ "$violations" -eq 0 ] || exit 1
echo "agent-docs-check: OK ($count files)"

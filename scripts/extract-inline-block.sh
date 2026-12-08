#!/usr/bin/env bash
# Prints the de-indented block between the "# BEGIN TESTABLE <name>" and "# END TESTABLE <name>"
# markers in a workflow, so tests run exactly what the workflow runs. It fails unless the
# workflow has exactly one non-empty block of that name: a second copy elsewhere would let the
# tests exercise code the workflow never runs.
set -euo pipefail

workflow=${1:?usage: extract-inline-block.sh <workflow> <name>}
name=${2:?usage: extract-inline-block.sh <workflow> <name>}

awk -v begin="# BEGIN TESTABLE $name" -v end="# END TESTABLE $name" '
  { marker = $0; sub(/^[[:space:]]+/, "", marker) }
  marker == begin { begins++; capture = (begins == 1 && !ends); next }
  marker == end { ends++; capture = 0; next }
  capture { sub(/^          /, ""); print; lines++ }
  END {
    if (begins != 1 || ends != 1 || !lines) {
      printf "extract-inline-block: want one non-empty %s block, found %d BEGIN and %d END markers\n", begin, begins, ends > "/dev/stderr"
      exit 1
    }
  }
' "$workflow"

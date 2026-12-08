#!/usr/bin/env bash
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EXTRACT="$ROOT/scripts/extract-inline-block.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
failed=0

BEGIN='          # BEGIN TESTABLE X'
END='          # END TESTABLE X'
BODY='          exit 1'

# expect NAME WANT_STATUS BLOCK_NAME LINE...: a rejected extraction must say why on stderr
expect() {
  local name="$1" want="$2" block="$3" out status
  shift 3
  printf '%s\n' "$@" > "$TMP/doc.yml"
  out="$(bash "$EXTRACT" "$TMP/doc.yml" "$block" 2>&1)"; status=$?
  if [ "$want" -eq 0 ] && [ "$status" -eq 0 ] && [ "$out" = "exit 1" ]; then
    echo "PASS: $name"
  elif [ "$want" -ne 0 ] && [ "$status" -eq 1 ] && [[ "$out" == *"extract-inline-block: want one non-empty"* ]]; then
    echo "PASS: $name"
  else
    echo "FAIL: $name (status $status, want $want; output: $out)"
    failed=1
  fi
}

expect "well-formed block" 0 X "$BEGIN" "$BODY" "$END"
expect "BEGIN missing" 1 X "$BODY" "$END"
expect "END missing" 1 X "$BEGIN" "$BODY"
expect "BEGIN renamed" 1 X "# BEGIN TESTABLE Y" "$BODY" "$END"
expect "BEGIN with trailing spaces" 1 X "$BEGIN  " "$BODY" "$END"
expect "END before BEGIN" 1 X "$END" "$BEGIN" "$BODY"
expect "block duplicated" 1 X "$BEGIN" "$BODY" "$END" "$BEGIN" "          exit 0" "$END"
expect "BEGIN duplicated" 1 X "$BEGIN" "$BODY" "$BEGIN" "$BODY" "$END"
expect "empty body" 1 X "$BEGIN" "$END"
expect "name matched literally, not as a regex" 1 . "$BEGIN" "$BODY" "$END"

# A second, untouched copy of a real block in a step that never runs must make extraction fail.
# pr-review.yml is always checked; pr-ci.yml only for the blocks it still has.
decoy() { # WORKFLOW BLOCK
  local workflow="$1" block="$2" decoy_out
  bash "$EXTRACT" "$workflow" "$block" > "$TMP/block" || { echo "FAIL: the real $block block of ${workflow##*/} does not extract"; failed=1; return; }
  awk -v block="$TMP/block" -v name="$block" '
    $0 == "      - name: Detect pin-only Shipyard bump" {
      print "      - name: Decoy"; print "        if: ${{ false }}"; print "        run: |"
      print "          # BEGIN TESTABLE " name
      while ((getline line < block) > 0) print "          " line
      print "          # END TESTABLE " name
    }
    { print }
  ' "$workflow" > "$TMP/decoy.yml"
  decoy_out="$(bash "$EXTRACT" "$TMP/decoy.yml" "$block" 2>&1)"
  if [[ "$decoy_out" == *"found 2 BEGIN and 2 END"* ]]; then
    echo "PASS: decoy copy of $block in ${workflow##*/} in a step that never runs"
  else
    echo "FAIL: a decoy copy of $block in ${workflow##*/} was not rejected"
    failed=1
  fi
}
for block in "REVIEW GATE" "REVIEW FINDINGS PUBLISHER" "PIN-ONLY DETECTOR"; do
  decoy "$ROOT/.github/workflows/pr-review.yml" "$block"
  # The claude-review job, not the marker text, is the condition, so removing the markers while keeping the job still fails.
  ! grep -q '^  claude-review:' "$ROOT/.github/workflows/pr-ci.yml" || decoy "$ROOT/.github/workflows/pr-ci.yml" "$block"
done
decoy "$ROOT/.github/workflows/pr-review.yml" "PIN REACHABILITY"

exit "$failed"

#!/usr/bin/env bash
# The strict YAML loader that pr-review.yml embeds in its pin-only detector and its pin reachability check.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORKFLOW="${WORKFLOW_FILE:-$ROOT/.github/workflows/pr-review.yml}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
failed=0

# The workflow runs the loader on the hosted ubuntu-24.04 image's Ruby, where Psych is part of the standard library.
ruby -rpsych -e 'exit' 2> /dev/null || { echo "FAIL: ruby with psych is required (preinstalled on ubuntu-24.04)"; exit 1; }

extract_loader() {
  bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" "$1" \
    | awk '/^cat > "\$tmp\/pin-loader.rb" <<.RUBY.$/ { in_loader = 1; next } /^RUBY$/ { in_loader = 0 } in_loader'
}
extract_loader "PIN REACHABILITY" > "$TMP/reach-loader.rb"
extract_loader "PIN-ONLY DETECTOR" > "$TMP/scope-loader.rb"
if [ ! -s "$TMP/reach-loader.rb" ]; then echo "FAIL: cannot extract the loader from the PIN REACHABILITY block"; exit 1; fi
if cmp -s "$TMP/reach-loader.rb" "$TMP/scope-loader.rb"; then
  echo "PASS: the detector and the reachability check embed the same loader"
else
  echo "FAIL: the detector and the reachability check embed different loaders"
  failed=1
fi
LOADER="${LOADER_SCRIPT:-$TMP/reach-loader.rb}"

hex() { printf "$1%.0s" $(seq 40); }
S=$(hex a) T=$(hex b)
REV=hwhh/shipyard/.github/workflows/pr-review.yml
REV_PATH=.github/workflows/pr-review.yml
ACTION=hwhh/shipyard/.github/actions/agent-docs-check
TAB=$'\t'

job() { printf 'jobs:\n  ci:\n    uses: %s\n' "$1"; }
# The workflow runs it under LC_ALL=C.
run_loader() { printf '%s' "$2" | LC_ALL=C ruby "$LOADER" $1 > "$TMP/out" 2> "$TMP/err"; status=$?; out="$(<"$TMP/out")"; err="$(<"$TMP/err")"; }

# accept NAME MODE WANT_OUTPUT YAML: exit 0 and exactly the pins (or shape) WANT_OUTPUT
accept() {
  run_loader "$2" "$4"
  if [ "$status" -eq 0 ] && [ "$out" = "$3" ]; then echo "PASS: $1"; else echo "FAIL: $1 (status $status; want '$3'; got '$out'; $err)"; failed=1; fi
}
# reject NAME MODE WANT_ERROR YAML: exit 1, the named reason on stderr and nothing on stdout
reject() {
  run_loader "$2" "$4"
  if [ "$status" -eq 1 ] && [ -z "$out" ] && [[ "$err" == "pin-loader: "*"$3"* ]]; then echo "PASS: $1"; else echo "FAIL: $1 (status $status; want error '$3'; out '$out'; got: $err)"; failed=1; fi
}
# same_shape NAME YAML_A YAML_B WANT(same|differ)
same_shape() {
  run_loader shape "$2"; local a="$out" a_status=$status
  run_loader shape "$3"; local b="$out" b_status=$status
  if [ "$a_status" -ne 0 ] || [ "$b_status" -ne 0 ]; then echo "FAIL: $1 (loader failed: $err)"; failed=1; return; fi
  if { [ "$4" = same ] && [ "$a" = "$b" ]; } || { [ "$4" = differ ] && [ "$a" != "$b" ]; }; then echo "PASS: $1"; else echo "FAIL: $1 (want $4)"; failed=1; fi
}
NOT_PIN="not a 40-hex pin"

# --- what GitHub resolves to a canonical pin is accepted, as the pin ---------------------------------
accept "workflow pin" "pins head" "$REV_PATH$TAB$S" "$(job "$REV@$S")"
accept "action pin in a step" "pins head" ".github/actions/agent-docs-check$TAB$S" $'jobs:\n  b:\n    steps:\n      - uses: '"$ACTION@$S"$'\n'
accept "single-quoted" "pins head" "$REV_PATH$TAB$S" "$(job "'$REV@$S'")"
accept "double-quoted with a comment" "pins head" "$REV_PATH$TAB$S" "$(job "\"$REV@$S\" # c")"
accept "folded scalar" "pins head" "$REV_PATH$TAB$S" $'jobs:\n  ci:\n    uses: >-\n      '"$REV@$S"$'\n'
accept "quoted key" "pins head" "$REV_PATH$TAB$S" "$(printf 'jobs:\n  ci:\n    "uses": %s\n' "$REV@$S")"
accept "one-line flow mapping" "pins head" "$REV_PATH$TAB$S" "$(printf 'jobs:\n  ci: {uses: %s, secrets: inherit}\n' "$REV@$S")"
accept "multi-line flow mapping" "pins head" "$REV_PATH$TAB$S" "$(printf 'jobs:\n  ci: {\n    uses:\n      %s,\n    secrets: inherit }\n' "$REV@$S")"
accept "CRLF line endings" "pins head" "$REV_PATH$TAB$S" "$(printf 'jobs:\r\n  ci:\r\n    uses: %s\r\n' "$REV@$S")"
accept "explicit document start" "pins head" "$REV_PATH$TAB$S" "$(printf -- '---\n'; job "$REV@$S")"
accept "key spelled Uses is still a uses" "pins head" "$REV_PATH$TAB$S" "$(printf 'jobs:\n  ci:\n    Uses: %s\n' "$REV@$S")"
accept "pins come out in document order, duplicates kept" "pins head" "$REV_PATH$TAB$T"$'\n'"$REV_PATH$TAB$S"$'\n'"$REV_PATH$TAB$S" \
  "$(printf 'jobs:\n  a:\n    uses: %s\n  b:\n    uses: %s\n  c:\n    uses: %s\n' "$REV@$T" "$REV@$S" "$REV@$S")"

accept "\\x40 for @ resolves to the pin" "pins head" "$REV_PATH$TAB$S" "$(job "\"$REV\\x40$S\"")"
accept "\\u0068 for h resolves to the pin" "pins head" "$REV_PATH$TAB$S" "$(job "\"\\u0068whh/shipyard/.github/workflows/pr-review.yml@$S\"")"
accept "an escaped line break inside the path resolves to the pin" "pins head" "$REV_PATH$TAB$S" \
  "$(printf 'jobs:\n  ci:\n    uses: "hwhh/shipyard/.github/workflows/pr-rev\\\n      iew.yml@%s"\n' "$S")"
accept "shipyard split by an escaped line break resolves to the pin" "pins head" "$REV_PATH$TAB$S" \
  "$(printf 'jobs:\n  ci:\n    uses: "hwhh/ship\\\n      yard/.github/workflows/pr-review.yml@%s"\n' "$S")"
accept "\\x73hipyard resolves to the pin" "pins head" "$REV_PATH$TAB$S" "$(job "\"hwhh/\\x73hipyard/.github/workflows/pr-review.yml@$S\"")"

accept "other repositories and local actions are not pins" "pins head" "" \
  $'jobs:\n  a:\n    uses: actions/checkout@v4\n  b:\n    uses: ./.github/actions/x\n  c:\n    uses: docker://alpine:3\n  d:\n    uses: hwhh/other/.github/workflows/x.yml@main\n'
accept "naming hwhh/shipyard outside uses is not a pin" "pins head" "" \
  $'name: hwhh/shipyard checks\njobs:\n  ci:\n    steps:\n      - uses: actions/checkout@v4\n        with:\n          repository: hwhh/shipyard\n          ref: main\n'
accept "empty uses" "pins head" "" $'jobs:\n  ci:\n    uses:\n'
accept "empty input" "pins head" "" ""
accept "comment-only input" "pins head" "" $'# nothing here\n'
accept "a document that is a bare scalar" "pins head" "" $'hello\n'
accept "UTF-8 text" "pins head" "$REV_PATH$TAB$S" "$(printf 'name: "caf\xc3\xa9 \xe2\x80\x94"\njobs:\n  ci:\n    uses: %s\n' "$REV@$S")"

# --- anything else naming hwhh/shipyard is refused ---------------------------------------------------
reject "tag ref" "pins head" "$NOT_PIN" "$(job "$REV@v1")"
reject "branch ref" "pins head" "$NOT_PIN" "$(job "$REV@main")"
reject "abbreviated sha" "pins head" "$NOT_PIN" "$(job "$REV@${S:0:12}")"
reject "39-hex sha" "pins head" "$NOT_PIN" "$(job "$REV@${S:0:39}")"
reject "41-hex sha" "pins head" "$NOT_PIN" "$(job "$REV@${S}a")"
reject "upper-case sha" "pins head" "$NOT_PIN" "$(job "$REV@$(hex A)")"
reject "sha with a suffix" "pins head" "$NOT_PIN" "$(job "$REV@$S-rc1")"
reject "no ref" "pins head" "$NOT_PIN" "$(job "$REV")"
reject "repository root" "pins head" "$NOT_PIN" "$(job "hwhh/shipyard@$S")"
reject "path outside .github" "pins head" "$NOT_PIN" "$(job "hwhh/shipyard/.gitlab/x@$S")"
reject "./ in the path" "pins head" "$NOT_PIN" "$(job "hwhh/shipyard/./.github/workflows/pr-review.yml@$S")"
reject "// in the path" "pins head" "$NOT_PIN" "$(job "hwhh/shipyard/.github/workflows//pr-review.yml@$S")"
reject "a leading ./" "pins head" "$NOT_PIN" "$(job "./hwhh/shipyard/.github/workflows/pr-review.yml@$S")"
reject ".. as the action name" "pins head" "$NOT_PIN" "$(job "hwhh/shipyard/.github/actions/..@$S")"
reject "a nested action path" "pins head" "$NOT_PIN" "$(job "hwhh/shipyard/.github/actions/a/b@$S")"
reject "a nested workflow path" "pins head" "$NOT_PIN" "$(job "hwhh/shipyard/.github/workflows/a/b.yml@$S")"
reject ".yaml workflow" "pins head" "$NOT_PIN" "$(job "hwhh/shipyard/.github/workflows/x.yaml@$S")"
reject "a workflow with no name" "pins head" "$NOT_PIN" "$(job "hwhh/shipyard/.github/workflows/.yml@$S")"
reject "a name starting with a dot" "pins head" "$NOT_PIN" "$(job "hwhh/shipyard/.github/actions/.x@$S")"
reject "upper-case owner and repository" "pins head" "$NOT_PIN" "$(job "HWHH/SHIPYARD/.github/workflows/pr-review.yml@$S")"
reject "mixed-case repository" "pins head" "$NOT_PIN" "$(job "hwhh/Shipyard/.github/workflows/pr-review.yml@$S")"
reject "leading space" "pins head" "$NOT_PIN" "$(job "\" $REV@$S\"")"
reject "trailing space" "pins head" "$NOT_PIN" "$(job "\"$REV@$S \"")"
reject "trailing newline kept by a literal scalar" "pins head" "$NOT_PIN" $'jobs:\n  ci:\n    uses: |\n      '"$REV@$S"$'\n'
reject "another line before the pin" "pins head" "$NOT_PIN" "$(job "\"junk\\n$REV@$S\"")"
reject "another line after the pin" "pins head" "$NOT_PIN" "$(job "\"$REV@$S\\njunk\"")"
reject "a repository that merely starts with the name" "pins head" "$NOT_PIN" "$(job "hwhh/shipyard-tools/.github/workflows/x.yml@v1")"
reject "a docker reference naming it" "pins head" "$NOT_PIN" "$(job "docker://ghcr.io/hwhh/shipyard:1")"
reject "an escaped path that is not canonical" "pins head" "$NOT_PIN" "$(job "\"hwhh/\\x73hipyard@$S\"")"
reject "step-level non-canonical pin" "pins head" "$NOT_PIN" $'jobs:\n  b:\n    steps:\n      - uses: hwhh/shipyard@main\n'
reject "shape mode refuses them too" shape "$NOT_PIN" "$(job "$REV@main")"

# --- the base may still be unpinned ------------------------------------------------------------------
accept "base: a floating branch" "pins base" "$REV_PATH${TAB}main" "$(job "$REV@main")"
accept "base: a floating tag" "pins base" "$REV_PATH${TAB}v1.2.3" "$(job "$REV@v1.2.3")"
accept "base: a canonical pin" "pins base" "$REV_PATH$TAB$S" "$(job "$REV@$S")"
accept "base: a floating action" "pins base" ".github/actions/agent-docs-check${TAB}main" "$(job "$ACTION@main")"
reject "base: a ref with a slash" "pins base" "$NOT_PIN" "$(job "$REV@release/1")"
reject "base: no ref" "pins base" "$NOT_PIN" "$(job "$REV@")"
reject "base: an odd path" "pins base" "$NOT_PIN" "$(job "hwhh/shipyard/./.github/workflows/pr-review.yml@main")"
reject "base: the repository root" "pins base" "$NOT_PIN" "$(job "hwhh/shipyard@main")"

# --- constructs the loader will not interpret --------------------------------------------------------
reject "anchor on a scalar" "pins head" "anchor or alias" $'x: &p value\njobs:\n  ci:\n    uses: '"$REV@$S"$'\n'
reject "anchor on a mapping" "pins head" "anchor or alias" $'x: &p {a: b}\njobs:\n  ci:\n    uses: '"$REV@$S"$'\n'
reject "anchor on a sequence" "pins head" "anchor or alias" $'x: &p [a]\njobs:\n  ci:\n    uses: '"$REV@$S"$'\n'
reject "alias for the uses value" "pins head" "anchor or alias" $'x: &p '"$REV@$T"$'\njobs:\n  ci:\n    uses: *p\n'
reject "alias for a whole job" "pins head" "anchor or alias" $'x: &j {uses: '"$REV@$T"$'}\njobs:\n  ci: *j\n'
reject "anchor on a key" "pins head" "anchor or alias" $'&k x: 1\n'
reject "anchor on the uses value" "pins head" "anchor or alias" "$(job "&a $REV@$S")"
reject "alias as the uses value" "pins head" "uses that is not a scalar" "$(job "*a")"
reject "explicit tag on a scalar" "pins head" "explicit YAML tag" $'x: !!str value\n'
reject "custom tag" "pins head" "explicit YAML tag" $'x: !custom value\n'
reject "binary tag" "pins head" "explicit YAML tag" $'x: !!binary aGk=\n'
reject "tag on a mapping" "pins head" "explicit YAML tag" $'x: !!map {a: b}\n'
reject "tag on a key" "pins head" "explicit YAML tag" $'!!str x: 1\n'
reject "tag on the uses value" "pins head" "explicit YAML tag" "$(job "!!str $REV@$S")"
reject "merge key" "pins head" "merge key" $'jobs:\n  ci:\n    <<: {uses: '"$REV@$T"$'}\n'
reject "merge key spelled as a quoted string" "pins head" "merge key" $'jobs:\n  ci:\n    "<<": {uses: '"$REV@$T"$'}\n'
reject "duplicate key" "pins head" "duplicate mapping key" $'jobs:\n  ci:\n    uses: '"$REV@$S"$'\n    uses: '"$REV@$T"$'\n'
reject "duplicate top-level key" "pins head" "duplicate mapping key" $'name: a\nname: b\n'
reject "duplicate key differing only in quoting" "pins head" "duplicate mapping key" $'jobs:\n  ci:\n    uses: '"$REV@$S"$'\n    "uses": '"$REV@$T"$'\n'
reject "duplicate key in a flow mapping" "pins head" "duplicate mapping key" "$(printf 'jobs:\n  ci: {uses: %s, uses: %s}\n' "$REV@$S" "$REV@$T")"
reject "two spellings of uses" "pins head" "two spellings of uses" $'jobs:\n  ci:\n    uses: '"$REV@$S"$'\n    USES: '"$REV@$T"$'\n'
reject "key that is not a scalar" "pins head" "mapping key that is not a scalar" $'? [a, b]\n: c\n'
reject "key that is a mapping" "pins head" "mapping key that is not a scalar" $'{a: b}: c\n'
reject "uses holding a sequence" "pins head" "uses that is not a scalar" $'jobs:\n  ci:\n    uses: ['"$REV@$S"$']\n'
reject "uses holding a mapping" "pins head" "uses that is not a scalar" $'jobs:\n  ci:\n    uses: {a: b}\n'
reject "two documents" "pins head" "more than one YAML document" $'a: 1\n---\nb: 2\n'
reject "YAML directive" "pins head" "YAML directive" $'%YAML 1.1\n---\na: 1\n'
reject "TAG directive" "pins head" "YAML directive" $'%TAG !e! tag:example.com,2000:\n---\na: 1\n'
reject "syntax error" "pins head" "not valid YAML" $'a: [\n'
reject "tab indentation" "pins head" "not valid YAML" $'a:\n\tb: 1\n'
reject "unclosed quote" "pins head" "not valid YAML" $'a: "b\n'
printf 'a: 1\n\0b: 2\n' | LC_ALL=C ruby "$LOADER" pins head > "$TMP/out" 2> "$TMP/err"; status=$?
if [ "$status" -eq 1 ] && [[ "$(<"$TMP/err")" == "pin-loader: not valid YAML"* ]]; then echo "PASS: NUL byte"; else echo "FAIL: NUL byte ($status: $(<"$TMP/err"))"; failed=1; fi
reject "invalid UTF-8" "pins head" "not valid YAML" "$(printf 'a: \xff\n')"
accept "input of exactly 1 MiB" "pins head" "" "$(head -c 1048575 /dev/zero | tr '\0' 'x')"$'\n'
reject "oversized input" "pins head" "larger than" "$(head -c 1048577 /dev/zero | tr '\0' 'x')"
reject "an error in shape mode" shape "not valid YAML" $'a: [\n'
run_loader "pins" ""
if [ "$status" -eq 1 ] && [[ "$err" == *usage* ]]; then echo "PASS: a missing or unknown mode is a usage error"; else echo "FAIL: a missing or unknown mode is a usage error ($status: $err)"; failed=1; fi

# --- shape: the document with each canonical pin ref replaced by a placeholder -----------------------
accept "shape replaces the ref" shape "[[\"jobs\",[[\"ci\",[[\"uses\",\".github/workflows/pr-review.yml@__SHIPYARD_PIN__\"]]]]]]" "$(job "$REV@$S")"
same_shape "shape ignores which pin it is" "$(job "$REV@$S")" "$(job "$REV@$T")" same
same_shape "shape ignores comments and quoting" "$(job "$REV@$S")" "$(job "\"$REV@$T\" # moved")" same
same_shape "shape sees the workflow behind the pin" "$(job "$REV@$S")" "$(job "hwhh/shipyard/.github/workflows/pr-ci.yml@$S")" differ
same_shape "shape sees another repository's ref" "$(job "actions/checkout@v4")" "$(job "actions/checkout@v5")" differ
same_shape "shape sees any other value" "$(printf 'name: a\n'; job "$REV@$S")" "$(printf 'name: b\n'; job "$REV@$S")" differ
same_shape "shape sees a pin-looking line inside a script" \
  $'jobs:\n  ci:\n    run: |\n      uses: '"$REV@$S"$'\n' $'jobs:\n  ci:\n    run: |\n      uses: '"$REV@$T"$'\n' differ
same_shape "shape sees a pin-looking value under another key" "$(printf 'x: %s\n' "$REV@$S")" "$(printf 'x: %s\n' "$REV@$T")" differ
same_shape "shape sees key order" $'a: 1\nb: 2\n' $'b: 2\na: 1\n' differ
same_shape "shape sees sequence order" $'- a\n- b\n' $'- b\n- a\n' differ
accept "shape of an empty document" shape "null" ""

exit "$failed"

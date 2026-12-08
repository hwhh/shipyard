#!/usr/bin/env bash
# scripts/rollout-target.sh against fixture Shipyard histories and canary checkouts.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/shipyard-rollout-stage-test.XXXXXX")
trap 'rm -rf -- "$TEST_ROOT"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

failed=0
RC=0
run() { # ARGS...: runs rollout-target.sh, leaving the status in RC and its output in out and err
  RC=0
  bash "$ROOT/scripts/rollout-target.sh" "$@" > "$TEST_ROOT/out" 2> "$TEST_ROOT/err" || RC=$?
}
check() { # NAME COMMAND...
  local name=$1
  shift
  "$@" || { echo "FAIL: $name (status $RC)" >&2; sed 's/^/  out: /' "$TEST_ROOT/out" >&2; sed 's/^/  err: /' "$TEST_ROOT/err" >&2; failed=1; }
}
status_is() { [ "$RC" -eq "$1" ]; }
out_is() { [ "$(cat "$TEST_ROOT/out")" = "$1" ]; }
err_has() { grep -qF -- "$1" "$TEST_ROOT/err"; }
refused() { # NAME CAUSE: exit 1 naming the cause, no SHA printed
  check "$1: exit 1" status_is 1
  check "$1: names the cause" err_has "$2"
  check "$1: prints no SHA" out_is ''
}

# --- fixture Shipyard: main moves through consumer-relevant and Shipyard-only commits ---
sy=$TEST_ROOT/shipyard
git init -q -b main "$sy"
change() { # MESSAGE PATH...: commits a change to each PATH, prints the commit
  local message=$1 path
  shift
  for path in "$@"; do mkdir -p "$sy/$(dirname "$path")"; echo "$message" >> "$sy/$path"; done
  git -C "$sy" add -A
  git -C "$sy" -c user.name=t -c user.email=t@example.com commit -qm "$message"
  git -C "$sy" rev-parse HEAD
}
BASE=$(change base .github/workflows/pr-ci.yml)
RELEVANT=$(change relevant .github/workflows/pr-ci.yml)
MIXED=$(change mixed tests/other.sh templates/consumer-review.yml)
change local-only docs/SETUP.md tests/deep/case.sh 'cmd/ci-build-worker/x/main.go' \
  templates/shipyard-pool.service scripts/rollout-consumers.sh scripts/rollout-target.sh \
  scripts/update-shipyard-pins.sh scripts/stage-deploy-release.sh > /dev/null
TAIL=$(change tail README.md tests/tail.sh)
change host scripts/ci-box-host.sh > /dev/null
DOCS=$(change docs-tests AGENTS.md docs/NEW_PROOF.md tests/fixtures/new/case.tsv)
git -C "$sy" update-ref refs/remotes/origin/main "$DOCS"
git -C "$sy" checkout -q -b side "$BASE"
SIDE=$(change side .github/workflows/pr-ci.yml)
git -C "$sy" checkout -q main
export SHIPYARD_GIT=$sy

# k1: canary-target
run canary-target --current "$BASE"
check "canary-target: newest consumer-relevant commit" out_is "$MIXED"
check "canary-target: exit 0" status_is 0
run canary-target --current "$RELEVANT"
check "canary-target: a later relevant path counts" out_is "$MIXED"
run canary-target --current "$MIXED"
check "canary-target: only Shipyard-only paths and the rollout scripts since the pin: exit 0" status_is 0
check "canary-target: ...prints no SHA" out_is ''
check "canary-target: ...says up to date" err_has 'up to date'
run canary-target --current "$TAIL"
check "canary-target: only a docs+tests-only commit since the pin: up to date" err_has 'up to date'
check "canary-target: only a docs+tests-only commit since the pin: no SHA" out_is ''
run canary-target --current "$TAIL"
check "canary-target: a runner-host script commit is not consumer-relevant: no SHA" out_is ''
run canary-target --current "$DOCS"
check "canary-target: at origin/main: up to date" err_has 'up to date'
check "canary-target: at origin/main: no SHA" out_is ''

run canary-target --current main
refused "canary-target: pin not a SHA" 'not a full 40-character'
run canary-target --current 4444444444444444444444444444444444444444
refused "canary-target: pin not a commit" 'not a commit'
run canary-target --current "$SIDE"
refused "canary-target: pin not on origin/main" 'not reachable from origin/main'
run canary-target
refused "canary-target: no pin" 'usage:'
git clone -q --depth 2 "file://$sy" "$TEST_ROOT/shallow"
SHIPYARD_GIT=$TEST_ROOT/shallow run canary-target --current "$TAIL"
refused "canary-target: shallow checkout" 'shallow'
git -C "$sy" update-ref -d refs/remotes/origin/main
run canary-target --current "$BASE"
refused "canary-target: no origin/main" 'origin/main is unavailable'
git -C "$sy" update-ref refs/remotes/origin/main "$DOCS"

# The target always descends from the pin, also when merges bring history in from either side.
merged=$TEST_ROOT/merged
git init -q -b main "$merged"
merge() { # MESSAGE BRANCH: merges BRANCH into the checked-out branch with a merge commit, prints it
  git -C "$merged" -c user.name=t -c user.email=t@example.com merge -q --no-ff -m "$1" "$2"
  git -C "$merged" rev-parse HEAD
}
FORK=$(sy=$merged change fork .github/workflows/pr-ci.yml)
PIN=$(sy=$merged change pin docs/a.md)
git -C "$merged" checkout -q -b relevant-side "$FORK"
sy=$merged change side-change .github/workflows/pr-ci.yml > /dev/null
git -C "$merged" checkout -q main
SIDE_MERGE=$(merge side-merge relevant-side)
sy=$merged change after docs/b.md > /dev/null
git -C "$merged" update-ref refs/remotes/origin/main HEAD
SHIPYARD_GIT=$merged run canary-target --current "$PIN"
check "canary-target: a side-branch change merged after the pin yields its merge commit" out_is "$SIDE_MERGE"
# The pin itself arrived from a side branch; the relevant change is on the first-parent line before it.
git -C "$merged" checkout -q -b pin-side "$FORK"
SIDE_PIN=$(sy=$merged change side-pin docs/c.md)
git -C "$merged" checkout -q -b mainline "$FORK"
sy=$merged change mainline .github/workflows/pr-ci.yml > /dev/null
PIN_MERGE=$(merge pin-merge pin-side)
git -C "$merged" update-ref refs/remotes/origin/main HEAD
SHIPYARD_GIT=$merged run canary-target --current "$SIDE_PIN"
check "canary-target: a pin merged in from a side branch yields the merge that brings in later changes" \
  out_is "$PIN_MERGE"

# k2: canary-pin
canary=$TEST_ROOT/canary
wf=$canary/.github/workflows
mkdir -p "$wf"
caller() { printf 'jobs:\n  %s:\n    uses: hwhh/shipyard/.github/workflows/%s.yml@%s\n' "$1" "$1" "$2"; }
caller pr-ci "$RELEVANT" > "$wf/pr.yml"
{ caller pr-review "$RELEVANT"; printf '  checkout:\n    runs-on: x\n    steps:\n      - uses: actions/checkout@v4\n'; } > "$wf/review.yaml"
run canary-pin "$canary"
check "canary-pin: the single pin" out_is "$RELEVANT"
check "canary-pin: exit 0" status_is 0
mkdir "$TEST_ROOT/bin"
# A find that lists one good file, then fails, in either output format.
cat > "$TEST_ROOT/bin/find" <<SH
#!/bin/sh
case " \$* " in *" -print0 "*) printf '%s\\0' "$wf/pr.yml" ;; *) printf '%s\\n' "$wf/pr.yml" ;; esac
exit 1
SH
chmod +x "$TEST_ROOT/bin/find"
PATH=$TEST_ROOT/bin:$PATH run canary-pin "$canary"
refused "canary-pin: a failed workflow listing" "cannot list $wf"

caller bug-sweep "$MIXED" > "$wf/sweep.yml"
run canary-pin "$canary"
refused "canary-pin: two Shipyard SHAs" "$wf/sweep.yml"
caller bug-sweep main > "$wf/sweep.yml"
run canary-pin "$canary"
refused "canary-pin: @main" "$wf/sweep.yml"
caller bug-sweep 4444444444444444444444444444444444444444 > "$wf/sweep.yml"
run canary-pin "$canary"
refused "canary-pin: ref absent from Shipyard history" "$wf/sweep.yml"
caller bug-sweep "$SIDE" > "$wf/sweep.yml"
run canary-pin "$canary"
refused "canary-pin: ref off origin/main" "$wf/sweep.yml"
printf 'x: &a hwhh/shipyard/.github/workflows/pr-ci.yml@%s\njobs:\n  ci:\n    uses: *a\n' "$RELEVANT" > "$wf/sweep.yml"
run canary-pin "$canary"
refused "canary-pin: a file the strict loader cannot read" "$wf/sweep.yml"
rm "$wf/sweep.yml" "$wf/pr.yml"
printf 'jobs:\n  checkout:\n    runs-on: x\n    steps:\n      - uses: actions/checkout@v4\n' > "$wf/review.yaml"
run canary-pin "$canary"
refused "canary-pin: no Shipyard call" "$wf: no hwhh/shipyard"
run canary-pin "$TEST_ROOT/missing"
refused "canary-pin: no workflows directory" "$TEST_ROOT/missing/.github/workflows"

[ "$failed" -eq 0 ] || exit 1
echo "consumer rollout stage tests passed"

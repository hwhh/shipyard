#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
export GITHUB_ACTION_PATH="$root/.github/actions/restore-build-source"
action="$GITHUB_ACTION_PATH/action.yml"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
export RUNNER_TEMP="$tmp" GITHUB_OUTPUT="$tmp/output"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_COMMITTER_NAME=test GIT_AUTHOR_EMAIL=t@example.org GIT_COMMITTER_EMAIL=t@example.org
location=$(ruby -ryaml -e 'puts YAML.safe_load(STDIN.read).fetch("runs").fetch("steps").fetch(0).fetch("run")' < "$action")
restore=$(ruby -ryaml -e '
  steps = YAML.safe_load(STDIN.read).fetch("runs").fetch("steps")
  download = steps.fetch(1)
  abort "download must be pinned and same-run only" unless download.fetch("uses").match?(%r{\Aactions/download-artifact@[0-9a-f]{40}\z}) &&
    download.fetch("with") == {"artifact-ids" => "${{ inputs.artifact_id }}", "merge-multiple" => true, "path" => "${{ steps.location.outputs.dir }}/download"}
  puts steps.fetch(2).fetch("run")
' < "$action")

reject() {
  if "$@" > "$tmp/rejection.log" 2>&1; then echo "Expected rejection" >&2; exit 1; fi
}
for id in '' '1,2' '0' '1e2'; do
  reject env ARTIFACT_ID="$id" bash -c "$location"
done
ARTIFACT_ID=42 bash -c "$location"
stage=$(sed -n 's/^dir=//p' "$GITHUB_OUTPUT")
mkdir "$stage/download"
git init -q "$tmp/project"
echo old > "$tmp/project/project"
git -C "$tmp/project" add .
git -C "$tmp/project" commit -qm base
printf '#!/bin/sh\necho restored\n' > "$tmp/project/gradlew"
chmod +x "$tmp/project/gradlew"
ln -s gradlew "$tmp/project/build"
git -C "$tmp/project" add .
git -C "$tmp/project" commit -qm selected
git -C "$tmp/project" tag -a -m release 0.3.0
CHECKOUT_SHA=$(git -C "$tmp/project" rev-parse HEAD)
export CHECKOUT_SHA TAG=0.3.0
mkdir "$tmp/producer"
bare="$tmp/producer/source.git"
git init --template= -q --bare --initial-branch=source "$bare"
git -C "$bare" fetch -q --no-tags --depth=1 --no-write-fetch-head "file://$tmp/project" HEAD:refs/heads/source refs/tags/0.3.0:refs/tags/0.3.0
git -C "$bare" bundle create "$tmp/source.bundle" refs/heads/source refs/tags/0.3.0
PAYLOAD_SHA256=$(shasum -a 256 "$tmp/source.bundle" | cut -d' ' -f1)
export PAYLOAD_SHA256

# A different run's ID yields no payload in this isolated same-run download.
cd "$stage"
reject bash -c "$restore"
cp "$tmp/source.bundle" download/source.bundle
echo tampered >> download/source.bundle
reject bash -c "$restore"
cp "$tmp/source.bundle" download/source.bundle
reject env CHECKOUT_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa bash -c "$restore"
reject env TAG=v0.3.0 bash -c "$restore"
# Each restore works in the new directory created by its location step.
ARTIFACT_ID=43 bash -c "$location"
stage=$(sed -n 's/^dir=//p' "$GITHUB_OUTPUT" | tail -1)
mkdir "$stage/download"
cp "$tmp/source.bundle" "$stage/download"
cd "$stage"
bash -c "$restore"
checkout=$(sed -n 's/^checkout_dir=//p' "$GITHUB_OUTPUT")
verified=$(sed -n 's/^bare_dir=//p' "$GITHUB_OUTPUT")
test "$(git -C "$checkout" rev-parse HEAD)" = "$CHECKOUT_SHA"
test "$(git -C "$verified" rev-list --all --count)" = 1
test "$(git -C "$verified" rev-parse refs/tags/0.3.0)" = "$(git -C "$tmp/project" rev-parse refs/tags/0.3.0)"
test -L "$checkout/build"
test "$("$checkout/build")" = restored

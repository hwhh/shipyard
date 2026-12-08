#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
node=$(command -v node || true)
node=${node:-${RUNNER_TEMP:-}/../../externals/node24/bin/node}
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
# shellcheck source=tests/fixtures/review-source-checkout.sh
source tests/fixtures/review-source-checkout.sh
stage_review_source "$PWD" "$tmp/release"
repo="$tmp/repo"
catalog=.github/review-references.json
mkdir -p "$tmp/bin" "$repo/.github/workflows" "$repo/review-groups"
git init -q --template= "$repo"
git -C "$repo" config user.name fixture
git -C "$repo" config user.email fixture@example.invalid
commit() { git -C "$repo" add . && git -C "$repo" commit -qm fixture && git -C "$repo" rev-parse HEAD; }
echo '- fixture/consumer' > "$repo/review-groups/fixture.yml"
empty=$(commit)
cp "$catalog" "$repo/$catalog"
base=$(commit)
echo private-canary > "$repo/README"
unrelated=$(commit)
jq '.[0].url |= sub("/github/docs/"; "/private-canary/docs/")' "$catalog" > "$repo/$catalog"
echo private-canary > "$repo/.github/workflows/private-canary.yml"
head=$(commit)
jq '.[0].url |= sub("github.com"; "example.invalid")' "$catalog" > "$repo/$catalog"
invalid=$(commit)

command -v git > "$tmp/git"
cat > "$tmp/bin/git" <<'GIT'
#!/usr/bin/env bash
set -eu
here=$(dirname "$0")/..
args=()
for arg in "$@"; do
  if [[ $arg == https://github.com/fixture/policy.git ]]; then arg="file://$here/repo"; fi
  args+=("$arg")
done
exec "$(cat "$here/git")" "${args[@]}"
GIT
cat > "$tmp/bin/curl" <<'CURL'
#!/usr/bin/env bash
set -eu
here=$(dirname "$0")/..
# The policy repository is resolved over the API with its own credential, before any reference request.
case ${!#} in
  https://api.github.com/repos/fixture/policy) printf '{"private":true,"full_name":"fixture/policy"}\n\n200'; exit ;;
  https://api.github.com/repos/fixture/policy/commits/HEAD) printf '%s\n\n200' "$(cat "$here/policy-head")"; exit ;;
esac
printf '%s\n' "$@" >> "$here/requests"
[[ ${1:-} == --disable && " $* " == *" --noproxy * "* && " $* " == *" --proto =https "* ]]
[[ " $* " != *' --location '* && " $* " != *' --header '* && -z $(cat) ]]
# Scrub job credentials, runner metadata and proxy settings before executing curl.
if env | cut -d= -f1 | grep -Eq '^(INPUT_|GITHUB_|HTTPS_PROXY|CURL_HOME)'; then exit 1; fi
cat "$here/response"
CURL
chmod +x "$tmp/bin/git" "$tmp/bin/curl"
printf '%s' "$empty" > "$tmp/policy-head"
source_url=$(jq -r '.[0].url' "$catalog")
raw_url=$(jq -r '.[0].url | sub("github.com"; "raw.githubusercontent.com") | sub("/blob/"; "/")' "$catalog")
prepare() {
  local runner history
  runner=$(mktemp -d "$tmp/runner.XXXXXX")
  history="$runner/history"
  manifest="$runner/review-context/manifest.json"
  jq -cn --arg base "$1" --arg head "$2" --arg body "private-canary https://example.invalid/private-canary $source_url?private-canary" \
    '{pull_request:{number:1,base:{sha:$base,repo:{full_name:"fixture/consumer"}},head:{sha:$head},title:$body,body:$body}}' > "$runner/event"
  jq -cn --arg base "$1" --arg head "$2" '{base_sha:$base,head_sha:$head,comments:[{kind:"inline",body:"https://example.invalid/private-canary"}]}' > "$history"
  : > "$tmp/requests"
  env -i PATH="$tmp/bin:$PATH" GITHUB_REPOSITORY=fixture/consumer GITHUB_WORKSPACE="$repo" GITHUB_OUTPUT="$runner/output" \
    RUNNER_TEMP="$runner" GITHUB_EVENT_PATH="$runner/event" "INPUT_HISTORY-PATH=$history" INPUT_POLICY-REPO=fixture/policy \
    INPUT_POLICY-TOKEN=fixture-policy INPUT_GITHUB-TOKEN=fixture-job HTTPS_PROXY=http://example.invalid CURL_HOME="$tmp" \
    "$node" "$tmp/release/.github/actions/review-source/source.cjs" > "$runner/log"
}
prepare "$empty" "$head"
jq -e '.official_references == []' "$manifest" >/dev/null
test ! -s "$tmp/requests"
prepare "$base" "$unrelated"
jq -e '.official_references == []' "$manifest" >/dev/null
test ! -s "$tmp/requests"
prepare "$invalid" "$invalid"
jq -e '.official_references == [{status:"unavailable",reason:"reference-catalog-unavailable"}]' "$manifest" >/dev/null
test ! -s "$tmp/requests"

printf 'public source text\n\n200' > "$tmp/response"
prepare "$base" "$head"
jq -e --arg url "$source_url" '.official_references | length == 1 and
  (.[0] | .url == $url and .status == "available" and .text_chunks == ["public source text\n"] and (.attribution | length) > 0)' "$manifest" >/dev/null
test "$(grep -Fxc "$raw_url" "$tmp/requests")" = 1
test "$(grep -Ec '^https?://' "$tmp/requests")" = 1
if grep -Eq 'private-canary|example.invalid' "$tmp/requests"; then exit 1; fi

printf 'untrusted redirect body\n302' > "$tmp/response"
prepare "$base" "$head"
jq -e --arg url "$source_url" '.official_references[0] | .url == $url and .status == "unavailable"
  and (has("text") or has("text_chunks") | not)' "$manifest" >/dev/null
# A successful HTTP response can still exceed the accepted document size.
printf '%24577s\n200' x > "$tmp/response"
prepare "$base" "$head"
jq -e '.official_references[0] | .status == "unavailable" and (has("text") or has("text_chunks") | not)' "$manifest" >/dev/null
echo 'official reference source and anonymous request boundaries passed'

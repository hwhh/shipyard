#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

if ! node="$(command -v node)"; then
  if [[ ${GITHUB_ACTIONS:-} == true && -n ${RUNNER_TEMP:-} ]]; then
    # RUNNER_TEMP is _work/_temp on the Shipyard CI runner.
    node="$RUNNER_TEMP/../../externals/node24/bin/node"
  fi
  if [[ ! -x "$node" ]]; then
    echo 'review source tests require Node.js' >&2
    exit 1
  fi
fi
real_git="$(command -v git)"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
# shellcheck source=tests/fixtures/review-source-checkout.sh
source tests/fixtures/review-source-checkout.sh
stage_review_source "$PWD" "$tmp/release"
helper="$tmp/release/.github/actions/review-source/source.cjs"
mkdir "$tmp/bin" "$tmp/runner" "$tmp/workspace"
repo="$tmp/workspace"
"$real_git" -C "$repo" init -q
"$real_git" -C "$repo" config user.name fixture
"$real_git" -C "$repo" config user.email fixture@example.com
mkdir -p "$repo/lattice/adapters" "$repo/lattice/log"
groups_path=review-groups
mkdir -p "$repo/$groups_path"
printf '%s\n' '- acme/lattice' '- other/unapproved' > "$repo/$groups_path/injected.yml"
printf 'def adapter():\n    return "base source"\n' > "$repo/lattice/adapters/codex.py"
printf 'unchanged entry\n' > "$repo/README"
"$real_git" -C "$repo" add .
"$real_git" -C "$repo" commit -qm base
base="$("$real_git" -C "$repo" rev-parse HEAD)"

printf 'def adapter():\n    return "head source"\n' > "$repo/lattice/adapters/codex.py"
printf '{"type":"item.completed","text":"Lattice source proof"}\n' > "$repo/lattice/log/session.jsonl"
"$node" -e 'process.stdout.write("x".repeat(16383) + "😀" + " tail\nsecond line\n")' > "$repo/schema.json"
# Git prints "<40-byte SHA>:a.po:1:" before the line. Split the emoji across the first page.
"$node" -e 'const before = Buffer.from("mixed needle Caf\xe9", "latin1");
  process.stdout.write(Buffer.concat([before, Buffer.alloc(16383 - (40 + ":a.po:1:".length) - before.length, 120), Buffer.from("😀\n")]));' > "$repo/a.po"
printf 'mixed needle caller\n' > "$repo/z-caller.py"
ln -s /etc/passwd "$repo/link"
mkdir "$repo/many" "$repo/a-assets"
dd if=/dev/zero of="$repo/a-assets/second" bs=1048576 count=10 2>/dev/null
for i in $(seq 1 25); do
  printf 'literal .* item %s\n' "$i" > "$repo/many/$i"
done
"$real_git" -C "$repo" add .
# The same blob at 16 paths exceeds the old 128 MiB tree budget without duplicating fixture data.
"$node" -e 'process.stdout.write("x".repeat(9 * 1024 * 1024) + "large-file tail\n")' > "$repo/big.txt"
"$real_git" -C "$repo" add big.txt
big="$("$real_git" -C "$repo" rev-parse :big.txt)"
for i in $(seq 1 15); do "$real_git" -C "$repo" update-index --add --cacheinfo "100644,$big,many/big-$i"; done
"$real_git" -C "$repo" update-index --add --cacheinfo "160000,$base,submodule"
"$real_git" -C "$repo" commit -qm head
head="$("$real_git" -C "$repo" rev-parse HEAD)"
"$real_git" -C "$repo" update-ref refs/pull/2/head "$head"
"$real_git" -C "$repo" update-ref refs/pull/3/head "$base"
# The action sees the head only as Git data; the working tree shows the base and a local edit.
"$real_git" -C "$repo" reset -q --hard "$base"
printf 'working tree only' > "$repo/lattice/adapters/codex.py"

policy="$tmp/policy"
"$real_git" init -q "$policy"
"$real_git" -C "$policy" config user.name fixture
"$real_git" -C "$policy" config user.email fixture@example.com
mkdir -p "$policy/$groups_path"
cp tests/fixtures/review-groups/*.yml "$policy/$groups_path/"
"$real_git" -C "$policy" add .
"$real_git" -C "$policy" commit -qm shipped-groups
shipped="$($real_git -C "$policy" rev-parse HEAD)"
printf '%s\n' '- acme/lattice' '- Acme/Private' '- acme/renamed' '- acme/malformed' '- acme/spare' '- acme/fifth' > "$policy/$groups_path/fixture.yml"
# The twin has exactly the same direct peers as Lattice without belonging to Lattice's group.
sed 's#^- acme/lattice$#- acme/twin#' "$policy/$groups_path/fixture.yml" > "$policy/$groups_path/twin.yml"
printf '%s\n' '- acme/private' '- legacy/context' > "$policy/$groups_path/Bridge group.yaml"
"$real_git" -C "$policy" add .
"$real_git" -C "$policy" commit -qm fixtures
policy_base="$($real_git -C "$policy" rev-parse HEAD)"
printf '%s\n' '- other/newly-added' >> "$policy/$groups_path/fixture.yml"
"$real_git" -C "$policy" commit -qam new-member
policy_head="$($real_git -C "$policy" rev-parse HEAD)"
printf '%s\n' '---' '- acme/lattice' '- other/unapproved' >> "$policy/$groups_path/fixture.yml"
"$real_git" -C "$policy" commit -qam multi-document
policy_invalid="$($real_git -C "$policy" rev-parse HEAD)"
rm "$policy/$groups_path/fixture.yml"
ln -s 'Bridge group.yaml' "$policy/$groups_path/fixture.yml"
"$real_git" -C "$policy" commit -qam symlink
policy_symlink="$($real_git -C "$policy" rev-parse HEAD)"

printf '%s\n' "$real_git" "$repo" "$base" "$head" "$policy" > "$tmp/fixture"
cat > "$tmp/bin/git" <<'GIT'
#!/usr/bin/env bash
set -euo pipefail
here="$(dirname "$0")/.."
{ read -r real_git; read -r repo; read -r _; read -r _; read -r policy; } < "$here/fixture"
args=()
for arg in "$@"; do
  if [[ "$arg" == https://github.com/* ]]; then
    printf 'git %s %s\n' "$arg" "${!#}" >> "$here/calls"
    case "$arg" in
      https://github.com/fixture/policy.git)
        # Require the dedicated policy credential and the default branch, then serve the commit under test.
        [[ "${GIT_CONFIG_VALUE_0:-}" == "Authorization: Basic $(printf %s x-access-token:fixture-policy | base64)" && "${!#}" =~ ^[0-9a-f]{40}$ ]]
        args+=("file://$policy")
        serve="$(cat "$here/policy-serves")" # empty: serve the requested commit
        continue ;;
      https://github.com/acme/private.git|https://github.com/acme/lattice.git|https://github.com/acme/spare.git|\
      https://github.com/acme/fifth.git|https://github.com/legacy/context.git|https://github.com/other/newly-added.git|\
      https://github.com/fixture/*.git) ;;
      *) exit 1 ;;
    esac
    expected=fixture-issued
    if [[ "${!#}" == refs/pull/* && $arg == "https://github.com/$(jq -r '.pull_request.base.repo.full_name | ascii_downcase' "$here/event").git" ]]; then
      expected=fixture-job
    fi
    [[ "${GIT_CONFIG_VALUE_0:-}" == "Authorization: Basic $(printf %s "x-access-token:$expected" | base64)" ]]
    args+=("file://$repo")
  else
    args+=("$arg")
  fi
done
[[ -z "${serve:-}" ]] || args[$((${#args[@]} - 1))]="$serve"
exec "$real_git" "${args[@]}"
GIT
cat > "$tmp/bin/curl" <<'CURL'
#!/usr/bin/env bash
set -euo pipefail
here="$(dirname "$0")/.."
{ read -r _; read -r _; read -r base; read -r head; } < "$here/fixture"
url="${!#}"
printf 'api %s\n' "$url" >> "$here/calls"
credential="$(cat)"
status=200
case "$url" in
  http://broker.example.test:8787/source/token|https://broker.example.test/source/token)
    if [[ "$credential" == 'Authorization: Bearer fixture-legacy' ]]; then
      printf '{"error":"source_identity_required"}\n403'; exit
    fi
    [[ $credential =~ ^Authorization:\ Bearer\ v1\.[1-9][0-9]*\.[A-Za-z0-9_-]+\.a{43}$ &&
       " $* " == *' --header @- '* && " $* " != *'v1.'* ]]
    while [[ $1 != --data-binary ]]; do shift; done
    jq -ec '.repositories | select(type == "array" and length > 0) | sort' <<< "$2" > "$here/scope"
    if [[ -e "$here/missing-policy-install" ]]; then
      status=403; printf '{"error":"installation_unavailable","repository":"Fixture/Policy"}'
    elif [[ -e "$here/missing-install" ]]; then
      status=403; printf '{"error":"installation_unavailable","repository":"acme/private"}'
    else
      printf '{"token":"fixture-issued"}'
    fi ;;
  https://api.github.com/repos/legacy/context)
    [[ "$credential" == 'Authorization: Bearer fixture-issued' ]]
    printf '{"private":true,"full_name":"Legacy/Context"}\n' ;;
  https://api.github.com/repos/acme/private)
    [[ "$credential" == 'Authorization: Bearer fixture-issued' ]]
    printf '{"private":true,"full_name":"Acme/Private"}\n' ;;
  https://api.github.com/repos/acme/renamed)
    printf '{"private":true,"full_name":"Acme/Elsewhere"}\n' ;;
  https://api.github.com/repos/acme/malformed)
    printf '{"private":true,"full_name":"Acme/Malformed"}\n' ;;
  https://api.github.com/repos/acme/malformed/commits/HEAD)
    printf 'invalid hash\n' ;;
  https://api.github.com/repos/fixture/policy)
    [[ "$credential" == 'Authorization: Bearer fixture-policy' ]]
    printf '{"private":true,"full_name":"fixture/policy"}\n' ;;
  https://api.github.com/repos/fixture/policy/commits/HEAD)
    [[ "$credential" == 'Authorization: Bearer fixture-policy' ]]
    cat "$here/policy-head"; echo ;;
  https://api.github.com/repos/*/commits/HEAD)
    [[ " $* " == *' --header Accept: application/vnd.github.sha '* ]]
    printf '%s\n' "$base" ;;
  'https://api.github.com/repos/acme/private/pulls?state=all&per_page=1')
    [[ "$credential" == 'Authorization: Bearer fixture-issued' ]]
    if [[ -e "$here/deny-pulls" ]]; then status=403; else printf '[]'; fi ;;
  https://api.github.com/repos/acme/private/pulls/20)
    [[ "$credential" == 'Authorization: Bearer fixture-issued' ]]; status=404 ;;
  https://api.github.com/repos/acme/private/pulls/*)
    [[ "$credential" == 'Authorization: Bearer fixture-issued' ]]
    printf '{"number":%s,"base":{"repo":{"full_name":"Acme/Private"}},"head":{"sha":"%s"}}\n' "${url##*/}" "$head" ;;
  https://api.github.com/repos/acme/lattice/pulls/2)
    lattice_token=fixture-issued
    if grep -q '"full_name":"Acme/Lattice"' "$here/event"; then lattice_token=fixture-job; fi
    [[ "$credential" == "Authorization: Bearer $lattice_token" ]]
    printf '{"number":2,"base":{"repo":{"full_name":"Acme/Lattice"}},"head":{"sha":"%s"}}\n' "$head" ;;
  https://api.github.com/repos/acme/lattice/pulls/7)
    printf '{"number":7,"base":{"repo":{"full_name":"Other/Repo"}},"head":{"sha":"%s"}}\n' "$head" ;;
  https://api.github.com/repos/acme/lattice|https://api.github.com/repos/acme/spare|https://api.github.com/repos/acme/fifth|\
  https://api.github.com/repos/other/newly-added|https://api.github.com/repos/fixture/*)
    [[ "$credential" == 'Authorization: Bearer fixture-issued' ]]
    printf '{"private":true,"full_name":"%s"}\n' "${url#https://api.github.com/repos/}" ;;
  *) exit 1 ;;
esac
printf '\n%s' "$status"
CURL
chmod +x "$tmp/bin/git" "$tmp/bin/curl"

fixture_identity() {
  "$node" -e 'const [repo, id] = process.argv.slice(1);
    process.stdout.write(["v1", id, Buffer.from(repo.toLowerCase()).toString("base64url"), "a".repeat(43)].join("."))' "$1" "$2"
}

prepare() {
  local own="$1" revision="$2" body="$3" context="${4:-}" policy_token="${5-fixture-policy}"
  local policy_slug="${6-fixture/policy}" id
  case "$own" in
    Acme/Lattice) id=501 ;; Acme/Twin) id=502 ;; Acme/Private) id=503 ;;
    fixture/alpha-app) id=504 ;; fixture/ungrouped) id=505 ;; *) return 1 ;;
  esac
  rm -rf "$tmp/runner/review-context" "$tmp/runner/review-source"
  : > "$tmp/calls"
  : > "$tmp/outputs"
  # The API reports `revision` as the policy default head. The remote's own HEAD is newer than it (a push in the
  # window), and the Git server returns the requested commit unless FIXTURE_POLICY_SERVES names another.
  printf '%s' "$revision" > "$tmp/policy-head"
  printf '%s' "${FIXTURE_POLICY_SERVES:-}" > "$tmp/policy-serves"
  mkdir -p "$tmp/runner/review-context" "$tmp/runner/pr-data"
  "$node" -e 'const [base, head, body, own, title] = process.argv.slice(1);
    console.log(JSON.stringify({pull_request:{number:1,base:{sha:base,repo:{full_name:own}},head:{sha:head},title,body}}));' \
    "$base" "$head" "$body" "$own" "${FIXTURE_TITLE:-}" > "$tmp/event"
  jq -cn --arg base "$base" --arg head "$head" --arg discussion "${FIXTURE_DISCUSSION:-}" \
    '{base_sha:$base,head_sha:$head,comments:[{kind:"inline",body:$discussion},{kind:"submission",body:null}],active_blockers:[],findings:[]}' \
    > "$tmp/runner/pr-data/review-history.json"
  env "SHIPYARD_REVIEW_BROKER_URL=${FIXTURE_BROKER_URL-http://broker.example.test:8787}" "INPUT_GITHUB-TOKEN=fixture-job" INPUT_CONTEXT-TOKEN=fixture-context "INPUT_CONTEXT-REPO=$context" \
    "INPUT_POLICY-REPO=$policy_slug" \
    "INPUT_BROKER-TOKEN=${BROKER_CREDENTIAL-$(fixture_identity "$own" "$id")}" "INPUT_POLICY-TOKEN=$policy_token" INPUT_RELATED-REPOS=other/unapproved,legacy/context \
    "INPUT_HISTORY-PATH=${FIXTURE_HISTORY-$tmp/runner/pr-data/review-history.json}" \
    "PATH=$tmp/bin:$PATH" GITHUB_REPOSITORY="$own" GITHUB_REPOSITORY_ID="${FIXTURE_REPO_ID-$id}" GITHUB_WORKSPACE="$repo" \
    GITHUB_OUTPUT="$tmp/outputs" GITHUB_EVENT_PATH="$tmp/event" RUNNER_TEMP="$tmp/runner" "$node" "$helper" > "$tmp/receipts"
}

context="$tmp/runner/review-context"
FIXTURE_TITLE='Other work in acme/private#24' FIXTURE_DISCUSSION='Also https://github.com/acme/private/pull/25' \
  prepare Acme/Lattice "$policy_base" $'See acme/private#23\nDepends-On: other/unapproved#9\nDepends-On: acme/lattice#1\nDepends-On: https://github.com/Acme/Private/pull/2\nDepends-On: acme/private#2\nDepends-On: acme/private#3\nDepends-On: acme/private#20\nDepends-On: #2\nDepends-On: acme/private#4\n'
test "$(cat "$tmp/scope")" = '["acme/fifth","acme/malformed","acme/private","acme/renamed","acme/spare"]'
receipts() { sed -n 's/^review-source //p' "$tmp/receipts" | jq -s "$1"; }
test "$(receipts 'any(.[]; .repository == "acme/private" and .kind == "pull" and .number == 2 and .code == "available" and .sha == "'"$head"'")')" = true
test "$(receipts 'any(.[]; .repository == "acme/private" and .kind == "default" and .code == "available" and .sha == "'"$base"'")')" = true
test "$(receipts 'any(.[]; .number == 3 and .code == "git-ref-mismatch" and (has("sha") | not))')" = true
test "$(receipts 'any(.[]; .number == 20 and .code == "pull-not-found")')" = true
if grep -rEq 'v1\.[0-9]+\.|fixture-(issued|context|job|policy)' "$tmp/runner/review-context" "$tmp/receipts" "$tmp/outputs"; then exit 1; fi
for key in manifest-path node-path helper-path; do grep -q "^$key=" "$tmp/outputs"; done
test "$(ls "$context")" = $'manifest.json\nmcp.json'
if grep -qE 'other/unapproved|legacy/context|/pulls/(1|4|23|24|25)$' "$tmp/calls"; then exit 1; fi
test "$(grep -c '^api https://api.github.com/repos/.*/pulls/[0-9]*$' "$tmp/calls")" = 4
grep -Fxq 'git https://github.com/acme/lattice.git refs/pull/2/head' "$tmp/calls"
grep -q 'github.com/acme/private.git refs/pull/2/head' "$tmp/calls"
grep -Fxq "git https://github.com/fixture/policy.git $policy_base" "$tmp/calls"
grep -Fxq 'api https://api.github.com/repos/fixture/policy/commits/HEAD' "$tmp/calls"

caller_blob="$("$real_git" -C "$repo" rev-parse "$head:z-caller.py")"
"$node" - "$context" "$head" "$base" "$repo/.git/objects/${caller_blob:0:2}/${caller_blob:2}" <<'JS'
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const [root, head, base, callerBlob] = process.argv.slice(2);
const json = file => JSON.parse(fs.readFileSync(file));
const { trees, omissions } = json(path.join(root, 'manifest.json'));
const entry = tree => trees.find(t => t.tree === tree);
assert.deepEqual(omissions, ['dependency-link-limit', 'pull-link-limit']);
assert.equal(entry('pull/other/unapproved/9').reason, 'outside-allowlist');
assert.equal(entry('related/acme/private').sha, base);
assert.equal(entry('pull/acme/private/3').sha, head); // API head moved before fetch.
assert.equal(entry('pull/acme/private/3').status, 'unavailable');
assert.equal(entry('pull/acme/private/20').status, 'unavailable');

const { mcpServers } = json(path.join(root, 'mcp.json'));
assert.deepEqual(Object.keys(mcpServers), ['shipyard']);
const { command, args } = mcpServers.shipyard;
assert.equal(command, '/usr/bin/env');
assert.deepEqual(args.slice(0, 2), ['-i', 'PATH=/usr/bin:/bin']);
assert.equal(args[2], process.execPath);
assert.equal(args[4], 'serve');
assert.equal(args[5], path.join(path.dirname(fs.realpathSync(root)), 'review-source/index.json'));
for (const { dir } of json(args[5])) {
  assert.doesNotMatch(fs.readFileSync(path.join(dir, 'config'), 'utf8'), /credential|extraheader|fixture-|\[remote/i);
}
const request = (id, method, params) => ({ jsonrpc: '2.0', id, method, params });
const call = (id, tree, operation, value, extra = {}) =>
  request(id, 'tools/call', { name: 'source', arguments: { tree, operation, value, ...extra } });
function session(messages) {
  const input = messages.map(m => typeof m === 'string' ? m : JSON.stringify(m)).join('\n') + '\n';
  const run = spawnSync(command, args, { input, encoding: 'utf8', env: {
    PATH: '/invalid', GIT_DIR: '/invalid', GIT_CONFIG_COUNT: '1', GIT_CONFIG_KEY_0: 'core.bare', GIT_CONFIG_VALUE_0: 'false',
  } });
  assert.equal(run.status, 0, run.stderr);
  return run.stdout.trimEnd().split('\n').map(line => JSON.parse(line));
}

const [init, list, ...replies] = session([
  request(1, 'initialize', { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'fixture', version: '1' } }),
  request(undefined, 'notifications/initialized'), request(2, 'tools/list'),
  call(3, 'head', 'read', 'lattice/adapters/codex.py'), call(4, 'base', 'read', 'lattice/adapters/codex.py'),
  call(5, 'related/acme/private', 'read', 'lattice/adapters/codex.py'),
  call(6, 'pull/acme/private/2', 'read', 'lattice/adapters/codex.py'),
  call(7, 'head', 'search', '.*'), call(8, 'head', 'list', 'lattice'),
  call(9, 'head', 'read', 'big.txt', { offset: 9 * 1024 * 1024 }),
  call(10, 'head', 'read', 'schema.json'), call(11, 'head', 'search', 'literal-that-is-absent'),
  call(12, 'head', 'list', ':(glob)**'), call(13, 'head', 'search', '-e'),
  call(14, 'related/acme/fifth', 'read', 'lattice/adapters/codex.py'),
]);
assert.equal(init.result.protocolVersion, '2025-06-18');
assert.deepEqual(list.result.tools.map(t => t.name), ['source']);
function page(reply) {
  assert.ok(!reply.result.isError, reply.result.content[0].text);
  return JSON.parse(reply.result.content[0].text);
}
const [h, b, related, pull, matches, listing, big, first, absent, glob, dash, fifth] = replies.map(page);
assert.equal(h.sha, head); assert.match(h.text, /head source/);
assert.equal(b.sha, base); assert.match(b.text, /base source/);
assert.equal(related.sha, base); assert.equal(related.text, b.text);
assert.equal(fifth.sha, base); assert.equal(fifth.text, b.text);
assert.equal(pull.sha, head); assert.equal(pull.text, h.text);
assert.match(matches.text, /many\/1:1:literal \.\* item 1/);
assert.match(matches.text, /many\/25:1:literal \.\* item 25/);
assert.equal(listing.text, 'lattice/adapters/codex.py\nlattice/log/session.jsonl\n');
assert.equal(big.text, 'large-file tail\n');
assert.equal(absent.text, ''); assert.equal(glob.text, ''); assert.equal(dash.text, '');
assert.equal(first.nextOffset, 16383);
const [second] = session([call(14, 'head', 'read', 'schema.json', { offset: first.nextOffset })]).map(page);
assert.equal(first.text + second.text, 'x'.repeat(16383) + '😀 tail\nsecond line\n');
assert.equal(second.nextOffset, null);

const mixed = offset => page(session([call(15, 'head', 'search', 'mixed needle', { offset })])[0]);
const initial = mixed(0);
assert.equal(initial.nextOffset, 16383);
const final = mixed(initial.nextOffset);
assert.equal(final.nextOffset, null);
assert.match(initial.text, /:a\.po:1:mixed needle Caf�x+$/);
assert.equal(final.text, `😀\n${head}:z-caller.py:1:mixed needle caller\n`);

const [malformed, unknown, ...denials] = session([
  '{', request(1, 'tools/call', { name: 'shell', arguments: {} }),
  call(2, 'missing', 'list', ''), call(3, 'pull/other/unapproved/9', 'list', ''),
  call(4, 'head', 'read', '../fixture'), call(5, 'head', 'read', '.git/config'),
  call(6, 'head', 'read', '/etc/passwd'), call(7, 'head', 'read', 'link'),
  call(8, 'head', 'read', 'submodule'), call(9, 'head', 'read', 'a-assets/second'),
  call(10, 'head', 'exec', 'git status'), call(11, 'head', 'search', ''),
  call(12, 'head', 'read', 'README', { offset: -1 }), call(13, 'head', 'read', 'README', { dir: '/' }),
  call(14, 'head', 'read', 'a.po'),
]);
assert.equal(malformed.error.code, -32700); assert.equal(unknown.error.code, -32602);
for (const reply of denials) assert.equal(reply.result.isError, true, JSON.stringify(reply));

// Git grep can exit 0 with some matches or 1 with none when an object is missing.
fs.renameSync(callerBlob, callerBlob + '.missing');
const incomplete = session(['head source', 'literal-that-is-absent', 'mixed needle'].map((value, i) => call(i, 'head', 'search', value)));
fs.renameSync(callerBlob + '.missing', callerBlob);
assert.deepEqual(incomplete.map(reply => reply.result.isError === true), [true, true, true]);
JS

# A context alias and a link cannot grant access through an overlapping group. Unavailable peers
# do not hide the caller's own source or PRs.
prepare Acme/Lattice "$policy_base" $'Depends-On: https://elsewhere.invalid/acme/private/pull/2\nDepends-On: legacy/context#2\nDepends-On: acme/lattice#2\nDepends-On: acme/lattice#7' legacy/context
if grep -qE 'legacy/context|elsewhere.invalid|refs/pull/7/head|acme/renamed/commits|git https://github.com/acme/malformed\.git' "$tmp/calls"; then exit 1; fi
"$node" - "$context/manifest.json" "$head" <<'JS'
const assert = require('node:assert/strict');
const [file, head] = process.argv.slice(2);
const { trees, omissions } = JSON.parse(require('node:fs').readFileSync(file));
const entry = tree => trees.find(t => t.tree === tree);
assert.equal(entry('repo').reason, 'outside-allowlist');
assert.equal(entry('pull/acme/lattice/2').sha, head);
assert.equal(entry('pull/acme/lattice/2').status, 'available');
assert.equal(entry('pull/legacy/context/2').reason, 'outside-allowlist');
for (const id of ['related/acme/renamed', 'related/acme/malformed', 'pull/acme/lattice/7']) {
  assert.equal(entry(id).status, 'unavailable');
}
assert.deepEqual(omissions, ['invalid-dependency-link']);
JS

assert_read() {
  "$node" - "$context/mcp.json" "$1" "$2" "$3" <<'JS'
const assert = require('node:assert/strict');
const fs = require('node:fs');
const { spawnSync } = require('node:child_process');
const [config, tree, sha, text] = process.argv.slice(2);
const { command, args } = JSON.parse(fs.readFileSync(config)).mcpServers.shipyard;
const input = JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'tools/call', params: {
  name: 'source', arguments: { tree, operation: 'read', value: 'lattice/adapters/codex.py' },
} });
const run = spawnSync(command, args, { input: input + '\n', encoding: 'utf8' });
assert.equal(run.status, 0, run.stderr);
const { result } = JSON.parse(run.stdout);
if (!sha) {
  assert.equal(result.isError, true);
} else {
  assert.ok(!result.isError, result.content[0].text);
  const page = JSON.parse(result.content[0].text);
  assert.equal(page.sha, sha);
  assert.ok(page.text.includes(text));
}
JS
}

# Links in the title, prose and captured discussion use the same scope and immutable Git checks.
FIXTURE_TITLE='See acme/lattice#2' \
  FIXTURE_DISCUSSION='Compare [peer revision](https://github.com/Acme/Private/pull/2/files#private-note). See #6, https://github.com/acme/lattice/pull/1, https://github.com/acme/private/issues/5, https://github.com/legacy/context/pull/11, https://example.invalid/acme/private#12, https://github.com.example.invalid/acme/private/pull/13, https://example.invalid/?source=(https://github.com/acme/private/pull/14) and https://github.com/acme/private/pull/15.txt.' \
  prepare Acme/Lattice "$policy_base" 'See [peer question](https://github.com/acme/private/pull/20?source=private-note#issuecomment-3).'
assert_read pull/acme/lattice/2 "$head" 'head source'
assert_read pull/acme/private/2 "$head" 'head source'
assert_read related/acme/private "$base" 'base source'
test "$(receipts 'any(.[]; .number == 20 and .code == "pull-not-found")')" = true
test "$(grep -c '^api https://api.github.com/repos/.*/pulls/[0-9]*$' "$tmp/calls")" = 3
if grep -Eq 'private-note|example.invalid|legacy/context' "$tmp/calls" "$tmp/receipts" "$context/manifest.json"; then exit 1; fi

# Prefer the explicit GitHub pull URL when shorthand could identify an issue or use the link budget.
FIXTURE_TITLE='See acme/private#71, acme/private#72, acme/private#73 and acme/private#74.' \
  FIXTURE_DISCUSSION='See https://github.com/acme/private/pull/2#issuecomment-19' \
  prepare Acme/Lattice "$policy_base" ''
assert_read pull/acme/private/2 "$head" 'head source'
test "$(grep -c '^api https://api.github.com/repos/.*/pulls/[0-9]*$' "$tmp/calls")" = 4
if grep -q '/pulls/74$' "$tmp/calls"; then exit 1; fi

reject_history() {
  if FIXTURE_HISTORY="$1" prepare Acme/Lattice "$policy_base" 'Depends-On: acme/private#2' > "$tmp/history-log" 2>&1; then
    echo 'accepted invalid captured review history' >&2; exit 1
  fi
  grep -Fxq 'Review source preparation failed.' "$tmp/history-log"
  test ! -s "$tmp/outputs" && test ! -s "$tmp/calls"
}
history="$tmp/runner/pr-data/review-history.json"
jq --arg stale "$base" '.head_sha = $stale' "$history" > "$tmp/runner/pr-data/stale.json"
jq --arg stale "$head" '.base_sha = $stale' "$history" > "$tmp/runner/pr-data/retargeted.json"
jq '.comments[0].body = 42' "$history" > "$tmp/runner/pr-data/malformed.json"
reject_history "$tmp/runner/pr-data/stale.json"
reject_history "$tmp/runner/pr-data/retargeted.json"
reject_history "$tmp/runner/pr-data/malformed.json"
reject_history "$tmp/runner/pr-data/missing.json"

# Reverse the caller and use the legacy name as an alias for a group peer.
prepare Acme/Private "$policy_base" 'Depends-On: Acme/Lattice#2' Acme/Lattice
assert_read repo "$base" 'base source'
assert_read pull/acme/lattice/2 "$head" 'head source'
assert_read related/legacy/context "$base" 'base source'

# Exactly one YAML file separates these revisions. The default head the API reports decides which policy is read.
test "$("$real_git" -C "$policy" diff --name-only "$policy_base" "$policy_head")" = "$groups_path/fixture.yml"
prepare Acme/Lattice "$policy_base" '' other/newly-added
assert_read repo '' ''
if grep -q 'other/newly-added' "$tmp/calls"; then exit 1; fi
prepare Acme/Lattice "$policy_head" '' other/newly-added
assert_read repo "$base" 'base source'

# Exercise shipped membership without keeping a second inventory. Unknown consumers still have their own source.
prepare fixture/alpha-app "$shipped" 'Depends-On: fixture/BetaApp#2'
assert_read related/fixture/alpha-kit "$base" 'base source'
assert_read pull/fixture/betaapp/2 '' ''
if grep -qi 'betaapp' "$tmp/calls"; then exit 1; fi
prepare fixture/ungrouped "$shipped" 'Depends-On: fixture/alpha-kit#2' fixture/alpha-kit
assert_read head "$head" 'head source'
assert_read base "$base" 'base source'
assert_read repo '' ''
assert_read pull/fixture/alpha-kit/2 '' ''
test "$(cat "$tmp/calls")" = "api https://api.github.com/repos/fixture/policy
api https://api.github.com/repos/fixture/policy/commits/HEAD
git https://github.com/fixture/policy.git $shipped"

# A failed exact-scope mint keeps peer reads optional, preserves own linked PRs and never falls back.
touch "$tmp/missing-install"
prepare Acme/Lattice "$policy_base" $'Depends-On: acme/private#2\nDepends-On: acme/lattice#2'
test "$(receipts 'any(.[]; .kind == "grant" and .repository == "acme/private" and .code == "installation-unavailable")')" = true
if grep -q 'github.com/repos/acme/private' "$tmp/calls"; then exit 1; fi
assert_read pull/acme/lattice/2 "$head" 'head source'
rm "$tmp/missing-install"
# The grant covers the policy repository too, so its missing installation is named as such.
touch "$tmp/missing-policy-install"
prepare Acme/Lattice "$policy_base" 'Depends-On: acme/private#2'
test "$(receipts 'any(.[]; .kind == "grant" and .repository == "fixture/policy" and .code == "installation-unavailable")')" = true
rm "$tmp/missing-policy-install"
BROKER_CREDENTIAL=fixture-legacy prepare Acme/Lattice "$policy_base" 'Depends-On: acme/private#2'
test "$(receipts 'any(.[]; .kind == "grant" and .code == "source-identity-required")')" = true
if grep -Eq 'source/token|github.com/repos/acme/private' "$tmp/calls"; then exit 1; fi
BROKER_CREDENTIAL='' prepare Acme/Lattice "$policy_base" 'Depends-On: acme/private#2'
if grep -Eq 'source/token|github.com/repos/acme/private' "$tmp/calls"; then exit 1; fi
assert_read head "$head" 'head source'
touch "$tmp/deny-pulls"
prepare Acme/Lattice "$policy_base" 'Depends-On: acme/private#20'
test "$(receipts 'any(.[]; .number == 20 and .code == "pull-list-access-unavailable")')" = true
assert_read related/acme/private "$base" 'base source'
rm "$tmp/deny-pulls"

# Each caller's own configured identity can mint exactly this same group. A secret copied
# from the other caller would otherwise produce a false successful stored-credential receipt.
prepare Acme/Twin "$policy_base" 'Depends-On: acme/private#2'
test "$(cat "$tmp/scope")" = '["acme/fifth","acme/malformed","acme/private","acme/renamed","acme/spare"]'
assert_read pull/acme/private/2 "$head" 'head source'
for credential in "$(fixture_identity acme/twin 502)" "$(fixture_identity acme/twin 501)" "$(fixture_identity acme/lattice 502)"; do
  BROKER_CREDENTIAL="$credential" prepare Acme/Lattice "$policy_base" $'Depends-On: acme/private#2\nDepends-On: acme/lattice#2'
  if grep -Eq 'source/token|github.com/repos/acme/private' "$tmp/calls"; then
    echo 'swapped origin identity reached the broker or private peer' >&2; exit 1
  fi
  test "$(receipts 'any(.[]; .kind == "grant" and .code == "invalid-origin-identity")')" = true
  assert_read pull/acme/lattice/2 "$head" 'head source'
  assert_read pull/acme/private/2 '' ''
done

FIXTURE_REPO_ID='' prepare Acme/Lattice "$policy_base" 'Depends-On: acme/private#2'
test "$(receipts 'any(.[]; .kind == "grant" and .code == "invalid-origin-identity")')" = true
if grep -Eq 'source/token|github.com/repos/acme/private' "$tmp/calls"; then exit 1; fi

# The broker origin is required configuration: unset or malformed values make no request and grant nothing.
for bad in '' 'ftp://broker.example.test:8787' 'http://user:pw@broker.example.test:8787' 'http://broker.example.test:8787/source' \
    'http://broker.example.test:8787/' 'http://broker.example.test:8787?x=1' 'http://broker.example.test :8787' 'broker.example.test:8787'; do
  FIXTURE_BROKER_URL="$bad" prepare Acme/Lattice "$policy_base" 'Depends-On: acme/private#2'
  test "$(receipts 'any(.[]; .kind == "grant" and .code == "review-broker-unavailable")')" = true
  if grep -Eq 'source/token|github.com/repos/acme/private|broker.example' "$tmp/calls"; then
    echo "request made for broker URL '$bad'" >&2; exit 1
  fi
  assert_read head "$head" 'head source'
done
FIXTURE_BROKER_URL=https://broker.example.test prepare Acme/Lattice "$policy_base" 'Depends-On: acme/private#2'
test "$(cat "$tmp/scope")" = '["acme/fifth","acme/malformed","acme/private","acme/renamed","acme/spare"]'

# Missing, unavailable and malformed policy all close preparation before any project fetch.
reject_policy() {
  if prepare Acme/Lattice "$1" 'Depends-On: acme/private#2' acme/private "${2-fixture-policy}" "${3-fixture/policy}" > "$tmp/policy-log" 2>&1; then
    echo 'accepted invalid group policy' >&2
    exit 1
  fi
  grep -Fxq 'Review source preparation failed.' "$tmp/policy-log"
  test ! -s "$tmp/outputs"
  if grep -q 'acme/private' "$tmp/calls"; then exit 1; fi
}
reject_policy ''
reject_policy "$policy_base" ''
reject_policy "$policy_base" fixture-policy ''
reject_policy "$policy_base" fixture-policy 'not-a-slug'
reject_policy "$policy_base" fixture-policy 'fixture/../policy'
reject_policy 0000000000000000000000000000000000000000
# The Git server returns a different commit than the API resolved as the default head.
FIXTURE_POLICY_SERVES="$policy_head" reject_policy "$policy_base"
reject_policy "$policy_invalid"
reject_policy "$policy_symlink"

echo 'pinned Git source preparation and native MCP queries passed'

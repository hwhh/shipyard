#!/usr/bin/env bash
# The REVIEW ROUTER, CLAUDE AUTH, REVIEW LEASE, CODEX VERDICT, REVIEW MERGE and REVIEW SIZING blocks of pr-review.yml: the
# router and the lease against a fake curl standing in for the broker, the Codex verdict check and the merge
# against files and step outcomes, the sizing against a real git repo. ROUTER_SCRIPT, CLAUDE_AUTH_SCRIPT, LEASE_SCRIPT,
# VERDICT_SCRIPT, MERGE_SCRIPT and SIZING_SCRIPT override the extracted blocks (tests/review-gate-mutations.sh).
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORKFLOW="${WORKFLOW_FILE:-$ROOT/.github/workflows/pr-review.yml}"
TMP="$(mktemp -d)"
MH=$TMP/m/home LH=$TMP/l/home
# The broker is the review environment's SHIPYARD_REVIEW_BROKER_URL. The blocks must accept exactly what
# scripts/setup-review-environment.sh accepts for it (checked against its own rule below): http(s)://host[:port].
BROKER=http://192.0.2.1:8787
GOOD_URLS=(http://192.0.2.1:8787 https://broker.example.test http://broker.example.test:8787 http://localhost:1 http://198.51.100.9:65535
  'http://[::1]:8787' http://a http://0.0.0.0:80 http://ci-broker.internal.example.test:8787)
BAD_URLS=('' https:// ftp://192.0.2.1:8787 192.0.2.1:8787 http://192.0.2.1: http://h:8787/ http://h:8787/usage 'http://h:8787 ' 'http://h:8787?x=1'
  http://h:8787#f http://u@h:8787 http://u:p@h:8787 http://h:0 http://h:08787 http://h:65536 http://h:99999 http://h:123456
  http://-h:8787 http://h-:8787 'http://h h:8787' http://.h: HTTP://h:8787 http://h/x:8787 'http://[::1' http://h:8787:8787)
# setup_accepts URL: the rule of scripts/setup-review-environment.sh, taken from that file itself
eval "$(grep -E '^(broker_url_re=|broker_url_ok\(\) )' "$ROOT/scripts/setup-review-environment.sh")"
setup_accepts() { broker_url_ok "$1"; }
trap 'rm -rf "$TMP"' EXIT
failed=0

block() { # VAR NAME: the override in VAR, else the block extracted from the workflow
  local var="$1" name="$2" file
  if [ -n "${!var:-}" ]; then echo "${!var}"; return; fi
  file="$TMP/$var.sh"
  bash "$ROOT/scripts/extract-inline-block.sh" "$WORKFLOW" "$name" > "$file" || { echo "FAIL: cannot extract the $name block" >&2; return 1; }
  echo "$file"
}
result() { # NAME OK DETAIL
  if [ "$2" = 1 ]; then echo "PASS: $1"; else echo "FAIL: $1 ($3)"; failed=1; fi
}
# output KEY FILE: the value of KEY in a GITHUB_OUTPUT file (multi-line values via their delimiter)
output() {
  awk -v key="$1" '
    in_value && $0 == delim { exit }
    in_value { print; next }
    index($0, key "<<") == 1 { delim = substr($0, length(key) + 3); in_value = 1; next }
    index($0, key "=") == 1 { print substr($0, length(key) + 2); exit }
  ' "$2"
}

# --- sizing ------------------------------------------------------------------------------------
run_sizing() {
  local SIZING REPO BASE
  SIZING="$(block SIZING_SCRIPT 'REVIEW SIZING')" || exit 1
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
  REPO="$TMP/repo"
  git init -q "$REPO"
  seq 300 > "$REPO/big.txt"
  git -C "$REPO" add -A && git -C "$REPO" commit -qm base
  BASE="$(git -C "$REPO" rev-parse HEAD)"

  lines_in() { mkdir -p "$(dirname "$REPO/$1")"; seq "$2" > "$REPO/$1"; }
  # size NAME WANT_TIER WANT_LINES WANT_FILES WANT_BUMP: commits the work tree on top of the base and sizes it
  size() {
    local want="$2 $3 $4 $5" got status
    git -C "$REPO" add -A && git -C "$REPO" commit -qm "$1" --allow-empty
    : > "$TMP/size.out"
    (cd "$REPO" && BASE_SHA="$BASE" HEAD_SHA="$(git rev-parse HEAD)" GITHUB_OUTPUT="$TMP/size.out" bash "$SIZING") > "$TMP/size.log" 2>&1
    status=$?
    got="$(for k in tier lines files bump; do output "$k" "$TMP/size.out"; done | paste -sd' ' -)"
    result "sizing: $1" "$([ "$status" -eq 0 ] && [ "$got" = "$want" ] && [ "$(wc -l < "$TMP/size.out" | tr -d ' ')" = 4 ] && echo 1)" \
      "status $status, want '$want', got '$got': $(tail -n 2 "$TMP/size.log")"
    git -C "$REPO" reset -q --hard "$BASE"
    git -C "$REPO" clean -qfdx
  }
  many() { local i; for i in $(seq "$1"); do lines_in "src/f$i.txt" "${2:-1}"; done; }

  lines_in src/a.txt 200; size "200 lines is small" small 200 1 none
  lines_in src/a.txt 201; size "201 lines is medium" medium 201 1 none
  many 8; size "8 files is small" small 8 8 none
  many 9; size "9 files is medium" medium 9 9 none
  lines_in src/a.txt 750; lines_in src/b.txt 750; size "1500 lines is medium" medium 1500 2 none
  lines_in src/a.txt 750; lines_in src/b.txt 751; size "1501 lines is large" large 1501 2 none
  many 40; size "40 files is medium" medium 40 40 none
  many 41; size "41 files is large" large 41 41 none
  seq 99 > "$REPO/big.txt"; size "deleted lines count" medium 201 1 none
  lines_in src/a.txt 200; printf '\000\001\002' > "$REPO/blob.bin"; size "a binary file counts 0 lines" small 200 2 none
  lines_in .github/workflows/x.yml 1; size "a .github path bumps" medium 1 1 github
  lines_in src/UserAuth.ts 1; size "an auth path bumps, any case" medium 1 1 sensitive-name
  lines_in docs/SECURITY.md 1; size "a security path bumps" medium 1 1 sensitive-name
  lines_in db/Migrations/1.rb 1; size "a migration path bumps" medium 1 1 sensitive-name
  lines_in db/schema.sql 1; size "a .sql file bumps" medium 1 1 sql
  lines_in deploy/Dockerfile.prod 1; size "a Dockerfile bumps" medium 1 1 dockerfile
  lines_in Dockerfile.d/readme 1; size "a Dockerfile directory does not" small 1 1 none
  lines_in $'src/x\nauth' 1; size "a path with a newline is read whole" medium 1 1 sensitive-name
  lines_in src/auth.ts 201; size "a bump raises medium to large" large 201 1 sensitive-name
  lines_in .github/a.yml 1501; size "a bump keeps large" large 1501 1 github
  lines_in src/a.txt 1; lines_in db/schema.sql 1; lines_in src/auth.ts 1; size "the first rule is reported" medium 3 3 sql
  (cd "$REPO" && BASE_SHA="$BASE" HEAD_SHA=0000000000000000000000000000000000000000 GITHUB_OUTPUT="$TMP/size.out" bash "$SIZING") > /dev/null 2>&1
  result "sizing: an unknown commit fails" "$([ $? -ne 0 ] && echo 1)" "exit 0"
}

HEAD=0123456789abcdef0123456789abcdef01234567

run_verdict() {
  local VERDICT_CHECK VALIDATOR BASE FINDING history_id
  VERDICT_CHECK="$(block VERDICT_SCRIPT 'CODEX VERDICT')" || exit 1
  VALIDATOR="$(block VALIDATOR_SCRIPT 'REVIEW VERDICT VALIDATOR')" || exit 1

  FINDING='{"fingerprint":"null-deref","severity":"blocking","path":"src/a.ts","line":3,"body":"MARK body"}'
  BASE=abcdef0123456789abcdef0123456789abcdef01
  mkdir -p "$TMP/v/pr-data"
  jq -cn --arg base "$BASE" --arg head "$HEAD" '{base_sha:$base,head_sha:$head,active_blockers:[]}' > "$TMP/v/pr-data/review-history.json"
  history_id="$(sha256sum < "$TMP/v/pr-data/review-history.json" | cut -d' ' -f1)"
  cp "$VALIDATOR" "$TMP/v/check-review-verdict.sh"
  # mkverdict FILTER: a valid Codex verdict for this comparison, changed by FILTER ($f is one valid finding).
  mkverdict() {
    jq -cn --arg sha "$HEAD" --arg base "$BASE" --arg id "$history_id" --argjson f "$FINDING" '
      {sha:$sha, base_sha:$base, history_id:$id, dispositions:[], summary:"MARK ok", findings:[$f]} | '"$1"
  }
  # codex_verdict NAME WANT CONTENT [ENV=VALUE...]: WANT produced or discarded; CONTENT - for no verdict file
  codex_verdict() {
    local name="$1" want="$2" status got
    rm -f "$TMP/v/codex-verdict.json"
    [ "$3" = - ] || printf '%s' "$3" > "$TMP/v/codex-verdict.json"
    shift 3
    : > "$TMP/v/out"
    env RUNNER_TEMP="$TMP/v" GITHUB_OUTPUT="$TMP/v/out" HEAD_SHA="$HEAD" BASE_SHA="$BASE" CODEX_EXIT=0 "$@" bash "$VERDICT_CHECK" > "$TMP/v/log" 2>&1
    status=$?
    got="$(output produced "$TMP/v/out")"
    if [ "$want" = produced ]; then
      result "codex verdict: $name" "$([ "$status" -eq 0 ] && [ "$got" = true ] && echo 1)" "status $status: $(tail -n 2 "$TMP/v/log")"
    else
      result "codex verdict: $name" "$([ "$status" -ne 0 ] && [ ! -s "$TMP/v/out" ] && ! grep -q MARK "$TMP/v/log" && echo 1)" "status $status, produced '$got': $(tail -n 2 "$TMP/v/log")"
    fi
  }
  v() { codex_verdict "$1" "$2" "$(mkverdict "$3")" "${@:4}"; }

  v "a valid verdict" produced .
  v "a stale history permits fallback" discarded '.history_id = ("f" * 64)'
  v "no findings" produced '.findings = []'
  v "a 1000-character summary" produced '.summary = "a" * 1000'
  v "25 findings" produced '.findings = [range(25) as $i | $f | .fingerprint = "fp-\($i)"]'
  v "an 80-character fingerprint" produced '.findings[0].fingerprint = "a" + "b" * 79'
  v "a nit" discarded '.findings[0].severity = "nit"'
  v "a 500-character path" produced '.findings[0].path = "a" * 500'
  v "line 1" produced '.findings[0].line = 1'
  v "a 4000-character body" produced '.findings[0].body = "b" * 4000'
  v "Codex exited 1" discarded . CODEX_EXIT=1
  v "Codex timed out (124)" discarded . CODEX_EXIT=124
  codex_verdict "no verdict file" discarded -
  codex_verdict "an empty verdict file" discarded ''
  codex_verdict "not JSON" discarded 'MARK not json'
  codex_verdict "two objects" discarded "$(mkverdict .) $(mkverdict .)"
  codex_verdict "an array" discarded "[$(mkverdict .)]"
  v "another commit" discarded '.sha = "1123456789abcdef0123456789abcdef01234567"'
  v "no sha" discarded 'del(.sha)'
  v "a 1001-character summary" discarded '.summary = "a" * 1001'
  v "no summary" discarded 'del(.summary)'
  v "a numeric summary" discarded '.summary = 1'
  v "26 findings" discarded '.findings = [range(26) as $i | $f | .fingerprint = "fp-\($i)"]'
  v "findings not an array" discarded '.findings = {}'
  v "a finding that is not an object" discarded '.findings = ["MARK"]'
  v "duplicate fingerprints" discarded '.findings = [$f, ($f | .line = 4)]'
  for fp in ab Ab-c -abc abc_d 'abc d' "a$(printf 'b%.0s' $(seq 80))"; do
    v "fingerprint '${fp:0:12}' (${#fp} characters)" discarded ".findings[0].fingerprint = \"$fp\""
  done
  v "a numeric fingerprint" discarded '.findings[0].fingerprint = 123'
  v "severity major" discarded '.findings[0].severity = "major"'
  v "severity Blocking" discarded '.findings[0].severity = "Blocking"'
  v "an empty path" discarded '.findings[0].path = ""'
  v "a 501-character path" discarded '.findings[0].path = "a" * 501'
  v "a numeric path" discarded '.findings[0].path = 5'
  v "line 0" discarded '.findings[0].line = 0'
  v "line 1.5" discarded '.findings[0].line = 1.5'
  v "line \"3\"" discarded '.findings[0].line = "3"'
  v "an empty body" discarded '.findings[0].body = ""'
  v "a 4001-character body" discarded '.findings[0].body = "b" * 4001'
  v "no body" discarded '.findings[0] |= del(.body)'

  jq '.active_blockers = ["null-deref"]' "$TMP/v/pr-data/review-history.json" > "$TMP/history"
  mv "$TMP/history" "$TMP/v/pr-data/review-history.json"
  history_id="$(sha256sum < "$TMP/v/pr-data/review-history.json" | cut -d' ' -f1)"
  v "an unassessable blocker permits fallback" discarded '.findings = [] | .summary = "null-deref needs the missing retry call path."'
  v "an upheld active blocker is a complete verdict" produced '.dispositions = [{fingerprint:"null-deref",decision:"upheld",reason:"Still reachable."}]'
}

# A sizing mutant cannot change the results of the other review blocks.
if [ -n "${SIZING_SCRIPT:-}" ]; then
  run_sizing
  exit "$failed"
fi

# Only the verdict checks invoke these two blocks. A normal run exercises every section.
if [[ -n "${VERDICT_SCRIPT:-}${VALIDATOR_SCRIPT:-}" && -z "${ROUTER_SCRIPT:-}${MERGE_SCRIPT:-}${LEASE_SCRIPT:-}${CLAUDE_AUTH_SCRIPT:-}" ]]; then
  run_verdict
  exit "$failed"
fi

ROUTER="$(block ROUTER_SCRIPT 'REVIEW ROUTER')" || exit 1
CLAUDE_AUTH="$(block CLAUDE_AUTH_SCRIPT 'CLAUDE AUTH')" || exit 1
LEASE="$(block LEASE_SCRIPT 'REVIEW LEASE')" || exit 1
MERGE="$(block MERGE_SCRIPT 'REVIEW MERGE')" || exit 1

# --- router ------------------------------------------------------------------------------------
mkdir -p "$TMP/bin"
cat > "$TMP/bin/curl" <<'CURL'
#!/usr/bin/env bash
# Fake curl: records argv and stdin, writes $FAKE_BODY to the -o file and prints $FAKE_STATUS for -w (000 when
# it exits $FAKE_CURL_EXIT). With $FAKE_STATUSES (space-separated) the nth call prints the nth status, the last
# one repeating. A lease with FAKE_SLOT_WINDOW="start end" is busy outside that interval.
printf '%s\n' "$@" > "$FAKE_DIR/curl.args"
printf '%s\n' "$@" >> "$FAKE_DIR/curl.allargs"
cat > "$FAKE_DIR/curl.stdin"
calls=$(($(cat "$FAKE_DIR/curl.count" 2> /dev/null || echo 0) + 1))
echo "$calls" > "$FAKE_DIR/curl.count"
out=""
while [ $# -gt 0 ]; do [ "$1" != -o ] || out="$2"; shift; done
cp "$FAKE_BODY" "$out" # a failed transfer can still leave a body behind
ls -ld "$(dirname "$out")" "$out" | cut -c1-10 > "$FAKE_DIR/curl.modes"
if [ "${FAKE_CURL_EXIT:-0}" != 0 ]; then printf 000; exit "$FAKE_CURL_EXIT"; fi
status="${FAKE_STATUS:-200}"
if [ -n "${FAKE_STATUSES:-}" ]; then
  read -ra statuses <<< "$FAKE_STATUSES"
  i=$((calls - 1))
  [ "$i" -lt "${#statuses[@]}" ] || i=$((${#statuses[@]} - 1))
  status="${statuses[$i]}"
fi
if [ -n "${FAKE_SLOT_WINDOW:-}" ]; then
  read -r opens closes <<< "$FAKE_SLOT_WINDOW"
  if (( FAKE_ELAPSED < opens || FAKE_ELAPSED >= closes )); then status=409; fi
fi
printf '%s' "$status"
CURL
chmod +x "$TMP/bin/curl"
FUTURE=4102444800 # 2100-01-01
TOKEN=0123456789abcdef0123456789abcdef
# Synthetic fixtures assembled from components to exercise the production credential format.
SETUP_TOKEN="$(printf '%s-%s-%s-%s' sk ant oat01 Fixture_Claude_Review_0123456789abcdefghijklmnopqrstuvwxyz)"
identity() { printf 'v1.%s.%s.%s' "$1" "$(printf '%s' "$2" | base64 | tr '+/' '\055_' | tr -d '=\n')" AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA; }
ORIGIN_TOKEN="$(identity 12345 hwhh/fixture)"
win() { printf '{"bucket":"b","kind":"weekly","state":"%s","usedPercent":%s,"resetsAt":%s}' "$1" "$2" "${3:-$FUTURE}"; }
quota() { printf '{"state":"reported","windows":[%s]}' "$1"; }
used() { quota "$(win reported "$1")"; }
usage() { printf '{"schema":1,"observedAt":"2026-11-05T00:00:00Z","providers":{"claude":{"quota":%s},"codex":{"quota":%s,"lease":{"held":false}}}}' "$1" "$2"; }

# Real commit history, no PR checkout. A base co-author must never count toward the PR.
route_repo="$TMP/route.git"
git init -q --bare --template= "$route_repo" || exit 1
tree="$(git -C "$route_repo" mktree < /dev/null)" || exit 1
route_commit() {
  git -C "$route_repo" -c user.name=Fixture -c user.email=fixture@example.invalid commit-tree "$tree" -m edit "$@"
}
codex_trailer="Co-authored-by: Codex <codex@users.noreply.github.com>"
claude_trailer="Co-authored-by: Claude Opus 5.5 <noreply@anthropic.com>"
route_base="$(route_commit -m "$codex_trailer")" || exit 1
route_head="$(route_commit -p "$route_base")" || exit 1

# run_router BODY [ENV=VALUE...]: runs the router with the broker answering BODY; sets $rstatus
run_router() {
  printf '%s' "$1" > "$TMP/body"
  shift
  : > "$TMP/route.out"
  : > "$TMP/summary"
  rm -f "$TMP/curl.args" "$TMP/curl.stdin"
  env PATH="$TMP/bin:$PATH" GITHUB_OUTPUT="$TMP/route.out" GITHUB_STEP_SUMMARY="$TMP/summary" \
    GIT_DIR="$route_repo" BASE_SHA="$route_base" HEAD_SHA="$route_head" EVENT_HEAD_REF=feature/ordinary \
    TIER=medium LINES=10 FILES=2 BUMP=none PROVIDERS= SHIPYARD_REVIEW_BROKER_TOKEN="$TOKEN" \
    FAKE_DIR="$TMP" FAKE_BODY="$TMP/body" FAKE_STATUS=200 FAKE_CURL_EXIT=0 SHIPYARD_REVIEW_BROKER_URL="$BROKER" "$@" \
    bash "$ROUTER" > "$TMP/route.log" 2>&1
  rstatus=$?
}
# route NAME WANT_FIRST WANT_SECOND WANT_LAST_RESORT BODY [ENV=VALUE...]
route() {
  local name="$1" want="$2 $3 $4" got
  shift 4
  run_router "$@"
  got="$(output first "$TMP/route.out") $(output second "$TMP/route.out") $(output last_resort "$TMP/route.out")"
  result "router: $name" "$([ "$rstatus" -eq 0 ] && [ "$got" = "$want" ] && echo 1)" "status $rstatus, want '$want', got '$got': $(tail -n 3 "$TMP/route.log")"
}
has() { result "$1" "$(grep -qF -- "$3" "$2" && echo 1)" "no '$3' in $(cat "$2")"; }
lacks() { result "$1" "$(grep -qF -- "$3" "$2" || echo 1)" "'$3' in $2"; }

calls() { cat "$TMP/curl.count" 2> /dev/null || echo 0; }

# --- Claude setup token ------------------------------------------------------------------------
# Use a body file so fixtures with trailing LF or NUL reach the actual byte validator.
run_claude_auth() {
  rm -rf "$TMP/c-auth" "$TMP/curl.args" "$TMP/curl.allargs" "$TMP/curl.stdin" "$TMP/curl.count" "$TMP/curl.modes"
  mkdir -p "$TMP/c-auth/temp" "$TMP/c-auth/home"
  : > "$TMP/c-auth/out"
  : > "$TMP/c-auth/env"
  env PATH="$TMP/bin:$PATH" GITHUB_OUTPUT="$TMP/c-auth/out" GITHUB_ENV="$TMP/c-auth/env" HOME="$TMP/c-auth/home" \
    RUNNER_TEMP="$TMP/c-auth/temp" FAKE_DIR="$TMP" FAKE_BODY="$TMP/claude-body" FAKE_STATUS=200 FAKE_CURL_EXIT=0 \
    GITHUB_REPOSITORY_ID=12345 GITHUB_REPOSITORY=Hwhh/Fixture SOURCE_NODE="$(command -v node)" \
    SHIPYARD_REVIEW_BROKER_TOKEN="$ORIGIN_TOKEN" SHIPYARD_REVIEW_BROKER_URL="$BROKER" "$@" \
    bash "$CLAUDE_AUTH" > "$TMP/c-auth/log" 2>&1
  astatus=$?
}
claude_auth() {
  local name="$1" want="$2" got
  shift 2
  run_claude_auth "$@"
  got="$(output token "$TMP/c-auth/out")"
  if [ "$want" = true ]; then
    result "Claude auth: $name" "$([ "$astatus" -eq 0 ] && [ "$got" = "$(cat "$TMP/claude-body")" ] &&
      [ "$(cat "$TMP/c-auth/log")" = "::add-mask::$got" ] && echo 1)" "token missing, changed or unmasked"
  else
    result "Claude auth: $name" "$([ "$astatus" -eq 0 ] && [ ! -s "$TMP/c-auth/out" ] &&
      grep -q '^::warning::no Claude credential: ' "$TMP/c-auth/log" && ! grep -qF -- "$SETUP_TOKEN" "$TMP/c-auth/log" && echo 1)" "credential refusal failed"
  fi
  result "Claude auth: $name cleans all staged files and exports no environment" \
    "$([ -z "$(ls -A "$TMP/c-auth/temp")" ] && [ -z "$(ls -A "$TMP/c-auth/home")" ] && [ ! -s "$TMP/c-auth/env" ] && echo 1)" "residual credential"
}
run_claude_auth_checks() {
  printf '%s' "$SETUP_TOKEN" > "$TMP/claude-body"
  claude_auth "valid response" true
  result "Claude auth: one broker call" "$([ "$(calls)" = 1 ] && echo 1)" "unexpected request count"
  has "Claude auth: correct broker endpoint" "$TMP/curl.args" "$BROKER/claude/token"
  has "Claude auth: explicit GET" "$TMP/curl.args" "GET"
  has "Claude auth: curl config disabled" "$TMP/curl.args" "--disable"
  has "Claude auth: bounded time" "$TMP/curl.args" "30"
  has "Claude auth: bounded body" "$TMP/curl.args" "4109"
  result "Claude auth: staged body and directory are owner-only" \
    "$([ "$(cat "$TMP/curl.modes")" = $'drwx------\n-rw-------' ] && echo 1)" "insecure staging"
  result "Claude auth: bearer only on stdin" "$([ "$(cat "$TMP/curl.stdin")" = "Authorization: Bearer $ORIGIN_TOKEN" ] &&
    ! grep -qF -- "$ORIGIN_TOKEN" "$TMP/curl.allargs" "$TMP/c-auth/out" "$TMP/c-auth/log" && echo 1)" "bearer missing or leaked"
  for status in 401 403 503 302; do claude_auth "HTTP $status refused" false FAKE_STATUS="$status"; done
  claude_auth "failed transfer with a body is refused" false FAKE_CURL_EXIT=7
  for body in '' BadGateway "${SETUP_TOKEN:0:35}" "$SETUP_TOKEN!" "$SETUP_TOKEN " " $SETUP_TOKEN"; do
    printf '%s' "$body" > "$TMP/claude-body"
    claude_auth "invalid token format" false
  done
  printf '%s\n' "$SETUP_TOKEN" > "$TMP/claude-body"
  claude_auth "trailing newline refused" false
  printf '%s\0' "$SETUP_TOKEN" > "$TMP/claude-body"
  claude_auth "NUL refused" false
  printf '%s%4096s' "$SETUP_TOKEN" '' | tr ' ' a > "$TMP/claude-body"
  claude_auth "oversize response refused" false
  printf '%s%4096s' "${SETUP_TOKEN:0:13}" '' | tr ' ' a > "$TMP/claude-body"
  claude_auth "maximum legal response" true
  printf '%s' "${SETUP_TOKEN:0:37}" > "$TMP/claude-body"
  claude_auth "minimum legal response" true
  printf '%s' "$SETUP_TOKEN" > "$TMP/claude-body"
  for bearer in '' "$TOKEN" "$(identity 54321 hwhh/fixture)" "$(identity 12345 hwhh/other)" "$ORIGIN_TOKEN!" "${ORIGIN_TOKEN%?}" "$ORIGIN_TOKEN"$'\n'; do
    claude_auth "shared, foreign or malformed identity refused" false SHIPYARD_REVIEW_BROKER_TOKEN="$bearer"
    result "Claude auth: refused identity sends no request" "$([ "$(calls)" = 0 ] && echo 1)" "unexpected broker request"
  done
  for bad in '' 012345 9007199254740992; do
    claude_auth "invalid repository ID refused" false GITHUB_REPOSITORY_ID="$bad"
    result "Claude auth: invalid repository ID sends no request" "$([ "$(calls)" = 0 ] && echo 1)" "unexpected broker request"
  done
  for bad in '' hwhh/other hwhh/..; do
    claude_auth "invalid repository slug refused" false GITHUB_REPOSITORY="$bad"
    result "Claude auth: invalid repository slug sends no request" "$([ "$(calls)" = 0 ] && echo 1)" "unexpected broker request"
  done
  for bad in "${BAD_URLS[@]}"; do
    claude_auth "invalid broker URL '$bad' refused" false SHIPYARD_REVIEW_BROKER_URL="$bad"
    result "Claude auth: invalid broker URL sends no request" "$([ "$(calls)" = 0 ] && echo 1)" "unexpected broker request"
  done
  for good in "${GOOD_URLS[@]}"; do
    claude_auth "valid broker URL '$good'" true SHIPYARD_REVIEW_BROKER_URL="$good"
    has "Claude auth: uses configured origin" "$TMP/curl.args" "$good/claude/token"
    has "Claude auth: no proxy" "$TMP/curl.args" "--noproxy"
    has "Claude auth: only configured protocol" "$TMP/curl.args" "=${good%%:*}"
    result "Claude auth: no redirect" "$(grep -qE '^-[A-Za-z]*L$|^--location' "$TMP/curl.args" || echo 1)" "curl follows redirects"
  done
}

# Auth mutants exercise only this block instead of rerunning the other provider suites.
if [ -n "${CLAUDE_AUTH_SCRIPT:-}" ]; then
  run_claude_auth_checks
  exit "$failed"
fi

prefer_claude="$(usage "$(used 10)" "$(used 50)")"
prefer_codex="$(usage "$(used 50)" "$(used 10)")"
route "Codex writer goes last despite having more quota" claude codex false "$prefer_codex" EVENT_HEAD_REF=codex/task
has "router: known writer in the job summary" "$TMP/summary" "- writer: codex"
has "router: known writer for the sticky" "$TMP/route.out" "writer=codex"
route "Claude writer goes last despite having more quota" codex claude false "$prefer_claude" EVENT_HEAD_REF=chunk/claude-task
route "disabled Codex leaves Claude" claude none false "$prefer_codex" EVENT_HEAD_REF=claude/task PROVIDERS=claude
route "exhausted Claude leaves Codex" codex none false "$(usage "$(used 100)" "$(used 10)")" EVENT_HEAD_REF=chunk/codex-task
route "an exhausted writer cannot be a fallback" codex none false "$(usage "$(used 100)" "$(used 10)")" EVENT_HEAD_REF=claude/task
route "a disabled writer cannot be a fallback" claude none false "$prefer_codex" EVENT_HEAD_REF=codex/task PROVIDERS=claude
route "disabled opposite and exhausted writer leave no reviewer" none none false "$(usage "$(used 100)" "$(used 10)")" EVENT_HEAD_REF=claude/task PROVIDERS=claude
route "unknown budgets keep the opposite first" codex claude true '{}' EVENT_HEAD_REF=claude-task

claude_commit="$(route_commit -p "$route_base" -m "$claude_trailer")"
follow_up="$(route_commit -p "$claude_commit")"
route "earlier Claude model trailer under an unmarked follow-up" codex claude false "$prefer_claude" HEAD_SHA="$follow_up"
codex_commit="$(route_commit -p "$route_base" -m "$codex_trailer")"
route "Codex trailer alone" claude codex false "$prefer_codex" HEAD_SHA="$codex_commit"
route "agreeing signals" claude codex false "$prefer_claude" HEAD_SHA="$codex_commit" EVENT_HEAD_REF=chunk/codex/task
merge_commit="$(route_commit -p "$route_head" -p "$codex_commit" -m "$claude_trailer")"
route "merge trailer ignored but second parent counted" claude codex false "$prefer_codex" HEAD_SHA="$merge_commit"

malformed="$(route_commit -p "$route_base" -m "$codex_trailer"$'\nexample in prose' \
  -m $'Co-authored-by: Claudette <noreply@anthropic.com>\nCo-authored-by: Codex <MARK@example.invalid>')"
for ref in Codex/task codex- chunk/claudette/task topic/claude-task 'topic/MARK$(touch $FAKE_DIR/MARK)'; do
  route "non-markers preserve quota order" claude codex false "$prefer_claude" HEAD_SHA="$malformed" EVENT_HEAD_REF="$ref"
done
has "router: unknown writer in the job summary" "$TMP/summary" "- writer: unknown"
has "router: unknown writer for the sticky" "$TMP/route.out" "writer=unknown"
result "router: hints remain data" "$([ ! -e "$TMP/MARK" ] && ! grep -q MARK "$TMP/route.log" "$TMP/route.out" "$TMP/summary" && echo 1)" "raw hint leaked or executed"

route "Codex branch and Claude trailer keep quota order" codex claude false "$prefer_codex" HEAD_SHA="$follow_up" EVENT_HEAD_REF=codex/task
has "router: mixed branch and trailer in the job summary" "$TMP/summary" "- writer: mixed"
has "router: mixed branch and trailer for the sticky" "$TMP/route.out" "writer=mixed"
both="$(route_commit -p "$claude_commit" -m "$codex_trailer")"
route "mixed trailers keep quota order" claude codex false "$prefer_claude" HEAD_SHA="$both"
has "router: mixed trailers for the sticky" "$TMP/route.out" "writer=mixed"
route "mixed trailers cannot enable a disabled provider" codex none false "$prefer_claude" HEAD_SHA="$both" PROVIDERS=codex

for bad in BASE_SHA= HEAD_SHA=HEAD BASE_SHA=--all HEAD_SHA=0000000000000000000000000000000000000000 HEAD_SHA="$tree"; do
  run_router "$prefer_claude" "$bad" EVENT_HEAD_REF=codex/task
  result "router: bad revision or failed walk blocks" "$([ "$rstatus" -ne 0 ] && [ ! -s "$TMP/route.out" ] && [ ! -e "$TMP/curl.args" ] && echo 1)" "routed without history"
done

route "headroom: least used first" codex claude false "$(usage "$(used 50)" "$(used 30)")"
route "headroom: Claude when it is less used" claude codex false "$(usage "$(used 30)" "$(used 50)")"
route "headroom tie goes to Claude whatever the kill-switch order" claude codex false "$(usage "$(used 40)" "$(used 40)")" PROVIDERS=codex,claude
route "headroom beats low" codex claude false "$(usage "$(used 90)" "$(used 10)")"
route "85% used is low" codex claude false "$(usage "$(used 85)" "$(used 84.9)")"
route "both low: least used first, last resort" codex claude true "$(usage "$(quota "$(win reported 10),$(win reported 90)")" "$(used 86)")"
check_usage() { result "router: $1" "$([ "$(output usage "$TMP/route.out")" = "$2" ] && echo 1)" "usage $(output usage "$TMP/route.out")"; }
check_usage "a low first is labelled low" low
route "a low opposite takes precedence over writer headroom" codex claude true "$(usage "$(used 10)" "$(used 90)")" EVENT_HEAD_REF=claude/task
check_usage "usage follows the preferred reviewer" low
route "low tie goes to Claude whatever the kill-switch order" claude codex true "$(usage "$(used 90)" "$(used 90)")" PROVIDERS=codex,claude
# states NAME WANT_CLAUDE WANT_CODEX: each provider's own state, whichever is routed first
states() {
  local got
  got="$(output claude_usage "$TMP/route.out") $(output codex_usage "$TMP/route.out")"
  result "router: $1" "$([ "$got" = "$2 $3" ] && echo 1)" "want '$2 $3', got '$got'"
}
route "Claude headroom, Codex low" claude codex false "$(usage "$(used 30)" "$(used 90)")"
states "Claude headroom, Codex low: each state" headroom low
route "Claude low, Codex unknown" claude codex true "$(usage "$(used 90)" '{"state":"unknown"}')"
states "Claude low, Codex unknown: each state" low unknown
route "the highest window decides" codex claude false "$(usage "$(quota "$(win reported 10),$(win reported 70)")" "$(used 60)")"
route "an unknown quota comes after headroom" codex claude false "$(usage '{"state":"unknown","reason":"leased"}' "$(used 60)")"
route "known low comes before unknown" codex claude true "$(usage '{"state":"unknown"}' "$(used 95)")"
states "Claude unknown, Codex low: each state" unknown low
route "an exhausted window is never routed" codex none true "$(usage "$(quota "$(win exhausted 100),$(win reported 5)")" "$(used 90)")"
route "100% used in a reported window is exhausted" codex none false "$(usage "$(used 100)" "$(used 20)")"
route "stale windows are ignored" claude codex false "$(usage "$(quota "$(win stale 99 1),$(win reported 10)")" "$(used 50)")"
route "only stale windows: unknown" codex claude false "$(usage "$(quota "$(win stale 10 1)")" "$(used 50)")"
# A model-scoped window (Fable's weekly limit, say) cannot establish the budget of the model a review runs.
swin() { printf '{"bucket":"s","kind":"weekly","state":"%s","usedPercent":%s,"resetsAt":%s,"scoped":true}' "$1" "$2" "$FUTURE"; }
route "a scoped window at 100% does not exhaust" claude codex false "$(usage "$(quota "$(swin exhausted 100),$(win reported 10)")" "$(used 50)")"
has "router: a scoped window leaves the max to the unscoped ones" "$TMP/summary" "- claude: headroom (max 10% used)"
has "router: the summary still lists a scoped window" "$TMP/summary" "  - s/weekly (scoped): exhausted 100% used"
route "a scoped window at 90% does not make low" claude codex false "$(usage "$(quota "$(swin reported 90),$(win reported 10)")" "$(used 50)")"
route "only scoped windows: unknown" codex claude false "$(usage "$(quota "$(swin reported 10)")" "$(used 50)")"
route "unknown windows are ignored" claude codex false "$(usage "$(quota '{"state":"unknown","reason":"null_window"},'"$(win reported 10)")" "$(used 50)")"
route "usedPercent \"12\" (a string) is unknown" codex claude false "$(usage "$(quota "$(win reported '"12"')")" "$(used 50)")"
route "usedPercent over 100 is unknown" codex claude false "$(usage "$(used 101)" "$(used 50)")"
route "negative usedPercent is unknown" codex claude false "$(usage "$(used -1)" "$(used 50)")"
route "a fractional resetsAt is unknown" codex claude false "$(usage "$(quota "$(win reported 10 1.5)")" "$(used 50)")"
route "a string resetsAt is unknown" codex claude false "$(usage "$(quota "$(win reported 10 '"4102444800"')")" "$(used 50)")"
route "a malformed exhausted window is unknown" codex claude false "$(usage "$(quota "$(win exhausted '"100"'),$(win reported 10)")" "$(used 50)")"
route "empty windows are unknown" codex claude false "$(usage '{"state":"reported","windows":[]}' "$(used 50)")"
route "missing windows are unknown" codex claude false "$(usage '{"state":"reported"}' "$(used 50)")"
route "a missing provider is unknown" codex claude false '{"schema":1,"providers":{"codex":{"quota":'"$(used 50)"'}}}'
route "non-object providers: both unknown" claude codex true '{"schema":1,"providers":[1,2]}'

route "both exhausted: none" none none false "$(usage "$(used 100)" "$(quota "$(win exhausted 100 4102444801)")")"
has "router: the reason names each reset" "$TMP/route.out" "reason=claude exhausted until 2100-01-01T00:00:00Z; codex exhausted until 2100-01-01T00:00:01Z"
has "router: no reviewer is an error" "$TMP/route.log" "::error::no reviewer available"
route "kill switch claude: Codex is never routed" claude none false "$(usage "$(used 50)" "$(used 10)")" PROVIDERS=claude
route "kill switch codex: Claude is never routed" codex none false "$(usage "$(used 10)" "$(used 50)")" PROVIDERS=codex
route "kill switch claude with Claude exhausted: none" none none false "$(usage "$(used 100)" "$(used 10)")" PROVIDERS=claude
has "router: a disabled provider is named in the reason" "$TMP/route.out" "reason=claude exhausted until 2100-01-01T00:00:00Z; codex disabled"
route "empty kill switch: both providers" codex claude false "$(usage "$(used 50)" "$(used 10)")" PROVIDERS=
for bad in gpt claude,claude codex,codex claude,codex,claude ' claude' 'claude ' Claude 'claude;codex' ','; do
  route "kill switch '$bad' is invalid" none none false "$(usage "$(used 10)" "$(used 10)")" "PROVIDERS=$bad"
  has "router: kill switch '$bad' names the variable" "$TMP/route.out" "reason=invalid SHIPYARD_REVIEW_PROVIDERS"
done

unknown_both() { route "$1" claude codex true "$2" "${@:3}"; check_usage "$1: usage unknown" unknown; }
unknown_both "broker HTTP 503: both unknown" "$(usage "$(used 10)" "$(used 10)")" FAKE_STATUS=503
unknown_both "curl error: both unknown" "$(usage "$(used 10)" "$(used 10)")" FAKE_CURL_EXIT=7
unknown_both "over 64 KiB: both unknown" "$(usage "$(used 10)" "$(used 10)" | sed 's/}$//'),\"pad\":\"$(head -c 66000 /dev/zero | tr '\0' a)\"}"
unknown_both "not an object: both unknown" '[]'
unknown_both "two objects: both unknown" "$(usage "$(used 10)" "$(used 10)") {}"
unknown_both "not JSON: both unknown" 'Bad Gateway'
unknown_both "schema 2: both unknown" "$(usage "$(used 10)" "$(used 10)" | sed 's/"schema":1/"schema":2/')"
unknown_both "schema \"1\": both unknown" "$(usage "$(used 10)" "$(used 10)" | sed 's/"schema":1/"schema":"1"/')"
unknown_both "no broker token: both unknown, Claude first whatever the kill-switch order" "$(usage "$(used 10)" "$(used 10)")" SHIPYARD_REVIEW_BROKER_TOKEN= PROVIDERS=codex,claude
states "no broker token: each state unknown" unknown unknown
result "router: no broker token, no broker call" "$([ ! -e "$TMP/curl.args" ] && echo 1)" "curl was called"

run_router "$(usage "$(used 10)" "$(used 20)")"
has "router: the bearer token goes on stdin" "$TMP/curl.stdin" "Authorization: Bearer $TOKEN"
lacks "router: the token is not on the command line" "$TMP/curl.args" "$TOKEN"
has "router: usage comes from the broker" "$TMP/curl.args" "$BROKER/usage"
has "router: the body is capped" "$TMP/curl.args" "65536"
has "router: the summary shows the tier and counts" "$TMP/summary" "- tier: medium (lines 10, files 2, bump: none)"
has "router: the summary shows the order" "$TMP/summary" "- order: claude, codex"
has "router: the summary shows each window" "$TMP/summary" "  - b/weekly: reported 10% used, resets 2100-01-01T00:00:00Z"
lacks "router: the token is not in the summary" "$TMP/summary" "$TOKEN"
lacks "router: the token is not in the outputs" "$TMP/route.out" "$TOKEN"

# The broker URL is checked before any request carries the token, by the rule setup enforces.
for url in "${GOOD_URLS[@]}"; do
  result "setup accepts the good broker URL '$url'" "$(setup_accepts "$url" && echo 1)" "setup refused it"
done
for url in "${BAD_URLS[@]}"; do
  result "setup refuses the bad broker URL '$url'" "$(setup_accepts "$url" || echo 1)" "setup accepted it"
done
for bad in "${BAD_URLS[@]}"; do
  run_router "$(usage "$(used 10)" "$(used 20)")" SHIPYARD_REVIEW_BROKER_URL="$bad"
  result "router: broker URL '$bad' fails closed with an error and no broker call" \
    "$([ "$rstatus" -ne 0 ] && grep -q '^::error::SHIPYARD_REVIEW_BROKER_URL is not' "$TMP/route.log" && [ ! -e "$TMP/curl.args" ] && [ ! -s "$TMP/route.out" ] && echo 1)" \
    "status $rstatus: $(tail -n 2 "$TMP/route.log")"
done
for good in "${GOOD_URLS[@]}"; do
  run_router "$(usage "$(used 10)" "$(used 20)")" SHIPYARD_REVIEW_BROKER_URL="$good"
  has "router: broker URL '$good' is used as is" "$TMP/curl.args" "$good/usage"
  has "router: broker URL '$good': no proxy" "$TMP/curl.args" "--noproxy"
  has "router: broker URL '$good': its own scheme only" "$TMP/curl.args" "=${good%%:*}"
  result "router: broker URL '$good': no redirects" "$(grep -qE '^-[A-Za-z]*L$|^--location' "$TMP/curl.args" || echo 1)" "curl follows redirects"
done

for tier in small medium large; do
  run_router "$(usage "$(used 10)" "$(used 20)")" "TIER=$tier"
  got="$(for k in claude_model claude_effort codex_model codex_effort; do output "$k" "$TMP/route.out"; done | paste -sd' ' -)"
  result "router: tier $tier uses Opus and Sol at xhigh" "$([ "$rstatus" -eq 0 ] && [ "$got" = 'claude-opus-5-5 xhigh gpt-6.1-sol xhigh' ] && echo 1)" "status $rstatus, got '$got'"
done
for bad in '' huge 'small '; do
  run_router "$(usage "$(used 10)" "$(used 20)")" "TIER=$bad"
  result "router: tier '$bad' fails closed" "$([ "$rstatus" -ne 0 ] && [ ! -s "$TMP/route.out" ] && echo 1)" "status $rstatus"
done

# --- merge -------------------------------------------------------------------------------------
VERDICT="{\"summary\":\"ok\",\"sha\":\"$HEAD\",\"findings\":[]}"
REFRESH=rt_ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789
LEASED=lt_zyxwvutsrqponmlkjihgfedcbaZYXWVUTSRQPONMLKJIHGFEDCBA9876543210
CLAUDE_EXECUTION="$TMP/m/temp/claude-execution-output.json"
MERGED_VERDICT="$TMP/m/temp/review-verdict.json"
auth() { printf '{"tokens":{"access_token":"at_%s","refresh_token":"%s","id_token":"id_%s","account_id":"acct"}}' "$2" "$1" "$2"; }

merge_reset() {
  rm -rf "$TMP/m"
  mkdir -p "$TMP/m/home" "$TMP/m/temp" "$TMP/m/bin"
}
# merge NAME WANT_STATUS WANT_PROVIDER [ENV=VALUE...]: the private verdict must match the selected reviewer.
merge() {
  local name="$1" want="$2" provider="$3" status got want_output
  shift 3
  rm -f "$MERGED_VERDICT"
  : > "$TMP/m/out"
  : > "$TMP/m/summary"
  env GITHUB_STEP_SUMMARY="$TMP/m/summary" PATH="$TMP/m/bin:$PATH" HOME="$TMP/m/home" RUNNER_TEMP="$TMP/m/temp" GITHUB_OUTPUT="$TMP/m/out" \
    CLAUDE_SETUP_TOKEN= CLAUDE_OUTCOME= CLAUDE_FILE= CODEX_OUTCOME= FALLBACK_OUTCOME= FALLBACK_FILE= "$@" \
    bash "$MERGE" > "$TMP/m/log" 2>&1
  status=$?
  got="$(cat "$TMP/m/out")"
  if [ "$want" -eq 0 ]; then
    if [ "$provider" = claude ]; then
      want_output="$(jq -c '.[-1].structured_output' "$CLAUDE_EXECUTION")"
    else
      want_output="$(cat "$TMP/m/temp/codex-verdict.json")"
    fi
    result "merge: $name" "$([ "$status" -eq 0 ] && [ "$got" = "provider=$provider" ] &&
      grep -qF -- "- reviewer: $provider" "$TMP/m/summary" &&
      [ -f "$MERGED_VERDICT" ] && [ "$(cat "$MERGED_VERDICT")" = "$want_output" ] &&
      [ "$(ls -l "$MERGED_VERDICT" | cut -c1-10)" = -rw------- ] && echo 1)" \
      "status $status, provider '$got': $(tail -n 2 "$TMP/m/log")"
  else
    result "merge: $name" "$([ "$status" -eq "$want" ] && [ ! -s "$TMP/m/out" ] && [ ! -e "$MERGED_VERDICT" ] &&
      grep -q '^::error::no review verdict: ' "$TMP/m/log" && echo 1)" \
      "status $status: $(tail -n 2 "$TMP/m/log")"
  fi
}
codex_file() { printf '%s' "$1" > "$TMP/m/temp/codex-verdict.json"; }
claude_file() {
  jq -cs '
    [{type:"system",subtype:"init",tools:["mcp__shipyard__source"],mcp_servers:[{name:"shipyard",status:"connected"}]},
     {type:"assistant",message:{content:[{type:"text",text:"SDK transcript"}]}},
     {type:"result",subtype:"success",is_error:false,structured_output:.[0]}]
  ' <<< "$1" > "$CLAUDE_EXECUTION"
}

merge_reset
claude_file "$VERDICT"
merge "Claude's verdict" 0 claude CLAUDE_OUTCOME=success "CLAUDE_FILE=$CLAUDE_EXECUTION"
codex_file "$VERDICT"
merge "Claude wins over Codex" 0 claude CLAUDE_OUTCOME=success "CLAUDE_FILE=$CLAUDE_EXECUTION" CODEX_OUTCOME=success
merge "Codex after a failed Claude" 0 codex CLAUDE_OUTCOME=failure CODEX_OUTCOME=success
merge "Codex after an empty Claude" 0 codex CLAUDE_OUTCOME=success CODEX_OUTCOME=success
claude_file '{"other":1}'
merge "a failed Claude's output is ignored" 0 codex CLAUDE_OUTCOME=failure "CLAUDE_FILE=$CLAUDE_EXECUTION" CODEX_OUTCOME=success
merge "Codex wins over the fallback" 0 codex CODEX_OUTCOME=success FALLBACK_OUTCOME=success "FALLBACK_FILE=$CLAUDE_EXECUTION"
claude_file "$VERDICT"
merge "fallback after a failed Codex" 0 claude CODEX_OUTCOME=failure FALLBACK_OUTCOME=success "FALLBACK_FILE=$CLAUDE_EXECUTION"
merge "a failed fallback is no verdict" 1 "" FALLBACK_OUTCOME=failure "FALLBACK_FILE=$CLAUDE_EXECUTION"
merge_reset
merge "nothing ran" 1 ""
merge "a reported Claude verdict needs its execution file" 1 "" CLAUDE_OUTCOME=success "CLAUDE_FILE=$CLAUDE_EXECUTION"
merge "Codex succeeded without a file" 1 "" CODEX_OUTCOME=success
codex_file ""
merge "Codex succeeded with an empty file" 1 "" CODEX_OUTCOME=success
pad() { printf '{"summary":"%s","sha":"%s","findings":[]}' "$(head -c "$1" /dev/zero | tr '\0' a)" "$HEAD"; }
codex_file "$(pad $((1048576 - ${#VERDICT} + 2)))"
merge "a 1 MiB Codex verdict" 0 codex CODEX_OUTCOME=success
codex_file "$(pad $((1048576 - ${#VERDICT} + 3)))"
merge "a Codex verdict over 1 MiB is rejected" 1 "" CODEX_OUTCOME=success
codex_file "[]"
merge "a non-object Codex verdict is rejected" 1 "" CODEX_OUTCOME=success
codex_file "$VERDICT $VERDICT"
merge "two objects are rejected" 1 "" CODEX_OUTCOME=success
printf '%s' 'malformed execution output' > "$CLAUDE_EXECUTION"
merge "a malformed Claude execution file is rejected" 1 "" CLAUDE_OUTCOME=success "CLAUDE_FILE=$CLAUDE_EXECUTION"
claude_file "$VERDICT"
jq -c '. + [.[-1]]' "$CLAUDE_EXECUTION" > "$TMP/execution-duplicate"
mv "$TMP/execution-duplicate" "$CLAUDE_EXECUTION"
merge "two Claude results are rejected" 1 "" CLAUDE_OUTCOME=success "CLAUDE_FILE=$CLAUDE_EXECUTION"
claude_file "$VERDICT"
jq -c '.[-1].is_error = true' "$CLAUDE_EXECUTION" > "$TMP/execution-error"
mv "$TMP/execution-error" "$CLAUDE_EXECUTION"
merge "a Claude error result is rejected" 1 "" CLAUDE_OUTCOME=success "CLAUDE_FILE=$CLAUDE_EXECUTION"

for invalid in 'del(.[0])' '.[0].mcp_servers[0].status = "failed"' '.[0].tools = []'; do
  claude_file "$VERDICT"
  jq -c "$invalid" "$CLAUDE_EXECUTION" > "$TMP/execution-without-source"
  mv "$TMP/execution-without-source" "$CLAUDE_EXECUTION"
  merge "Claude without a connected source tool ($invalid)" 1 "" CLAUDE_OUTCOME=success "CLAUDE_FILE=$CLAUDE_EXECUTION"
  merge "fallback without a connected source tool ($invalid)" 1 "" FALLBACK_OUTCOME=success "FALLBACK_FILE=$CLAUDE_EXECUTION"
done

merge_reset
auth "$REFRESH" one > "$MH/.codex-auth.json"
mkdir -p "$MH/.codex"
mv "$MH/.codex-auth.json" "$MH/.codex/auth.json"
leak() { printf '{"summary":"%s","sha":"%s","findings":[]}' "$1" "$HEAD"; }
codex_file "$(leak "token ${REFRESH:10:24} here")"
merge "leak canary: 24 characters of the refresh token" 1 "" CODEX_OUTCOME=success
codex_file "$(leak "token ${REFRESH:10:23} here")"
merge "leak canary: 23 characters pass" 0 codex CODEX_OUTCOME=success
codex_file "$(leak "x${REFRESH: -24}")"
merge "leak canary: the last 24 characters" 1 "" CODEX_OUTCOME=success
codex_file "$(leak "at_one")"
merge "leak canary: a short token is not a window" 0 codex CODEX_OUTCOME=success
claude_file "$(leak "${REFRESH:0:24}")"
merge "leak canary applies to Claude too" 1 "" CLAUDE_OUTCOME=success "CLAUDE_FILE=$CLAUDE_EXECUTION"
c="${REFRESH:10:1}"
codex_file "$(leak "$(printf '\\u%04x' "'$c")${REFRESH:11:23}")"
merge "leak canary: a JSON-escaped window" 1 "" CODEX_OUTCOME=success
codex_file "$VERDICT"
chmod 000 "$MH/.codex/auth.json"
merge "a locked login is reopened for the leak check" 0 codex CODEX_OUTCOME=success
result "merge: the login is owner-readable again" "$([ "$(ls -l "$MH/.codex/auth.json" | cut -c1-10)" = -rw------- ] && echo 1)" "$(ls -l "$MH/.codex/auth.json")"
chmod 000 "$MH/.codex/auth.json"
codex_file "$(leak "${REFRESH:10:24}")"
merge "leak canary: a locked login is still checked" 1 "" CODEX_OUTCOME=success
printf '#!/bin/sh\ncase " $* " in *" -f "*) exit 2 ;; esac\nexec /usr/bin/grep "$@"\n' > "$TMP/m/bin/grep"
chmod +x "$TMP/m/bin/grep"
codex_file "$VERDICT"
merge "a grep error fails the leak check closed" 1 "" CODEX_OUTCOME=success
rm "$TMP/m/bin/grep"
auth "$LEASED" two > "$MH/.codex/auth.leased.json"
codex_file "$(leak "${LEASED:5:24}")"
merge "leak canary: the leased copy's token" 1 "" CODEX_OUTCOME=success
# A JWT's header and first claims are the same for every token of its issuer: only its signature is a canary.
JWT_HEAD=eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJodHRwczovL2F1dGgub3BlbmFpLmNvbSIsInN1YiI6Im93bmVyIn0
JWT_SIG=Zm9yZ2VkLXNpZ25hdHVyZS1ieXRlcy1mb3ItdGhlLWlkLXRva2VuLWNhbmFyeQ
printf '{"tokens":{"id_token":"%s.%s"}}' "$JWT_HEAD" "$JWT_SIG" > "$MH/.codex/auth.leased.json"
codex_file "$(leak "${JWT_SIG:20:24}")"
merge "leak canary: the id token's signature" 1 "" CODEX_OUTCOME=success
codex_file "$(leak "fixture ${JWT_HEAD:0:24} and ${JWT_HEAD:40:24}")"
merge "leak canary: a JWT's shared header and claims pass" 0 codex CODEX_OUTCOME=success
printf '{"tokens":{"access_token":"%s.%s"}}' "$JWT_HEAD" "$JWT_SIG" > "$MH/.codex/auth.leased.json"
codex_file "$(leak "x${JWT_SIG: -24}")"
merge "leak canary: the access token's signature" 1 "" CODEX_OUTCOME=success
printf '{"tokens":{"refresh_token":"%s.%s"}}' "$JWT_HEAD" "$JWT_SIG" > "$MH/.codex/auth.leased.json"
codex_file "$(leak "${JWT_HEAD:0:24}")"
merge "leak canary: every window of a JWT-shaped refresh token" 1 "" CODEX_OUTCOME=success
codex_file "$VERDICT"
printf 'not json' > "$MH/.codex/auth.leased.json"
merge "an unreadable auth file rejects" 1 "" CODEX_OUTCOME=success
rm "$MH/.codex/auth.leased.json"
merge "with a readable login the clean verdict passes" 0 codex CODEX_OUTCOME=success

# The setup token is checked even without a Codex login (and even if Codex supplied the result).
merge_reset
codex_file "$VERDICT"
merge "Codex after Claude auth refusal" 0 codex CLAUDE_OUTCOME=skipped CODEX_OUTCOME=success
merge "no reviewer after Claude auth refusal" 1 "" CLAUDE_OUTCOME=skipped CODEX_OUTCOME=skipped FALLBACK_OUTCOME=skipped
codex_file "$(leak "${SETUP_TOKEN:0:24}")"
merge "setup token canary: first 24 characters" 1 "" CODEX_OUTCOME=success CLAUDE_SETUP_TOKEN="$SETUP_TOKEN"
c="${SETUP_TOKEN:15:1}"
codex_file "$(leak "$(printf '\\u%04x' "'$c")${SETUP_TOKEN:16:23}")"
merge "setup token canary: JSON-escaped window" 1 "" CODEX_OUTCOME=success CLAUDE_SETUP_TOKEN="$SETUP_TOKEN"
claude_file "$(leak "${SETUP_TOKEN: -24}")"
merge "setup token canary: primary Claude verdict" 1 "" CLAUDE_OUTCOME=success "CLAUDE_FILE=$CLAUDE_EXECUTION" CLAUDE_SETUP_TOKEN="$SETUP_TOKEN"
merge "setup token canary: fallback Claude verdict" 1 "" CODEX_OUTCOME=failure FALLBACK_OUTCOME=success "FALLBACK_FILE=$CLAUDE_EXECUTION" CLAUDE_SETUP_TOKEN="$SETUP_TOKEN"
claude_file "$(leak "${SETUP_TOKEN: -23}")"
merge "setup token canary: 23 characters pass" 0 claude CLAUDE_OUTCOME=success "CLAUDE_FILE=$CLAUDE_EXECUTION" CLAUDE_SETUP_TOKEN="$SETUP_TOKEN"

# --- lease -------------------------------------------------------------------------------------
mode_of() { ls -l "$1" | cut -c1-10; }

# run_lease BODY [ENV=VALUE...]: runs the lease with the broker answering BODY; sets $lstatus
run_lease() {
  rm -rf "$TMP/l" "$TMP/curl.args" "$TMP/curl.allargs" "$TMP/curl.stdin" "$TMP/curl.count"
  mkdir -p "$TMP/l/home"
  printf '%s' "$1" > "$TMP/l/body"
  shift
  : > "$TMP/l/out"
  env -u LEASE_WAIT_SECONDS PATH="$TMP/bin:$PATH" HOME="$TMP/l/home" GITHUB_OUTPUT="$TMP/l/out" RUNNER_NAME=fresh-slot-1 \
    SHIPYARD_REVIEW_BROKER_TOKEN="$TOKEN" FAKE_DIR="$TMP" FAKE_BODY="$TMP/l/body" FAKE_STATUS=200 FAKE_STATUSES= \
    FAKE_CURL_EXIT=0 FAKE_ELAPSED=0 SHIPYARD_REVIEW_BROKER_URL="$BROKER" "$@" bash -c '
      # Unsetting SECONDS detaches it from wall time. Advance both clocks by the requested delay.
      unset SECONDS
      SECONDS=0
      sleep() { SECONDS=$((SECONDS + $1)); export FAKE_ELAPSED=$SECONDS; }
      source "$1"
    ' _ "$LEASE" > "$TMP/l/log" 2>&1
  lstatus=$?
}
# lease NAME WANT BODY [ENV=VALUE...]: WANT true or false; a refused lease writes no login
lease() {
  local name="$1" want="$2" got
  shift 2
  run_lease "$@"
  got="$(output leased "$TMP/l/out")"
  if [ "$want" = true ]; then
    result "lease: $name" "$([ "$lstatus" -eq 0 ] && [ "$got" = true ] && echo 1)" "status $lstatus, leased '$got': $(tail -n 2 "$TMP/l/log")"
  else
    result "lease: $name" "$([ "$lstatus" -eq 0 ] && [ "$got" = false ] && [ ! -e "$LH/.codex" ] \
      && grep -q '^::warning::no Codex lease: ' "$TMP/l/log" && echo 1)" "status $lstatus, leased '$got': $(tail -n 2 "$TMP/l/log")"
  fi
}
LOGIN="$(auth "$REFRESH" one)"

lease "200 with a refresh token" true "$LOGIN"
for file in auth.json auth.leased.json; do
  result "lease: $file is the broker's login" "$(cmp -s "$TMP/l/body" "$LH/.codex/$file" && echo 1)" "differs"
  result "lease: $file is owner-only" "$([ "$(mode_of "$LH/.codex/$file")" = -rw------- ] && echo 1)" "$(mode_of "$LH/.codex/$file")"
done
for secret in "$REFRESH" at_one id_one; do has "lease: masks $secret" "$TMP/l/log" "::add-mask::$secret"; done
has "lease: the bearer token goes on stdin" "$TMP/curl.stdin" "Authorization: Bearer $TOKEN"
lacks "lease: the token is not on the command line" "$TMP/curl.allargs" "$TOKEN"
lacks "lease: the token is not in the outputs" "$TMP/l/out" "$TOKEN"
lacks "lease: the token is not in the log" "$TMP/l/log" "$TOKEN"
has "lease: the runner is the holder" "$TMP/curl.args" '{"holder":"fresh-slot-1"}'
has "lease: the login comes from the broker" "$TMP/curl.args" "$BROKER/codex/lease"
has "lease: the body is capped" "$TMP/curl.args" "65536"

lease "409 then 200 is retried" true "$LOGIN" "FAKE_STATUSES=409 200"
result "lease: one retry" "$([ "$(calls)" = 2 ] && echo 1)" "$(calls) calls"
lacks "lease: the token is on no retry's command line" "$TMP/curl.allargs" "$TOKEN"
lease "the default catches a slot free from 350 to 373 seconds" true "$LOGIN" "FAKE_SLOT_WINDOW=350 373"
lease "a slot still busy through the default deadline permits fallback" false "$LOGIN" "FAKE_SLOT_WINDOW=380 400"
lease "409 with no wait left gives up at once" false "$LOGIN" "FAKE_STATUSES=409 200" LEASE_WAIT_SECONDS=0
result "lease: no retry past the deadline" "$([ "$(calls)" = 1 ] && echo 1)" "$(calls) calls"
lease "HTTP 503 is not retried" false "$LOGIN" "FAKE_STATUSES=503 200"
result "lease: a 503 is final" "$([ "$(calls)" = 1 ] && echo 1)" "$(calls) calls"
lease "HTTP 201 is no lease" false "$LOGIN" FAKE_STATUS=201
lease "a curl failure is no lease" false "$LOGIN" FAKE_CURL_EXIT=7
lease "no refresh token" false '{"tokens":{"access_token":"at_one"}}'
lease "a numeric refresh token" false '{"tokens":{"refresh_token":12345}}'
lease "no tokens" false '{}'
lease "garbage" false 'Bad Gateway'
for name in app-38 fresh- fresh-Slot-1 'fresh-a b' 'fresh-a;b' "fresh-$(head -c 81 /dev/zero | tr '\0' a)" ''; do
  lease "runner name '$name' is refused" false "$LOGIN" "RUNNER_NAME=$name"
  result "lease: runner name '$name': no broker call" "$([ "$(calls)" = 0 ] && echo 1)" "$(calls) calls"
done
lease "no broker token" false "$LOGIN" SHIPYARD_REVIEW_BROKER_TOKEN=
result "lease: no broker token, no broker call" "$([ "$(calls)" = 0 ] && echo 1)" "$(calls) calls"
for bad in "${BAD_URLS[@]}"; do
  lease "broker URL '$bad' is no lease" false "$LOGIN" SHIPYARD_REVIEW_BROKER_URL="$bad"
  result "lease: broker URL '$bad': no broker call" "$([ "$(calls)" = 0 ] && echo 1)" "$(calls) calls"
done
for good in "${GOOD_URLS[@]}"; do
  lease "broker URL '$good' is leased from" true "$LOGIN" SHIPYARD_REVIEW_BROKER_URL="$good"
  has "lease: broker URL '$good' is used as is" "$TMP/curl.args" "$good/codex/lease"
  has "lease: broker URL '$good': no proxy" "$TMP/curl.args" "--noproxy"
  has "lease: broker URL '$good': its own scheme only" "$TMP/curl.args" "=${good%%:*}"
  result "lease: broker URL '$good': no redirects" "$(grep -qE '^-[A-Za-z]*L$|^--location' "$TMP/curl.args" || echo 1)" "curl follows redirects"
done

run_claude_auth_checks

run_verdict
run_sizing

exit "$failed"

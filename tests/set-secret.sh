#!/usr/bin/env bash
# Fake gh/ssh on PATH log argv and stdin separately; the secret value must never reach an argv.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/scripts/set-secret.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir "$T/bin"
SECRET='s3cr3t-VALUE'

cat > "$T/bin/gh" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$T/argv"
case "$1" in
  api) [[ "$2" != *"$MISSING"* || -z "$MISSING" ]] ;;
  secret) { printf '%s|' "$*"; cat; echo; } >> "$T/stdin" ;;
esac
FAKE
cat > "$T/bin/ssh" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$#:$*" > "$T/ssh-argv"
printf '%s\n' "$SECRET"
FAKE
chmod +x "$T/bin/gh" "$T/bin/ssh"
export T SECRET PATH="$T/bin:$PATH"

fail() { echo "FAIL: $*" >&2; exit 1; }
run() { : > "$T/argv"; : > "$T/stdin"; MISSING="${MISSING:-}" bash "$SCRIPT" "$@" 2>"$T/err"; }
expect_refused() { # <value> <args...>: exit 1, nothing set
  local v="$1"; shift
  if printf '%s\n' "$v" | run "$@"; then fail "accepted: $*"; fi
  ! grep -q '^secret' "$T/argv" || fail "set something for: $*"
}

# --env: every repo is checked before anything is set; value only on stdin
printf '%s\n' "$SECRET" | run TOK --env review hwhh/a hwhh/b
[ "$(cut -d' ' -f1-2 "$T/argv")" = "$(printf 'api repos/hwhh/a/environments/review\napi repos/hwhh/b/environments/review\nsecret set\nsecret set')" ] || fail "order: $(cat "$T/argv")"
grep -qx "secret set TOK -R hwhh/a --env review|$SECRET" "$T/stdin" || fail "no stdin set on a"
grep -qx "secret set TOK -R hwhh/b --env review|$SECRET" "$T/stdin" || fail "no stdin set on b"
! grep -q "$SECRET" "$T/argv" || fail "value in gh argv"

# missing environment on the second repo: names it, nothing set on the first
if printf '%s\n' "$SECRET" | MISSING=hwhh/b run TOK --env review hwhh/a hwhh/b; then fail "missing env accepted"; fi
grep -q 'hwhh/b' "$T/err" || fail "missing repo not named"
! grep -q '^secret' "$T/argv" || fail "set despite missing env"

# bad env names and empty value
expect_refused "$SECRET" TOK --env '' hwhh/a
expect_refused "$SECRET" TOK --env 'a b' hwhh/a
expect_refused "" TOK --env review hwhh/a
for bad in 'a/b' '..' 'a?b' 'a%2fb'; do
  expect_refused "$SECRET" TOK --env "$bad" hwhh/a
  [ ! -s "$T/argv" ] || fail "gh called for env '$bad': $(cat "$T/argv")"
done

# preflight runs before the value is read: a missing env is reported even with empty stdin
if MISSING=hwhh/a run TOK --env review hwhh/a </dev/null; then fail "missing env accepted"; fi
grep -q 'environment review not found on hwhh/a' "$T/err" || fail "preflight not first: $(cat "$T/err")"
! grep -q '^secret' "$T/argv" || fail "set despite missing env"

# truncated value (no trailing newline) is refused, nothing set
if printf '%s' "$SECRET" | run TOK hwhh/a; then fail "accepted unterminated value"; fi
grep -q 'no complete value' "$T/err" || fail "no truncation message: $(cat "$T/err")"
[ ! -s "$T/argv" ] || fail "gh called for truncated value"

# misplaced flags / malformed repos fail closed: no gh call, value never read (stdin stays unread)
for args in "hwhh/a --env review" "--all hwhh --env review" "-R hwhh/a" "hwhh" "--all hwhh --include-public --x" "--all hwhh --x" "--all -x"; do
  if printf '%s\n' "$SECRET" | run TOK $args; then fail "accepted: $args"; fi
  [ ! -s "$T/argv" ] || fail "gh called for '$args': $(cat "$T/argv")"
  ! grep -q 'Paste value' "$T/err" || fail "value prompt reached for '$args'"
done
if printf '%s\n' "$SECRET" | run TOK 'hwhh/a b'; then fail "accepted repo with space"; fi
[ ! -s "$T/argv" ] || fail "gh called for spaced repo"

# valid --all forms still reach gh repo list (and name the environment when set)
for args in "--all hwhh --include-public" "--env review --all hwhh"; do
  printf 'n\n' | run TOK $args || true
  grep -q '^repo list' "$T/argv" || fail "no repo list for '$args'"
done
grep -q 'in environment review' "$T/err" || fail "--all confirmation omits environment: $(cat "$T/err")"

# without --env: plain repo secret, no env preflight
printf '%s\n' "$SECRET" | run TOK hwhh/a
[ "$(cat "$T/argv")" = "secret set TOK -R hwhh/a" ] || fail "plain set: $(cat "$T/argv")"

# an inherited ENV (a real shell variable) must not trigger the environment path
printf '%s\n' "$SECRET" | ENV=review run TOK hwhh/a
[ "$(cat "$T/argv")" = "secret set TOK -R hwhh/a" ] || fail "inherited ENV leaked: $(cat "$T/argv")"

# documented owner pipe: take it from the script header and run it against the fake ssh
doc="$(sed -n 's/^#   \(ssh ci-box .*\)$/\1/p' "$SCRIPT")"
[ -n "$doc" ] || fail "no documented ssh pipe"
case "$doc" in "ssh ci-box 'cat ~/"*"' | "*) ;; *) fail "remote path not quoted: $doc" ;; esac
: > "$T/argv"; : > "$T/stdin"
(cd "$T" && eval "${doc//.\/set-secret.sh/bash $SCRIPT}") 2>/dev/null
[ "$(cat "$T/ssh-argv")" = "2:ci-box cat ~/.config/release/expo-token; echo" ] || fail "ssh argv: $(cat "$T/ssh-argv")"
for repo in example-org/app-one example-org/app-two; do
  grep -qx "api repos/$repo/environments/production" "$T/argv" || fail "pipe did not check environment on $repo"
  grep -qx "secret set EXPO_TOKEN -R $repo --env production|$SECRET" "$T/stdin" || fail "pipe did not set on $repo"
done
! grep -q "$SECRET" "$T/argv" "$T/ssh-argv" || fail "pipe value in argv"
echo "set-secret tests passed"

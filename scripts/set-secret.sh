#!/usr/bin/env bash
# Set the SAME secret on many repos in one go. Prompts for the value once (hidden via
# `read -rs`), pipes it to each repo via stdin — never echoed, never on a command line
# (kept out of shell history and `ps`), never written to disk.
#
# Personal accounts have NO account-wide / org-level Actions secret — Actions secrets are
# per-repo (or per-org). So "set it for my whole account" means fanning out to every repo.
#
# Optional auto-fixer and bug-sweep access (only on the repos that enable them):
#   ./set-secret.sh CLAUDE_CODE_OAUTH_TOKEN example-org/app-one example-org/app-two   # explicit repos
#
# `--env <environment>` (before the repos) sets a GitHub environment secret instead. Every repo's
# environment is checked first; if any is missing nothing is set. The value is read from a pipe too,
# so it can come from another host without touching argv or disk (quote the remote path so `~`
# expands there, not here). For apps that share an Expo release credential:
#   ssh ci-box 'cat ~/.config/release/expo-token; echo' | ./set-secret.sh EXPO_TOKEN --env production example-org/app-one example-org/app-two
#
# For protected reviewer access use setup-review-environment.sh --enroll-broker for each
# repo. Its origin-bound identity cannot be shared with another repository.
#
# Safety: a secret on a repo is readable by that repo's workflows. NEVER put a credential
# on public repos — their (and forks') workflows can read it. `--all` is PRIVATE-only by
# default for that reason. Even across private repos, prefer only the ones that need it.
set -euo pipefail
NAME="${1:?usage: set-secret.sh <SECRET_NAME> [--env <environment>] (<owner/repo>... | --all <owner> [--include-public])}"
shift

# Not ENV: that is a real (inherited) POSIX shell variable.
TARGET_ENV=""
ENV_ARGS=()
if [ "${1:-}" = "--env" ]; then
  TARGET_ENV="${2:-}"
  [[ "$TARGET_ENV" =~ ^[A-Za-z0-9_-]+$ ]] || { echo "--env needs an environment name ([A-Za-z0-9_-]+)" >&2; exit 1; }
  ENV_ARGS=(--env "$TARGET_ENV")
  shift 2
fi

if [ "${1:-}" = "--all" ]; then
  OWNER="${2:?--all needs an <owner>}"
  [[ "$OWNER" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || { echo "bad owner: $OWNER" >&2; exit 1; }
  # Anything but a lone --include-public (e.g. a misplaced --env) must not be ignored.
  if [ "$#" -gt 2 ] && { [ "$#" -ne 3 ] || [ "$3" != "--include-public" ]; }; then
    echo "unexpected argument after --all $OWNER: ${*:3} (--env goes before --all)" >&2; exit 1
  fi
  ALL="$(gh repo list "$OWNER" --no-archived -L 1000 --json nameWithOwner,visibility -q '.[] | [.visibility, .nameWithOwner] | @tsv')"
  if [ "${3:-}" = "--include-public" ]; then
    REPO_LIST="$(printf '%s\n' "$ALL" | cut -f2)"
    echo "WARNING: including PUBLIC repos — only do this if $NAME is not a credential." >&2
  else
    REPO_LIST="$(printf '%s\n' "$ALL" | awk -F'\t' '$1=="PRIVATE"{print $2}')"
    skipped="$(printf '%s\n' "$ALL" | awk -F'\t' '$1!="PRIVATE"{print $2}' | grep -c . || true)"
    [ "$skipped" -gt 0 ] && echo "Skipping $skipped public repo(s) — never put credentials there (override: --include-public)." >&2
  fi
  COUNT="$(printf '%s\n' "$REPO_LIST" | grep -c . || true)"
  echo "Will set $NAME${TARGET_ENV:+ in environment $TARGET_ENV} on $COUNT repos owned by $OWNER:" >&2
  printf '%s\n' "$REPO_LIST" | sed 's/^/  /' >&2
  printf 'Proceed? [y/N] ' >&2; read -r ok; [ "$ok" = y ] || { echo "aborted" >&2; exit 1; }
else
  [ "$#" -gt 0 ] || { echo "give repos or --all <owner>" >&2; exit 1; }
  for repo in "$@"; do
    [[ "$repo" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*/[A-Za-z0-9_.-]+$ ]] || { echo "not an owner/repo: $repo (--env goes right after the secret name)" >&2; exit 1; }
  done
  REPO_LIST="$(printf '%s\n' "$@")"
fi

if [ -n "$TARGET_ENV" ]; then
  while IFS= read -r repo; do
    [ -n "$repo" ] || continue
    gh api "repos/$repo/environments/$TARGET_ENV" >/dev/null 2>&1 || { echo "environment $TARGET_ENV not found on $repo — nothing set" >&2; exit 1; }
  done <<< "$REPO_LIST"
fi

printf 'Paste value for %s (hidden), then Enter: ' "$NAME" >&2
read -rs VALUE || { echo >&2; echo "no complete value on stdin (end it with a newline) — nothing set" >&2; exit 1; }; echo >&2
[ -n "$VALUE" ] || { echo "empty value — aborting" >&2; exit 1; }

printf '%s\n' "$REPO_LIST" | while IFS= read -r repo; do
  [ -n "$repo" ] || continue
  printf '%s' "$VALUE" | gh secret set "$NAME" -R "$repo" ${ENV_ARGS[@]+"${ENV_ARGS[@]}"} && echo "set $NAME on $repo"
done
unset VALUE

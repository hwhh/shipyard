# Local-notify: wake a local agent when a PR review finishes (no polling)

Your authoring agent runs locally (behind NAT), so a raw GitHub webhook can't reach it.
A **self-hosted runner** can — it holds an *outbound* long-poll to GitHub, so GitHub
effectively "pushes" a job to your machine with no public URL and no relay. We use a tiny
job to drop a local signal file the agent blocks on. Zero polling, NAT-friendly.

> **You don't need this yet.** Until you have an always-on Mac, the `review-loop` skill's
> default — `gh pr checks <N> --watch` run as a background task — already wakes the agent on
> completion with no infra. Set this up only when the always-on box (e.g. a Mac mini) is up.

## 1. Register a `mac-notify` runner (on the always-on Mac)
```bash
mkdir -p ~/actions-runner-notify && cd ~/actions-runner-notify
V=$(gh api repos/actions/runner/releases/latest --jq .tag_name | tr -d v)
curl -o r.tar.gz -L "https://github.com/actions/runner/releases/download/v${V}/actions-runner-osx-arm64-${V}.tar.gz"
tar xzf r.tar.gz
TOK=$(gh api -X POST repos/example-org/<repo>/actions/runners/registration-token --jq .token)
./config.sh --url https://github.com/example-org/<repo> --token "$TOK" --name mac-notify --labels mac-notify --unattended
brew install fswatch
./svc.sh install && ./svc.sh start     # or ./run.sh for a foreground test
```
One runner can serve several repos if you register it per-repo (or use an org/group later).

## 2. Add the workflow
Copy `templates/notify-local.yml` into the repo's `.github/workflows/`. It fires when the
`pr`, `review` **or** `auto-fix` workflow completes, classifies the PR's state, and writes a
`~/.shipyard/signals/<…>.signal` file on the Mac **only at a terminal state** — so you're
woken exactly twice per PR, not on every intermediate push:

- `state=merge_ready` — all checks green, awaiting the human's Merge click.
- `state=needs_human` — red with no auto-fixer (un-labelled), or the auto-fixer just gave up.

Intermediate states (`in_progress`, `auto_fixing` — a red PR that auto-fix will pick up) are
logged but send **no** signal, because the server-side loop is still working it. Only add this
**after** the `mac-notify` runner exists, or the job just queues.

## 3. The agent waits on the signal instead of polling
```bash
scripts/local-review-watcher.sh <branch>   # blocks on fswatch; prints the verdict + exits
```
Run it as a background task; the harness re-invokes the agent the moment it exits.

## Security
Same posture as any self-hosted runner (`docs/SELF_HOSTED_RUNNERS.md`): **private repos
only**; this job runs on `workflow_run` (trusted, from the default branch) and only reads
metadata — it never checks out untrusted PR code. `permissions: contents: read`, and it
writes nothing but the local signal file.

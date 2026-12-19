# Per-project setup

Onboard one repo to the pipeline. app-one is the worked example. Commands assume the
`gh` CLI is authenticated as the owner of the repos.

## Monorepo vs multi-repo

The `templates/consumer-*.yml` are a **monorepo** example (one repo with `app-one/`,
`dashboard/`, `mobile/`, `landing/` subdirs). Many projects are **multi-repo** instead —
e.g. app-one is four separate repos (`app-one` = backend + docker, `web-dashboard`,
`mobile-app`, `landing-site`). For those, onboard **each repo with its own
tailored callers**, not one monorepo set:

- backend repo → gate + invariant guard + review; release = on-prem deploy.
- mobile repo → gate + review; release = EAS iOS.
- dashboard repo → gate + review; release = trigger the backend's on-prem redeploy
  (cross-repo `repository_dispatch`), since the dashboard ships inside the on-prem image.
- landing repo → gate + review; release = Cloudflare Pages (may already exist).

The `paths_filters` then usually has a single target per repo (or is dropped entirely
when every push to that repo maps to one deploy).

## 0. One-time, in the shipyard repo

Allow the org's repos to call shipyard's reusable workflows:

```bash
gh api -X PUT repos/hwhh/shipyard/actions/permissions/access -f access_level=organization
```

## 1. Stage the files

```bash
~/Projects/shipyard/scripts/bootstrap-project.sh ~/Projects/app-one
```

Then edit `.github/workflows/pr.yml` and `.github/workflows/release.yml` for this
project: the **gate command**, the **paths_filters**, and the **deploy steps**. Confirm
the gate matches the repo's real toolchain (app-one: `uv` + Docker for testcontainers).

Create the deploy helper scripts the release workflow references (these don't exist yet):

- `deploy/pg_additive_preflight.sh` — runs any additive `ALTER TABLE` for new columns
  as the privileged Postgres role **before** the image swap (prod is `create_all`-managed,
  which never alters existing tables). No-op if there are no new columns.
- `deploy/healthcheck.sh` — exits 0 only when the container is `healthy` and one real
  request succeeds; nonzero triggers auto-rollback.

## 2. Secrets

Secrets live per repo, in GitHub environments; there is no org-level secret. The value is yours to
paste (never commit it). `scripts/set-secret.sh` prompts for it once, hidden, and sets it on each repo you
name. Deploy secrets go in the repo's protected `production` environment, which the release workflows use
(`--env` checks that the environment exists on every repo before setting anything):

```bash
# Optional auto-fixer / bug sweep, if enabled. Protected reviews use the broker (ONBOARDING.md).
scripts/set-secret.sh CLAUDE_CODE_OAUTH_TOKEN example-org/app-one example-org/web-dashboard
# Deploy secrets, only on the repo(s) that deploy:
scripts/set-secret.sh EXPO_TOKEN --env production example-org/mobile-app
scripts/set-secret.sh CLOUDFLARE_API_TOKEN --env production example-org/landing-site
scripts/set-secret.sh CLOUDFLARE_ACCOUNT_ID --env production example-org/landing-site
```

Name only the repos that use each secret, so a token never lands on a repo that doesn't need it. To use a
metered API key instead of the Max OAuth token, set `ANTHROPIC_API_KEY` and swap the auth line in `pr-ci.yml`.
Never set a credential on a public repo.

## 3. Install the Claude GitHub App

One-time, so the Claude action can authenticate for automated PR review. Shipyard—not
Claude—publishes the structured findings as fingerprinted bot comments. Run
`/install-github-app` from a Claude Code terminal, or install
`https://github.com/apps/claude` on the repo.

## 4. Branch protection — the agent-approval gate

Ordinary PRs are merged by hand when the automated review and required checks are green.
The repository owner has a PR-only break-glass bypass in the merge box. Required checks
use loose mode. An unrelated merge leaves completed checks valid, and merge conflicts
still block merging.

After the onboarding PR merges and the check contexts exist, set up the required-checks
ruleset and enable auto-merge for Shipyard pin rollouts:

```bash
scripts/setup-ruleset.sh example-org/myapp --allow-auto-merge
```

Confirm squash merging is enabled and follow the enrollment steps in
[Consumer rollout](CONSUMER_ROLLOUT.md).

> The reusable-workflow check names are `<caller-job-id> / <reusable-job-name>`. The
> caller job id is `ci`, so the names are `ci / gate`, etc. Verify on the first run —
> a wrong context name silently fails to gate.

## 5. Self-hosted runners (only if this repo's release deploys on-prem / iOS)

See `SELF_HOSTED_RUNNERS.md`. Needed for the on-prem docker deploy and the iOS
local-build fallback. Reusable workflows also expose JSON runner inputs for release
control, CI, sweep, and submission jobs; all retain their hosted defaults.
Never route PR or agent-driven jobs to a production runner.

## 6. Pilot

Open a throwaway PR (a trivial change), watch the four checks run, let the reviewer
either approve (→ ready for you to click Merge) or request changes (→ drive it with `review-loop`). Only
after the loop works end to end, point real changes at it and roll the same steps out to
the other projects.

## Update AGENT.md / CLAUDE.md

Change the project's agent instructions so the lifecycle ends in **open-pr** (not
"merge to main"): after the local gate is green, gather evidence and open a PR; the agent
reviews and gates it, you click Merge, and the release loop deploys from there.

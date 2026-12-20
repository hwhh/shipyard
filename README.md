# shipyard

A reusable, stack-agnostic pipeline for **agent-driven development**: many agents
build changes in parallel (each fully isolated), open **pull requests with testing
evidence**, get **automatically reviewed** for bugs, and — once the reviewer is happy
and all checks are green — a human clicks **Merge** and the **release** fires. The repository
owner also has an explicit, PR-only break-glass bypass for exceptional cases. One source of truth, consumed
by every project.

Shipyard workflow pin updates across all registered consumers squash-merge automatically
after required checks and reviews pass. See [Consumer rollout](docs/CONSUMER_ROLLOUT.md).

It replaces the old "agent merges straight to `main` then deploys" flow with a
closed loop: open PR → automated review → (fix on request) → human clicks Merge → deploy.

## The loop

```
authoring agent (local, in its own worktree + isolated emulator)
    → opens a PR with evidence (endpoints called, screenshots)
        → PR CI: project gate · invariant guard · Semgrep · @claude review
            → changes requested?  → agent reads comments, fixes, re-pushes ──┐
            → approved + green?    → a human clicks Merge                       │
                → release: path-filtered deploy (on-prem · EAS iOS · CF Pages)│
                                                                              │
            └──────────────────────────────────────────────────────────────┘
```

## What's in here

| Path | What it is |
|---|---|
| `.github/workflows/pr-ci.yml` | Reusable PR checks: gate + invariant guard + Semgrep + UI evidence. The automated review is `pr-review.yml`. |
| `.github/workflows/pr-review.yml` | Reusable base-branch Claude review on `pull_request_target`: reads the PR as data, verifies every Shipyard pin, fails closed. Called from a repo's `review.yml`. |
| `.github/workflows/release-orchestrator.yml` | Reusable release: detect changed surfaces, deploy each; health-check + auto-rollback. |
| `.github/actions/invariant-guard/` | Composite check that fails if a declared project invariant is weakened (e.g. app-one's read-only brokerage guards). |
| `.github/actions/agent-docs-check/` | Composite check that keeps agent instruction files small and single-source: size caps on `AGENTS.md`, every `CLAUDE.md` exactly `@AGENTS.md`. |
| `templates/` | The files a project drops in: PR template + the two thin caller workflows. |
| `scripts/` | `bootstrap-project.sh` (preset-driven onboarding) · `setup-ruleset.sh` (required-checks ruleset) · `register-runner.sh` (per-repo self-hosted runner) · `set-secret.sh` (fan-out secrets) · consumer and auto-fix rollout helpers. |
| `docs/` | `ONBOARDING` (the runbook) · `ARCHITECTURE` · `SETUP` · `SELF_HOSTED_RUNNERS` · `CONSUMER_ROLLOUT` · `AUTO_FIX`. |

### Agent skills

The `open-pr`, `review-loop` and `iso-runtime` skills used to live here in `skills/`.
They now live in **[ai-skills](https://github.com/hwhh/ai-skills)** alongside the rest of
my agent skills, where `install.sh` links them into Claude Code and Codex at once. They
still assume a shipyard-onboarded repo — nothing about the workflow changed, only where
the files live.

## Why these tools

- **Reviewer = `anthropics/claude-code-action`** — MIT/free (you pay only tokens, or
  use a Max-plan OAuth token); real bug-finding, not style nits; you control gating.
- **+ Semgrep CE** — the one SAST that's genuinely free on private repos; deterministic
  coverage that complements the LLM reviewer.
- **+ your existing gate** (lint/types/tests) and a per-project **invariant guard**.
- Total marginal cost ≈ your Anthropic token spend.

## Quick start

```bash
# 0. (once) make the skills available everywhere — now lives in the ai-skills repo
#    git clone https://github.com/hwhh/ai-skills ~/Projects/ai-skills
~/Projects/ai-skills/install.sh

# 1. Generate stack-aware workflows + open the onboarding PR
scripts/bootstrap-project.sh --path ~/Projects/myapp --stack expo-yarn --push
#    stacks: python-uv | expo-npm | expo-yarn | java-gradle | static-cfpages | node-spa
#            swift-vapor | swift-spm

# 2. Protected reviewer enrollment (see ONBOARDING.md for the required inputs)
scripts/setup-review-environment.sh --path ~/Projects/myapp --repo example-org/myapp --enroll-broker
# Optional separate auto-fixer / bug sweep credential, if enabled:
scripts/set-secret.sh CLAUDE_CODE_OAUTH_TOKEN example-org/myapp

# 3. Merge the onboarding PR (a human clicks Merge), then:
scripts/setup-ruleset.sh example-org/myapp --allow-auto-merge     # prepare for consumer enrollment
scripts/register-runner.sh example-org/myapp sysmgr@box           # only if it deploys on-prem
```

Full walkthrough, the secrets matrix, and the per-stack gotchas: **`docs/ONBOARDING.md`**.

## Safety posture

This framework was built for app-one, which is wired to a **live brokerage account and
is read-only by design**. The **merge is human-gated** — you click Merge, and only after
the agent's review + all required checks are green. `setup-ruleset.sh` also gives the
repository owner a PR-only, audited break-glass bypass; using it explicitly accepts that
the skipped checks did not validate the change. Direct pushes remain protected. The release
then fires from that merge, and the on-prem deploy ends in a **health-check with
auto-rollback**.
See `docs/ARCHITECTURE.md`.

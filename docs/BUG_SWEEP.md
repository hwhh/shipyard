# bug-sweep: an autonomous, gated bug hunter

A scheduled (or on-demand) agent that hunts for **real bugs** in a repo and surfaces them —
either as one triage **issue** (default) or as scoped **PRs** that go through the normal
review gate. It exists because a lot of code ships before the gates do; this finds what
slipped through, without trusting a one-shot LLM to be right.

## Why it's safe to point at a live repo

- **Report mode is the default** — it opens exactly one issue and changes no code.
- **Fix mode opens PRs, never merges.** Every PR runs the full `pr-ci` gate (project gate +
  invariant-guard + ui-evidence + Semgrep + `@claude` review) and a **human clicks Merge**.
  The sweep is just another PR author; the same gates that catch a human's bugs catch its.
- **Precision over recall.** The prompt makes the agent independently verify each bug against
  the surrounding code and DROP anything it isn't confident in — a false report is costly.
- **Bounded & deduped.** `max_prs` caps fix-mode output; the agent skips anything already open
  under the `bug-sweep` label, so reruns don't pile up duplicates.
- **Invariants are off-limits.** It will never weaken a test, a Semgrep finding, or a
  read-only/invariant guard to make something pass — if a "fix" would require that, it skips it.

## One-time setup

1. **A `SWEEP_TOKEN`.** A fine-grained PAT (or GitHub App token) with, on the target repo:
   **Contents: Read+Write**, **Pull requests: Read+Write**, **Issues: Read+Write**.
   - It must NOT be the Claude app token (PRs authored by `claude[bot]` are skipped by the
     reviewer's `actor != claude[bot]` guard) and can't be the default `GITHUB_TOKEN`
     (its pushes don't trigger downstream workflows, so pr-ci would never run on the new PRs).
   - It can be the **same PAT as `FIXER_TOKEN`** if you already created one.
   ```
   pbpaste | gh secret set SWEEP_TOKEN -R example-org/<repo>
   ```
2. Copy `templates/bug-sweep.yml` into the repo's `.github/workflows/` and edit `paths` /
   `project_brief` for that project.

The reusable workflow's `runs_on` input defaults to `[self-hosted, ci-deploy-vm-02]`.
Enroll the repository's `bug-sweep.yml` and its `sweep / sweep` job for `schedule` and
`workflow_dispatch` on the Box02 pool before enabling it. The sweep gives its agent Bash access.

## Running it

- **Manual:** Actions ▸ *bug-sweep* ▸ **Run workflow** → pick `mode` (`report` to gauge how
  many bugs exist; `fix` to open PRs), `paths`, and `max_prs`.
- **Scheduled:** the template runs weekly in `report` mode. Triage the issue, then trigger a
  `fix` run scoped to the bugs worth fixing.

## Recommended rollout

1. Start in **report mode** on a narrow `paths` slice. Read the issue — is the signal good?
2. Widen `paths` once you trust it; keep it on a schedule for ongoing coverage.
3. Only then use **fix mode**, small `max_prs`, and let each PR converge through the gate
   (the auto-fix loop will even address the reviewer's comments on them).

## Cost control — `since` (incremental window)

New code already gets a `@claude` review on its PR, so a recurring sweep's job is the
**pre-gate backlog** and a safety net — not re-scanning stable code every week. So scope
recurring runs to recently-changed files:

- **`since: "21 days ago"`** (a git date) → the sweep hunts ONLY files changed in that window
  within `paths`. If nothing changed in the window, it **skips entirely — no agent run, no cost**.
- **`since: ""` or `"all"`** → full scan. Use this for the **one-time backlog sweep** (and any
  deliberate deep re-scan).

The recommended setup: a cheap **weekly `report` run with a `since` window** (overlap the
window past the cadence so nothing slips — e.g. 21-day window on a weekly cron), plus a
**manual full sweep** (`since: all`) once to drain the backlog.

## Tuning the signal

- `model` defaults to `claude-opus-4-8` (best bug-finding). Swap to a cheaper model for
  frequent, shallow sweeps.
- `project_brief` is the highest-leverage knob: name the subsystems where bugs hurt most and
  the invariants that are off-limits. The app-one example weights financial math, tenant
  isolation, and ingest correctness, and fences off the read-only guards.

## Local alternative

For a one-off, interactive hunt (no cron, full control over verification depth), run a local
multi-agent sweep instead — fan out finders across subsystems, adversarially verify, and only
then open PRs through `open-pr`. The scheduled workflow here is the unattended, recurring
counterpart.

# auto-fix: let an agent address the reviewer's comments automatically

`templates/auto-fix.yml` is an autonomous fixer that runs entirely in GitHub Actions (no Mac
mini, no local daemon needed for code fixes). When the `@claude` reviewer requests changes,
it reads the PR description and review comments, makes minimal fixes, and replies with the
fix commit and check results in each original thread before pushing. The push starts a new
review, which decides whether to resolve each blocker.

This is the **cloud-native** counterpart to the in-session `gh --watch` wait (which only works
while the authoring agent's own session is alive). Use both: authoring agents converge their
own PRs live; auto-fix catches anything whose session has ended.

## One-time setup
1. **A `FIXER_TOKEN`.** A fine-grained PAT (or a custom GitHub App token) with, on the repos
   you want auto-fixed: **Contents: Read+Write** and **Pull requests: Read+Write**.
   - It must NOT be the Claude app token — the fixer pushes with it, and the reviewer's
     `actor != claude[bot]` guard would skip the re-review otherwise.
   - It can't be the default `GITHUB_TOKEN` either — pushes made with that token don't trigger
     downstream workflows, so the reviewer would never re-run.
   ```
   pbpaste | gh secret set FIXER_TOKEN -R example-org/<repo>
   ```
2. Copy `templates/auto-fix.yml` into the repo's `.github/workflows/`.

## How it behaves
- A trusted commenter can request a run with `@claude fix`. The fixer changes code for
  independently verified blockers and defects behind failed checks. Advisory nits stay optional.
- For a PR labelled `auto-fix`, a failed `pr` or `review` workflow starts the fixer (PR resolved
  from the run's `pull_requests`, else the open PR whose head is its `head_sha`; a PR whose head moved is skipped; closed PRs are skipped). If the repo's default branch has
  `review.yml`, only the `review` run triggers it for PRs into `main` (review.yml's `branches: [main]`; other bases keep the `pr` trigger), so one failed revision starts one fixer. A hidden `<!-- auto-fix-rounds: N -->` marker caps it at `MAX_ROUNDS` (3) so a
  stubborn PR can't loop forever — after that it pings for a human.
- It pushes as the `FIXER_TOKEN` identity to start a new review and preserves the PR's stated
  intent, invariants, security checks and tests. For off-diff blockers it links the original
  finding from a timeline reply. If it only rebuts findings on the current head, it adds the
  reply links to the PR description in one edit to start a same-head review.

## Guardrails
- A human still clicks Merge (auto-merge stays off). The fixer only converges the *review*.
- Scope `FIXER_TOKEN` to exactly the repos you want — least privilege.
- It runs on GitHub-hosted runners, so it can't do iso-runtime sim/UI verification. For fixes
  that need a simulator, use the local/Mac-mini daemon path instead.

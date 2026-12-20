# Architecture

## The closed loop

1. **Build, isolated.** An agent works in its own git worktree (via the `build-change`
   skill) and, for anything runnable, its own throwaway runtime (via `iso-runtime`):
   a private simulator/emulator, its own Metro bundler, its own mock API + DB — every
   port and device id derived from the worktree name, so N agents never collide.
2. **Open a PR with evidence.** Instead of merging to `main`, the agent runs `open-pr`:
   it captures the endpoints it exercised and screenshots from the isolated runtime,
   attaches them, and opens the PR (auto-merge stays off — a human merges later).
3. **PR checks and automated review.** Superseded pushes are cancelled per PR. The reusable
   `pr-ci` workflow runs the project **gate** (lint/types/tests), the **invariant guard**
   and **Semgrep CE**; the reviewer runs separately in the base-branch `pr-review` workflow
   (see below). Shipyard publishes material behavioral defects as findings. Each gets a stable
   fingerprint and a comment on the diff or PR timeline, and blocks the check.
4. **Converge.** Check each blocker against the current code. Fix verified blockers and
   push, or request reassessment by linking an evidence-backed reply in the PR description.
5. **Merge (human).** When the review check passes and all required checks are green, the
   Merge button unlocks — a person clicks it. Auto-merge is intentionally off, so an agent
   never lands code on `main`; a human always makes the final call. The repository owner
   has a PR-only break-glass bypass for an explicit, audited merge without the checks.
6. **Release.** The merge is a push to `main`, which fires the reusable
   `release-orchestrator`: it path-filters the diff and deploys only the surfaces that
   changed (on-prem docker, EAS iOS, Cloudflare Pages), each on an appropriate runner.

Reusable workflows accept runner labels as JSON-array strings. `pr-ci` defaults to disposable
`[self-hosted, ci-fresh]` workers (one throwaway runner per job). `pr-ci.gate_runs_on` can route
compilation/contracts to macOS or a Docker-dependent gate to `[self-hosted, ci-fresh-vm]`
independently of `pr-ci.ci_runs_on`; release control, bug-sweep, and submission workflows retain their
own runner inputs, and protected release jobs run on disposable `ci-deploy-vm-02` VMs. This lets a
private consumer route eligible jobs without moving the security jobs.

## Why a central repo

All reusable workflows, the composite invariant guard, and the skills live in
`shipyard` once. Each project carries only thin caller workflows + a PR template
(dropped in by `bootstrap-project.sh`). Consumers use exact commit references such as
`uses: hwhh/shipyard/.github/workflows/x.yml@<sha>` with `secrets: inherit`. Every merge
to Shipyard `main` opens or updates rollout PRs that advance those pins; normal consumer
checks and human merge gates still apply. The Shipyard repo's Actions settings must allow
consumers to call it.

## Reviewer choice

`anthropics/claude-code-action@v1` runs as a fully automated `pull_request_target` reviewer in
`pr-review.yml` (no `@claude` mention needed — a `prompt:` makes it autonomous). It's MIT-licensed and
free; you pay only Anthropic tokens, or authenticate with a Max-plan OAuth token. Its
review session uses `claude-opus-5-5` at `xhigh` effort, or Codex when the router picks it
(see Routing below). Both providers assess findings against source at the reviewed commits.
A blocker needs a concrete input or state and a reachable path through the change that
demonstrates a material correctness or security defect, data loss, or a broken invariant.
Across all consumers, advice about limited progress or a simpler design (KISS) belongs only in the
review summary. An `Advisory —` names the changed path or pinned evidence, a feasible smaller
approach, and the specific cost saved or tradeoff incurred. Advisories do not block the check.
The reviewer inspects source read-only. For external test results it cites the run, tested
commit and observed result, or attributes an unverified claim to whoever reported it.
When Codex reviews a large diff in pieces, it checks each candidate against the whole PR,
retains supported findings and gives a reason for each dismissal.
Shipyard validates the structured verdict and exits 1 when it contains a blocker. Branch
protection requires that check alongside **Semgrep CE** for deterministic coverage.

Known reviewer pitfalls handled: the self-trigger loop (the reviewer has `contents: read` and only writes
comments, which do not fire `pull_request_target`; it deliberately has no `claude[bot]` actor
guard because a skipped job counts as a pass), superseded PR runs, persistent self-hosted scratch
state, stale diff locations, and duplicate comments. Shipyard validates a finding against
the current PR comparison before using GitHub's line-comment API, and skips publication if
the comparison moved during review. Before publication it also rechecks replies on active
blockers, including older copies of their threads, and timeline comments or submitted reviews
that link to the original finding or name its fingerprint. If that discussion changes, it rejects the
stale verdict and preserves the last completed checkpoint. Cleared findings retain their
original body, receive a resolution notice, and have native inline review threads resolved.
Each active blocker needs an explicit disposition on every completed review. The reviewer independently
checks the current code and supporting evidence before upholding, clearing or downgrading
a blocker. When missing source prevents reassessment, the review is incomplete and the
last completed checkpoint stays in place.

When Shipyard can verify the previous completed review's target, shared merge base and
ancestry, it supplies a two-dot diff of up to 32 KiB from that reviewed head to the current head.
The reviewer prioritizes the follow-up changes and earlier findings, even when that diff
is empty. The full PR comparison remains authoritative and is used on its own when the
follow-up comparison is unavailable.

The review gate fails closed (the `REVIEW GATE` block in `pr-review.yml`, so a consumer's pin
fixes it). For a PR requiring review, it passes only when a valid verdict has an empty findings
list. The only accepted finding severity is `blocking`. Empty or `null` output, unparseable
JSON, a non-array `findings`, an unrecognised severity, or an action outcome other than
`success` all exit 1, so a provider outage blocks the PR until the review is re-run (the
owner's PR-only bypass remains the break-glass path).

Only enrolled native Lattice dispatch branches require verified owner context. For a same-repository
PR in private `hwhh/lattice` on `codex/dispatch-lat-<positive integer>`, Shipyard verifies the
controller-signed task and chunk for the current PR head and reads the nominated North Star
at its pinned commit. Missing or invalid context fails the review. Other reviews use the PR
description and reviewed code, and identify owner scope as unverified.

Enrolled dispatch branches require a full review even for a pin-only bump. Elsewhere the
`PIN-ONLY DETECTOR` allows qualifying rollout PRs to skip review. Against a unique merge base (a criss-cross
history is reviewed), every changed file is an in-place edit of a regular file under
`.github/workflows/` and, with each `uses: hwhh/shipyard/…@<40 lowercase hex>` ref replaced by a
placeholder, the old and new sides are byte-identical. Tag, branch, other-repo and upper-case refs,
whitespace changes, renames, added or removed workflows, binary files, malformed diffs, and mixed
code-and-workflow diffs all get a full review: any doubt means review. In `pr-review.yml` the detector
also loads both sides with the strict YAML loader of the pin reachability check and requires the same
document apart from the pin refs, so a file that is not valid YAML, names Shipyard in any form but the
canonical pin, or changes anything a text match cannot see is reviewed.

A completed review with no blocking findings also submits a formal `APPROVE` review pinned to
the reviewed head commit, so tools that require a current-head approval can see it. It needs the
repository's "Allow GitHub Actions to create and approve pull requests" Actions setting; where
that is off, the step emits a notice and skips.

## Base-branch reviewer (`pr-review`)

A `pull_request` reviewer runs the workflow files of the PR it reviews, so the PR can edit its own
reviewer. `pr-review.yml` removes that: it runs on `pull_request_target`, where GitHub always uses
the workflow, scripts and prompt on the default branch, and it never executes PR content.

- **Callers.** A consumer's `review.yml` (`templates/consumer-review.yml`, emitted by
  `bootstrap-project.sh`) calls it from job `ci`, so the check is
  `ci / claude-review`. It is a separate file from `pr.yml`: adding the trigger there would rerun every
  PR check in the base context under duplicate names. The `@sha` pin is read from the default branch,
  so a PR's own pin bump never changes its reviewer.
- **Job shape.** The first step fails unless the event is `pull_request_target`. The runner is the
  hard-coded `[self-hosted, ci-fresh]`: one throwaway JIT runner per job in an Incus container built from
  the `shipyard-fresh` image, so no state survives the job and no other job shares the container (an input
  would let a caller route PR data onto another runner; see `SELF_HOSTED_RUNNERS.md`). The job has no `if:` or `needs:` (a skipped job reports success to a required check). There is no
  `github.actor != 'claude[bot]'` guard for the same reason.
- **Credentials.** `environment: review`, limited to deployment branch `main`, holds
  the variable `SHIPYARD_APP_CLIENT_ID`, the secret `SHIPYARD_APP_PRIVATE_KEY` and
  origin-bound `SHIPYARD_REVIEW_BROKER_TOKEN` (`rollout-consumers.sh --add-review` refuses a repo missing any of them).
  Claude authentication is fetched from the broker with that bound identity.
  GitHub evaluates environment rules for `pull_request_target` against the default branch, so a
  `pull_request` job from a PR branch is refused them.
- **Routing.** The job records the PR size and uses `claude-opus-5-5` or `gpt-6.1-sol` at `xhigh` for every
  tier and fallback. The router excludes exhausted providers and orders measured providers by the lowest
  maximum usage across their reported, unscoped windows. Unknown usage comes after measured usage, and
  Claude wins ties. Model-scoped windows appear in the summary. The router marks a first choice with
  unknown usage or at least 85% used as a last resort. The job tries the next eligible provider if the
  first produces no verdict and sends one verdict to the publisher. `SHIPYARD_REVIEW_PROVIDERS` is the
  kill switch. Without the broker credential, neither provider can obtain its authentication.
  The merge rejects a verdict that quotes the Claude setup token or the leased Codex login. A JWT counts only by its
  signature, since its header and claims are shared by every token of the issuer. See `REVIEW_BROKER.md`.
- **PR as data.** The base branch is the only checkout. The PR head is fetched as git objects with
  `transfer.fsckObjects` and verified against the event's head SHA. Both providers receive the diff,
  touched paths, PR description, bounded review history, and an inventory of Git revisions. Both
  reviewers use the same read-only MCP tool to list paths, search literal text and read files at
  the exact base and head commits. Claude reads PR metadata from files. Codex receives it on
  stdin and returns its verdict in one session. Source, PR text and discussion are untrusted
  data. The review requires both primary revisions. Claude's execution record must show a connected
  source tool, and Codex requires the server at startup. The Claude action uses the job's `github.token`.
- **Related source.** With reciprocal groups enabled, source preparation uses a contents-read
  token to resolve the private policy repository named by `SHIPYARD_REVIEW_POLICY_REPO` and fetch its default-branch head,
  which must be the commit the API resolved. It reads group lists from Git objects under `review-groups/`. The PR's base repository
  can read the resolved default branches and exact `Depends-On` PR heads of its direct co-members.
  Missing or invalid policy stops preparation. The inventory records unavailable peer revisions.
  Reviewers identify material gaps in their summaries. The source tool runs without credentials
  and reads local Git objects.
  See [onboarding](ONBOARDING.md#related-source-for-review) for token scopes and limits.
- **Pin reachability (the `PIN REACHABILITY` block).** A pin-only PR installs a future reviewer that
  nobody reviews, so every PR is checked, before any review or skip can pass. What counts as a pin is
  decided by a YAML parser, never by matching text: for every changed `.yml`/`.yaml` file under `.github/`
  and every `action.yml`/`action.yaml` anywhere, and for the whole base tree, the block loads the base and
  head blobs with the embedded strict loader (a Ruby script run by the `shipyard-fresh` image's Ruby
  3.2.3, whose standard library includes Psych; nothing is installed at job time) and collects every resolved `uses` value, job-level and step-level. The
  loader fails the job on a parse error, a duplicate or merge key, an anchor, alias or explicit tag, a
  second document or directive, a `uses` that is not a scalar, and on any resolved value that names
  `hwhh/shipyard` (case-insensitively) other than exactly
  `hwhh/shipyard/.github/workflows/<name>.yml@<40 lowercase hex>` or
  `hwhh/shipyard/.github/actions/<name>@<40 lowercase hex>`. YAML escapes and line breaks therefore resolve
  to the pin they spell, and every other spelling is refused instead of normalised. (A base ref that is
  not pinned yet, such as `@main`, is read from the base only, so a repository can move off it.) Any
  changed non-YAML file under `.github/workflows/`, and any symlink where GitHub loads YAML, fails the
  job. The pins a PR adds are counted per file as a multiset, so moving a job to a pin the file already
  holds still adds it. Each added pin must be a commit on Shipyard's `main`, and a descendant of (or the
  same commit as) every pin of the same workflow anywhere on the base, so a downgrade mixed with other
  changes and a clean verdict is refused too. The comparisons use a short-lived, contents-read token for
  the Shipyard GitHub App, minted by `actions/create-github-app-token` from the App's client id and scoped
  to `shipyard` (a consumer's `GITHUB_TOKEN` cannot read the private Shipyard repository). The self-checkout in pr-ci, release-orchestrator and
  pr-review relies on Shipyard being public, so no consumer may pin a revision with it until after the repository is
  public (cutover runbook). A missing
  credential, a minting failure or any API error fails the job with a named error; there is no fallback to
  a review. A file on the base that the loader refuses blocks every PR in that repository until the owner
  repairs it on `main` (a PR cannot, since the base is what is read).
- **Gate (the `REVIEW GATE` block).** Every PR must pass pin reachability. A qualifying pin-only
  bump outside the enrolled dispatch branches can then pass. All other PRs require a valid verdict
  for the current head SHA resolved from the API, with no blocking findings. Enrolled branches
  also require verified context.

Deliberately not covered: a PR can still add a `pull_request` job that reports a check named
`ci / claude-review` (the ruleset matches by name; App attestation via `integration_id` is deferred),
a broken reviewer on `main` also reviews its own fix (the repository owner's PR-only bypass is the
break-glass; agents have none), "a commit on Shipyard's main" is only as trustworthy as Shipyard's
`main`, and the OAuth token remains a repository secret in each consumer until the migration ends
(`docs/CONSUMER_ROLLOUT.md`).

## Safety rails

The **merge is human-gated** (a person clicks Merge after the checks are green, or the
repository owner explicitly invokes the PR-only break-glass bypass). The **release** still
fires automatically from that merge, so its deploy-time rails remain automated:

- **Invariant guard, twice.** Runs as a required PR check *and* again before any deploy.
  For app-one it asserts the read-only guard functions still exist (`assert_read_only`,
  Plaid `_guard`) and that no order/trade/transfer call site was introduced. A red guard
  means the PR cannot merge and the release cannot deploy.
- **Green by default.** The ruleset requires the gate + guard + Semgrep + review checks.
  A red or missing check cannot be merged normally; only the repository owner can choose
  the PR-only break-glass bypass. Direct pushes remain protected.
- **Health-check + auto-rollback.** The on-prem deploy ends in a health-check; a nonzero
  exit triggers the rollback step (relaunch the last-good image). Keep a one-command
  kill switch documented in the project.

To add a human approval gate later, give a deploy job `environment: production` and set
required reviewers in repo Settings → Environments (note: required reviewers on private
repos need a GitHub Team plan).

## Isolation model (iso-runtime)

A `SLOT` (0–15) is hashed from the worktree name. Every address is `base + SLOT`
(Metro, idb companion, mock API, auth emulator, web debug, Android console) and the iOS
simulator lives in a **private `simctl --set` device set** so an agent can't even
enumerate another's devices. The one rule: never `booted`, never a default port — always
target an explicit `--udid` / `-s serial`. This is what makes parallel agents safe;
computer-use (one shared cursor) fundamentally cannot do this.

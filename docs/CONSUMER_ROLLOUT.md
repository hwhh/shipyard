# Consumer rollout

The operator's private deployment repo runs the scheduled `Roll out Shipyard consumers` workflow twice a day, canary first, from one `prepare` job. There is no push trigger. In the commands below `DEPLOY_REPO` is the operator's deployment repo checkout. Shipyard ships only `scripts/rollout-consumers.sh`, which refuses to run unless `SHIPYARD_CONSUMERS_FILE` names the operator's roster (a JSON array of `owner/repo`); the roster and the workflow live in that private repo, not here.

- **Canary stage, 04:23 UTC.** Rolls `example-org/job-dispatcher-canary` to the newest `origin/main` commit that changes
  something consumers pin (`scripts/rollout-target.sh canary-target`). An open canary rollout PR is left alone;
  one older than 26 hours fails the run.
- **Fan-out stage, 10:53 UTC.** Rolls every other registered consumer to the pin the canary has merged, and only if
  the canary's last merged rollout PR head pins that SHA and its PR CI run has a successful `ci / gate` job. An
  unfinished or failed run, or no merged rollout PR, fails the run and rolls nothing.

## Holding fan-out

There is no pause variable or label. Fan-out is gated only by the canary's merged rollout PR and its green CI, so to
hold it for a change like the policy-reading review workflow, disable the workflow in the deployment repo before merging the change. A disabled workflow cannot be dispatched, so roll the
verified commit to the canary with the owner-run script instead:

```bash
SHIPYARD_CONSUMERS_FILE="$DEPLOY_REPO/consumers.json" scripts/rollout-consumers.sh --sha <target_sha> --repo example-org/job-dispatcher-canary
```

Verify the canary on its new pin, then run `scripts/setup-review-environment.sh --check` for every consumer in
the roster. Re-enable the workflow only after the canary and every consumer's check pass.

The workflow opens one PR in each repo listed in the roster and
replaces every `hwhh/shipyard` reusable-workflow reference with the exact 40-character
Shipyard commit SHA. The rollout requests squash auto-merge for the expected PR head.
GitHub merges it after all required checks and reviews pass. For a repo with changes to
roll out, the command checks that auto-merge and squash merging are enabled before
pushing a branch or writing a PR.

The rollout uses the stable `ci/shipyard-rollout` branch in each consumer. If another
Shipyard merge lands before a rollout PR is merged, the same branch and PR are updated
in place. Runs on `main` queue rather than cancel one another, and the matrix allows up
to four repositories to run in parallel as isolated CI-listener capacity permits. One
repository's authentication or branch problem does not block the others, and the rollout
does not depend on GitHub-hosted runner billing.

## Repository settings and token setup

Every registered consumer needs **Allow auto-merge** and **Allow squash merging** enabled
in its repository settings. `scripts/setup-ruleset.sh` enables auto-merge only when
`--allow-auto-merge` is passed immediately after the repository argument.

For a repo with its required checks already configured, enable auto-merge directly:

```bash
gh api -X PATCH repos/OWNER/REPO -F allow_auto_merge=true
```

### Dedicated rollout GitHub App

Register a private GitHub App owned by `hwhh`, for example **hwhh-shipyard-rollout**, with
homepage `https://github.com/hwhh/shipyard`. Choose **Only on this account**, disable the webhook,
and leave user authorization, organization permissions and repository ruleset bypasses unconfigured.
Grant **Contents**, **Pull requests** and **Workflows** **Read and write**, and **Actions** **Read-only**.
GitHub also grants Metadata read automatically. The write permissions let each job push the workflow pin
branch and open or update its PR under the consumer's existing checks and squash auto-merge settings.
Actions read is requested only on the read-only canary token that `prepare` mints, to read the canary's
workflow runs and jobs for the `ci / gate` check; no consumer write token carries it.
To add it to the existing App, open **Settings → Developer settings → GitHub Apps → the App → Permissions &
events**, set **Actions** to **Read-only** and save. GitHub then asks the owner to accept the new permissions
on the installation (**Settings → Applications → Installed GitHub Apps → Configure**, or the notice emailed
to the owner). Until that is approved, the canary mint fails and every scheduled run fails in `prepare`.
[Register a GitHub App](https://github.com/settings/apps/new)

Install it on **Only select repositories** under `hwhh`. Select exactly the names printed by
`jq -r '.[]' "$SHIPYARD_CONSUMERS_FILE"`. Shipyard itself does not need installation.
With owner access, verify the installed account, selected repository list and effective App permissions
against the registry and the four grants above. Record that comparison without key or token values.
Reconcile the selection whenever a consumer joins or leaves.
[Manage installations](https://github.com/settings/installations)

Generate the App's private key. Retain a recoverable owner-only copy or verify the owner's
ability to issue a replacement. In the **production** environment (**Settings → Environments**) of the repository that runs the rollout workflow (the operator's private deployment repo),
require **Selected branches and tags** with the single branch rule `main` and zero tag rules.
Set the environment variable `SHIPYARD_ROLLOUT_APP_CLIENT_ID` to the App's **Client ID** and
the environment secret `SHIPYARD_ROLLOUT_APP_PRIVATE_KEY` to the PEM. Both belong only to
that production environment. Each matrix job requests an installation token limited to
its registered consumer and the three write permissions. The pinned action attempts revocation at job completion. A revocation failure produces a warning,
and GitHub expires the token within an hour. PR validation receives neither the signer nor a token. `prepare` receives the signer only to mint the
canary's read-only token (Contents, Pull requests and Actions read) and never a consumer write token.
[Manage the App](https://github.com/settings/apps)

### Qualify and switch an existing rollout

1. Keep the existing workflow and token active during preparation. On the owner's trusted machine,
   from the candidate checkout, update `origin/main` and run the command below with the original
   private PEM (owner-only mode, e.g. 0600). It requires Python 3, Node 24, Bash, Git, gh, jq and
   Ruby or Docker. It downloads the public, pinned token action into a private temporary directory.
   For every registered consumer, it requests the exact write grant (the canary's token also asks for Actions read
   and lists its workflow runs, so it fails until the owner grants that), verifies that GitHub returns
   just that repository and permits squash auto-merge, previews the normal rollout against main,
   and revokes the token.
   No consumer branch or PR is written. Only repository names and results are printed.

   ```bash
   git fetch origin main
   SHIPYARD_CONSUMERS_FILE="$DEPLOY_REPO/consumers.json" SHIPYARD_CANARY_REPO=owner/canary \
     python3 scripts/qualify-rollout-app.py "$ROLLOUT_APP_CLIENT_ID" "$ROLLOUT_APP_PEM"
   ```

2. Check the protected environment variable and secret names, and confirm the key has no
   repository-level, organization-wide or other broadly accessible copy. Keep the old rollout
   working until the App, recovery and the [Box02 cutover prerequisites](SELF_HOSTED_RUNNERS.md)
   are ready. Local qualification proves the owner-held key, single-target grants and previews.
   Only a protected job on main can prove the actual GitHub environment binding. A dry run cannot
   prove a future write will pass every branch rule.
3. Pause new rollouts and retries, drain old matrix jobs, and keep ordinary PR CI running. Land
   the reviewed workflow during that pause. This change runs both preparation and the signing jobs
   on `[self-hosted, ci-deploy-vm-02]`. PR validation stays on the separate `ci-fresh` lane. Rollouts
   now start only from the schedules or a manual dispatch. Confirm any pending caller-label change preserves the
   protected job and its App mint before landing it.
4. Retire the old `SHIPYARD_ROLLOUT_TOKEN` copies and provider grant after qualifying the
   replacement and draining its old readers. Follow the Box02 activation order, including
   retirement of broader access before enabling the pool. During the release pause, run **Roll
   out Shipyard consumers** from **main** with a full `target_sha` reachable from `origin/main` (for example
   `git rev-parse origin/main`), **dry_run** selected and **repository** empty. Without `target_sha` a dispatch
   runs one stage: the canary stage targets only the canary and fan-out excludes it, so neither previews every consumer.
   For every registered consumer, require a successful preview, the action’s post-job
   `Token revoked` confirmation, and cleanup of the guest and registration before resuming. On failure keep the pause, correct the installation or replace
   the protected key, then repeat qualification. The automated path always uses the App.

## Manual repair or preview

Actions → **Run workflow** takes these four inputs. `stage` is required, and it is ignored when `target_sha` is
set.

- `stage` (`canary` or `fan-out`): run one scheduled stage now, for example to retry a failed one.
- `target_sha`: break-glass. A full 40-character SHA reachable from Shipyard `origin/main`; it skips the stages, and
  the canary-first evidence, and rolls that SHA to every registered consumer.
- `repository`: with `target_sha` only, one registered `owner/repo` instead of all of them (to repair one consumer).
- `dry_run`: inspect the changes without pushing consumer branches or PRs.

`target_sha` runs still obey the no-downgrade guard below, but the dispatch has no `allow_downgrade` input: a
deliberate downgrade needs the local command.

The same preview is available locally:

```bash
SHIPYARD_CONSUMERS_FILE="$DEPLOY_REPO/consumers.json" \
  scripts/rollout-consumers.sh --sha "$(git rev-parse origin/main)" --dry-run
```

After configuring the ruleset, merge settings and token access, add the repo to
the operator's roster. The rollout fails if a registered repo no longer contains
a Shipyard caller, making registry drift visible instead of silently skipping it.

### No downgrades

The rollout never moves a pin backwards. Before rewriting a repo it reads every 40-hex Shipyard pin on
the consumer's default branch and on its pending `ci/shipyard-rollout` branch; a branch or tag ref such
as `@main` is replaced as before. A pin that descends from
`--sha` prints `skip: <repo> is at newer Shipyard <ref>`. A pin it cannot order against `--sha` (not a
commit in the local Shipyard history, such as a pin newer than an old checkout) prints
`skip: cannot order <ref> …`. Either way the repo gets no branch push and no PR write, the run
continues with the next repo and exits 0, and a pending newer rollout PR is left to merge forward. This
covers a pending `ci/shipyard-rollout` branch too, even when the repo is already at `--sha`.

A repo already at `--sha` stays a no-op, unless its pending `ci/shipyard-rollout` branch pins an older
ref (or, with `--allow-downgrade`, any other ref): then the run exits 1 for that repo, naming the branch
and its pin, because the open PR would otherwise stay armed. Close the PR and delete the branch first.

Break-glass, local only (not a workflow input): `--allow-downgrade` skips this check and rewrites every pin to `--sha` as usual,
replacing a pending newer rollout PR too. It cannot be combined with `--add-review`.

```bash
SHIPYARD_CONSUMERS_FILE="$DEPLOY_REPO/consumers.json" \
  scripts/rollout-consumers.sh --sha <older-main-sha> --repo owner/repo --allow-downgrade
```

### Staged rollout targets

`scripts/rollout-target.sh` picks the SHAs for a canary-first rollout. It prints one SHA on stdout,
or nothing, with reasons on stderr. Run it in a full (not shallow) Shipyard checkout with
`origin/main` fetched.

- `canary-target --current <pin>` prints the newest `origin/main` commit descending from `<pin>` that
  changes something consumers pin; a change merged in from a side branch yields its merge commit. Commits touching only `docs/**`, `tests/**`, top-level `*.md`,
  runner-host files or the rollout machinery itself do not count (`LOCAL_ONLY` in the script). With nothing relevant since
  `<pin>` it prints no SHA, says `up to date` and exits 0. A `<pin>` that is not a 40-character SHA,
  not a commit or not reachable from `origin/main`, or a shallow checkout or one without
  `origin/main`, exits 1.
- `canary-pin <checkout-dir>` prints the one Shipyard pin of every `hwhh/shipyard` reference in
  `<checkout-dir>/.github/workflows`, read with pr-review.yml's strict pin loader. Two different pins,
  a ref that is not a 40-hex commit on `origin/main` (such as `@main`), a file the loader refuses, or
  no Shipyard reference exits 1 naming the file.

## Moving the reviewer to the base branch

The Claude reviewer is moving from `pr-ci`'s `pull_request` job to the base-branch `pr-review`
workflow, called from a `review.yml` in each consumer (see `ARCHITECTURE.md`). `pr-review` runs on
`[self-hosted, ci-fresh]`, so a consumer needs membership in the box’s shared review pool before it gets a `review.yml`.

### `--add-review`

```bash
SHIPYARD_CONSUMERS_FILE="$DEPLOY_REPO/consumers.json" SHIPYARD_REVIEW_HOST=ops@review.example.com \
  scripts/rollout-consumers.sh --sha "$(git rev-parse origin/main)" --add-review [--repo owner/repo] [--dry-run]
```

`SHIPYARD_REVIEW_HOST` is required: set it to your own review pool's SSH destination (`[user@]host`);
`ops@review.example.com` is a placeholder.
`setup-review-environment.sh --enroll-broker` requires it too, for the identity and broker requests.

Run this command on the operator's Mac with SSH access to `ci-box-1.example.com` and the owner's GitHub login.
Before cloning, it checks that the pinned workflow requests `[self-hosted, ci-fresh]` and that the running
pool can serve the repo with its own credentials. This works when the pool has zero active guests.
It also verifies that the `review` environment restricts deployments to the `main` branch and contains the secrets
`SHIPYARD_APP_PRIVATE_KEY` and `SHIPYARD_REVIEW_BROKER_TOKEN` and the variable `SHIPYARD_APP_CLIENT_ID`.
Historical pins that read `secrets.CLAUDE_CODE_OAUTH_TOKEN` still require that secret. Enroll every consumer
with `setup-review-environment.sh --enroll-broker` before migrating to a central-Claude pin; name checks alone
cannot verify its stored broker identity. Then, in the clone, it refuses (pushing nothing) a `review.yml`
that does not call `pr-review.yml` (migrate it by hand), anything but exactly one `pr-ci` caller job, and a
`review_prompt` containing `${{`. A compatible `review.yml` that already calls `pr-review.yml` is skipped.
Otherwise it writes `review.yml` from `templates/consumer-review.yml` with the caller's job key,
`review_prompt` and `context_repo`, pinned to `--sha`, checks the change is that one file, and opens a PR from
`ci/shipyard-add-review`. Auto-merge is not armed: a new `pull_request_target` workflow is not a pin bump, so
each PR goes through review and its own checks. `--dry-run` prints the file and the target PR and writes nothing.

### Reviewer Actions read

For a target pin whose reviewer requires `actions: read`, use the same owner-run `--add-review`
command to prepare an existing generated caller. It adds the read grant at the reviewer job,
preserves the current pin and opens a manual PR from `ci/shipyard-add-review`. The workflow-level
permissions remain in place for unrelated jobs. Review and merge this grant before running the
normal pin rollout. If the script flags a custom permissions layout, add the grant to the
reviewer job in a reviewed manual PR while preserving the job's existing scopes.

Normal rollout checks permissions before pushing the target pin. Older target pins that do
not require Actions read continue to use the existing rollout path.

### The S2 guard

Once the `--sha`'s `pr-ci.yml` has no `claude-review` job, the normal rollout fails for any repository
without a `review.yml` calling `pr-review.yml` ("would remove <repo>'s reviewer; run --add-review first") and
pushes nothing. There is no exemption: a `pr-ci` caller cannot be detected reliably from text, so a strict
`review.yml` is the only test. With `review.yml` present, both pins
move in one commit.

### Order

Owner steps are the ones only a repository admin can do.

- **B1 (owner, one sitting, before the first `review.yml` merges).** On every consumer: create the environment
  `review` (deployment branches: `main`) and set the variable `SHIPYARD_APP_CLIENT_ID`. Then
  `scripts/setup-review-environment.sh --enroll-broker` for the protected broker identity and the other missing
  review environment entries (`REVIEW_BROKER.md`). Add any missing consumer to the dedicated rollout App's selected
  repository list.
- **B2 (owner).** Approve each workflow-touching leaf PR with `--owner-approved-gate-change <repo#N@sha>`.
- **B3 (owner).** Archive `example-org/job-dispatcher` or accept losing its reviewer: it pins `pr-ci@main`, so S2
  removes its reviewer at once.

1. **Shipyard guard** (this change): `--add-review` and the S2 guard. No runtime effect, since CI never passes
   `--add-review` and the guard fires only for an S2-shaped SHA. Rollback: revert.
2. **Repos with a hand-written `review.yml`** (ai-skills): switch it to a thin `pr-review.yml` caller by hand;
   re-seed its `review` environment only after the switch merges, so the old workflow never sees the new
   credentials; then swap the ruleset context to `ci / claude-review`. Rollback: merge a revert PR first, then
   swap the context back.
3. **Canary, then the rest:** `--add-review --repo <canary>`; the next pin-only rollout PR must pass
   `ci / claude-review` from a `fresh-<repo>-*` runner with pin reachability. Then run `--add-review` over the
   registry; it stops at the first failing repository and a rerun skips what already has `review.yml`.
   Rollback: a PR deleting `review.yml` (safe before S2, while the old reviewer still produces the check).
4. **Prove it on Shipyard:** a non-pin-only PR is green on Shipyard's own `ci / claude-review` (PR #69).
5. **Shipyard S2**, only after `review.yml` is on `main` in every registry repository: it deletes `pr-ci`'s
   `claude-review` job and moves Shipyard's rollout job to the fresh lane. Its rollout opens pin-only PRs that
   skip the review, pass pin reachability and auto-merge. Rollback: revert S2; the next rollout re-pins consumers
   to the revert (the duplicate-producer state).

For a central-Claude migration, hold fan-out, enroll the canary and prove a substantive review with Claude on
the new pin. Remove the canary’s environment-level `CLAUDE_CODE_OAUTH_TOKEN` and repeat that proof before
rolling out the new pin. Verify substantive protected reviews on each enrolled consumer before retiring its
old environment-level token. The repository-level `CLAUDE_CODE_OAUTH_TOKEN` stays: `bug-sweep.yml` and `templates/auto-fix.yml` still read it.

Between a consumer's `review.yml` merge and S2 both reviewers publish a check named `ci / claude-review`; keep
that window short.

Rollout PRs keep merging on their own, but once a consumer has `review.yml`, every PR there
(pin-only ones included) needs the `review` environment's App credential: without it
`ci / claude-review` fails with `pin-reachability: no Shipyard read credential`, and the rollout PR
waits for the owner.

Until a `pr-ci` consumer has that credential (repository variable `SHIPYARD_APP_CLIENT_ID`, secret
`SHIPYARD_APP_PRIVATE_KEY`) and Ruby on its review runner, its rollout PRs get a full Claude review; they
still merge on their own once it is clean.

The pin check reads every `.yml`/`.yaml` under `.github/` and every `action.yml` on the consumer's
default branch with a strict YAML loader. Check this before adding `review.yml`: a file there that uses anchors,
aliases, explicit tags, merge keys or duplicate keys, or that names `hwhh/shipyard` in any form other
than `…/.github/workflows/<name>.yml@<sha>` (or `@main` before its first pin), makes every PR fail with
`pin-reachability: cannot read the Shipyard pins in base:<path>` until the owner repairs it on `main`.

Not in this change, by decision: App attestation of the check (a `pull_request` job can still
report a check of the same name), a gate-level bypass for a broken reviewer (the owner's PR-only
bypass is the break-glass), and a separate token for auto-fix and bug-sweep.

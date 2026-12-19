# Onboarding a project to shipyard

`bootstrap-project.sh` generates PR gates, on-prem review, and release workflows for your
stack. It pins each generated Shipyard caller to the exact commit at Shipyard's `main` when
you run it. Bootstrap needs HTTPS Git read access to Shipyard. If your checkout uses SSH,
run `gh auth setup-git` once with your authorized GitHub login. Add `--setup-review --enroll-broker` to provision
the private repository’s review environment during generation. Use the standalone command below
for existing checkouts.

## TL;DR

```bash
S=~/Projects/shipyard/scripts

# 1. Enroll both pools for this preset (see "Set up the CI runners"), then run bootstrap.
$S/bootstrap-project.sh --path ~/Projects/myapp --stack expo-yarn \
    --setup-ci ci-box-1.example.com ops@ci-box-2.example.com \
    --context-repo example-org/myapp-backend --push          # omit --push to write files locally

# 2. Configure the protected review environment and supply the missing inputs below.
$S/setup-review-environment.sh --path ~/Projects/myapp --repo example-org/myapp --enroll-broker
#    Restrict the production environment to the default branch and place the release credentials there.

# 3. Merge the onboarding PR by hand.

# 4. Set up required checks and enable auto-merge for future pin rollouts.
#    Run after the merge so check contexts exist. Confirm squash merging is enabled.
$S/setup-ruleset.sh example-org/myapp --allow-auto-merge

# 5. On-prem deploy? Give the repo its own runner on the box
$S/register-runner.sh example-org/myapp sysmgr@box.example.com

# 6. Add the repo to the operator's consumer roster and select it in the rollout App installation.
```

That's it. Everything below is the detail behind each step.

The ruleset requires every configured check for normal merges and gives the repository
owner a PR-only break-glass bypass. It cannot be used for a direct push; the owner must
open the PR and explicitly choose the bypass-and-merge option in GitHub's merge box.

To audit merge settings across the personal repositories owned by your current GitHub CLI
login, run `python3 scripts/reconcile-merge-policy.py --owner hwhh` from Shipyard. Add
`--apply` to make required status checks loose, give the owner PR-only bypass on existing
active branch rulesets, and turn off optional Update branch suggestions. The command
reports classic or inherited protection and overlapping role bypasses for manual review.

## Pick a stack

| `--stack` | Gate | Release | Use for |
|---|---|---|---|
| `python-uv` | ruff + pyright + pytest | on-prem (own runner) | uv/Python services |
| `expo-npm` | `npm ci` + lint | EAS iOS build | React Native / Expo (npm) |
| `expo-yarn` | corepack + yarn + tsc + lint + test | EAS iOS build | React Native / Expo (Yarn 4) |
| `java-gradle` | `./gradlew compile…` | on-prem (own runner) | Java / Spring (Gradle) |
| `static-cfpages` | `npm ci` + build | Cloudflare Pages | static sites |
| `node-spa` | `npm ci` + build | dispatch → backend deploy | an SPA built into another repo's image |
| `swift-vapor` | `swift build` + `swift test` in `swift:6.2-noble` | on-prem (own runner) | Vapor / server-side Swift |
| `swift-spm` | none by default — needs macOS (see below) | none | SwiftPM packages, xcodegen/Xcode apps |

`bootstrap-project.sh` also writes `review.yml`, the caller of the base-branch reviewer (`pr-review`),
carrying the same review prompt as `pr.yml`. It is a separate file because it runs on
`pull_request_target`; do not merge it into `pr.yml`.

The generated files have `# EDIT:` markers for the few repo-specific bits (package dir, Node/Java
version, deploy path + command, the review prompt). Everything else is done.

## Set up the CI runners

Pass the Box01 pool operator and Box02 runner operator SSH destinations to `--setup-ci`.
The GitHub CLI login needs admin access to the private, non-archived GitHub.com repository at
the checkout's origin. Its default branch must be `main`. With `--push`, the checkout's
push destination must point to the same repository.

Enroll the repository in the Box01 pool roster and the queue App installation before
setup. Bootstrap checks the active scheduler's `ready` result against that repository.
Ordinary PR jobs request `[self-hosted, ci-fresh]`. The Swift Vapor Docker gate requests
`[self-hosted, ci-fresh-vm]`; setup checks that the worker's configured fingerprint names
a local x86-64 VM image. Swift SPM retains its macOS gate. Generated JavaScript PRs use the
job's read-only package permission. Grant the consuming repository Actions read access to
each private registry package it installs.

Before running `--setup-ci`, land and install a reviewed Box02 enrollment for the repository.
Add its immutable repository ID, default branch and approved workflow events and job names
to the Box02 `ci-deploy-policy.json` (read from beside the worker executable). Include the repository in the deployment repo's `ci-deploy-repos.json`
and add it to the deploy reader App installation, which also registers its runners.
Exercise the matching and refused routes through the worker's deploy-demand CLI in that enrollment PR.
The generated workflows request the following Box02 jobs.

| Preset | Workflow | Event | Queued job name |
| --- | --- | --- | --- |
| All eight | `auto-fix.yml` | `issue_comment`, `workflow_run` | `fix` |
| Python, Java, Swift Vapor, both Expo presets | `release.yml` | `push`, `workflow_dispatch` | `release / detect`, `release / guard` |
| Both Expo presets | `release.yml` | `push`, `workflow_dispatch` | `release / deploy-ios` |
| Both Expo presets | `submit.yml` | `workflow_dispatch` | `submit / submit` |
| Static Cloudflare Pages | `deploy.yml` | `push`, `workflow_dispatch` | `deploy` |
| Node SPA | `release.yml` | `push`, `workflow_dispatch` | `trigger` |

If a caller also enables Android builds or landing deploys in the release orchestrator,
qualify `release / deploy-android` or `release / deploy-landing` on its actual release events.
An optional Android submission caller also needs its own workflow path and `submit / submit`
job qualified for `workflow_dispatch`. Before repinning an existing caller, verify its
effective selectors, installed job policy and production environment for every enabled surface.

Compare these names with the repository's actual workflows before applying the preset.
For example, an existing `release.yml` that queues `trigger-onprem` has a different policy
from the generated Node SPA workflow. A repository already enrolled for another job still
needs reviewed coverage for each generated route. Use generate-only mode in a scratch checkout
to review the output before cutover.

Bootstrap checks that the Box02 deploy service is active and calls its installed
`ci-fresh-pool.py --deploy ready` for the repository. This verifies policy membership,
queue access and the registration grant. Per-job authorization is checked when a job
appears in the queue, so a successful readiness check still requires the enrollment review above.
After both pools pass, bootstrap provisions one persistent, repository-scoped `ci-main-02` listener in the existing
`ci-build-02` guest and waits for its exact registration to come online. A rerun accepts an
already-online matching registration. An offline runner, mismatched labels or an existing
directory without the corresponding registration requires inspection. A differing existing
workflow, including a different Shipyard pin, also stops setup.

Repo-scoped on-prem deploys keep their dedicated runner.

## Secrets matrix

Configure the private repository's `production` environment to allow only its exact default branch.
Place each release credential there before enabling the job that consumes it. For example,
`scripts/set-secret.sh EXPO_TOKEN --env production example-org/myapp` prompts for the value.
When migrating existing callers, verify every consumer of the credential uses the protected
environment, then retire the repository-level copy. The fixer has separate repository credentials.

When calling a reusable release workflow, pass the names needed for the enabled jobs even
when their values exist only in `production`. The called job selects the environment and
receives its value for each forwarded name. [GitHub reusable workflow secrets](https://docs.github.com/en/actions/how-tos/reuse-automations/reuse-workflows#using-inputs-and-secrets-in-a-reusable-workflow)

| Secret | Needed when | Scope to generate |
|---|---|---|
| `EXPO_TOKEN` | `production`, Expo builds and submissions | Expo access token |
| `GOOGLE_SERVICE_ACCOUNT_KEY_B64` | `production`, optional Android submission | Base64-encoded Google Play service account key |
| `CLOUDFLARE_API_TOKEN` | `production`, static Pages and optional landing deploy | Cloudflare token with Pages edit access |
| `CLOUDFLARE_ACCOUNT_ID` | `production`, optional release-orchestrator landing deploy | Cloudflare account identifier |
| `FIXER_TOKEN` | the auto-fixer; also lets the reviewer resolve/unresolve its review threads (GitHub refuses those mutations for `GITHUB_TOKEN` — without it the review still publishes, with a warning) | fine-grained PAT, **Contents R+W + Pull requests R+W** on this repo |
| `DEPLOY_DISPATCH_TOKEN` | `production`, Node SPA dispatch to its backend | fine-grained PAT, **Contents R+W** on the target backend repo |

### Private build dependencies

The generated Swift Vapor gate runs `swift build` and `swift test` against public package
URLs. Current-repository PR metadata uses GitHub's run token. `--context-repo` and
`Depends-On` identify a dependency. Private access requires separate authorization.

For each approved private caller and target, the target must be selected in the source
App installation and the broker must authorize that direction by repository ID. After
the owner activates the reviewed producer SHA on the broker, the caller adds a sibling
job calling Shipyard's pinned `build-context.yml` with `id-token: write`. Before its pin points at
a Shipyard release with this producer, set the caller repository variable `SHIPYARD_BUILD_SOURCE`
to `{"peer":"owner/name","profile":"<profile>"}`, with `profile` one of `metadata`, `checkout`,
`pinned-xcode`, `swift-lock` or `pinned-checkout`. Spell `peer` exactly as GitHub shows the
repository name, case included. A missing or invalid value fails preparation before any network call. The broker
verifies the isolated producer's identity and issues a short-lived token for that one
target. A metadata lookup requests the read permission for its endpoint. A checkout
requests Contents and Pull requests read so it can verify a linked PR and fetch its Git
revision. The gate receives verified metadata or a credential-free Git bundle from the
same private run. The artifact expires after one day.

Pass `toJSON(needs.prepare)` as `prepared_context` to `pr-ci.yml`. Use `if: ${{ !cancelled() }}`
on the caller so a failed preparation reaches the required dependency check and a canceled run can stop. Verify an
actual PR against the enrolled peer. For a source checkout, confirm the build consumed
the expected commit. Each run requests a fresh installation token and revokes it after
the read. If the runner stops first, the token expires within one hour. The App signing
key lives on the broker. GitHub gives it no fixed expiry, and an owner can rotate it
centrally. [GitHub App key lifecycle](https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/managing-private-keys-for-github-apps)

### The `review` environment (base-branch reviewer)

`review.yml` runs on `pull_request_target`. Its credentials belong in the `review` environment
with a single deployment policy for the **branch** `main`. Run this as the repository owner
using the GitHub CLI. The script checks the checkout’s GitHub origin, repository name, privacy,
default branch and admin access before creating the environment. It then reports missing names.
Routine setup retains existing credentials and protection rules. Use `--enroll-broker` to create or replace
the origin-bound broker credential for every reviewer, grouped or standalone. An existing environment with a broader policy requires the owner to correct its deployment branches first. If creation stops before
the branch rule is added, add the `main` branch rule in Settings → Environments → review and rerun.

Configure the [broker's central Claude setup token](REVIEW_BROKER.md#claude-inference-access) first, and the source App for grouped reviewers.
Enrollment requires Node.js, the owner's GitHub CLI login and SSH access to `ci-box-1.example.com`.
Keep the four owner-supplied files outside the project checkout, with the complete PEM for the pin reader.
Python 3 checks their physical paths and requires a single hard link per file. With `--push`,
bootstrap commits only the files it generated. [Broker setup](REVIEW_BROKER.md#owner-steps-in-order)


```bash
$S/bootstrap-project.sh --path ~/Projects/myapp --stack expo-yarn --repo example-org/myapp \
  --setup-review --enroll-broker \
  --input SHIPYARD_APP_PRIVATE_KEY /secure/review/pin-reader.pem \
  --input SHIPYARD_APP_CLIENT_ID /secure/review/pin-reader-client-id \
  --input SHIPYARD_REVIEW_POLICY_REPO /secure/review/policy-repo \
  --input SHIPYARD_REVIEW_BROKER_URL /secure/review/broker-url
```

Run it with `SHIPYARD_REVIEW_HOST=ops@review.example.com` (the review pool's SSH destination) and
`SHIPYARD_REVIEW_BROKER_URL=http://broker.example.test:8787` exported. `policy-repo` is a file holding one
private `owner/name` line, for example `example-org/review-policy`. `broker-url` is a file holding the same
`http(s)://host[:port]` line; it is stored as the `SHIPYARD_REVIEW_BROKER_URL` variable, which the workflow reads. A
stored value wins over the file, and setup (and `--check`) fails while either variable is missing or malformed.

For an existing reviewer, use the standalone entry point. It verifies the private origin and
immutable GitHub repository ID. The host derives a bearer specific to that origin. Setup verifies
central Claude readiness with an authenticated HEAD request that returns no credential. If there are
direct peers, setup requests a source token for them, verifies their default commits and pull-list access, and uses the
owner login to identify a real PR in each repository that has one. It matches each selected PR's
App-readable API head to its Git ref. After these checks pass, setup places the same bearer in
the protected `SHIPYARD_REVIEW_BROKER_TOKEN` secret. One setup should run at a time per repository.

```bash
$S/setup-review-environment.sh --path ~/Projects/myapp --repo example-org/myapp --enroll-broker
```

If enrollment names an unavailable repository, check its current name and open GitHub **Settings →
Applications → Installed GitHub Apps → Configure** for the review source App. Select the named
private repository and save, then rerun. Keep Contents and Pull requests at Read. An ambiguous
broker denial requires checking the installation, signing configuration and current group on the broker.
Use `--check` to verify existing protection and credential names without writing. GitHub does not
return secret values, so this cannot establish that a stored broker credential is origin-bound or accepted.
Rerun `--enroll-broker` before adopting a new broker-authenticated pin. Add
`--require-group` to require a peer at current reviewed Shipyard main. Combined bootstrap verifies
that main matches its generated pin. A source-only group member needs no reviewer environment.

The reviewer uses the following entries.

| Kind | Name | Value |
|---|---|---|
| variable | `SHIPYARD_APP_CLIENT_ID` | client id (`Iv…`) of the read-only Shipyard GitHub App |
| secret | `SHIPYARD_APP_PRIVATE_KEY` | that App's private key |
| secret | `SHIPYARD_REVIEW_BROKER_TOKEN` | the origin-bound identity placed by `--enroll-broker` |

The generated caller passes the two required reviewer secrets by name, plus the optional `FIXER_TOKEN` for resolving threads. The called job selects the protected `review` environment, where those values take precedence. [GitHub reusable workflows](https://docs.github.com/en/actions/how-tos/reuse-automations/reuse-workflows#using-inputs-and-secrets-in-a-reusable-workflow)

Add the private repo to the deployment repo's `ci-fresh-repos.json` and install the updated membership on
`ci-box-1.example.com`. Add the new repo to the queue App installation, which has Actions read for the
queue and Administration write for JIT runner registration. Install the matching receiver roster, create the new wake
file as described in the host pool setup and restart the webhook system service. After switching
the host’s release symlink, restart the dispatcher
so it loads that release and its membership. Existing jobs run in independent services. Then verify
both App permissions with `ci-fresh-pool.py ready` before merging the onboarding PR.

```bash
ssh sysmgr@ci-box-1.example.com 'systemctl --user try-restart shipyard-fresh-pool.service && systemctl --user is-active --quiet shipyard-fresh-pool.service'
printf '%s\n' example-org/myapp | ssh sysmgr@ci-box-1.example.com '~/.local/lib/shipyard-pool/ci-fresh-pool.py ready'
```

The first queued `[self-hosted, ci-fresh]` job can then use any available guest.
See the [host pool setup](SELF_HOSTED_RUNNERS.md#host-wide-review-pool).
After merging the onboarding PR and setting up the ruleset, select the repo in the rollout App installation
and register it for future pin updates. See [Consumer rollout](CONSUMER_ROLLOUT.md).

The Shipyard pin-reader App needs **Contents: Read** only and is installed on `hwhh/shipyard` and, for review groups, on the private policy repository
(`SHIPYARD_REVIEW_POLICY_REPO`) too; install it there before adopting a workflow that reads the policy (its client id
is on the App's settings page). The job mints one short-lived token for Shipyard to verify the pins in every PR, and,
for a PR that needs shared source, a second one scoped to the policy repository alone. With either value missing the
`ci / claude-review` check fails with a named error; it never falls back to a review without the pin check.
Protected reviews receive Claude authentication from the broker. After migrating an existing pinned
caller and proving a substantive Claude review, remove its obsolete `CLAUDE_CODE_OAUTH_TOKEN`
from the review environment. If you enable the optional auto-fixer or bug sweep, set a repository-level
`CLAUDE_CODE_OAUTH_TOKEN`. Those jobs do not use the `review` environment.

## Swift: the macOS gate problem

`swift-vapor` gates run the official Swift container inside a disposable Box01 Docker VM, which
matches the service deployment platform, so the gate compiles against the libc it will run on.

`swift-spm` is the awkward one: anything targeting an Apple platform needs macOS. The preset
keeps its compile command empty until the package/app-specific command is filled in, but sets
`gate_runs_on` to `macos-latest`. Only the gate and cross-repo contract use that runner;
dependency metadata, the invariant guard, UI evidence, and Semgrep use the shared Linux CI pool.
The base-branch review uses its own `ci-fresh` runner.
Use an isolated self-hosted Mac label when hosted macOS cost is undesirable.

Because that repo has no `gate` job, don't put `ci / gate` in its required-checks ruleset —
a required check that never runs blocks every PR forever.

## Paired cross-repo PRs

Put exactly one uncommented metadata line in the dependent PR body:

```text
Depends-On: example-org/peer-lib#13
```

When `context_repo` and `cross_repo_contract_command` are configured, an ordinary PR runs
the contract against the context repo's exact default-branch SHA. If the consumer pins a
specific dependency commit, set `context_revision_command` to a command whose only output is
that lowercase 40-character SHA. The contract/build job requires that exact checkout.
`Depends-On` overrides either revision for the contract with the dependency PR's exact head SHA,
fetched from `refs/pull/13/head`.
The contract runs inside the required `ci / gate` job with `DEPENDENCY_DIR`,
`DEPENDENCY_REPO`, `DEPENDENCY_PR`, and `DEPENDENCY_SHA` set. The required invariant job
blocks the dependent PR until the dependency has merged; rerun the dependent PR afterward.
Generated callers include the `edited` activity so adding or correcting metadata starts a
fresh, superseding run.

The default `reject_floating_dependency_pins: true` rejects SwiftPM `.branch(...)` and
`.package(..., branch: ...)` declarations plus `branch:` in XcodeGen project files, so a
prose “do not merge” note cannot leave a mutable dependency pin behind.

## Related source for review

Once the consumer adopts the workflow that enables review groups, declare members in the private policy
repository (`SHIPYARD_REVIEW_POLICY_REPO`, required) under `review-groups/`. Each YAML file lists the `owner/repo` names in one
group. All members can read each other's resolved default branches and linked PR heads. Membership
applies only to repositories that appear together in a list, even when lists overlap. A review may
quote a group member's private source in a PR comment, so consider who can read comments in each
member repository. Rolling out groups the first time requires each consumer to adopt a Shipyard
pin whose review-source action reads the policy repository, and the broker to have `review-policy-repo` set
([Review groups repository](REVIEW_BROKER.md#review-groups-repository)). After that, later group edits go to
the policy repository's default branch and need no consumer pin change: an addition needs only the App
installation grant for the new member, and the broker applies a removal on the next mint. A consumer on an older
pin that still requests a removed member receives `outside-current-group`. Previously issued tokens expire
within one hour. [Consumer rollout](CONSUMER_ROLLOUT.md)

Rollout order for the policy-reading pin:

1. Install the pin-reader App on the private policy repository (Contents: Read), and set
   `SHIPYARD_REVIEW_POLICY_REPO` and `SHIPYARD_REVIEW_BROKER_URL` in the `review` environment of Shipyard and of the
   canary consumer, before the canary adopts the pin.
2. Hold fan-out before merging this change (see [Holding fan-out](CONSUMER_ROLLOUT.md#holding-fan-out)). Resume only
   after a substantive (not pin-only) PR on the canary's new pin shows its run minted the policy token, fetched the
   policy and read an enrolled peer, and `setup-review-environment.sh --check` passes on every registered consumer.

With a workflow that captures discussion before preparing source, cite a GitHub PR URL or
`example-org/peer-lib#13` in the PR title, description, or review discussion. To give a reference
priority, put `Depends-On: example-org/peer-lib#13` or `Depends-On: https://github.com/example-org/peer-lib/pull/13`
on its own line in the description. The review action also accepts `Depends-On: #13` for the
current repository. If the PR uses the contract gate above, use its single `owner/repo#123`
metadata line.

The reviewer considers up to four distinct links to other PRs in the current repository and its
direct group peers, starting with explicit dependencies. It checks that the fetched
`refs/pull/13/head` matches the resolved head SHA and records that captured revision. In the review
caller, `context_repo` optionally gives a group peer's default branch the `repo` alias.

To give both reviewers official documentation, commit `.github/review-references.json` to the
consumer’s default branch. The [Shipyard catalog](../.github/review-references.json) shows the format.
Each entry names a public GitHub Markdown or text file at a full commit SHA and credits the source.
Optional `paths` select exact changed filenames or directory prefixes ending in `/`. With no paths
the reference applies to every review. The action reads the catalog at the PR base and fetches
up to three matching documents anonymously. Each available entry in the inventory's
`official_references` array includes its citation and the full document in `text_chunks`.
Each chunk occupies one line in the manifest, so reviewers can page through it by line and join
the strings in order without adding separators. Documents larger than 24 KiB are marked unavailable.

The trusted preparation step checks that the protected identity names the current repository
and immutable repository ID before requesting short-lived group access. A `source-identity-required`
receipt indicates an unenrolled identity. An `invalid-origin-identity` receipt calls for checking
the destination and re-enrolling the caller.
Consumers pinned to earlier actions still use their existing credentials.

After the broker-enabled pin lands on the caller's default branch, use a **subsequent substantive
PR** with a genuine `Depends-On: owner/peer#123` link to verify the stored credential. Confirm
the known peer PR head and default commit independently, then inspect the review job's **Prepare
source for review** logs. For a chosen review job, extract the JSON receipts with this command.

```bash
gh run view --repo OWNER/CALLER --job JOB_ID --log |
  awk -F '\t' '$2 == "Prepare source for review" && $3 ~ / review-source \{/ {
    sub(/^[^ ]+ review-source /, "", $3); print $3
  }' | jq -s .
```

The peer's `default` row and its numbered `pull` row must both show `code: available` and the
expected 40-character SHAs. A `git-ref-mismatch` records a ref that moved between API and Git.
A `pull-not-found` means the App could list pulls and GitHub returned 404 for that number.
`pull-list-access-unavailable` means the same credential also failed the list probe. Enrollment
checks and pin-only jobs do not exercise GitHub's stored review secret.

## The ordering gotcha (important)

GitHub runs `review.yml` from the default branch on `pull_request_target`. Create the `review`
environment before merging the onboarding PR. The new caller first reviews a subsequent PR.

1. Open and **merge** the onboarding PR after checking the gate, Semgrep, and invariant results.
2. Run `setup-ruleset.sh <owner/repo> --allow-auto-merge` after the merge so subsequent
   PRs require `ci / claude-review` and the repo is ready for pin rollouts.

`bootstrap-project.sh --push` opens that onboarding PR for you; you still click Merge.

## On-prem deploys & runners

A self-hosted runner on a **user** account is scoped to **one repo** (orgs can share via runner
groups; users can't). So **each repo that deploys to the box gets its own runner**:

```bash
register-runner.sh example-org/myapp sysmgr@box           # downloads, registers, starts, @reboot-persists
```

It mirrors the standard pattern: `~/actions-runner-<slug>`, kept alive by `@reboot` cron + nohup,
no sudo. Same labels (`self-hosted,onprem`) across repos is fine — they're repo-scoped, so a
repo's `runs-on: [self-hosted, onprem]` only sees its own runner.

Release control jobs default to `[self-hosted, ci-deploy-vm-02]` on the isolated Box02 pool.
Keep the production `onprem` runner deploy-only. PR code is untrusted even in private
repos, so never route PR or agent-driven jobs to the production runner. See
`SELF_HOSTED_RUNNERS.md` for all available runner inputs and isolation requirements.

Deploy gotchas already encoded in the on-prem preset comments:
- **docker compose profiles** — if services are profile-gated, the deploy needs `--profile <name>`.
- **`${VAR}` interpolation** — needs `--env-file <path>`, not just the `env_file:` directive.
- **new Postgres columns** — `create_all` adds tables, never columns; run the additive `ALTER TABLE` first.

If an SPA is **built into another repo's image** (can't deploy itself), use `--stack node-spa`:
its release dispatches `deploy-onprem` to the backend repo, whose release listens for
`repository_dispatch`. That needs `DEPLOY_DISPATCH_TOKEN` (Contents R+W on the backend).

## The auto-fixer (optional)

`bootstrap-project.sh` always drops in `auto-fix.yml` (inert until `FIXER_TOKEN` is set). For a
repo onboarded earlier, add it with `rollout-autofix.sh example-org/myapp`. Once `FIXER_TOKEN` is set:
comment `@claude fix` on a PR (owner/member/collaborator only), or label a PR `auto-fix` for
autonomous fixing after a failed review workflow (3-round cap). The fixer changes code only to
address a failed check with a confirmed PR defect or an independently verified blocker. It
replies in the original thread with the fix commit and checks before pushing. For a same-head
rebuttal, it can link new evidence in one PR description edit. A human still clicks Merge.

For a Shipyard pin that reads Actions CI results, the consumer's `review.yml` caller job needs
`actions: read`. New callers include it. Use the owner-run [consumer rollout](CONSUMER_ROLLOUT.md#reviewer-actions-read)
procedure to prepare existing callers before adopting the pin.

## Verifying it works

- On the first PR after onboarding, look for the sticky summary from `ci / claude-review` and a
  comment on the diff or PR timeline for each material blocker. When a later review verifies
  a fix, accepts a rebuttal or downgrades a blocker, it explains why under **Prior blockers**.
  Shipyard appends a resolution notice and resolves the inline thread when permissions allow.
- To request reassessment, reply in the finding's thread with evidence from the reviewed commit.
  For a top-level PR comment, link to the original finding so the reviewer can match your evidence.
  Copy the link to your reply into the PR description and save. Saving starts a fresh review through the
  `edited` event and may rerun ordinary CI. Posting the reply alone does not start a review.
- Required checks use GitHub's loose mode: they must pass for the PR's latest commit, but an
  unrelated merge into the default branch does not make every other open PR update and rerun.
  GitHub still blocks PRs with merge conflicts.
- `gh api repos/<owner>/<repo>/actions/runners --jq '.runners[]|"\(.name): \(.status)"'` → runner online.
- Force a deploy without a code change: `gh workflow run release.yml -R <owner>/<repo>` (the
  presets include `workflow_dispatch` with a force input).

# Repository instructions

- `scripts/setup-ruleset.sh` enables auto-merge only with `--allow-auto-merge`. Only the rollout script arms auto-merge
  automatically. Keep the owner bypass limited to `pull_request`.
- `scripts/rollout-consumers.sh --add-review` is operator-run with the owner's `gh` login and is never passed by
  a workflow; it opens review.yml PRs without auto-merge. The normal rollout refuses a `pr-ci` consumer without
  a `pr-review` review.yml once the `--sha`'s pr-ci.yml has no `claude-review` job. The shared review suites
  test every workflow that still has a TESTABLE block; pr-review.yml's are always required.
- Required checks must stay in loose mode so unrelated default-branch merges do not
  invalidate every open PR; conflicts and failed required checks still block merging.
- When changing a reviewer model or effort in the REVIEW ROUTER block of `.github/workflows/pr-review.yml`,
  update the matching assertions in `tests/review-router.sh` and `tests/review-gate-mutations.sh`. Check the
  Claude model's minimum Claude Code version against the pinned `claude-code-action` SHA,
  which also pins the Agent SDK, and update that SHA when needed.
- The review gate, pin-only detector, pin reachability check, findings publisher and the review sizing,
  router, lease, Codex verdict and merge blocks are inline in `.github/workflows/pr-review.yml` between
  `# BEGIN/END TESTABLE ...` markers, so a consumer's pin fixes their behaviour. Edit them there: tests
  extract the blocks with `scripts/extract-inline-block.sh`, and weakening them in a way that merges
  unreviewed code, leaks a secret or trusts the wrong commit or pin must fail `tests/review-gate-mutations.sh`.
  Do not move them behind a mutable ref such
  as a `@main` action. `pr-review.yml` runs on `pull_request_target`: keep PR data out of `run:` scripts
  and checkouts, and see `tests/pr-review-shape.sh` for the properties its security argument rests on.
- Shipyard pins are read from YAML with the strict loader embedded in both the pin-only detector and the
  pin reachability block (a Ruby script: the `shipyard-fresh` image ships Ruby 3.2 with Psych, so the
  tests need `ruby` too). Never match a pin as text, and keep the copies identical
  (`tests/pin-loader.sh` compares them).

- Gate check: shipyard-ci
- Reviewer check: shipyard-ci
- The review is the independent verifier's evidence and verified verdict, not a CI job.

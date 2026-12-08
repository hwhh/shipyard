<!-- Copied into a consumer repo as .github/pull_request_template.md by bootstrap-project.sh -->

## Summary

<!-- What changed and why, in 1–3 sentences. -->

## Change type

- [ ] Feature
- [ ] Fix
- [ ] Refactor / chore
- [ ] Docs / infra

## Testing evidence (required)

> A PR without evidence will be sent back by the reviewer. **A UI change MUST include the
> before/after screenshots below** — fill them in (CI posts an advisory nudge if they're missing).

**Endpoints exercised** (path → status, paste or link the captured request/response):

-

**Screenshots — Before / After** (REQUIRED for any UI change; delete this block for backend-only PRs):

> Capture headlessly with the iso-runtime skill — no computer-use, simctl/idb only:
> `iso_shot before` → make the change visible → `iso_shot after`, then `iso_publish` each PNG
> and paste the returned raw URLs below (they render inline; mock-data screens only).

| Before | After |
|---|---|
| ![before](PASTE_RAW_URL) | ![after](PASTE_RAW_URL) |

**Gate** (paste the green tail of lint + types + tests):

```
```

## Invariants

- [ ] I did not weaken any declared invariant (for app-one: the ⛔ read-only
      brokerage guards `assert_read_only` / Plaid `_guard`; no order/trade/transfer
      path added). The `invariant-guard` check enforces this.

## Notes for the reviewer

<!-- Anything the automated reviewer should know: risk areas, intentional trade-offs. -->

## Cross-repo dependency

<!-- If this PR must ship with another repository's PR, add exactly one uncommented line: -->
<!-- Depends-On: example-org/peer-lib#13 -->
<!-- Shipyard checks out that exact PR head, blocks until it merges, then requires a rerun. -->

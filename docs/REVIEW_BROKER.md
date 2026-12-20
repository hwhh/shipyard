# Review credential broker

The broker holds the owner's two subscription logins (Claude and Codex) for the fresh review lane on ci-box-1.example.com. It
reports their usage, and it hands the Codex login to one review job at a time: the ChatGPT refresh token rotates, so
two concurrent users would invalidate each other. A separate owner-managed Claude setup token supplies inference for protected review jobs. For private peer source, it signs GitHub App requests and gives a review job a fresh, one-hour installation token. It runs unprivileged in its own Incus container, `ci-broker`.

- Server: `scripts/review-broker.mjs`. The source issuer uses Ruby/Psych to parse the central YAML groups. Usage comes from `scripts/probe-review-providers.mjs`
  (docs/REVIEW_POOL_CAPABILITIES.md).
- Installer: `scripts/review-broker.sh install | configure-claude | disable-claude | bind | status | rollback`, run as sysmgr on ci-box-1.example.com.
- Client: the fresh job worker, `scripts/ci-fresh-job.sh` (`broker()`), and the review jobs in the guests.

## HTTP contract

Every route needs `Authorization: Bearer <token>`. Host-only routes also need `X-Shipyard-Slot-Key: <slot key>`.
The host uses the shared bearer and slot key together. Guests can use either the existing shared bearer or their own
repository-bound bearer for usage and Codex leases. Claude token retrieval and reviewer source requests require a repository-bound bearer. Build requests require a GitHub Actions OIDC bearer.

| Route | Who | Answer |
| --- | --- | --- |
| `POST /build/token` `{"repository":"example-org/peer-lib","operation":"pull-metadata"}` | vetted build job | 200 with `{token,expires_at}` for one approved private repository. |
| `POST /source/token` `{"repositories":["example-org/peer"]}` | enrolled guest | 200 with `{token,expires_at}`. Each token has Contents read and Pull requests read on precisely the requested private peers. |
| `GET /usage` | host, guests | `{schema:1, observedAt, providers:{claude:{quota}, codex:{quota, lease:{held}}}}`. Probes are cached 60 s, one in flight per provider; a failed probe makes only that provider `unknown`. While Codex is leased its quota is `unknown/leased`. |
| `GET /claude/token` | enrolled guest | 200 with the inference-only setup token, as plain text without a newline. |
| `HEAD /claude/token` | enrolled guest | 204 without a body when the same token is available and valid. |
| `POST /codex/lease` `{holder:"fresh-…"}` | guests | 200 with the stored `auth.json` bytes and the lease persisted first; 409 while held. No TTL. |
| `GET /codex/lease?slot=<slot>` | host | `{holder}`, `null` when free. |
| `POST /codex/settle` `{slot, holder, auth}` | host | A non-holder is ignored. `auth:null` releases. A refreshed `auth.json` (ChatGPT mode, string tokens, same `account_id`, `last_refresh` not older) replaces the store atomically, keeping `.bak`; bad guest data is refused but still releases. An unreadable store answers 500 and keeps the lease, so the host keeps the guest. |

The reviewer issuer checks the selected App installation and obtains a broker-only Contents-read token for Shipyard and the
origin; the source App grant also covers the review-policy repository. GitHub's returned repository scope must match the signed origin ID and private name. A GraphQL read of
`HEAD:review-groups` in the policy repository (its default branch) supplies the direct groups. Removed peers cease to qualify at
the next read. Previously issued tokens expire within an hour. The guest receives only the final peer token.

A malformed or empty scope returns `400 bad_scope`. A shared bearer returns `403 source_identity_required`.
An ungrouped caller or disallowed peer returns `403 outside_group`. On a failed scoped mint, the issuer can name
the specific `repository` with `403 installation_unavailable` when GitHub's repository-installation lookup establishes
that the configured installation cannot serve that name. Check the repository name and the App's selected repositories.
Other configuration, policy and GitHub failures return `403 source_denied`. Adding a peer requires editing its
central group and approving that repository in the App installation.

The server logs route names and status codes. Only a successful host lease lookup logs its slot. It sets `Cache-Control: no-store` on responses.

## Claude inference access

The full Claude login stays in the broker for the usage probe. Claude review jobs receive only the inference token from
`claude setup-token`. Broker enrollment signs a repository identity even for a caller without a review group. Both
`GET` and `HEAD /claude/token` reject a shared bearer with 403 and missing, invalid, or build OIDC credentials with 401.
An authorized request returns 503 `store_unavailable` when issuance is disabled or its file is missing or malformed.
The readiness check validates the local token format. Provider acceptance is proved by a substantive Claude review.

To provision or deliberately replace the token, first deploy the reviewed broker with `scripts/review-broker.sh install`.
As sysmgr on the CI box, place the token privately in `~/.config/shipyard-fresh/claude-setup-token`, as an owner-owned
regular file with mode 0600. The input accepts a single `sk-ant-oat01-` token followed by 24 to 4096 letters, digits,
underscores or hyphens, optionally terminated by one LF. Run `scripts/review-broker.sh configure-claude` without arguments.
It validates a private snapshot and atomically replaces `/etc/shipyard-broker/claude-setup-token` (root:broker, 0640).
Install preserves the token store. Securely remove the owner staging copy after provisioning. Each authenticated request
reads the current file without caching. No service restart or Codex lease change is needed to configure or disable issuance.

Verify the deployed route with an enrolled identity (HEAD 204, GET 200 with the expected token, and a denied request
401 without an identity or 403 for the shared bearer) without displaying the credential. Install and provision before
repinning a consumer to the broker-authenticated workflow. Enroll all consumer identities and prove a substantive Claude
review before removing each consumer's previous review-environment token. A pin-only PR cannot prove inference.

`review-broker.sh disable-claude` removes the broker's token file while Codex leases and quota probes continue. It stops
new issuance but cannot recall a setup token already retrieved. If a setup token is exposed, disable issuance, have the
owner revoke the exposed token with Claude and verify its rejection without logging it, securely dispose of any staging
copy, and configure a replacement.

If a repository-bound bearer is exposed, disable Claude issuance and have the owner revoke the inference token as above.
Let active Codex leases settle and use `review-broker.sh rollback` followed by `install`, which creates a new host slot
key and shared bearer, installs them in the broker and restarts it. Prove that the previous guest bearer receives 401
while the new store is unavailable (a newly signed identity receives 503). Configure the replacement inference token,
re-enroll all callers through the normal HEAD-verified setup, and prove again that the old bearer receives 401 and the
new bearer receives HEAD 204. Securely dispose of the superseded host keys and old token copies after successful rotation.
Re-enrolling a single repository with the same slot key produces the same bearer and cannot revoke a compromised bearer.

## Build access

Build issuance starts disabled. After approval, run `scripts/review-broker.sh configure-build PRODUCER_SHA...` as sysmgr
with one to eight reviewed 40-character lowercase commits of the policy repository's
`.github/workflows/prepare-build-source.yml`.
The command atomically replaces `/etc/shipyard-broker/build-producer.sha` (one SHA per line). Reinstall preserves it.
Install reads the operator's `~/.config/shipyard-broker/build-origins.json` (callers, peers and checkout rights) and
`policy-repo` (the `owner/name` of the repository holding the producer workflow) and `review-policy-repo` (the private repository holding the review groups)). Install snapshots three files (`build-origins.json`, `policy-repo` and `review-policy-repo`), validates the snapshots locally with `scripts/check-broker-inputs.mjs` (needs `node` on the operator host) before it changes anything, and publishes only those snapshots; a bad file changes nothing.
`scripts/review-broker.sh disable-build` removes it. Each new request reads the setting. Both commands run while
the broker continues serving review leases. Already issued App tokens expire within one hour.

The broker verifies the RS256 signature against GitHub's Actions JWKS and requires issuer
`https://token.actions.githubusercontent.com`, audience `shipyard:build-source`, valid time claims and a maximum
15-minute assertion lifetime. The signed repository name, ID and private visibility must match an enrolled caller.
For PRs the caller must be its own `.github/workflows/pr.yml` on the same `refs/pull/N/merge` as the event.
A caller whose origin names a `dispatchWorkflow` can also use that workflow via `workflow_dispatch` on `refs/heads/main`.
Both signed reusable workflow claims must identify the configured producer commit.

Each caller is an entry in `build-origins.json`, for example:

```json
{
  "example-org/app-one": {"id": "1001", "peer": "example-org/peer-lib", "peerId": 2001, "dispatchWorkflow": "xcode.yml"},
  "example-org/app-two": {"id": "1002", "peer": "example-org/peer-lib", "peerId": 2001, "checkout": true}
}
```

`id` is the caller's numeric repository ID as a string and `peerId` the peer's as a number. Every repository, including
the peer, must belong to the owner of the policy repository. `checkout: true` lets a PR build also receive source for
the peer; without it the peer is metadata only. `dispatchWorkflow` names a workflow file that may also request checkout
through `workflow_dispatch` on `refs/heads/main`. Keys, members and their types are checked at startup and at install;
an unknown key, a repeated member name or a malformed value refuses to start the broker.

| Caller | Private target | Checkout |
| --- | --- | --- |
| ios-app | peer-lib | Xcode dispatch |
| ios-app-two | peer-lib | PR |
| app-one | web-dashboard | PR |
| web-dashboard | app-one | Metadata only |
| billing-app | billing-service | PR |
| billing-service | billing-app | Metadata only |

Send the exact owner-qualified target in `repository`. The operation sets the permissions on that repository.

| Operation | Read permissions | Purpose |
|---|---|---|
| `pull-metadata` | Pull requests | Read the linked PR head and merge state. |
| `commit-metadata` | Contents | Read a pinned commit or the default branch. |
| `checkout` | Contents and Pull requests | Fetch Git objects and verify the linked PR when a dependency is declared. |

The issuer mints by target repository ID and checks the returned private name, ID, permissions and expiry.

## Network path

The source action and `setup-review-environment.sh --enroll-broker` read that address from `SHIPYARD_REVIEW_BROKER_URL` (an `http(s)://host[:port]` origin with no path; unset or invalid fails closed). Set it as a `review` environment variable and in the operator's shell.

Guests and the host reach the broker only at `http://198.51.100.1:8787`: an Incus proxy device on `ci-broker`
(`listen=tcp:198.51.100.1:8787 connect=tcp:127.0.0.1:8787 bind=host`) forwards to the broker, which listens on loopback
inside the container. The container's NIC on `ci-fresh0` is port-isolated with MAC and IPv4 filtering, like the guests,
so no guest can reach it over the bridge. The host firewall needs one INPUT allow for that port on `ci-fresh0`
(owner step H4, `scripts/ci-box-host.sh` from PR #71).

## Host files

In `~sysmgr/.config/shipyard-fresh/`, 0600:

- `broker-token`: the shared host bearer, also accepted from previously enrolled review jobs for provider usage and leases.
- `broker-admin.key`: the host-only slot key. A domain-separated HMAC under this key binds each guest identity to the canonical GitHub repository name and immutable ID.
- `claude-setup-token`: the owner-placed inference setup token during configuration. The installed broker reads its own protected copy.
- `review-source-app.pem`: the owner-placed RSA private key for the dedicated source App.
- `broker-url`: written last by `install`, after the live check passes.

The fresh job worker uses the broker only when all three are set, treats none as no broker, and anything else as an error that
keeps guests stopped. So `install` keeps new secrets in `broker-pending/` until its live check passes, then moves them
in and writes `broker-url`.

## Kill switch

`review-broker.sh rollback` first stops the broker service, so no new lease can be taken, then reads the persisted lease
(`/var/lib/shipyard-broker/lease.json`) through `incus exec`, so `ci-broker` must be running; if it is stopped, `incus start ci-broker` first. If a guest holds it (that guest has the only refreshed login), or the file
cannot be read, it starts the service again and refuses. Otherwise it moves all three host files into
`broker-disabled-<UTC time>/`, so the fresh job worker sees no broker, then stops the container and turns autostart off. The container keeps its data, logins included. The router
treats unknown usage as a last resort. `install` brings the broker back with new secrets (set the GitHub secret again).

## Review groups repository

Two operator files name two different repositories, both owned by the same owner:

- `~/.config/shipyard-broker/policy-repo` is the build producer repository only: the signed producer workflow must come
  from it. Leave it as it is.
- `~/.config/shipyard-broker/review-policy-repo` is the private repository whose default branch holds
  `review-groups/`. The broker reads the groups from `HEAD:review-groups` there, and its source grant covers that
  repository and the caller's origin.

Each file is one `owner/name` line. `install` snapshots both, validates the snapshots with
`scripts/check-broker-inputs.mjs`, and refuses, changing nothing, when either is missing or invalid. It cannot check that
`review-groups/` exists: it runs on the host without a GitHub credential and the repository is private. A broker pointed
at a repository without `review-groups/` denies every peer's source, so update in this order:

1. Write the private groups repository into `~/.config/shipyard-broker/review-policy-repo`. Do not change `policy-repo`.
2. Run `scripts/review-broker.sh install`.
3. Run the canary from the operator workstation, with `SHIPYARD_REVIEW_HOST` and `SHIPYARD_REVIEW_BROKER_URL` exported,
   against one enrolled consumer that has direct peers:

   ```bash
   scripts/setup-review-environment.sh --path ~/Projects/CONSUMER --repo OWNER/CONSUMER --enroll-broker
   ```

   If the consumer's environment lacks `SHIPYARD_REVIEW_POLICY_REPO`, add `--input SHIPYARD_REVIEW_POLICY_REPO FILE`
   (a file holding the one `owner/name` line), and likewise `--input SHIPYARD_REVIEW_BROKER_URL FILE` (one
   `http(s)://host[:port]` line) when it lacks `SHIPYARD_REVIEW_BROKER_URL`.

   Enrollment checks the broker’s authenticated Claude readiness endpoint before any GitHub writes. Success prints one
   `review-enrollment` line per peer. That means the broker minted a real peer token from the new groups and the token
   read the peer's default commit and pull list. A passing `/usage` is not enough. `--enroll-broker`
   also replaces the consumer's stored broker credential with the same origin-bound value.
4. Install the pin-reader App (the one behind `SHIPYARD_APP_CLIENT_ID`) on the private policy repository with Contents
   read, and set `SHIPYARD_REVIEW_POLICY_REPO` and `SHIPYARD_REVIEW_BROKER_URL` in Shipyard's and the canary
   consumer's `review` environment before adopting the pin.
5. Hold fan-out ([Holding fan-out](CONSUMER_ROLLOUT.md#holding-fan-out)), then deploy the action and workflow revision
   that read `review-groups/` from the policy repository.
6. Verify on the canary with a substantive (not pin-only) PR on its new pin: the run's "Mint a read-only review policy
   token" step ran, source preparation fetched the policy, and the reviewer read an enrolled peer. A pin-only PR skips
   both and proves nothing. Then run `setup-review-environment.sh --check` for every registered consumer and resume
   fan-out only when all pass.

## Owner steps, in order

1. **H4**: apply the ufw allow for `198.51.100.1:8787` on `ci-fresh0` (`scripts/ci-box-host.sh` from PR #71, as root, from a SHA-checked copy, run as `sudo CI_BUILD_NET=$CI_BUILD_NET CI_FRESH_NET=$CI_FRESH_NET ...`, with both prefixes read from the existing bridges as in H4 of `SELF_HOSTED_RUNNERS.md`; `192.0.2` and `198.51.100` are examples for a new host only).
2. As sysmgr: `scripts/review-broker.sh install`. It refuses, changing nothing, if `ci-fresh0` or the pool `ci` is
   missing, if the host broker files are partial, or if `ci-broker` exists with another shape (it prints the
   difference; you decide). On a matching host it verifies the two native provider executables, SDK module hash and SDK version before reusing the provider installation. The OIDC verifier installs separately from its npm lockfile. Rerunning it on a correct `ci-broker` is the update path: it re-pushes the broker scripts and restarts the service, preserving the active slot key, bearer and source App configuration.
3. **K2**, the logins, as the broker user inside the container. The runtime is installed with `--ignore-scripts`, so
   `node_modules/.bin/claude` is a placeholder; use the native binaries. The environment matches what the probe sets.

   ```sh
   R=/opt/shipyard-broker/runtime/node_modules
   ssh -t ci-box-1.example.com "incus exec ci-broker -- su -s /bin/bash - broker -c 'CLAUDE_CONFIG_DIR=\$HOME/.claude DISABLE_AUTOUPDATER=1 $R/@anthropic-ai/claude-code-linux-x64/claude'"
   # full claude.ai login, then /exit
   ssh -t ci-box-1.example.com "incus exec ci-broker -- su -s /bin/bash - broker -c 'CODEX_HOME=\$HOME/.codex $R/@openai/codex-linux-x64/vendor/x86_64-unknown-linux-musl/bin/codex -c cli_auth_credentials_store=file login --device-auth'"
   ```

4. As sysmgr: `scripts/review-broker.sh bind`. Per provider it runs the probe's discovery as the broker user and
   compares the observed account binding with the expected one (docs/REVIEW_POOL_CAPABILITIES.md). Only on an exact
   match does it write that provider's probe config. It prints `<provider>: matched yes|no`, never account fields, and
   exits 1 if any provider did not match; a provider that matched stays bound.
5. Install the dedicated source App on the selected private repositories, including Shipyard. Grant Contents
   and Pull requests read. As sysmgr, place its PEM at `~/.config/shipyard-fresh/review-source-app.pem` with mode 0600 and run
   `scripts/review-broker.sh configure-source APP_ID INSTALLATION_ID`. This validates the RSA key and atomically
   installs the source configuration at `/etc/shipyard-broker/source-app.json` inside the container (root:broker, 0640).
   Use the same command for a deliberate rotation.

   To enroll one caller, install the reviewed broker scripts at `~/shipyard-ci/broker/scripts/`
   in the home directory of the `SHIPYARD_REVIEW_HOST` login (setup runs `shipyard-ci/broker/scripts/review-broker.sh`, relative to that home). On the operator workstation, run the protected environment setup with the
   owner's GitHub CLI login. It checks the caller's private origin and ID, asks the host for its
   origin-bound credential, tests Claude readiness, and for grouped consumers tests the source grant before storing it.

   ```bash
   scripts/setup-review-environment.sh --path ~/Projects/myapp --repo example-org/myapp --enroll-broker
   ```

   See [reviewer enrollment and stored-secret proof](ONBOARDING.md#the-review-environment-base-branch-reviewer).

6. As sysmgr: `scripts/review-broker.sh status`: container, service, versions, `broker-url`, each provider's quota
   windows, and the Codex lease holder. It never prints the token, the slot key or `auth.json`.

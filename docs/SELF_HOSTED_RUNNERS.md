# Self-hosted runners

The release pipeline needs self-hosted runners for jobs that GitHub-hosted runners
can't do here. Reusable workflows can also route CI and automation jobs to a separate,
appropriately isolated self-hosted runner:

- **on-prem deploy** — needs Docker access and reachability to a box behind a Cloudflare
  tunnel with no published host ports. A runner *on the box* can reach it.
- **iOS local-build fallback** — `eas build --local` needs macOS + Xcode; run it on this
  Mac when the EAS cloud quota (Free = 30 builds/mo, ≤15 iOS) is exhausted.

Generated PR callers use the Box01 fresh pool. Bug sweeps, submissions, release controls
and the optional Android and landing release jobs default to disposable VMs on Box02.

## Security (non-negotiable)

- **Private repos only.** Never attach a self-hosted runner to a public repo: a fork PR
  could run arbitrary code on it. Private-repo PR code is still untrusted; repository
  visibility is not an isolation boundary.
- **Keep CI and production physically separate.** The self-hosted CI server must have no
  production credentials or mounts. Each repository gets its own runner directory and
  service because personal-account runners are repo-scoped.
- **The `onprem` runner is release-only.** It may run pinned detect/guard steps and
  deployment from a protected release workflow. Never route `pull_request`, bug-sweep,
  submission, auto-fix, or other agent jobs to it.
- Prefer **ephemeral** runners (`--ephemeral`) and an isolated OS user; scope each
  runner with a label and least-privilege `GITHUB_TOKEN` (`permissions:` minimal).

## Reusable workflow runner inputs

Runner inputs are JSON arrays passed as strings because reusable-workflow inputs cannot
be arrays. A caller that omits an input uses the default in its pinned reusable workflow.

| Reusable workflow | Input | Default | Jobs routed |
|---|---|---|---|
| `pr-ci.yml` | `ci_runs_on` | `["self-hosted","ci-fresh"]` | dependency metadata, invariant guard, UI evidence, Semgrep |
| `pr-ci.yml` | `gate_runs_on` | inherits `ci_runs_on` | project gate + cross-repo contract |
| `pr-ci.yml` | `review_runs_on` | `""` | none: a no-op kept so existing callers validate; reviews run in `pr-review.yml` |
| `release-orchestrator.yml` | `control_runs_on` | `["self-hosted","ci-deploy-vm-02"]` | detect + guard |
| `release-orchestrator.yml` | `android_runs_on`, `landing_runs_on` | `["self-hosted","ci-deploy-vm-02"]` | enabled Android builds and landing deploys |
| `release-orchestrator.yml` | `ios_runs_on`, `onprem_runs_on` | `["self-hosted","macos"]`, `["self-hosted","onprem"]` respectively | enabled iOS builds and on-prem deploys |
| `bug-sweep.yml` | `runs_on` | `["self-hosted","ci-deploy-vm-02"]` | sweep |
| `submit-ios.yml` / `submit-android.yml` | `runs_on` | `["self-hosted","ci-deploy-vm-02"]` | submit |

`pr-review.yml` takes no runner input: its job handles PR data with the reviewer's credentials, so it
is pinned to `[self-hosted, ci-fresh]`: a throwaway runner per job (see the fresh review slots below).

Example caller override:

```yaml
with:
  ci_runs_on: '["self-hosted","ci-fresh"]'
  gate_runs_on: '["macos-latest"]'
```

All PR code is untrusted, including PRs in private repositories. The dedicated CI server is
the security boundary. It may handle release control jobs and other automation
when its capacity and credential scope are appropriate. A protected, immutable release
workflow may instead keep its small detect/guard jobs on `onprem` so hosted-runner
billing cannot block deployment; never point PR CI, bug sweeps, submissions, or agent
jobs at that runner.

## Repo-scoped runner instances

These are private repositories on the personal **hwhh** account. GitHub user-account
runners are repo-scoped, so each repository needs its own runner instance and working
directory even when several instances share a host. `scripts/register-runner.sh`
implements that model: it fetches a repo registration token, creates a distinct runner
directory, and registers against `https://github.com/<owner>/<repo>`.

## Register a persistent Linux CI runner

Pre-merge CI and review run on disposable `ci-fresh` and `ci-fresh-vm` workers on `ci-box-1.example.com`
(see "Host-wide review pool"); protected releases run on disposable `ci-deploy-vm-02` VMs on `ci-box-2.example.com`.
`ci-box-1.example.com` hosts no persistent runner: no workflow may select the retired `ci-box-1` label.
A persistent, repository-scoped listener belongs only inside the `ci-build-02` guest, and bootstrap
provisions it. It must be provisioned on a dedicated CI server without production credentials, firewalled from
production services as tightly as practical. The script installs the Linux x64 runner over SSH and keeps it running:

```bash
scripts/register-runner.sh example-org/app-one sysmgr@ci-box-2.example.com --guest ci-build-02 \
  --name ci-build-02-app-one --labels self-hosted,linux,x64,ci-main-02 --dir actions-runner-app-one
```

Do not add the `onprem` label to this server. A runner listener accepts one job at a time; to add capacity,
register another instance with a unique name, directory and work directory.

## Register the deploy-only on-prem runner (label `onprem`)

On the box (`sysmgr@ci-box-1.example.com`), in a dedicated directory:

```bash
mkdir -p ~/actions-runner && cd ~/actions-runner
curl -o r.tar.gz -L https://github.com/actions/runner/releases/latest/download/actions-runner-linux-x64.tar.gz
tar xzf r.tar.gz
# Get a registration token (expires fast):
#   gh api -X POST repos/example-org/app-one/actions/runners/registration-token --jq .token
./config.sh --url https://github.com/example-org/app-one --token <REG_TOKEN> \
  --name onprem-box --labels onprem --unattended
sudo ./svc.sh install && sudo ./svc.sh start     # run as a service
```

The runner user needs Docker access and rights to `$HOME/processes/app-one`. Keep it
off any account that holds prod brokerage credentials beyond what the deploy needs. Do
not add the `ci` label or route CI/control/agent jobs to this runner.

## Register the macOS runner (label `macos`)

On this Mac (Xcode + EAS CLI installed):

```bash
mkdir -p ~/actions-runner-macos && cd ~/actions-runner-macos
curl -o r.tar.gz -L https://github.com/actions/runner/releases/latest/download/actions-runner-osx-arm64.tar.gz
tar xzf r.tar.gz
./config.sh --url https://github.com/example-org/app-one --token <REG_TOKEN> \
  --name mac-builder --labels macos --unattended
./run.sh        # or ./svc.sh install && ./svc.sh start
```

## Verify

```bash
gh api repos/example-org/app-one/actions/runners --jq '.runners[]|{name,status,labels:[.labels[].name]}'
```

Each repo-scoped instance should show `online` with the expected labels. The reusable
workflow JSON inputs select the isolated CI VM, deploy-only on-prem runner, or macOS
builder without changing hosted defaults.

## Host prep for disposable guests (ci-box-1.example.com)

Host-installed runners run as `sysmgr` (sudo, docker, lxd), so any job is root-equivalent on the
box. Jobs instead run in disposable Incus guests (`ci-fresh` containers and `ci-fresh-vm` VMs) that have
no host sockets, mounts or LAN access. Host prep creates the pool and the filtered bridges they use.

Host prep (owner, once, as root). Every host CI job can write `sysmgr`'s home, so root runs a
   root-owned copy whose sha256 matches the reviewed script: copy `scripts/ci-box-host.sh` to
   `~/shipyard-ci/`, then `sudo install -D -m 0700 ~sysmgr/shipyard-ci/ci-box-host.sh
   /root/shipyard-ci/ci-box-host.sh`, check it with `sha256sum -c` and run that copy with (the prefixes `192.0.2` and `198.51.100` are examples for a new host only) `sudo CI_BUILD_NET=192.0.2 CI_FRESH_NET=198.51.100 /root/shipyard-ci/ci-box-host.sh apply`.
   - The script needs ufw enabled. On ci-box-1.example.com it was installed but never enabled (2026-11-03),
     so the owner first runs `ufw allow 22/tcp` and `ufw --force enable`. Its only listeners besides
     SSH were Docker-published ports (handled by Docker's own chains), the old lab bridge (torn down
     below) and loopback, so default-deny inbound changes nothing else.
   - It refuses (exit 1, naming the cause, before any change) if ufw is inactive or its `IPV6` is
     off, a route (in any table) or address overlaps 192.0.2.0/24 or 198.51.100.0/24, less than
     25 GiB is free, the Incus daemon is not reachable, the lab's Incus project or LXD has an instance,
     any LXD storage pool exists (the purge would destroy its volumes), or `DOCKER-USER` holds rules other than the old lab's hooks
     (ufw flushes that chain).
   - It first enables `incus.socket`, `incus-startup.service` and `incus-lxcfs.service` at boot (the
     old lab disabled them), so Incus and guest `boot.autostart` come back after a reboot.
   - Otherwise it tears down the old lab (GARM unit, `SCILAB` firewall objects, LXD snap, and the
     Incus project `shipyard-ci-lab` with its image, profile, pool and `ci-lab0` bridge), prunes host Docker images and cache, caps the ZFS ARC at 2 GiB, and creates the
     Incus pool `ci` (a sparse 160 GiB loop file on `/`) and the bridges `ci-build0`/`ci-fresh0`.
   - It prepends `shipyard-ci`-tagged ufw rules, so they come before the host's own rules: guests
     reach only DHCP/DNS on the gateway and the internet through the uplink; RFC1918, CGNAT,
     link-local and all IPv6 forwarding are denied. Apply fails if a host rule ends up first in any
     live chain.
   - Docker accepts forwarded traffic to its published ports before ufw sees it, so a marked block in
     `/etc/ufw/after.rules` and `after6.rules` also adds `DOCKER-USER` drops: a guest bridge
     forwards only to and from the uplink.
   - It adds `sysmgr` to `incus-admin`. Re-running is a no-op; `status` prints the before/after state.
   - Two further allows lead the `ci-fresh0` rules, both host INPUT to `198.51.100.1`: TCP 8888, the
     cache's artifact port (see [LAN npm cache for fresh containers](#lan-npm-cache-for-fresh-containers)),
     then TCP 8787. The credential broker (container `ci-broker`) is published on 8787 by an Incus proxy
     device, so guests and the host reach it only at `http://198.51.100.1:8787`; the build bridge `ci-build0` cannot.
   - Two allows lead the `ci-build0` rules: TCP 5000 and TCP 8888 to `192.0.2.1`, host INPUT. The
     read-only pull-through cache container (`ci-cache`, provisioned by `scripts/setup-ci-cache.sh`)
     exposes a Docker Hub mirror on `:5000` and a `GET`/`HEAD`-only artifact cache (Maven Central,
     Gradle plugins/distributions, Grype DB, PyPI) on `:8888` via Incus proxy devices; `ci-fresh0`
     reaches only the npm registry cache, at `198.51.100.1:8888`, and baked VMs automatically fall back to
     upstream when `ci-cache` is absent.
   - **H4** (owner, as root, on an already prepared host): refresh `~/shipyard-ci/ci-box-host.sh` from
     this commit, `sudo install -D -m 0700 ~sysmgr/shipyard-ci/ci-box-host.sh
     /root/shipyard-ci/ci-box-host.sh`, check it with `sha256sum -c`, read both prefixes from the existing
     bridges (`CI_BUILD_NET=$(incus network get ci-build0 ipv4.address | cut -d. -f1-3)` and
     `CI_FRESH_NET=$(incus network get ci-fresh0 ipv4.address | cut -d. -f1-3)`), then run that copy with
     `sudo CI_BUILD_NET=$CI_BUILD_NET CI_FRESH_NET=$CI_FRESH_NET /root/shipyard-ci/ci-box-host.sh apply 2>&1 | tee /var/log/shipyard-ci-h4.txt`. It adds only that allow.

Fresh review lane image (as `sysmgr`): `scripts/ci-fresh-image.sh build` launches a throwaway builder
from `images:ubuntu/24.04` on `ci`/`ci-fresh0` and installs Ruby 3.2.3, zip, unzip, and the pinned
actions/runner, Codex, Claude Code, Bun, Google Chrome, Semgrep and the [baked toolchains](#baked-toolchains)
(headless jobs pass `--no-sandbox`: the host
denies unprivileged user namespaces). The runner, Codex, Bun, Chrome, uv, Node and the Claude action archive
must match their SHA-256 pins, and Semgrep is installed with `--no-config --exclude-newer` at the pinned version. The build
runs the runner's `bin/installdependencies.sh` and installs `shipyard-jit-run`, which
takes the JIT config on stdin only and exits 64 on empty stdin. It smoke-checks the builder, empties
`/etc/machine-id`, then publishes to `shipyard-fresh-next` and retargets `shipyard-fresh-prev` to the
current image and `shipyard-fresh` to the new one in place, so `shipyard-fresh` is never undefined; the old
prev image is deleted last. Any failed check publishes nothing, and the builder is always deleted. A build
interrupted after publishing leaves `shipyard-fresh-next`, which the next build removes. `rollback` retargets
the two aliases onto each other; `status` shows both with their pinned versions. Build and rollback hold a
lock (`another build or rollback is running` if taken) and stop if Incus cannot list its aliases. Bump a pin by editing the version, URL and SHA-256 together.

Publish the image before merging a workflow or updating a consumer pin that requires new clients.
Confirm that newly launched pool guests use the new fingerprint and let guests on the previous image
finish their jobs. Revert dependent workflow pins before rolling back to an image that lacks the clients.

Both Claude review steps use the image's `/usr/local/bin/claude` and `/usr/local/bin/bun`.
The image builder installs the pinned action's production dependencies as the runner user with its
frozen lockfile. It keeps Bun's package cache, copies the SDK's Linux executable to
`/usr/local/bin/claude` and verifies the copy against the standalone Claude release's SHA-256.
The action's usual `bun install --production` then reuses the cached packages, including both
native Claude builds. When updating the action pin, update the image's action revision and archive
hash, Claude version and hash, and Bun version and hash to match the pinned action.
The Codex review uses `/usr/local/bin/codex` on the workflow's fixed search path.

### Qualify a disposable Docker VM image

On Box 01, run `bash scripts/ci-build-vm-image.sh build` as `sysmgr` from a reviewed checkout.
The bake uses the Ubuntu 26.04 amd64 cloud VM fingerprint in the script, the script's package and
Chrome provisioning, and the fresh container builder's SHA-256-verified Actions runner and JIT launcher.
Ubuntu packages and Chrome are resolved at bake time. Record the resulting full image fingerprint
with the source revision for deployment. If the pinned upstream VM disappears, qualify its replacement
before updating the pin.

Allow room in the `ci` storage pool and its backing filesystem for a 12 GiB VM disk, an image
and Incus's temporary publication files. The builder and the verification clone run in succession
with 2 vCPUs, 2 GiB RAM and a filtered NIC on `ci-build0`. The only code they execute is the
bake and its checks. The resulting image is private and has no alias or GitHub registration.

The qualification boots the published fingerprint and checks that the machine identity changed and
UID 1000 and the former Ubuntu account’s private group ID belong exclusively to the runner. The baked
image restricts `cloud-init` to local datasources (`NoCloud`, `None`) and masks background
`apt-daily` / `unattended-upgrades` units so throwaway VMs boot faster without metadata-probe timeouts
or background dpkg churn. It checks for an unwanted Ubuntu login or sudo
access. It verifies the runner version and its rejection of empty JIT input, builds a Docker image,
reads a file from it as the runner user and launches sandboxed headless Chrome. Success prints `Qualified VM image`
and the fingerprint. A failed check removes the owned guest and unqualified image. An interrupted
publish can be located by its `shipyard.build` image property. Set the qualified fingerprint in
Box01's `~sysmgr/.config/shipyard-fresh/vm-image` for the disposable Docker VM lane.

### Baked toolchains

Both images carry the same toolchains so jobs stop downloading them. `scripts/ci-fresh-image.sh` holds the
pins and stages them for both builders (`toolchain-files`); a mismatched SHA-256 stops either build before
it launches a builder, so no image is published and no alias or fingerprint moves.

| Tool | Pin and check | Where a job finds it |
| --- | --- | --- |
| uv 0.13.6 | release tarball, `UV_SHA` | `/usr/local/bin/uv` |
| Node 24.22.0 | `node-v24.22.0-linux-x64.tar.gz`, `NODE_SHA` from `https://nodejs.org/dist/v24.22.0/SHASUMS256.txt` | `$HOME/actions-runner/_work/_tool/node/24.22.0/x64` with `x64.complete` |
| pnpm 12.8.2 | `corepack install -g pnpm@12.8.2` (corepack verifies the signature), then one online `corepack pnpm --version` that fetches pnpm's native binary (get-pnpm verifies its npm signature) | corepack's cache: `$HOME/.cache/node/corepack/v1/pnpm/12.8.2`, binary `pnpm-native` |
| Python 3.15.2 | `uv python install 3.15.2` with the pinned uv (hashes built into that uv) | `$HOME/.local/share/uv/python` |

Every path is a default the job already uses, so no runner environment is written: the runner's
`RUNNER_TOOL_CACHE` defaults to `_work/_tool` under the JIT work folder `_work`, where
`actions/setup-node` with `node-version: 24.22.0` finds Node beside its `.complete` marker; corepack and
uv default to the runner user's home. A job that sets `RUNNER_TOOL_CACHE`, `COREPACK_HOME`,
`UV_PYTHON_INSTALL_DIR` or `XDG_*` looks elsewhere and downloads again. Other versions still download.

Each build runs the guest script's `smoke` as root: it drops the network with `unshare --net`, proves
`https://nodejs.org/` is unreachable, then as the runner user checks `uv --version`,
`uv python find 3.15.2` (an uv-managed CPython 3.15.2), the Node tool-cache directory, marker and
`node --version`, and `corepack pnpm --version` in a project that declares `pnpm@12.8.2`. A failed
check publishes nothing. Bump a toolchain by editing its version (and URL and SHA-256) in
`scripts/ci-fresh-image.sh`; both images take it from there.

Owner bake and qualification, on Box01 as `sysmgr` from a reviewed checkout. Neither lane can send a real job
to an unpromoted candidate: the container build promotes inside `build` (the `-next` alias exists only until
that step ends), and jobs pick the VM image only from the `vm-image` file. So the real-job qualification
(one Actions job per lane whose pinned `actions/setup-node` step with `node-version: 24.22.0` reports
`Found in cache` and no download) can only run after promotion. The bake smoke calls Node by its tool-cache
path, so a setup-node cache miss would show up only then. Treat promotion as provisional until it passes, and
if it does not, roll back first and investigate after.

1. Record the current state: `scripts/ci-fresh-image.sh status` (the current `shipyard-fresh` fingerprint) and
   `cat ~sysmgr/.config/shipyard-fresh/vm-image`.
2. Container lane: `scripts/ci-fresh-image.sh build` promotes the new image to `shipyard-fresh` and keeps
   the old one as `shipyard-fresh-prev`. `status` shows `node=24.22.0 pnpm=12.8.2 python=3.15.2`.
3. VM lane: `bash scripts/ci-build-vm-image.sh build`, then write the printed `Qualified VM image`
   fingerprint to `~sysmgr/.config/shipyard-fresh/vm-image` atomically, as in the rollback command below.
4. Right away, on a guest from each new image, as the runner user with upstream blocked, resolve uv, Python
   3.15.2, Node 24.22.0 and pnpm as the smoke does, then run one real Actions job on each lane with the
   `setup-node` step above.
5. If any check in step 4 fails, run the rollback commands below at once, before anything else.

Rollback: container, `scripts/ci-fresh-image.sh rollback` (swaps `shipyard-fresh` and
`shipyard-fresh-prev`); VM, with the fingerprint recorded in step 1,
`d=~sysmgr/.config/shipyard-fresh; echo FINGERPRINT > "$d/vm-image.new" && mv -f "$d/vm-image.new" "$d/vm-image"`
(an in-place `>` would truncate the file a starting job reads, and admission rejects an empty value). Newly launched guests use the old image; nothing else changes. Revert workflow changes
that rely on the baked toolchains first only if they lack a download fallback.

### LAN npm cache for fresh containers

`ci-fresh` containers fetch npm, pnpm and corepack packages through `ci-cache`. Its nginx is published on
the fresh bridge at `198.51.100.1:8888` by the Incus proxy device `cache-fresh` (`bind=host`, like the
broker's), and one `ci-fresh0` allow admits TCP 8888 to `198.51.100.1`. Nothing else of the cache or the
build bridge is reachable: `192.0.2.1`, port 5000 and the rest of `192.0.2.0/24` stay behind the bridge's
deny rules. The device connects to its own nginx server (`127.0.0.1:8889`, PROXY protocol) that serves only
the npm registry, at the root path: npm rewrites tarball URLs to the configured registry's origin and drops
any path prefix, so a `/npm/` route breaks `npm pack`. It shares the cache zone, and every location's
`limit_except GET HEAD { deny all; }` gives any other method 403, except that npm audit's two endpoints
(`/-/npm/v1/security/advisories/bulk` and `/-/npm/v1/security/audits/quick`) also pass `POST` upstream,
uncached, so an explicit `npm audit` works. A request with an `Authorization` header (a configured npm or
corepack token) bypasses the cache and is never stored, so no guest is served another's authenticated
answer. Keys include the query string (searches), and metadata is keyed by `Accept` as well, because the
registry serves the abbreviated and the full document at one URL. Upstream is always asked for gzip and
`gunzip on` decompresses for a client that did not ask for it, so one stored copy serves every client. The
access log records
`port=8889 guest=<container address>`.
`setup-ci-cache.sh` checks `PUT`, `POST` and `DELETE` get 403 on the fresh endpoint (`/probe` and `/-/healthz`;
`PUT` and `DELETE` on the audit endpoints) before it reports ready.

Before starting a container's runner, `ci-fresh-job.sh` probes `http://198.51.100.1:8888/-/healthz` from the
host (`--max-time 2`; `/-/` is reserved by the registry, so it shadows no package). Only a 200 from a curl
that exits 0 writes `registry=http://198.51.100.1:8888/` and `audit=false` (saves an uncached upstream audit
`POST` per install) to the runner's user config `$HOME/.npmrc`, which npm and pnpm 12 both read, and
adds `COREPACK_NPM_REGISTRY=http://198.51.100.1:8888` to its environment. User config ranks below a
repository's own `.npmrc` (or `pnpm-workspace.yaml`) `registry=`, so a repository with its own registry keeps it
(environment variables would override it); the cache proxies only registry.npmjs.org. A timeout, refusal or any other status
writes nothing, so jobs use the upstream registry. pnpm takes tarball URLs from
registry metadata as published, so a pnpm install without a lockfile still fetches tarballs upstream;
`--frozen-lockfile` installs fetch them through the cache. The worker logs `npm registry for <guest>: LAN cache ...` or
`... direct upstream (cache answered <status>)`. VM lanes are unchanged.

Cutover (owner). The firewall and device go first: the host-side probe cannot see the firewall, so a
worker that finds the device would otherwise point guests at a blocked port.

1. As root, refresh and run the root-owned `ci-box-host.sh apply` copy as in **H4** above. On a host with
   the broker allow, it adds only the `ci-fresh0` TCP 8888 allow.
2. As `sysmgr`, run `bash scripts/setup-ci-cache.sh` from a reviewed checkout. It rebuilds `ci-cache` (the
   cache starts cold; VM jobs fall back to upstream meanwhile) with the `cache-fresh` device and checks
   the fresh endpoint.
3. Install the worker release with the new `ci-fresh-job.sh` as in
   [Install the reviewed release](#host-wide-review-pool), switch the symlink and restart the dispatcher.

Rollback. Each part is independent; to keep it rolled back, revert this change too, because a later
`apply` or `setup-ci-cache.sh` restores it.

- Worker release: point `~sysmgr/.local/lib/shipyard-pool` back at the previous release and restart the
  dispatcher. New guests get no registry variables; the endpoint stays up, unused.
- Firewall exception and device, in this order, so no worker probes a device it cannot route to:
  `incus config device remove ci-cache cache-fresh` as `sysmgr`, then as root
  `ufw delete allow in on ci-fresh0 to 198.51.100.1 port 8888 proto tcp`. Workers' probes then fail and new
  guests start with direct upstream.

Live check (owner, after cutover, on Box01). Start a disposable guest as the worker does, with cold
client caches:

```sh
incus init shipyard-fresh cache-check-1 --no-profiles -s ci -c security.idmap.isolated=true -c security.nesting=false
incus config device add cache-check-1 eth0 nic network=ci-fresh0 security.mac_filtering=true \
  security.ipv4_filtering=true security.port_isolation=true
incus start cache-check-1
incus exec cache-check-1 --user 1000 --group 1000 -- mkdir /tmp/lattice
incus file push --uid 1000 --gid 1000 lattice/package.json lattice/pnpm-lock.yaml lattice/pnpm-workspace.yaml \
  cache-check-1/tmp/lattice/  # a Lattice checkout; pnpm-workspace.yaml holds its allowBuilds decisions
printf 'registry=http://198.51.100.1:8888/\n' |
  incus exec cache-check-1 --user 1000 --group 1000 -- sh -c 'mkdir -p /tmp/home && cat > /tmp/home/.npmrc'
incus exec cache-check-1 --user 1000 --group 1000 --cwd /tmp/lattice --env HOME=/tmp/home \
  --env PATH=$HOME/actions-runner/_work/_tool/node/24.22.0/x64/bin:/usr/bin:/bin \
  --env COREPACK_NPM_REGISTRY=http://198.51.100.1:8888 -- \
  sh -c 'COREPACK_HOME=/tmp/corepack corepack install && COREPACK_HOME=/tmp/corepack corepack pnpm install --frozen-lockfile'
incus exec ci-cache -- grep 'port=8889' /var/log/nginx/access.log | tail
```

The log shows the guest's `198.51.100.x` address for registry requests. Repeat with `cache-check-2`: the same
tarballs show `cache=HIT`. From a guest, `curl -X PUT`, `-X POST` and `-X DELETE` to `http://198.51.100.1:8888/x` each
return 403, and `curl -m 3` to `http://192.0.2.1:8888/healthz`, `http://192.0.2.1:5000/v2/`, another
`192.0.2.0/24` address and a LAN address (such as the router) all time out. A real `ci-fresh` job's
worker journal shows `LAN cache`. Delete the check guests. Hit ratio over fresh guests:

```sh
incus exec ci-cache -- awk '/port=8889/ && /"GET [^ ]*\.tgz / {n++; if (/cache=HIT/) h++} END {print h "/" n}' /var/log/nginx/access.log
```

### Box02 release demand

The Box02 dispatcher uses `ci-build-worker deploy-demand OWNER/REPO...` with its own
`QueueReader(config, deploy=True)`. The reader emits queued, unassigned jobs for
`[self-hosted, ci-deploy-vm-02]` in the same format as `review-demand`. The Box01
reader handles its own selectors. Use a separate installation with Actions and Contents
read on the twelve private repositories in the deployment repo's `ci-deploy-repos.json`. The additional read scope resolves
authoritative Git refs and their commit ancestry. The same App also has repository Administration write:
the host mints a separate token for one repository with only that permission to register and retire
its JIT runners. Keep the App key on the host. Pass just the one-use JIT configuration into a clean
VM, without a broker configuration, host sockets, mounts or release secrets.

app-one Landing and app-one Shared qualify on a main push or an owner-initiated main
manual dispatch. Each shared-element package emits a credential-free signal on an owner
`v*` tag push. Its protected default-branch workflow verifies that signal in a hosted
read-only preflight. The Box02 reader re-reads the successful preflight's source run
ID and attempt, validates the original and rerun actors, peels the live tag, and verifies
that the tagged commit is an ancestor of the trusted workflow commit. The workflow
commit must itself be on the current default branch. The publisher checks out the
verified tag commit.

The same dispatcher handles the enrolled repositories’ release controls, app submissions,
Shipyard consumer rollout, scheduled sweeps and PR repair workflows. It matches the exact
workflow path, event and job name against its allowlist and verifies the source repository,
ref and SHA. Project deployment targets such as on-prem or macOS keep their own labels.
Both queue lanes discover runs through GitHub's status indexes and the two newest unfiltered
pages. The unfiltered scan recovers recent runs missing from the status indexes. Older runs
and reruns outside the newest 200 still depend on the indexes. The reader verifies candidates
through their exact run attempt and job before provisioning a worker. Empty status pages use
GitHub's ETags. Each scan reserves API budget for up to two additional list requests per repo.

GitHub assigns a matching queued job within the repository. This
reader decides when to provision a VM. GitHub's environment and workflow determine
which credentials the assigned job receives.

On 02, build the same Linux binary and copy the same three worker scripts listed below.
Then, with `DEPLOY_REPO` set to the operator's deployment repo checkout, run `SHIPYARD_DEPLOY_POLICY="$DEPLOY_REPO/ci-deploy-policy.json" SHIPYARD_DEPLOY_REPOS="$DEPLOY_REPO/rosters/ci-deploy-repos.json" scripts/stage-deploy-release.sh "$release"`,
which adds the roster and the policy beside the binary and refuses without either. Point
`~sysmgr/.local/lib/shipyard-deploy-pool` at the verified release and install
`templates/shipyard-deploy-pool.service` in `~sysmgr/.config/systemd/user/`.
In `~sysmgr/.config/shipyard-deploy/`, place the deploy reader App's `queue-app.pem` (0600, owned by
sysmgr) and `queue-app.json` beside `vm-image`, which contains the full fingerprint of the qualified
VM image. As sysmgr, run `ci-fresh-pool.py --deploy ready` from that release with
each enrolled repository name on stdin. This verifies queue access and runner registration.

Before enabling the service, verify these controls with the owner's GitHub access.

1. For each environment-protected release, open the calling repository's `production`
   deployment branch policy. Require **Selected branches and tags** with a single branch rule
   equal to the literal default branch and zero tag rules. For tagged package publishers, separately
   verify the repository ruleset that restricts release-tag creation to the owner. Their publish
   workflow runs on the default branch after it verifies the tag.
2. Check the environment secret **names** for each credential-bearing route. Shipyard rollout
   needs the protected `SHIPYARD_ROLLOUT_APP_PRIVATE_KEY` and environment variable
   `SHIPYARD_ROLLOUT_APP_CLIENT_ID` described in [Consumer rollout](CONSUMER_ROLLOUT.md).
   app-one Dashboard dispatch needs `DEPLOY_DISPATCH_TOKEN`,
   app-one Landing needs `CLOUDFLARE_API_TOKEN`, and billing-app builds and submissions need
   `EXPO_TOKEN` plus `GOOGLE_SERVICE_ACCOUNT_KEY_B64` for Android submission. Use
   `gh secret list --repo OWNER/REPO --env production`. The owner must also verify access to
   the original values or a tested replacement before retiring any existing credentials.
3. Inspect the workflow revisions eligible to run on `ci-deploy-vm-02`, including queued runs
   and the first rollout after the switch. Follow reusable workflows at their pinned commits.
   Verify that each job using a protected release credential selects `production` in the calling
   repository. For reusable workflows, verify that the caller forwards the required names.
4. Once the protected callers and recovery are ready, pause new affected releases, production
   rollouts and retries. Let queued and running users of the old credentials drain. Ordinary PR CI
   continues. Retire the legacy rollout PAT (`SHIPYARD_ROLLOUT_TOKEN`) and the four other
   repository-wide release credential copies. Confirm their absence with
   `gh secret list --repo OWNER/REPO`. Check other environments and any organization secrets
   shared with the repository for copies accessible outside the protected branch. Have the
   owner account for aliases or rotate the credential if its other grants are uncertain.
   Confirm that none of these credentials is accessible outside the protected default branch.
   With the broader copies retired, verify the protected paths using non-publishing checks.
   For the rollout App, repeat the owner-local preview before enabling. Its main-branch dry run
   on the disposable 02 VM then proves the GitHub environment binding during qualification.
   Keep the release pause in effect through activation and the first 02 qualification.

Keep the service disabled if any required check fails or cannot be verified. Once all checks
pass, run `systemctl --user daemon-reload` and `systemctl --user enable --now shipyard-deploy-pool.service`.
The service checks for release jobs once per minute. Each guest reserves 2 vCPUs and 4 GiB of RAM
and the dispatcher keeps 3 GiB available for the host. Resume releases after a non-publishing
02 job succeeds and its guest and registration are gone. Verify these controls for each new caller
before routing it to 02.

### Host-wide review pool

The host considers developer jobs before Shipyard rollout jobs (head branch exactly
`ci/shipyard-rollout`), each class oldest first, and skips jobs whose CPU, memory or disk needs
do not fit. After each admission it rechecks capacity and starts again from the earliest waiting job.
When two classes can run for the same repository, a class without a current reservation gets
a turn before a second worker for the other class; this exchange never moves a rollout job ahead
of a developer job. Other repositories keep their place in the queue.
If disk space stays below the VM reservation, smaller container jobs can start while VM jobs wait.
GitHub picks which queued job in that repository a runner takes. Reviews, private build-source checkouts and
box probes keep their existing `[self-hosted, ci-fresh]` label. Ordinary build VM jobs have their
own runner labels and capacity. The dispatcher schedules every enrolled queue at startup and hourly to recover missed deliveries.
A signed `queued` or `completed` workflow job notification wakes its repository within the next
one-second local check. The receiver acknowledges `in_progress` deliveries without waking it.
While the host is full, only repositories due for a worker check need a GitHub read.
When a slot opens, the dispatcher reads the signaled and waiting repositories together, using GitHub's
current job creation times, IDs and runner assignments. A delayed reread covers jobs that become visible
shortly after a notification. Settled workers also wake waiting work. Under memory pressure,
the dispatcher checks host capacity every five seconds and revalidates GitHub before admission.
An inconclusive read gets a 30-second retry (3 seconds for transient GitHub pagination races) while other healthy repositories can proceed.
A low core balance pauses discovery until the reset or the next hourly balance check. An explicit
GitHub retry deadline pauses discovery across the pool for its full duration.

`ci-fresh-pool.py` reads membership from `ci-fresh-repos.json`, checks Actions demand with the
shared queue binary, and starts one independent systemd user service per admitted guest. Restarting
the dispatcher leaves those services running. Each claim records the repository, job and guest before
registration. Older claims keep their previous CPU and memory reservations until their workers exit.
For each new `ci-fresh` container the dispatcher records four distinct online CPU IDs. It spreads
them across physical cores where possible and prefers threads with fewer outstanding assignments.
The worker checks that all four are still online
before registration and passes the explicit list to Incus so sibling starts and exits leave the
container's CPU set stable. Each new container has a 4 GiB memory limit and a 10 GiB disk limit. The worker
keeps the isolated idmap and port-filtered NIC on `ci-fresh0`. After the runner exits, the worker
stops the guest, settles any matching Codex lease and verifies removal of the guest and its registration.
A recovery failure keeps the claim visible and charged until it can be reconciled.

Docker-dependent PR jobs request exactly `[self-hosted, ci-fresh-vm]`. The same dispatcher charges
each VM for four CPUs, 6 GiB of RAM and 24 GiB of disk. Runner reservations are scoped to both the
repository and the requested label. The VM boots from the qualified 64-character fingerprint in
`~sysmgr/.config/shipyard-fresh/vm-image`, uses the filtered `ci-build0` network, and receives
only its one-job GitHub configuration. Every peer on that bridge must have port isolation enabled
before routing VM work. The worker refuses a mutable image reference or an unisolated peer.
Install the matching queue reader and worker as one release, verify an end-to-end Docker job and
its cleanup, then switch the caller workflow.
Before each admission, the dispatcher reserves 3 GiB of host headroom and each outstanding claim's
memory limit (4 GiB for new `ci-fresh` and `ci-deploy-vm-02` guests, 6 GiB for `ci-fresh-vm`) from the
kernel's reported `MemAvailable`. It charges running guests the same amount as starting guests
because their memory use can change between samples. CPU and disk also bound admissions. The
fresh lane counts each host CPU twice for developer jobs because vCPUs are time-shared, while
Shipyard rollout jobs (`ci/shipyard-rollout`) and the deploy lane reserve CPUs 1:1 so background
rollout waves never overcommit host CPUs. Any enrolled repository can use the available slots. Memory pressure stops new
admissions and leaves running workers in place.

**Host identities.** Keep the broker configuration in `~sysmgr/.config/shipyard-fresh/`. Give the
dedicated queue App exactly Actions read and repository Administration write, and install it on the
selected private reviewer repositories. The owner places its signing key at `queue-app.pem` (0600,
owned by sysmgr) and a `queue-app.json` containing the public `client_id` and numeric `installation_id`
beside it. The dispatcher renews Actions-read installation tokens and passes them to discovery on
standard input. The dispatcher and each job worker mint a short-lived token narrowed to Administration
write on the one repository whose runners they list, register or remove. No personal token is used.
The source App and the runner's protected review environment have separate credentials.

**Install the reviewed release.** Use the Go version pinned in `cmd/ci-build-worker/go.mod` to build
the Linux amd64 binary. From the reviewed source checkout, stage a release directory with private
permissions. Transfer this directory to sysmgr on box 01 and verify its checksums before activation.

```sh
DEPLOY_REPO=/path/to/deployment-repo   # the operator's deployment repo checkout
release=$(mktemp -d)
(cd cmd/ci-build-worker && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -mod=readonly -trimpath -buildvcs=false -o "$release/ci-build-worker" .)
install -m 0755 scripts/ci-fresh-job.sh scripts/ci-fresh-pool.py "$release/"
install -m 0644 scripts/ci_fresh_reader.py "$DEPLOY_REPO/rosters/ci-fresh-repos.json" "$release/"
```

As `sysmgr` on Box01, run `./ci-fresh-pool.py ready` from the verified directory with each enrolled
repository on stdin, one per invocation. After every check passes, point
`~sysmgr/.local/lib/shipyard-pool` at the verified release. Install
`templates/shipyard-fresh-pool.service` in `~sysmgr/.config/systemd/user/`, have an administrator
enable lingering with `loginctl enable-linger sysmgr`, and run `systemctl --user daemon-reload`
as sysmgr. For an upgrade, restart the dispatcher after switching the symlink. Running workers
keep their original scripts and configuration in independent units. Before rolling back to #9
or an earlier dispatcher, drain the fresh pool with the current release until no claims remain.
The #9 dispatcher requires 6 GiB for pinned containers and rejects new 4 GiB pinned claims.

The queue reader marks jobs requesting exactly `[self-hosted, ci-fresh-vm]` with
`runner_label: ci-fresh-vm`. Container jobs requesting `[self-hosted, ci-fresh]`
retain their original row format. Enable VM callers only after the pool release's
reader, dispatcher and worker have been verified together for both labels. The webhook
signals a repository and the active release's reader verifies the queued job.

**Install the Box01 review webhook.** On the pool host, create a
non-login system account and group named `shipyard-review-hook` with no supplementary groups.
Install the release’s `ci-build-worker` root-owned at
`/usr/local/lib/shipyard-review-webhook/ci-build-worker`. Create the root-owned directories
`/etc/shipyard-review-webhook` and `/var/lib/shipyard-review-wakes` with mode 0755.
In the configuration directory, install the release’s `ci-fresh-repos.json` and write the queue
App’s numeric installation ID to `installation-id`, both root-owned mode 0644.

For each roster entry, create an empty regular file in the wake directory named for the
lowercase repository basename (for example, `shipyard`), owned by `shipyard-review-hook`
with mode 0600. Only root can create, remove or replace entries. The receiver updates file
timestamps and the dispatcher reads metadata for its own roster. The owner places a shared
random printable webhook secret in `~sysmgr/.config/shipyard-fresh/webhook-hmac` (sysmgr, 0600)
and in the queue App settings. Systemd passes the single credential to the receiver with
`LoadCredential`. Install `templates/shipyard-review-webhook.service` as a system unit.

Configure an owner-controlled HTTPS ingress to forward only `POST /github/workflow-job` to
`127.0.0.1:9831`. If the existing tunnel connector runs on a separate trusted host, use the
following systemd drop-in, substituting the pool host’s private IPv4 address and the connector’s
single source IPv4 address. Route the connector to that private address on port 9831.
Verify the unit’s cgroup IP filter on the host, or enforce the same source rule with the host
firewall. The service denies outbound connects and hides home directories.

```ini
[Service]
Environment=SHIPYARD_WEBHOOK_ADDRESS=<pool-private-ip>
IPAddressAllow=<connector-private-ip>/32
```

Run `systemctl daemon-reload` and `systemctl enable --now shipyard-review-webhook.service`.
Set the queue App webhook URL to the dedicated HTTPS path, select JSON, keep TLS verification
enabled and subscribe to workflow job events. An unsigned POST returns 401. A signed ping
returns 204. Check that an authentic `queued` or `completed` delivery for a private enrolled
`[self-hosted, ci-fresh]` job gets 204 and advances the corresponding file’s modification time. An
authentic `in_progress` delivery gets 204 and leaves the timestamp unchanged. Qualify the service
sandbox with a harmless private file under the dispatcher home and an outbound connect probe
using the effective unit settings. Confirm both accesses fail before enabling admissions.
For a new installation, start admissions as `sysmgr` once reader readiness and webhook
qualification pass.

```sh
systemctl --user enable --now shipyard-fresh-pool.service
```

### Stall alert

A running dispatcher (`serve`) alerts the owner when it has made no progress for an hour:

- its loop has failed for an hour, such as a reader refusing its App installation;
- one repository's queue read has failed for an hour (a repository removed from the App is not a stall);
- a job it has seen queued is still queued when it reads the queue an hour or more later, admitted or not;
- the host has had no capacity for any job for an hour while running no pool worker, so queue reads were skipped.

The dispatcher logs `stall alert: <lane> pool stalled for <N> min: <reason>` and runs the executable
`stall-alert` in its configuration directory (`~sysmgr/.config/shipyard-fresh/` on Box01,
`~sysmgr/.config/shipyard-deploy/` on Box02) with that message on standard input. It runs the hook
again with `<lane> pool recovered` once nothing has waited an hour. A missing hook or a nonzero exit is
logged and retried every five minutes. Its output is discarded. The hook must be a regular file owned by sysmgr that no other
user can write. Keep any delivery credential in the hook or beside it, never in this repository.
For example, to send the message as a push notification:

```sh
#!/bin/sh
exec curl -fsS --max-time 20 --data-binary @- "https://ntfy.sh/$(cat ~/.config/shipyard-alert-topic)"
```

The alert cannot report a stopped dispatcher, a powered-off host, or a job that GitHub's queue
listing does not show the reader.

### Pause and roll back a dispatcher release

Work on one host at a time as `sysmgr`. Keep repository Administration write on that host's
queue App installation throughout so both releases can read the queue and manage their runners.
Keep the Box01 webhook receiver, ingress and App deliveries active during a dispatcher rollback.

1. Record the current symlink target and verify the checksums and enrolled roster of the retained,
   reviewed App-only release directory. Select the row for the host being rolled back.

   | Host | Dispatcher unit | Release symlink under `~/.local/lib/` |
   |---|---|---|
   | Box01 | `shipyard-fresh-pool.service` | `shipyard-pool` |
   | Box02 | `shipyard-deploy-pool.service` | `shipyard-deploy-pool` |

2. Run `systemctl --user disable --now` for that dispatcher unit only. Leave the independent
   worker units running. Drain needs the stopped dispatcher's lock. Run the matching command
   through the current release symlink before switching it.

   ```sh
   # Box01
   ~/.local/lib/shipyard-pool/ci-fresh-pool.py drain
   # Box02
   ~/.local/lib/shipyard-deploy-pool/ci-fresh-pool.py --deploy drain
   ```

   Drain requests withdrawal from idle workers and recovers terminated workers. Require exit 0.
   Exit 1 means a claim is still charged. Let running jobs finish and rerun drain to reconcile
   cleanup. On exit 2 or uncertain cleanup, keep admissions paused and reconcile the exact worker
   unit, Incus guest, GitHub runner ID and any matching Codex lease before rerunning drain.

3. Point the host's symlink at the verified App-only directory and confirm `sysmgr` can traverse
   it and execute the dispatcher and worker. From the restored release, run the matching command
   once per enrolled repository with `repo` set to its `OWNER/REPO` name. Require exit 0 for every
   repository before resuming admissions.

   ```sh
   # Box01
   printf '%s\n' "$repo" | ~/.local/lib/shipyard-pool/ci-fresh-pool.py ready
   # Box02
   printf '%s\n' "$repo" | ~/.local/lib/shipyard-deploy-pool/ci-fresh-pool.py --deploy ready
   ```

4. Re-enable and start that dispatcher with `systemctl --user enable --now`. Verify a successful
   real review on Box01 or a non-publishing `ci-deploy-vm-02` job on Box02. Record the actual job's
   worker unit, guest name and GitHub runner name and ID. Confirm that the worker exited, its guest
   and claim are gone, the runner name and ID are absent from the repository's complete authenticated
   runner list, and any matching Codex lease was settled. Keep work on the other host pending until
   these checks pass.

### Tear down host bootstrap

`ci-box-host.sh rollback` refuses while any guest still uses a bridge (per Incus, or a port on
the kernel bridge) or Incus is unreachable, since it could not prove that. Otherwise it removes
the bridges and the pool (if unused), then the `DOCKER-USER` drops, the tagged ufw rules, the ARC
conf, the Incus units' boot enablement and the group membership; delete the guests first. The LXD snap
purge and the Docker prune cannot be undone.

Known limits: ufw's stock before rules still forward ICMP (such as ping) from guests to the LAN; a PR adding its
own job named like a required check is a separate, pre-existing limit.

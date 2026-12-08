#!/usr/bin/env bash
# Single-quoted guest commands and awk programs are evaluated by their interpreters.
# shellcheck disable=SC2016
# Bake and boot-check a private, unaliased Incus image for a disposable Docker runner.
set -euo pipefail
umask 077
here=$(cd "$(dirname "$0")" && pwd)
base=17ede1f1c38e8d4fb7a091f6fd63bdf7ee944e3b32df67d55585c051d6492253
die() { echo "ci-build-vm-image: $*" >&2; exit 1; }
[ "$#" = 1 ] && [ "$1" = build ] || die "usage: ci-build-vm-image.sh build"
[ "$(incus remote get-default)" = local ] && [ "$(incus project get-current)" = default ] ||
  die "select the local Incus remote and default project"
# The cache answers on the existing ci-build0 bridge's own address, read from Incus before any builder exists.
octet='(0|[1-9][0-9]?|1[0-9][0-9]|2[0-4][0-9]|25[0-5])'
BUILD_GW=$(incus network get ci-build0 ipv4.address < /dev/null 2> /dev/null) || BUILD_GW=
[[ $BUILD_GW =~ ^$octet\.$octet\.$octet\.$octet/[0-9]{1,2}$ ]] || die "ci-build0 has no usable IPv4 address"
BUILD_GW=${BUILD_GW%/*} RUNNER_HOME=/home/runner

work=$(mktemp -d)
builder="shipyard-vm-image-$(date +%s)-$$"
owned=
pending=
cleanup() {
  local rc=$?
  if [ -n "$owned" ]; then incus delete --force "$owned" < /dev/null || rc=1; fi
  if [ -n "$pending" ]; then
    if incus query "/1.0/images/$pending" | jq -e --arg b "$builder" '
      .public == false and .aliases == [] and .properties["shipyard.build"] == $b' > /dev/null; then
      incus image delete "$pending" < /dev/null || rc=1
    else
      echo "Inspect unqualified image $pending from $builder" >&2
      rc=1
    fi
  fi
  rm -rf -- "$work"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

start_vm() {
  local image=$1 name=$2; shift 2
  incus init "$image" "$name" --vm --no-profiles -s ci -d root,size=12GiB \
    -c limits.cpu=2 -c limits.memory=2GiB -c boot.autostart=false "$@" < /dev/null
  owned=$name
  incus config device add "$name" eth0 nic network=ci-build0 name=eth0 \
    security.mac_filtering=true security.ipv4_filtering=true security.port_isolation=true < /dev/null
  incus start "$name" < /dev/null
  incus wait "$name" agent --timeout 300 < /dev/null
  timeout 900 incus exec "$name" -- cloud-init status --wait < /dev/null
}
guest() { incus exec "$owned" -- "$@" < /dev/null; }
runner_identity() { guest awk -F: -v gid="$gid" '$3 == 1000 || $4 == gid {print $1, $3, $4, $6}' /etc/passwd; }
runner_group() { guest awk -F: -v gid="$gid" '$3 == gid {print $1 ":" $4}' /etc/group; }

bash "$here/ci-fresh-image.sh" runner-files "$work/runner"
bash "$here/ci-fresh-image.sh" toolchain-files "$work/toolchains"
version=$(< "$work/runner/version")
cloud_config=$(cat <<'YAML'
#cloud-config
package_update: true
packages: [docker.io, docker-buildx, docker-compose-v2, gh, git, jq, shellcheck, unzip, python3-venv, curl, ca-certificates, lsof]
users:
  - default
runcmd:
  # String entries become one sh script whose status is its last line's: stop at the first failure so cloud-init reports it.
  - set -e
  # Headless Chrome for browser tests (lattice tests/reference/live_ui.py); the .deb also adds Google's apt source.
  - curl -fsSLo /tmp/chrome.deb https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb
  - DEBIAN_FRONTEND=noninteractive apt-get install -y /tmp/chrome.deb
  - rm -f /tmp/chrome.deb
YAML
)
base_ref="images:$base"
if incus query "/1.0/images/$base" >/dev/null 2>&1 < /dev/null; then
  base_ref=$base
fi
start_vm "$base_ref" "$builder" -c "cloud-init.user-data=$cloud_config"
# Finish the base image's default-user boot before replacing its privileged account.
gid=$(guest id -g ubuntu)
[[ $gid =~ ^[0-9]+$ ]] && (( gid >= 1000 )) && [ "$(runner_group)" = ubuntu: ] &&
  [ "$(runner_identity)" = "ubuntu 1000 $gid /home/ubuntu" ] ||
  die "unexpected owner of the runner UID or GID in the builder"
guest bash -ec 'if id runner >/dev/null 2>&1 || getent group runner >/dev/null; then exit 1; fi
  userdel --remove ubuntu
  groupadd --gid "$1" runner
  useradd --create-home --uid 1000 --gid runner --groups docker --shell /bin/bash runner
  rm -f /etc/sudoers.d/90-cloud-init-users
  printf "users: []\n" > /etc/cloud/cloud.cfg.d/99-shipyard-users.cfg
  printf "datasource_list: [ NoCloud, None ]\n" > /etc/cloud/cloud.cfg.d/99-shipyard-fastboot.cfg
  systemctl disable --now apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service >/dev/null 2>&1 || true
  systemctl mask apt-daily.service apt-daily-upgrade.service unattended-upgrades.service >/dev/null 2>&1 || true' bash "$gid"
incus file push "$work/runner/runner.tgz" "$builder/tmp/runner.tgz"
guest runuser -u runner -- mkdir "$RUNNER_HOME/actions-runner"
guest tar --extract --gzip --file /tmp/runner.tgz --directory "$RUNNER_HOME/actions-runner" --no-same-owner
guest chown -R runner:runner "$RUNNER_HOME/actions-runner"
guest rm /tmp/runner.tgz
guest "$RUNNER_HOME/actions-runner/bin/installdependencies.sh"
incus file push --mode 0755 "$work/runner/shipyard-jit-run" "$builder/usr/local/bin/shipyard-jit-run"
# The fresh container image's verified uv, Node, pnpm and Python, installed and checked offline the same way.
incus file push "$work/toolchains/uv.tgz" "$builder/tmp/uv.tgz"
incus file push "$work/toolchains/node.tgz" "$builder/tmp/node.tgz"
incus file push --mode 0755 "$work/toolchains/shipyard-toolchains" "$builder/tmp/shipyard-toolchains"
guest /tmp/shipyard-toolchains install
guest /tmp/shipyard-toolchains smoke || die "toolchain smoke check failed"
guest rm /tmp/shipyard-toolchains
# Wire optional read-only ci-cache pull-through endpoints on ci-build0 (its gateway, ports 5000 and 8888).
# Every client probes health or falls back transparently to upstream when ci-cache is absent.
IFS= read -r -d '' cache_setup <<'SH' || true
mkdir -p /etc/docker @RUNNER_HOME@/.gradle/init.d
  printf "{\"registry-mirrors\":[\"http://@BUILD_GW@:5000\"]}\n" > /etc/docker/daemon.json
  cat > @RUNNER_HOME@/.gradle/init.d/shipyard-cache.gradle <<'GRADLE'
boolean cacheUp = false
try {
    def conn = (HttpURLConnection) new URL("http://@BUILD_GW@:8888/healthz").openConnection()
    conn.setConnectTimeout(500)
    conn.setReadTimeout(500)
    cacheUp = (conn.getResponseCode() == 200)
    conn.disconnect()
} catch (Exception ignored) {}

if (cacheUp) {
    def rewriteRepo = { repo ->
        if (repo instanceof MavenArtifactRepository && repo.url != null) {
            def u = repo.url.toString()
            if (u.startsWith("https://repo.maven.apache.org/maven2")) {
                repo.url = uri(u.replace("https://repo.maven.apache.org/maven2", "http://@BUILD_GW@:8888/maven-central"))
                repo.allowInsecureProtocol = true
            } else if (u.startsWith("https://plugins.gradle.org/m2")) {
                repo.url = uri(u.replace("https://plugins.gradle.org/m2", "http://@BUILD_GW@:8888/gradle-plugins"))
                repo.allowInsecureProtocol = true
            }
        }
    }
    settingsEvaluated { settings ->
        settings.pluginManagement.repositories.all(rewriteRepo)
        settings.dependencyResolutionManagement.repositories.all(rewriteRepo)
    }
    allprojects {
        buildscript.repositories.all(rewriteRepo)
        repositories.all(rewriteRepo)
    }
}
GRADLE
  chown -R runner:runner @RUNNER_HOME@/.gradle
  cat > /etc/systemd/system/shipyard-cache-env.service <<'UNIT'
[Unit]
Description=Configure runner env for local read-only ci-cache when reachable
After=network-online.target
Wants=network-online.target
Before=cloud-final.service

[Service]
Type=oneshot
ExecStart=/bin/sh -c "rm -f @RUNNER_HOME@/actions-runner/.env; if curl -fsS --connect-timeout 1 --max-time 2 http://@BUILD_GW@:8888/healthz >/dev/null 2>&1; then printf 'GRYPE_DB_UPDATE_URL=http://@BUILD_GW@:8888/grype-db/databases\n' > @RUNNER_HOME@/actions-runner/.env && chown runner:runner @RUNNER_HOME@/actions-runner/.env; fi"

[Install]
WantedBy=multi-user.target
UNIT
  systemctl enable shipyard-cache-env.service >/dev/null 2>&1
SH
cache_setup=${cache_setup//@BUILD_GW@/$BUILD_GW}
guest bash -ec "${cache_setup//@RUNNER_HOME@/$RUNNER_HOME}"

machine_id=$(guest cat /etc/machine-id)
[[ $machine_id =~ ^[a-f0-9]{32}$ ]] || die "invalid builder machine identity"
guest systemctl stop docker.socket docker.service containerd.service systemd-random-seed.service
guest rm -f /var/lib/systemd/random-seed
guest rm -rf /var/lib/docker /var/lib/containerd
guest apt-get clean
guest cloud-init clean --logs --seed --machine-id
guest sh -ec 'rm -f /etc/ssh/ssh_host_*; truncate -s 0 /etc/machine-id'
incus stop "$builder" --timeout 60 < /dev/null
# A unique property identifies this candidate even if publication is interrupted.
published=$(LC_ALL=C incus publish "$builder" --quiet --format split \
  "shipyard.build=$builder" "shipyard.base=$base" "runner=$version" < /dev/null)
fingerprint=${published##* }
[[ $fingerprint =~ ^[a-f0-9]{64}$ ]] || die "cannot identify the image published from $builder"
pending=$fingerprint
echo "Checking private VM image $fingerprint" >&2
incus delete "$builder" < /dev/null
owned=

# The candidate gets a new identity and an ordinary first boot without the builder's cloud config.
start_vm "$fingerprint" "$builder-check"
[ "$(runner_group)" = runner: ] && [ "$(runner_identity)" = "runner 1000 $gid /home/runner" ] ||
  die "unexpected clone runner identity"
guest bash -ec 'if id ubuntu >/dev/null 2>&1; then exit 1; fi
  # Ubuntu sudo-rs returns success even when the listed user has no privileges.
  listing=$(LC_ALL=C sudo -n -l -U runner 2>&1) || :
  test "$listing" = "User runner is not allowed to run sudo on $(hostname)."
  if runuser -u runner -- sudo -n true >/dev/null 2>&1; then exit 1; fi' || die "clone granted a default login or sudo"
clone_id=$(guest cat /etc/machine-id)
[[ $clone_id =~ ^[a-f0-9]{32}$ && $clone_id != "$machine_id" ]] || die "clone reused builder identity"
[ "$(guest runuser -u runner -- "$RUNNER_HOME/actions-runner/bin/Runner.Listener" --version)" = "$version" ] ||
  die "unexpected runner version in clone"
rc=0
guest runuser -u runner -- /usr/local/bin/shipyard-jit-run || rc=$?
[ "$rc" = 64 ] || die "empty JIT configuration was not rejected"
guest bash -ec 'cd "$1"
  test ! -e .runner && test ! -e .credentials && test ! -e .credentials_rsaparams' _ "$RUNNER_HOME/actions-runner" || die "runner already registered"
incus exec "$owned" --cwd /home/runner -- runuser -u runner -- bash -se <<'CHECK'
set -euo pipefail
containers=$(docker ps -aq)
images=$(docker image ls -aq)
test -z "$containers$images"
mkdir image-proof
cd image-proof
echo vm-image-ok > marker
printf 'FROM scratch\nCOPY marker /marker\n' > Dockerfile
docker buildx build --load -t vm-image-proof .
cid=$(docker create vm-image-proof /unused)
docker cp "$cid:/marker" - | tar -xO | cmp - marker
timeout 60 google-chrome --headless --dump-dom 'data:text/html,vm-image-browser-ok' > chrome.html
grep -Fq vm-image-browser-ok chrome.html
CHECK
incus delete --force "$owned" < /dev/null
owned=
pending=
echo "Qualified VM image $fingerprint (runner $version)"

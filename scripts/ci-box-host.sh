#!/usr/bin/env bash
# Host prep for the disposable CI VMs and containers on the CI box (see docs/SELF_HOSTED_RUNNERS.md).
# Run by the owner as root, from a root-owned copy: every host CI job can write sysmgr's home.
set -euo pipefail

POOL=ci; TAG=shipyard-ci; OWNER=sysmgr; ARC_BYTES=2147483648
# The credential broker's Incus proxy device publishes it here, on the host side of the fresh bridge.
# Guests reach it as host INPUT; the build bridge cannot.
BROKER_PORT=8787
# The read-only pull-through artifact and Docker registry cache publishes here, on the build bridge.
# Its HTTP port (GET/HEAD only, enforced by its nginx) is also published on the fresh bridge, by its own
# Incus proxy device; fresh containers reach nothing else of the cache, and build VMs cannot reach the broker.
CACHE_DOCKER_PORT=5000
CACHE_HTTP_PORT=8888
LAB=shipyard-ci-lab; GARM_UNIT=$LAB-c0-garm.service
# Incus starts at boot, and with it guest boot.autostart, only with these enabled; the old lab disabled them.
INCUS_UNITS="incus.socket incus-startup.service incus-lxcfs.service"
ARC_PARAM=${ARC_PARAM:-/sys/module/zfs/parameters/zfs_arc_max}
ARC_CONF=${ARC_CONF:-/etc/modprobe.d/shipyard-ci-zfs.conf}
AFTER_RULES=${AFTER_RULES:-/etc/ufw/after.rules}; AFTER6_RULES=${AFTER6_RULES:-/etc/ufw/after6.rules}
UFW_DEFAULTS=${UFW_DEFAULTS:-/etc/default/ufw}
# /usr/sbin/lxc is lxd-installer's wrapper, which reinstalls the snap once it is gone
LXC=${LXC:-/snap/bin/lxc}

usage() {
  cat >&2 <<'EOF'
usage: ci-box-host.sh preflight|apply|status|rollback
  preflight  exit 1 naming the cause unless the host is safe to change
  apply      preflight, then: tear down the old lab (GARM unit, firewall objects, LXD snap, ci-lab0),
             prune host Docker images and build cache, cap the ZFS ARC at 2 GiB, create the Incus pool
             and the ci-build0/ci-fresh0 bridges, add the shipyard-ci ufw rules and DOCKER-USER drops,
             enable the Incus units at boot, add sysmgr to incus-admin. Idempotent.
  status     print what exists (no secrets); run before and after apply
  rollback   refuse while Incus is unreachable or a guest uses a bridge; else remove the bridges, the
             pool (if unused), the DOCKER-USER drops, the shipyard-ci ufw rules, the ARC conf, the
             Incus units' boot enablement and sysmgr's incus-admin membership. NOT reversible: the
             LXD snap purge and the Docker prune.
EOF
  exit 1
}
die() { echo "ci-box-host: $*" >&2; exit 1; }
say() { echo "==> $*"; }
# The /24 prefixes (first three octets) of the two bridges, set by the deploy repo. Only preflight and apply
# need them; status and rollback address the bridges by name.
octet='(0|[1-9][0-9]?|1[0-9][0-9]|2[0-4][0-9]|25[0-5])'
case "${1:-}" in
  preflight|apply)
    [ -n "${CI_BUILD_NET:-}" ] || die "CI_BUILD_NET is required: the first three octets of the ci-build0 /24"
    [ -n "${CI_FRESH_NET:-}" ] || die "CI_FRESH_NET is required: the first three octets of the ci-fresh0 /24"
    for net in CI_BUILD_NET CI_FRESH_NET; do
      [[ ${!net} =~ ^$octet\.$octet\.$octet$ ]] || die "$net must be three dotted octets"
    done ;;
esac
BRIDGES="ci-build0:${CI_BUILD_NET:-} ci-fresh0:${CI_FRESH_NET:-}"

uplink() { ip -4 route show default | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}'; }

preflight() {
  local out kb cmd
  [ "$(id -u)" -eq 0 ] || die "not root"
  [ "$CI_BUILD_NET" != "$CI_FRESH_NET" ] || die "CI_BUILD_NET and CI_FRESH_NET must differ"
  for entry in $BRIDGES; do  # an existing bridge must already be the requested network
    if incus network show "${entry%%:*}" >/dev/null 2>&1; then
      out=$(incus network get "${entry%%:*}" ipv4.address 2>/dev/null) || out=
      [ "$out" = "${entry#*:}.1/24" ] ||
        die "${entry%%:*} already exists with address '${out:-none}', not ${entry#*:}.1/24"
    fi
  done
  out=$(ufw status)
  [[ $out == "Status: active"* ]] || die "ufw is not active"
  grep -qx 'IPV6=yes' "$UFW_DEFAULTS" || die "ufw IPv6 support is off; the IPv6 rules need IPV6=yes in $UFW_DEFAULTS"
  out=$({ ip -o -4 route show table all; ip -o -4 addr show; } | grep -vE 'ci-(build|fresh)0' | python3 -c '
import ipaddress, re, sys
bridges = [ipaddress.ip_network(n + ".0/24") for n in sys.argv[1:]]
for line in sys.stdin:
    if any(ipaddress.ip_network(a, strict=False).overlaps(b)
           for a in re.findall(r"\b\d+\.\d+\.\d+\.\d+(?:/\d+)?\b", line) for b in bridges):
        print(line.strip())' "$CI_BUILD_NET" "$CI_FRESH_NET")
  [ -z "$out" ] || die "an existing route or address overlaps $CI_BUILD_NET.0/24 or $CI_FRESH_NET.0/24: ${out//$'\n'/; }"
  [ -n "$(uplink)" ] || die "no default route to find the uplink"
  kb=$(df -k --output=avail / | tail -1)
  [ "${kb// /}" -ge 26214400 ] || die "less than 25 GiB free on /"
  command -v incus >/dev/null || die "incus is not installed"
  incus info >/dev/null 2>&1 || die "the Incus daemon is not reachable; start it with: systemctl start incus.socket"
  if incus project show "$LAB" >/dev/null 2>&1; then
    out=$(incus list --project "$LAB" -f csv -c n) || die "cannot list the lab's Incus instances"
    [ -z "$out" ] || die "the lab's Incus project still has instances: ${out//$'\n'/ }"
  fi
  if snap list lxd >/dev/null 2>&1; then
    out=$("$LXC" list --all-projects -f csv -c n) || die "cannot list LXD instances"
    [ -z "$out" ] || die "LXD instances exist; only the empty lab project may be removed: ${out//$'\n'/ }"
    out=$("$LXC" storage list -f csv | cut -d, -f1) || die "cannot list LXD storage pools"
    [ -z "$out" ] || die "LXD storage pools exist, and the purge would destroy their volumes: ${out//$'\n'/ }"
  fi
  for cmd in iptables ip6tables; do
    out=$("$cmd" -w -S DOCKER-USER 2>/dev/null | grep -vxE -- '-N DOCKER-USER|-A DOCKER-USER -j RETURN|-A DOCKER-USER (-[io] ci-lab0 -j SCILAB-FWD|-i ci-(build|fresh)0 ! -o [^ ]+ -j DROP|! -i [^ ]+ -o ci-(build|fresh)0 -j DROP)' || true)
    [ -z "$out" ] || die "$cmd DOCKER-USER has rules that ufw would flush: ${out//$'\n'/; }"
  done
  echo "preflight ok"
}

teardown_lab() {
  local d t
  say "lab teardown"
  if [ -n "$(systemctl list-units --all --no-legend "$GARM_UNIT")" ]; then systemctl stop "$GARM_UNIT"; fi
  if iptables -w -n -L SCILAB-FWD >/dev/null 2>&1; then
    for d in -i -o; do
      if iptables -w -C DOCKER-USER $d ci-lab0 -j SCILAB-FWD 2>/dev/null; then
        iptables -w -D DOCKER-USER $d ci-lab0 -j SCILAB-FWD
      fi
    done
    iptables -w -F SCILAB-FWD
    iptables -w -X SCILAB-FWD
  fi
  for t in "inet scilab_input" "bridge scilab_l2" "ip scilab_nat"; do
    # shellcheck disable=SC2086
    if nft list table $t >/dev/null 2>&1; then nft delete table $t; fi
  done
  if snap list lxd >/dev/null 2>&1; then snap remove --purge lxd; fi
  # Preflight refused any lab instance, so the lab's Incus project holds only its worker image and
  # profile, which use its pool and ci-lab0; Incus refuses to delete anything still in use.
  if incus project show "$LAB" >/dev/null 2>&1; then
    for d in $(incus image list --project "$LAB" -f csv -c F); do incus image delete --project "$LAB" "$d"; done
    for d in $(incus profile list --project "$LAB" -f csv -c n); do
      [ "$d" = default ] || incus profile delete --project "$LAB" "$d"
    done
    incus project delete "$LAB"
  fi
  if incus network show ci-lab0 >/dev/null 2>&1; then incus network delete ci-lab0; fi
  if incus storage show "$LAB" >/dev/null 2>&1; then incus storage delete "$LAB"; fi
}

prune_docker() {
  say "prune host Docker images and build cache"
  command -v docker >/dev/null || return 0
  docker image prune -af
  docker builder prune -af
}

cap_arc() {
  say "cap ZFS ARC at 2 GiB"
  echo "options zfs zfs_arc_max=$ARC_BYTES" > "$ARC_CONF"
  modprobe zfs
  echo "$ARC_BYTES" > "$ARC_PARAM"
}

# ufw evaluates rules top-down and the host has its own (such as an SSH allow), so the rules are
# prepended, last first, to lead every chain in this order: allows to the gateway, then denies, then
# the one route allow. Extra arguments after uplink are additional allows, put first in order. ufw
# skips rules it has, and lists the IPv6-only rule after every IPv4 rule, without "from ::/0 to ::/0".
bridge_rules() {
  local br=$1 net=$2 gw=$2.1 up=$3; shift 3
  local cidr spec want i
  local specs=(
    "$@"
    "allow in on $br to $gw port 67 proto udp"
    "allow in on $br to 255.255.255.255 port 67 proto udp"
    "allow in on $br to $gw port 53 proto udp"
    "allow in on $br to $gw port 53 proto tcp"
    "deny in on $br"
  )
  for cidr in 10.0.0.""0/8 172.16.0.""0/12 192.168.0.""0/16 100.64.0.""0/10 169.254.0.0/16; do
    specs+=("route deny in on $br to $cidr")
  done
  specs+=("route allow in on $br out on $up from $net.0/24" "route deny in on $br from ::/0 to ::/0")
  for ((i = ${#specs[@]} - 1; i >= 0; i--)); do
    spec=${specs[i]}
    # shellcheck disable=SC2086 # a spec is the words of one ufw rule
    if [[ $spec == "route "* ]]; then ufw route prepend ${spec#route } comment "$TAG"; else ufw prepend $spec comment "$TAG"; fi
  done
  want=$(for spec in "${specs[@]}"; do echo "ufw ${spec% from ::/0 to ::/0} comment '$TAG'"; done)
  [ "$(ufw show added | grep -F -- "on $br ")" = "$want" ] || die "ufw rules on $br are not exactly the expected ones in order"
}

# Docker accepts forwarded traffic to its published host ports before ufw's chains see it, so each
# bridge also gets DROPs in DOCKER-USER, which Docker evaluates first: a guest bridge forwards only to
# and from the uplink. ufw restores DOCKER-USER (flushed) from its after rules at boot and on reload.
# The rules are written as iptables -S prints them.
docker_hook() {
  local up=$1 pair cmd file entry br reload=0
  for pair in "iptables:$AFTER_RULES" "ip6tables:$AFTER6_RULES"; do
    file=${pair#*:}
    if grep -qFx "# BEGIN $TAG" "$file"; then continue; fi
    [ -z "$(tail -c 1 "$file")" ] || echo >> "$file"
    {
      printf '# BEGIN %s\n*filter\n:DOCKER-USER - [0:0]\n' "$TAG"
      for entry in $BRIDGES; do
        br=${entry%%:*}
        printf -- '-A DOCKER-USER -i %s ! -o %s -j DROP\n-A DOCKER-USER ! -i %s -o %s -j DROP\n' "$br" "$up" "$up" "$br"
      done
      printf 'COMMIT\n# END %s\n' "$TAG"
    } >> "$file"
    reload=1
  done
  [ "$reload" -eq 0 ] || ufw reload
  for pair in "iptables:$AFTER_RULES" "ip6tables:$AFTER6_RULES"; do
    cmd=${pair%%:*}
    for entry in $BRIDGES; do
      br=${entry%%:*}
      if ! { "$cmd" -w -C DOCKER-USER -i "$br" ! -o "$up" -j DROP && "$cmd" -w -C DOCKER-USER ! -i "$up" -o "$br" -j DROP; }; then
        die "$cmd DOCKER-USER does not drop $br traffic that skips the uplink"
      fi
    done
  done
}

# A rule ufw already has is not moved, so check the live chains: no host rule comes before a bridge rule.
check_chains() {
  local c
  for c in iptables:ufw-user-input iptables:ufw-user-forward ip6tables:ufw6-user-input ip6tables:ufw6-user-forward; do
    "${c%%:*}" -w -S "${c#*:}" | awk '/^-A/ {if (/ -i ci-(build|fresh)0 /) {if (host) bad = 1} else host = 1} END {exit bad}' ||
      die "a host rule in ${c#*:} comes before the bridge rules"
  done
}

apply() {
  local entry br net groups u
  preflight
  for u in $INCUS_UNITS; do
    systemctl is-enabled --quiet "$u" || { say "enable $u at boot"; systemctl enable "$u"; }
    # started too, so the first shutdown already runs incus-startup's clean instance stop
    systemctl is-active --quiet "$u" || { say "start $u"; systemctl start "$u"; }
  done
  teardown_lab
  prune_docker
  cap_arc
  say "Incus pool $POOL and bridges"
  incus storage show "$POOL" >/dev/null 2>&1 || incus storage create "$POOL" zfs size=160GiB
  for entry in $BRIDGES; do
    br=${entry%%:*}; net=${entry##*:}
    incus network show "$br" >/dev/null 2>&1 ||
      incus network create "$br" "ipv4.address=$net.1/24" ipv4.nat=true ipv6.address=none
  done
  say "ufw rules"
  for entry in $BRIDGES; do
    br=${entry%%:*}; net=${entry##*:}
    if [ "$br" = ci-fresh0 ]; then
      # The cache allow comes first: on a host that has the broker allow, ufw prepends only the new rule.
      bridge_rules "$br" "$net" "$(uplink)" \
        "allow in on $br to $net.1 port $CACHE_HTTP_PORT proto tcp" \
        "allow in on $br to $net.1 port $BROKER_PORT proto tcp"
    else
      bridge_rules "$br" "$net" "$(uplink)" \
        "allow in on $br to $net.1 port $CACHE_DOCKER_PORT proto tcp" \
        "allow in on $br to $net.1 port $CACHE_HTTP_PORT proto tcp"
    fi
  done
  check_chains
  docker_hook "$(uplink)"
  groups=$(id -nG "$OWNER")
  if [[ " $groups " != *" incus-admin "* ]]; then
    say "add $OWNER to incus-admin (applies to new logins)"
    usermod -aG incus-admin "$OWNER"
  fi
  echo "apply ok"
}

status() {
  echo "== storage pools"; incus storage list -f csv 2>&1 || true
  echo "== networks"; incus network list -f csv 2>&1 || true
  echo "== ufw rules tagged $TAG"; ufw show added | grep -F " comment '$TAG'" || echo none
  echo "== ZFS ARC cap"; cat "$ARC_PARAM" 2>&1 || true; ls "$ARC_CONF" 2>&1 || true
  echo "== LXD snap"; snap list lxd 2>&1 || true
  echo "== GARM unit"; systemctl list-units --all --no-legend "$GARM_UNIT"
  echo "== Incus units"
  for u in $INCUS_UNITS; do echo "$u $(systemctl is-enabled "$u" 2>&1) $(systemctl is-active "$u" 2>&1)"; done
  echo "== DOCKER-USER"; iptables -w -S DOCKER-USER 2>&1 || true; ip6tables -w -S DOCKER-USER 2>&1 || true
  echo "== $OWNER groups"; id -nG "$OWNER"
  echo "== free on /"; df -h /
}

# The ufw rules isolate the guests, so they go last, after the bridges, which no guest may still use.
rollback() {
  local line spec entry br words used pair cmd file out
  [ "$(id -u)" -eq 0 ] || die "not root"
  incus info >/dev/null 2>&1 || die "the Incus daemon is not reachable, so rollback cannot prove no guest uses a bridge"
  for entry in $BRIDGES; do
    br=${entry%%:*}
    # a guest's port on the kernel bridge, whatever Incus reports
    out=$(ip -o link show master "$br" 2>/dev/null || true)
    [ -z "$out" ] || die "$br still has ports attached: ${out//$'\n'/; }"
    incus network show "$br" >/dev/null 2>&1 || continue
    used=$(incus query "/1.0/networks/$br" | jq -r '.used_by | join(" ")')
    [ -z "$used" ] || die "$br is still used by $used; delete those first"
  done
  say "remove bridges and pool (pool kept if still in use)"
  for entry in $BRIDGES; do
    br=${entry%%:*}
    if incus network show "$br" >/dev/null 2>&1; then incus network delete "$br"; fi
  done
  if incus storage show "$POOL" >/dev/null 2>&1; then incus storage delete "$POOL" || echo "kept pool $POOL"; fi
  say "remove the DOCKER-USER drops"
  for pair in "iptables:$AFTER_RULES" "ip6tables:$AFTER6_RULES"; do
    cmd=${pair%%:*}; file=${pair#*:}
    out=$(awk -v b="# BEGIN $TAG" -v e="# END $TAG" '$0 == b {skip = 1} !skip {print} $0 == e {skip = 0}' "$file")
    printf '%s\n' "$out" > "$file"
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      read -ra words <<< "${line/#-A /-D }"
      "$cmd" -w "${words[@]}"
    done <<< "$("$cmd" -w -S DOCKER-USER 2>/dev/null | grep -E -- ' -[io] ci-(build|fresh)0 ' || true)"
  done
  say "remove $TAG ufw rules"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    spec=${line#ufw }; spec=${spec% comment \'"$TAG"\'}
    read -ra words <<< "$spec"
    if [ "${words[0]}" = route ]; then ufw --force route delete "${words[@]:1}"; else ufw --force delete "${words[@]}"; fi
  done <<< "$(ufw show added | grep -F " comment '$TAG'" || true)"
  rm -f "$ARC_CONF"
  # shellcheck disable=SC2086 # the unit names
  systemctl disable $INCUS_UNITS
  if [[ " $(id -nG "$OWNER") " == *" incus-admin "* ]]; then gpasswd -d "$OWNER" incus-admin; fi
  echo "rollback ok (live ARC cap lasts until reboot)"
}

case "${1:-}" in
  preflight) preflight ;;
  apply) apply ;;
  status) status ;;
  rollback) rollback ;;
  *) usage ;;
esac

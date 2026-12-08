#!/usr/bin/env bash
# Run ci-box-host.sh against fake host commands (the process boundary).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf -- "$T"' EXIT
export STATE="$T/state" CALLS="$T/calls" MUT="$T/mutations" ARC_PARAM="$T/arc_param" ARC_CONF="$T/arc.conf"
export AFTER_RULES="$T/after.rules" AFTER6_RULES="$T/after6.rules" UFW_DEFAULTS="$T/ufw.defaults" LXC="$T/bin/lxc"
mkdir -p "$T/bin"
export CI_BUILD_NET=192.0.2 CI_FRESH_NET=198.51.100
A10=10.0.0.""0 A172=172.16.0.""0 A192=192.168.0.""0 A100=100.64.0.""0  # the RFC 1918 and CGNAT ranges ufw must deny
export PATH="$T/bin:$PATH"

# One fake serves every host command; MUT lists only the calls that change the host.
cat > "$T/bin/fake" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
n=$(basename "$0"); a="$*"
printf '%s %s\n' "$n" "$a" >> "$CALLS"
mut() { printf '%s %s\n' "$n" "$a" >> "$MUT"; }
lab_unused() {  # like Incus: the lab's project and pool cannot go while its image or profile remains
  if [ -s "$STATE/lab-images" ] || [ -e "$STATE/lab-profile-worker" ]; then echo "Error: $1 in use" >&2; exit 1; fi
}
add_rule() {  # top|bottom, then the rule as given; like real ufw, the IPv6-only rule is listed apart
  local line="ufw ${2% comment shipyard-ci} comment 'shipyard-ci'" f="$STATE/ufw"
  if [[ $line == *" from ::/0 to ::/0 "* ]]; then line=${line/ from ::\/0 to ::\/0/}; f="$STATE/ufw6"; fi
  if grep -qFx -- "$line" "$f"; then return 0; fi
  if [ "$1" = top ]; then { echo "$line"; cat "$f"; } > "$f.new"; mv "$f.new" "$f"; else echo "$line" >> "$f"; fi
}
case "$n $1" in
  "id -u") echo "${FAKE_UID:-0}" ;;
  "id -nG") cat "$STATE/groups" ;;
  "df -k") printf 'Avail\n%s\n' "${FAKE_DF_KB:-55000000}" ;;
  "df -h") echo "/dev/root 231G 170G 50G 78% /" ;;
  "ip -4") echo "default via 203.0.113.1 dev enp0s31f6 proto dhcp" ;;
  "ip -o") case "$3" in  # policy tables' routes appear only with "table all"
      route) cat "$STATE/routes"; if [[ $a == *" table all"* ]]; then cat "$STATE/routes-other"; fi ;;
      addr) cat "$STATE/addrs" ;;
      show) cat "$STATE/ports-$5" 2>/dev/null || true ;;  # ip -o link show master <bridge>
    esac ;;
  "lxc list")  # like lxd-installer's /usr/sbin/lxc once the snap is gone
    [ -e "$STATE/lxd-snap" ] || { echo "Unable to trigger the installation of the LXD snap." >&2; exit 1; }
    [ -z "${FAKE_LXC_LIST_FAIL:-}" ] || exit 1
    cat "$STATE/lxd-instances" ;;
  "lxc storage") [ -z "${FAKE_LXC_STORAGE_FAIL:-}" ] || exit 1; cat "$STATE/lxd-pools" ;;
  "ufw status") echo "Status: ${FAKE_UFW:-active}" ;;
  "ufw show") cat "$STATE/ufw" "$STATE/ufw6" ;;  # like real ufw, IPv6-only rules (ufw6) after the rest
  "ufw --force")  # like real ufw, delete drops any rule with this spec, whatever its comment; route rules need "route delete"
    mut; case "$a" in
      "--force delete route "*) echo "ERROR: Invalid syntax" >&2; exit 1 ;;
      "--force route delete "*) spec="ufw route ${a#--force route delete }" ;;
      *) spec="ufw ${a#--force delete }" ;;
    esac
    for f in "$STATE/ufw" "$STATE/ufw6"; do
      awk -v s="$spec" '{ r = $0; sub(/ comment .*$/, "", r); if (r != s) print }' "$f" > "$f.new"; mv "$f.new" "$f"
    done ;;
  "ufw reload")  # like ufw: DOCKER-USER is flushed and restored from the after rules
    mut; [ -n "${FAKE_RELOAD_BROKEN:-}" ] && exit 0
    { grep -E '^-A DOCKER-USER ' "$AFTER_RULES" || true; } > "$STATE/du-iptables"
    { grep -E '^-A DOCKER-USER ' "$AFTER6_RULES" || true; } > "$STATE/du-ip6tables" ;;
  "ufw prepend")  # like real ufw, a route rule is prepended with "route prepend"
    mut; [[ $a != "prepend route "* ]] || { echo "ERROR: Invalid syntax" >&2; exit 1; }
    add_rule top "${a#prepend }" ;;
  "ufw route") mut; [ "$2" = prepend ] || exit 98; add_rule top "route ${a#route prepend }" ;;
  "ufw "*) mut; add_rule bottom "$a" ;;
  "snap list") [ -e "$STATE/${2:-lxd}-snap" ] ;;
  "snap remove") mut; rm -f "$STATE/${*: -1}-snap" ;;
  "systemctl list-units") [ ! -e "$STATE/garm" ] || echo "shipyard-ci-lab-c0-garm.service loaded active" ;;
  "systemctl stop") mut; rm -f "$STATE/garm" ;;
  "systemctl is-enabled") u=${*: -1}; if [ -e "$STATE/enabled-$u" ]; then echo enabled; else echo disabled; exit 1; fi ;;
  "systemctl is-active") u=${*: -1}; if [ -e "$STATE/active-$u" ]; then echo active; else echo inactive; exit 3; fi ;;
  "systemctl start") mut; touch "$STATE/active-$2" ;;
  "systemctl enable") mut; [ -z "${FAKE_ENABLE_FAIL:-}" ] || exit 1; touch "$STATE/enabled-$2" ;;
  "systemctl disable") mut; shift; for u in "$@"; do rm -f "$STATE/enabled-$u"; done ;;
  "systemctl is-failed") [ -e "$STATE/failed-${*: -1}" ] ;;
  "systemctl reset-failed") mut; u=${*: -1}
    [ -e "$STATE/failed-$u" ] || { echo "Failed to reset failed state of unit $u: Unit $u not loaded." >&2; exit 1; } ;;
  "systemctl daemon-reload") mut ;;
  "iptables -w"|"ip6tables -w") case "$a" in
      *" -S DOCKER-USER") echo "-N DOCKER-USER"
        if [ "$n" = iptables ] && [ -e "$STATE/chain" ]; then echo "-A DOCKER-USER -i ci-lab0 -j SCILAB-FWD"; fi
        cat "$STATE/du-$n" ;;
      *" DOCKER-USER "*" ci-lab0 "*) case "$a" in *" -C "*) [ -e "$STATE/chain" ] ;; *) mut ;; esac ;;
      *" -C DOCKER-USER "*) grep -qFx -- "-A DOCKER-USER ${a#* -C DOCKER-USER }" "$STATE/du-$n" ;;
      *" -D DOCKER-USER "*)
        mut; grep -vFx -- "-A DOCKER-USER ${a#* -D DOCKER-USER }" "$STATE/du-$n" > "$STATE/du.new" || true
        mv "$STATE/du.new" "$STATE/du-$n" ;;
      *" -S "*)  # a live chain in rule order: input or route rules, IPv6-only ones first in ip6tables
        c=${a##* }; echo "-N $c"
        if [[ $c == *forward ]]; then kind='^ufw route '; else kind='^ufw (allow|deny) '; fi
        if [ "$n" = ip6tables ]; then src=("$STATE/ufw6" "$STATE/ufw"); else src=("$STATE/ufw"); fi
        cat "${src[@]}" | { grep -E "$kind" || true; } | awk -v c="$c" '{
          if (match($0, / in on ci-[a-z]+0 /)) print "-A " c " -i " substr($0, RSTART + 7, RLENGTH - 8) " -j X"
          else print "-A " c " -j HOST" }' ;;
      *" -n -L "*|*" -C "*) [ -e "$STATE/chain" ] ;;
      *" -X "*) mut; rm -f "$STATE/chain" ;;
      *) mut ;;
    esac ;;
  "nft list") [ -e "$STATE/nft-$4" ] ;;  # nft list|delete table <family> <name>
  "nft delete") mut; rm -f "$STATE/nft-$4" ;;
  "usermod -aG") mut; echo "$(cat "$STATE/groups") incus-admin" > "$STATE/groups" ;;
  "gpasswd -d") mut; awk -v g="$3" '{o = ""; for (i = 1; i <= NF; i++) if ($i != g) o = o (o == "" ? "" : " ") $i; print o}' "$STATE/groups" > "$STATE/groups.new"; mv "$STATE/groups.new" "$STATE/groups" ;;
  "docker "*|"modprobe "*) mut ;;
  "incus storage")
    case "$2" in
      show) [ -e "$STATE/pool-$3" ] ;; list) echo "ci,zfs" ;; get) echo /var/lib/incus/disks/ci.img ;;
      create) mut; touch "$STATE/pool-$3" ;;
      delete) mut; [ "$3" != shipyard-ci-lab ] || lab_unused pool; rm -f "$STATE/pool-$3" ;;
    esac ;;
  "incus network")
    case "$2" in
      show) [ -e "$STATE/net-$3" ] ;; list) echo "ci-build0,managed" ;;
      get) [ -e "$STATE/net-$3" ] && cat "$STATE/netaddr-$3" ;;
      create) mut; touch "$STATE/net-$3"
        for arg in "$@"; do case $arg in ipv4.address=*) echo "${arg#*=}" > "$STATE/netaddr-$3" ;; esac; done ;;
      delete) mut; [ -z "${FAKE_NET_DELETE_FAIL:-}" ] || exit 1
        [ "$3" != ci-lab0 ] || [ ! -e "$STATE/lab-profile-worker" ] || { echo "Error: network in use" >&2; exit 1; }
        rm -f "$STATE/net-$3" ;;
    esac ;;
  "incus list") [ -z "${FAKE_INCUS_LIST_FAIL:-}" ] || exit 1; cat "$STATE/lab-instances" ;;
  "incus project") case "$2" in  # the lab's project, as on the box
      show) [ -e "$STATE/lab-project" ] ;;
      delete) mut; lab_unused project; rm -f "$STATE/lab-project" ;;
    esac ;;
  "incus image") case "$2" in
      list) cat "$STATE/lab-images" ;;
      delete) mut; grep -vFx -- "${*: -1}" "$STATE/lab-images" > "$STATE/img.new" || true; mv "$STATE/img.new" "$STATE/lab-images" ;;
    esac ;;
  "incus profile") case "$2" in
      list) echo default; for p in "$STATE"/lab-profile-*; do [ ! -e "$p" ] || echo "${p##*/lab-profile-}"; done ;;
      delete) mut; rm -f "$STATE/lab-profile-${*: -1}" ;;
    esac ;;
  "incus info") if [ $# -eq 1 ]; then [ -z "${FAKE_INCUS_DOWN:-}" ]; else false; fi ;;
  "incus query") case "$2" in
      /1.0/networks/*) cat "$STATE/used-${2##*/}" 2>/dev/null || echo '{"used_by":[]}' ;;
      *) echo '{}' ;;
    esac ;;
  *) echo "unexpected fake call: $n $a" >&2; exit 99 ;;
esac
SH
chmod +x "$T/bin/fake"
for c in id df ip lxc ufw snap systemctl iptables ip6tables nft usermod gpasswd docker modprobe incus; do ln -s fake "$T/bin/$c"; done

reset() {
  rm -rf "$STATE"; mkdir -p "$STATE"; : > "$CALLS"; : > "$MUT"; : > "$ARC_PARAM"; rm -f "$ARC_CONF"
  touch "$STATE/lxd-snap" "$STATE/garm" "$STATE/chain" "$STATE/nft-scilab_input" "$STATE/nft-scilab_l2" "$STATE/nft-scilab_nat"
  # the lab's Incus project as on the box: an image and the worker profile on its pool and ci-lab0
  touch "$STATE/lab-project" "$STATE/lab-profile-worker" "$STATE/net-ci-lab0" "$STATE/pool-shipyard-ci-lab"
  echo d5e8b769a468dbbce93695ac53d483bb786b1676ed92aead72aacca391a75600 > "$STATE/lab-images"; : > "$STATE/lab-instances"
  touch "$STATE/active-incus.socket" "$STATE/active-incus-lxcfs.service"  # as on the box: startup is inactive
  echo "sysmgr sudo docker lxd adm" > "$STATE/groups"
  printf 'default via 203.0.113.1 dev enp0s31f6\n203.0.113.0/24 dev enp0s31f6\n198.18.247.0/24 dev ci-lab0\n' > "$STATE/routes"
  echo "2: enp0s31f6    inet 203.0.113.10/24 brd 203.0.113.255 scope global enp0s31f6" > "$STATE/addrs"
  : > "$STATE/routes-other"
  echo "IPV6=yes" > "$UFW_DEFAULTS"
  : > "$STATE/lxd-instances"; : > "$STATE/lxd-pools"; echo "ufw allow 22/tcp" > "$STATE/ufw"; : > "$STATE/ufw6"
  : > "$STATE/du-iptables"; : > "$STATE/du-ip6tables"
  printf '# stock\n*filter\nCOMMIT\n' > "$AFTER_RULES"; cp "$AFTER_RULES" "$AFTER6_RULES"
  unset FAKE_UID FAKE_DF_KB FAKE_UFW FAKE_RELOAD_BROKEN FAKE_NET_DELETE_FAIL FAKE_INCUS_DOWN FAKE_LXC_STORAGE_FAIL FAKE_ENABLE_FAIL FAKE_INCUS_LIST_FAIL FAKE_LXC_LIST_FAIL
}
fail() { echo "ci-box-host test: $*" >&2; exit 1; }
host() { bash "$ROOT/scripts/ci-box-host.sh" "$@" > "$T/out" 2>&1; }
count() { cat "$STATE/ufw" "$STATE/ufw6" | grep -c -- "$1" || true; }

# apply: teardown, pool, bridges, tagged rules
reset
host apply || { cat "$T/out"; fail "apply failed"; }
[ ! -e "$STATE/lxd-snap" ] && [ ! -e "$STATE/garm" ] && [ ! -e "$STATE/chain" ] && ! compgen -G "$STATE/nft-*" >/dev/null || fail "lab not torn down"
[ ! -e "$STATE/lab-project" ] && [ ! -e "$STATE/net-ci-lab0" ] && [ ! -e "$STATE/pool-shipyard-ci-lab" ] || fail "lab's Incus objects left"
grep -Fx 'docker image prune -af' "$CALLS" >/dev/null || fail "no docker prune"
grep -Fx 'incus storage create ci zfs size=160GiB' "$CALLS" >/dev/null || fail "no pool"
grep -Fx 'incus network create ci-build0 ipv4.address=192.0.2.1/24 ipv4.nat=true ipv6.address=none' "$CALLS" >/dev/null || fail "no build bridge"
grep -Fx 'incus network create ci-fresh0 ipv4.address=198.51.100.1/24 ipv4.nat=true ipv6.address=none' "$CALLS" >/dev/null || fail "no fresh bridge"
grep -Fx 'options zfs zfs_arc_max=2147483648' "$ARC_CONF" >/dev/null || fail "no ARC conf"
[ "$(cat "$ARC_PARAM")" = 2147483648 ] || fail "ARC not set live"
grep -Fx "ufw allow in on ci-build0 to 192.0.2.1 port 53 proto tcp comment 'shipyard-ci'" "$STATE/ufw" >/dev/null || fail "no dns rule"
grep -Fx "ufw deny in on ci-fresh0 comment 'shipyard-ci'" "$STATE/ufw" >/dev/null || fail "no input deny"
grep -Fx "ufw route deny in on ci-build0 comment 'shipyard-ci'" "$STATE/ufw6" >/dev/null || fail "no ipv6 drop"
grep -Fx 'ufw route prepend deny in on ci-build0 from ::/0 to ::/0 comment shipyard-ci' "$CALLS" >/dev/null || fail "ipv6 drop not IPv6-only"
grep -Fx "ufw route deny in on ci-build0 to 169.254.0.0/16 comment 'shipyard-ci'" "$STATE/ufw" >/dev/null || fail "no link-local deny"
grep -Fx "ufw route allow in on ci-fresh0 out on enp0s31f6 from 198.51.100.0/24 comment 'shipyard-ci'" "$STATE/ufw" >/dev/null || fail "no uplink allow"
[ "$(count shipyard-ci)" = 28 ] || fail "expected 28 tagged rules, got $(count shipyard-ci)"
BROKER_ALLOW="ufw allow in on ci-fresh0 to 198.51.100.1 port 8787 proto tcp comment 'shipyard-ci'"
FRESH_CACHE_ALLOW="ufw allow in on ci-fresh0 to 198.51.100.1 port 8888 proto tcp comment 'shipyard-ci'"
CACHE_DOCKER_ALLOW="ufw allow in on ci-build0 to 192.0.2.1 port 5000 proto tcp comment 'shipyard-ci'"
CACHE_HTTP_ALLOW="ufw allow in on ci-build0 to 192.0.2.1 port 8888 proto tcp comment 'shipyard-ci'"
[ "$(count "port 8787")" = 1 ] || fail "expected one broker allow"
[ "$(count "port 5000")" = 1 ] && [ "$(count "port 8888")" = 2 ] || fail "expected one docker cache allow and two HTTP cache allows"
# The fresh bridge's whole rule set: the cache's HTTP port on its own gateway is the only addition to the
# broker, DHCP and DNS allows, so ci-fresh0 still cannot reach port 5000, 192.0.2.1, the rest of
# 192.0.2.0/24 or the LAN.
FRESH_RULES=$(cat <<EOF
$FRESH_CACHE_ALLOW
$BROKER_ALLOW
ufw allow in on ci-fresh0 to 198.51.100.1 port 67 proto udp comment 'shipyard-ci'
ufw allow in on ci-fresh0 to 255.255.255.255 port 67 proto udp comment 'shipyard-ci'
ufw allow in on ci-fresh0 to 198.51.100.1 port 53 proto udp comment 'shipyard-ci'
ufw allow in on ci-fresh0 to 198.51.100.1 port 53 proto tcp comment 'shipyard-ci'
ufw deny in on ci-fresh0 comment 'shipyard-ci'
ufw route deny in on ci-fresh0 to $A10/8 comment 'shipyard-ci'
ufw route deny in on ci-fresh0 to $A172/12 comment 'shipyard-ci'
ufw route deny in on ci-fresh0 to $A192/16 comment 'shipyard-ci'
ufw route deny in on ci-fresh0 to $A100/10 comment 'shipyard-ci'
ufw route deny in on ci-fresh0 to 169.254.0.0/16 comment 'shipyard-ci'
ufw route allow in on ci-fresh0 out on enp0s31f6 from 198.51.100.0/24 comment 'shipyard-ci'
ufw route deny in on ci-fresh0 comment 'shipyard-ci'
EOF
)
[ "$(cat "$STATE/ufw" "$STATE/ufw6" | grep -F ' on ci-fresh0 ')" = "$FRESH_RULES" ] || fail "ci-fresh0 rules are not exactly the expected ones in order"
[ "$(grep -F ' on ci-build0 ' "$STATE/ufw" | sed -n 1p)" = "$CACHE_DOCKER_ALLOW" ] || fail "docker cache allow is not first among the ci-build0 rules"
[ "$(grep -F ' on ci-build0 ' "$STATE/ufw" | sed -n 2p)" = "$CACHE_HTTP_ALLOW" ] || fail "http cache allow is not second among the ci-build0 rules"
[ "$(count "ci-build0 to 192.0.2.1 port 8787")" = 0 ] || fail "build bridge got a broker allow"
[ "$(count "ci-fresh0 to 198.51.100.1 port 5000")" = 0 ] && [ "$(count "ci-fresh0 to 192.0.2.")" = 0 ] || fail "fresh bridge got a docker cache or build-bridge allow"
grep -Fx 'usermod -aG incus-admin sysmgr' "$CALLS" >/dev/null || fail "no group add"
grep -Fx 'iptables -w -D DOCKER-USER -i ci-lab0 -j SCILAB-FWD' "$MUT" >/dev/null || fail "lab DOCKER-USER hook left"
for u in incus.socket incus-startup.service incus-lxcfs.service; do
  [ -e "$STATE/enabled-$u" ] && [ -e "$STATE/active-$u" ] || fail "$u not enabled and running"
done
grep -Fx 'systemctl start incus-startup.service' "$MUT" >/dev/null || fail "incus-startup not started"
if grep -Fx 'systemctl start incus.socket' "$MUT"; then fail "started a running unit"; fi
grep -Fx -- '-A DOCKER-USER -i ci-build0 ! -o enp0s31f6 -j DROP' "$AFTER_RULES" >/dev/null || fail "no DOCKER-USER drop"
grep -Fx -- '-A DOCKER-USER ! -i enp0s31f6 -o ci-fresh0 -j DROP' "$AFTER6_RULES" >/dev/null || fail "no IPv6 DOCKER-USER drop"
[ "$(wc -l < "$STATE/du-iptables")" -eq 4 ] && [ "$(wc -l < "$STATE/du-ip6tables")" -eq 4 ] || fail "DOCKER-USER drops not live"

# a second apply changes nothing
cat "$STATE/ufw" "$STATE/ufw6" "$AFTER_RULES" "$AFTER6_RULES" > "$T/ufw.before"; : > "$MUT"
host apply || { cat "$T/out"; fail "second apply failed"; }
cat "$STATE/ufw" "$STATE/ufw6" "$AFTER_RULES" "$AFTER6_RULES" | cmp -s - "$T/ufw.before" || fail "second apply changed the rules"
if grep -E '^(snap|systemctl|iptables|nft|ip|usermod|incus|ufw reload)' "$MUT"; then fail "second apply mutated"; fi

# upgrade of a host with the previous 27 rules (no fresh cache allow): apply adds only that allow, on top
grep -vFx "$FRESH_CACHE_ALLOW" "$STATE/ufw" > "$T/ufw.old"; mv "$T/ufw.old" "$STATE/ufw"
[ "$(count shipyard-ci)" = 27 ] || fail "could not build the 27-rule state"
cat "$STATE/ufw" "$STATE/ufw6" > "$T/ufw.old27"
host apply || { cat "$T/out"; fail "upgrade from 27 rules failed"; }
[ "$(cat "$STATE/ufw" "$STATE/ufw6")" = "$({ echo "$FRESH_CACHE_ALLOW"; cat "$T/ufw.old27"; })" ] || fail "upgrade did not add exactly the fresh cache allow on top"

# upgrade of a host with previous 24 rules (no broker/cache allows): apply adds all four allows, in order; again adds nothing
grep -vFx "$FRESH_CACHE_ALLOW" "$STATE/ufw" | grep -vFx "$BROKER_ALLOW" | grep -vFx "$CACHE_DOCKER_ALLOW" | grep -vFx "$CACHE_HTTP_ALLOW" > "$T/ufw.old"; mv "$T/ufw.old" "$STATE/ufw"
[ "$(count shipyard-ci)" = 24 ] || fail "could not build the 24-rule state"
cat "$STATE/ufw" "$STATE/ufw6" > "$T/ufw.old24"
host apply || { cat "$T/out"; fail "upgrade apply failed"; }
[ "$(count shipyard-ci)" = 28 ] || fail "upgrade did not add the four allows"
[ "$(cat "$STATE/ufw" "$STATE/ufw6")" = "$({ echo "$FRESH_CACHE_ALLOW"; echo "$BROKER_ALLOW"; echo "$CACHE_DOCKER_ALLOW"; echo "$CACHE_HTTP_ALLOW"; cat "$T/ufw.old24"; })" ] || fail "upgrade did not put the broker and cache allows on top"
cat "$STATE/ufw" "$STATE/ufw6" > "$T/ufw.up"; host apply || fail "re-apply after upgrade failed"
cat "$STATE/ufw" "$STATE/ufw6" | cmp -s - "$T/ufw.up" || fail "re-apply after upgrade changed the rules"

# rollback removes only tagged rules and our own DOCKER-USER drops
echo "-A DOCKER-USER -i docker0 -o eth9 -j ACCEPT" >> "$STATE/du-iptables"
host rollback || { cat "$T/out"; fail "rollback failed"; }
[ "$(cat "$STATE/du-iptables")" = "-A DOCKER-USER -i docker0 -o eth9 -j ACCEPT" ] || fail "rollback left our drops or removed a foreign rule"
[ "$(cat "$STATE/ufw" "$STATE/ufw6")" = "ufw allow 22/tcp" ] || fail "rollback left or removed the wrong rules"
[ "$(count "port 8787")" = 0 ] && [ "$(count "port 8888")" = 0 ] || fail "rollback left the broker or cache allows"
[ ! -e "$STATE/pool-ci" ] && [ ! -e "$STATE/net-ci-build0" ] && [ ! -e "$ARC_CONF" ] || fail "rollback left objects"
[ "$(cat "$AFTER_RULES" "$AFTER6_RULES")" = "$(printf '# stock\n*filter\nCOMMIT\n# stock\n*filter\nCOMMIT')" ] || fail "rollback left the after rules changed"
[ ! -s "$STATE/du-ip6tables" ] || fail "rollback left IPv6 DOCKER-USER drops"
if ls "$STATE"/enabled-* >/dev/null 2>&1; then fail "rollback left the Incus units enabled"; fi
! grep -qw incus-admin "$STATE/groups" || fail "rollback left incus-admin"
host status || fail "status failed"
grep -Fx 'incus-startup.service disabled active' "$T/out" >/dev/null || { cat "$T/out"; fail "status does not report the Incus units"; }

# a rule on a bridge that is not ours fails apply, naming the bridge
reset; echo "ufw allow in on ci-fresh0 comment 'old'" >> "$STATE/ufw"
host apply && fail "apply accepted a foreign rule on ci-fresh0"
grep -F 'ufw rules on ci-fresh0 are not exactly the expected ones' "$T/out" >/dev/null || { cat "$T/out"; fail "no foreign-rule message"; }

# a foreign ci-fresh0 rule between the tagged ones still fails the order check on an upgrade
reset; host apply || { cat "$T/out"; fail "apply failed"; }
grep -vFx "$BROKER_ALLOW" "$STATE/ufw" | awk "{print} NR==3 {print \"ufw allow in on ci-fresh0 comment 'old'\"}" > "$T/ufw.mixed"; mv "$T/ufw.mixed" "$STATE/ufw"
host apply && fail "upgrade accepted a foreign rule between the ci-fresh0 rules"
grep -F 'ufw rules on ci-fresh0 are not exactly the expected ones' "$T/out" >/dev/null || { cat "$T/out"; fail "no order message on upgrade"; }

# the bridge rules lead every chain, ahead of the host's own SSH allow; one that later lands above them fails a re-run
reset; host apply || { cat "$T/out"; fail "apply failed"; }
[ "$(sed -n '$p' "$STATE/ufw")" = "ufw allow 22/tcp" ] || fail "a host rule is evaluated before the bridge rules"
{ echo "ufw allow 22/tcp"; grep -vFx "ufw allow 22/tcp" "$STATE/ufw"; } > "$T/ufw.moved"
mv "$T/ufw.moved" "$STATE/ufw"
host apply && fail "apply accepted a host rule ahead of the bridge rules"
grep -F 'a host rule in ufw-user-input comes before the bridge rules' "$T/out" >/dev/null || { cat "$T/out"; fail "no chain-order message"; }

# the block starts on its own line even when the after rules lack a final newline
reset; printf '# stock\n*filter\nCOMMIT' > "$AFTER_RULES"
host apply || { cat "$T/out"; fail "apply failed without a final newline"; }
grep -Fx 'COMMIT' "$AFTER_RULES" >/dev/null && grep -Fx '# BEGIN shipyard-ci' "$AFTER_RULES" >/dev/null || fail "block joined the last line"

# drops that a reload did not make live fail apply
reset; export FAKE_RELOAD_BROKEN=1
host apply && fail "apply accepted DOCKER-USER drops that are not live"
grep -F 'iptables DOCKER-USER does not drop ci-build0 traffic that skips the uplink' "$T/out" >/dev/null || { cat "$T/out"; fail "no live-drop message"; }

# rollback refuses while a guest uses a bridge, keeping its firewall
reset; host apply || { cat "$T/out"; fail "apply failed"; }
echo '{"used_by":["/1.0/instances/ci-build-01"]}' > "$STATE/used-ci-build0"; : > "$MUT"
host rollback && fail "rollback accepted a bridge in use"
grep -F 'ci-build0 is still used by /1.0/instances/ci-build-01' "$T/out" >/dev/null || { cat "$T/out"; fail "no in-use message"; }
[ ! -s "$MUT" ] || { cat "$MUT"; fail "rollback changed the host with a bridge in use"; }
# an unreachable Incus, or a port still on a bridge, stops rollback before any change
rm -f "$STATE/used-ci-build0"; : > "$MUT"; export FAKE_INCUS_DOWN=1
host rollback && fail "rollback accepted an unreachable Incus"
grep -F 'the Incus daemon is not reachable' "$T/out" >/dev/null || { cat "$T/out"; fail "no unreachable-Incus message"; }
unset FAKE_INCUS_DOWN
echo "7: tap1a2b: <BROADCAST,MULTICAST,UP> mtu 1500 master ci-fresh0 state UP" > "$STATE/ports-ci-fresh0"
host rollback && fail "rollback accepted a bridge with ports"
grep -F 'ci-fresh0 still has ports attached: 7: tap1a2b' "$T/out" >/dev/null || { cat "$T/out"; fail "no bridge-port message"; }
rm -f "$STATE/ports-ci-fresh0"
[ ! -s "$MUT" ] && [ "$(count shipyard-ci)" = 28 ] || { cat "$MUT"; fail "rollback changed the host while it could not prove the bridges unused"; }
# a bridge that fails to delete stops rollback before the firewall goes
export FAKE_NET_DELETE_FAIL=1
host rollback && fail "rollback continued past a failed bridge delete"
[ "$(count shipyard-ci)" = 28 ] || fail "rollback removed the firewall before the bridges"

# preflight refusals name the cause and change nothing
refuse() {  # cause-text, then setup in the caller
  if host apply; then fail "apply accepted: $1"; fi
  grep -F -- "$1" "$T/out" >/dev/null || { cat "$T/out"; fail "message missing: $1"; }
  [ ! -s "$MUT" ] || { cat "$MUT"; fail "mutated before refusing: $1"; }
}
reset; export FAKE_UFW=inactive; refuse "ufw is not active"
reset; export FAKE_UID=1000; refuse "not root"
reset; echo "192.0.2.0/24 via 203.0.113.50 dev tun0" >> "$STATE/routes"; refuse "overlaps 192.0.2.0/24"
reset; echo "192.0.0.0/18 via 203.0.113.50 dev tun0" >> "$STATE/routes"; refuse "198.51.100.0/24: 192.0.0.0/18 via"
reset; echo "3: wg0    inet 198.51.100.7/24 scope global wg0" >> "$STATE/addrs"; refuse "inet 198.51.100.7/24"
reset; echo "IPV6=no" > "$UFW_DEFAULTS"; refuse "ufw IPv6 support is off"
reset; echo "192.0.2.0/24 via 203.0.113.50 dev eth0 table 52" > "$STATE/routes-other"; refuse "dev eth0 table 52"
reset; CI_FRESH_NET=$CI_BUILD_NET refuse "must differ"
reset; touch "$STATE/net-ci-build0"; echo "192.0.3.1/24" > "$STATE/netaddr-ci-build0"; refuse "ci-build0 already exists with"
reset; touch "$STATE/net-ci-fresh0"; echo "198.51.100.1/25" > "$STATE/netaddr-ci-fresh0"; refuse "ci-fresh0 already exists with"
reset; export FAKE_DF_KB=20000000; refuse "less than 25 GiB"
reset; echo "build-01" > "$STATE/lxd-instances"; refuse "LXD instances exist"
reset; export FAKE_LXC_LIST_FAIL=1; refuse "cannot list LXD instances"
# a foreign rule that merely contains an allowed one
reset; echo "-A DOCKER-USER -i ci-lab0 -j SCILAB-FWDX" >> "$STATE/du-iptables"; refuse "iptables DOCKER-USER has rules that ufw would flush"
reset; echo "native-builder" > "$STATE/lab-instances"; refuse "the lab's Incus project still has instances: native-builder"
reset; export FAKE_INCUS_LIST_FAIL=1; refuse "cannot list the lab's Incus instances"
reset; echo "default,dir,,CREATED" > "$STATE/lxd-pools"; refuse "LXD storage pools exist, and the purge would destroy their volumes: default"
reset; export FAKE_INCUS_DOWN=1; refuse "the Incus daemon is not reachable"
reset; export FAKE_LXC_STORAGE_FAIL=1; refuse "cannot list LXD storage pools"

# a unit enabled earlier but not running is still started
reset; touch "$STATE/enabled-incus.socket" "$STATE/enabled-incus-startup.service" "$STATE/enabled-incus-lxcfs.service"
host apply || { cat "$T/out"; fail "apply failed with the units enabled"; }
grep -Fx 'systemctl start incus-startup.service' "$MUT" >/dev/null || fail "an enabled, inactive incus-startup was left stopped"

# a unit that fails to enable stops apply before the irreversible lab teardown and Docker prune
reset; export FAKE_ENABLE_FAIL=1
host apply && fail "apply continued past a failed unit enable"
if grep -E '^(snap remove|docker )' "$MUT"; then fail "apply purged or pruned before enabling Incus"; fi
reset; echo '-A DOCKER-USER -s 203.0.113.77 -j DROP' > "$STATE/du-ip6tables"; refuse "ip6tables DOCKER-USER has rules that ufw would flush"
[ -e "$STATE/lxd-snap" ] || fail "snap removed despite a live instance"

for var in CI_BUILD_NET CI_FRESH_NET; do
  if env -u "$var" bash "$ROOT/scripts/ci-box-host.sh" preflight > "$T/out" 2>&1; then fail "ran without $var"; fi
  grep -q "$var is required" "$T/out" || fail "no diagnostic naming $var"
done
for var in CI_BUILD_NET CI_FRESH_NET; do
  if env "$var=192.0.256" bash "$ROOT/scripts/ci-box-host.sh" preflight > "$T/out" 2>&1; then fail "ran with a bad $var"; fi
  grep -q "$var must be three dotted octets" "$T/out" || fail "no octet diagnostic naming $var"
done
# status and rollback address the bridges by name, so they need neither prefix
for cmd in status rollback; do
  env -u CI_BUILD_NET -u CI_FRESH_NET bash "$ROOT/scripts/ci-box-host.sh" $cmd > "$T/out" 2>&1 || true
  if grep -q 'CI_BUILD_NET\|CI_FRESH_NET' "$T/out"; then cat "$T/out"; fail "$cmd asked for a network prefix"; fi
done
echo "ci-box-host: apply, idempotence, rollback and preflight refusals passed"

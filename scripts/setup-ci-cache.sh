#!/usr/bin/env bash
# Provision the isolated, read-only pull-through artifact and Docker registry cache container
# (`ci-cache`) on Box 01's `ci-build0` bridge (its gateway, ports 5000 and 8888), with a read-only npm
# registry cache published to fresh containers on `ci-fresh0` at its gateway, port 8888.
# Run as sysmgr after `ci-box-host.sh apply` opens TCP 5000 and 8888 on `ci-build0` and TCP 8888 on `ci-fresh0`.
set -euo pipefail

base_image=${1:-afa7339f0b6fd83819cba8bf95d0a17911c0ac4ce3eac126fbe7c71981e5cd63}
die() { echo "setup-ci-cache: $*" >&2; exit 1; }
[ "$(incus remote get-default)" = local ] && [ "$(incus project get-current)" = default ] ||
  die "select the local Incus remote and default project"
# The cache publishes on the existing bridges' own addresses; read them before anything is deleted or created.
octet='(0|[1-9][0-9]?|1[0-9][0-9]|2[0-4][0-9]|25[0-5])'
bridge_gw() {
  local addr
  addr=$(incus network get "$1" ipv4.address < /dev/null 2> /dev/null) || addr=
  [[ $addr =~ ^$octet\.$octet\.$octet\.$octet/[0-9]{1,2}$ ]] || die "$1 has no usable IPv4 address"
  echo "${addr%/*}"
}
BUILD_GW=$(bridge_gw ci-build0)
FRESH_GW=$(bridge_gw ci-fresh0)

if incus info ci-cache >/dev/null 2>&1; then
  incus delete --force ci-cache < /dev/null
fi

incus init "$base_image" ci-cache --no-profiles -s ci \
  -c boot.autostart=true \
  -c limits.cpu=2 \
  -c limits.memory=1GiB \
  -c security.idmap.isolated=true \
  -c security.nesting=false < /dev/null
incus config device set ci-cache root size=24GiB < /dev/null
incus config device add ci-cache eth0 nic network=ci-build0 \
  security.mac_filtering=true security.ipv4_filtering=true security.port_isolation=true < /dev/null
incus config device add ci-cache cache-http proxy bind=host \
  listen=tcp:$BUILD_GW:8888 connect=tcp:127.0.0.1:8888 < /dev/null
incus config device add ci-cache cache-docker proxy bind=host \
  listen=tcp:$BUILD_GW:5000 connect=tcp:127.0.0.1:5000 < /dev/null
# Its own nginx server: the npm registry only, GET/HEAD only except npm audit's POSTs. Its listener reads the PROXY header, so the
# access log records the fresh guest's address instead of the proxy device's 127.0.0.1.
incus config device add ci-cache cache-fresh proxy bind=host \
  listen=tcp:$FRESH_GW:8888 connect=tcp:127.0.0.1:8889 proxy_protocol=true < /dev/null

incus start ci-cache < /dev/null
for _ in $(seq 1 30); do
  if incus exec ci-cache -- getent hosts archive.ubuntu.com >/dev/null 2>&1 < /dev/null; then break; fi
  sleep 1
done

incus exec ci-cache --env BUILD_GW="$BUILD_GW" -- bash -se <<'INNER'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq nginx docker-registry ca-certificates curl

cat > /etc/docker/registry/config.yml <<'YAML'
version: 0.1
log:
  fields:
    service: registry
storage:
  cache:
    blobdescriptor: inmemory
  filesystem:
    rootdirectory: /var/lib/docker-registry
  delete:
    enabled: false
http:
  addr: 127.0.0.1:5000
  headers:
    X-Content-Type-Options: [nosniff]
proxy:
  remoteurl: https://registry-1.docker.io
  ttl: 168h
YAML

mkdir -p /var/lib/docker-registry /var/cache/nginx/ci
chown -R docker-registry:docker-registry /var/lib/docker-registry
chown -R www-data:www-data /var/cache/nginx/ci

cat > /etc/nginx/conf.d/ci-cache-zone.conf <<'NGINX'
proxy_cache_path /var/cache/nginx/ci levels=1:2 keys_zone=ci_cache:64m max_size=12g inactive=14d use_temp_path=off;
# guest: the fresh container's address; "-" on ci-build0, whose clients all arrive from 127.0.0.1
log_format ci_cache '$time_iso8601 port=$server_port guest=$proxy_protocol_addr "$request" $status '
                    'cache=$upstream_cache_status bytes=$body_bytes_sent';
NGINX

cat > /etc/nginx/sites-available/ci-cache <<'NGINX'
server {
    listen 127.0.0.1:8888;
    server_name _;
    access_log /var/log/nginx/access.log ci_cache;

    resolver @BUILD_GW@ ipv6=off valid=300s;
    resolver_timeout 5s;

    proxy_http_version 1.1;
    proxy_ssl_server_name on;
    proxy_ssl_verify on;
    proxy_ssl_trusted_certificate /etc/ssl/certs/ca-certificates.crt;
    proxy_ssl_verify_depth 4;
    proxy_cache ci_cache;
    proxy_cache_key "$scheme$request_method$uri";
    proxy_cache_lock on;
    proxy_cache_lock_timeout 60s;
    proxy_cache_use_stale error timeout updating http_500 http_502 http_503 http_504;
    proxy_ignore_headers Set-Cookie Cache-Control Expires Vary;
    proxy_hide_header Set-Cookie;
    proxy_connect_timeout 15s;
    proxy_read_timeout 120s;
    add_header X-Shipyard-Cache $upstream_cache_status always;

    location / {
        return 404;
    }

    location = /healthz {
        limit_except GET HEAD { deny all; }
        default_type text/plain;
        return 200 "ok\n";
    }

    location /maven-central/ {
        limit_except GET HEAD { deny all; }
        proxy_set_header Host repo.maven.apache.org;
        proxy_pass https://repo.maven.apache.org/maven2/;
        proxy_cache_valid 200 30d;
        proxy_cache_valid 404 1m;
    }

    location /gradle-plugins/ {
        limit_except GET HEAD { deny all; }
        proxy_set_header Host plugins.gradle.org;
        proxy_pass https://plugins.gradle.org/m2/;
        proxy_cache_valid 200 30d;
        proxy_cache_valid 404 1m;
        proxy_intercept_errors on;
        error_page 301 302 307 308 = @gradle_redirect;
    }

    location /gradle-dists/ {
        limit_except GET HEAD { deny all; }
        proxy_set_header Host services.gradle.org;
        proxy_pass https://services.gradle.org/distributions/;
        proxy_cache_valid 200 30d;
        proxy_cache_valid 404 1m;
        proxy_intercept_errors on;
        error_page 301 302 307 308 = @gradle_redirect;
    }

    location @gradle_redirect {
        internal;
        set $redir $upstream_http_location;
        if ($redir !~* "^https://(plugins-artifacts\.gradle\.org|downloads\.gradle\.org|repo\.maven\.apache\.org|repo1\.maven\.org)/") {
            return 502;
        }
        proxy_cache ci_cache;
        proxy_cache_key "redir:$request_method:$uri";
        proxy_cache_valid 200 30d;
        proxy_set_header Host $proxy_host;
        proxy_pass $redir;
    }

    location = /grype-db/databases/v6/latest.json {
        limit_except GET HEAD { deny all; }
        proxy_set_header Host grype.anchore.io;
        proxy_pass https://grype.anchore.io/databases/v6/latest.json;
        proxy_cache_valid 200 30m;
    }

    location /grype-db/ {
        limit_except GET HEAD { deny all; }
        proxy_set_header Host grype.anchore.io;
        proxy_pass https://grype.anchore.io/;
        proxy_cache_valid 200 7d;
        proxy_cache_valid 404 1m;
    }

    location /pypi-files/ {
        limit_except GET HEAD { deny all; }
        proxy_set_header Host files.pythonhosted.org;
        proxy_pass https://files.pythonhosted.org/;
        proxy_cache_valid 200 30d;
        proxy_cache_valid 404 1m;
    }
}
# Fresh containers (cache-fresh device, PROXY protocol): only the npm registry, at the root path, because npm
# rewrites tarball URLs to the configured registry's origin and drops any path prefix.
server {
    listen 127.0.0.1:8889 proxy_protocol;
    server_name _;
    access_log /var/log/nginx/access.log ci_cache;

    resolver @BUILD_GW@ ipv6=off valid=300s;
    resolver_timeout 5s;

    proxy_http_version 1.1;
    proxy_ssl_server_name on;
    proxy_ssl_verify on;
    proxy_ssl_trusted_certificate /etc/ssl/certs/ca-certificates.crt;
    proxy_ssl_verify_depth 4;
    proxy_cache ci_cache;
    proxy_cache_lock on;
    proxy_cache_lock_timeout 60s;
    proxy_cache_use_stale error timeout updating http_500 http_502 http_503 http_504;
    proxy_ignore_headers Set-Cookie Cache-Control Expires Vary;
    proxy_hide_header Set-Cookie;
    proxy_connect_timeout 15s;
    proxy_read_timeout 120s;
    proxy_set_header Host registry.npmjs.org;
    # One stored encoding per key: always ask upstream for gzip, and decompress for a client that did not ask
    # for it, so a gzip answer cached for npm is never served raw to a plain client.
    proxy_set_header Accept-Encoding gzip;
    gunzip on;
    add_header X-Shipyard-Cache $upstream_cache_status always;
    # A token-bearing request (npm or corepack with a configured token) passes through and is never stored,
    # so one guest's authenticated answer is never served to another.
    proxy_cache_bypass $http_authorization;
    proxy_no_cache $http_authorization;

    # Under /-/, which the registry reserves for its own endpoints, so it shadows no package name.
    location = /-/healthz {
        limit_except GET HEAD { deny all; }
        default_type text/plain;
        return 200 "ok\n";
    }

    # npm audit's POST endpoints: the only writes this server forwards, never cached.
    location = /-/npm/v1/security/advisories/bulk {
        limit_except GET HEAD POST { deny all; }
        proxy_cache off;
        proxy_pass https://registry.npmjs.org;
    }

    location = /-/npm/v1/security/audits/quick {
        limit_except GET HEAD POST { deny all; }
        proxy_cache off;
        proxy_pass https://registry.npmjs.org;
    }

    # Metadata, keyed with the query string (searches). The registry answers one URL with the abbreviated or
    # the full document by Accept, and Vary is ignored, so Accept is part of the key.
    location / {
        limit_except GET HEAD { deny all; }
        proxy_cache_key "fresh-npm:$request_method:$request_uri:$http_accept";
        proxy_pass https://registry.npmjs.org;
        proxy_cache_valid 200 5m;
    }

    # Tarballs only (/name/-/name-1.0.0.tgz, scoped or not; nginx matches the decoded path): a package named
    # sample.tgz has metadata at /sample.tgz, which must keep the Accept key above.
    location ~ ^/(@[^/]+/)?[^/]+/-/[^/]+\.tgz$ {
        limit_except GET HEAD { deny all; }
        proxy_cache_key "fresh-npm:$request_method:$request_uri";
        proxy_pass https://registry.npmjs.org;
        proxy_cache_valid 200 30d;
    }
}
NGINX
sed -i "s/@BUILD_GW@/$BUILD_GW/" /etc/nginx/sites-available/ci-cache

rm -f /etc/nginx/sites-enabled/default
ln -sf /etc/nginx/sites-available/ci-cache /etc/nginx/sites-enabled/ci-cache
nginx -t
systemctl enable --now docker-registry nginx
systemctl restart docker-registry nginx
INNER

curl -fsS http://$BUILD_GW:8888/healthz >/dev/null
curl -fsS http://$FRESH_GW:8888/-/healthz >/dev/null
curl -fsSI http://$BUILD_GW:5000/v2/ >/dev/null
[ "$(curl -s -o /dev/null -w '%{http_code}' -X PUT http://$BUILD_GW:8888/maven-central/probe)" = 403 ] ||
  die "cache accepted a write request"
for p in /probe /-/healthz /-/npm/v1/security/advisories/bulk /-/npm/v1/security/audits/quick; do
  for m in PUT POST DELETE; do
    case "$m $p" in "POST /-/npm/v1/security/"*) continue ;; esac
    [ "$(curl -s -o /dev/null -w '%{http_code}' -X "$m" "http://$FRESH_GW:8888$p")" = 403 ] ||
      die "the fresh endpoint accepted a $m request to $p"
  done
done
# A gzip client warms one metadata entry with a gzip answer; a client that did not ask for gzip must then get
# that cached entry decoded.
warm=$(curl -fsS -D - -o /dev/null -H 'Accept-Encoding: gzip' http://$FRESH_GW:8888/is-even)
grep -qi '^content-encoding: gzip' <<<"$warm" || die "the fresh endpoint did not answer a gzip client with gzip"
plain=$(curl -fsS -D - -o /dev/null http://$FRESH_GW:8888/is-even)
grep -qi '^x-shipyard-cache: hit' <<<"$plain" || die "the fresh endpoint did not serve the warmed entry from cache"
if grep -qi '^content-encoding:' <<<"$plain"; then
  die "the fresh endpoint served an encoded answer to a client that did not ask for one"
fi
echo "ci-cache ready on $BUILD_GW:5000 (Docker mirror), $BUILD_GW:8888 (read-only artifact cache) and $FRESH_GW:8888 (read-only npm cache)"

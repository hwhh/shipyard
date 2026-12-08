#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
STAGE=$(mktemp -d)
trap 'rm -rf -- "$STAGE"' EXIT
mkdir "$STAGE/test"
VERSION=1.27.3
DIGEST=65efbc80fdc1fa2cd2631cad5b481777a68e8725f34e89f50fc6ac714e379b40
IMAGE=python:3.12-slim-bookworm@sha256:935c3c5b12357a7e10caa9c1e6ca5692344d97cf229832ef584be2cec9fc03df
export GOTOOLCHAIN=local GOOS=linux GOARCH=amd64 CGO_ENABLED=0 GOWORK=off GOFLAGS=
GO=$(command -v go || true)
if [[ -z "$GO" || "$("$GO" env GOVERSION)" != "go$VERSION" ]]; then
  [[ "$(uname -sm)" == 'Linux x86_64' ]] || {
    echo "Go $VERSION is required to cross-compile the worker on this host" >&2
    exit 1
  }
  CACHE=${XDG_CACHE_HOME:-"$HOME/.cache"}/shipyard/go/"$DIGEST"
  mkdir -p "$CACHE"
  ARCHIVE="$CACHE/go.tar.gz"
  verify() { printf '%s  %s\n' "$DIGEST" "$1" | sha256sum -c -; }
  if [[ ! -e "$ARCHIVE" ]]; then
    DOWNLOAD=$(mktemp "$CACHE/download.XXXXXXXX")
    trap 'rm -f -- "$DOWNLOAD"; rm -rf -- "$STAGE"' EXIT
    curl --fail --silent --show-error --location --output "$DOWNLOAD" \
      "https://go.dev/dl/go$VERSION.linux-amd64.tar.gz"
    verify "$DOWNLOAD"
    mv -f -- "$DOWNLOAD" "$ARCHIVE"
  fi
  verify "$ARCHIVE"
  tar -xzf "$ARCHIVE" -C "$STAGE"
  GO="$STAGE/go/bin/go"
fi
(
  cd "$ROOT/cmd/ci-build-worker"
  "$GO" build -mod=readonly -trimpath -o "$STAGE/test/ci-build-worker" .
  "$GO" test -mod=readonly -trimpath -c -o "$STAGE/test/worker.test" .
)
# The CLI subprocesses use only the loopback GitHub HTTP fixtures.
docker run --rm --platform linux/amd64 --network none \
  --volume "$STAGE/test:/shipyard-worker-tests:ro" "$IMAGE" \
  /shipyard-worker-tests/worker.test -test.v

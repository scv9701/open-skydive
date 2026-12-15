#!/usr/bin/env bash
# Install a Swift toolchain on Linux (Ubuntu 24.04 x86_64/aarch64) without docker
# and without download.swift.org: pulls the official `swift:<tag>` image layers
# from Docker Hub via the Registry HTTP API v2 and extracts them into a rootfs.
# Idempotent: re-running with an existing toolchain is a no-op.
#
#   SWIFT_TAG=6.2-noble SWIFT_ROOT=/opt/swiftroot ./scripts/install-swift-linux.sh
#   export PATH=/opt/swiftroot/usr/bin:$PATH
set -euo pipefail

TAG="${SWIFT_TAG:-6.2-noble}"
ROOT="${SWIFT_ROOT:-/opt/swiftroot}"
REPO="library/swift"
REG="https://registry-1.docker.io"
case "$(uname -m)" in
  x86_64) ARCH=amd64 ;;
  aarch64|arm64) ARCH=arm64 ;;
  *) echo "unsupported arch $(uname -m)" >&2; exit 1 ;;
esac

if [ -x "$ROOT/usr/bin/swift" ] && [ -f "$ROOT/.installed-$TAG" ]; then
  echo "swift already installed in $ROOT ($TAG)"
else
  command -v jq >/dev/null || { apt-get update -qq && apt-get install -y -qq jq; }
  WORK="$(mktemp -d /tmp/swift-layers.XXXXXX)"
  trap 'rm -rf "$WORK"' EXIT
  TOKEN="$(curl -fsSL "https://auth.docker.io/token?service=registry.docker.io&scope=repository:$REPO:pull" | jq -r .token)"
  H=(-H "Authorization: Bearer $TOKEN")
  ACCEPT='application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json'
  curl -fsSL "${H[@]}" -H "Accept: $ACCEPT" "$REG/v2/$REPO/manifests/$TAG" -o "$WORK/index.json"
  if jq -e '.manifests' "$WORK/index.json" >/dev/null; then
    DIGEST="$(jq -r --arg a "$ARCH" '[.manifests[] | select(.platform.architecture==$a and .platform.os=="linux")][0].digest' "$WORK/index.json")"
    curl -fsSL "${H[@]}" -H "Accept: $ACCEPT" "$REG/v2/$REPO/manifests/$DIGEST" -o "$WORK/manifest.json"
  else
    cp "$WORK/index.json" "$WORK/manifest.json"
  fi
  mkdir -p "$ROOT"
  for L in $(jq -r '.layers[].digest' "$WORK/manifest.json"); do
    echo "layer $L"
    curl -fSL --retry 5 -C - "${H[@]}" "$REG/v2/$REPO/blobs/$L" -o "$WORK/layer.tgz"
    # whiteouts (.wh.*) are irrelevant for a fresh extract; skip device nodes
    tar -xzf "$WORK/layer.tgz" -C "$ROOT" --no-same-owner --exclude='dev/*' --exclude='*.wh.*' 2>/dev/null || \
      tar -xzf "$WORK/layer.tgz" -C "$ROOT" --no-same-owner --exclude='dev/*' --exclude='*.wh.*' || true
    rm -f "$WORK/layer.tgz"
  done
  touch "$ROOT/.installed-$TAG"
fi

# Host libs the toolchain links against / invokes (swift's own Dockerfile deps).
if command -v apt-get >/dev/null && [ "$(id -u)" = 0 ]; then
  PKGS="binutils gcc git libc6-dev libcurl4-openssl-dev libedit2 libgcc-13-dev libncurses-dev libpython3-dev libsqlite3-0 libstdc++-13-dev libxml2-dev libz3-dev pkg-config tzdata zlib1g-dev"
  MISSING=""
  for p in $PKGS; do dpkg -s "$p" >/dev/null 2>&1 || MISSING="$MISSING $p"; done
  if [ -n "$MISSING" ]; then
    apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $MISSING
  fi
fi

"$ROOT/usr/bin/swift" --version
echo "export PATH=$ROOT/usr/bin:\$PATH"

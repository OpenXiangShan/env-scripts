#!/usr/bin/env bash
# Install the official DingTalk dws CLI from npm without sudo.
#
# The npm package bundles platform-specific binaries. This script downloads the
# package and extracts the matching binary to platforms/dingtalk/.private/bin.
#
# Usage
#   ./scripts/install-dws.sh                 # Install the latest version
#   VERSION=1.0.65 ./scripts/install-dws.sh  # Install a specific version
#   PREFIX=/path/to/bin ./scripts/install-dws.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DINGTALK_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PREFIX="${PREFIX:-$DINGTALK_ROOT/.private/bin}"
REGISTRY="${REGISTRY:-https://registry.npmjs.org}"
REGISTRY="${REGISTRY%/}"
VERSION="${VERSION:-}"

os="$(uname -s)"
arch="$(uname -m)"

case "$os/$arch" in
  Linux/x86_64)          asset="dws-linux-amd64.tar.gz" ;;
  Linux/aarch64|Linux/arm64) asset="dws-linux-arm64.tar.gz" ;;
  Darwin/x86_64)         asset="dws-darwin-amd64.tar.gz" ;;
  Darwin/arm64)          asset="dws-darwin-arm64.tar.gz" ;;
  *)
    echo "Unsupported platform $os/$arch. On Windows, run 'npm install -g dingtalk-workspace-cli'." >&2
    exit 1
    ;;
esac

if [[ -z "$VERSION" ]]; then
  VERSION="$(curl -fsSL "$REGISTRY/dingtalk-workspace-cli" | python3 -c 'import json,sys; print(json.load(sys.stdin)["dist-tags"]["latest"])')"
fi

echo "Installing dws v$VERSION ($os/$arch) in $PREFIX ..."
umask 077
mkdir -p "$DINGTALK_ROOT/.private"
tmp="$(mktemp -d "$DINGTALK_ROOT/.private/install.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

curl -fsSL "$REGISTRY/dingtalk-workspace-cli/-/dingtalk-workspace-cli-$VERSION.tgz" -o "$tmp/dws.tgz"
tar xzf "$tmp/dws.tgz" -C "$tmp" "package/assets/$asset"
tar xzf "$tmp/package/assets/$asset" -C "$tmp"

mkdir -p "$PREFIX"
install -m 755 "$tmp/dws" "$PREFIX/dws"

echo "Installed $PREFIX/dws"
DWS_BIN="$PREFIX/dws" "$DINGTALK_ROOT/scripts/dws.sh" --version
cat <<EOF

Sign in with $DINGTALK_ROOT/scripts/dws.sh auth login --device
Verify your session with $DINGTALK_ROOT/scripts/dws.sh auth status
EOF

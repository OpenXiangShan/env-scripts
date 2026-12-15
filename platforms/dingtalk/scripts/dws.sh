#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DINGTALK_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DWS_BIN="${DWS_BIN:-$DINGTALK_ROOT/.private/bin/dws}"

if [[ ! -x "$DWS_BIN" ]]; then
  DWS_BIN="$(command -v dws || true)"
fi
if [[ -z "$DWS_BIN" || ! -x "$DWS_BIN" ]]; then
  echo "dws was not found. Run $SCRIPT_DIR/install-dws.sh first." >&2
  exit 1
fi

DWS_HOME="${DWS_HOME:-$DINGTALK_ROOT/.private/home}"
umask 077
mkdir -p "$DWS_HOME/.local/share" "$DWS_HOME/.config" "$DWS_HOME/.cache"
chmod 700 "$DWS_HOME"
export DWS_CONFIG_DIR="$DWS_HOME/.dws"
export DWS_KEYCHAIN_DIR="$DWS_HOME/keychain"
export DWS_LANG="${DWS_LANG:-en}"
if [[ "$(uname -s)" == Darwin ]]; then
  export DWS_DISABLE_KEYCHAIN=1
fi
export XDG_DATA_HOME="$DWS_HOME/.local/share"
export XDG_CONFIG_HOME="$DWS_HOME/.config"
export XDG_CACHE_HOME="$DWS_HOME/.cache"

exec "$DWS_BIN" "$@"

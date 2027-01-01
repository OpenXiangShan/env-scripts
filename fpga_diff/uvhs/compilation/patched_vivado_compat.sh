#!/usr/bin/env bash
set -euo pipefail
: "${UV_ROOT:?UV_ROOT is not set}"
exec bash "$UV_ROOT/bin/patched_vivado" "$@"

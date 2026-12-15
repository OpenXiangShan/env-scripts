#!/usr/bin/env bash
set -euo pipefail

profile="${1:-}"
case "$profile" in
  token-1|token-2) ;;
  *)
    echo "Usage: $0 token-1|token-2" >&2
    exit 2
    ;;
esac

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
credential_dir="$script_dir/../.private/yuque"
credentials_file="$credential_dir/credentials.json"
umask 077
mkdir -p "$credential_dir"
chmod 700 "$script_dir/../.private" "$credential_dir"

read -r -s -p "Paste Yuque token for $profile: " token
printf '\n'
if [[ -z "$token" ]]; then
  echo "Token cannot be empty." >&2
  exit 1
fi

printf '%s' "$token" | python3 -c '
import json
import os
from pathlib import Path
import sys
import tempfile

credentials_path = Path(sys.argv[1])
profile = sys.argv[2]
token = sys.stdin.read()
credentials = {}
if credentials_path.exists():
    with credentials_path.open(encoding="utf-8") as source:
        credentials = json.load(source)
if not isinstance(credentials, dict):
    raise SystemExit("Credentials file must contain a JSON object.")
credentials[profile] = token
fd, temporary_path = tempfile.mkstemp(prefix=".credentials.", dir=credentials_path.parent)
try:
    os.fchmod(fd, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as target:
        json.dump(credentials, target, ensure_ascii=False, indent=2)
        target.write("\n")
    os.replace(temporary_path, credentials_path)
except BaseException:
    try:
        os.close(fd)
    except OSError:
        pass
    Path(temporary_path).unlink(missing_ok=True)
    raise
' "$credentials_file" "$profile"
unset token
echo "Saved credentials for $profile in $credentials_file."

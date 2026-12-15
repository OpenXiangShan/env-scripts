#!/usr/bin/env bash
# Print the local stdio MCP configuration with absolute paths.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NODE_BIN="$(command -v node)"

ROOT="$ROOT" NODE_BIN="$NODE_BIN" python3 - <<'PY'
import json, os

server = {
    "command": os.environ["NODE_BIN"],
    "args": [os.path.join(os.environ["ROOT"], "server.mjs")],
}
env = {key: os.environ[key] for key in ("DWS_BIN", "DWS_HOME") if os.environ.get(key)}
if env:
    server["env"] = env
print(json.dumps({"mcpServers": {"dingtalk-doc": server}}, ensure_ascii=False, indent=2))
PY

#!/usr/bin/env bash
# Generate the Streamable HTTP configuration for the official DingTalk Docs MCP server.
#
# Usage
#   ./scripts/mcp-url.sh            # Print the URL and client configuration
#   ./scripts/mcp-url.sh --url      # Print only the URL
#   ./scripts/mcp-url.sh --json     # Print only the client configuration
#   ./scripts/mcp-url.sh 9629       # Select an MCP ID (9629 is the DingTalk Docs default)
#
# Keep the output private because it contains your account's access key.

set -euo pipefail

MCP_ID="9629"
MODE=""
for arg in "$@"; do
  case "$arg" in
    --url|--json) MODE="$arg" ;;
    *) MCP_ID="$arg" ;;
  esac
done

DWS_SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/dws.sh"

"$DWS_SCRIPT" mcp url get "$MCP_ID" -f json | python3 -c '
import json
import sys

mode = sys.argv[1]
data = json.load(sys.stdin)
result = data.get("result") or {}
url = result.get("mcpURL") or ""
mcp_json = result.get("mcpJSON") or ""
name = result.get("name") or "DingTalk Docs"

if not url:
    print("Could not get the MCP URL.", json.dumps(data, ensure_ascii=False), file=sys.stderr)
    sys.exit(1)

if mode == "--url":
    print(url)
elif mode == "--json":
    print(mcp_json)
else:
    print(f"# {name}", file=sys.stderr)
    print(f"# Keep this URL private because it contains an access key.\n{url}\n", file=sys.stderr)
    print(mcp_json)
' "$MODE"

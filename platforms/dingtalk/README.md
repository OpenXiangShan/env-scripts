# DingTalk

The [DingTalk Workspace CLI](https://github.com/DingTalk-Real-AI/dingtalk-workspace-cli) (`dws`) covers DingTalk services including Docs, Drive, Chat, Calendar, and Contacts. This template provides a wrapper for the CLI and an optional DingTalk Docs MCP server. Run the commands below from the repository root.

## Installation and authorization

The installer supports Linux and macOS on x86-64 and ARM64. It requires Bash, curl, tar, and Python 3. The wrapper can also use an existing `dws` from `PATH`.

```bash
./platforms/dingtalk/scripts/install-dws.sh
./platforms/dingtalk/scripts/dws.sh auth login --device
./platforms/dingtalk/scripts/dws.sh auth status
```

Open the link from the login command and follow the prompts in your browser. By default, the installer puts the binary in `platforms/dingtalk/.private/bin/`. The wrapper stores your sign-in state in `platforms/dingtalk/.private/home/`, along with the encryption key on macOS. Run the login command again if your session expires.

## Command-line access

Run `./platforms/dingtalk/scripts/dws.sh --help` to list available services and commands. The examples below use Docs and Drive.

```bash
./platforms/dingtalk/scripts/dws.sh drive search --query "keyword" --limit 10
./platforms/dingtalk/scripts/dws.sh doc info --node "<document ID or URL>"
./platforms/dingtalk/scripts/dws.sh doc read --node "<document ID or URL>"
./platforms/dingtalk/scripts/dws.sh doc export --node "<document ID>" --export-format markdown --output ./document.md
```

## DingTalk Docs MCP

The local stdio server requires Node.js 18 or later and uses the same DingTalk session as the CLI. Generate the configuration, then merge the `mcpServers` entry into your MCP client settings.

```bash
./platforms/dingtalk/scripts/print-local-config.sh
```

If your client supports Streamable HTTP, you can also generate the official remote MCP configuration. See [mcp.official.example.json](mcp.official.example.json) for the configuration format.

```bash
./platforms/dingtalk/scripts/mcp-url.sh --json
```

The remote MCP URL contains your account's access key. Keep it in your local client configuration.

# Platform access templates

Choose a platform below, follow its setup guide, and sign in with your own account. Run the verification command from the `env-scripts` repository root.

| Platform | Setup and authorization | Verification |
| --- | --- | --- |
| Yuque | [Personal access token and Python CLI](yuque/README.md) | `./platforms/yuque/yuque me` |
| DingTalk | [Workspace CLI and Docs MCP setup](dingtalk/README.md) | `./platforms/dingtalk/scripts/dws.sh auth status` |
| Teambition | [CLI and OAuth sign-in](teambition/README.md) | `./platforms/teambition/tb auth status --json` |
| OneDrive | [rclone and OAuth sign-in](onedrive/README.md) | `./platforms/onedrive/rclone lsf onedrive: --max-depth 1` |

The scripts store local configuration, tokens, and sign-in state in `.private/` directories under `platforms/` by default. Git ignores these directories. Keep generated MCP URLs, client configurations containing secrets, and OAuth callback URLs private. Each collaborator needs access to the relevant documents or projects in the platform itself.

# Teambition

`tb` runs `@tng/teambition-mcp-cli` via npm and downloads the CLI on first use. It requires Linux, Bash, Python 3, Node.js 18 or later with npm, `dbus-run-session`, `gdbus`, `gnome-keyring-daemon`, and `flock`. On Ubuntu or Debian, install the keyring dependencies with `sudo apt install dbus libglib2.0-bin gnome-keyring util-linux`. Run the commands below from the repository root.

## Authorization and verification

```bash
./platforms/teambition/tb auth login --no-open
./platforms/teambition/tb auth status --json
```

Open the link from the login command to authorize access. If the CLI runs on a remote Linux host, set up SSH port forwarding from the computer where you will open the browser. Keep the SSH connection open until authorization completes.

```bash
ssh -N -L 43123:127.0.0.1:43123 user@remote-host
```

The wrapper starts a temporary D-Bus session with a dedicated keyring. It stores OAuth sign-in state and local configuration in `platforms/teambition/.private/teambition/`. Run the login command again if your session expires.

## Queries

```bash
./platforms/teambition/tb project query --my --json
./platforms/teambition/tb tools list --refresh --json
```

Use `./platforms/teambition/tb --help` or append `--help` to a subcommand to see its options. Available tools depend on the service connected to your account.

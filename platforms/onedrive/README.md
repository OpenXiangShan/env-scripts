# OneDrive

Use the [rclone OneDrive backend](https://rclone.org/onedrive/) to access a personal or business OneDrive. You need Bash and [rclone](https://rclone.org/install/). The wrapper accepts an executable set in `RCLONE_BIN`, an executable at `platforms/.private/onedrive/bin/rclone`, or `rclone` on `PATH`. Run the commands below from the repository root.

## Authorization and verification

```bash
./platforms/onedrive/rclone config
```

1. Create a remote named `onedrive` and choose `Microsoft OneDrive` as the storage type.
2. You can usually leave Client ID and Client Secret blank. Choose the cloud region for your account and follow the sign-in prompts. Work or school accounts may require administrator consent.
3. Choose `OneDrive Personal or Business` as the connection type, select your drive by name, and save the configuration.

On a server without a browser, choose manual authorization. Run the `rclone authorize` command shown by the wizard on a computer with a browser and the same rclone version. Paste the result directly into the server's configuration wizard. The result contains an OAuth token. You can also use SSH port forwarding as described in the [rclone remote setup guide](https://rclone.org/remote_setup/).

The wrapper stores OAuth configuration in `platforms/.private/onedrive/rclone.conf`. After saving it, list the drive root to verify access.

```bash
./platforms/onedrive/rclone lsf onedrive: --max-depth 1
```

## File access

```bash
# List the Documents directory
./platforms/onedrive/rclone lsf onedrive:Documents --max-depth 1

# Download a file to the current directory
./platforms/onedrive/rclone copyto onedrive:Documents/report.docx ./report.docx

# Upload a local file to Documents
./platforms/onedrive/rclone copyto ./report.docx onedrive:Documents/report.docx
```

# Yuque

Use the Yuque v2 API to look up users, browse knowledge bases, and search or read documents. You need Bash and Python 3.8 or later. Run the commands below from the repository root.

## Setup and verification

Create a personal access token in [Yuque account settings](https://www.yuque.com/settings/tokens) and paste it into the hidden input prompt.

```bash
./platforms/yuque/set-token.sh token-1
./platforms/yuque/yuque me
```

The script saves the token in `platforms/.private/yuque/credentials.json` with permissions set to `600`. To add a second account, run `./platforms/yuque/set-token.sh token-2` and prefix commands for that account with `YUQUE_PROFILE=token-2`.

## Access

```bash
./platforms/yuque/yuque search "keyword"
./platforms/yuque/yuque books
./platforms/yuque/yuque docs username/book-slug
./platforms/yuque/yuque doc username/book-slug document-slug
./platforms/yuque/yuque --help
```

To use an existing token, set `YUQUE_PERSONAL_TOKEN` or set `YUQUE_TOKEN_FILE` to a text file containing only the token. For a self-hosted Yuque instance, set `YUQUE_BASE_URL` to its v2 API URL.

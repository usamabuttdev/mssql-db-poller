# MSSQL schema git poller

Polls a single MSSQL database for schema changes, writes a stable `schema.json`, commits locally when the structure drifts, and POSTs a Paperclip heartbeat.

## Dependencies

- `sqlcmd` (Microsoft SQL Server command-line tools)
- `jq`
- `git`
- `curl`
- `bash`

## Setup

```bash
cp .env.example .env
# Edit .env with real MSSQL and Paperclip credentials
chmod +x poll-schema.sh
```

Initialize git in this directory if it is not already a repo (the script will also `git init` on first run if needed):

```bash
git init
git add schema.json .gitignore .env.example README.md poll-schema.sh
git commit -m "chore: initial schema poller"
```

## Configuration

| Variable | Required | Description |
|----------|----------|-------------|
| `MSSQL_HOST` | yes | Host,port e.g. `host.rds.amazonaws.com,1433` |
| `MSSQL_USER` | yes | SQL login |
| `MSSQL_PASSWORD` | yes | SQL password |
| `MSSQL_DATABASE` | yes | Database name |
| `HEARTBEAT_URL` | yes | Full Paperclip invoke URL |
| `HEARTBEAT_TOKEN` | yes | Bearer token |
| `POLL_INTERVAL_SECONDS` | no | Default `300` |
| `SCHEMA_FILE` | no | Default `schema.json` |
| `GIT_REPO_DIR` | no | Default: script directory |
| `ONESHOT` | no | `1` = run once and exit (use this for cron) |
| `VERBOSE` | no | `1` = detailed diagnostics (secrets redacted) |
| `LOG_FILE` | no | Append logs here; under cron defaults to `poll-schema.log` |
| `GIT_AUTHOR_NAME` | no | Default `schema-poller` |
| `GIT_AUTHOR_EMAIL` | no | Default `schema-poller@localhost` |

## Run modes

**Loop (default if `ONESHOT=0`)** — poll forever:

```bash
./poll-schema.sh
```

**Verbose** — see DNS/TCP probes, sqlcmd cmdline, sizes, git/curl details:

```bash
./poll-schema.sh -v
# or
VERBOSE=1 ./poll-schema.sh
```

**Cron** — put `ONESHOT=1` in `.env`, then only the schedule + absolute script path:

```bash
crontab -e
```

```cron
*/5 * * * * /home/ec2-user/mssql-db-poller/poll-schema.sh
```

The script loads `.env` beside itself, finds `sqlcmd`, and appends to `poll-schema.log`. Use the **full path** — cron does not start in your project folder, so `./poll-schema.sh` alone will not work.

```bash
tail -f /home/ec2-user/mssql-db-poller/poll-schema.log
```

## Behavior

1. Query `INFORMATION_SCHEMA.COLUMNS` via `sqlcmd`.
2. Write sorted, pretty-printed `schema.json` (no timestamp fields).
3. If git detects a change: `git add` → `git commit` → `curl` heartbeat (one retry on failure).
4. Sleep `POLL_INTERVAL_SECONDS` and repeat (unless `ONESHOT=1`).

Secrets belong only in `.env` (gitignored). Do not commit passwords or tokens.

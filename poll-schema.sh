#!/usr/bin/env bash
# Poll MSSQL schema → schema.json → git commit on change → Paperclip heartbeat.
set -euo pipefail

# ---------------------------------------------------------------------------
# Defaults (override via env or .env)
# ---------------------------------------------------------------------------
POLL_INTERVAL_SECONDS="${POLL_INTERVAL_SECONDS:-300}"
SCHEMA_FILE="${SCHEMA_FILE:-schema.json}"
ONESHOT="${ONESHOT:-0}"
VERBOSE="${VERBOSE:-0}"
LOG_FILE="${LOG_FILE:-}"
GIT_AUTHOR_NAME="${GIT_AUTHOR_NAME:-schema-poller}"
GIT_AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL:-schema-poller@localhost}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GIT_REPO_DIR="${GIT_REPO_DIR:-$SCRIPT_DIR}"

# Cron has a tiny PATH — ensure sqlcmd is findable without crontab PATH hacks
for _mssql_bin in /opt/mssql-tools18/bin /opt/mssql-tools/bin; do
  if [[ -d "$_mssql_bin" ]]; then
    case ":$PATH:" in
      *":$_mssql_bin:"*) ;;
      *) PATH="$_mssql_bin:$PATH" ;;
    esac
  fi
done
unset _mssql_bin
export PATH

usage() {
  cat <<'EOF'
Usage: poll-schema.sh [-v|--verbose] [-h|--help]

  -v, --verbose   Extra diagnostics (commands, DNS, sizes; secrets redacted)
  -h, --help      Show this help

Env (also loaded from .env next to this script):
  MSSQL_HOST, MSSQL_USER, MSSQL_PASSWORD, MSSQL_DATABASE
  HEARTBEAT_URL, HEARTBEAT_TOKEN
  POLL_INTERVAL_SECONDS, ONESHOT, VERBOSE, LOG_FILE, SCHEMA_FILE, GIT_REPO_DIR

Cron example (script loads .env and appends to poll-schema.log itself):
  */5 * * * * /home/ec2-user/mssql-db-poller/poll-schema.sh
EOF
}

# Parse CLI before sourcing .env so -v wins over a VERBOSE=0 in .env if passed after;
# we re-apply after .env load so CLI flags set below are preserved.
CLI_VERBOSE=""
CLI_ONESHOT=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -v|--verbose) CLI_VERBOSE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --oneshot) CLI_ONESHOT=1; shift ;;
    *)
      printf 'Unknown option: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

# ---------------------------------------------------------------------------
# Load .env from script directory if present
# ---------------------------------------------------------------------------
ENV_FILE="${SCRIPT_DIR}/.env"
if [[ -f "$ENV_FILE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a
fi

POLL_INTERVAL_SECONDS="${POLL_INTERVAL_SECONDS:-300}"
SCHEMA_FILE="${SCHEMA_FILE:-schema.json}"
ONESHOT="${ONESHOT:-0}"
VERBOSE="${VERBOSE:-0}"
LOG_FILE="${LOG_FILE:-}"
GIT_AUTHOR_NAME="${GIT_AUTHOR_NAME:-schema-poller}"
GIT_AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL:-schema-poller@localhost}"
GIT_REPO_DIR="${GIT_REPO_DIR:-$SCRIPT_DIR}"

# CLI overrides env/.env
[[ -n "$CLI_VERBOSE" ]] && VERBOSE=1
[[ -n "$CLI_ONESHOT" ]] && ONESHOT=1

# Default log file next to the script when not attached to a terminal (cron)
if [[ -z "$LOG_FILE" ]] && [[ ! -t 1 ]]; then
  LOG_FILE="${SCRIPT_DIR}/poll-schema.log"
fi

# Append stdout/stderr to log when LOG_FILE is set (cron-friendly; no crontab redirects)
if [[ -n "${LOG_FILE:-}" ]]; then
  mkdir -p "$(dirname "$LOG_FILE")"
  exec >>"$LOG_FILE" 2>&1
fi

log() {
  printf '[%s] %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$*"
}

vlog() {
  if [[ "$VERBOSE" == "1" ]]; then
    log "VERBOSE: $*"
  fi
}

die() {
  log "ERROR: $*"
  exit 1
}

redact() {
  local s="${1:-}"
  if [[ -z "$s" ]]; then
    printf '(empty)'
  elif [[ ${#s} -le 4 ]]; then
    printf '****'
  else
    printf '%s…%s (%d chars)' "${s:0:2}" "${s: -2}" "${#s}"
  fi
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

require_var() {
  local name="$1"
  if [[ -z "${!name:-}" ]]; then
    die "required environment variable not set: $name"
  fi
}

validate_env() {
  require_cmd sqlcmd
  require_cmd jq
  require_cmd git
  require_cmd curl

  require_var MSSQL_HOST
  require_var MSSQL_USER
  require_var MSSQL_PASSWORD
  require_var MSSQL_DATABASE
  require_var HEARTBEAT_URL
  require_var HEARTBEAT_TOKEN

  vlog "sqlcmd=$(command -v sqlcmd)"
  vlog "jq=$(command -v jq) ($(jq --version 2>/dev/null || true))"
  vlog "git=$(command -v git) ($(git --version 2>/dev/null || true))"
  vlog "curl=$(command -v curl)"
  vlog "SCRIPT_DIR=${SCRIPT_DIR}"
  vlog "GIT_REPO_DIR=${GIT_REPO_DIR}"
  vlog "ENV_FILE=${ENV_FILE} (exists=$([[ -f $ENV_FILE ]] && echo yes || echo no))"
  vlog "MSSQL_HOST=${MSSQL_HOST}"
  vlog "MSSQL_USER=${MSSQL_USER}"
  vlog "MSSQL_PASSWORD=$(redact "$MSSQL_PASSWORD")"
  vlog "MSSQL_DATABASE=${MSSQL_DATABASE}"
  vlog "SCHEMA_FILE=${SCHEMA_FILE} -> $(schema_path)"
  vlog "HEARTBEAT_URL=${HEARTBEAT_URL}"
  vlog "HEARTBEAT_TOKEN=$(redact "$HEARTBEAT_TOKEN")"
  vlog "POLL_INTERVAL_SECONDS=${POLL_INTERVAL_SECONDS} ONESHOT=${ONESHOT}"
}

# Best-effort DNS / TCP checks (verbose only; never fail the run by themselves)
probe_mssql_network() {
  local host_only port
  host_only="${MSSQL_HOST%%,*}"
  port="${MSSQL_HOST##*,}"
  if [[ "$port" == "$MSSQL_HOST" ]]; then
    port=1433
    vlog "MSSQL_HOST has no ,port suffix; assuming TCP ${port}"
  fi

  vlog "Resolving host '${host_only}'…"
  if command -v getent >/dev/null 2>&1; then
    getent ahosts "$host_only" 2>&1 | head -n 5 | while IFS= read -r line; do
      vlog "  DNS: $line"
    done || vlog "  DNS: getent failed for ${host_only}"
  elif command -v dig >/dev/null 2>&1; then
    dig +short "$host_only" 2>&1 | head -n 5 | while IFS= read -r line; do
      vlog "  DNS: $line"
    done || true
  else
    vlog "  DNS: neither getent nor dig available"
  fi

  vlog "Probing TCP ${host_only}:${port} (3s timeout)…"
  if timeout 3 bash -c "echo >/dev/tcp/${host_only}/${port}" 2>/dev/null; then
    vlog "  TCP: reachable"
  else
    vlog "  TCP: NOT reachable (security group, NACL, wrong host/port, or not in VPC)"
  fi
}

schema_path() {
  if [[ "$SCHEMA_FILE" = /* ]]; then
    printf '%s\n' "$SCHEMA_FILE"
  else
    printf '%s\n' "${GIT_REPO_DIR}/${SCHEMA_FILE}"
  fi
}

# Path of schema file relative to GIT_REPO_DIR (for git add)
schema_relpath() {
  local abs rel
  abs="$(schema_path)"
  rel="${abs#"${GIT_REPO_DIR}/"}"
  if [[ "$rel" == "$abs" ]]; then
    die "SCHEMA_FILE must live under GIT_REPO_DIR (${GIT_REPO_DIR})"
  fi
  printf '%s\n' "$rel"
}

# ---------------------------------------------------------------------------
# Dump schema via sqlcmd → stable JSON
# ---------------------------------------------------------------------------
dump_schema() {
  local out_path="$1"
  local tmp_tsv tmp_json tmp_err
  tmp_tsv="$(mktemp)"
  tmp_json="$(mktemp)"
  tmp_err="$(mktemp)"

  cleanup_dump() {
    rm -f "${tmp_tsv:-}" "${tmp_err:-}"
    if [[ -n "${tmp_json:-}" && -f "${tmp_json:-}" ]]; then
      rm -f "$tmp_json"
    fi
    # Must return 0: a failing last command in a RETURN trap + set -e aborts the script
    return 0
  }
  trap cleanup_dump RETURN

  local query
  query=$(cat <<'SQL'
SET NOCOUNT ON;
SELECT
  TABLE_SCHEMA,
  TABLE_NAME,
  COLUMN_NAME,
  ORDINAL_POSITION,
  DATA_TYPE,
  ISNULL(CAST(CHARACTER_MAXIMUM_LENGTH AS VARCHAR(32)), ''),
  ISNULL(CAST(NUMERIC_PRECISION AS VARCHAR(32)), ''),
  ISNULL(CAST(NUMERIC_SCALE AS VARCHAR(32)), ''),
  IS_NULLABLE
FROM INFORMATION_SCHEMA.COLUMNS
ORDER BY TABLE_SCHEMA, TABLE_NAME, ORDINAL_POSITION;
SQL
)

  log "Querying schema for database '${MSSQL_DATABASE}' on ${MSSQL_HOST}"
  vlog "sqlcmd cmdline: sqlcmd -S '${MSSQL_HOST}' -U '${MSSQL_USER}' -P '***' -d '${MSSQL_DATABASE}' -Q '<INFORMATION_SCHEMA.COLUMNS…>' -h -1 -s '\\t' -W -C"
  vlog "temp tsv=${tmp_tsv} err=${tmp_err}"
  if [[ "$VERBOSE" == "1" ]]; then
    probe_mssql_network
  fi

  # -h -1: no headers; -s tab: separator; -W: trim trailing spaces; -C: trust server cert
  local sqlcmd_rc=0
  sqlcmd \
    -S "$MSSQL_HOST" \
    -U "$MSSQL_USER" \
    -P "$MSSQL_PASSWORD" \
    -d "$MSSQL_DATABASE" \
    -Q "$query" \
    -h -1 \
    -s $'\t' \
    -W \
    -C \
    >"$tmp_tsv" 2>"$tmp_err" || sqlcmd_rc=$?

  vlog "sqlcmd exit code=${sqlcmd_rc}"
  vlog "sqlcmd stdout bytes=$(wc -c <"$tmp_tsv" | tr -d ' ') lines=$(grep -c . "$tmp_tsv" 2>/dev/null || echo 0)"
  if [[ -s "$tmp_err" ]]; then
    vlog "sqlcmd stderr:"
    if [[ "$VERBOSE" == "1" ]]; then
      sed 's/^/[…stderr] /' "$tmp_err" >&2 || true
    fi
  fi

  if [[ "$sqlcmd_rc" -ne 0 ]]; then
    log "sqlcmd failed (exit ${sqlcmd_rc}):"
    cat "$tmp_err" >&2 || true
    return 1
  fi

  if [[ ! -s "$tmp_tsv" ]] || ! grep -q '[^[:space:]]' "$tmp_tsv"; then
    vlog "TSV empty — writing empty tables object"
    jq -n --arg db "$MSSQL_DATABASE" '{database: $db, tables: {}}' >"$tmp_json"
  else
    vlog "Converting TSV → JSON with jq"
    if [[ "$VERBOSE" == "1" ]]; then
      vlog "first 3 TSV rows:"
      head -n 3 "$tmp_tsv" | sed 's/^/[…tsv] /' >&2 || true
    fi
    if ! jq -n \
      --arg db "$MSSQL_DATABASE" \
      --rawfile tsv "$tmp_tsv" '
      ($tsv | split("\n") | map(select(length > 0 and (test("^\\s*$") | not)))) as $rows
      | {
          database: $db,
          tables: (
            $rows
            | map(split("\t"))
            | map(select(length >= 9))
            | group_by("\(.[0]).\(.[1])")
            | map({
                key: "\(.[0][0]).\(.[0][1])",
                value: {
                  columns: (
                    map({
                      name: .[2],
                      type: .[4],
                      maxLength: (if .[5] == "" then null else (.[5] | tonumber) end),
                      precision: (if .[6] == "" then null else (.[6] | tonumber) end),
                      scale: (if .[7] == "" then null else (.[7] | tonumber) end),
                      nullable: (.[8] == "YES")
                    })
                  )
                }
              })
            | from_entries
          )
        }
      ' >"$tmp_json"; then
      log "Failed to convert sqlcmd output to JSON"
      return 1
    fi
  fi

  mv "$tmp_json" "$out_path"
  tmp_json=""  # already moved; avoid cleanup deleting destination
  log "Wrote schema to ${out_path}"
  if [[ "$VERBOSE" == "1" ]]; then
    local table_count
    table_count="$(jq '.tables | length' "$out_path")"
    vlog "schema tables=${table_count} file_bytes=$(wc -c <"$out_path" | tr -d ' ')"
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Git: ensure repo, commit on change
# ---------------------------------------------------------------------------
ensure_git_repo() {
  if [[ ! -d "${GIT_REPO_DIR}/.git" ]]; then
    log "Initializing git repository in ${GIT_REPO_DIR}"
    git -C "$GIT_REPO_DIR" init
    git -C "$GIT_REPO_DIR" config user.name "$GIT_AUTHOR_NAME"
    git -C "$GIT_REPO_DIR" config user.email "$GIT_AUTHOR_EMAIL"
  else
    vlog "git repo already present at ${GIT_REPO_DIR}/.git"
  fi
}

# Returns 0 if a commit was created, 1 if no changes
commit_if_changed() {
  local rel
  rel="$(schema_relpath)"

  export GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL
  export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
  export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"

  vlog "git add -- ${rel}"
  if [[ "$VERBOSE" == "1" ]]; then
    vlog "git status --porcelain:"
    git -C "$GIT_REPO_DIR" status --porcelain | sed 's/^/[…git] /' >&2 || true
  fi

  git -C "$GIT_REPO_DIR" add -- "$rel"

  if git -C "$GIT_REPO_DIR" diff --cached --quiet; then
    log "No schema changes detected"
    return 1
  fi

  if [[ "$VERBOSE" == "1" ]]; then
    vlog "staged diffstat:"
    git -C "$GIT_REPO_DIR" diff --cached --stat | sed 's/^/[…git] /' >&2 || true
  fi

  git -C "$GIT_REPO_DIR" commit -m "schema: update ${MSSQL_DATABASE} structure"
  log "Committed schema change"
  vlog "HEAD=$(git -C "$GIT_REPO_DIR" rev-parse --short HEAD)"
  return 0
}

# ---------------------------------------------------------------------------
# Heartbeat webhook
# ---------------------------------------------------------------------------
post_heartbeat() {
  local body attempt http_code curl_rc tmp_body
  body="$(jq -n --arg db "$MSSQL_DATABASE" '{reason:"schema_change",database:$db}')"
  vlog "heartbeat body=${body}"

  for attempt in 1 2; do
    log "POST heartbeat (attempt ${attempt})"
    vlog "curl -X POST '${HEARTBEAT_URL}' -H 'Authorization: Bearer ***' -H 'Content-Type: application/json'"
    tmp_body="$(mktemp)"
    http_code=0
    curl_rc=0
    http_code="$(
      curl -sS -o "$tmp_body" -w '%{http_code}' -X POST "$HEARTBEAT_URL" \
        -H "Authorization: Bearer ${HEARTBEAT_TOKEN}" \
        -H "Content-Type: application/json" \
        -d "$body"
    )" || curl_rc=$?
    vlog "curl exit=${curl_rc} http_code=${http_code}"
    if [[ "$VERBOSE" == "1" && -s "$tmp_body" ]]; then
      vlog "response body:"
      head -c 2000 "$tmp_body" | sed 's/^/[…http] /' >&2 || true
      printf '\n' >&2
    fi
    if [[ "$curl_rc" -eq 0 && "$http_code" =~ ^2[0-9][0-9]$ ]]; then
      if [[ "$VERBOSE" != "1" && -s "$tmp_body" ]]; then
        cat "$tmp_body"
        printf '\n'
      fi
      rm -f "$tmp_body"
      log "Heartbeat succeeded (HTTP ${http_code})"
      return 0
    fi
    rm -f "$tmp_body"
    log "Heartbeat attempt ${attempt} failed (curl_rc=${curl_rc} http=${http_code})"
    [[ "$attempt" -eq 1 ]] && sleep 2
  done

  log "WARNING: heartbeat failed after retry; commit was kept"
  return 1
}

# ---------------------------------------------------------------------------
# One poll cycle
# ---------------------------------------------------------------------------
run_once() {
  local path
  path="$(schema_path)"

  dump_schema "$path" || return 1
  vlog "schema dump done; checking git"
  ensure_git_repo

  if commit_if_changed; then
    vlog "schema committed; posting heartbeat"
    post_heartbeat || true
  else
    vlog "no commit → skipping heartbeat"
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
  validate_env
  cd "$GIT_REPO_DIR"
  vlog "cwd=$(pwd)"

  if [[ "$ONESHOT" == "1" ]]; then
    vlog "mode=ONESHOT"
    run_once
    exit $?
  fi

  log "Starting poll loop (interval=${POLL_INTERVAL_SECONDS}s)"
  vlog "mode=LOOP verbose=${VERBOSE}"
  while true; do
    if ! run_once; then
      log "WARNING: poll cycle failed; will retry after sleep"
    fi
    vlog "sleeping ${POLL_INTERVAL_SECONDS}s"
    sleep "$POLL_INTERVAL_SECONDS"
  done
}

main "$@"

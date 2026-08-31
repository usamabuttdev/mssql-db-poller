#!/usr/bin/env bash
# Poll MSSQL schema → schema.json → git commit on change → Paperclip heartbeat.
set -euo pipefail

# ---------------------------------------------------------------------------
# Defaults (override via env or .env)
# ---------------------------------------------------------------------------
POLL_INTERVAL_SECONDS="${POLL_INTERVAL_SECONDS:-300}"
SCHEMA_FILE="${SCHEMA_FILE:-schema.json}"
ONESHOT="${ONESHOT:-0}"
GIT_AUTHOR_NAME="${GIT_AUTHOR_NAME:-schema-poller}"
GIT_AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL:-schema-poller@localhost}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GIT_REPO_DIR="${GIT_REPO_DIR:-$SCRIPT_DIR}"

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
GIT_AUTHOR_NAME="${GIT_AUTHOR_NAME:-schema-poller}"
GIT_AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL:-schema-poller@localhost}"
GIT_REPO_DIR="${GIT_REPO_DIR:-$SCRIPT_DIR}"

log() {
  printf '[%s] %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$*"
}

die() {
  log "ERROR: $*"
  exit 1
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
    [[ -n "${tmp_json:-}" && -f "${tmp_json:-}" ]] && rm -f "$tmp_json"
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

  # -h -1: no headers; -s tab: separator; -W: trim trailing spaces; -C: trust server cert
  if ! sqlcmd \
    -S "$MSSQL_HOST" \
    -U "$MSSQL_USER" \
    -P "$MSSQL_PASSWORD" \
    -d "$MSSQL_DATABASE" \
    -Q "$query" \
    -h -1 \
    -s $'\t' \
    -W \
    -C \
    >"$tmp_tsv" 2>"$tmp_err"; then
    log "sqlcmd failed:"
    cat "$tmp_err" >&2 || true
    return 1
  fi

  if [[ ! -s "$tmp_tsv" ]] || ! grep -q '[^[:space:]]' "$tmp_tsv"; then
    jq -n --arg db "$MSSQL_DATABASE" '{database: $db, tables: {}}' >"$tmp_json"
  else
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
  fi
}

# Returns 0 if a commit was created, 1 if no changes
commit_if_changed() {
  local rel
  rel="$(schema_relpath)"

  export GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL
  export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
  export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"

  git -C "$GIT_REPO_DIR" add -- "$rel"

  if git -C "$GIT_REPO_DIR" diff --cached --quiet; then
    log "No schema changes detected"
    return 1
  fi

  git -C "$GIT_REPO_DIR" commit -m "schema: update ${MSSQL_DATABASE} structure"
  log "Committed schema change"
  return 0
}

# ---------------------------------------------------------------------------
# Heartbeat webhook
# ---------------------------------------------------------------------------
post_heartbeat() {
  local body attempt
  body="$(jq -n --arg db "$MSSQL_DATABASE" '{reason:"schema_change",database:$db}')"

  for attempt in 1 2; do
    log "POST heartbeat (attempt ${attempt})"
    if curl -sS -f -X POST "$HEARTBEAT_URL" \
      -H "Authorization: Bearer ${HEARTBEAT_TOKEN}" \
      -H "Content-Type: application/json" \
      -d "$body"; then
      printf '\n'
      log "Heartbeat succeeded"
      return 0
    fi
    log "Heartbeat attempt ${attempt} failed"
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
  ensure_git_repo

  if commit_if_changed; then
    post_heartbeat || true
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
  validate_env
  cd "$GIT_REPO_DIR"

  if [[ "$ONESHOT" == "1" ]]; then
    run_once
    exit $?
  fi

  log "Starting poll loop (interval=${POLL_INTERVAL_SECONDS}s)"
  while true; do
    if ! run_once; then
      log "WARNING: poll cycle failed; will retry after sleep"
    fi
    sleep "$POLL_INTERVAL_SECONDS"
  done
}

main "$@"

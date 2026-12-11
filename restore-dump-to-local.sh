#!/usr/bin/env bash
set -Eeuo pipefail

# Restore a pg_dump backup file into a LOCAL PostgreSQL database.
# Usage: ./restore-dump-to-local.sh [dump-file]  (default ~/Downloads/yeamazing.sql.gz; .dump/.sql, optionally .gz)
# Target: LOCAL_DATABASE_URL (default postgresql://sadain@localhost:5432/yeamazing).

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_DIR="${BACKUP_DIR:-$SCRIPT_DIR/backups}"
LOCAL_DATABASE_URL="${LOCAL_DATABASE_URL:-postgresql://sadain@localhost:5432/yeamazing}"

log()  { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

DUMP_FILE="${1:-$HOME/Downloads/yeamazing.sql.gz}"
[[ -n "$DUMP_FILE" ]] || die "Usage: $0 <dump-file>"
[[ -s "$DUMP_FILE" ]] || die "Dump file not found or empty: $DUMP_FILE"

for cmd in pg_dump pg_restore psql gzip date; do
  command -v "$cmd" >/dev/null 2>&1 || die "Required command '$cmd' is not installed."
done

# Safety: only ever restore into a local server.
rest="${LOCAL_DATABASE_URL#*://}"; authority="${rest%%/*}"; authority="${authority##*@}"; host="${authority%%:*}"
case "$host" in
  localhost|127.0.0.1|::1|'') ;;
  *) die "Target host '$host' is not local. Refusing to restore." ;;
esac
TARGET_ID="$authority/${rest#*/}"
DB_NAME="${rest#*/}"; DB_NAME="${DB_NAME%%\?*}"
[[ "$DB_NAME" =~ ^[A-Za-z0-9_-]+$ ]] || die "Unexpected database name in LOCAL_DATABASE_URL: '$DB_NAME'"
# Same server, 'postgres' maintenance DB, used to drop/recreate the target.
MAINT_URL="${LOCAL_DATABASE_URL%%://*}://${rest%%/*}/postgres"

mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"
TIMESTAMP="$(date '+%Y%m%d_%H%M%S')"
LOCAL_BACKUP="$BACKUP_DIR/local_before_restore_${TIMESTAMP}.dump"
WORK_FILE=""

cleanup() {
  local status=$?
  [[ -n "$WORK_FILE" && -f "$WORK_FILE" ]] && rm -f "$WORK_FILE"
  if [[ $status -ne 0 ]]; then
    log "Restore failed (exit $status). Pre-restore backup, if created: $LOCAL_BACKUP"
  fi
  exit "$status"
}
trap cleanup EXIT

# Decompress .gz files to a temp file (pg_restore needs a seekable file for custom format).
if gzip -t "$DUMP_FILE" 2>/dev/null; then
  WORK_FILE="$(mktemp "$BACKUP_DIR/restore_src_XXXXXX")"
  log "Decompressing $DUMP_FILE..."
  gzip -dc "$DUMP_FILE" > "$WORK_FILE"
  SRC="$WORK_FILE"
else
  SRC="$DUMP_FILE"
fi

# Custom-format archives start with "PGDMP"; anything else is treated as plain SQL.
if [[ "$(head -c 5 "$SRC")" == "PGDMP" ]]; then FORMAT=custom; else FORMAT=plain; fi

log "Source: $DUMP_FILE ($FORMAT format)"
log "Target: $TARGET_ID"
psql "$LOCAL_DATABASE_URL" -X -v ON_ERROR_STOP=1 -Atqc 'SELECT 1' >/dev/null \
  || die "Cannot connect to local database. Create it first: createdb yeamazing"

printf '\nWARNING: This DROPS and recreates the LOCAL database %s.\n' "$TARGET_ID"
printf 'Type exactly: RESTORE-LOCAL\n> '
IFS= read -r CONFIRM
[[ "$CONFIRM" == 'RESTORE-LOCAL' ]] || die "Confirmation did not match. Nothing changed."

log "Backing up current local database..."
pg_dump "$LOCAL_DATABASE_URL" --format=custom --no-owner --no-acl --file="$LOCAL_BACKUP"
chmod 600 "$LOCAL_BACKUP"
log "Local pre-restore backup saved: $LOCAL_BACKUP"

# Fresh database: --clean fails when local-only tables reference objects in the dump.
log "Dropping and recreating local database $DB_NAME..."
psql "$MAINT_URL" -X -v ON_ERROR_STOP=1 -q -c "DROP DATABASE IF EXISTS \"$DB_NAME\" WITH (FORCE)"
psql "$MAINT_URL" -X -v ON_ERROR_STOP=1 -q -c "CREATE DATABASE \"$DB_NAME\""

log "Restoring..."
if [[ "$FORMAT" == custom ]]; then
  pg_restore \
    --dbname="$LOCAL_DATABASE_URL" \
    --no-owner \
    --no-acl \
    --exit-on-error \
    --single-transaction \
    "$SRC"
else
  psql "$LOCAL_DATABASE_URL" -X -v ON_ERROR_STOP=1 --single-transaction -q -f "$SRC"
fi

psql "$LOCAL_DATABASE_URL" -X -v ON_ERROR_STOP=1 -Atqc \
  "SELECT count(*) FROM information_schema.tables WHERE table_schema NOT IN ('pg_catalog','information_schema')" \
  | while read -r n; do log "Local database has $n tables."; done

log "SUCCESS: $DUMP_FILE restored into $TARGET_ID"
log "Rollback backup: $LOCAL_BACKUP"

#!/usr/bin/env bash
set -Eeuo pipefail

# One-way PostgreSQL sync: PRODUCTION -> STAGING.
# Requires: bash, pg_dump, pg_restore, psql, gzip, sha256sum, date, awk, sed.

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${ENV_FILE:-$SCRIPT_DIR/.env.sync}"
BACKUP_DIR="${BACKUP_DIR:-$SCRIPT_DIR/backups}"

log()  { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[[ -f "$ENV_FILE" ]] || die "Environment file not found: $ENV_FILE (copy .env.sync.example to .env.sync and edit it)."
# shellcheck disable=SC1090
source "$ENV_FILE"

: "${PROD_DATABASE_URL:?Set PROD_DATABASE_URL in $ENV_FILE}"
: "${STAGING_DATABASE_URL:?Set STAGING_DATABASE_URL in $ENV_FILE}"

for cmd in pg_dump pg_restore psql gzip sha256sum date awk sed; do
  command -v "$cmd" >/dev/null 2>&1 || die "Required command '$cmd' is not installed. Install PostgreSQL client tools and gzip/coreutils."
done

# Avoid leaking credentials via command-line arguments or logs. URLs are only passed
# to libpq tools through environment variables (PG* vars are not used here).
url_identity() {
  # Return host:port/database without username/password/query string.
  local url="$1" rest authority path hostport db
  rest="${url#*://}"
  authority="${rest%%/*}"
  path="${rest#*/}"
  authority="${authority##*@}"
  db="${path%%\?*}"
  hostport="$authority"
  printf '%s/%s' "$hostport" "$db"
}

PROD_ID="$(url_identity "$PROD_DATABASE_URL")"
STAGING_ID="$(url_identity "$STAGING_DATABASE_URL")"
[[ -n "$PROD_ID" && -n "$STAGING_ID" ]] || die "Could not identify both databases from the connection URLs."
[[ "$PROD_ID" != "$STAGING_ID" ]] || die "Production and staging URLs resolve to the same host/database identity. Refusing to continue."

mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"
TIMESTAMP="$(date '+%Y%m%d_%H%M%S')"
PROD_DUMP="$BACKUP_DIR/production_${TIMESTAMP}.dump"
STAGING_DUMP="$BACKUP_DIR/staging_before_sync_${TIMESTAMP}.dump"

cleanup() {
  local status=$?
  if [[ $status -ne 0 ]]; then
    log "Sync failed (exit $status). Existing dump files, if created, have been kept in: $BACKUP_DIR"
    log "Staging may be partially restored. Restore the staging_before_sync backup if needed."
  fi
  exit "$status"
}
trap cleanup EXIT

log "Production source: $PROD_ID"
log "Staging destination: $STAGING_ID"
log "Checking database connectivity..."
psql "$PROD_DATABASE_URL" -X -v ON_ERROR_STOP=1 -Atqc 'SELECT 1' >/dev/null || die "Cannot connect to production."
psql "$STAGING_DATABASE_URL" -X -v ON_ERROR_STOP=1 -Atqc 'SELECT 1' >/dev/null || die "Cannot connect to staging."

PROD_VERSION="$(psql "$PROD_DATABASE_URL" -X -v ON_ERROR_STOP=1 -Atqc 'SHOW server_version_num')"
STAGING_VERSION="$(psql "$STAGING_DATABASE_URL" -X -v ON_ERROR_STOP=1 -Atqc 'SHOW server_version_num')"
PG_DUMP_VERSION="$(pg_dump --version | awk '{print $NF}')"
log "Server versions (numeric): production=$PROD_VERSION staging=$STAGING_VERSION; pg_dump=$PG_DUMP_VERSION"

# PostgreSQL client tools should be the same major version as, or newer than,
# the source server. pg_dump itself rejects newer-server -> older-client cases.

printf '\nWARNING: This operation overwrites objects/data in STAGING using PRODUCTION.\n'
printf 'It does NOT modify production. It does NOT copy cluster roles/global objects.\n\n'
printf 'Type exactly: SYNC-PRODUCTION-TO-STAGING\n> '
IFS= read -r CONFIRM
[[ "$CONFIRM" == 'SYNC-PRODUCTION-TO-STAGING' ]] || die "Confirmation did not match. Nothing changed."

log "Creating production dump..."
pg_dump "$PROD_DATABASE_URL" \
  --format=custom \
  --no-owner \
  --no-acl \
  --verbose \
  --file="$PROD_DUMP"
chmod 600 "$PROD_DUMP"
[[ -s "$PROD_DUMP" ]] || die "Production dump is empty."
sha256sum "$PROD_DUMP" > "$PROD_DUMP.sha256"
chmod 600 "$PROD_DUMP.sha256"
log "Production dump saved: $PROD_DUMP"

log "Backing up current staging database before restore..."
pg_dump "$STAGING_DATABASE_URL" \
  --format=custom \
  --no-owner \
  --no-acl \
  --verbose \
  --file="$STAGING_DUMP"
chmod 600 "$STAGING_DUMP"
[[ -s "$STAGING_DUMP" ]] || die "Staging backup is empty. Refusing to restore."
sha256sum "$STAGING_DUMP" > "$STAGING_DUMP.sha256"
chmod 600 "$STAGING_DUMP.sha256"
log "Staging pre-sync backup saved: $STAGING_DUMP"

log "Restoring production dump into staging..."
# --clean drops objects represented in the dump before recreating them.
# --single-transaction ensures restore changes roll back if a restore step fails.
pg_restore \
  --dbname="$STAGING_DATABASE_URL" \
  --clean \
  --if-exists \
  --no-owner \
  --no-acl \
  --exit-on-error \
  --single-transaction \
  --verbose \
  "$PROD_DUMP"

log "Running post-restore connectivity check..."
psql "$STAGING_DATABASE_URL" -X -v ON_ERROR_STOP=1 -Atqc 'SELECT current_database(), current_user, now()' \
  | while IFS='|' read -r db user ts; do log "Staging is reachable: database=$db user=$user"; done

log "SUCCESS: Production database objects/data have been restored to staging."
log "Production dump: $PROD_DUMP"
log "Staging rollback backup: $STAGING_DUMP"

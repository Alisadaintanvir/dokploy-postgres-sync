# Dokploy PostgreSQL: Production -> Staging sync

Manual, one-way full database-content sync using PostgreSQL custom-format dumps.

## Files

- `sync-prod-to-staging.sh` — sync script.
- `.env.sync.example` — environment variable template.

## Requirements

Run from a machine/container that can reach both Dokploy PostgreSQL endpoints. Install PostgreSQL client tools (`pg_dump`, `pg_restore`, `psql`) and `gzip`/`sha256sum` (typically provided by coreutils).

Use client tools compatible with your PostgreSQL server version. `pg_dump` must not be older than the production server major version. Ideally use the same major version as your Dokploy PostgreSQL image.

## Setup

```bash
cp .env.sync.example .env.sync
chmod 600 .env.sync
nano .env.sync
chmod 700 sync-prod-to-staging.sh
```

Set the two connection URLs. In Dokploy, use the database's reachable host/port or a private network endpoint accessible from the machine running this script. Do not expose PostgreSQL publicly just for this task if a private network/VPN/SSH tunnel is available. URL-encode special characters in credentials. Keep `.env.sync` and `backups/` out of Git:

```bash
printf '\n.env.sync\nbackups/\n' >> .gitignore
```

## Run

```bash
./sync-prod-to-staging.sh
```

The script:

1. Checks both database connections and refuses identical host/database identities.
2. Requires you to type `SYNC-PRODUCTION-TO-STAGING`.
3. Dumps production to a timestamped custom-format file.
4. Dumps staging to a timestamped pre-sync rollback file.
5. Restores the production dump into staging using `pg_restore --clean --if-exists --single-transaction`.
6. Retains both dumps and SHA-256 checksum files under `./backups/`.

To choose a different environment file or backup directory:

```bash
ENV_FILE=/secure/path/.env.sync BACKUP_DIR=/secure/path/pg-backups ./sync-prod-to-staging.sh
```

## Important scope and safety notes

- Direction is hard-coded: production is only read; staging is the restore target.
- This is a database dump/restore, not a Dokploy volume copy.
- `pg_dump` covers one database. It does not copy cluster-wide roles or tablespaces. Create required roles/extensions on staging separately where needed.
- `--clean` drops/recreates objects represented in the production dump. Staging-only objects not present in the dump may remain. For a truly pristine database replacement, use a separate, carefully reviewed drop/recreate-database procedure with a maintenance connection; do not casually add `DROP DATABASE` to this script.
- The script does not anonymize production data. Staging will contain production customer/user data. Restrict access, backups, and retention accordingly; anonymize sensitive data if staging users do not need it.
- Large databases need sufficient local disk for both dumps. Keep backups encrypted at rest and define a retention policy.
- Run this from a trusted host. Do not commit `.env.sync`, dumps, or checksums to Git.
- Test first with a disposable staging database. Confirm your PostgreSQL major version and required extensions before the first production sync.

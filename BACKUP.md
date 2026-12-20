# Backup and restore

This stack owns three things on disk that cannot be regenerated: the uploaded
genomics files, the stack's configuration and the JBrowse2 configuration.
`scripts/backup-files.sh` backs them up. The databases (Keycloak and the
genomics MySQL database) and Elasticsearch belong to emobase-infra; see its
`BACKUP.md` and back them up there.

## What is backed up

| Included | Why |
| --- | --- |
| `PUBLIC_DATA_DIR` (default `data/public`): the genomics uploads, one folder per data version | The original GFF, FASTA, orthology and track files. Everything searchable and every JBrowse2 and BLAST database is rebuilt from them. |
| `.env`, `compose*.yml`, `nginx/`, `blast/` | Secrets and the settings of this stack. The `.env` cannot be regenerated. |
| The JBrowse2 `config.json` | Default session, gene links and text-search settings. Rebuilding it from the uploads loses edits made after upload. |

Not included, because the upload jobs rebuild them from the uploads: the
`jbrowse2-data` volume (tracks, text indexes) and the `blast-data` volume.

## Back up

```bash
cd portal
./scripts/backup-files.sh
```

Each run writes `backups/files/YYYY-MM-DD/` with `data-public/`, `config/` and
`jbrowse-config.json`. Files are copied with `rsync` and hardlinked to the
previous run's copy, so a run costs only what changed, yet every dated folder
is complete on its own and can be restored alone. The newest 5 folders are kept
(`--keep N` or `BACKUP_KEEP_FILES`). The run fails if a copy fails, if the
config cannot be read from the running `genomicsworker-1`, or if `config.json`
is not valid JSON.

The uploads change only when an admin uploads a data version, so weekly is
enough. Run it by hand after an upload or before a migration. Install the
weekly job (Sunday 03:30, the server's time zone) as the user that owns the
checkout:

```bash
./scripts/install-backup-cron.sh                      # install or update
./scripts/install-backup-cron.sh --schedule "30 4 * * 0"
./scripts/install-backup-cron.sh --print              # show only
./scripts/install-backup-cron.sh --remove
```

It is safe to run again: it replaces its own entry, adopts one added by hand and
leaves every other crontab line alone. To get failures by mail, add a
`MAILTO=you@example.org` line with `crontab -e`.

For a second copy on another machine, set
`BACKUP_RSYNC_TARGET=user@host:/path` in `.env` (key-based SSH). The files
folder is copied to `<target>/portal-files/` with its hardlinks kept.

## Restore

1. Stop the stack: `docker compose down`.
2. Put the uploads back (the containers write them as root, so use `sudo`):

   ```bash
   sudo rsync -a --delete backups/files/DATE/data-public/ data/public/
   ```

3. Restore configuration if needed: copy `backups/files/DATE/config/env.backup`
   to `.env` (mode 600), and the compose files and `nginx/` from
   `config/`.
4. Start the stack and restore the databases and Elasticsearch from
   emobase-infra.
5. Put the JBrowse2 config back into the volume while the stack is up:

   ```bash
   docker compose cp backups/files/DATE/jbrowse-config.json genomicsworker-1:/web/data/config.json
   ```

   If the JBrowse2 data volume is empty (a new server), re-run the upload jobs
   first so the track files exist, then restore this file.

Restore a backup on a scratch machine now and then to be sure it works.

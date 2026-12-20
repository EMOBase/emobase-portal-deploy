#!/usr/bin/env bash
# Back up what only this portal stack holds on disk and cannot regenerate.
#
# Usage:
#   ./scripts/backup-files.sh [--dir DIR] [--keep N]
#
# Each run writes <backup dir>/files/YYYY-MM-DD/ with
#   data-public/         $PUBLIC_DATA_DIR: the genomics uploads (the original
#                        GFF/FASTA/orthology/track files) and anything else
#                        published for download
#   config/              .env (mode 600), compose files, nginx/ and blast/
#   jbrowse-config.json  the JBrowse2 config (default session, track links and
#                        text-search settings), read from the running worker
# Files are copied with rsync and hardlinked to the previous run's copy, so a
# run costs only what changed, yet every folder is complete on its own.
#
# Not included, on purpose: the databases and Elasticsearch (emobase-infra owns
# and backs those up) and the JBrowse2 data and BLAST databases, which the
# upload jobs rebuild from data-public/.
#
# The newest --keep folders are kept (default 5: about a month of weekly runs).
# Settings (flags win over the environment, which wins over .env):
#   BACKUP_DIR           default ./backups
#   BACKUP_KEEP_FILES    default 5
#   BACKUP_RSYNC_TARGET  optional user@host:/path; the files folder is copied
#                        there (hardlinks kept) after a successful run
#
# Exit status is non-zero on any failure, so cron mails the output (set MAILTO).

set -euo pipefail

cd "$(dirname "$0")/.."
PORTAL_DIR=$PWD

log() { printf '%s %s\n' "$(date '+%F %T')" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }

[[ -f .env ]] || die ".env not found. Run ./init.sh first."
command -v rsync >/dev/null || die "rsync is required"

read_env_value() {
  local file="$1" key="$2" value
  value=$(grep -E "^${key}=" "$file" | tail -n1 | cut -d= -f2- | tr -d '\r' || true)
  value=${value#\"}; value=${value%\"}
  value=${value#\'}; value=${value%\'}
  printf '%s\n' "$value"
}
setting() { # name default
  local v="${!1:-}"
  [[ -n "$v" ]] || v=$(read_env_value .env "$1")
  printf '%s\n' "${v:-$2}"
}

BACKUP_DIR=$(setting BACKUP_DIR "$PORTAL_DIR/backups")
KEEP=$(setting BACKUP_KEEP_FILES 5)
RSYNC_TARGET=$(setting BACKUP_RSYNC_TARGET "")
DATA_DIR=$(setting PUBLIC_DATA_DIR ./data/public)
[[ "$DATA_DIR" = /* ]] || DATA_DIR="$PORTAL_DIR/${DATA_DIR#./}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dir) BACKUP_DIR="${2:?--dir needs a value}"; shift 2 ;;
    --keep) KEEP="${2:?--keep needs a value}"; shift 2 ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done
[[ "$KEEP" =~ ^[1-9][0-9]*$ ]] || die "--keep must be a positive number"
[[ -d "$DATA_DIR" ]] || die "PUBLIC_DATA_DIR $DATA_DIR does not exist"

umask 077
ROOT="$BACKUP_DIR/files"
mkdir -p "$ROOT"
ROOT=$(cd "$ROOT" && pwd)
TODAY=$(date +%F)

# One run at a time.
LOCK="$ROOT/.lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  other=$(cat "$LOCK/pid" 2>/dev/null || true)
  if [[ -n "$other" ]] && kill -0 "$other" 2>/dev/null; then
    die "another file backup is running (pid $other)"
  fi
  log "removing a stale lock from pid ${other:-unknown}"
  rm -rf "$LOCK"; mkdir "$LOCK"
fi
echo $$ > "$LOCK/pid"
WORK="$ROOT/.${TODAY}.partial"
cleanup() {
  local rc=$?
  rm -rf "$LOCK" "$WORK"
  if [[ $rc -ne 0 ]]; then log "FILE BACKUP FAILED (exit $rc)" >&2; fi
}
trap cleanup EXIT
rm -rf "$WORK"; mkdir -p "$WORK/config"

# rsync -a without owner/group: the uploads belong to root (the containers run
# as root) and a normal user cannot preserve that, nor needs to. Exit 24 means
# a file vanished while copying (an upload finished or was removed): fine.
RSYNC_OPTS=(-rlptH --no-owner --no-group)
run_rsync() {
  local rc=0
  rsync "${RSYNC_OPTS[@]}" "$@" || rc=$?
  if [[ $rc -eq 24 ]]; then log "note: some files vanished while copying (normal during an upload)"; return 0; fi
  return $rc
}

# The newest earlier folder that holds a copy is the hardlink base.
PREV=""
for d in $(find "$ROOT" -maxdepth 1 -type d -name '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' ! -name "$TODAY" -exec basename {} \; | sort -r); do
  if [[ -d "$ROOT/$d/data-public" ]]; then PREV=$d; break; fi
done
LINK=()
[[ -z "$PREV" ]] || { LINK=(--link-dest="$ROOT/$PREV/data-public"); log "hardlinking unchanged files to $PREV"; }

# --- Published data and uploads ------------------------------------------------
log "data-public: copying $DATA_DIR"
mkdir -p "$WORK/data-public"
run_rsync "${LINK[@]+"${LINK[@]}"}" "$DATA_DIR/" "$WORK/data-public/" || die "rsync of $DATA_DIR failed"
# Nothing may be missing: a second dry run lists any file that differs.
missing=$(rsync "${RSYNC_OPTS[@]}" -n --itemize-changes --out-format='%n' "$DATA_DIR/" "$WORK/data-public/" 2>/dev/null | grep -vE '/$|^\.' | head -n 3 || true)
[[ -z "$missing" ]] || log "note: files changed during the copy and are picked up next run: $(tr '\n' ' ' <<<"$missing")"
files=$(find "$WORK/data-public" -type f | wc -l | tr -d ' ')
size=$(du -sh "$WORK/data-public" | cut -f1)
log "data-public: ok, $files files, $size (hardlinked files cost no extra space)"

# --- Configuration ---------------------------------------------------------------
cp .env "$WORK/config/env.backup"; chmod 600 "$WORK/config/env.backup"
for f in compose.yml compose.local.yml; do [[ ! -f "$f" ]] || cp "$f" "$WORK/config/"; done
for d in nginx blast; do [[ ! -d "$d" ]] || run_rsync "$d" "$WORK/config/" || die "could not copy $d/"; done
log "config: ok"

# --- JBrowse2 config -------------------------------------------------------------
# Writers take /web/data/.jbrowse-config.lock before editing config.json, so
# read it under a shared lock to never see a half-written file.
if docker compose ps --status running --services 2>/dev/null | grep -qx genomicsworker-1; then
  docker compose exec -T genomicsworker-1 sh -c \
    'flock -s -w 60 /web/data/.jbrowse-config.lock cat /web/data/config.json' > "$WORK/jbrowse-config.json" \
    || die "could not read the JBrowse2 config.json from genomicsworker-1"
  grep -q '"assemblies"' "$WORK/jbrowse-config.json" || die "the JBrowse2 config.json read back empty or incomplete"
  if command -v python3 >/dev/null; then
    python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$WORK/jbrowse-config.json" \
      || die "the JBrowse2 config.json is not valid JSON"
  fi
  log "jbrowse config: ok, $(wc -c < "$WORK/jbrowse-config.json" | tr -d ' ') bytes"
else
  die "genomicsworker-1 is not running, so the JBrowse2 config.json cannot be read (start the stack and run again)"
fi

# --- Publish -----------------------------------------------------------------------
DEST="$ROOT/$TODAY"
[[ ! -d "$DEST" ]] || rm -rf "$DEST"
mv "$WORK" "$DEST"
log "wrote $DEST"

# --- Retention ---------------------------------------------------------------------
old=$(find "$ROOT" -maxdepth 1 -type d -name '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' -exec basename {} \; | sort -r | tail -n +"$((KEEP + 1))")
for d in $old; do rm -rf "${ROOT:?}/$d"; log "retention: removed $d"; done

# --- Off-host copy -----------------------------------------------------------------
if [[ -n "$RSYNC_TARGET" ]]; then
  log "rsync: copying to $RSYNC_TARGET"
  rsync -aH --delete --exclude '.lock' --exclude '.*.partial' "$ROOT/" "$RSYNC_TARGET/portal-files/" \
    || die "rsync to $RSYNC_TARGET failed"
  log "rsync: ok"
else
  log "note: BACKUP_RSYNC_TARGET is not set, so these backups exist only on this server"
fi
log "file backup finished"

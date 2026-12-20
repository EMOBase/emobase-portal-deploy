#!/usr/bin/env bash
# Install, show or remove the cron job that runs backup-files.sh of this checkout.
#
# Usage:
#   ./scripts/install-backup-cron.sh                       # install (or update)
#   ./scripts/install-backup-cron.sh --schedule "30 3 * * 0"
#   ./scripts/install-backup-cron.sh --print               # show, change nothing
#   ./scripts/install-backup-cron.sh --remove
#
# Default schedule: 30 3 * * 0 (weekly, Sunday), in the server's time zone.
# It edits the crontab of the user running it, so run it as the user that owns
# this checkout. Running it again replaces the entry instead of adding another,
# and it adopts a line added by hand earlier. Other crontab lines are untouched.
# Failures are mailed by cron only if MAILTO is set in the crontab; add that
# line yourself with `crontab -e`.

set -euo pipefail

cd "$(dirname "$0")/.."
DIR=$PWD
[[ "$DIR" != *[[:space:]]* ]] || { echo "ERROR: the path $DIR contains a space, which cron cannot run" >&2; exit 1; }

SCHEDULE="30 3 * * 0"
MARK="# emobase-backup:portal"
CMD="cd $DIR && ./scripts/backup-files.sh"
LOG="backups/backup-files.log"
ACTION=install

while [[ $# -gt 0 ]]; do
  case "$1" in
    --schedule) SCHEDULE="${2:?--schedule needs a value}"; shift 2 ;;
    --print) ACTION=print; shift ;;
    --remove) ACTION=remove; shift ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "ERROR: unknown argument: $1 (see --help)" >&2; exit 1 ;;
  esac
done

command -v crontab >/dev/null || { echo "ERROR: crontab is not installed" >&2; exit 1; }
[[ -x ./scripts/backup-files.sh ]] || { echo "ERROR: ./scripts/backup-files.sh not found or not executable" >&2; exit 1; }
if [[ "$ACTION" != remove ]] && [[ $(wc -w <<<"$SCHEDULE") -ne 5 ]]; then
  echo "ERROR: --schedule needs the 5 cron fields, for example \"30 3 * * 0\"" >&2; exit 1
fi

current=$(crontab -l 2>/dev/null || true)

# Drop this job's earlier entry: the marked pair, a bare line running this
# checkout's script, and the comment an earlier manual install left above it.
stripped=$(awk -v mark="$MARK" -v cmd="$CMD" '
  skip > 0 { skip--; next }
  $0 == mark { skip = 1; next }
  index($0, cmd) { next }
  /^# EMOBase weekly file backup/ { next }
  { print }' <<<"$current")

if [[ "$ACTION" == remove ]]; then
  new="$stripped"
else
  mkdir -p backups
  new="${stripped:+$stripped
}$MARK
$SCHEDULE $CMD >> $LOG 2>&1"
fi

if [[ "$ACTION" == print ]]; then
  printf '%s\n' "$new"; exit 0
fi
printf '%s\n' "$new" | crontab -
if [[ "$ACTION" == remove ]]; then echo "removed the portal backup job"; else echo "installed:"; printf '  %s\n' "$SCHEDULE $CMD >> $LOG 2>&1"; fi

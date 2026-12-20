#!/bin/sh
# usage: pg_backup.sh dump|push
set -eu

PG_DB="app"
BACKUP_ROOT="/backups"
REMOTE_USER="pgbackup"
REMOTE_HOST="91.228.146.50"
REMOTE_PATH="/home/pgbackup"
SSH_KEY="/ssh/BACKUP_SSH_KEY"
SSH_OPTS="-i ${SSH_KEY} -o UserKnownHostsFile=/tmp/known_hosts -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10"

DAILY_KEEP=7      # days
WEEKLY_KEEP=4     # weeks (Sundays)
MONTHLY_KEEP=6    # months (1st of month)

DATE="$(date +%F)"
DOW="$(date +%u)"                # 1=Mon ... 7=Sun
DOM="$(date +%d)"

TIER="daily"
if [ "$DOW" = "7" ]; then
  TIER="weekly"
fi
if [ "$DOM" = "01" ]; then
  TIER="monthly"
fi

DEST_DIR="${BACKUP_ROOT}/${TIER}"
FILENAME="${PG_DB}_${DATE}.dump.gz"
TMP_PATH="${DEST_DIR}/${FILENAME}.tmp"
FINAL_PATH="${DEST_DIR}/${FILENAME}"

if [ "$1" = "dump" ]; then
  mkdir -p "${BACKUP_ROOT}/daily" "${BACKUP_ROOT}/weekly" "${BACKUP_ROOT}/monthly"

  # -Fc: custom format, compressed internally + supports pg_restore -j parallel restore
  # --no-owner / --no-acl: avoids role-mismatch headaches restoring onto a different server
  # PGHOST, PGUSER, PGPASSWORD come from the pod env
  pg_dump -d "$PG_DB" -Fc --no-owner --no-acl | gzip > "$TMP_PATH"

  mv "$TMP_PATH" "$FINAL_PATH"

  find "${BACKUP_ROOT}/daily"   -name '*.dump.gz' -mtime +"$DAILY_KEEP"          -delete
  find "${BACKUP_ROOT}/weekly"  -name '*.dump.gz' -mtime +$((WEEKLY_KEEP * 7))   -delete
  find "${BACKUP_ROOT}/monthly" -name '*.dump.gz' -mtime +$((MONTHLY_KEEP * 31)) -delete
  exit 0
fi

# ---- push to remote (local dump on the PVC survives a network/remote outage) ----
# NOTE: destination is intentionally just "host:" with nothing after the colon.
# rrsync on the remote side already pins the root via command="...rrsync /home/pgbackup/"
# in authorized_keys, so an absolute REMOTE_PATH here would double up (rrsync prepends
# its own root to whatever path the client sends).
if rsync -az \
  -e "ssh ${SSH_OPTS}" \
  --relative \
  "${BACKUP_ROOT}/./${TIER}/${FILENAME}" \
  "${REMOTE_USER}@${REMOTE_HOST}:"; then
  RSYNC_OK=1
else
  RSYNC_OK=0
  echo "[$(date -Iseconds)] WARNING: rsync to ${REMOTE_HOST} failed, local dump kept at ${FINAL_PATH}" >&2
fi

# ---- mirror retention on remote (only if this run's push actually succeeded) ----
if [ "$RSYNC_OK" = "1" ]; then
  # shellcheck disable=SC2086
  if ! ssh $SSH_OPTS "${REMOTE_USER}@${REMOTE_HOST}" \
    "find ${REMOTE_PATH}/daily   -name '*.dump.gz' -mtime +${DAILY_KEEP}          -delete; \
     find ${REMOTE_PATH}/weekly  -name '*.dump.gz' -mtime +$((WEEKLY_KEEP * 7))   -delete; \
     find ${REMOTE_PATH}/monthly -name '*.dump.gz' -mtime +$((MONTHLY_KEEP * 31)) -delete"; then
    echo "[$(date -Iseconds)] WARNING: remote retention cleanup failed on ${REMOTE_HOST}" >&2
  fi
  echo "[$(date -Iseconds)] backup ok: ${TIER}/${FILENAME} (pushed to ${REMOTE_HOST})"
else
  echo "[$(date -Iseconds)] backup ok locally, push FAILED: ${TIER}/${FILENAME}" >&2
  exit 1
fi

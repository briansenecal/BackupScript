#!/usr/bin/env bash
# EmberMind Docker Backup Script (tolerates rsync 23/24, extra excludes, cloud env set)
# Local snapshots + optional dual cloud copies (Google Drive + OneDrive)
# Verbose screen logging toggle via VERBOSE=1
# Read optional parameter (or default)
set -euo pipefail

export RCLONE_CONFIG="/home/kingbrian/.config/rclone/rclone.conf"

# prevent multiple overlapping runs
exec 9>/var/lock/backup_stack.lock
flock -n 9 || { echo "[backup] Already running, exiting."; exit 0; }


###############################################################################
# =============================== CONFIG ======================================
###############################################################################
HOSTNAME="$(hostname)"
# ---- Paths ----
STACK_ROOT="/opt/${STACK}-stack"                 # Your stack root (compose/.env/configs live under here)
BACKUP_ROOT="/mnt/backups/${HOSTNAME}"          # Local snapshots go here (use a disk that's NOT your OS SSD)
WORKDIR=$(mktemp -d /tmp/backup_stack.XXXXXX)
LOGDIR="/var/log/backups"


LOGFILE="$LOGDIR/${STACK}_stack.log"
ERRFILE="$LOGDIR/${STACK}_stack.err.log"
RCLONE_LOG_FILE="$LOGDIR/${STACK}_rclone.log"
# Cleanup
cleanup() {
    rm -rf "$WORKDIR"
    log "[cleanup] removed temp dir: $WORKDIR"
}

on_error() {
    error "[error] backup failed at line $LINENO"
    cleanup
}

on_interrupt() {
    log "[interrupt] backup aborted by user (Ctrl+C)"
    cleanup
}

trap cleanup EXIT
trap on_error ERR
trap on_interrupt INT
trap cleanup TERM

# ---- Exclusions for rsync (skip caches/logs that bloat backups) ----
# Split string into array
read -r -a RSYNC_EXCLUDES <<< "$RSYNC_EXCLUDES"


# ---- Performance niceness ----
IONICE="ionice -c2 -n7"
NICE="nice -n 10"

###############################################################################
# ============================ INTERNALS ======================================
###############################################################################

DATE_STAMP="$(date +'%Y-%m-%d_%H-%M-%S')"
SNAP_DIR="${BACKUP_ROOT}/${DATE_STAMP}"


# rclone flags (toggle --progress by VERBOSE)
RCLONE_FLAGS_BASE=(--fast-list --transfers 4 --checkers 8 --retries 5 --low-level-retries 10 --log-level INFO --log-file "${RCLONE_LOG_FILE}")
if [[ "${VERBOSE}" -eq 1 ]]; then
  RCLONE_FLAGS=("${RCLONE_FLAGS_BASE[@]}" --progress)
else
  RCLONE_FLAGS=("${RCLONE_FLAGS_BASE[@]}")
fi

# rsync flags (toggle progress by VERBOSE)
RSYNC_FLAGS=(-a --delete --partial)
if [[ "${VERBOSE}" -eq 1 ]]; then
  RSYNC_FLAGS+=("--info=stats2,progress2")
fi

# Banner logger
log() {
    echo "$(date '+%F %T') ==> $*" >> "$LOGFILE"
}
error() {
    echo "$(date '+%F %T') [ERROR] $*" | tee -a "$LOGFILE" >> "$ERRFILE"
}



# rsync wrapper: treat exit 23/24 as warnings (files changed/vanished)
run_rsync() {
  local src="$1" dest="$2"; shift 2
  if ! ${IONICE} ${NICE} rsync "${RSYNC_FLAGS[@]}" "${RSYNC_EXCLUDES[@]}" "$@" "${src}/" "${dest}/"; then
    rc=$?
    if [[ "$rc" -eq 23 || "$rc" -eq 24 ]]; then
      echo "[warn] rsync completed with partial transfer (code $rc); continuing"
    else
      echo "[error] rsync failed (code $rc)"; exit "$rc"
    fi
  fi
}

###############################################################################
# ============================== PRECHECKS ====================================
###############################################################################

# Ensure base dirs
mkdir -p "${SNAP_DIR}"
mkdir -p "$LOGDIR"

log "Starting backup at ${DATE_STAMP}"
log "Stack root: ${STACK_ROOT}"
log "Snapshot dir: ${SNAP_DIR}"

# Previous snapshot (for hard-link dedupe)
PREV_SNAP="$(ls -1dt "${BACKUP_ROOT}"/[0-9]* 2>/dev/null | grep -v "${DATE_STAMP}" | head -1 || true)"


log "Backing up..."

run_rsync "${STACK_ROOT}/" "${dest}" "${LINK_OPT[@]}"
done < <(find "${STACK_ROOT}" -type d -name "config" -print0)

###############################################################################
# ============================== DATABASES ====================================
###############################################################################

mkdir -p "${SNAP_DIR}/db_dumps"
# MySQL/MariaDB
if [[ -n "${MYSQL_CONTAINER}" ]] && docker ps --format '{{.Names}}' | grep -qx "${MYSQL_CONTAINER}"; then
  log "Dumping MySQL/MariaDB from container '${MYSQL_CONTAINER}'"
  docker exec "${MYSQL_CONTAINER}" sh -c 'mysqldump -u'"${MYSQL_USER}"' -p"$MYSQL_ROOT_PASSWORD" --all-databases' \
    | gzip > "${SNAP_DIR}/db_dumps/mysql_all.sql.gz" || echo "[warn] MySQL dump failed"
else
  log "MySQL/MariaDB: skipped (container not present)"
fi

# Postgres
if [[ -n "${POSTGRES_CONTAINER}" ]] && docker ps --format '{{.Names}}' | grep -qx "${POSTGRES_CONTAINER}"; then
  log "Dumping Postgres from container '${POSTGRES_CONTAINER}'"
  docker exec -e PGPASSWORD="${PGPASSWORD:-}" "${POSTGRES_CONTAINER}" \
    pg_dumpall -U "${POSTGRES_USER}" | gzip > "${SNAP_DIR}/db_dumps/pg_all.sql.gz" || echo "[warn] Postgres dump failed"
else
  log "Postgres: skipped (container not present)"
fi

###############################################################################
# ================================ MANIFEST ===================================
###############################################################################

log "Writing manifest"
{
  echo "date=${DATE_STAMP}"
  echo "host=${HOSTNAME_DIR}"
  echo "stack_root=${STACK_ROOT}"
  echo "docker_ps=$(docker ps --format '{{.Names}} ({{.Image}}) {{.Status}}' | sort)"
} > "${SNAP_DIR}/manifest.txt"

###############################################################################
# ================================ RETENTION ==================================
###############################################################################

log "Pruning old snapshots (keeping ${RETENTION})"
cd "${BACKUP_ROOT}"
ls -1dt */ 2>/dev/null | tail -n +$((RETENTION+1)) | xargs -r -I{} rm -rf "{}"
###############################################################################
# =============================== CLOUD COPIES ================================
###############################################################################

ARCHIVE="${BACKUP_ROOT}/${DATE_STAMP}.tar.gz"

log "Creating compressed archive for cloud upload"
tar -czf "${ARCHIVE}" -C "${BACKUP_ROOT}" "${DATE_STAMP}"

# Google Drive (short-term / daily)
if [[ "${UPLOAD_GDRIVE}" -eq 1 ]]; then
  if command -v rclone >/dev/null 2>&1; then
    log "Uploading archive to Google Drive (${GDRIVE_REMOTE})"
    rclone copy "${ARCHIVE}" "${GDRIVE_REMOTE}:EmberBeacon-backups/${HOSTNAME_DIR}/" "${RCLONE_FLAGS[@]}" \
      || echo "[warn] rclone upload to Google Drive failed"
  else
    echo "[warn] rclone not found; skipping Google Drive upload"
  fi
else
  log "Google Drive upload disabled"
fi

# OneDrive (archive / longer-term)
if [[ "${UPLOAD_ONEDRIVE}" -eq 1 ]]; then
  if command -v rclone >/dev/null 2>&1; then
    log "Uploading archive to OneDrive (${ONEDRIVE_REMOTE})"
    rclone copy "${ARCHIVE}" "${ONEDRIVE_REMOTE}:EmberBeacon-backups/${HOSTNAME_DIR}/" "${RCLONE_FLAGS[@]}" \
      || echo "[warn] rclone upload to OneDrive failed"
  else
    echo "[warn] rclone not found; skipping OneDrive upload"
  fi
else
  log "OneDrive upload disabled"
fi

# Remove local archive after successful upload
log "Cleaning up local archive"
rm -f "${ARCHIVE}"


###############################################################################
# ================================== DONE =====================================
###############################################################################

log "Backup complete: ${SNAP_DIR}"

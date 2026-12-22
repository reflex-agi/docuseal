#!/usr/bin/env bash
set -euo pipefail

# DocuSeal encrypted backup script (SQLite online backup + uploads + docuseal.env)
# Uploads to private Azure Blob Storage using the VM's managed identity.

PREFIX="${1:-daily}"
LOCAL_KEEP_PATH="${2:-}"

DATA_DIR="/opt/docuseal/docuseal"
AGE_KEY_FILE="/etc/docuseal-backup.agekey"
STORAGE_ACCOUNT="stdocusealbak719fb8"
CONTAINER_NAME="docuseal-backups"
LOG_FILE="/var/log/docuseal/backup.log"

mkdir -p "$(dirname "$LOG_FILE")"

log() {
  local level="$1"
  shift
  local msg
  msg="$(date -u '+%Y-%m-%dT%H:%M:%SZ') [$level] [backup:$PREFIX] $*"
  echo "$msg" | tee -a "$LOG_FILE" >&2
  if [ "$level" = "ERROR" ]; then
    logger -t docuseal-backup -p user.err "$*" || true
  else
    logger -t docuseal-backup -p user.info "$*" || true
  fi
}

on_error() {
  local exit_code=$?
  log "ERROR" "Backup failed with exit code $exit_code at line $1"
  exit "$exit_code"
}
trap 'on_error $LINENO' ERR

if [ ! -f "$AGE_KEY_FILE" ]; then
  log "ERROR" "Encryption key $AGE_KEY_FILE not found"
  exit 1
fi

if [ ! -d "$DATA_DIR" ]; then
  log "ERROR" "Data directory $DATA_DIR not found"
  exit 1
fi

TIMESTAMP="$(date -u '+%Y%m%dT%H%M%SZ')"
BLOB_NAME="${PREFIX}-${TIMESTAMP}.tar.gz.age"
WORK_DIR="$(mktemp -d /tmp/docuseal-backup.XXXXXX)"
trap 'rm -rf "$WORK_DIR"' EXIT

STAGE_DIR="$WORK_DIR/docuseal"
mkdir -p "$STAGE_DIR"

log "INFO" "Starting $PREFIX backup ($BLOB_NAME)"

# 1. SQLite online backup (safe while DocuSeal is running)
if [ -f "$DATA_DIR/db.sqlite3" ]; then
  sqlite3 "$DATA_DIR/db.sqlite3" ".timeout 10000" ".backup '$STAGE_DIR/db.sqlite3'"
  INTEGRITY="$(sqlite3 "$STAGE_DIR/db.sqlite3" "PRAGMA integrity_check;")"
  if [ "$INTEGRITY" != "ok" ]; then
    log "ERROR" "SQLite integrity check failed: $INTEGRITY"
    exit 1
  fi
else
  log "INFO" "No db.sqlite3 yet (first boot before initialization); backing up remaining files"
fi

# 2. Copy docuseal.env, uploads/storage, and any other files except live SQLite files
tar -C "$DATA_DIR" \
  --exclude='db.sqlite3' \
  --exclude='db.sqlite3-wal' \
  --exclude='db.sqlite3-shm' \
  -cf - . | tar -C "$STAGE_DIR" -xf -

# 3. Archive and encrypt with age using public recipient derived from keyfile
RECIPIENT="$(age-keygen -y "$AGE_KEY_FILE")"
ARCHIVE_ENC="$WORK_DIR/$BLOB_NAME"
tar -C "$WORK_DIR" -czf - docuseal | age -r "$RECIPIENT" -o "$ARCHIVE_ENC"

if [ -n "$LOCAL_KEEP_PATH" ]; then
  cp "$ARCHIVE_ENC" "$LOCAL_KEEP_PATH"
  chmod 600 "$LOCAL_KEEP_PATH"
fi

# 4. Acquire access token from Azure IMDS (system-assigned managed identity)
TOKEN="$(curl -fsS -H "Metadata: true" \
  "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=https://storage.azure.com/" \
  | jq -r '.access_token')"

if [ -z "$TOKEN" ] || [ "$TOKEN" = "null" ]; then
  log "ERROR" "Failed to acquire managed identity token from IMDS"
  exit 1
fi

# 5. Upload encrypted backup to private Azure Blob container
BLOB_URL="https://${STORAGE_ACCOUNT}.blob.core.windows.net/${CONTAINER_NAME}/${BLOB_NAME}"
HTTP_CODE="$(curl -sS -o /dev/null -w '%{http_code}' -X PUT \
  -H "Authorization: Bearer ${TOKEN}" \
  -H "x-ms-version: 2021-08-06" \
  -H "x-ms-blob-type: BlockBlob" \
  -H "Content-Type: application/octet-stream" \
  --data-binary "@${ARCHIVE_ENC}" \
  "$BLOB_URL")"

if [ "$HTTP_CODE" != "201" ]; then
  log "ERROR" "Azure Blob upload failed with HTTP $HTTP_CODE"
  exit 1
fi

SIZE_BYTES="$(stat -c%s "$ARCHIVE_ENC")"
log "INFO" "Backup succeeded: $BLOB_NAME ($SIZE_BYTES bytes) uploaded to $STORAGE_ACCOUNT/$CONTAINER_NAME"
echo "$BLOB_NAME"

#!/usr/bin/env bash
set -euo pipefail

# DocuSeal backup restore helper.
# Usage:
#   restore.sh --test <blob-name-or-local-file> [image-ref]
#   restore.sh --in-place <blob-name-or-local-file>

MODE="${1:-}"
SOURCE="${2:-}"
IMAGE_REF="${3:-}"

AGE_KEY_FILE="/etc/docuseal-backup.agekey"
STORAGE_ACCOUNT="stdocusealbak719fb8"
CONTAINER_NAME="docuseal-backups"

if [ -z "$MODE" ] || [ -z "$SOURCE" ]; then
  echo "Usage: $0 [--test|--in-place] <blob-name-or-local-file> [image-ref]" >&2
  exit 1
fi

WORK_DIR="$(mktemp -d /tmp/docuseal-restore.XXXXXX)"
trap 'rm -rf "$WORK_DIR"' EXIT

ENC_FILE="$WORK_DIR/backup.tar.gz.age"
if [ -f "$SOURCE" ]; then
  cp "$SOURCE" "$ENC_FILE"
else
  TOKEN="$(curl -fsS -H "Metadata: true" \
    "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=https://storage.azure.com/" \
    | jq -r '.access_token')"
  curl -fsS \
    -H "Authorization: Bearer ${TOKEN}" \
    -H "x-ms-version: 2021-08-06" \
    "https://${STORAGE_ACCOUNT}.blob.core.windows.net/${CONTAINER_NAME}/${SOURCE}" \
    -o "$ENC_FILE"
fi

age -d -i "$AGE_KEY_FILE" "$ENC_FILE" | tar -C "$WORK_DIR" -xzf -

if [ ! -d "$WORK_DIR/docuseal" ]; then
  echo "ERROR: Restored archive missing docuseal/ directory" >&2
  exit 1
fi

if [ -f "$WORK_DIR/docuseal/db.sqlite3" ]; then
  INTEGRITY="$(sqlite3 "$WORK_DIR/docuseal/db.sqlite3" "PRAGMA integrity_check;")"
  if [ "$INTEGRITY" != "ok" ]; then
    echo "ERROR: Restored SQLite DB failed integrity check: $INTEGRITY" >&2
    exit 1
  fi
  echo "SQLite integrity_check: ok"
fi

if [ "$MODE" = "--test" ]; then
  if [ -z "$IMAGE_REF" ]; then
    # shellcheck disable=SC1091
    source /opt/docuseal/.env
    IMAGE_REF="$DOCUSEAL_IMAGE"
  fi
  TEST_CONTAINER="docuseal-restore-test"
  docker rm -f "$TEST_CONTAINER" >/dev/null 2>&1 || true
  docker run -d \
    --name "$TEST_CONTAINER" \
    -p 127.0.0.1:3999:3000 \
    -v "$WORK_DIR/docuseal:/data/docuseal" \
    "$IMAGE_REF" >/dev/null

  OK=0
  for _ in $(seq 1 30); do
    if curl -fsS http://127.0.0.1:3999/up >/dev/null 2>&1; then
      OK=1
      break
    fi
    sleep 2
  done

  docker rm -f "$TEST_CONTAINER" >/dev/null 2>&1 || true

  if [ "$OK" != "1" ]; then
    echo "ERROR: Restore test container failed /up health check" >&2
    exit 1
  fi
  echo "Restore test succeeded on non-public 127.0.0.1:3999 and temporary container was removed."
elif [ "$MODE" = "--in-place" ]; then
  echo "Restoring /opt/docuseal/docuseal in place..."
  cd /opt/docuseal
  docker compose stop app
  rm -rf /opt/docuseal/docuseal.prev-restore
  mv /opt/docuseal/docuseal /opt/docuseal/docuseal.prev-restore
  mv "$WORK_DIR/docuseal" /opt/docuseal/docuseal
  chown -R azureuser:azureuser /opt/docuseal/docuseal || true
  docker compose up -d app
  echo "In-place restore complete. Previous data kept at /opt/docuseal/docuseal.prev-restore until you remove it."
else
  echo "Unknown mode: $MODE" >&2
  exit 1
fi

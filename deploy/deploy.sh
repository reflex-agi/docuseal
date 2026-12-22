#!/usr/bin/env bash
set -euo pipefail

# DocuSeal deployment script with pre-deploy backup, local health check,
# and automatic rollback (image + Compose/Caddy + DB if migrations ran).
# Usage: deploy.sh <image-ref> [healthcheck-path]

IMAGE_REF="${1:?Usage: deploy.sh <image-ref> [healthcheck-path]}"
HEALTHCHECK_PATH="${2:-/up}"

DEPLOY_DIR="/opt/docuseal"
DATA_DIR="$DEPLOY_DIR/docuseal"
ROLLBACK_DIR="$DEPLOY_DIR/.rollback"
LOG_FILE="/var/log/docuseal/deploy.log"

mkdir -p "$DEPLOY_DIR" "$DATA_DIR" "$ROLLBACK_DIR" "$(dirname "$LOG_FILE")"

log() {
  local level="$1"
  shift
  echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') [$level] [deploy] $*" | tee -a "$LOG_FILE"
}

get_schema_version() {
  if [ -f "$DATA_DIR/db.sqlite3" ]; then
    sqlite3 "$DATA_DIR/db.sqlite3" "SELECT COALESCE(MAX(version), '') FROM schema_migrations;" 2>/dev/null || echo ""
  else
    echo ""
  fi
}

check_health() {
  local path="$1"
  local attempts=45
  for i in $(seq 1 "$attempts"); do
    local state
    state="$(docker inspect -f '{{.State.Running}}' docuseal-app 2>/dev/null || echo "false")"
    if [ "$state" = "true" ]; then
      local app_ip
      app_ip="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' docuseal-app 2>/dev/null || true)"
      if [ -n "$app_ip" ]; then
        local code
        code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 "http://${app_ip}:3000${path}" || echo "000")"
        if [ "$code" = "200" ]; then
          log "INFO" "Health check passed (HTTP 200 on ${path}) at attempt ${i}"
          return 0
        fi
      fi
    fi
    sleep 2
  done
  log "ERROR" "Health check failed after ${attempts} attempts on ${path}"
  return 1
}

log "INFO" "Starting deployment of ${IMAGE_REF}"

# 1. Capture previous state for rollback
PREV_IMAGE=""
if [ -f "$DEPLOY_DIR/.env" ]; then
  PREV_IMAGE="$(grep -E '^DOCUSEAL_IMAGE=' "$DEPLOY_DIR/.env" | cut -d= -f2- || true)"
fi
PREV_SCHEMA="$(get_schema_version)"

[ -f "$DEPLOY_DIR/docker-compose.yml" ] && cp "$DEPLOY_DIR/docker-compose.yml" "$ROLLBACK_DIR/docker-compose.yml.prev"
[ -f "$DEPLOY_DIR/Caddyfile" ] && cp "$DEPLOY_DIR/Caddyfile" "$ROLLBACK_DIR/Caddyfile.prev"

# 2. Take pre-deploy backup (uploaded to Azure Blob + local encrypted copy for rollback)
PREDEPLOY_LOCAL="$ROLLBACK_DIR/predeploy.tar.gz.age"
rm -f "$PREDEPLOY_LOCAL"
"$DEPLOY_DIR/scripts/backup.sh" predeploy "$PREDEPLOY_LOCAL"

# 3. Install staged Compose and Caddyfile if present
if [ -f "$DEPLOY_DIR/.staged/docker-compose.yml" ]; then
  cp "$DEPLOY_DIR/.staged/docker-compose.yml" "$DEPLOY_DIR/docker-compose.yml"
fi
if [ -f "$DEPLOY_DIR/.staged/Caddyfile" ]; then
  cp "$DEPLOY_DIR/.staged/Caddyfile" "$DEPLOY_DIR/Caddyfile"
fi

# 4. Pull exact SHA image and restart
log "INFO" "Pulling ${IMAGE_REF}"
docker pull "$IMAGE_REF"

echo "DOCUSEAL_IMAGE=${IMAGE_REF}" > "$DEPLOY_DIR/.env"
chmod 644 "$DEPLOY_DIR/.env"

cd "$DEPLOY_DIR"
docker compose up -d --remove-orphans

# 5. Local health check
if check_health "$HEALTHCHECK_PATH"; then
  log "INFO" "Deployment succeeded: ${IMAGE_REF}"
  rm -f "$PREDEPLOY_LOCAL"
  # Prune old images beyond recent ones without touching running containers
  docker image prune -f >/dev/null 2>&1 || true
  exit 0
fi

# 6. Automatic rollback on health check failure
log "ERROR" "Deployment failed health check; initiating automatic rollback"
docker logs --tail 50 docuseal-app 2>&1 | tee -a "$LOG_FILE" || true

NEW_SCHEMA="$(get_schema_version)"
if [ "$NEW_SCHEMA" != "$PREV_SCHEMA" ] && [ -f "$PREDEPLOY_LOCAL" ]; then
  log "WARN" "Database migrations ran (${PREV_SCHEMA} -> ${NEW_SCHEMA}); restoring pre-deploy backup"
  "$DEPLOY_DIR/scripts/restore.sh" --in-place "$PREDEPLOY_LOCAL"
fi

if [ -n "$PREV_IMAGE" ]; then
  log "INFO" "Restoring previous image: ${PREV_IMAGE}"
  [ -f "$ROLLBACK_DIR/docker-compose.yml.prev" ] && cp "$ROLLBACK_DIR/docker-compose.yml.prev" "$DEPLOY_DIR/docker-compose.yml"
  [ -f "$ROLLBACK_DIR/Caddyfile.prev" ] && cp "$ROLLBACK_DIR/Caddyfile.prev" "$DEPLOY_DIR/Caddyfile"
  echo "DOCUSEAL_IMAGE=${PREV_IMAGE}" > "$DEPLOY_DIR/.env"
  cd "$DEPLOY_DIR"
  docker compose up -d --remove-orphans
  if check_health "/up"; then
    log "INFO" "Rollback to ${PREV_IMAGE} succeeded and is healthy"
  else
    log "ERROR" "CRITICAL: Rollback to ${PREV_IMAGE} also failed health check!"
  fi
else
  log "WARN" "No previous image recorded (initial deploy); leaving container stopped"
  cd "$DEPLOY_DIR"
  docker compose stop app || true
fi

exit 1

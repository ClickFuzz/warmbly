#!/usr/bin/env bash
# deploy.sh — called on the VPS by the clickfuzz-deploy workflow via SSH.
# Environment variables expected (passed by SSH env-forwarding):
#   SHA               — exact commit SHA to deploy (also used as image tag)
#   IMAGE_PREFIX      — e.g. ghcr.io/clickfuzz/warmbly
#   GHCR_USER         — GitHub username for docker login
#   GHCR_PULL_TOKEN   — GitHub PAT with read:packages scope
set -euo pipefail

SHA="${SHA:?SHA env var required}"
IMAGE_PREFIX="${IMAGE_PREFIX:-ghcr.io/clickfuzz/warmbly}"
DEPLOY_DIR="/opt/warmbly"
COMPOSE_FILE="${DEPLOY_DIR}/deploy/clickfuzz/docker-compose.yml"
PROJECT="warmbly"
STATE_FILE="${DEPLOY_DIR}/.last-deployed-sha"
BACKUP_DIR="${DEPLOY_DIR}/backups"

log() { echo "[deploy] $*"; }

# ── 1. Authenticate ──────────────────────────────────────────────────────────
log "Logging in to GHCR as ${GHCR_USER}"
echo "${GHCR_PULL_TOKEN}" | docker login ghcr.io -u "${GHCR_USER}" --password-stdin

# ── 2. Record current SHA for rollback ───────────────────────────────────────
PREV_SHA=""
if [ -f "$STATE_FILE" ]; then
  PREV_SHA=$(cat "$STATE_FILE")
  log "Current deployed SHA: ${PREV_SHA:-none}"
fi

# ── 3. Pre-deploy backup ─────────────────────────────────────────────────────
mkdir -p "$BACKUP_DIR"
BACKUP_FILE="${BACKUP_DIR}/pre-deploy-$(date -u +%Y%m%d-%H%M%S).sql.gz"
log "Backing up database → ${BACKUP_FILE}"
docker compose -p "$PROJECT" -f "$COMPOSE_FILE" exec -T postgres \
  pg_dump -U warmbly warmbly | gzip > "$BACKUP_FILE"
log "Backup complete: $(du -sh "$BACKUP_FILE" | cut -f1)"

# ── 4. Pull new images ───────────────────────────────────────────────────────
# Pull every service image for this SHA. web/admin/cli are built only at
# release tag time, so they may not exist for every commit SHA; fall back
# gracefully (they will keep running their previous image).
CORE_SERVICES=(backend consumer worker forms portal updater tracking realtime)
FRONTEND_SERVICES=(web admin)

log "Pulling core service images at ${SHA}"
for svc in "${CORE_SERVICES[@]}"; do
  docker pull "${IMAGE_PREFIX}/${svc}:${SHA}"
done

for svc in "${FRONTEND_SERVICES[@]}"; do
  if docker pull "${IMAGE_PREFIX}/${svc}:${SHA}" 2>/dev/null; then
    log "Pulled frontend image: ${svc}:${SHA}"
  else
    log "No new image for ${svc} at ${SHA} — keeping current"
  fi
done

# ── 5. Run migrations ────────────────────────────────────────────────────────
# Run as a one-shot before restarting the backend so we know migrations succeed
# before we take the backend down. The backend also runs migrations on startup,
# but failing here stops the deploy before anything is disrupted.
log "Running database migrations"
WARMBLY_TAG="$SHA" WARMBLY_IMAGE_PREFIX="$IMAGE_PREFIX" \
  docker compose -p "$PROJECT" -f "$COMPOSE_FILE" run --rm \
  --no-deps backend /app/migrate
log "Migrations complete"

# ── 6. Update running containers ─────────────────────────────────────────────
log "Updating containers to ${SHA}"
WARMBLY_TAG="$SHA" WARMBLY_IMAGE_PREFIX="$IMAGE_PREFIX" \
  docker compose -p "$PROJECT" -f "$COMPOSE_FILE" up -d \
  --no-build --pull never \
  postgres redis nats \
  backend consumer worker tracking realtime forms portal web admin

# ── 7. Health checks ─────────────────────────────────────────────────────────
log "Waiting for services to become healthy"
sleep 15

HEALTH_OK=true
declare -A HEALTH_ENDPOINTS=(
  [backend]="http://localhost:8080/health"
  [tracking]="http://localhost:3000/health"
  [forms]="http://localhost:8090/health"
  [web]="http://localhost:5173/config.js"
)

for svc in "${!HEALTH_ENDPOINTS[@]}"; do
  url="${HEALTH_ENDPOINTS[$svc]}"
  if curl -fsS --max-time 10 "$url" > /dev/null; then
    log "✓ ${svc} healthy"
  else
    log "✗ ${svc} health check FAILED: ${url}"
    HEALTH_OK=false
  fi
done

if [ "$HEALTH_OK" = "false" ]; then
  log "Health checks failed. Recording deploy failure."
  # Leave SHA unchanged — we do NOT auto-rollback here because the reviewer
  # must decide whether to roll back images or restore the database too.
  echo "DEPLOY FAILED — to roll back run:"
  if [ -n "$PREV_SHA" ]; then
    echo "  WARMBLY_TAG=${PREV_SHA} WARMBLY_IMAGE_PREFIX=${IMAGE_PREFIX} \\"
    echo "    docker compose -p ${PROJECT} -f ${COMPOSE_FILE} up -d --no-build"
    echo "  # If migrations are not safely reversible, also restore the DB:"
    echo "  zcat ${BACKUP_FILE} | docker compose -p ${PROJECT} -f ${COMPOSE_FILE} exec -T postgres psql -U warmbly warmbly"
  fi
  exit 1
fi

# ── 8. Record success ────────────────────────────────────────────────────────
echo "$SHA" > "$STATE_FILE"
log "Deploy complete: ${SHA}"
log "Backup retained at: ${BACKUP_FILE}"
# Prune backups older than 14 days
find "$BACKUP_DIR" -name "pre-deploy-*.sql.gz" -mtime +14 -delete

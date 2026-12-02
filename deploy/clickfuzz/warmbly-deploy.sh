#!/usr/bin/env bash
# warmbly-deploy.sh — root-owned deploy script for the ClickFuzz VPS.
#
# Invoked exclusively via the CI deploy key's SSH forced command:
#   command="sudo -n /usr/local/sbin/warmbly-deploy",no-port-forwarding,...
#
# Reads a manifest from stdin — one line per service:
#   service ghcr.io/clickfuzz/warmbly/service@sha256:<64-hex>
#
# Accepts no arguments and no environment variables from the caller.
# All configuration is hardcoded or read from files the CI key cannot modify.
set -euo pipefail

DEPLOY_DIR="/opt/warmbly"
COMPOSE_FILE="${DEPLOY_DIR}/docker-compose.yml"
OVERRIDE_FILE="${DEPLOY_DIR}/docker-compose.override.yml"
PIN_FILE="${DEPLOY_DIR}/deploy/clickfuzz/image-pin.yml"
PREV_PIN_FILE="${DEPLOY_DIR}/deploy/clickfuzz/image-pin.prev.yml"
PROJECT="warmbly"
BACKUP_DIR="${DEPLOY_DIR}/backups"
GHCR_CONFIG="/etc/warmbly-deploy/ghcr-token"

log()  { echo "[warmbly-deploy] $*"; }
die()  { echo "[warmbly-deploy] ERROR: $*" >&2; exit 1; }

# ── 0. Save stdin to a temp file ─────────────────────────────────────────────
# Stdin is the manifest piped from the CI runner.  Save it now so subsequent
# commands that also read stdin (psql, docker exec -i) don't consume it.
TMPDIR_LOCAL=$(mktemp -d)
trap 'rm -rf "$TMPDIR_LOCAL"' EXIT
MANIFEST_FILE="${TMPDIR_LOCAL}/manifest.txt"
cat > "$MANIFEST_FILE"

# ── 1. Parse and validate manifest ───────────────────────────────────────────
log "Parsing image manifest"
declare -A SERVICE_IMAGES   # service → image@sha256:digest

while IFS=' ' read -r svc img || [[ -n "$svc" ]]; do
    [[ -z "$svc" ]] && continue
    # Each line must match: word  ghcr.io/<org>/warmbly/<word>@sha256:<64 hex>
    if ! printf '%s %s\n' "$svc" "$img" | \
        grep -qE '^[a-z]+ ghcr\.io/[a-z0-9_-]+/warmbly/[a-z0-9_-]+@sha256:[0-9a-f]{64}$'
    then
        die "Invalid manifest line: ${svc} ${img}"
    fi
    SERVICE_IMAGES["$svc"]="$img"
done < "$MANIFEST_FILE"

[[ ${#SERVICE_IMAGES[@]} -eq 0 ]] && die "Empty manifest — nothing to deploy"

SERVICES_TO_UPDATE=("${!SERVICE_IMAGES[@]}")
log "Services to update: ${SERVICES_TO_UPDATE[*]}"

# ── 2. Authenticate to GHCR ──────────────────────────────────────────────────
[[ -r "$GHCR_CONFIG" ]] || die "GHCR config not found: ${GHCR_CONFIG}"
GHCR_USER=$(grep -m1 '^GHCR_USER=' "$GHCR_CONFIG" | cut -d= -f2-)
GHCR_TOKEN=$(grep -m1 '^GHCR_TOKEN=' "$GHCR_CONFIG" | cut -d= -f2-)
[[ -n "$GHCR_USER" && -n "$GHCR_TOKEN" ]] \
    || die "GHCR_USER or GHCR_TOKEN missing from ${GHCR_CONFIG}"

echo "${GHCR_TOKEN}" | docker login ghcr.io -u "${GHCR_USER}" --password-stdin
log "Authenticated to GHCR as ${GHCR_USER}"

# ── 3. Snapshot running state ────────────────────────────────────────────────
log "Snapshotting running containers"
mkdir -p "${DEPLOY_DIR}/deploy/clickfuzz"
SNAPSHOT_FILE="${DEPLOY_DIR}/deploy/clickfuzz/snapshot-$(date -u +%Y%m%d-%H%M%S).txt"
docker compose -p "$PROJECT" -f "$COMPOSE_FILE" ps > "$SNAPSHOT_FILE" 2>&1 || true
log "Snapshot: ${SNAPSHOT_FILE}"

# Keep the previous image-pin.yml for rollback
if [[ -f "$PIN_FILE" ]]; then
    cp "$PIN_FILE" "$PREV_PIN_FILE"
    log "Previous image-pin.yml saved → ${PREV_PIN_FILE}"
fi

# ── 4. Pre-deploy Postgres backup ────────────────────────────────────────────
mkdir -p "$BACKUP_DIR"
BACKUP_TS=$(date -u +%Y%m%d-%H%M%S)
BACKUP_FILE="${BACKUP_DIR}/pre-deploy-${BACKUP_TS}.sql.gz"
log "Backing up Postgres → ${BACKUP_FILE}"
docker compose -p "$PROJECT" -f "$COMPOSE_FILE" exec -T postgres \
    pg_dump -U warmbly warmbly | gzip > "$BACKUP_FILE"
log "Backup complete: $(du -sh "$BACKUP_FILE" | cut -f1)"

# ── 5. Isolated migration rehearsal ─────────────────────────────────────────
# Spin up an ephemeral Postgres, restore the backup, run /app/migrate from the
# new backend image.  No production volumes, no outbound mail workers.
# If this step fails the script aborts before touching the live database.
BACKEND_IMAGE="${SERVICE_IMAGES[backend]:-}"

if [[ -n "$BACKEND_IMAGE" ]]; then
    log "Pulling new backend image for migration rehearsal"
    docker pull "$BACKEND_IMAGE"

    REHEARSAL_NET="warmbly-rehearsal-$$"
    REHEARSAL_PG="warmbly-rehearsal-pg-$$"

    # Read POSTGRES_PASSWORD from .env (strip optional surrounding quotes)
    POSTGRES_PASSWORD=$(grep -m1 '^POSTGRES_PASSWORD=' "${DEPLOY_DIR}/.env" \
        | cut -d= -f2- | sed "s/^['\"]//; s/['\"]$//")
    [[ -n "$POSTGRES_PASSWORD" ]] \
        || die "POSTGRES_PASSWORD not found in ${DEPLOY_DIR}/.env"

    cleanup_rehearsal() {
        docker rm -f "$REHEARSAL_PG" 2>/dev/null || true
        docker network rm "$REHEARSAL_NET" 2>/dev/null || true
    }
    trap 'cleanup_rehearsal; rm -rf "$TMPDIR_LOCAL"' EXIT

    log "Creating rehearsal network and Postgres container"
    docker network create "$REHEARSAL_NET"
    docker run -d \
        --name "$REHEARSAL_PG" \
        --network "$REHEARSAL_NET" \
        -e POSTGRES_USER=warmbly \
        -e "POSTGRES_PASSWORD=${POSTGRES_PASSWORD}" \
        -e POSTGRES_DB=warmbly \
        postgres:16-alpine \
        postgres -c max_locks_per_transaction=256

    log "Waiting for rehearsal Postgres to be ready (up to 60 s)"
    for i in $(seq 1 30); do
        docker exec "$REHEARSAL_PG" pg_isready -U warmbly -d warmbly \
            > /dev/null 2>&1 && break
        sleep 2
    done
    docker exec "$REHEARSAL_PG" pg_isready -U warmbly -d warmbly \
        || die "Rehearsal Postgres did not become ready"

    log "Restoring backup into rehearsal DB"
    zcat "$BACKUP_FILE" \
        | docker exec -i "$REHEARSAL_PG" psql -U warmbly -d warmbly -q

    log "Running migrations against rehearsal DB"
    REHEARSAL_DB_URL="postgres://warmbly:${POSTGRES_PASSWORD}@${REHEARSAL_PG}:5432/warmbly?sslmode=disable"
    docker run --rm \
        --network "$REHEARSAL_NET" \
        -e "PRIMARY_DB=${REHEARSAL_DB_URL}" \
        "$BACKEND_IMAGE" /app/migrate
    log "Migration rehearsal passed"

    cleanup_rehearsal
    # Restore the simpler EXIT trap
    trap 'rm -rf "$TMPDIR_LOCAL"' EXIT
else
    log "No backend image in manifest — skipping migration rehearsal"
fi

# ── 6. Pull all images ───────────────────────────────────────────────────────
log "Pulling service images"
for svc in "${!SERVICE_IMAGES[@]}"; do
    docker pull "${SERVICE_IMAGES[$svc]}"
    log "  ${svc}: ${SERVICE_IMAGES[$svc]}"
done

# ── 7. Write image-pin.yml ───────────────────────────────────────────────────
# This third Compose file overrides the image: field for each updated service.
# It is merged after docker-compose.yml and docker-compose.override.yml, so the
# pinned digest always wins over ${WARMBLY_TAG} in .env.
#
# For the backend service we also suppress the stock Warmbly updater:
#   UPDATER_URL=none         — backend never calls the updater HTTP endpoint;
#                              the update-now button disappears from the UI
#   UPDATE_CHECK_ENABLED=false — backend stops polling GitHub for release notes;
#                              the new-version badge disappears from the UI
# The updater container keeps running but stays inert (it is demand-driven only;
# it never self-triggers).
mkdir -p "$(dirname "$PIN_FILE")"
{
    echo "# Auto-generated by warmbly-deploy.sh — do not edit by hand"
    echo "# $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "services:"
    for svc in "${!SERVICE_IMAGES[@]}"; do
        echo "  ${svc}:"
        echo "    image: ${SERVICE_IMAGES[$svc]}"
        if [[ "$svc" == "backend" ]]; then
            echo "    environment:"
            echo "      UPDATER_URL: none"
            echo "      UPDATE_CHECK_ENABLED: \"false\""
        fi
    done
} > "$PIN_FILE"
log "Written image-pin.yml"

# ── 8. Update running containers ─────────────────────────────────────────────
log "Applying updated images to running stack"

COMPOSE_CMD=(docker compose -p "$PROJECT" -f "$COMPOSE_FILE")
[[ -f "$OVERRIDE_FILE" ]] && COMPOSE_CMD+=(-f "$OVERRIDE_FILE")
COMPOSE_CMD+=(-f "$PIN_FILE")

"${COMPOSE_CMD[@]}" up -d --no-build --pull never "${SERVICES_TO_UPDATE[@]}"

# ── 9. Health checks ─────────────────────────────────────────────────────────
log "Waiting 15 s for containers to start"
sleep 15

HEALTH_OK=true
declare -A HEALTH_ENDPOINTS=(
    [backend]="http://localhost:8080/health"
    [tracking]="http://localhost:3000/health"
    [forms]="http://localhost:8090/health"
    [realtime]="http://localhost:4000/health"
)

for svc in "${!HEALTH_ENDPOINTS[@]}"; do
    # Only check services that were actually updated this run
    [[ -n "${SERVICE_IMAGES[$svc]+x}" ]] || continue
    url="${HEALTH_ENDPOINTS[$svc]}"
    if curl -fsS --max-time 10 "$url" > /dev/null 2>&1; then
        log "✓ ${svc} healthy"
    else
        log "✗ ${svc} health check FAILED: ${url}"
        HEALTH_OK=false
    fi
done

if [[ "$HEALTH_OK" = "false" ]]; then
    log "Health checks failed. Deploy is NOT recorded as successful."
    echo ""
    echo "=== ROLLBACK INSTRUCTIONS ==="
    echo ""
    if [[ -f "$PREV_PIN_FILE" ]]; then
        echo "Option 1 — image-only rollback (safe when migrations are additive only):"
        echo ""
        echo "  cp ${PREV_PIN_FILE} ${PIN_FILE}"
        echo "  docker compose -p ${PROJECT} -f ${COMPOSE_FILE} \\"
        if [[ -f "$OVERRIDE_FILE" ]]; then
            echo "    -f ${OVERRIDE_FILE} \\"
        fi
        echo "    -f ${PIN_FILE} \\"
        echo "    up -d --no-build --pull never"
        echo ""
        echo "Option 2 — also restore the database (required for destructive migrations):"
        echo ""
        echo "  zcat ${BACKUP_FILE} \\"
        echo "    | docker compose -p ${PROJECT} -f ${COMPOSE_FILE} \\"
        echo "        exec -T postgres psql -U warmbly -d warmbly"
    else
        # First deployment: no previous pin file exists.
        # Remove the new pin file and restart with the original two-file stack;
        # this brings back the images at ${WARMBLY_TAG} from .env.
        echo "First deployment — remove the pin file to restore stock images:"
        echo ""
        echo "  rm ${PIN_FILE}"
        echo "  docker compose -p ${PROJECT} -f ${COMPOSE_FILE} \\"
        if [[ -f "$OVERRIDE_FILE" ]]; then
            echo "    -f ${OVERRIDE_FILE} \\"
        fi
        echo "    up -d"
        echo ""
        echo "If migrations may have altered data, also restore the pre-deploy backup:"
        echo ""
        echo "  zcat ${BACKUP_FILE} \\"
        echo "    | docker compose -p ${PROJECT} -f ${COMPOSE_FILE} \\"
        echo "        exec -T postgres psql -U warmbly -d warmbly"
    fi
    echo ""
    echo "=== END ROLLBACK ==="
    exit 1
fi

# ── 10. Record success ───────────────────────────────────────────────────────
log "Deploy complete."
log "Backup retained at: ${BACKUP_FILE}"

# Prune pre-deploy backups older than 14 days
find "$BACKUP_DIR" -name "pre-deploy-*.sql.gz" -mtime +14 -delete

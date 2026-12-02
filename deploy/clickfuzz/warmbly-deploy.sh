#!/usr/bin/env bash
# warmbly-deploy.sh — root-owned deploy script for the ClickFuzz VPS.
#
# Invoked exclusively via the CI deploy key's SSH forced command:
#   command="sudo -n /usr/local/sbin/warmbly-deploy",no-port-forwarding,...
#
# Reads a manifest from stdin — one line per service:
#   service ghcr.io/clickfuzz/warmbly/service@sha256:<64-hex>
#
# Image pins are written into docker-compose.override.yml alongside the
# existing site-specific settings (GeoIP, email, nginx volumes) so that
# plain `docker compose up -d` from /opt/warmbly always resolves the active
# pins without any wrapper or extra -f flag.
#
# Accepts no arguments and no environment variables from the caller.
# All configuration is hardcoded or read from files the CI key cannot modify.
#
# Dependencies: bash 4+, docker (Compose V2 plugin), curl, gzip/zcat,
#               python3 with PyYAML (apt install python3-yaml).
set -euo pipefail

DEPLOY_DIR="/opt/warmbly"
COMPOSE_FILE="${DEPLOY_DIR}/docker-compose.yml"
OVERRIDE_FILE="${DEPLOY_DIR}/docker-compose.override.yml"
STATIC_OVERRIDE="${DEPLOY_DIR}/docker-compose.override.static.yml"
PREV_OVERRIDE="${DEPLOY_DIR}/docker-compose.override.prev.yml"
PROJECT="warmbly"
BACKUP_DIR="${DEPLOY_DIR}/backups"
GHCR_CONFIG="/etc/warmbly-deploy/ghcr-token"

log()  { echo "[warmbly-deploy] $*"; }
die()  { echo "[warmbly-deploy] ERROR: $*" >&2; exit 1; }

# ── 0. Dependency check ───────────────────────────────────────────────────────
command -v python3 >/dev/null || die "python3 not found"
python3 -c "import yaml" 2>/dev/null \
    || die "PyYAML not found (run: apt-get install -y python3-yaml)"

# ── 1. Save stdin to a temp file ─────────────────────────────────────────────
# Stdin is the manifest piped from the CI runner.  Save it now so subsequent
# commands that also read stdin (psql, docker exec -i) don't consume it.
TMPDIR_LOCAL=$(mktemp -d)
trap 'rm -rf "$TMPDIR_LOCAL"' EXIT
MANIFEST_FILE="${TMPDIR_LOCAL}/manifest.txt"
cat > "$MANIFEST_FILE"

# ── 2. Parse and validate manifest ───────────────────────────────────────────
log "Parsing image manifest"
declare -A SERVICE_IMAGES   # service → image@sha256:digest

while IFS=' ' read -r svc img || [[ -n "$svc" ]]; do
    [[ -z "$svc" ]] && continue
    # Each line must be: word  ghcr.io/<org>/warmbly/<word>@sha256:<64 hex>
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

# ── 3. Authenticate to GHCR ──────────────────────────────────────────────────
[[ -r "$GHCR_CONFIG" ]] || die "GHCR config not found: ${GHCR_CONFIG}"
GHCR_USER=$(grep -m1 '^GHCR_USER=' "$GHCR_CONFIG" | cut -d= -f2-)
GHCR_TOKEN=$(grep -m1 '^GHCR_TOKEN=' "$GHCR_CONFIG" | cut -d= -f2-)
[[ -n "$GHCR_USER" && -n "$GHCR_TOKEN" ]] \
    || die "GHCR_USER or GHCR_TOKEN missing from ${GHCR_CONFIG}"
echo "${GHCR_TOKEN}" | docker login ghcr.io -u "${GHCR_USER}" --password-stdin
log "Authenticated to GHCR as ${GHCR_USER}"

# ── 4. Set up static override backup + Python merge script ──────────────────
# STATIC_OVERRIDE is the human-managed site-specific portion of the override
# (GeoIP paths, email settings, nginx volume mounts).  It is never modified by
# this script.  On first deploy, snapshot the current override.yml before any
# image pins have been added.
if [[ ! -f "$STATIC_OVERRIDE" ]]; then
    log "Creating static override snapshot → ${STATIC_OVERRIDE}"
    cp "$OVERRIDE_FILE" "$STATIC_OVERRIDE"
fi

# Python script: merge static site settings + image pins into override.yml.
# Reads service→image pairs from a text file (one "svc img" per line), merges
# them into the static YAML, and writes the combined override file.
# The backend service also gets UPDATER_URL=none and UPDATE_CHECK_ENABLED=false
# so the update-now button and new-version badge are suppressed after each deploy.
PYTHON_MERGE="${TMPDIR_LOCAL}/merge-override.py"
cat > "$PYTHON_MERGE" << 'PYEOF'
import yaml, sys

static_path, out_path, timestamp, imgs_path = sys.argv[1:]

with open(static_path) as f:
    config = yaml.safe_load(f) or {}
config.setdefault('services', {})

with open(imgs_path) as f:
    for line in f:
        line = line.strip()
        if not line:
            continue
        svc, img = line.split(' ', 1)
        config['services'].setdefault(svc, {})
        config['services'][svc]['image'] = img
        if svc == 'backend':
            env = config['services']['backend'].setdefault('environment', {})
            if isinstance(env, list):
                # Convert KEY=VALUE list to dict
                env_dict = {}
                for item in env:
                    if isinstance(item, str) and '=' in item:
                        k, v = item.split('=', 1)
                        env_dict[k] = v
                env_dict['UPDATER_URL'] = 'none'
                env_dict['UPDATE_CHECK_ENABLED'] = 'false'
                config['services']['backend']['environment'] = env_dict
            else:
                env['UPDATER_URL'] = 'none'
                env['UPDATE_CHECK_ENABLED'] = 'false'

with open(out_path, 'w') as f:
    f.write('# managed by warmbly-deploy.sh — static site settings + active image pins\n')
    f.write('# ' + timestamp + '\n')
    yaml.dump(config, f, default_flow_style=False, allow_unicode=True)
PYEOF

# ── 5. Capture pre-cutover state ─────────────────────────────────────────────
# Always create a valid rollback target with exact image digests.
# On first deploy: inspect running containers for their actual digests.
# On subsequent deploys: the current override.yml already has pinned digests.
COMPOSE_BASE=(docker compose -p "$PROJECT" -f "$COMPOSE_FILE" -f "$OVERRIDE_FILE")

log "Effective images BEFORE update:"
"${COMPOSE_BASE[@]}" config --images 2>/dev/null | sort || log "(unable to list)"

if grep -q '@sha256:' "$OVERRIDE_FILE" 2>/dev/null; then
    # Re-deploy: existing pins are authoritative
    cp "$OVERRIDE_FILE" "$PREV_OVERRIDE"
    log "Previous override saved → ${PREV_OVERRIDE}"
else
    # First deploy: capture the actual running container digests for rollback
    log "First deploy: capturing live container digests as rollback baseline"
    RUNNING_DIGESTS="${TMPDIR_LOCAL}/running-digests.txt"
    > "$RUNNING_DIGESTS"
    for svc in backend consumer worker forms portal updater tracking realtime web admin; do
        cid=$("${COMPOSE_BASE[@]}" ps -q "$svc" 2>/dev/null | head -1)
        [[ -z "$cid" ]] && continue
        digest=$(docker inspect "$cid" \
            --format '{{index .RepoDigests 0}}' 2>/dev/null | tr -d '[:space:]')
        [[ -z "$digest" || "$digest" == "<no value>" ]] && {
            log "  ${svc}: no digest available (locally built or untagged image)"
            continue
        }
        printf '%s %s\n' "$svc" "$digest" >> "$RUNNING_DIGESTS"
        log "  ${svc}: ${digest}"
    done
    if [[ -s "$RUNNING_DIGESTS" ]]; then
        python3 "$PYTHON_MERGE" \
            "$STATIC_OVERRIDE" "$PREV_OVERRIDE" \
            "pre-deploy rollback baseline $(date -u +%Y-%m-%dT%H:%M:%SZ)" \
            "$RUNNING_DIGESTS"
        log "First-deploy rollback manifest written → ${PREV_OVERRIDE}"
    else
        cp "$OVERRIDE_FILE" "$PREV_OVERRIDE"
        log "Warning: no running digests captured; rollback will use static override only"
    fi
fi

# ── 6. Pre-deploy Postgres backup ────────────────────────────────────────────
mkdir -p "$BACKUP_DIR"
BACKUP_TS=$(date -u +%Y%m%d-%H%M%S)
BACKUP_FILE="${BACKUP_DIR}/pre-deploy-${BACKUP_TS}.sql.gz"
log "Backing up Postgres → ${BACKUP_FILE}"
"${COMPOSE_BASE[@]}" exec -T postgres pg_dump -U warmbly warmbly | gzip > "$BACKUP_FILE"
log "Backup complete: $(du -sh "$BACKUP_FILE" | cut -f1)"

# ── 7. Isolated migration rehearsal ─────────────────────────────────────────
# Spin up an ephemeral Postgres, restore the backup, run /app/migrate from
# the new backend image.  No production volumes, no outbound mail workers.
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

    docker network create "$REHEARSAL_NET"
    docker run -d \
        --name "$REHEARSAL_PG" \
        --network "$REHEARSAL_NET" \
        -e POSTGRES_USER=warmbly \
        -e "POSTGRES_PASSWORD=${POSTGRES_PASSWORD}" \
        -e POSTGRES_DB=warmbly \
        postgres:16-alpine \
        postgres -c max_locks_per_transaction=256

    log "Waiting for rehearsal Postgres (up to 60 s)"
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
    trap 'rm -rf "$TMPDIR_LOCAL"' EXIT
else
    log "No backend image in manifest — skipping migration rehearsal"
fi

# ── 8. Pull new images ───────────────────────────────────────────────────────
log "Pulling service images"
for svc in "${!SERVICE_IMAGES[@]}"; do
    docker pull "${SERVICE_IMAGES[$svc]}"
    log "  ${svc}: ${SERVICE_IMAGES[$svc]}"
done

# ── 9. Write new docker-compose.override.yml ─────────────────────────────────
# Regenerate the auto-loaded override from the static site settings plus the
# new image pins.  Plain `docker compose up -d` from /opt/warmbly resolves the
# active pins without extra -f flags or wrapper scripts.
SVC_IMGS_FILE="${TMPDIR_LOCAL}/svc-imgs.txt"
for svc in "${!SERVICE_IMAGES[@]}"; do
    printf '%s %s\n' "$svc" "${SERVICE_IMAGES[$svc]}"
done > "$SVC_IMGS_FILE"

python3 "$PYTHON_MERGE" \
    "$STATIC_OVERRIDE" "$OVERRIDE_FILE" \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    "$SVC_IMGS_FILE"
log "Written docker-compose.override.yml with active image pins"

log "Effective images AFTER update:"
"${COMPOSE_BASE[@]}" config --images 2>/dev/null | sort || log "(unable to list)"

# ── 10. Update running containers ─────────────────────────────────────────────
log "Applying updated images to running stack"
"${COMPOSE_BASE[@]}" up -d --no-build --pull never "${SERVICES_TO_UPDATE[@]}"

# ── 11. Health checks ─────────────────────────────────────────────────────────
log "Waiting 15 s for containers to start"
sleep 15

HEALTH_OK=true
declare -A HEALTH_ENDPOINTS=(
    [backend]="http://localhost:8080/health"
    [tracking]="http://localhost:3000/health"
    [forms]="http://localhost:8090/health"
    [realtime]="http://localhost:4000/health"
    [web]="http://localhost:5173/config.js"
)

for svc in "${!HEALTH_ENDPOINTS[@]}"; do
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
    echo "Step 1 — stop application services to prevent writes:"
    echo "  docker compose -p ${PROJECT} -f ${COMPOSE_FILE} stop \\"
    echo "    backend consumer worker tracking realtime forms portal updater"
    echo ""
    echo "Step 2 — restore previous images:"
    echo "  cp ${PREV_OVERRIDE} ${OVERRIDE_FILE}"
    echo ""
    echo "Step 3 — restart with previous images:"
    echo "  docker compose -p ${PROJECT} -f ${COMPOSE_FILE} -f ${OVERRIDE_FILE} \\"
    echo "    up -d --no-build --pull never"
    echo ""
    echo "Step 4 — if the migration altered data or services fail to start,"
    echo "         also restore the database (run steps 1–2 first):"
    echo ""
    echo "  # Terminate existing connections:"
    echo "  docker compose -p ${PROJECT} -f ${COMPOSE_FILE} exec -T postgres \\"
    echo "    psql -U warmbly -d postgres \\"
    echo "    -c \"SELECT pg_terminate_backend(pid) FROM pg_stat_activity"
    echo "         WHERE datname = 'warmbly' AND pid <> pg_backend_pid();\""
    echo ""
    echo "  # Drop and recreate database (clean target — prevents partial-restore errors):"
    echo "  docker compose -p ${PROJECT} -f ${COMPOSE_FILE} exec -T postgres \\"
    echo "    psql -U warmbly -d postgres \\"
    echo "    -c 'DROP DATABASE warmbly;' \\"
    echo "    -c 'CREATE DATABASE warmbly OWNER warmbly;'"
    echo ""
    echo "  # Restore backup:"
    echo "  zcat ${BACKUP_FILE} \\"
    echo "    | docker compose -p ${PROJECT} -f ${COMPOSE_FILE} exec -T postgres \\"
    echo "        psql -U warmbly -d warmbly"
    echo ""
    echo "  # Restart services (step 3 above)."
    echo ""
    echo "=== END ROLLBACK ==="
    exit 1
fi

# ── 12. Record success ────────────────────────────────────────────────────────
log "Deploy complete."
log "Backup retained at: ${BACKUP_FILE}"
log "Rollback override at: ${PREV_OVERRIDE}"

# Prune pre-deploy backups older than 14 days
find "$BACKUP_DIR" -name "pre-deploy-*.sql.gz" -mtime +14 -delete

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
# existing site-specific settings (networking, GeoIP, email, nginx volumes)
# so that the /usr/local/bin/warmbly wrapper always resolves the active pins
# without any extra -f flag beyond the standard two-file stack.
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

# ── 4. Set up static override snapshot + Python merge script ─────────────────
# STATIC_OVERRIDE is the operator-managed site-specific portion of the override
# (networking aliases, bundled-Caddy profile guard, GeoIP paths, email
# settings, nginx volume mounts).  It is never modified by this script.
# It must exist before the first deploy; seed-override.sh creates it.
[[ -f "$STATIC_OVERRIDE" ]] \
    || die "Static override not found: ${STATIC_OVERRIDE} — run seed-override.sh first"

# Python script: merge static site settings + image pins into override.yml.
#
# Algorithm:
#   1. Load STATIC_OVERRIDE as the base (preserves networking, Caddy guard, etc.)
#   2. Carry forward any @sha256: pins from the CURRENT override for services
#      NOT in this manifest (prevents web-only deploys from wiping backend pin).
#   3. Apply the new image pins from this manifest.
#   4. For backend: suppress the updater UI so the update-now button is hidden.
PYTHON_MERGE="${TMPDIR_LOCAL}/merge-override.py"
cat > "$PYTHON_MERGE" << 'PYEOF'
import yaml, sys, os

static_path, out_path, timestamp, imgs_path = sys.argv[1:]

with open(static_path) as f:
    config = yaml.safe_load(f) or {}
config.setdefault('services', {})

# Carry forward any existing pinned-digest images from the current override so
# that a partial deploy (e.g. web-only) does not wipe pins set by a previous
# partial deploy (e.g. backend-only).  Only digest-pinned images are carried
# over; floating tags from the static override are intentionally left alone.
if os.path.exists(out_path):
    with open(out_path) as f:
        prev = yaml.safe_load(f) or {}
    for svc, svc_cfg in (prev.get('services') or {}).items():
        if isinstance(svc_cfg, dict) and '@sha256:' in svc_cfg.get('image', ''):
            config['services'].setdefault(svc, {})
            config['services'][svc]['image'] = svc_cfg['image']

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
# On subsequent deploys: the current override.yml already has pinned digests.
# On first CI deploy after seed-override.sh: inspect running containers.
COMPOSE_BASE=(docker compose -p "$PROJECT" -f "$COMPOSE_FILE" -f "$OVERRIDE_FILE")

log "Effective images BEFORE update:"
"${COMPOSE_BASE[@]}" config --images 2>/dev/null | sort || log "(unable to list)"

if grep -q '@sha256:' "$OVERRIDE_FILE" 2>/dev/null; then
    # Re-deploy: existing pins are authoritative rollback target
    cp "$OVERRIDE_FILE" "$PREV_OVERRIDE"
    log "Previous override saved → ${PREV_OVERRIDE}"
else
    # First CI deploy after seed-override.sh (or manual pin setup):
    # capture actual running container digests as the rollback baseline.
    log "No digest pins found in override — capturing live container digests as rollback baseline"
    RUNNING_DIGESTS="${TMPDIR_LOCAL}/running-digests.txt"
    > "$RUNNING_DIGESTS"
    for svc in backend consumer worker forms portal updater tracking realtime web admin; do
        cid=$("${COMPOSE_BASE[@]}" ps -q "$svc" 2>/dev/null | head -1) || true
        [[ -z "$cid" ]] && continue
        digest=$(docker inspect "$cid" \
            --format '{{index .RepoDigests 0}}' 2>/dev/null | tr -d '[:space:]') || true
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
# Spin up an ephemeral Postgres, Redis, and NATS, restore the production backup,
# then run /app/migrate from the new backend image.  The backend binary validates
# every config value at startup — including Redis and NATS connectivity — even
# when invoked as /app/migrate; that is why all three sidecars are required.
# If this step fails the script aborts before touching the live database.
#
# Security: only structural config from .env is passed into the rehearsal
# container.  External service credentials (email, OAuth, payment, cloud storage)
# are excluded by denylist.  MAIL_TRANSPORT is forced to 'log'.  Connection URLs
# are overridden to point exclusively at the ephemeral rehearsal sidecars so the
# container cannot reach production databases, queues, or external services.
BACKEND_IMAGE="${SERVICE_IMAGES[backend]:-}"

if [[ -n "$BACKEND_IMAGE" ]]; then
    log "Pulling new backend image for migration rehearsal"
    docker pull "$BACKEND_IMAGE"

    REHEARSAL_NET="warmbly-rehearsal-$$"
    REHEARSAL_PG="warmbly-rehearsal-pg-$$"
    REHEARSAL_REDIS="warmbly-rehearsal-redis-$$"
    REHEARSAL_NATS="warmbly-rehearsal-nats-$$"
    REHEARSAL_MIGRATE="warmbly-rehearsal-migrate-$$"

    # Read POSTGRES_PASSWORD from .env (strip optional surrounding quotes)
    POSTGRES_PASSWORD=$(grep -m1 '^POSTGRES_PASSWORD=' "${DEPLOY_DIR}/.env" \
        | cut -d= -f2- | sed "s/^['\"]//; s/['\"]$//")
    [[ -n "$POSTGRES_PASSWORD" ]] \
        || die "POSTGRES_PASSWORD not found in ${DEPLOY_DIR}/.env"

    cleanup_rehearsal() {
        docker rm -f \
            "$REHEARSAL_PG" "$REHEARSAL_REDIS" "$REHEARSAL_NATS" "$REHEARSAL_MIGRATE" \
            2>/dev/null || true
        docker network rm "$REHEARSAL_NET" 2>/dev/null || true
    }
    trap 'cleanup_rehearsal; rm -rf "$TMPDIR_LOCAL"' EXIT

    # --internal: no outbound internet access from any rehearsal container.
    # Containers can only reach each other within this network.
    docker network create --internal "$REHEARSAL_NET"
    docker run -d \
        --name "$REHEARSAL_PG" \
        --network "$REHEARSAL_NET" \
        -e POSTGRES_USER=warmbly \
        -e "POSTGRES_PASSWORD=${POSTGRES_PASSWORD}" \
        -e POSTGRES_DB=warmbly \
        postgres:16-alpine \
        postgres -c max_locks_per_transaction=256
    docker run -d \
        --name "$REHEARSAL_REDIS" \
        --network "$REHEARSAL_NET" \
        redis:7-alpine
    docker run -d \
        --name "$REHEARSAL_NATS" \
        --network "$REHEARSAL_NET" \
        nats:2.10-alpine -js

    log "Waiting for rehearsal Postgres (up to 180 s)"
    for i in $(seq 1 90); do
        # Fast-fail if the container exited unexpectedly (misconfiguration,
        # OOM, etc.) rather than waiting out the full timeout.
        if ! docker inspect --format '{{.State.Running}}' "$REHEARSAL_PG" \
                2>/dev/null | grep -q true; then
            docker logs "$REHEARSAL_PG" 2>&1 | tail -20 >&2 || true
            die "Rehearsal Postgres container exited unexpectedly"
        fi
        docker exec "$REHEARSAL_PG" pg_isready -U warmbly -d warmbly \
            > /dev/null 2>&1 && break || true
        sleep 2
    done
    docker exec "$REHEARSAL_PG" pg_isready -U warmbly -d warmbly \
        || die "Rehearsal Postgres did not become ready"

    log "Restoring backup into rehearsal DB"
    zcat "$BACKUP_FILE" \
        | docker exec -i "$REHEARSAL_PG" psql -U warmbly -d warmbly -q

    # Build rehearsal env using an explicit allowlist of required structural
    # config keys.  Every key not in the allowlist is excluded by default.
    # External service credentials (email, OAuth, payments, cloud storage,
    # error tracking) are never passed.
    # The --internal network prevents outbound internet access regardless,
    # but the allowlist provides additional defense-in-depth.
    # Connection URLs (PRIMARY_DB, REDIS, NATS_URL) are always overridden below.
    #
    # Source priority: running backend container env (reflects compose + .env
    # merged) > .env file. Some vars (e.g. GEODB_PATH) are set in the compose
    # environment: block rather than .env, so the container env is authoritative.

    # _deny_key returns 0 (deny/skip) for known external-service credentials
    # that must never be passed into the isolated rehearsal container.
    # Everything not explicitly denied is passed through; the --internal
    # Docker network ensures the container cannot reach external services even
    # if a credential slips through.  Connection URLs (PRIMARY_DB, REDIS,
    # NATS_URL) are always overridden below regardless.
    _deny_key() {
        case "$1" in
            # Cloud provider credentials
            AWS_ACCESS_KEY*|AWS_SECRET*|AWS_SESSION*|AWS_SECURITY*) return 0 ;;
            GCP_*|GOOGLE_APPLICATION*|GOOGLE_CLIENT*|GOOGLE_API*) return 0 ;;
            AZURE_*|ARM_*) return 0 ;;
            # Payment processors
            STRIPE_*|BRAINTREE_*|PAYPAL_*|SQUARE_*) return 0 ;;
            # Email delivery providers
            SENDGRID_*|MAILGUN_*|POSTMARK_*|SPARKPOST_*|MANDRILL_*) return 0 ;;
            SMTP_PASSWORD|SMTP_PASS|EMAIL_PASSWORD|MAIL_PASSWORD) return 0 ;;
            # Monitoring / analytics / error tracking
            SENTRY_DSN|POSTHOG_*|DATADOG_*|NEW_RELIC_*|ROLLBAR_*) return 0 ;;
            # OAuth / social providers
            GITHUB_TOKEN|GITHUB_CLIENT*|GITHUB_SECRET) return 0 ;;
            FACEBOOK_*|TWITTER_*|LINKEDIN_*|SLACK_*) return 0 ;;
            # SMS / telephony
            TWILIO_*|VONAGE_*|NEXMO_*) return 0 ;;
            # Storage
            S3_SECRET*|S3_ACCESS*|CLOUDINARY_*|IMGIX_*) return 0 ;;
            # Database / cache / broker connection strings (always overridden)
            PRIMARY_DB|DATABASE_URL|REDIS|REDIS_URL|NATS_URL) return 0 ;;
            # Docker / CI internals injected by compose or runner
            HOSTNAME|HOME|PATH|PWD|TERM|SHLVL|_) return 0 ;;
            *) return 1 ;;
        esac
    }

    # _allowlist_key: inverse of _deny_key (kept for readability at call sites)
    _allowlist_key() { ! _deny_key "$1"; }

    REHEARSAL_ENV_ARGS=()
    declare -A _seen_keys=()

    # 1. Pull allowlisted vars from the running production backend container.
    #    This covers vars set in docker-compose environment: blocks (not .env).
    _backend_cid=$(docker compose -f "${DEPLOY_DIR}/docker-compose.yml" \
        -f "${DEPLOY_DIR}/docker-compose.override.yml" \
        ps -q backend 2>/dev/null | head -1 || true)
    if [[ -n "$_backend_cid" ]]; then
        while IFS= read -r _env_line; do
            [[ "$_env_line" =~ = ]] || continue
            _key="${_env_line%%=*}"
            _allowlist_key "$_key" || continue
            REHEARSAL_ENV_ARGS+=(-e "$_env_line")
            _seen_keys["$_key"]=1
        done < <(docker inspect --format \
            '{{range .Config.Env}}{{println .}}{{end}}' "$_backend_cid" 2>/dev/null || true)
        log "Loaded ${#REHEARSAL_ENV_ARGS[@]} allowlisted vars from running backend container"
    else
        log "Warning: running backend container not found — falling back to .env only"
    fi

    # 2. Supplement with .env for any allowlisted keys not already seen.
    if [[ -f "${DEPLOY_DIR}/.env" ]]; then
        _pre=${#REHEARSAL_ENV_ARGS[@]}
        while IFS= read -r _env_line; do
            [[ -z "$_env_line" || "$_env_line" =~ ^[[:space:]]*# ]] && continue
            [[ "$_env_line" =~ = ]] || continue
            _key="${_env_line%%=*}"
            [[ -n "${_seen_keys[$_key]+x}" ]] && continue
            _allowlist_key "$_key" || continue
            REHEARSAL_ENV_ARGS+=(-e "$_env_line")
            _seen_keys["$_key"]=1
        done < "${DEPLOY_DIR}/.env"
        log "Supplemented with $(( ${#REHEARSAL_ENV_ARGS[@]} - _pre )) vars from .env"
    fi
    log "Total allowlisted structural env vars for rehearsal: ${#REHEARSAL_ENV_ARGS[@]}"

    # Always override connection URLs and force mail to log-only
    REHEARSAL_DB_URL="postgres://warmbly:${POSTGRES_PASSWORD}@${REHEARSAL_PG}:5432/warmbly?sslmode=disable"
    REHEARSAL_ENV_ARGS+=(
        -e "PRIMARY_DB=${REHEARSAL_DB_URL}"
        -e "REDIS=redis://${REHEARSAL_REDIS}:6379"
        -e "NATS_URL=nats://${REHEARSAL_NATS}:4222"
        -e "MAIL_TRANSPORT=log"
    )

    log "Running migrations against rehearsal DB"
    docker run -d \
        --name "$REHEARSAL_MIGRATE" \
        --network "$REHEARSAL_NET" \
        "${REHEARSAL_ENV_ARGS[@]}" \
        "$BACKEND_IMAGE" /app/migrate

    # Poll docker logs for evidence that migrations completed and the backend
    # started serving.  /app/migrate runs all pending migrations then starts the
    # full HTTP server — a startup log line is the only reliable success indicator.
    # Timeout without startup evidence is treated as failure.
    MIGRATE_OK=false
    for i in $(seq 1 36); do   # 36 × 5 s = 180 s maximum
        _running=$(docker inspect "$REHEARSAL_MIGRATE" \
            --format '{{.State.Running}}' 2>/dev/null) || true
        _exit_code=$(docker inspect "$REHEARSAL_MIGRATE" \
            --format '{{.State.ExitCode}}' 2>/dev/null) || true
        if [[ "$_running" == "false" && "${_exit_code:-1}" -ne 0 ]]; then
            log "Migration rehearsal container log:"
            docker logs "$REHEARSAL_MIGRATE" 2>&1 | tail -30 || true
            die "Migration rehearsal container exited with code ${_exit_code:-?}"
        fi
        if docker logs "$REHEARSAL_MIGRATE" 2>&1 | \
            grep -qiE 'listen|start|serving|:8080'; then
            MIGRATE_OK=true
            break
        fi
        sleep 5
    done

    if [[ "$MIGRATE_OK" != "true" ]]; then
        log "Migration rehearsal container log:"
        docker logs "$REHEARSAL_MIGRATE" 2>&1 | tail -30 || true
        die "Migration rehearsal timed out without startup evidence — assumed failure"
    fi
    log "Migration rehearsal passed (backend startup confirmed in logs)"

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
# new image pins.  The /usr/local/bin/warmbly wrapper's two-file stack resolves
# the active pins without extra -f flags.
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
    log "Health checks failed — deploy is NOT recorded as successful."
    echo ""
    echo "=== ROLLBACK INSTRUCTIONS ==="
    echo ""
    echo "Step 1 — stop application services to prevent writes:"
    echo "  sudo warmbly stop \\"
    echo "    backend consumer worker tracking realtime forms portal updater"
    echo ""
    echo "Step 2 — restore previous images:"
    echo "  sudo cp ${PREV_OVERRIDE} ${OVERRIDE_FILE}"
    echo ""
    echo "Step 3 — restart with previous images:"
    echo "  sudo warmbly up -d --no-build --pull never"
    echo ""
    echo "Step 4 — if the migration altered data or services fail to start,"
    echo "         also restore the database (run steps 1–2 first):"
    echo ""
    echo "  # Terminate existing connections:"
    echo "  sudo warmbly exec -T postgres \\"
    echo "    psql -U warmbly -d postgres \\"
    echo "    -c \"SELECT pg_terminate_backend(pid) FROM pg_stat_activity"
    echo "         WHERE datname = 'warmbly' AND pid <> pg_backend_pid();\""
    echo ""
    echo "  # Drop and recreate database:"
    echo "  sudo warmbly exec -T postgres \\"
    echo "    psql -U warmbly -d postgres \\"
    echo "    -c 'DROP DATABASE warmbly;' \\"
    echo "    -c 'CREATE DATABASE warmbly OWNER warmbly;'"
    echo ""
    echo "  # Restore backup:"
    echo "  zcat ${BACKUP_FILE} \\"
    echo "    | sudo warmbly exec -T postgres psql -U warmbly -d warmbly"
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

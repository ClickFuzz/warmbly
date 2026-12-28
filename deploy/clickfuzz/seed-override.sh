#!/usr/bin/env bash
# seed-override.sh — one-time setup for the ClickFuzz VPS on a new server.
#
# Must be run as root (sudo) on the production VPS, unless --dry-run is used.
#
# What it does:
#   1. Reads /opt/warmbly/migration/running-images.txt as the authoritative
#      production image manifest.
#   2. Identifies the 8 ClickFuzz-built services by ghcr.io/clickfuzz/warmbly/
#      prefix with @sha256: digests and verifies each is accessible in GHCR.
#      Aborts without modifying any config file if any digest is inaccessible.
#   3. Verifies / updates docker-compose.override.static.yml to include:
#      - warmbly-proxy network aliases for all 7 proxy services
#      - bundled-Caddy profile guard with pinned caddy:2-alpine image
#      - Exact infra image versions (admin v0.9.6, realtime v0.9.6, postgres
#        16-alpine, redis 7-alpine, nats 2.10-alpine)
#      Preserves all existing site-specific content.
#   4. Writes a new docker-compose.override.yml from the static config plus
#      the pinned production digests for all 8 ClickFuzz-built services.
#
# Options:
#   --dry-run   Verify registry access and validate merged config; show diffs.
#               Does not write any files.
#
# Services pinned from running-images.txt:
#   ClickFuzz-built (sha256): backend consumer worker forms portal updater tracking web
#   Infra (exact version, in static override): admin realtime caddy postgres redis nats
set -euo pipefail

DEPLOY_DIR="/opt/warmbly"
COMPOSE_FILE="${DEPLOY_DIR}/docker-compose.yml"
OVERRIDE_FILE="${DEPLOY_DIR}/docker-compose.override.yml"
STATIC_OVERRIDE="${DEPLOY_DIR}/docker-compose.override.static.yml"
RUNNING_IMAGES="${DEPLOY_DIR}/migration/running-images.txt"
GHCR_CONFIG="/etc/warmbly-deploy/ghcr-token"
CLICKFUZZ_PREFIX="ghcr.io/clickfuzz/warmbly/"

DRY_RUN=false
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=true ;;
        *) echo "[seed-override] ERROR: unknown argument: $arg" >&2; exit 1 ;;
    esac
done

log()  { echo "[seed-override] $*"; }
warn() { echo "[seed-override] WARNING: $*" >&2; }
die()  { echo "[seed-override] ERROR: $*" >&2; exit 1; }

[[ "$DRY_RUN" == "true" ]] || [[ "$(id -u)" -eq 0 ]] \
    || die "must run as root (sudo $0)"
command -v python3 >/dev/null || die "python3 not found"
python3 -c "import yaml" 2>/dev/null \
    || die "PyYAML not found (apt-get install -y python3-yaml)"

# ── 1. Parse running-images.txt ───────────────────────────────────────────────
# This file is the authoritative production image manifest.  ClickFuzz-built
# services are identified by ghcr.io/clickfuzz/warmbly/ prefix + @sha256:.
# Non-ClickFuzz infra services have other image references (no sha256 required).
[[ -f "$RUNNING_IMAGES" ]] \
    || die "${RUNNING_IMAGES} not found — expected to exist from migration setup"

log "Parsing ${RUNNING_IMAGES}..."
declare -A CLICKFUZZ_PINS   # svc → full image@sha256:digest (ClickFuzz-built)
declare -A INFRA_IMAGES     # svc → image:tag (non-ClickFuzz infra)

while IFS=' ' read -r svc img || [[ -n "$svc" ]]; do
    [[ -z "$svc" ]] && continue
    [[ "$svc" =~ ^# ]] && continue
    if [[ "$img" == "${CLICKFUZZ_PREFIX}"*"@sha256:"* ]]; then
        CLICKFUZZ_PINS["$svc"]="$img"
        log "  ClickFuzz: ${svc}: ${img##*@}"
    else
        INFRA_IMAGES["$svc"]="$img"
        log "  Infra:     ${svc}: ${img}"
    fi
done < "$RUNNING_IMAGES"

REQUIRED_CF_SERVICES=(backend consumer worker forms portal updater tracking web)
MISSING_CF=()
for svc in "${REQUIRED_CF_SERVICES[@]}"; do
    if [[ -z "${CLICKFUZZ_PINS[$svc]+x}" ]]; then
        MISSING_CF+=("$svc")
    fi
done
if [[ ${#MISSING_CF[@]} -gt 0 ]]; then
    die "Required ClickFuzz services missing from running-images.txt: ${MISSING_CF[*]}"
fi
log "All 8 ClickFuzz service digests found in running-images.txt"

# ── 2. Authenticate to GHCR ──────────────────────────────────────────────────
[[ -r "$GHCR_CONFIG" ]] || die "GHCR config not found: ${GHCR_CONFIG}"
GHCR_USER=$(grep -m1 '^GHCR_USER=' "$GHCR_CONFIG" | cut -d= -f2-)
GHCR_TOKEN=$(grep -m1 '^GHCR_TOKEN=' "$GHCR_CONFIG" | cut -d= -f2-)
[[ -n "$GHCR_USER" && -n "$GHCR_TOKEN" ]] \
    || die "GHCR_USER or GHCR_TOKEN missing from ${GHCR_CONFIG}"
echo "${GHCR_TOKEN}" | docker login ghcr.io -u "${GHCR_USER}" --password-stdin
log "Authenticated to GHCR as ${GHCR_USER}"

# ── 3. Verify all ClickFuzz digests are accessible ────────────────────────────
# Every digest must be verified before any file is modified.  A single
# inaccessible digest aborts the script without touching any config.
log "Verifying ClickFuzz image digests in GHCR..."
INACCESSIBLE=()
for svc in "${REQUIRED_CF_SERVICES[@]}"; do
    ref="${CLICKFUZZ_PINS[$svc]}"
    if docker buildx imagetools inspect "$ref" > /dev/null 2>&1; then
        log "  ✓ ${svc}: accessible"
    else
        warn "  ✗ ${svc}: INACCESSIBLE (${ref})"
        INACCESSIBLE+=("$svc")
    fi
done

if [[ ${#INACCESSIBLE[@]} -gt 0 ]]; then
    die "The following ClickFuzz digests are not accessible in GHCR: ${INACCESSIBLE[*]} — no config files modified"
fi
log "All 8 ClickFuzz digests verified accessible"

# ── 4. Verify / update docker-compose.override.static.yml ────────────────────
[[ -f "$STATIC_OVERRIDE" ]] \
    || die "${STATIC_OVERRIDE} not found — expected to already exist on this server"

log "Checking static override for required site-specific config..."

TMPDIR_SEED=$(mktemp -d /tmp/seed-override.XXXXXX)
trap 'rm -rf "$TMPDIR_SEED"' EXIT

STATIC_MERGE_PY="${TMPDIR_SEED}/static-merge.py"
cat > "$STATIC_MERGE_PY" << 'PYEOF'
import yaml, sys, json

static_path = sys.argv[1]
infra_json  = sys.argv[2]   # JSON object: {svc: image}

with open(static_path) as f:
    config = yaml.safe_load(f) or {}

config.setdefault('services', {})
config.setdefault('networks', {})

services = config['services']
networks = config['networks']

infra_images = json.loads(infra_json)

# Seven services that must be on the warmbly-proxy network
proxy_services = ['backend', 'web', 'forms', 'portal', 'tracking', 'realtime', 'admin']

needs_update = False

# Ensure warmbly-proxy is declared as external at the top level
if not networks.get('warmbly-proxy', {}).get('external'):
    networks['warmbly-proxy'] = {'external': True}
    needs_update = True

# Ensure each proxy service has the network alias
for svc in proxy_services:
    services.setdefault(svc, {})
    svc_nets = services[svc].setdefault('networks', {})
    if isinstance(svc_nets, list):
        # Convert list form to dict form (required for per-network config)
        svc_nets = {n: {} for n in svc_nets}
        services[svc]['networks'] = svc_nets
    svc_nets.setdefault('default', {})
    alias = f'warmbly-{svc}'
    wp = svc_nets.get('warmbly-proxy', {})
    if isinstance(wp, dict):
        aliases = wp.get('aliases', [])
        if alias not in aliases:
            wp['aliases'] = [alias] + [a for a in aliases if a != alias]
            svc_nets['warmbly-proxy'] = wp
            needs_update = True
    else:
        svc_nets['warmbly-proxy'] = {'aliases': [alias]}
        needs_update = True

# Ensure bundled Caddy is suppressed (profile that is never activated)
caddy_svc = services.get('caddy') or {}
caddy_profiles = caddy_svc.get('profiles', [])
if 'bundled-caddy' not in caddy_profiles:
    caddy_svc['profiles'] = ['bundled-caddy']
    needs_update = True
# Pin caddy image version
if infra_images.get('caddy') and caddy_svc.get('image') != infra_images['caddy']:
    caddy_svc['image'] = infra_images['caddy']
    needs_update = True
services['caddy'] = caddy_svc

# Pin infra image versions in static override
for svc in ('admin', 'realtime', 'postgres', 'redis', 'nats'):
    if infra_images.get(svc):
        services.setdefault(svc, {})
        if services[svc].get('image') != infra_images[svc]:
            services[svc]['image'] = infra_images[svc]
            needs_update = True

if needs_update:
    print("UPDATED")
    with open(static_path, 'w') as f:
        f.write('# operator-managed site settings for ClickFuzz VPS\n')
        f.write('# updated by seed-override.sh\n')
        yaml.dump(config, f, default_flow_style=False, allow_unicode=True)
else:
    print("OK")
PYEOF

# Build JSON for infra images (values are known safe strings with no special chars)
INFRA_JSON="{"
_first=true
for svc in "${!INFRA_IMAGES[@]}"; do
    img="${INFRA_IMAGES[$svc]}"
    [[ "$_first" == "true" ]] || INFRA_JSON+=","
    INFRA_JSON+="\"${svc}\": \"${img}\""
    _first=false
done
INFRA_JSON+="}"

if [[ "$DRY_RUN" == "true" ]]; then
    STATIC_WORK="${TMPDIR_SEED}/static.work.yml"
    cp "$STATIC_OVERRIDE" "$STATIC_WORK"
    STATIC_RESULT=$(python3 "$STATIC_MERGE_PY" "$STATIC_WORK" "$INFRA_JSON")
    if [[ "$STATIC_RESULT" == "UPDATED" ]]; then
        log "[dry-run] Would update ${STATIC_OVERRIDE}:"
        diff "$STATIC_OVERRIDE" "$STATIC_WORK" || true
    else
        log "[dry-run] Static override already has required config (no changes needed)"
        STATIC_WORK="$STATIC_OVERRIDE"
    fi
else
    STATIC_RESULT=$(python3 "$STATIC_MERGE_PY" "$STATIC_OVERRIDE" "$INFRA_JSON")
    if [[ "$STATIC_RESULT" == "UPDATED" ]]; then
        log "Updated ${STATIC_OVERRIDE} with missing networking config, Caddy guard, and/or infra image pins"
    else
        log "Static override already has required networking config, Caddy guard, and infra image pins"
    fi
    STATIC_WORK="$STATIC_OVERRIDE"
fi

# ── 5. Write docker-compose.override.yml ─────────────────────────────────────
SEED_PY="${TMPDIR_SEED}/seed-write.py"
cat > "$SEED_PY" << 'PYEOF'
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
    f.write('# managed by seed-override.sh / warmbly-deploy.sh — static site settings + active image pins\n')
    f.write('# ' + timestamp + '\n')
    yaml.dump(config, f, default_flow_style=False, allow_unicode=True)
PYEOF

IMGS_FILE="${TMPDIR_SEED}/imgs.txt"
for svc in "${!CLICKFUZZ_PINS[@]}"; do
    printf '%s %s\n' "$svc" "${CLICKFUZZ_PINS[$svc]}"
done > "$IMGS_FILE"

TMPOUT="${TMPDIR_SEED}/override.yml.new"
python3 "$SEED_PY" \
    "$STATIC_WORK" "$TMPOUT" \
    "seeded $(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    "$IMGS_FILE"

if [[ "$DRY_RUN" == "true" ]]; then
    log "[dry-run] Would write ${OVERRIDE_FILE}:"
    if [[ -f "$OVERRIDE_FILE" ]]; then
        diff "$OVERRIDE_FILE" "$TMPOUT" || true
    else
        log "[dry-run] (no existing override — would create new file)"
        cat "$TMPOUT"
    fi
    log ""
    log "[dry-run] Validation complete — no files written."
else
    # Back up existing override before modifying
    if [[ -f "$OVERRIDE_FILE" ]]; then
        BACKUP="${OVERRIDE_FILE}.seed-backup.$(date -u +%Y%m%d-%H%M%S)"
        cp "$OVERRIDE_FILE" "$BACKUP"
        log "Backed up existing override → ${BACKUP}"
    fi
    mv "$TMPOUT" "$OVERRIDE_FILE"
    log "Written ${OVERRIDE_FILE}"
fi

# ── 6. Summary ────────────────────────────────────────────────────────────────
echo ""
log "=== Summary ==="
log "ClickFuzz services pinned (from running-images.txt):"
for svc in "${REQUIRED_CF_SERVICES[@]}"; do
    log "  ${svc}: ${CLICKFUZZ_PINS[$svc]##*@}"
done
log "Infra services pinned in static override:"
for svc in admin realtime caddy postgres redis nats; do
    if [[ -n "${INFRA_IMAGES[$svc]+x}" ]]; then
        log "  ${svc}: ${INFRA_IMAGES[$svc]}"
    fi
done

if [[ "$DRY_RUN" == "false" ]]; then
    echo ""
    log "=== Next steps ==="
    log "1. Verify the resolved image set:"
    log "   sudo docker compose -p warmbly -f ${COMPOSE_FILE} -f ${OVERRIDE_FILE} config --images"
    log ""
    log "2. Install the deploy script:"
    log "   sudo ./warmbly-install.sh deploy/clickfuzz/warmbly-deploy.sh"
    log ""
    log "3. Install the warmbly wrapper:"
    log "   sudo install -o root -g root -m 755 deploy/clickfuzz/warmbly-wrapper.sh \\"
    log "     /usr/local/bin/warmbly"
fi

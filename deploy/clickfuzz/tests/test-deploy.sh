#!/usr/bin/env bash
# test-deploy.sh — regression tests for the ClickFuzz deployment toolchain.
#
# Tests the Python merge logic, install script validation, and rollback
# mechanics.  Runs entirely from temp directories — no Docker, no server,
# no sudo required (install script --dry-run mode is used for validation tests).
#
# Usage:
#   cd <repo-root>
#   bash deploy/clickfuzz/tests/test-deploy.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
DEPLOY_SH="${REPO_ROOT}/deploy/clickfuzz/warmbly-deploy.sh"
INSTALL_SH="${REPO_ROOT}/deploy/clickfuzz/warmbly-install.sh"
SEED_SH="${REPO_ROOT}/deploy/clickfuzz/seed-override.sh"

# ── Minimal test framework ────────────────────────────────────────────────────
PASS=0
FAIL=0
_current_test=""

t() { _current_test="$1"; }

ok() {
    local cond="$1"
    local msg="${2:-}"
    if eval "$cond" > /dev/null 2>&1; then
        echo "  PASS  ${_current_test}${msg:+: $msg}"
        (( PASS++ )) || true
    else
        echo "  FAIL  ${_current_test}${msg:+: $msg}"
        (( FAIL++ )) || true
    fi
}

not_ok() {
    local cond="$1"
    local msg="${2:-}"
    if ! eval "$cond" > /dev/null 2>&1; then
        echo "  PASS  ${_current_test}${msg:+: $msg}"
        (( PASS++ )) || true
    else
        echo "  FAIL  ${_current_test}${msg:+: $msg}"
        (( FAIL++ )) || true
    fi
}

# ── Setup: extract the Python merge script ───────────────────────────────────
# The merge script is embedded in warmbly-deploy.sh as a heredoc.
# Extract it here so we can call it directly in tests.

WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT

# Extract the Python merge script from the deploy script
MERGE_PY="${WORKDIR}/merge-override.py"
awk '/^cat > "\$PYTHON_MERGE" << .PYEOF./,/^PYEOF$/' "$DEPLOY_SH" \
    | grep -v "^cat > " | grep -v "^PYEOF$" > "$MERGE_PY"

[[ -s "$MERGE_PY" ]] || {
    echo "FATAL: could not extract Python merge script from ${DEPLOY_SH}"
    exit 1
}

# Extract the static-merge Python script from seed-override.sh
SEED_STATIC_MERGE_PY="${WORKDIR}/seed-static-merge.py"
awk '/^cat > "\$STATIC_MERGE_PY" << .PYEOF./,/^PYEOF$/' "$SEED_SH" \
    | grep -v "^cat > " | grep -v "^PYEOF$" > "$SEED_STATIC_MERGE_PY"

[[ -s "$SEED_STATIC_MERGE_PY" ]] || {
    echo "FATAL: could not extract static-merge script from ${SEED_SH}"
    exit 1
}

run_merge() {
    # run_merge <static> <out> <timestamp> <imgs>
    python3 "$MERGE_PY" "$1" "$2" "$3" "$4"
}

# ── Fixtures ─────────────────────────────────────────────────────────────────

make_static_override() {
    local path="$1"
    cat > "$path" << 'YAML'
services:
  caddy:
    profiles:
      - bundled-caddy
  backend:
    environment:
      APP_URL: https://mailer.clickfuzz.com
    networks:
      default: {}
      warmbly-proxy:
        aliases:
          - warmbly-backend
  web:
    networks:
      default: {}
      warmbly-proxy:
        aliases:
          - warmbly-web
  forms:
    networks:
      default: {}
      warmbly-proxy:
        aliases:
          - warmbly-forms
  portal:
    networks:
      default: {}
      warmbly-proxy:
        aliases:
          - warmbly-portal
  tracking:
    networks:
      default: {}
      warmbly-proxy:
        aliases:
          - warmbly-tracking
  realtime:
    networks:
      default: {}
      warmbly-proxy:
        aliases:
          - warmbly-realtime
  admin:
    networks:
      default: {}
      warmbly-proxy:
        aliases:
          - warmbly-admin
networks:
  warmbly-proxy:
    external: true
YAML
}

make_full_manifest() {
    local path="$1"
    cat > "$path" << 'TXT'
backend ghcr.io/clickfuzz/warmbly/backend@sha256:b1feaf241b5a4e5564284f074192dc7dae03ad2969222fe23cb13b26543df373
web ghcr.io/clickfuzz/warmbly/web@sha256:124b97a71909f69ee43d9e6f984581672937f1ec9b031c4820180aedd1605ae1
worker ghcr.io/clickfuzz/warmbly/worker@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
consumer ghcr.io/clickfuzz/warmbly/consumer@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
tracking ghcr.io/clickfuzz/warmbly/tracking@sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc
forms ghcr.io/clickfuzz/warmbly/forms@sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd
portal ghcr.io/clickfuzz/warmbly/portal@sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
updater ghcr.io/clickfuzz/warmbly/updater@sha256:ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff
TXT
}

# ─────────────────────────────────────────────────────────────────────────────
# Test 1: Full deployment followed by web-only deployment preserves all pins
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "Test 1: Full deploy → web-only deploy carries forward all other pins"

T1="${WORKDIR}/t1"
mkdir "$T1"

make_static_override "${T1}/static.yml"
make_full_manifest "${T1}/full.txt"
PREV_OVERRIDE_T1="${T1}/override.prev.yml"

# Step A: full deploy writes all 8 pins
run_merge "${T1}/static.yml" "${T1}/override.yml" "2026-12-17T10:00:00Z" "${T1}/full.txt"

# Step B: web-only deploy
printf 'web ghcr.io/clickfuzz/warmbly/web@sha256:%s\n' \
    "9999999999999999999999999999999999999999999999999999999999999999" \
    > "${T1}/web-only.txt"

# Save previous (as deploy script step 5 does)
cp "${T1}/override.yml" "$PREV_OVERRIDE_T1"

# Run merge again (web-only)
run_merge "${T1}/static.yml" "${T1}/override.yml" "2026-12-17T11:00:00Z" "${T1}/web-only.txt"

t "1a: web pin updated to new value"
ok "grep -q 'sha256:9999999999' '${T1}/override.yml'"

t "1b: backend pin carried forward"
ok "grep -q 'sha256:b1feaf241b' '${T1}/override.yml'"

t "1c: worker pin carried forward"
ok "grep -q 'sha256:aaaaaaaa' '${T1}/override.yml'"

t "1d: consumer pin carried forward"
ok "grep -q 'sha256:bbbbbbbb' '${T1}/override.yml'"

t "1e: tracking pin carried forward"
ok "grep -q 'sha256:cccccccc' '${T1}/override.yml'"

t "1f: forms pin carried forward"
ok "grep -q 'sha256:dddddddd' '${T1}/override.yml'"

t "1g: portal pin carried forward"
ok "grep -q 'sha256:eeeeeeee' '${T1}/override.yml'"

t "1h: updater pin carried forward"
ok "grep -q 'sha256:ffffffff' '${T1}/override.yml'"

# ─────────────────────────────────────────────────────────────────────────────
# Test 2: Backend-only deployment preserves all other pins
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "Test 2: Backend-only deploy carries forward all other pins"

T2="${WORKDIR}/t2"
mkdir "$T2"

make_static_override "${T2}/static.yml"
make_full_manifest "${T2}/full.txt"

# Step A: full deploy
run_merge "${T2}/static.yml" "${T2}/override.yml" "2026-12-17T10:00:00Z" "${T2}/full.txt"

# Step B: backend-only deploy with new digest
printf 'backend ghcr.io/clickfuzz/warmbly/backend@sha256:%s\n' \
    "1111111111111111111111111111111111111111111111111111111111111111" \
    > "${T2}/backend-only.txt"

cp "${T2}/override.yml" "${T2}/override.prev.yml"
run_merge "${T2}/static.yml" "${T2}/override.yml" "2026-12-17T11:00:00Z" "${T2}/backend-only.txt"

t "2a: backend pin updated to new value"
ok "grep -q 'sha256:11111111' '${T2}/override.yml'"

t "2b: web pin carried forward"
ok "grep -q 'sha256:124b97a7' '${T2}/override.yml'"

t "2c: worker pin carried forward"
ok "grep -q 'sha256:aaaaaaaa' '${T2}/override.yml'"

t "2d: UPDATER_URL=none set for backend"
ok "grep -q 'UPDATER_URL: none' '${T2}/override.yml'"

t "2e: UPDATE_CHECK_ENABLED=false set for backend"
ok "grep -q 'UPDATE_CHECK_ENABLED: .false' '${T2}/override.yml'"

# ─────────────────────────────────────────────────────────────────────────────
# Test 3: Network aliases survive partial deployments
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "Test 3: Network aliases survive partial deployments"

T3="${WORKDIR}/t3"
mkdir "$T3"

make_static_override "${T3}/static.yml"
make_full_manifest "${T3}/full.txt"

# Full deploy
run_merge "${T3}/static.yml" "${T3}/override.yml" "ts" "${T3}/full.txt"
cp "${T3}/override.yml" "${T3}/override.prev.yml"

# Web-only deploy
printf 'web ghcr.io/clickfuzz/warmbly/web@sha256:%s\n' \
    "9999999999999999999999999999999999999999999999999999999999999999" \
    > "${T3}/web-only.txt"
run_merge "${T3}/static.yml" "${T3}/override.yml" "ts" "${T3}/web-only.txt"

t "3a: warmbly-backend alias present after web-only deploy"
ok "grep -q 'warmbly-backend' '${T3}/override.yml'"

t "3b: warmbly-web alias present after web-only deploy"
ok "grep -q 'warmbly-web' '${T3}/override.yml'"

t "3c: warmbly-forms alias present after web-only deploy"
ok "grep -q 'warmbly-forms' '${T3}/override.yml'"

t "3d: warmbly-portal alias present after web-only deploy"
ok "grep -q 'warmbly-portal' '${T3}/override.yml'"

t "3e: warmbly-tracking alias present after web-only deploy"
ok "grep -q 'warmbly-tracking' '${T3}/override.yml'"

t "3f: warmbly-realtime alias present after web-only deploy"
ok "grep -q 'warmbly-realtime' '${T3}/override.yml'"

t "3g: warmbly-admin alias present after web-only deploy"
ok "grep -q 'warmbly-admin' '${T3}/override.yml'"

t "3h: warmbly-proxy network external declaration present"
ok "grep -q 'external: true' '${T3}/override.yml'"

# ─────────────────────────────────────────────────────────────────────────────
# Test 4: Bundled Caddy remains disabled after any deployment
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "Test 4: Bundled Caddy remains disabled after any deployment"

T4="${WORKDIR}/t4"
mkdir "$T4"

make_static_override "${T4}/static.yml"
make_full_manifest "${T4}/full.txt"

# Full deploy
run_merge "${T4}/static.yml" "${T4}/override.yml" "ts" "${T4}/full.txt"
cp "${T4}/override.yml" "${T4}/override.prev.yml"

# Web-only deploy
printf 'web ghcr.io/clickfuzz/warmbly/web@sha256:%s\n' \
    "9999999999999999999999999999999999999999999999999999999999999999" \
    > "${T4}/web-only.txt"
run_merge "${T4}/static.yml" "${T4}/override.yml" "ts" "${T4}/web-only.txt"

t "4a: caddy service present in override"
ok "grep -q 'caddy:' '${T4}/override.yml'"

t "4b: bundled-caddy profile marker present"
ok "grep -q 'bundled-caddy' '${T4}/override.yml'"

# Backend-only deploy
printf 'backend ghcr.io/clickfuzz/warmbly/backend@sha256:%s\n' \
    "1111111111111111111111111111111111111111111111111111111111111111" \
    > "${T4}/backend-only.txt"
run_merge "${T4}/static.yml" "${T4}/override.yml" "ts" "${T4}/backend-only.txt"

t "4c: bundled-caddy profile still present after backend-only deploy"
ok "grep -q 'bundled-caddy' '${T4}/override.yml'"

# ─────────────────────────────────────────────────────────────────────────────
# Test 5: Failed deployments preserve the previous configuration for rollback
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "Test 5: Failed deployments leave PREV_OVERRIDE intact for manual rollback"

T5="${WORKDIR}/t5"
mkdir "$T5"

make_static_override "${T5}/static.yml"
make_full_manifest "${T5}/full.txt"

# Simulate a previous successful deploy establishing pins
run_merge "${T5}/static.yml" "${T5}/override.yml" "2026-12-17T10:00:00Z" "${T5}/full.txt"

# Step 5 of deploy script: save current override as prev (before modifying it)
cp "${T5}/override.yml" "${T5}/override.prev.yml"
PREV_BACKEND=$(grep 'sha256:b1feaf' "${T5}/override.prev.yml" | head -1)

# Step 9: write new override with updated web pin (simulating a deploy in progress)
printf 'web ghcr.io/clickfuzz/warmbly/web@sha256:%s\n' \
    "9999999999999999999999999999999999999999999999999999999999999999" \
    > "${T5}/web-only.txt"
run_merge "${T5}/static.yml" "${T5}/override.yml" "2026-12-17T11:00:00Z" "${T5}/web-only.txt"

# Health checks "fail" — deploy script exits without touching override.prev.yml
# Operator performs manual rollback: cp prev → current
cp "${T5}/override.prev.yml" "${T5}/override-rolled-back.yml"

t "5a: PREV_OVERRIDE still has original backend pin after failed deploy"
ok "grep -q 'sha256:b1feaf' '${T5}/override.prev.yml'"

t "5b: active override reflects updated web pin (in-flight state)"
ok "grep -q 'sha256:9999999' '${T5}/override.yml'"

t "5c: rollback by cp prev → override restores backend pin"
ok "grep -q 'sha256:b1feaf' '${T5}/override-rolled-back.yml'"

t "5d: rollback restores all carry-forward pins (worker)"
ok "grep -q 'sha256:aaaaaaaa' '${T5}/override-rolled-back.yml'"

t "5e: PREV_OVERRIDE contains original web pin before failed deploy"
ok "grep -q 'sha256:124b97a7' '${T5}/override.prev.yml'"

# ─────────────────────────────────────────────────────────────────────────────
# Test 6: Empty or invalid deployment script installation rejected
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "Test 6: Install script rejects empty or invalid source files"

T6="${WORKDIR}/t6"
mkdir "$T6"

# 6a: empty file rejected
EMPTY="${T6}/empty.sh"
touch "$EMPTY"
t "6a: empty file rejected"
not_ok "bash '${INSTALL_SH}' --dry-run '${EMPTY}' 2>/dev/null"

# 6b: file without shebang rejected
NO_SHEBANG="${T6}/no-shebang.sh"
printf 'echo hello\n' > "$NO_SHEBANG"
t "6b: file without shebang rejected"
not_ok "bash '${INSTALL_SH}' --dry-run '${NO_SHEBANG}' 2>/dev/null"

# 6c: file with syntax error rejected
BAD_SYNTAX="${T6}/bad-syntax.sh"
printf '#!/usr/bin/env bash\nif [ \n' > "$BAD_SYNTAX"
t "6c: file with bash syntax error rejected"
not_ok "bash '${INSTALL_SH}' --dry-run '${BAD_SYNTAX}' 2>/dev/null"

# 6d: symlink rejected (even if target is valid)
REAL="${T6}/real.sh"
printf '#!/usr/bin/env bash\necho ok\n' > "$REAL"
LINK="${T6}/link.sh"
ln -s "$REAL" "$LINK"
t "6d: symlink to valid script rejected"
not_ok "bash '${INSTALL_SH}' --dry-run '${LINK}' 2>/dev/null"

# 6e: valid script passes --dry-run
VALID="${T6}/valid.sh"
printf '#!/usr/bin/env bash\necho ok\n' > "$VALID"
t "6e: valid script passes dry-run"
ok "bash '${INSTALL_SH}' --dry-run '${VALID}' 2>/dev/null"

# 6f: SHA-256 mismatch rejected
REAL_SHA=$(sha256sum "$VALID" | awk '{print $1}')
WRONG_SHA="0000000000000000000000000000000000000000000000000000000000000000"
t "6f: wrong expected SHA-256 rejected"
not_ok "bash '${INSTALL_SH}' --dry-run '${VALID}' '${WRONG_SHA}' 2>/dev/null"

# 6g: correct SHA-256 passes
t "6g: correct expected SHA-256 passes"
ok "bash '${INSTALL_SH}' --dry-run '${VALID}' '${REAL_SHA}' 2>/dev/null"

# 6h: the actual deploy script passes its own dry-run
t "6h: warmbly-deploy.sh passes its own install dry-run"
ok "bash '${INSTALL_SH}' --dry-run '${DEPLOY_SH}' 2>/dev/null"

# ─────────────────────────────────────────────────────────────────────────────
# Test 7: Rollback restores the previous image pins
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "Test 7: Rollback (cp prev → override) restores exact previous image pins"

T7="${WORKDIR}/t7"
mkdir "$T7"

make_static_override "${T7}/static.yml"
make_full_manifest "${T7}/full.txt"

# Establish full set of pins (represents state after last good deploy)
run_merge "${T7}/static.yml" "${T7}/override.yml" "2026-12-17T10:00:00Z" "${T7}/full.txt"
# Save as prev (deploy script step 5)
cp "${T7}/override.yml" "${T7}/override.prev.yml"

# Deploy new backend + web (simulates PR #9)
printf '%s\n%s\n' \
    "backend ghcr.io/clickfuzz/warmbly/backend@sha256:1111111111111111111111111111111111111111111111111111111111111111" \
    "web ghcr.io/clickfuzz/warmbly/web@sha256:2222222222222222222222222222222222222222222222222222222222222222" \
    > "${T7}/new.txt"
run_merge "${T7}/static.yml" "${T7}/override.yml" "2026-12-17T12:00:00Z" "${T7}/new.txt"

t "7a: new backend pin is active"
ok "grep -q 'sha256:11111111' '${T7}/override.yml'"

# Rollback: cp prev → current (operator action)
cp "${T7}/override.prev.yml" "${T7}/override.yml"

t "7b: rollback restores original backend digest"
ok "grep -q 'sha256:b1feaf241b' '${T7}/override.yml'"

t "7c: rollback restores original web digest"
ok "grep -q 'sha256:124b97a7' '${T7}/override.yml'"

t "7d: rollback restores all 8 service pins"
for svc_digest in \
    "worker:sha256:aaaaaaaa" \
    "consumer:sha256:bbbbbbbb" \
    "tracking:sha256:cccccccc" \
    "forms:sha256:dddddddd" \
    "portal:sha256:eeeeeeee" \
    "updater:sha256:ffffffff"
do
    expected="${svc_digest#*:}"
    t "7d: rollback preserves ${svc_digest%%:*} pin"
    ok "grep -q '${expected}' '${T7}/override.yml'"
done

t "7e: rollback preserves networking aliases"
ok "grep -q 'warmbly-backend' '${T7}/override.yml'"

t "7f: rollback preserves bundled-Caddy guard"
ok "grep -q 'bundled-caddy' '${T7}/override.yml'"

t "7g: new pins not present after rollback"
not_ok "grep -q 'sha256:11111111' '${T7}/override.yml'"

# ─────────────────────────────────────────────────────────────────────────────
# Test 8: seed static-merge adds infra image pins and Caddy guard
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "Test 8: seed static-merge adds infra image pins and Caddy guard to minimal override"

T8="${WORKDIR}/t8"
mkdir "$T8"

# Minimal static override — networking only, no image pins
cat > "${T8}/static.yml" << 'YAML'
services:
  backend:
    networks:
      default: {}
      warmbly-proxy:
        aliases:
          - warmbly-backend
networks:
  warmbly-proxy:
    external: true
YAML

INFRA_JSON='{"admin":"ghcr.io/warmbly/warmbly/admin:v0.9.6","realtime":"ghcr.io/warmbly/warmbly/realtime:v0.9.6","caddy":"caddy:2-alpine","postgres":"postgres:16-alpine","redis":"redis:7-alpine","nats":"nats:2.10-alpine"}'

python3 "$SEED_STATIC_MERGE_PY" "${T8}/static.yml" "$INFRA_JSON"

t "8a: admin image pinned in static override"
ok "grep -q 'ghcr.io/warmbly/warmbly/admin:v0.9.6' '${T8}/static.yml'"

t "8b: realtime image pinned in static override"
ok "grep -q 'ghcr.io/warmbly/warmbly/realtime:v0.9.6' '${T8}/static.yml'"

t "8c: caddy image pinned in static override"
ok "grep -q 'caddy:2-alpine' '${T8}/static.yml'"

t "8d: bundled-caddy profile added to caddy service"
ok "grep -q 'bundled-caddy' '${T8}/static.yml'"

t "8e: warmbly-proxy network external declaration preserved"
ok "grep -q 'external: true' '${T8}/static.yml'"

t "8f: existing network alias preserved"
ok "grep -q 'warmbly-backend' '${T8}/static.yml'"

# ─────────────────────────────────────────────────────────────────────────────
# Test 9: Infra image pins in static override survive the deploy merge
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "Test 9: Infra image pins from static override survive deploy merge unchanged"

T9="${WORKDIR}/t9"
mkdir "$T9"

# Static override already has infra image pins applied by seed-override.sh
cat > "${T9}/static.yml" << 'YAML'
services:
  caddy:
    image: caddy:2-alpine
    profiles:
      - bundled-caddy
  admin:
    image: ghcr.io/warmbly/warmbly/admin:v0.9.6
    networks:
      default: {}
      warmbly-proxy:
        aliases:
          - warmbly-admin
  realtime:
    image: ghcr.io/warmbly/warmbly/realtime:v0.9.6
    networks:
      default: {}
      warmbly-proxy:
        aliases:
          - warmbly-realtime
  backend:
    networks:
      default: {}
      warmbly-proxy:
        aliases:
          - warmbly-backend
networks:
  warmbly-proxy:
    external: true
YAML

make_full_manifest "${T9}/full.txt"
run_merge "${T9}/static.yml" "${T9}/override.yml" "ts" "${T9}/full.txt"

t "9a: admin image pin survives deploy merge"
ok "grep -q 'ghcr.io/warmbly/warmbly/admin:v0.9.6' '${T9}/override.yml'"

t "9b: realtime image pin survives deploy merge"
ok "grep -q 'ghcr.io/warmbly/warmbly/realtime:v0.9.6' '${T9}/override.yml'"

t "9c: caddy bundled-caddy profile survives deploy merge"
ok "grep -q 'bundled-caddy' '${T9}/override.yml'"

t "9d: caddy image pin survives deploy merge"
ok "grep -q 'caddy:2-alpine' '${T9}/override.yml'"

# ─────────────────────────────────────────────────────────────────────────────
# Test 10: Caddy guard and updater suppression are both active simultaneously
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "Test 10: Both bundled-Caddy guard and auto-updater suppression active after full deploy"

T10="${WORKDIR}/t10"
mkdir "$T10"

make_static_override "${T10}/static.yml"
make_full_manifest "${T10}/full.txt"
run_merge "${T10}/static.yml" "${T10}/override.yml" "ts" "${T10}/full.txt"

t "10a: bundled-caddy profile present (Caddy not started)"
ok "grep -q 'bundled-caddy' '${T10}/override.yml'"

t "10b: UPDATER_URL=none set (updater UI disabled)"
ok "grep -q 'UPDATER_URL: none' '${T10}/override.yml'"

t "10c: UPDATE_CHECK_ENABLED=false (auto-check disabled)"
ok "grep -q 'UPDATE_CHECK_ENABLED: .false' '${T10}/override.yml'"

# ─────────────────────────────────────────────────────────────────────────────
# Summary
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "──────────────────────────────────"
echo "Results: ${PASS} passed, ${FAIL} failed"
echo "──────────────────────────────────"

if [[ $FAIL -gt 0 ]]; then
    exit 1
fi

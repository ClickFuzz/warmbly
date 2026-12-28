#!/usr/bin/env bash
# warmbly-install.sh — atomically install warmbly-deploy on the production VPS.
#
# Must be run as root (sudo).  Uses a temp file in the destination directory
# so the final rename is an atomic same-filesystem operation.  The previous
# working script is preserved at <dest>.prev for emergency recovery.
#
# Usage:
#   sudo ./warmbly-install.sh <script-path> [expected-sha256]
#
# If expected-sha256 is supplied, the computed hash is verified before install.
# Without it, the hash is printed for the operator to record.
#
# Validations performed (in order):
#   1. Source is a regular non-symlink file (not /dev/null, not a symlink)
#   2. Source is non-empty
#   3. Source starts with a shebang (#!)
#   4. Shell syntax check passes (bash -n)
#   5. SHA-256 matches expected value (if supplied)
#   6. Temp file written to destination directory passes all checks again
#   7. Atomic rename into place
set -euo pipefail

DEST="/usr/local/sbin/warmbly-deploy"

die()  { echo "ERROR: $*" >&2; exit 1; }
log()  { echo "warmbly-install: $*"; }

# ── Argument handling ─────────────────────────────────────────────────────────
DRY_RUN=false
EXPECTED_SHA256=""
SRC=""

for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=true ;;
        --*)       die "unknown flag: $arg" ;;
        *)
            if [[ -z "$SRC" ]]; then
                SRC="$arg"
            elif [[ -z "$EXPECTED_SHA256" ]]; then
                EXPECTED_SHA256="$arg"
            else
                die "unexpected argument: $arg"
            fi
            ;;
    esac
done

[[ -n "$SRC" ]] || { echo "Usage: $0 [--dry-run] <script-path> [expected-sha256]" >&2; exit 1; }

# ── Root check (skip for dry-run) ─────────────────────────────────────────────
if [[ "$DRY_RUN" = "false" ]]; then
    [[ "$(id -u)" -eq 0 ]] || die "must run as root (sudo $0 $*)"
fi

# ── 1. Source file checks ─────────────────────────────────────────────────────
[[ -e "$SRC" ]] || die "file not found: $SRC"

# Must be a regular file, not a symlink, not a device node
if [[ -L "$SRC" ]]; then
    die "source is a symlink — refusing to follow: $SRC"
fi
[[ -f "$SRC" ]] || die "source is not a regular file: $SRC"

# Non-empty
[[ -s "$SRC" ]] || die "source file is empty: $SRC"

# Starts with shebang
head -c 2 "$SRC" | grep -q '^#!' || die "source file does not start with #!: $SRC"

# Shell syntax
bash -n "$SRC" 2>&1 || die "shell syntax check failed: $SRC"

# Compute SHA-256
COMPUTED_SHA256=$(sha256sum "$SRC" | awk '{print $1}')
log "Source:  $SRC"
log "SHA-256: $COMPUTED_SHA256"

# Verify expected hash if supplied
if [[ -n "$EXPECTED_SHA256" ]]; then
    if [[ "$COMPUTED_SHA256" != "$EXPECTED_SHA256" ]]; then
        die "SHA-256 mismatch: expected ${EXPECTED_SHA256}, got ${COMPUTED_SHA256}"
    fi
    log "SHA-256 verified ✓"
fi

if [[ "$DRY_RUN" = "true" ]]; then
    log "Dry-run complete — all validations passed.  Not writing to ${DEST}."
    exit 0
fi

# ── 2. Write to temp file in destination directory (same filesystem) ──────────
DEST_DIR="$(dirname "$DEST")"
TMP=$(mktemp "${DEST_DIR}/.warmbly-deploy.tmp.XXXXXXXX")
trap 'rm -f "$TMP"' EXIT

install -m 750 -o root -g root "$SRC" "$TMP"

# Re-verify after copy (guards against filesystem corruption or truncation)
[[ -s "$TMP" ]] || die "temp file is empty after install — aborting"
bash -n "$TMP" 2>&1 || die "syntax check on installed temp file failed — aborting"
INSTALLED_SHA256=$(sha256sum "$TMP" | awk '{print $1}')
if [[ "$INSTALLED_SHA256" != "$COMPUTED_SHA256" ]]; then
    die "checksum mismatch after install: expected ${COMPUTED_SHA256}, got ${INSTALLED_SHA256}"
fi

# ── 3. Preserve previous working script ──────────────────────────────────────
if [[ -f "$DEST" && -s "$DEST" ]]; then
    cp "$DEST" "${DEST}.prev"
    log "Previous script preserved → ${DEST}.prev"
fi

# ── 4. Atomic rename into place ───────────────────────────────────────────────
mv "$TMP" "$DEST"
trap - EXIT

log "Installed: $DEST"
log "SHA-256:   $INSTALLED_SHA256"

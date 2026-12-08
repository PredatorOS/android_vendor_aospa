#!/usr/bin/env bash
#
# SPDX-FileCopyrightText: The PredatorOS Project
# SPDX-License-Identifier: Apache-2.0
#
# Archive PredatorOS build outputs (target_files, full OTA, delta OTA, JSON)
# from the build server to a ReCasaOS Proxmox VM over Tailscale SSH/rsync,
# enforce disk retention, and optionally publish public OTA packages to
# GitHub Releases (delta), SourceForge (full), or Cloudflare R2 (rclone).

set -euo pipefail

CONFIG_FILE="${PREDATOR_PUBLISH_CONFIG:-$HOME/.predator-publish.env}"

usage() {
    cat <<'EOF'
Usage:
  publish_ota.sh --init
      Create a starter config at ~/.predator-publish.env

  publish_ota.sh <device> [options]
      Archive latest build for <device> to ReCasaOS VM and optionally publish.

  publish_ota.sh --pull-base <device> [dest_dir]
      Pull the newest archived target_files.zip from ReCasaOS back to this
      build server for generating the next --delta OTA.

Options:
  --zip <path>          Specific full OTA zip (defaults to newest PredatorOS-*-<device>.zip)
  --dir <path>          Directory containing build outputs (default: current directory)
  --keep <N>            Retention count per device on ReCasaOS (default: KEEP_BUILDS or 2; 0 = keep all)
  --skip-target         Do not upload target_files.zip to ReCasaOS
  --skip-full           Do not upload full OTA zip to ReCasaOS
  --publish-delta-gh    Upload delta zip to GitHub Releases (uses GH_OTA_REPO / GH_OTA_TAG)
  --publish-full-sf     Upload full zip to SourceForge FRS (uses SF_USER / SF_PROJECT)
  --publish-r2          Upload full + delta zips via rclone to Cloudflare R2 (uses R2_REMOTE)
  --dry-run             Print actions without transferring or deleting files
  -h, --help            Show this help

Config file (~/.predator-publish.env or $PREDATOR_PUBLISH_CONFIG):
  RECASAOS_HOST="recasaos"                     # SSH host alias or user@<tailscale-ip>
  RECASAOS_BASE="/DATA/predatoros"             # Storage root inside ReCasaOS VM
  KEEP_BUILDS=2                                # Keep newest N builds per device
  PUBLISH_DELTA_GH=1                           # 1 = auto-upload delta to GitHub Releases
  GH_OTA_REPO="PredatorOS/OTA"                 # GitHub repo hosting delta release assets
  GH_OTA_TAG=""                                # Leave empty to auto-use ROM version (e.g. 1.0)
  PUBLISH_FULL_SF=0                            # 1 = auto-upload full zip to SourceForge
  SF_USER=""                                   # SourceForge username
  SF_PROJECT="predatoros"                      # SourceForge project unix name
  PUBLISH_R2=0                                 # 1 = auto-upload full + delta to R2 via rclone
  R2_REMOTE=""                                 # e.g. r2:predatoros-ota
EOF
}

write_starter_config() {
    if [ -f "$CONFIG_FILE" ]; then
        echo "Config already exists: $CONFIG_FILE"
        exit 0
    fi
    cat > "$CONFIG_FILE" <<'EOF'
# PredatorOS ServerHive -> ReCasaOS / OTA publish config
# ReCasaOS VM over Tailscale SSH (set up Host "recasaos" in ~/.ssh/config or use user@100.x.y.z)
RECASAOS_HOST="recasaos"
RECASAOS_BASE="/DATA/predatoros"

# Keep newest N builds per device on ReCasaOS (0 = disable auto-prune)
KEEP_BUILDS=2

# --- Public OTA publish targets (enable what you use) ---

# 1. Delta OTA -> GitHub Releases (recommended: fast HTTP Range streaming, free)
PUBLISH_DELTA_GH=1
GH_OTA_REPO="PredatorOS/OTA"
GH_OTA_TAG=""  # Auto-detected from zip version (e.g. 1.0) when empty

# 2. Full OTA -> SourceForge FRS (free unlimited storage for >2 GB zips)
PUBLISH_FULL_SF=0
SF_USER=""
SF_PROJECT="predatoros"

# 3. Optional: Full + Delta -> Cloudflare R2 via rclone (custom domain, $0 egress)
PUBLISH_R2=0
R2_REMOTE=""  # e.g. r2:predatoros-ota
EOF
    chmod 600 "$CONFIG_FILE"
    echo "Created starter config: $CONFIG_FILE"
    echo "Edit RECASAOS_HOST (and any publish target you want) before running publish_ota.sh."
}

log() {
    printf '\033[1;36m[publish_ota]\033[0m %s\n' "$*"
}

warn() {
    printf '\033[1;33m[publish_ota]\033[0m %s\n' "$*" >&2
}

die() {
    printf '\033[1;31m[publish_ota]\033[0m ERROR: %s\n' "$*" >&2
    exit 1
}

run_cmd() {
    if [ "$DRY_RUN" = "1" ]; then
        printf '[dry-run] %q' "$1"
        shift
        for arg in "$@"; do
            printf ' %q' "$arg"
        done
        printf '\n'
    else
        "$@"
    fi
}

# Load user config if present
if [ -f "$CONFIG_FILE" ]; then
    # shellcheck disable=SC1090
    source "$CONFIG_FILE"
fi

RECASAOS_HOST="${RECASAOS_HOST:-recasaos}"
RECASAOS_BASE="${RECASAOS_BASE:-/DATA/predatoros}"
KEEP_BUILDS="${KEEP_BUILDS:-2}"
PUBLISH_DELTA_GH="${PUBLISH_DELTA_GH:-0}"
GH_OTA_REPO="${GH_OTA_REPO:-PredatorOS/OTA}"
GH_OTA_TAG="${GH_OTA_TAG:-}"
PUBLISH_FULL_SF="${PUBLISH_FULL_SF:-0}"
SF_USER="${SF_USER:-}"
SF_PROJECT="${SF_PROJECT:-predatoros}"
PUBLISH_R2="${PUBLISH_R2:-0}"
R2_REMOTE="${R2_REMOTE:-}"

BUILD_DIR="."
FULL_ZIP=""
SKIP_TARGET=0
SKIP_FULL=0
DRY_RUN=0
MODE="publish"
DEVICE=""
PULL_DEST=""

if [ $# -eq 0 ]; then
    usage
    exit 1
fi

while [ $# -gt 0 ]; do
    case "$1" in
        --init)
            write_starter_config
            exit 0
            ;;
        --pull-base)
            MODE="pull"
            shift
            [ $# -gt 0 ] || die "--pull-base requires <device>"
            DEVICE="$1"
            shift
            if [ $# -gt 0 ] && [[ "$1" != --* ]]; then
                PULL_DEST="$1"
                shift
            fi
            ;;
        --zip)
            shift
            [ $# -gt 0 ] || die "--zip requires a file path"
            FULL_ZIP="$1"
            shift
            ;;
        --dir)
            shift
            [ $# -gt 0 ] || die "--dir requires a directory path"
            BUILD_DIR="$1"
            shift
            ;;
        --keep)
            shift
            [ $# -gt 0 ] || die "--keep requires an integer"
            KEEP_BUILDS="$1"
            shift
            ;;
        --skip-target)
            SKIP_TARGET=1
            shift
            ;;
        --skip-full)
            SKIP_FULL=1
            shift
            ;;
        --publish-delta-gh)
            PUBLISH_DELTA_GH=1
            shift
            ;;
        --publish-full-sf)
            PUBLISH_FULL_SF=1
            shift
            ;;
        --publish-r2)
            PUBLISH_R2=1
            shift
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            die "Unknown option: $1 (see --help)"
            ;;
        *)
            if [ -z "$DEVICE" ]; then
                DEVICE="$1"
            else
                die "Unexpected argument: $1"
            fi
            shift
            ;;
    esac
done

[ -n "$DEVICE" ] || die "Missing <device> argument (e.g. publish_ota.sh annibale)"
[[ "$DEVICE" =~ ^[A-Za-z0-9._-]+$ ]] || die "Invalid device codename: $DEVICE"
[[ "$KEEP_BUILDS" =~ ^[0-9]+$ ]] || die "--keep must be a non-negative integer"

if [ "$MODE" = "pull" ]; then
    PULL_DEST="${PULL_DEST:-$BUILD_DIR/ota_base/$DEVICE}"
    REMOTE_TF_DIR="${RECASAOS_BASE}/target_files/${DEVICE}"
    log "Looking up latest archived target_files for ${DEVICE} on ${RECASAOS_HOST}:${REMOTE_TF_DIR}..."
    if [ "$DRY_RUN" = "1" ]; then
        echo "[dry-run] ssh ${RECASAOS_HOST} ls -1t ${REMOTE_TF_DIR}/*-target_files.zip | head -n 1"
        exit 0
    fi
    LATEST_REMOTE="$(ssh "$RECASAOS_HOST" "ls -1t '${REMOTE_TF_DIR}'/*-target_files.zip 2>/dev/null | head -n 1" || true)"
    [ -n "$LATEST_REMOTE" ] || die "No archived target_files.zip found in ${RECASAOS_HOST}:${REMOTE_TF_DIR}"
    mkdir -p "$PULL_DEST"
    LOCAL_BASE="${PULL_DEST}/$(basename "$LATEST_REMOTE")"
    log "Pulling $(basename "$LATEST_REMOTE") -> ${LOCAL_BASE}"
    rsync -ah --partial --info=progress2 "${RECASAOS_HOST}:${LATEST_REMOTE}" "${LOCAL_BASE}"
    log "Ready! Next delta build command:"
    echo "  ./rom-build.sh ${DEVICE} --delta \"${LOCAL_BASE}\""
    exit 0
fi

# Locate full OTA zip
if [ -z "$FULL_ZIP" ]; then
    FULL_ZIP="$(find "$BUILD_DIR" -maxdepth 1 -type f -name "PredatorOS-*-${DEVICE}.zip" -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -n 1 | cut -d' ' -f2- || true)"
fi
[ -n "$FULL_ZIP" ] && [ -f "$FULL_ZIP" ] || die "Could not find full OTA zip (PredatorOS-*-${DEVICE}.zip) in ${BUILD_DIR}"

FULL_ZIP="$(realpath "$FULL_ZIP")"
PREFIX="${FULL_ZIP%.zip}"
OUT_DIR="$(dirname "$FULL_ZIP")"
BASE_NAME="$(basename "$FULL_ZIP")"

DELTA_ZIP=""
[ -f "${PREFIX}-delta.zip" ] && DELTA_ZIP="${PREFIX}-delta.zip"

TARGET_FILES_ZIP=""
if [ -f "${PREFIX}-target_files.zip" ]; then
    TARGET_FILES_ZIP="${PREFIX}-target_files.zip"
elif [ -f "${PREFIX}-signed-target_files.zip" ]; then
    TARGET_FILES_ZIP="${PREFIX}-signed-target_files.zip"
fi

OTA_JSON=""
[ -f "${OUT_DIR}/${DEVICE}.json" ] && OTA_JSON="${OUT_DIR}/${DEVICE}.json"

# Extract ROM version from PredatorOS-<version>-...
IFS='-' read -r _ DETECTED_VERSION _ <<< "$BASE_NAME"
RELEASE_TAG="${GH_OTA_TAG:-$DETECTED_VERSION}"

log "Build detected for ${DEVICE}:"
echo "  Full OTA     : ${FULL_ZIP} ($(du -h "$FULL_ZIP" | cut -f1))"
[ -n "$DELTA_ZIP" ]        && echo "  Delta OTA    : ${DELTA_ZIP} ($(du -h "$DELTA_ZIP" | cut -f1))"
[ -n "$TARGET_FILES_ZIP" ] && echo "  target_files : ${TARGET_FILES_ZIP} ($(du -h "$TARGET_FILES_ZIP" | cut -f1))"
[ -n "$OTA_JSON" ]         && echo "  OTA JSON     : ${OTA_JSON}"

REMOTE_TF_DIR="${RECASAOS_BASE}/target_files/${DEVICE}"
REMOTE_OTA_DIR="${RECASAOS_BASE}/ota/${DEVICE}"

# 1. Archive to ReCasaOS VM over Tailscale
log "Ensuring remote directories on ${RECASAOS_HOST}..."
run_cmd ssh "$RECASAOS_HOST" "mkdir -p '${REMOTE_TF_DIR}' '${REMOTE_OTA_DIR}'"

if [ "$SKIP_TARGET" = "0" ]; then
    if [ -n "$TARGET_FILES_ZIP" ]; then
        log "Archiving target_files -> ${RECASAOS_HOST}:${REMOTE_TF_DIR}/"
        run_cmd rsync -ah --partial --info=progress2 "$TARGET_FILES_ZIP" "${RECASAOS_HOST}:${REMOTE_TF_DIR}/"
    else
        warn "No matching *-target_files.zip found; skipping target_files archive."
    fi
fi

OTA_FILES=()
[ "$SKIP_FULL" = "0" ] && OTA_FILES+=("$FULL_ZIP")
[ -n "$DELTA_ZIP" ] && OTA_FILES+=("$DELTA_ZIP")
[ -n "$OTA_JSON" ] && OTA_FILES+=("$OTA_JSON")

if [ "${#OTA_FILES[@]}" -gt 0 ]; then
    log "Archiving OTA outputs -> ${RECASAOS_HOST}:${REMOTE_OTA_DIR}/"
    run_cmd rsync -ah --partial --info=progress2 "${OTA_FILES[@]}" "${RECASAOS_HOST}:${REMOTE_OTA_DIR}/"
fi

# 2. Enforce retention on ReCasaOS VM (keep newest KEEP_BUILDS per file class)
if [ "$KEEP_BUILDS" -gt 0 ]; then
    log "Enforcing retention on ${RECASAOS_HOST} (keep newest ${KEEP_BUILDS} per category)..."
    PRUNE_SCRIPT="set -e
prune_glob() {
    dir=\"\$1\"; pattern=\"\$2\"; keep=\"\$3\"
    [ -d \"\$dir\" ] || return 0
    files=\$(ls -1t \"\$dir\"/\$pattern 2>/dev/null || true)
    count=0
    while IFS= read -r f; do
        [ -n \"\$f\" ] || continue
        count=\$((count + 1))
        if [ \"\$count\" -gt \"\$keep\" ]; then
            echo \"  pruning \$(basename \"\$f\")\"
            rm -f -- \"\$f\"
        fi
    done <<END_LIST
\$files
END_LIST
}
prune_glob '${REMOTE_TF_DIR}' '*-target_files.zip' '${KEEP_BUILDS}'
prune_glob '${REMOTE_OTA_DIR}' '*-${DEVICE}.zip' '${KEEP_BUILDS}'
prune_glob '${REMOTE_OTA_DIR}' '*-${DEVICE}-delta.zip' '${KEEP_BUILDS}'
df -h '${RECASAOS_BASE}' | tail -n 1"
    run_cmd ssh "$RECASAOS_HOST" "$PRUNE_SCRIPT"
fi

# 3. Optional public publish targets
if [ "$PUBLISH_DELTA_GH" = "1" ] && [ -n "$DELTA_ZIP" ]; then
    command -v gh >/dev/null 2>&1 || die "gh CLI not found; install GitHub CLI to use PUBLISH_DELTA_GH"
    [ -n "$RELEASE_TAG" ] || die "Could not determine GitHub release tag; set GH_OTA_TAG in $CONFIG_FILE"
    log "Publishing delta zip to GitHub Releases (${GH_OTA_REPO} tag ${RELEASE_TAG})..."
    run_cmd gh release upload "$RELEASE_TAG" "$DELTA_ZIP" --repo "$GH_OTA_REPO" --clobber
fi

if [ "$PUBLISH_FULL_SF" = "1" ]; then
    [ -n "$SF_USER" ] || die "SF_USER is empty; set SF_USER in $CONFIG_FILE"
    log "Publishing full zip to SourceForge (${SF_PROJECT}/files/${DEVICE}/)..."
    run_cmd rsync -avP --partial -e ssh "$FULL_ZIP" \
        "${SF_USER}@frs.sourceforge.net:/home/frs/project/${SF_PROJECT}/${DEVICE}/"
fi

if [ "$PUBLISH_R2" = "1" ]; then
    command -v rclone >/dev/null 2>&1 || die "rclone not found; install rclone to use PUBLISH_R2"
    [ -n "$R2_REMOTE" ] || die "R2_REMOTE is empty; set R2_REMOTE in $CONFIG_FILE (e.g. r2:predatoros-ota)"
    log "Publishing OTA packages to Cloudflare R2 (${R2_REMOTE}/${DEVICE}/)..."
    run_cmd rclone copy --progress "$FULL_ZIP" "${R2_REMOTE}/${DEVICE}/"
    if [ -n "$DELTA_ZIP" ]; then
        run_cmd rclone copy --progress "$DELTA_ZIP" "${R2_REMOTE}/${DEVICE}/"
    fi
fi

log "Done! All transfers completed."

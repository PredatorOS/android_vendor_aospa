#!/usr/bin/env bash
#
# SPDX-FileCopyrightText: The PredatorOS Project
# SPDX-License-Identifier: Apache-2.0
#
# Full-automation PredatorOS OTA archive & publish helper for build servers:
#   - Maintains a local hot cache (~/predator/ota_base/<device>/) so daily
#     --delta builds never re-download target_files.
#   - Compresses target_files.zip with zstd (-T0 -3) when available (~11G -> ~5.5G).
#   - Supports 3 archive backends (ARCHIVE_MODE in ~/.predator-publish.env):
#       1) gdrive-relay  (default, Rp 0): uploads to Google Drive relay folder;
#          Proxmox ReCasaOS auto-drains to its 450 GB /DATA disk and empties
#          Google Drive. On a new build server, --pull-base automatically
#          requests the latest file from Proxmox via the relay and pulls it!
#       2) rclone-direct: stores directly in Google One / Cloudflare R2 via rclone.
#       3) ssh: direct rsync over SSH to a ReCasaOS VM.
#   - Optionally publishes public Delta OTA to GitHub Releases and Full OTA to
#     SourceForge or Cloudflare R2.

set -euo pipefail

CONFIG_FILE="${PREDATOR_PUBLISH_CONFIG:-$HOME/.predator-publish.env}"

usage() {
    cat <<'EOF'
Usage:
  publish_ota.sh --init [--force]
      Create a starter config at ~/.predator-publish.env

  publish_ota.sh <device> [options]
      Update local hot cache, archive target_files + OTA metadata, and publish.

  publish_ota.sh --pull-base <device> [dest_dir]
      Ensure the newest target_files.zip for <device> is ready locally for
      --delta builds (uses local hot cache if present; otherwise fetches from
      Google Drive / Proxmox relay / SSH automatically and decompresses .zst).

Options:
  --zip <path>          Specific full OTA zip (default: newest PredatorOS-*-<device>.zip)
  --dir <path>          Build root directory (default: current directory)
  --mode <mode>         Override ARCHIVE_MODE: gdrive-relay | rclone-direct | ssh | local
  --keep <N>            Remote retention count per device (default: KEEP_BUILDS or 2)
  --no-zstd             Do not compress target_files.zip with zstd before archiving
  --skip-target         Do not archive target_files.zip
  --skip-full           Do not archive full OTA zip to cold storage
  --force-remote        With --pull-base, ignore local hot cache and pull from remote
  --publish-delta-gh    Upload delta zip to GitHub Releases
  --publish-full-sf     Upload full zip to SourceForge FRS
  --publish-r2          Upload full + delta zips to Cloudflare R2 via rclone
  --dry-run             Print actions without transferring or deleting files
  -h, --help            Show this help
EOF
}

write_starter_config() {
    if [ -f "$CONFIG_FILE" ] && [ "$FORCE_INIT" != "1" ]; then
        echo "Config already exists: $CONFIG_FILE (pass --init --force to overwrite)"
        exit 0
    fi
    cat > "$CONFIG_FILE" <<'EOF'
# PredatorOS Full-Automation OTA Publish Config (~/.predator-publish.env)

# Archive backend for target_files (choose one):
#   gdrive-relay  : Upload to Google Drive relay -> Proxmox ReCasaOS auto-drains to 450 GB (Rp 0!)
#   rclone-direct : Store directly in Google One (100 GB+) or Cloudflare R2 via rclone
#   ssh           : Direct rsync over SSH to ReCasaOS VM
#   local         : Local hot cache only (no remote target_files backup)
ARCHIVE_MODE="gdrive-relay"

# Local hot cache on this build server (keeps 1 latest base per device -> 0s download for daily delta)
LOCAL_BASE_DIR="$HOME/predator/ota_base"

# Compress target_files.zip with zstd (-T0 -3) if installed (~11 GB -> ~5.5 GB)
USE_ZSTD=1

# rclone remote root (used by gdrive-relay & rclone-direct)
# Example: "gdrive:PredatorOS-Relay" (for gdrive-relay) or "r2:predatoros-private" (for rclone-direct)
RCLONE_REMOTE="gdrive:PredatorOS-Relay"
RCLONE_CHUNK_SIZE="64M"
RELAY_POLL_SECONDS=15
RELAY_TIMEOUT_SECONDS=3600

# SSH archive settings (only used when ARCHIVE_MODE="ssh")
RECASAOS_HOST="recasaos"
RECASAOS_BASE="/DATA/predatoros"

# Keep newest N archived builds per device (0 = keep all)
KEEP_BUILDS=2

# Also archive full OTA zip into remote cold storage? (0 = keep only target_files + delta + json)
ARCHIVE_FULL_REMOTE=0

# --- Public OTA Publish Targets (for HP PredatorOS Updater & Website) ---

# 1. Delta / Patch OTA (~25 MB) -> GitHub Releases (fast CDN, free, streaming-ready)
PUBLISH_DELTA_GH=1
GH_OTA_REPO="PredatorOS/OTA"
GH_OTA_TAG=""  # Auto-detected from zip version (e.g. 1.0) when empty

# 2. Full OTA (~4.8 GB) -> SourceForge FRS (free unlimited storage)
PUBLISH_FULL_SF=0
SF_USER=""
SF_PROJECT="predatoros"

# 3. Optional: Full + Delta -> Cloudflare R2 via rclone (custom domain dl.domain, $0 egress)
PUBLISH_R2=0
R2_REMOTE=""  # e.g. r2:predatoros-ota
EOF
    chmod 600 "$CONFIG_FILE"
    echo "Created config: $CONFIG_FILE"
    echo "Next: configure rclone remote (e.g. 'rclone config' -> name 'gdrive') and edit $CONFIG_FILE."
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

find_rclone() {
    if command -v rclone >/dev/null 2>&1; then
        command -v rclone
    elif [ -x "$HOME/.local/bin/rclone" ]; then
        echo "$HOME/.local/bin/rclone"
    else
        die "rclone not found. Install rootless in 5s:
  mkdir -p ~/.local/bin && curl -fsSL https://downloads.rclone.org/rclone-current-linux-amd64.zip -o /tmp/rclone.zip && unzip -jo /tmp/rclone.zip '*/rclone' -d ~/.local/bin && chmod +x ~/.local/bin/rclone && rm -f /tmp/rclone.zip"
    fi
}

decompress_if_zst() {
    local archive="$1"
    if [[ "$archive" == *.zst ]]; then
        command -v zstd >/dev/null 2>&1 || die "File is zstd-compressed ($archive) but 'zstd' is not installed."
        local out_zip="${archive%.zst}"
        if [ -f "$out_zip" ]; then
            log "Using already-extracted base: ${out_zip}"
        else
            log "Decompressing $(basename "$archive") -> $(basename "$out_zip")..."
            run_cmd zstd -d -T0 -f "$archive" -o "$out_zip"
        fi
        printf '%s\n' "$out_zip"
    else
        printf '%s\n' "$archive"
    fi
}

# Load user config if present
if [ -f "$CONFIG_FILE" ]; then
    # shellcheck disable=SC1090
    source "$CONFIG_FILE"
fi

ARCHIVE_MODE="${ARCHIVE_MODE:-gdrive-relay}"
LOCAL_BASE_DIR="${LOCAL_BASE_DIR:-$HOME/predator/ota_base}"
USE_ZSTD="${USE_ZSTD:-1}"
RCLONE_REMOTE="${RCLONE_REMOTE:-gdrive:PredatorOS-Relay}"
RCLONE_CHUNK_SIZE="${RCLONE_CHUNK_SIZE:-64M}"
RELAY_POLL_SECONDS="${RELAY_POLL_SECONDS:-15}"
RELAY_TIMEOUT_SECONDS="${RELAY_TIMEOUT_SECONDS:-3600}"
RECASAOS_HOST="${RECASAOS_HOST:-recasaos}"
RECASAOS_BASE="${RECASAOS_BASE:-/DATA/predatoros}"
KEEP_BUILDS="${KEEP_BUILDS:-2}"
ARCHIVE_FULL_REMOTE="${ARCHIVE_FULL_REMOTE:-0}"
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
FORCE_REMOTE=0
FORCE_INIT=0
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
            MODE="init"
            shift
            ;;
        --force)
            FORCE_INIT=1
            shift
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
        --mode)
            shift
            [ $# -gt 0 ] || die "--mode requires gdrive-relay|rclone-direct|ssh|local"
            ARCHIVE_MODE="$1"
            shift
            ;;
        --keep)
            shift
            [ $# -gt 0 ] || die "--keep requires an integer"
            KEEP_BUILDS="$1"
            shift
            ;;
        --no-zstd)
            USE_ZSTD=0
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
        --force-remote)
            FORCE_REMOTE=1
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

if [ "$MODE" = "init" ]; then
    write_starter_config
    exit 0
fi

[ -n "$DEVICE" ] || die "Missing <device> argument (e.g. publish_ota.sh annibale)"
[[ "$DEVICE" =~ ^[A-Za-z0-9._-]+$ ]] || die "Invalid device codename: $DEVICE"
[[ "$KEEP_BUILDS" =~ ^[0-9]+$ ]] || die "--keep must be a non-negative integer"

# ==============================================================================
# MODE: --pull-base <device>
# ==============================================================================
if [ "$MODE" = "pull" ]; then
    PULL_DEST="${PULL_DEST:-${LOCAL_BASE_DIR}/${DEVICE}}"
    mkdir -p "$PULL_DEST"

    # 1. Instant local hot cache hit (unless --force-remote)
    if [ "$FORCE_REMOTE" = "0" ]; then
        LOCAL_HIT="$(find "$PULL_DEST" -maxdepth 1 -type f \( -name '*-target_files.zip' -o -name '*-target_files.zip.zst' \) -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -n 1 | cut -d' ' -f2- || true)"
        if [ -n "$LOCAL_HIT" ]; then
            log "Local hot cache hit: ${LOCAL_HIT}"
            READY_ZIP="$(decompress_if_zst "$LOCAL_HIT")"
            log "Ready! Run your delta build with:"
            echo "  ./rom-build.sh ${DEVICE} --delta \"${READY_ZIP}\""
            exit 0
        fi
    fi

    case "$ARCHIVE_MODE" in
        gdrive-relay)
            RCLONE_BIN="$(find_rclone)"
            REQ_PATH="${RCLONE_REMOTE}/requests/${DEVICE}.req"
            READY_DIR="${RCLONE_REMOTE}/to-server/${DEVICE}"
            log "Requesting latest target_files for ${DEVICE} from Proxmox ReCasaOS via ${RCLONE_REMOTE}..."
            if [ "$DRY_RUN" = "1" ]; then
                echo "[dry-run] ${RCLONE_BIN} rcat ${REQ_PATH}"
                echo "[dry-run] wait for ${READY_DIR}/.ready (poll every ${RELAY_POLL_SECONDS}s)"
                echo "[dry-run] ${RCLONE_BIN} move --progress ${READY_DIR}/ ${PULL_DEST}/"
                exit 0
            fi
            printf '%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" | "$RCLONE_BIN" rcat "$REQ_PATH"
            log "Request sent (${REQ_PATH}). Waiting for Proxmox worker to upload to ${READY_DIR}/..."
            WAITED=0
            while true; do
                if "$RCLONE_BIN" lsf "${READY_DIR}" 2>/dev/null | grep -qx '\.ready'; then
                    break
                fi
                if [ "$WAITED" -ge "$RELAY_TIMEOUT_SECONDS" ]; then
                    die "Timed out waiting for Proxmox relay after ${RELAY_TIMEOUT_SECONDS}s. Check predator-relay-worker on Proxmox."
                fi
                sleep "$RELAY_POLL_SECONDS"
                WAITED=$((WAITED + RELAY_POLL_SECONDS))
                printf '  waiting... (%ds)\r' "$WAITED"
            done
            printf '\n'
            log "Proxmox upload complete! Moving from Google Drive -> ${PULL_DEST}/ (empties GDrive)..."
            "$RCLONE_BIN" move --progress --transfers 4 --drive-chunk-size "$RCLONE_CHUNK_SIZE" \
                --drive-use-trash=false --exclude '.ready' "${READY_DIR}/" "${PULL_DEST}/"
            "$RCLONE_BIN" deletefile --drive-use-trash=false "${READY_DIR}/.ready" 2>/dev/null || true
            ;;

        rclone-direct)
            RCLONE_BIN="$(find_rclone)"
            REMOTE_DIR="${RCLONE_REMOTE}/target_files/${DEVICE}"
            log "Finding newest target_files in ${REMOTE_DIR}..."
            if [ "$DRY_RUN" = "1" ]; then
                echo "[dry-run] ${RCLONE_BIN} copy --progress ${REMOTE_DIR}/<latest> ${PULL_DEST}/"
                exit 0
            fi
            LATEST_NAME="$("$RCLONE_BIN" lsf --format "tp" --files-only "${REMOTE_DIR}" 2>/dev/null | sort -r | head -n 1 | cut -d';' -f2- || true)"
            [ -n "$LATEST_NAME" ] || die "No target_files found in ${REMOTE_DIR}"
            log "Downloading ${LATEST_NAME} -> ${PULL_DEST}/"
            "$RCLONE_BIN" copy --progress --drive-chunk-size "$RCLONE_CHUNK_SIZE" \
                "${REMOTE_DIR}/${LATEST_NAME}" "${PULL_DEST}/"
            ;;

        ssh)
            REMOTE_TF_DIR="${RECASAOS_BASE}/target_files/${DEVICE}"
            log "Finding newest target_files on ${RECASAOS_HOST}:${REMOTE_TF_DIR}..."
            if [ "$DRY_RUN" = "1" ]; then
                echo "[dry-run] ssh ${RECASAOS_HOST} ls -1t ${REMOTE_TF_DIR}/*-target_files.zip* | head -n 1"
                exit 0
            fi
            LATEST_REMOTE="$(ssh "$RECASAOS_HOST" "ls -1t '${REMOTE_TF_DIR}'/*-target_files.zip* 2>/dev/null | head -n 1" || true)"
            [ -n "$LATEST_REMOTE" ] || die "No target_files found in ${RECASAOS_HOST}:${REMOTE_TF_DIR}"
            log "Pulling $(basename "$LATEST_REMOTE") -> ${PULL_DEST}/"
            rsync -ah --partial --info=progress2 "${RECASAOS_HOST}:${LATEST_REMOTE}" "${PULL_DEST}/"
            ;;

        local)
            die "No local hot cache found in ${PULL_DEST} and ARCHIVE_MODE=local has no remote."
            ;;

        *)
            die "Unknown ARCHIVE_MODE: ${ARCHIVE_MODE}"
            ;;
    esac

    PULLED="$(find "$PULL_DEST" -maxdepth 1 -type f \( -name '*-target_files.zip' -o -name '*-target_files.zip.zst' \) -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -n 1 | cut -d' ' -f2- || true)"
    [ -n "$PULLED" ] || die "Pull completed but no target_files archive found in ${PULL_DEST}"
    READY_ZIP="$(decompress_if_zst "$PULLED")"
    log "Ready! Run your delta build with:"
    echo "  ./rom-build.sh ${DEVICE} --delta \"${READY_ZIP}\""
    exit 0
fi

# ==============================================================================
# MODE: publish <device>
# ==============================================================================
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

IFS='-' read -r _ DETECTED_VERSION _ <<< "$BASE_NAME"
RELEASE_TAG="${GH_OTA_TAG:-$DETECTED_VERSION}"

log "Build detected for ${DEVICE} (mode: ${ARCHIVE_MODE}):"
echo "  Full OTA     : ${FULL_ZIP} ($(du -h "$FULL_ZIP" | cut -f1))"
[ -n "$DELTA_ZIP" ]        && echo "  Delta OTA    : ${DELTA_ZIP} ($(du -h "$DELTA_ZIP" | cut -f1))"
[ -n "$TARGET_FILES_ZIP" ] && echo "  target_files : ${TARGET_FILES_ZIP} ($(du -h "$TARGET_FILES_ZIP" | cut -f1))"
[ -n "$OTA_JSON" ]         && echo "  OTA JSON     : ${OTA_JSON}"

# 1. Update local hot cache (compress with zstd if enabled & available, keep newest 1 locally)
TARGET_ARCHIVE_FILE=""
if [ "$SKIP_TARGET" = "0" ] && [ -n "$TARGET_FILES_ZIP" ]; then
    HOT_DIR="${LOCAL_BASE_DIR}/${DEVICE}"
    run_cmd mkdir -p "$HOT_DIR"
    if [ "$USE_ZSTD" = "1" ] && command -v zstd >/dev/null 2>&1; then
        TARGET_ARCHIVE_FILE="${HOT_DIR}/$(basename "$TARGET_FILES_ZIP").zst"
        log "Compressing target_files with zstd (-T0 -3) -> ${TARGET_ARCHIVE_FILE}..."
        run_cmd zstd -T0 -3 -f "$TARGET_FILES_ZIP" -o "$TARGET_ARCHIVE_FILE"
        if [ "$DRY_RUN" = "0" ] && [ -f "$TARGET_ARCHIVE_FILE" ]; then
            log "Compressed size: $(du -h "$TARGET_ARCHIVE_FILE" | cut -f1)"
        fi
    else
        TARGET_ARCHIVE_FILE="${HOT_DIR}/$(basename "$TARGET_FILES_ZIP")"
        log "Updating local hot cache -> ${TARGET_ARCHIVE_FILE}"
        run_cmd cp -f "$TARGET_FILES_ZIP" "$TARGET_ARCHIVE_FILE"
    fi
    # Keep only the newest archive in local hot cache to save ServerHive disk
    if [ "$DRY_RUN" = "0" ]; then
        find "$HOT_DIR" -maxdepth 1 -type f \( -name '*-target_files.zip' -o -name '*-target_files.zip.zst' \) ! -path "$TARGET_ARCHIVE_FILE" -delete
    else
        echo "[dry-run] prune older local hot-cache target_files in ${HOT_DIR}"
    fi
fi

# 2. Archive target_files (+ metadata) to configured cold backend
case "$ARCHIVE_MODE" in
    gdrive-relay)
        RCLONE_BIN="$(find_rclone)"
        if [ -n "$TARGET_ARCHIVE_FILE" ]; then
            DEST="${RCLONE_REMOTE}/to-proxmox/target_files/${DEVICE}/"
            log "Uploading target_files to Google Drive relay -> ${DEST}"
            run_cmd "$RCLONE_BIN" copy --progress --drive-chunk-size "$RCLONE_CHUNK_SIZE" \
                "$TARGET_ARCHIVE_FILE" "$DEST"
        fi
        OTA_DEST="${RCLONE_REMOTE}/to-proxmox/ota/${DEVICE}/"
        [ -n "$DELTA_ZIP" ] && run_cmd "$RCLONE_BIN" copy --progress --drive-chunk-size "$RCLONE_CHUNK_SIZE" "$DELTA_ZIP" "$OTA_DEST"
        [ -n "$OTA_JSON" ]  && run_cmd "$RCLONE_BIN" copy --progress "$OTA_JSON" "$OTA_DEST"
        if [ "$ARCHIVE_FULL_REMOTE" = "1" ] && [ "$SKIP_FULL" = "0" ]; then
            run_cmd "$RCLONE_BIN" copy --progress --drive-chunk-size "$RCLONE_CHUNK_SIZE" "$FULL_ZIP" "$OTA_DEST"
        fi
        log "Relay upload complete! Proxmox worker will auto-move to /DATA/predatoros/ and clear Google Drive."
        ;;

    rclone-direct)
        RCLONE_BIN="$(find_rclone)"
        if [ -n "$TARGET_ARCHIVE_FILE" ]; then
            DEST="${RCLONE_REMOTE}/target_files/${DEVICE}"
            log "Uploading target_files -> ${DEST}/"
            run_cmd "$RCLONE_BIN" copy --progress --drive-chunk-size "$RCLONE_CHUNK_SIZE" \
                "$TARGET_ARCHIVE_FILE" "${DEST}/"
            if [ "$KEEP_BUILDS" -gt 0 ] && [ "$DRY_RUN" = "0" ]; then
                log "Pruning old remote target_files in ${DEST} (keep newest ${KEEP_BUILDS})..."
                "$RCLONE_BIN" lsf --format "tp" --files-only "${DEST}" 2>/dev/null \
                    | sort -r | tail -n +"$((KEEP_BUILDS + 1))" | cut -d';' -f2- \
                    | while IFS= read -r old_file; do
                        [ -n "$old_file" ] || continue
                        echo "  pruning ${old_file}"
                        "$RCLONE_BIN" deletefile --drive-use-trash=false "${DEST}/${old_file}"
                    done
            fi
        fi
        ;;

    ssh)
        REMOTE_TF_DIR="${RECASAOS_BASE}/target_files/${DEVICE}"
        REMOTE_OTA_DIR="${RECASAOS_BASE}/ota/${DEVICE}"
        log "Ensuring remote directories on ${RECASAOS_HOST}..."
        run_cmd ssh "$RECASAOS_HOST" "mkdir -p '${REMOTE_TF_DIR}' '${REMOTE_OTA_DIR}'"
        if [ -n "$TARGET_ARCHIVE_FILE" ]; then
            log "Archiving target_files -> ${RECASAOS_HOST}:${REMOTE_TF_DIR}/"
            run_cmd rsync -ah --partial --info=progress2 "$TARGET_ARCHIVE_FILE" "${RECASAOS_HOST}:${REMOTE_TF_DIR}/"
        fi
        OTA_FILES=()
        [ "$ARCHIVE_FULL_REMOTE" = "1" ] && [ "$SKIP_FULL" = "0" ] && OTA_FILES+=("$FULL_ZIP")
        [ -n "$DELTA_ZIP" ] && OTA_FILES+=("$DELTA_ZIP")
        [ -n "$OTA_JSON" ] && OTA_FILES+=("$OTA_JSON")
        if [ "${#OTA_FILES[@]}" -gt 0 ]; then
            log "Archiving OTA outputs -> ${RECASAOS_HOST}:${REMOTE_OTA_DIR}/"
            run_cmd rsync -ah --partial --info=progress2 "${OTA_FILES[@]}" "${RECASAOS_HOST}:${REMOTE_OTA_DIR}/"
        fi
        if [ "$KEEP_BUILDS" -gt 0 ]; then
            log "Enforcing retention on ${RECASAOS_HOST} (keep newest ${KEEP_BUILDS})..."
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
prune_glob '${REMOTE_TF_DIR}' '*-target_files.zip*' '${KEEP_BUILDS}'
prune_glob '${REMOTE_OTA_DIR}' '*-${DEVICE}.zip' '${KEEP_BUILDS}'
prune_glob '${REMOTE_OTA_DIR}' '*-${DEVICE}-delta.zip' '${KEEP_BUILDS}'
df -h '${RECASAOS_BASE}' | tail -n 1"
            run_cmd ssh "$RECASAOS_HOST" "$PRUNE_SCRIPT"
        fi
        ;;

    local)
        log "ARCHIVE_MODE=local: kept hot cache in ${LOCAL_BASE_DIR}/${DEVICE} only."
        ;;

    *)
        die "Unknown ARCHIVE_MODE: ${ARCHIVE_MODE}"
        ;;
esac

# 3. Publish public OTA packages (for PredatorOS Updater & Website)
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
    RCLONE_BIN="$(find_rclone)"
    [ -n "$R2_REMOTE" ] || die "R2_REMOTE is empty; set R2_REMOTE in $CONFIG_FILE (e.g. r2:predatoros-ota)"
    log "Publishing OTA packages to Cloudflare R2 (${R2_REMOTE}/${DEVICE}/)..."
    run_cmd "$RCLONE_BIN" copy --progress "$FULL_ZIP" "${R2_REMOTE}/${DEVICE}/"
    [ -n "$DELTA_ZIP" ] && run_cmd "$RCLONE_BIN" copy --progress "$DELTA_ZIP" "${R2_REMOTE}/${DEVICE}/"
fi

log "Done! All automation steps completed."

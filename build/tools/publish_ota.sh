#!/usr/bin/env bash
#
# SPDX-FileCopyrightText: The PredatorOS Project
# SPDX-License-Identifier: Apache-2.0
#
# Full-automation PredatorOS OTA archive & publish helper for build servers:
#   - Maintains a local hot cache (~/predator/ota_base/<device>/) via hardlink
#     (0 extra disk space on same filesystem) so daily --delta builds never
#     re-download target_files.
#   - Default mode (ARCHIVE_MODE="pixeldrain", PUBLISH_FULL_PD=1):
#       * Uses PixelDrain's REST API (inspired by Saikrishna1504/PixelDrain_Upload)
#         via curl + API key — no SFTP/rsync required.
#       * Full OTA (<= 9.5 GB)        -> PixelDrain, automatically rewriting the
#         Full OTA download URL in <device>.json before committing to PredatorOS/OTA.
#       * target_files.zip (any size) -> Always compressed with zstd (-T0) before
#         uploading to PixelDrain (or any remote archive backend), shrinking 11 GB
#         bases well below PixelDrain's 6 GB/day free download throttle & 10 GB
#         per-file limit; still auto-splits if > 9.5 GB + SHA-256 .meta manifest;
#         --pull-base pulls, reassembles, decompresses, and verifies SHA-256.
#       * Delta OTA (<= 1950 MiB)     -> GitHub Releases (PredatorOS/OTA)
#         Automatically falls back to PixelDrain (or SourceForge if PUBLISH_FULL_SF=1)
#         if > 1950 MiB, matching gen_ota_json.py.
#   - Also supports sourceforge, gdrive-relay, rclone-direct, ssh, and local archive modes.

set -euo pipefail

CONFIG_FILE="${PREDATOR_PUBLISH_CONFIG:-$HOME/.predator-publish.env}"

# Safe ceilings matching gen_ota_json.py, SourceForge FRS, & PixelDrain documentation:
# - GitHub Releases hard limit is 2 GiB (2,147,483,648 B); use 1950 MiB margin.
# - SourceForge mirror replication hard limit is 10 GB per file; split above 9.5 GB.
# - PixelDrain free tier hard limit is 10 GB per file; split above 9.5 GB.
GH_MAX_DELTA_BYTES="${GH_MAX_DELTA_BYTES:-$((1950 * 1024 * 1024))}"
SF_MAX_FILE_BYTES="${SF_MAX_FILE_BYTES:-$((9500 * 1000 * 1000))}"
SF_CHUNK_SIZE="${SF_CHUNK_SIZE:-4000M}"
PD_MAX_FILE_BYTES="${PD_MAX_FILE_BYTES:-$((9500 * 1000 * 1000))}"
PD_CHUNK_SIZE="${PD_CHUNK_SIZE:-4000M}"

usage() {
    cat <<'EOF'
Usage:
  publish_ota.sh --init [--force]
      Create a starter config at ~/.predator-publish.env

  publish_ota.sh <device> [options]
      Update local hot cache, publish Delta + OTA JSON first, then Full OTA
      and archive target_files.

  publish_ota.sh --pull-base <device> [dest_dir]
      Ensure the newest target_files.zip for <device> is ready locally for
      --delta builds (uses local hot cache if present; otherwise pulls from
      SourceForge / PixelDrain / configured archive backend, reassembles chunks,
      and verifies SHA-256).

  publish_ota.sh --pd-upload <file>
      Upload any single file directly to PixelDrain (pdup-style) and print links.

Options:
  --zip <path>          Specific full OTA zip (default: newest PredatorOS-*-<device>.zip)
  --dir <path>          Build root directory (default: current directory)
  --mode <mode>         Override ARCHIVE_MODE: pixeldrain | sourceforge | gdrive-relay | rclone-direct | ssh | local
  --keep <N>            Retention count per device for target_files (default: KEEP_BUILDS or 2)
  --skip-target         Do not archive target_files.zip
  --skip-full           Do not publish/archive full OTA zip
  --skip-delta          Do not publish delta OTA zip
  --skip-ota-json       Do not auto-commit <device>.json to PredatorOS/OTA
  --force-remote        With --pull-base, ignore local hot cache and pull from remote
  --print-path          With --pull-base, print only the resolved target_files.zip path to stdout
  --allow-missing       With --pull-base, exit 0 with empty output if no previous build exists yet
  --publish-delta-gh    Upload delta zip to GitHub Releases (auto-fallback to PixelDrain/SF if > 1950 MiB)
  --publish-full-pd     Upload full zip to PixelDrain & update <device>.json URL (default; disables SF unless --publish-full-sf is also passed)
  --publish-full-sf     Upload full zip to SourceForge FRS (disables PixelDrain unless --publish-full-pd is also passed)
  --pd-api-key <key>    Override PIXELDRAIN_API_KEY for this run
  --pd-bypass           Use https://cdn.pixeldrain.eu.cc/{id} in <device>.json instead of official API direct link
  --zstd-level <N>      zstd compression level for target_files.zip (default: ZSTD_LEVEL or 9)
  --no-compress         Disable automatic zstd compression of target_files.zip
  --publish-ota-json    Auto-commit <device>.json to PredatorOS/OTA (right after delta if present, else after full)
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

# Archive backend for target_files:
#   pixeldrain    : (Default) PixelDrain REST API (no SFTP needed, free tier 10 GB/file;
#                   auto-splits > 9.5 GB into 4 GB chunks + SHA-256 .meta). Requires PIXELDRAIN_API_KEY.
#   sourceforge   : SourceForge /files/target_files/<device>/ (Rp 0 unlimited, multi-maintainer;
#                   auto-splits > 9.5 GB into 4 GB chunks + SHA-256 manifest)
#   gdrive-relay  : Google Drive 15 GB relay -> Proxmox ReCasaOS 450 GB auto-drain
#   rclone-direct : Store directly in Google One (100 GB+) or Cloudflare R2 via rclone
#   ssh           : Direct rsync over SSH to ReCasaOS VM
#   local         : Local hot cache only (no remote target_files backup)
ARCHIVE_MODE="pixeldrain"

# Local hot cache on this build server (hardlinks newest base -> 0 extra GB, 0s daily delta)
LOCAL_BASE_DIR="$HOME/predator/ota_base"

# Keep newest N archived target_files builds per device (0 = keep all)
KEEP_BUILDS=2

# Always compress target_files.zip with multi-threaded zstd before uploading to remote archive
# (shrinks ~11 GB target_files well below PixelDrain's 6 GB/day download throttle & 10 GB file cap).
COMPRESS_TARGET_FILES=1
ZSTD_LEVEL=9

# --- PixelDrain Settings (Default Full OTA + target_files + oversized Delta fallback) ---
# Get your API key from https://pixeldrain.com/user/api_keys (inspired by Saikrishna1504/PixelDrain_Upload).
PUBLISH_FULL_PD=1
PIXELDRAIN_API_KEY=""
# Direct download URL template written into <device>.json (supports {id}):
#   https://pixeldrain.com/api/file/{id}?download  (official direct download, supports Range/streaming)
#   https://cdn.pixeldrain.eu.cc/{id}              (quota-bypass link from PixelDrain_Upload)
PIXELDRAIN_URL_TEMPLATE="https://pixeldrain.com/api/file/{id}?download"

# --- Optional: SourceForge FRS Settings (alternative to PixelDrain) ---
# Set PUBLISH_FULL_SF=1, PUBLISH_FULL_PD=0, ARCHIVE_MODE="sourceforge", and add your SSH key in SF settings.
PUBLISH_FULL_SF=0
SF_USER=""
SF_PROJECT="predatoros"

# --- GitHub Settings (Delta OTA <= 1950 MiB + auto-commit <device>.json & archive/<device>.json) ---
PUBLISH_DELTA_GH=1
PUBLISH_OTA_JSON=1
ARCHIVE_OTA_HISTORY=1
KEEP_ARCHIVE_BUILDS=20
GH_OTA_REPO="PredatorOS/OTA"
GH_OTA_BRANCH="main"
GH_OTA_TAG=""  # Auto-detected from zip version (e.g. 1.0) when empty

# --- Optional: Cloudflare R2 / rclone / SSH settings ---
PUBLISH_R2=0
R2_REMOTE=""  # e.g. r2:predatoros-ota
RCLONE_REMOTE="gdrive:PredatorOS-Relay"
RCLONE_CHUNK_SIZE="64M"
RELAY_POLL_SECONDS=15
RELAY_TIMEOUT_SECONDS=3600
RECASAOS_HOST="recasaos"
RECASAOS_BASE="/DATA/predatoros"
ARCHIVE_FULL_REMOTE=0
EOF
    chmod 600 "$CONFIG_FILE"
    echo "Created config: $CONFIG_FILE"
    echo "Edit PIXELDRAIN_API_KEY (from https://pixeldrain.com/user/api_keys) in $CONFIG_FILE before running publish_ota.sh."
}

log() {
    if [ "${PRINT_PATH:-0}" = "1" ]; then
        printf '\033[1;36m[publish_ota]\033[0m %s\n' "$*" >&2
    else
        printf '\033[1;36m[publish_ota]\033[0m %s\n' "$*"
    fi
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

file_size_bytes() {
    stat -c%s "$1"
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

# Compresses $1 into $2/<basename>.zst using multi-threaded zstd when COMPRESS_TARGET_FILES=1.
# Sets: PREPARED_TF_PATH, PREPARED_TF_NAME, PREPARED_TF_COMPRESSION, PREPARED_TF_SHA256
prepare_target_files_upload() {
    local src_file="$1"
    local stage_dir="$2"
    local src_name
    src_name="$(basename "$src_file")"

    PREPARED_TF_PATH="$src_file"
    PREPARED_TF_NAME="$src_name"
    PREPARED_TF_COMPRESSION="none"
    PREPARED_TF_SHA256=""

    if [ "$COMPRESS_TARGET_FILES" != "1" ]; then
        return 0
    fi
    if ! command -v zstd >/dev/null 2>&1; then
        warn "zstd not found (install via 'sudo apt install zstd'); uploading ${src_name} uncompressed."
        return 0
    fi

    local dst_file="${stage_dir}/${src_name}.zst"
    if [ "$DRY_RUN" = "1" ]; then
        echo "[dry-run] zstd -T0 -${ZSTD_LEVEL} -f -o ${dst_file} ${src_file}"
        PREPARED_TF_PATH="$dst_file"
        PREPARED_TF_NAME="${src_name}.zst"
        PREPARED_TF_COMPRESSION="zstd"
        return 0
    fi

    local orig_bytes orig_hr
    orig_bytes="$(file_size_bytes "$src_file")"
    orig_hr="$(du -h "$src_file" | cut -f1)"
    log "Compressing ${src_name} (${orig_hr}) with zstd -T0 -${ZSTD_LEVEL}..."
    zstd -T0 "-${ZSTD_LEVEL}" -f -o "$dst_file" "$src_file"

    local comp_bytes comp_hr pct_saved
    comp_bytes="$(file_size_bytes "$dst_file")"
    comp_hr="$(du -h "$dst_file" | cut -f1)"
    pct_saved="$(python3 -c 'import sys; o, c = int(sys.argv[1]), int(sys.argv[2]); print(round((1 - c / o) * 100, 1) if o > 0 else 0)' "$orig_bytes" "$comp_bytes")"
    log "Compressed ${src_name}: ${orig_hr} -> ${comp_hr} (${pct_saved}% smaller)"

    PREPARED_TF_PATH="$dst_file"
    PREPARED_TF_NAME="${src_name}.zst"
    PREPARED_TF_COMPRESSION="zstd"
    PREPARED_TF_SHA256="$(sha256sum "$dst_file" | awk '{print $1}')"
}

decompress_zst_to_zip() {
    local zst_file="$1"
    local out_zip="$2"
    local expected_zst_sha="${3:-}"
    if [ -n "$expected_zst_sha" ]; then
        log "Verifying compressed SHA-256 of $(basename "$zst_file")..."
        local actual_zst_sha
        actual_zst_sha="$(sha256sum "$zst_file" | awk '{print $1}')"
        if [ "$actual_zst_sha" != "$expected_zst_sha" ]; then
            rm -f -- "$zst_file"
            die "Compressed SHA-256 mismatch! Expected ${expected_zst_sha}, got ${actual_zst_sha}"
        fi
    fi
    command -v zstd >/dev/null 2>&1 || die "zstd is required to decompress $(basename "$zst_file"); install zstd (e.g. sudo apt install zstd)"
    log "Decompressing $(basename "$zst_file") -> $(basename "$out_zip")..."
    zstd -d -T0 -f "$zst_file" -o "${out_zip}.tmp"
    mv -f "${out_zip}.tmp" "$out_zip"
    rm -f -- "$zst_file"
}

sf_ensure_dir() {
    local rel_path="$1"
    [ -n "$SF_USER" ] || die "SF_USER is empty; set SF_USER in $CONFIG_FILE"
    local base="/home/frs/project/${SF_PROJECT}"
    local cur="$base"
    local batch=""
    IFS='/' read -r -a segs <<< "$rel_path"
    for seg in "${segs[@]}"; do
        [ -n "$seg" ] || continue
        cur="${cur}/${seg}"
        batch+="-mkdir ${cur}"$'\n'
    done
    if [ "$DRY_RUN" = "1" ]; then
        echo "[dry-run] sftp -b - ${SF_USER}@frs.sourceforge.net (mkdir ${cur})"
    else
        printf '%s' "$batch" | sftp -q -o BatchMode=no -b - "${SF_USER}@frs.sourceforge.net" >/dev/null 2>&1 || true
    fi
}

sf_upload_raw() {
    local local_file="$1"
    local rel_dir="$2"
    [ -n "$SF_USER" ] || die "SF_USER is empty; set SF_USER in $CONFIG_FILE"
    if [ "$DRY_RUN" = "0" ]; then
        local sz
        sz="$(file_size_bytes "$local_file")"
        if [ "$sz" -gt "$SF_MAX_FILE_BYTES" ]; then
            die "$(basename "$local_file") is ${sz} bytes (>9.5 GB SourceForge mirror limit!)."
        fi
    fi
    sf_ensure_dir "$rel_dir"
    run_cmd rsync -avP --partial -e ssh "$local_file" \
        "${SF_USER}@frs.sourceforge.net:/home/frs/project/${SF_PROJECT}/${rel_dir}/"
}

sf_upload_target_files() {
    local tf_file="$1"
    local rel_dir="target_files/${DEVICE}"
    local tf_name
    tf_name="$(basename "$tf_file")"
    local tf_size
    tf_size="$(file_size_bytes "$tf_file")"

    sf_ensure_dir "$rel_dir"

    if [ "$DRY_RUN" = "1" ]; then
        local dry_upload_name="$tf_name"
        if [ "$COMPRESS_TARGET_FILES" = "1" ]; then
            echo "[dry-run] zstd -T0 -${ZSTD_LEVEL} -f -o <stage>/${tf_name}.zst ${tf_file}"
            dry_upload_name="${tf_name}.zst"
        fi
        if [ "$tf_size" -gt "$SF_MAX_FILE_BYTES" ]; then
            log "${dry_upload_name} -> would split into ${SF_CHUNK_SIZE} parts if > 9.5 GB after compression"
            echo "[dry-run] split -b ${SF_CHUNK_SIZE} -d -a 2 <stage>/${dry_upload_name} <stage>/${dry_upload_name}.part"
            echo "[dry-run] rsync -avP --partial -e ssh <stage>/${dry_upload_name}.part* ${SF_USER}@frs.sourceforge.net:/home/frs/project/${SF_PROJECT}/${rel_dir}/"
        else
            log "Uploading ${dry_upload_name} -> SourceForge (${rel_dir}/)..."
            echo "[dry-run] rsync -avP --partial -e ssh <stage>/${dry_upload_name} ${SF_USER}@frs.sourceforge.net:/home/frs/project/${SF_PROJECT}/${rel_dir}/"
        fi
        echo "[dry-run] rsync -avP --partial -e ssh <stage>/${tf_name}.meta ${SF_USER}@frs.sourceforge.net:/home/frs/project/${SF_PROJECT}/${rel_dir}/"
        return 0
    fi

    mkdir -p "${LOCAL_BASE_DIR}/${DEVICE}"
    local tmp_stage
    tmp_stage="$(mktemp -d "${LOCAL_BASE_DIR}/${DEVICE}/.sf_stage.XXXXXX")"
    trap 'rm -rf "$tmp_stage"' RETURN

    log "Computing SHA-256 for ${tf_name}..."
    local tf_sha
    tf_sha="$(sha256sum "$tf_file" | awk '{print $1}')"

    prepare_target_files_upload "$tf_file" "$tmp_stage"
    local upload_path="$PREPARED_TF_PATH"
    local upload_name="$PREPARED_TF_NAME"
    local upload_size
    upload_size="$(file_size_bytes "$upload_path")"

    local part_names=()
    if [ "$upload_size" -gt "$SF_MAX_FILE_BYTES" ]; then
        log "${upload_name} ($(du -h "$upload_path" | cut -f1)) > 9.5 GB SourceForge limit -> splitting into ${SF_CHUNK_SIZE} parts..."
        split -b "$SF_CHUNK_SIZE" -d -a 2 -- "$upload_path" "${tmp_stage}/${upload_name}.part"
        if [ "$PREPARED_TF_COMPRESSION" = "zstd" ]; then
            rm -f -- "$upload_path"
        fi
        local part
        for part in "${tmp_stage}/${upload_name}".part*; do
            part_names+=("$(basename "$part")")
            log "Uploading $(basename "$part") ($(du -h "$part" | cut -f1)) -> SourceForge (${rel_dir}/)..."
            rsync -avP --partial -e ssh "$part" \
                "${SF_USER}@frs.sourceforge.net:/home/frs/project/${SF_PROJECT}/${rel_dir}/"
            rm -f -- "$part"
        done
    else
        part_names=("$upload_name")
        log "Uploading ${upload_name} -> SourceForge (${rel_dir}/)..."
        sf_upload_raw "$upload_path" "$rel_dir"
        if [ "$PREPARED_TF_COMPRESSION" = "zstd" ]; then
            rm -f -- "$upload_path"
        fi
    fi

    local meta_file="${tmp_stage}/${tf_name}.meta"
    {
        echo "filename=${tf_name}"
        echo "sha256=${tf_sha}"
        echo "size=${tf_size}"
        echo "compression=${PREPARED_TF_COMPRESSION}"
        if [ "$PREPARED_TF_COMPRESSION" = "zstd" ]; then
            echo "compressed_filename=${upload_name}"
            echo "compressed_sha256=${PREPARED_TF_SHA256}"
            echo "compressed_size=${upload_size}"
        fi
        echo "parts=${part_names[*]}"
    } > "$meta_file"

    log "Uploading manifest ${tf_name}.meta -> SourceForge (${rel_dir}/)..."
    rsync -avP --partial -e ssh "$meta_file" \
        "${SF_USER}@frs.sourceforge.net:/home/frs/project/${SF_PROJECT}/${rel_dir}/"
}

sf_prune_target_files() {
    local rel_dir="target_files/${DEVICE}"
    local remote_dir="/home/frs/project/${SF_PROJECT}/${rel_dir}"
    [ "$KEEP_BUILDS" -gt 0 ] || return 0
    [ -n "$SF_USER" ] || return 0
    log "Enforcing retention on SourceForge (${rel_dir}, keep newest ${KEEP_BUILDS})..."
    if [ "$DRY_RUN" = "1" ]; then
        echo "[dry-run] sftp ls -1t ${remote_dir} and remove builds older than ${KEEP_BUILDS}"
        return 0
    fi
    local all_files
    all_files="$(printf 'ls -1t %s\n' "$remote_dir" | sftp -q -b - "${SF_USER}@frs.sourceforge.net" 2>/dev/null \
        | grep -E 'target_files\.zip' || true)"
    local metas
    metas="$(printf '%s\n' "$all_files" | grep -E '\.meta$' || true)"
    local count=0
    local rm_batch=""
    while IFS= read -r meta_path; do
        [ -n "$meta_path" ] || continue
        count=$((count + 1))
        if [ "$count" -gt "$KEEP_BUILDS" ]; then
            local base_prefix="${meta_path%.meta}"
            echo "  pruning $(basename "$base_prefix") (+ chunks/meta)"
            while IFS= read -r candidate; do
                case "$candidate" in
                    "$base_prefix"|"$base_prefix.meta"|"$base_prefix.zst"|"$base_prefix.part"*|"$base_prefix.zst.part"*)
                        rm_batch+="rm ${candidate}"$'\n'
                        ;;
                esac
            done <<< "$all_files"
        fi
    done <<< "$metas"
    if [ -n "$rm_batch" ]; then
        printf '%s' "$rm_batch" | sftp -q -b - "${SF_USER}@frs.sourceforge.net" >/dev/null 2>&1 || true
    fi
}

sf_find_latest_rss() {
    local project="$1"
    local device="$2"
    local rss_url="https://sourceforge.net/projects/${project}/rss?path=/target_files/${device}"
    python3 - "$rss_url" <<'PY'
import email.utils, sys, urllib.request, xml.etree.ElementTree as ET
url = sys.argv[1]
req = urllib.request.Request(url, headers={"User-Agent": "PredatorOS-UpdaterTools/1.0"})
try:
    with urllib.request.urlopen(req, timeout=20) as resp:
        xml_data = resp.read()
except Exception:
    sys.exit(0)
root = ET.fromstring(xml_data)
metas = []
singles = []
for item in root.findall("./channel/item"):
    link = (item.findtext("link") or "").strip()
    title = (item.findtext("title") or "").strip()
    pub = (item.findtext("pubDate") or "").strip()
    ts = 0.0
    if pub:
        try:
            ts = email.utils.parsedate_to_datetime(pub).timestamp()
        except Exception:
            ts = 0.0
    name = title.rsplit("/", 1)[-1]
    if name.endswith("-target_files.zip.meta"):
        metas.append((ts, name, link))
    elif name.endswith(("-target_files.zip", "-target_files.zip.zst")):
        singles.append((ts, name, link))
if metas:
    metas.sort(key=lambda x: (x[0], x[1]), reverse=True)
    _, name, link = metas[0]
    print(f"meta\t{name}\t{link}")
elif singles:
    singles.sort(key=lambda x: (x[0], x[1]), reverse=True)
    _, name, link = singles[0]
    print(f"single\t{name}\t{link}")
PY
}

sf_download_part() {
    local rel_dir="$1"
    local filename="$2"
    local dest_path="$3"
    local url="https://sourceforge.net/projects/${SF_PROJECT}/files/${rel_dir}/${filename}/download"
    log "Downloading ${filename} from SourceForge CDN..."
    if ! curl -fSL -C - "$url" -o "$dest_path"; then
        if [ -n "$SF_USER" ]; then
            warn "CDN download failed for ${filename}; retrying directly via rsync from frs.sourceforge.net..."
            rsync -avP --partial -e ssh \
                "${SF_USER}@frs.sourceforge.net:/home/frs/project/${SF_PROJECT}/${rel_dir}/${filename}" \
                "$dest_path"
        else
            die "Failed to download ${url}"
        fi
    fi
}

pd_download_url() {
    local file_id="$1"
    local placeholder='{id}'
    printf '%s' "${PIXELDRAIN_URL_TEMPLATE//"$placeholder"/$file_id}"
}

pd_url_encode() {
    python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$1"
}

pd_parse_upload_id() {
    if command -v jq >/dev/null 2>&1; then
        printf '%s' "$1" | jq -r '.id // empty' 2>/dev/null || true
    else
        python3 -c 'import json, sys
try:
    data = json.loads(sys.stdin.read())
    val = data.get("id")
    print(val if val else "")
except Exception:
    pass' <<< "$1"
    fi
}

pd_upload_file() {
    local local_file="$1"
    local remote_name="${2:-$(basename "$local_file")}"
    [ -n "$PIXELDRAIN_API_KEY" ] || die "PIXELDRAIN_API_KEY is empty; get your API key from https://pixeldrain.com/user/api_keys and set PIXELDRAIN_API_KEY in $CONFIG_FILE"
    [ -f "$local_file" ] || die "File not found: ${local_file}"

    LAST_PD_FILE_ID=""
    LAST_PD_DOWNLOAD_URL=""

    local encoded_name
    encoded_name="$(pd_url_encode "$remote_name")"
    local upload_url="https://pixeldrain.com/api/file/${encoded_name}"

    if [ "$DRY_RUN" = "1" ]; then
        echo "[dry-run] curl -T ${local_file} -u :*** ${upload_url} --progress-bar"
        LAST_PD_FILE_ID="DRYRUN_ID"
        LAST_PD_DOWNLOAD_URL="$(pd_download_url "$LAST_PD_FILE_ID")"
        return 0
    fi

    local sz
    sz="$(file_size_bytes "$local_file")"
    if [ "$PD_MAX_FILE_BYTES" -gt 0 ] && [ "$sz" -gt "$PD_MAX_FILE_BYTES" ]; then
        die "${remote_name} is ${sz} bytes (> PixelDrain ceiling ${PD_MAX_FILE_BYTES} B; raise PD_MAX_FILE_BYTES if on a paid plan)."
    fi

    log "Uploading ${remote_name} ($(du -h "$local_file" | cut -f1)) -> PixelDrain..."
    local response
    response="$(curl -T "$local_file" -u ":${PIXELDRAIN_API_KEY}" "$upload_url" --progress-bar)" \
        || die "curl failed uploading ${remote_name} to PixelDrain"

    local file_id
    file_id="$(pd_parse_upload_id "$response")"
    if [ -z "$file_id" ] || [ "$file_id" = "null" ]; then
        die "PixelDrain upload failed for ${remote_name}: ${response}"
    fi

    LAST_PD_FILE_ID="$file_id"
    LAST_PD_DOWNLOAD_URL="$(pd_download_url "$file_id")"

    log "File uploaded successfully (${remote_name}):"
    echo "  Original link           : https://pixeldrain.com/u/${file_id}"
    echo "  Direct download link    : https://pixeldrain.com/api/file/${file_id}?download"
    echo "  Pd quota bypassed link  : https://cdn.pixeldrain.eu.cc/${file_id}"
}

pd_download_part() {
    local file_id="$1"
    local filename="$2"
    local dest_path="$3"
    local primary_url
    primary_url="$(pd_download_url "$file_id")"
    local official_url="https://pixeldrain.com/api/file/${file_id}?download"
    local auth_args=()
    if [ -n "$PIXELDRAIN_API_KEY" ]; then
        auth_args=(-u ":${PIXELDRAIN_API_KEY}")
    fi
    log "Downloading ${filename} (${file_id}) from PixelDrain..."
    if [[ "$primary_url" == https://pixeldrain.com/* ]]; then
        curl -fSL -C - "${auth_args[@]}" "$primary_url" -o "$dest_path" \
            || die "Failed to download ${primary_url}"
    else
        if ! curl -fSL -C - "$primary_url" -o "$dest_path"; then
            warn "Primary PixelDrain URL failed for ${filename}; retrying official endpoint..."
            curl -fSL -C - "${auth_args[@]}" "$official_url" -o "$dest_path" \
                || die "Failed to download ${official_url}"
        fi
    fi
}

pd_list_user_files() {
    [ -n "$PIXELDRAIN_API_KEY" ] || die "PIXELDRAIN_API_KEY is empty; set PIXELDRAIN_API_KEY in $CONFIG_FILE"
    curl -fsS -u ":${PIXELDRAIN_API_KEY}" "https://pixeldrain.com/api/user/files"
}

pd_find_latest_target_files() {
    local device="$1"
    local files_json
    files_json="$(pd_list_user_files)" || return 0
    python3 -c '
import json, sys

device = sys.argv[1]
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)

files = data.get("files") if isinstance(data, dict) else []
if not isinstance(files, list):
    sys.exit(0)

meta_suffixes = (
    f"-{device}-target_files.zip.meta",
    f"-{device}-signed-target_files.zip.meta",
)
single_suffixes = (
    f"-{device}-target_files.zip",
    f"-{device}-signed-target_files.zip",
    f"-{device}-target_files.zip.zst",
    f"-{device}-signed-target_files.zip.zst",
)

metas = []
singles = []
for f in files:
    if not isinstance(f, dict):
        continue
    name = (f.get("name") or "").strip()
    fid = (f.get("id") or "").strip()
    ts = (f.get("date_upload") or "").strip()
    if not name or not fid:
        continue
    if name.endswith(meta_suffixes):
        metas.append((ts, name, fid))
    elif name.endswith(single_suffixes):
        singles.append((ts, name, fid))

if metas:
    metas.sort(key=lambda x: (x[0], x[1]), reverse=True)
    _, name, fid = metas[0]
    print(f"meta\t{name}\t{fid}")
elif singles:
    singles.sort(key=lambda x: (x[0], x[1]), reverse=True)
    _, name, fid = singles[0]
    print(f"single\t{name}\t{fid}")
' "$device" <<< "$files_json"
}

pd_upload_target_files() {
    local tf_file="$1"
    local tf_name
    tf_name="$(basename "$tf_file")"
    local tf_size
    tf_size="$(file_size_bytes "$tf_file")"

    if [ "$DRY_RUN" = "1" ]; then
        local dry_upload_name="$tf_name"
        if [ "$COMPRESS_TARGET_FILES" = "1" ]; then
            echo "[dry-run] zstd -T0 -${ZSTD_LEVEL} -f -o <stage>/${tf_name}.zst ${tf_file}"
            dry_upload_name="${tf_name}.zst"
        fi
        if [ "$PD_MAX_FILE_BYTES" -gt 0 ] && [ "$tf_size" -gt "$PD_MAX_FILE_BYTES" ]; then
            log "${dry_upload_name} -> would split into ${PD_CHUNK_SIZE} parts if > PixelDrain ceiling after compression"
            echo "[dry-run] split -b ${PD_CHUNK_SIZE} -d -a 2 <stage>/${dry_upload_name} <stage>/${dry_upload_name}.part"
            echo "[dry-run] curl -T <stage>/${dry_upload_name}.part* -u :*** https://pixeldrain.com/api/file/<part> --progress-bar"
        else
            echo "[dry-run] curl -T <stage>/${dry_upload_name} -u :*** https://pixeldrain.com/api/file/${dry_upload_name} --progress-bar"
        fi
        echo "[dry-run] curl -T <stage>/${tf_name}.meta -u :*** https://pixeldrain.com/api/file/${tf_name}.meta --progress-bar"
        return 0
    fi

    mkdir -p "${LOCAL_BASE_DIR}/${DEVICE}"
    local tmp_stage
    tmp_stage="$(mktemp -d "${LOCAL_BASE_DIR}/${DEVICE}/.pd_stage.XXXXXX")"
    trap 'rm -rf "$tmp_stage"' RETURN

    log "Computing SHA-256 for ${tf_name}..."
    local tf_sha
    tf_sha="$(sha256sum "$tf_file" | awk '{print $1}')"

    prepare_target_files_upload "$tf_file" "$tmp_stage"
    local upload_path="$PREPARED_TF_PATH"
    local upload_name="$PREPARED_TF_NAME"
    local upload_size
    upload_size="$(file_size_bytes "$upload_path")"

    local part_names=()
    local part_ids=()
    if [ "$PD_MAX_FILE_BYTES" -gt 0 ] && [ "$upload_size" -gt "$PD_MAX_FILE_BYTES" ]; then
        log "${upload_name} ($(du -h "$upload_path" | cut -f1)) > PixelDrain ceiling -> splitting into ${PD_CHUNK_SIZE} parts..."
        split -b "$PD_CHUNK_SIZE" -d -a 2 -- "$upload_path" "${tmp_stage}/${upload_name}.part"
        if [ "$PREPARED_TF_COMPRESSION" = "zstd" ]; then
            rm -f -- "$upload_path"
        fi
        local part p_name
        for part in "${tmp_stage}/${upload_name}".part*; do
            p_name="$(basename "$part")"
            pd_upload_file "$part" "$p_name"
            part_names+=("$p_name")
            part_ids+=("$LAST_PD_FILE_ID")
            rm -f -- "$part"
        done
    else
        pd_upload_file "$upload_path" "$upload_name"
        part_names=("$upload_name")
        part_ids=("$LAST_PD_FILE_ID")
        if [ "$PREPARED_TF_COMPRESSION" = "zstd" ]; then
            rm -f -- "$upload_path"
        fi
    fi

    local meta_file="${tmp_stage}/${tf_name}.meta"
    {
        echo "device=${DEVICE}"
        echo "filename=${tf_name}"
        echo "sha256=${tf_sha}"
        echo "size=${tf_size}"
        echo "compression=${PREPARED_TF_COMPRESSION}"
        if [ "$PREPARED_TF_COMPRESSION" = "zstd" ]; then
            echo "compressed_filename=${upload_name}"
            echo "compressed_sha256=${PREPARED_TF_SHA256}"
            echo "compressed_size=${upload_size}"
        fi
        echo "parts=${part_names[*]}"
        echo "part_ids=${part_ids[*]}"
    } > "$meta_file"

    log "Uploading manifest ${tf_name}.meta -> PixelDrain..."
    pd_upload_file "$meta_file" "${tf_name}.meta"
}

pd_prune_target_files() {
    [ "$KEEP_BUILDS" -gt 0 ] || return 0
    [ -n "$PIXELDRAIN_API_KEY" ] || return 0
    log "Enforcing retention on PixelDrain for ${DEVICE} (keep newest ${KEEP_BUILDS})..."
    if [ "$DRY_RUN" = "1" ]; then
        echo "[dry-run] query https://pixeldrain.com/api/user/files and DELETE builds older than ${KEEP_BUILDS} for ${DEVICE}"
        return 0
    fi
    local files_json
    files_json="$(pd_list_user_files)" || {
        warn "Failed to query PixelDrain user files for retention pruning."
        return 0
    }
    local to_delete
    to_delete="$(python3 -c '
import json, sys

device = sys.argv[1]
keep_builds = int(sys.argv[2])
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)

files = data.get("files") if isinstance(data, dict) else []
if not isinstance(files, list):
    sys.exit(0)

meta_suffixes = (
    f"-{device}-target_files.zip.meta",
    f"-{device}-signed-target_files.zip.meta",
)
metas = [
    f for f in files
    if isinstance(f, dict) and (f.get("name") or "").endswith(meta_suffixes) and f.get("id")
]
metas.sort(key=lambda f: (f.get("date_upload") or "", f.get("name") or ""), reverse=True)

kept = metas[:keep_builds]
kept_prefixes = {m["name"].removesuffix(".meta") for m in kept}
prune_ids = []
seen = set()

for old_meta in metas[keep_builds:]:
    mid = old_meta["id"]
    mname = old_meta["name"]
    if mid not in seen:
        seen.add(mid)
        prune_ids.append((mid, mname))
    prefix = mname.removesuffix(".meta")
    if prefix in kept_prefixes:
        continue
    for f in files:
        if not isinstance(f, dict):
            continue
        fid = f.get("id") or ""
        fname = f.get("name") or ""
        if not fid or fid in seen:
            continue
        if fname in (prefix, prefix + ".zst") or fname.startswith((prefix + ".part", prefix + ".zst.part")):
            seen.add(fid)
            prune_ids.append((fid, fname))

for fid, fname in prune_ids:
    print(f"{fid}\t{fname}")
' "$DEVICE" "$KEEP_BUILDS" <<< "$files_json")"
    if [ -n "$to_delete" ]; then
        local fid fname
        while IFS=$'\t' read -r fid fname; do
            [ -n "$fid" ] || continue
            echo "  pruning ${fname} (${fid})"
            curl -fsS -X DELETE -u ":${PIXELDRAIN_API_KEY}" \
                "https://pixeldrain.com/api/file/${fid}" >/dev/null 2>&1 || true
        done <<< "$to_delete"
    fi
}

update_ota_json_url() {
    local ota_json_file="$1"
    local target_filename="$2"
    local new_url="$3"
    [ -n "$ota_json_file" ] && [ -f "$ota_json_file" ] || return 0
    if [ "$DRY_RUN" = "1" ]; then
        echo "[dry-run] update url for ${target_filename} in ${ota_json_file} -> ${new_url}"
        return 0
    fi
    python3 - "$ota_json_file" "$target_filename" "$new_url" <<'PY'
import json, sys

path, filename, new_url = sys.argv[1], sys.argv[2], sys.argv[3]
with open(path, "r", encoding="utf-8") as f:
    data = json.load(f)

updated = 0
entries = data if isinstance(data, list) else [data]
for entry in entries:
    if not isinstance(entry, dict):
        continue
    if entry.get("filename") == filename and "url" in entry:
        entry["url"] = new_url
        updated += 1
    for item in entry.get("files") or []:
        if isinstance(item, dict) and item.get("filename") == filename:
            item["url"] = new_url
            updated += 1

if updated:
    with open(path, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2)
        f.write("\n")
PY
    log "Updated $(basename "$ota_json_file") URL for ${target_filename} -> ${new_url}"
}

gh_publish_ota_json() {
    local ota_json_file="$1"
    [ -f "$ota_json_file" ] || {
        warn "OTA JSON not found (${ota_json_file}); skipping auto-commit."
        return 0
    }
    command -v gh >/dev/null 2>&1 || die "gh CLI not found; install GitHub CLI to auto-commit ${DEVICE}.json to ${GH_OTA_REPO}"

    python3 -m json.tool "$ota_json_file" >/dev/null 2>&1 || die "Invalid JSON in ${ota_json_file}; refusing to commit."

    local build_label="${BASE_NAME%.zip}"
    local commit_msg="OTA: Update ${DEVICE} to ${build_label}"
    if [ -n "$DELTA_ZIP" ]; then
        commit_msg+=" (Full + Delta)"
    fi

    if [ "$DRY_RUN" = "1" ]; then
        if [ "$ARCHIVE_OTA_HISTORY" = "1" ]; then
            echo "[dry-run] gh api -X PUT repos/${GH_OTA_REPO}/contents/archive/${DEVICE}.json -f branch=${GH_OTA_BRANCH} (append previous ${DEVICE}.json if changed, keep ${KEEP_ARCHIVE_BUILDS})"
        fi
        echo "[dry-run] gh api -X PUT repos/${GH_OTA_REPO}/contents/${DEVICE}.json -f branch=${GH_OTA_BRANCH} -f message=\"${commit_msg}\" (from ${ota_json_file})"
        return 0
    fi

    local local_b64
    local_b64="$(python3 -c 'import base64, sys; print(base64.b64encode(open(sys.argv[1], "rb").read()).decode("ascii"))' "$ota_json_file")"

    local existing_json existing_sha is_same existing_b64
    existing_json="$(gh api "repos/${GH_OTA_REPO}/contents/${DEVICE}.json?ref=${GH_OTA_BRANCH}" 2>/dev/null || true)"
    existing_sha=""
    is_same="0"
    existing_b64=""
    if [ -n "$existing_json" ]; then
        {
            IFS= read -r existing_sha || true
            IFS= read -r is_same || true
            IFS= read -r existing_b64 || true
        } < <(python3 -c '
import json, sys
local_b64 = sys.argv[1]
try:
    data = json.load(sys.stdin)
except Exception:
    print("")
    print("0")
    print("")
    sys.exit(0)
sha = data.get("sha") or ""
remote_b64 = "".join((data.get("content") or "").split())
same = "1" if (sha and remote_b64 == local_b64) else "0"
print(sha)
print(same)
print(remote_b64 if sha else "")
' "$local_b64" <<< "$existing_json")
    fi

    if [ "$is_same" = "1" ]; then
        log "${DEVICE}.json is already up-to-date on ${GH_OTA_REPO} (${GH_OTA_BRANCH}); skipping commit."
        return 0
    fi

    # Archive previous <device>.json into archive/<device>.json so the website can
    # list previous builds while keeping <device>.json single-entry for the Updater.
    if [ "$ARCHIVE_OTA_HISTORY" = "1" ] && [ -n "$existing_sha" ] && [ -n "$existing_b64" ]; then
        local archive_resp archive_sha archive_changed merged_archive_b64
        archive_resp="$(gh api "repos/${GH_OTA_REPO}/contents/archive/${DEVICE}.json?ref=${GH_OTA_BRANCH}" 2>/dev/null || true)"
        archive_sha=""
        archive_changed="0"
        merged_archive_b64=""
        {
            IFS= read -r archive_changed || true
            IFS= read -r archive_sha || true
            IFS= read -r merged_archive_b64 || true
        } < <(python3 -c '
import base64, json, sys

new_path = sys.argv[1]
old_b64 = sys.argv[2]
keep_max = int(sys.argv[3]) if sys.argv[3].isdigit() else 20

def parse_list_b64(b64_str):
    if not b64_str:
        return []
    try:
        obj = json.loads(base64.b64decode(b64_str).decode("utf-8"))
        return obj if isinstance(obj, list) else []
    except Exception:
        return []

def entry_key(entry):
    dt = entry.get("datetime")
    files = entry.get("files") or []
    full_fn = ""
    for f in files:
        if isinstance(f, dict) and not f.get("incremental_from"):
            full_fn = f.get("filename") or ""
            break
    return (dt, full_fn)

try:
    new_entries = json.load(open(new_path, "r", encoding="utf-8"))
    if not isinstance(new_entries, list):
        new_entries = []
except Exception:
    new_entries = []

old_entries = parse_list_b64(old_b64)
archive_sha = ""
archive_remote_b64 = ""
raw_resp = sys.stdin.read().strip()
if raw_resp:
    try:
        resp_obj = json.loads(raw_resp)
        archive_sha = resp_obj.get("sha") or ""
        archive_remote_b64 = "".join((resp_obj.get("content") or "").split())
    except Exception:
        pass

archive_entries = parse_list_b64(archive_remote_b64) if archive_sha else []
new_keys = {entry_key(e) for e in new_entries if isinstance(e, dict)}

seen = set()
merged = []
for e in old_entries + archive_entries:
    if not isinstance(e, dict):
        continue
    k = entry_key(e)
    if k in new_keys or k in seen:
        continue
    seen.add(k)
    merged.append(e)

merged.sort(key=lambda e: e.get("datetime") or 0, reverse=True)
if keep_max > 0:
    merged = merged[:keep_max]

if not merged:
    print("0")
    print(archive_sha)
    print("")
    sys.exit(0)

merged_bytes = (json.dumps(merged, indent=2) + "\n").encode("utf-8")
merged_b64 = base64.b64encode(merged_bytes).decode("ascii")
changed = "1" if (not archive_sha or merged_b64 != archive_remote_b64) else "0"
print(changed)
print(archive_sha)
print(merged_b64)
' "$ota_json_file" "$existing_b64" "$KEEP_ARCHIVE_BUILDS" <<< "$archive_resp")

        if [ "$archive_changed" = "1" ] && [ -n "$merged_archive_b64" ]; then
            log "Archiving previous ${DEVICE} build -> ${GH_OTA_REPO}/archive/${DEVICE}.json..."
            local archive_msg="OTA: Archive previous ${DEVICE} build before ${build_label}"
            local archive_url=""
            if [ -n "$archive_sha" ]; then
                archive_url="$(gh api -X PUT "repos/${GH_OTA_REPO}/contents/archive/${DEVICE}.json" \
                    -f message="$archive_msg" \
                    -f branch="$GH_OTA_BRANCH" \
                    -f content="$merged_archive_b64" \
                    -f sha="$archive_sha" \
                    --jq '.commit.html_url')"
            else
                archive_url="$(gh api -X PUT "repos/${GH_OTA_REPO}/contents/archive/${DEVICE}.json" \
                    -f message="$archive_msg" \
                    -f branch="$GH_OTA_BRANCH" \
                    -f content="$merged_archive_b64" \
                    --jq '.commit.html_url')"
            fi
            log "Archived previous build: ${archive_url}"
        fi
    fi

    log "Committing ${DEVICE}.json -> ${GH_OTA_REPO} (${GH_OTA_BRANCH})..."
    local commit_url=""
    if [ -n "$existing_sha" ]; then
        commit_url="$(gh api -X PUT "repos/${GH_OTA_REPO}/contents/${DEVICE}.json" \
            -f message="$commit_msg" \
            -f branch="$GH_OTA_BRANCH" \
            -f content="$local_b64" \
            -f sha="$existing_sha" \
            --jq '.commit.html_url')"
    else
        commit_url="$(gh api -X PUT "repos/${GH_OTA_REPO}/contents/${DEVICE}.json" \
            -f message="$commit_msg" \
            -f branch="$GH_OTA_BRANCH" \
            -f content="$local_b64" \
            --jq '.commit.html_url')"
    fi
    log "Committed ${DEVICE}.json: ${commit_url}"
}

# Load user config if present
if [ -f "$CONFIG_FILE" ]; then
    # shellcheck disable=SC1090
    source "$CONFIG_FILE"
fi

ARCHIVE_MODE="${ARCHIVE_MODE:-pixeldrain}"
LOCAL_BASE_DIR="${LOCAL_BASE_DIR:-$HOME/predator/ota_base}"
KEEP_BUILDS="${KEEP_BUILDS:-2}"
COMPRESS_TARGET_FILES="${COMPRESS_TARGET_FILES:-1}"
ZSTD_LEVEL="${ZSTD_LEVEL:-9}"
PUBLISH_FULL_SF="${PUBLISH_FULL_SF:-0}"
SF_USER="${SF_USER:-}"
SF_PROJECT="${SF_PROJECT:-predatoros}"
PUBLISH_FULL_PD="${PUBLISH_FULL_PD:-1}"
PIXELDRAIN_API_KEY="${PIXELDRAIN_API_KEY:-}"
if [ -z "${PIXELDRAIN_URL_TEMPLATE:-}" ]; then
    PIXELDRAIN_URL_TEMPLATE='https://pixeldrain.com/api/file/{id}?download'
fi
PUBLISH_DELTA_GH="${PUBLISH_DELTA_GH:-1}"
PUBLISH_OTA_JSON="${PUBLISH_OTA_JSON:-1}"
ARCHIVE_OTA_HISTORY="${ARCHIVE_OTA_HISTORY:-1}"
KEEP_ARCHIVE_BUILDS="${KEEP_ARCHIVE_BUILDS:-20}"
GH_OTA_REPO="${GH_OTA_REPO:-PredatorOS/OTA}"
GH_OTA_BRANCH="${GH_OTA_BRANCH:-main}"
GH_OTA_TAG="${GH_OTA_TAG:-}"
PUBLISH_R2="${PUBLISH_R2:-0}"
R2_REMOTE="${R2_REMOTE:-}"
RCLONE_REMOTE="${RCLONE_REMOTE:-gdrive:PredatorOS-Relay}"
RCLONE_CHUNK_SIZE="${RCLONE_CHUNK_SIZE:-64M}"
RELAY_POLL_SECONDS="${RELAY_POLL_SECONDS:-15}"
RELAY_TIMEOUT_SECONDS="${RELAY_TIMEOUT_SECONDS:-3600}"
RECASAOS_HOST="${RECASAOS_HOST:-recasaos}"
RECASAOS_BASE="${RECASAOS_BASE:-/DATA/predatoros}"
ARCHIVE_FULL_REMOTE="${ARCHIVE_FULL_REMOTE:-0}"

BUILD_DIR="."
FULL_ZIP=""
PD_UPLOAD_FILE=""
EXPLICIT_SF=0
EXPLICIT_PD=0
LAST_PD_FILE_ID=""
LAST_PD_DOWNLOAD_URL=""
SKIP_TARGET=0
SKIP_FULL=0
SKIP_DELTA=0
SKIP_OTA_JSON=0
FORCE_REMOTE=0
PRINT_PATH=0
ALLOW_MISSING=0
FORCE_INIT=0
DRY_RUN=0
MODE="publish"
DEVICE=""
PULL_DEST=""

handle_missing_base() {
    if [ "$ALLOW_MISSING" = "1" ]; then
        warn "$1"
        exit 0
    else
        die "$1"
    fi
}

emit_pulled_path() {
    local path="$1"
    if [ "$PRINT_PATH" = "1" ]; then
        printf '%s\n' "$path" >&3
    else
        log "Ready! Run your delta build with:"
        echo "  ./rom-build.sh ${DEVICE} --delta \"${path}\""
    fi
}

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
        --pd-upload)
            MODE="pd-upload"
            shift
            [ $# -gt 0 ] || die "--pd-upload requires <file>"
            PD_UPLOAD_FILE="$1"
            shift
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
            [ $# -gt 0 ] || die "--mode requires sourceforge|pixeldrain|gdrive-relay|rclone-direct|ssh|local"
            ARCHIVE_MODE="$1"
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
        --skip-delta)
            SKIP_DELTA=1
            shift
            ;;
        --skip-ota-json)
            SKIP_OTA_JSON=1
            shift
            ;;
        --force-remote)
            FORCE_REMOTE=1
            shift
            ;;
        --print-path)
            PRINT_PATH=1
            shift
            ;;
        --allow-missing)
            ALLOW_MISSING=1
            shift
            ;;
        --publish-delta-gh)
            PUBLISH_DELTA_GH=1
            shift
            ;;
        --publish-full-sf)
            PUBLISH_FULL_SF=1
            EXPLICIT_SF=1
            if [ "$EXPLICIT_PD" = "0" ]; then
                PUBLISH_FULL_PD=0
            fi
            shift
            ;;
        --publish-full-pd)
            PUBLISH_FULL_PD=1
            EXPLICIT_PD=1
            if [ "$EXPLICIT_SF" = "0" ]; then
                PUBLISH_FULL_SF=0
            fi
            shift
            ;;
        --pd-api-key)
            shift
            [ $# -gt 0 ] || die "--pd-api-key requires an API key"
            PIXELDRAIN_API_KEY="$1"
            shift
            ;;
        --pd-bypass)
            PIXELDRAIN_URL_TEMPLATE="https://cdn.pixeldrain.eu.cc/{id}"
            shift
            ;;
        --zstd-level)
            shift
            [ $# -gt 0 ] || die "--zstd-level requires an integer (1-19)"
            ZSTD_LEVEL="$1"
            shift
            ;;
        --no-compress)
            COMPRESS_TARGET_FILES=0
            shift
            ;;
        --publish-ota-json)
            PUBLISH_OTA_JSON=1
            SKIP_OTA_JSON=0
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

if [ "$MODE" = "pd-upload" ]; then
    [ -f "$PD_UPLOAD_FILE" ] || die "File not found: ${PD_UPLOAD_FILE}"
    pd_upload_file "$(realpath "$PD_UPLOAD_FILE")"
    exit 0
fi

[ -n "$DEVICE" ] || die "Missing <device> argument (e.g. publish_ota.sh annibale)"
[[ "$DEVICE" =~ ^[A-Za-z0-9._-]+$ ]] || die "Invalid device codename: $DEVICE"
[[ "$KEEP_BUILDS" =~ ^[0-9]+$ ]] || die "--keep must be a non-negative integer"
[[ "$ZSTD_LEVEL" =~ ^[0-9]+$ ]] || die "--zstd-level must be a positive integer"

# ==============================================================================
# MODE: --pull-base <device>
# ==============================================================================
if [ "$MODE" = "pull" ]; then
    if [ "$PRINT_PATH" = "1" ]; then
        exec 3>&1 1>&2
    fi

    PULL_DEST="${PULL_DEST:-${LOCAL_BASE_DIR}/${DEVICE}}"
    mkdir -p "$PULL_DEST"

    # 1. Instant local hot cache hit (unless --force-remote)
    if [ "$FORCE_REMOTE" = "0" ]; then
        LOCAL_HIT="$(find "$PULL_DEST" -maxdepth 1 -type f -name '*-target_files.zip' -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -n 1 | cut -d' ' -f2- || true)"
        if [ -n "$LOCAL_HIT" ]; then
            log "Local hot cache hit: ${LOCAL_HIT}"
            emit_pulled_path "$LOCAL_HIT"
            exit 0
        fi
    fi

    case "$ARCHIVE_MODE" in
        sourceforge)
            REL_DIR="target_files/${DEVICE}"
            log "Looking up latest archived target_files for ${DEVICE} on SourceForge (${SF_PROJECT}/${REL_DIR})..."
            if [ "$DRY_RUN" = "1" ]; then
                echo "[dry-run] query https://sourceforge.net/projects/${SF_PROJECT}/rss?path=/${REL_DIR}"
                echo "[dry-run] download .meta + parts -> reassemble -> verify sha256 -> ${PULL_DEST}/<filename>"
                exit 0
            fi
            SF_ENTRY="$(sf_find_latest_rss "$SF_PROJECT" "$DEVICE" || true)"
            META_TMP="${PULL_DEST}/.latest.meta"
            rm -f "$META_TMP"

            if [ -n "$SF_ENTRY" ]; then
                ENTRY_KIND="$(printf '%s' "$SF_ENTRY" | cut -f1)"
                ENTRY_NAME="$(printf '%s' "$SF_ENTRY" | cut -f2)"
                ENTRY_URL="$(printf '%s' "$SF_ENTRY" | cut -f3)"
                if [ "$ENTRY_KIND" = "meta" ]; then
                    curl -fSL "$ENTRY_URL" -o "$META_TMP"
                else
                    log "Downloading legacy single-file ${ENTRY_NAME}..."
                    curl -fSL -C - "$ENTRY_URL" -o "${PULL_DEST}/${ENTRY_NAME}"
                fi
            elif [ -n "$SF_USER" ]; then
                warn "RSS feed returned no entry yet; falling back to SFTP on frs.sourceforge.net..."
                REMOTE_DIR="/home/frs/project/${SF_PROJECT}/${REL_DIR}"
                LATEST_META="$(printf 'ls -1t %s\n' "$REMOTE_DIR" | sftp -q -b - "${SF_USER}@frs.sourceforge.net" 2>/dev/null \
                    | grep -E 'target_files\.zip\.meta$' | head -n 1 || true)"
                [ -n "$LATEST_META" ] || handle_missing_base "No target_files manifest found in SourceForge ${REMOTE_DIR}"
                rsync -avP -e ssh "${SF_USER}@frs.sourceforge.net:${LATEST_META}" "$META_TMP"
            else
                handle_missing_base "No target_files found in SourceForge RSS for ${SF_PROJECT}/${REL_DIR}."
            fi

            if [ -f "$META_TMP" ]; then
                META_FILENAME="$(grep '^filename=' "$META_TMP" | cut -d= -f2-)"
                META_SHA256="$(grep '^sha256=' "$META_TMP" | cut -d= -f2-)"
                META_COMPRESSION="$(grep '^compression=' "$META_TMP" | cut -d= -f2- || true)"
                META_COMP_FILENAME="$(grep '^compressed_filename=' "$META_TMP" | cut -d= -f2- || true)"
                META_COMP_SHA256="$(grep '^compressed_sha256=' "$META_TMP" | cut -d= -f2- || true)"
                META_PARTS="$(grep '^parts=' "$META_TMP" | cut -d= -f2-)"
                rm -f "$META_TMP"
                [ -n "$META_FILENAME" ] && [ -n "$META_PARTS" ] || die "Malformed .meta manifest"

                read -r -a PART_ARR <<< "$META_PARTS"
                OUT_ZIP="${PULL_DEST}/${META_FILENAME}"
                if [ "$META_COMPRESSION" = "zstd" ]; then
                    DL_NAME="${META_COMP_FILENAME:-${META_FILENAME}.zst}"
                    DL_TARGET="${PULL_DEST}/${DL_NAME}"
                else
                    DL_NAME="$META_FILENAME"
                    DL_TARGET="$OUT_ZIP"
                fi
                if [ "${#PART_ARR[@]}" -eq 1 ] && [ "${PART_ARR[0]}" = "$DL_NAME" ]; then
                    sf_download_part "$REL_DIR" "$DL_NAME" "$DL_TARGET"
                else
                    PART_LOCAL_PATHS=()
                    for p in "${PART_ARR[@]}"; do
                        local_p="${PULL_DEST}/${p}"
                        sf_download_part "$REL_DIR" "$p" "$local_p"
                        PART_LOCAL_PATHS+=("$local_p")
                    done
                    log "Reassembling ${#PART_LOCAL_PATHS[@]} chunks -> ${DL_TARGET}..."
                    cat "${PART_LOCAL_PATHS[@]}" > "${DL_TARGET}.tmp"
                    mv -f "${DL_TARGET}.tmp" "$DL_TARGET"
                    rm -f -- "${PART_LOCAL_PATHS[@]}"
                fi

                if [ "$META_COMPRESSION" = "zstd" ]; then
                    decompress_zst_to_zip "$DL_TARGET" "$OUT_ZIP" "$META_COMP_SHA256"
                fi

                if [ -n "$META_SHA256" ]; then
                    log "Verifying SHA-256 of ${META_FILENAME}..."
                    ACTUAL_SHA="$(sha256sum "$OUT_ZIP" | awk '{print $1}')"
                    if [ "$ACTUAL_SHA" != "$META_SHA256" ]; then
                        rm -f "$OUT_ZIP"
                        die "SHA-256 mismatch! Expected ${META_SHA256}, got ${ACTUAL_SHA}"
                    fi
                    log "SHA-256 verified OK!"
                fi
            fi
            ;;

        pixeldrain)
            log "Looking up latest archived target_files for ${DEVICE} on PixelDrain..."
            if [ "$DRY_RUN" = "1" ]; then
                echo "[dry-run] query https://pixeldrain.com/api/user/files for ${DEVICE} target_files"
                echo "[dry-run] download .meta + parts -> reassemble -> decompress zstd -> verify sha256 -> ${PULL_DEST}/<filename>"
                exit 0
            fi
            PD_ENTRY="$(pd_find_latest_target_files "$DEVICE" || true)"
            [ -n "$PD_ENTRY" ] || handle_missing_base "No target_files found in PixelDrain account for ${DEVICE}."

            ENTRY_KIND="$(printf '%s' "$PD_ENTRY" | cut -f1)"
            ENTRY_NAME="$(printf '%s' "$PD_ENTRY" | cut -f2)"
            ENTRY_ID="$(printf '%s' "$PD_ENTRY" | cut -f3)"
            META_TMP="${PULL_DEST}/.latest.meta"
            rm -f "$META_TMP"

            if [ "$ENTRY_KIND" = "meta" ]; then
                curl -fSL "https://pixeldrain.com/api/file/${ENTRY_ID}?download" -o "$META_TMP"
                META_FILENAME="$(grep '^filename=' "$META_TMP" | cut -d= -f2-)"
                META_SHA256="$(grep '^sha256=' "$META_TMP" | cut -d= -f2-)"
                META_COMPRESSION="$(grep '^compression=' "$META_TMP" | cut -d= -f2- || true)"
                META_COMP_FILENAME="$(grep '^compressed_filename=' "$META_TMP" | cut -d= -f2- || true)"
                META_COMP_SHA256="$(grep '^compressed_sha256=' "$META_TMP" | cut -d= -f2- || true)"
                META_PARTS="$(grep '^parts=' "$META_TMP" | cut -d= -f2-)"
                META_PART_IDS="$(grep '^part_ids=' "$META_TMP" | cut -d= -f2-)"
                rm -f "$META_TMP"
                [ -n "$META_FILENAME" ] && [ -n "$META_PARTS" ] && [ -n "$META_PART_IDS" ] || die "Malformed PixelDrain .meta manifest"

                read -r -a PART_ARR <<< "$META_PARTS"
                read -r -a PART_ID_ARR <<< "$META_PART_IDS"
                [ "${#PART_ARR[@]}" -eq "${#PART_ID_ARR[@]}" ] || die "Mismatched parts/part_ids in PixelDrain .meta manifest"

                OUT_ZIP="${PULL_DEST}/${META_FILENAME}"
                if [ "$META_COMPRESSION" = "zstd" ]; then
                    DL_NAME="${META_COMP_FILENAME:-${META_FILENAME}.zst}"
                    DL_TARGET="${PULL_DEST}/${DL_NAME}"
                else
                    DL_NAME="$META_FILENAME"
                    DL_TARGET="$OUT_ZIP"
                fi
                if [ "${#PART_ARR[@]}" -eq 1 ] && [ "${PART_ARR[0]}" = "$DL_NAME" ]; then
                    pd_download_part "${PART_ID_ARR[0]}" "$DL_NAME" "$DL_TARGET"
                else
                    PART_LOCAL_PATHS=()
                    local_idx=0
                    while [ "$local_idx" -lt "${#PART_ARR[@]}" ]; do
                        p="${PART_ARR[$local_idx]}"
                        pid="${PART_ID_ARR[$local_idx]}"
                        local_p="${PULL_DEST}/${p}"
                        pd_download_part "$pid" "$p" "$local_p"
                        PART_LOCAL_PATHS+=("$local_p")
                        local_idx=$((local_idx + 1))
                    done
                    log "Reassembling ${#PART_LOCAL_PATHS[@]} chunks -> ${DL_TARGET}..."
                    cat "${PART_LOCAL_PATHS[@]}" > "${DL_TARGET}.tmp"
                    mv -f "${DL_TARGET}.tmp" "$DL_TARGET"
                    rm -f -- "${PART_LOCAL_PATHS[@]}"
                fi

                if [ "$META_COMPRESSION" = "zstd" ]; then
                    decompress_zst_to_zip "$DL_TARGET" "$OUT_ZIP" "$META_COMP_SHA256"
                fi

                if [ -n "$META_SHA256" ]; then
                    log "Verifying SHA-256 of ${META_FILENAME}..."
                    ACTUAL_SHA="$(sha256sum "$OUT_ZIP" | awk '{print $1}')"
                    if [ "$ACTUAL_SHA" != "$META_SHA256" ]; then
                        rm -f "$OUT_ZIP"
                        die "SHA-256 mismatch! Expected ${META_SHA256}, got ${ACTUAL_SHA}"
                    fi
                    log "SHA-256 verified OK!"
                fi
            else
                pd_download_part "$ENTRY_ID" "$ENTRY_NAME" "${PULL_DEST}/${ENTRY_NAME}"
            fi
            ;;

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
            WAITED=0
            while true; do
                if "$RCLONE_BIN" lsf "${READY_DIR}" 2>/dev/null | grep -qx '\.ready'; then
                    break
                fi
                if [ "$WAITED" -ge "$RELAY_TIMEOUT_SECONDS" ]; then
                    die "Timed out waiting for Proxmox relay after ${RELAY_TIMEOUT_SECONDS}s."
                fi
                sleep "$RELAY_POLL_SECONDS"
                WAITED=$((WAITED + RELAY_POLL_SECONDS))
                printf '  waiting... (%ds)\r' "$WAITED"
            done
            printf '\n'
            "$RCLONE_BIN" move --progress --transfers 4 --drive-chunk-size "$RCLONE_CHUNK_SIZE" \
                --drive-use-trash=false --exclude '.ready' "${READY_DIR}/" "${PULL_DEST}/"
            "$RCLONE_BIN" deletefile --drive-use-trash=false "${READY_DIR}/.ready" 2>/dev/null || true
            ;;

        rclone-direct)
            RCLONE_BIN="$(find_rclone)"
            REMOTE_DIR="${RCLONE_REMOTE}/target_files/${DEVICE}"
            if [ "$DRY_RUN" = "1" ]; then
                echo "[dry-run] ${RCLONE_BIN} copy --progress ${REMOTE_DIR}/<latest> ${PULL_DEST}/"
                exit 0
            fi
            LATEST_NAME="$("$RCLONE_BIN" lsf --format "tp" --files-only "${REMOTE_DIR}" 2>/dev/null | sort -r | head -n 1 | cut -d';' -f2- || true)"
            [ -n "$LATEST_NAME" ] || handle_missing_base "No target_files found in ${REMOTE_DIR}"
            "$RCLONE_BIN" copy --progress --drive-chunk-size "$RCLONE_CHUNK_SIZE" \
                "${REMOTE_DIR}/${LATEST_NAME}" "${PULL_DEST}/"
            ;;

        ssh)
            REMOTE_TF_DIR="${RECASAOS_BASE}/target_files/${DEVICE}"
            if [ "$DRY_RUN" = "1" ]; then
                echo "[dry-run] ssh ${RECASAOS_HOST} ls -1t ${REMOTE_TF_DIR}/*-target_files.zip* | head -n 1"
                exit 0
            fi
            LATEST_REMOTE="$(ssh "$RECASAOS_HOST" "ls -1t '${REMOTE_TF_DIR}'/*-target_files.zip '${REMOTE_TF_DIR}'/*-target_files.zip.zst 2>/dev/null | head -n 1" || true)"
            [ -n "$LATEST_REMOTE" ] || handle_missing_base "No target_files found in ${RECASAOS_HOST}:${REMOTE_TF_DIR}"
            rsync -ah --partial --info=progress2 "${RECASAOS_HOST}:${LATEST_REMOTE}" "${PULL_DEST}/"
            ;;

        local)
            handle_missing_base "No local hot cache found in ${PULL_DEST} and ARCHIVE_MODE=local has no remote."
            ;;

        *)
            die "Unknown ARCHIVE_MODE: ${ARCHIVE_MODE}"
            ;;
    esac

    # Decompress standalone .zip.zst archives returned by rclone-direct, gdrive-relay, ssh, or legacy single-file pulls
    PULLED_ZST="$(find "$PULL_DEST" -maxdepth 1 -type f -name '*-target_files.zip.zst' -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -n 1 | cut -d' ' -f2- || true)"
    if [ -n "$PULLED_ZST" ]; then
        decompress_zst_to_zip "$PULLED_ZST" "${PULLED_ZST%.zst}"
    fi

    PULLED="$(find "$PULL_DEST" -maxdepth 1 -type f -name '*-target_files.zip' -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -n 1 | cut -d' ' -f2- || true)"
    [ -n "$PULLED" ] || die "Pull completed but no target_files.zip found in ${PULL_DEST}"
    emit_pulled_path "$PULLED"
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

log "Build detected for ${DEVICE} (archive mode: ${ARCHIVE_MODE}):"
echo "  Full OTA     : ${FULL_ZIP} ($(du -h "$FULL_ZIP" | cut -f1))"
[ -n "$DELTA_ZIP" ]        && echo "  Delta OTA    : ${DELTA_ZIP} ($(du -h "$DELTA_ZIP" | cut -f1))"
[ -n "$TARGET_FILES_ZIP" ] && echo "  target_files : ${TARGET_FILES_ZIP} ($(du -h "$TARGET_FILES_ZIP" | cut -f1))"
[ -n "$OTA_JSON" ]         && echo "  OTA JSON     : ${OTA_JSON}"

# 1. Update local hot cache via hardlink (0 extra disk space on same FS, falls back to cp)
TARGET_ARCHIVE_FILE=""
if [ "$SKIP_TARGET" = "0" ] && [ -n "$TARGET_FILES_ZIP" ]; then
    HOT_DIR="${LOCAL_BASE_DIR}/${DEVICE}"
    run_cmd mkdir -p "$HOT_DIR"
    HOT_TARGET="${HOT_DIR}/$(basename "$TARGET_FILES_ZIP")"
    log "Updating local hot cache -> ${HOT_TARGET}"
    if [ "$DRY_RUN" = "1" ]; then
        echo "[dry-run] ln -f ${TARGET_FILES_ZIP} ${HOT_TARGET} || cp -f ..."
        echo "[dry-run] prune older local hot-cache target_files in ${HOT_DIR}"
        TARGET_ARCHIVE_FILE="$TARGET_FILES_ZIP"
    else
        ln -f "$TARGET_FILES_ZIP" "$HOT_TARGET" 2>/dev/null || cp -f "$TARGET_FILES_ZIP" "$HOT_TARGET"
        find "$HOT_DIR" -maxdepth 1 -type f \( -name '*-target_files.zip' -o -name '*-target_files.zip.zst' \) ! -path "$HOT_TARGET" -delete
        TARGET_ARCHIVE_FILE="$HOT_TARGET"
    fi
fi

OTA_JSON_PUBLISHED=0
publish_ota_json_once() {
    [ "$OTA_JSON_PUBLISHED" = "0" ] || return 0
    OTA_JSON_PUBLISHED=1
    if [ "$PUBLISH_OTA_JSON" = "1" ] && [ "$SKIP_OTA_JSON" = "0" ]; then
        if [ -n "$OTA_JSON" ]; then
            gh_publish_ota_json "$OTA_JSON"
        else
            log "No ${DEVICE}.json found next to ${FULL_ZIP}; skipping OTA feed commit."
        fi
    else
        log "Skipped OTA JSON auto-commit (run without --skip-ota-json or commit ${DEVICE}.json to ${GH_OTA_REPO} manually)."
    fi
}

# 2. Publish Delta OTA first (small & fast -> GitHub Releases if <= 1950 MiB, SF/PixelDrain fallback if larger)
DELTA_PUBLISHED=0
if [ "$SKIP_DELTA" = "0" ] && [ -n "$DELTA_ZIP" ]; then
    DELTA_BYTES="$(file_size_bytes "$DELTA_ZIP")"
    DELTA_NAME="$(basename "$DELTA_ZIP")"
    if [ "$PUBLISH_DELTA_GH" = "1" ]; then
        if [ "$DELTA_BYTES" -le "$GH_MAX_DELTA_BYTES" ]; then
            command -v gh >/dev/null 2>&1 || die "gh CLI not found; install GitHub CLI to publish delta to GitHub Releases"
            [ -n "$RELEASE_TAG" ] || die "Could not determine GitHub release tag; set GH_OTA_TAG in $CONFIG_FILE"
            if [ "$DRY_RUN" = "0" ]; then
                if ! gh release view "$RELEASE_TAG" --repo "$GH_OTA_REPO" >/dev/null 2>&1; then
                    log "Creating missing GitHub release tag ${RELEASE_TAG} on ${GH_OTA_REPO}..."
                    gh release create "$RELEASE_TAG" --repo "$GH_OTA_REPO" \
                        --title "PredatorOS ${RELEASE_TAG}" \
                        --notes "Official PredatorOS ${RELEASE_TAG} incremental delta OTA packages."
                fi
            fi
            log "Publishing delta OTA ($(du -h "$DELTA_ZIP" | cut -f1)) -> GitHub Releases (${GH_OTA_REPO} tag ${RELEASE_TAG})..."
            run_cmd gh release upload "$RELEASE_TAG" "$DELTA_ZIP" --repo "$GH_OTA_REPO" --clobber
            DELTA_PUBLISHED=1
        else
            warn "Delta OTA ($(du -h "$DELTA_ZIP" | cut -f1), ${DELTA_BYTES} B) exceeds GitHub 2 GiB limit!"
            if [ "$PUBLISH_FULL_SF" = "1" ]; then
                warn "Automatically falling back to SourceForge (${SF_PROJECT}/files/${DEVICE}/)..."
                sf_upload_raw "$DELTA_ZIP" "${DEVICE}"
                DELTA_PUBLISHED=1
            fi
            if [ "$PUBLISH_FULL_PD" = "1" ]; then
                warn "Automatically falling back to PixelDrain..."
                pd_upload_file "$DELTA_ZIP" "$DELTA_NAME"
                if [ "$PUBLISH_FULL_SF" = "0" ]; then
                    update_ota_json_url "$OTA_JSON" "$DELTA_NAME" "$LAST_PD_DOWNLOAD_URL"
                fi
                DELTA_PUBLISHED=1
            fi
        fi
    else
        if [ "$PUBLISH_FULL_SF" = "1" ]; then
            log "Publishing delta OTA -> SourceForge (${SF_PROJECT}/files/${DEVICE}/)..."
            sf_upload_raw "$DELTA_ZIP" "${DEVICE}"
            DELTA_PUBLISHED=1
        fi
        if [ "$PUBLISH_FULL_PD" = "1" ]; then
            log "Publishing delta OTA -> PixelDrain..."
            pd_upload_file "$DELTA_ZIP" "$DELTA_NAME"
            if [ "$PUBLISH_FULL_SF" = "0" ]; then
                update_ota_json_url "$OTA_JSON" "$DELTA_NAME" "$LAST_PD_DOWNLOAD_URL"
            fi
            DELTA_PUBLISHED=1
        fi
    fi

    if [ "$PUBLISH_R2" = "1" ]; then
        RCLONE_BIN="$(find_rclone)"
        [ -n "$R2_REMOTE" ] || die "R2_REMOTE is empty; set R2_REMOTE in $CONFIG_FILE"
        log "Publishing delta OTA -> Cloudflare R2 (${R2_REMOTE}/${DEVICE}/)..."
        run_cmd "$RCLONE_BIN" copy --progress "$DELTA_ZIP" "${R2_REMOTE}/${DEVICE}/"
        DELTA_PUBLISHED=1
    fi
fi

# 3. Auto-commit <device>.json immediately once Delta OTA is live (or when Full upload is skipped),
#    unless Full OTA is hosted on PixelDrain (whose URL is only known after Full upload finishes).
PD_CONTROLS_FULL_URL=0
if [ "$SKIP_FULL" = "0" ] && [ "$PUBLISH_FULL_PD" = "1" ] && [ "$PUBLISH_FULL_SF" = "0" ]; then
    PD_CONTROLS_FULL_URL=1
fi
if [ "$SKIP_FULL" = "1" ] || { [ "$DELTA_PUBLISHED" = "1" ] && [ "$PD_CONTROLS_FULL_URL" = "0" ]; }; then
    publish_ota_json_once
fi

# 4. Publish Full OTA
if [ "$SKIP_FULL" = "0" ]; then
    if [ "$PUBLISH_FULL_SF" = "1" ]; then
        log "Publishing full OTA -> SourceForge (${SF_PROJECT}/files/${DEVICE}/)..."
        sf_upload_raw "$FULL_ZIP" "${DEVICE}"
    fi
    if [ "$PUBLISH_FULL_PD" = "1" ]; then
        log "Publishing full OTA -> PixelDrain..."
        pd_upload_file "$FULL_ZIP" "$BASE_NAME"
        if [ "$PUBLISH_FULL_SF" = "0" ]; then
            update_ota_json_url "$OTA_JSON" "$BASE_NAME" "$LAST_PD_DOWNLOAD_URL"
        fi
    fi
    if [ "$PUBLISH_R2" = "1" ]; then
        RCLONE_BIN="$(find_rclone)"
        [ -n "$R2_REMOTE" ] || die "R2_REMOTE is empty; set R2_REMOTE in $CONFIG_FILE"
        log "Publishing full OTA -> Cloudflare R2 (${R2_REMOTE}/${DEVICE}/)..."
        run_cmd "$RCLONE_BIN" copy --progress "$FULL_ZIP" "${R2_REMOTE}/${DEVICE}/"
    fi
fi

# For full-only builds or PixelDrain-hosted full builds, commit <device>.json right after Full OTA finishes
publish_ota_json_once

# 5. Archive target_files to configured backend last (largest upload, not needed by Updater)
case "$ARCHIVE_MODE" in
    sourceforge)
        if [ -n "$TARGET_ARCHIVE_FILE" ]; then
            sf_upload_target_files "$TARGET_ARCHIVE_FILE"
            sf_prune_target_files
        fi
        ;;

    pixeldrain)
        if [ -n "$TARGET_ARCHIVE_FILE" ]; then
            pd_upload_target_files "$TARGET_ARCHIVE_FILE"
            pd_prune_target_files
        fi
        ;;

    gdrive-relay)
        RCLONE_BIN="$(find_rclone)"
        if [ -n "$TARGET_ARCHIVE_FILE" ]; then
            DEST="${RCLONE_REMOTE}/to-proxmox/target_files/${DEVICE}/"
            mkdir -p "${LOCAL_BASE_DIR}/${DEVICE}"
            TF_STAGE="$(mktemp -d "${LOCAL_BASE_DIR}/${DEVICE}/.tf_stage.XXXXXX")"
            trap 'rm -rf "${TF_STAGE:-}"' EXIT
            prepare_target_files_upload "$TARGET_ARCHIVE_FILE" "$TF_STAGE"
            log "Uploading ${PREPARED_TF_NAME} to Google Drive relay -> ${DEST}"
            run_cmd "$RCLONE_BIN" copy --progress --drive-chunk-size "$RCLONE_CHUNK_SIZE" \
                "$PREPARED_TF_PATH" "$DEST"
            rm -rf "$TF_STAGE"
        fi
        OTA_DEST="${RCLONE_REMOTE}/to-proxmox/ota/${DEVICE}/"
        [ -n "$DELTA_ZIP" ] && run_cmd "$RCLONE_BIN" copy --progress --drive-chunk-size "$RCLONE_CHUNK_SIZE" "$DELTA_ZIP" "$OTA_DEST"
        [ -n "$OTA_JSON" ]  && run_cmd "$RCLONE_BIN" copy --progress "$OTA_JSON" "$OTA_DEST"
        if [ "$ARCHIVE_FULL_REMOTE" = "1" ] && [ "$SKIP_FULL" = "0" ]; then
            run_cmd "$RCLONE_BIN" copy --progress --drive-chunk-size "$RCLONE_CHUNK_SIZE" "$FULL_ZIP" "$OTA_DEST"
        fi
        ;;

    rclone-direct)
        RCLONE_BIN="$(find_rclone)"
        if [ -n "$TARGET_ARCHIVE_FILE" ]; then
            DEST="${RCLONE_REMOTE}/target_files/${DEVICE}"
            mkdir -p "${LOCAL_BASE_DIR}/${DEVICE}"
            TF_STAGE="$(mktemp -d "${LOCAL_BASE_DIR}/${DEVICE}/.tf_stage.XXXXXX")"
            trap 'rm -rf "${TF_STAGE:-}"' EXIT
            prepare_target_files_upload "$TARGET_ARCHIVE_FILE" "$TF_STAGE"
            log "Uploading ${PREPARED_TF_NAME} -> ${DEST}/"
            run_cmd "$RCLONE_BIN" copy --progress --drive-chunk-size "$RCLONE_CHUNK_SIZE" \
                "$PREPARED_TF_PATH" "${DEST}/"
            rm -rf "$TF_STAGE"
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
        run_cmd ssh "$RECASAOS_HOST" "mkdir -p '${REMOTE_TF_DIR}' '${REMOTE_OTA_DIR}'"
        if [ -n "$TARGET_ARCHIVE_FILE" ]; then
            mkdir -p "${LOCAL_BASE_DIR}/${DEVICE}"
            TF_STAGE="$(mktemp -d "${LOCAL_BASE_DIR}/${DEVICE}/.tf_stage.XXXXXX")"
            trap 'rm -rf "${TF_STAGE:-}"' EXIT
            prepare_target_files_upload "$TARGET_ARCHIVE_FILE" "$TF_STAGE"
            run_cmd rsync -ah --partial --info=progress2 "$PREPARED_TF_PATH" "${RECASAOS_HOST}:${REMOTE_TF_DIR}/"
            rm -rf "$TF_STAGE"
        fi
        OTA_FILES=()
        [ "$ARCHIVE_FULL_REMOTE" = "1" ] && [ "$SKIP_FULL" = "0" ] && OTA_FILES+=("$FULL_ZIP")
        [ -n "$DELTA_ZIP" ] && OTA_FILES+=("$DELTA_ZIP")
        [ -n "$OTA_JSON" ] && OTA_FILES+=("$OTA_JSON")
        if [ "${#OTA_FILES[@]}" -gt 0 ]; then
            run_cmd rsync -ah --partial --info=progress2 "${OTA_FILES[@]}" "${RECASAOS_HOST}:${REMOTE_OTA_DIR}/"
        fi
        ;;

    local)
        log "ARCHIVE_MODE=local: kept hot cache in ${LOCAL_BASE_DIR}/${DEVICE} only."
        ;;

    *)
        die "Unknown ARCHIVE_MODE: ${ARCHIVE_MODE}"
        ;;
esac

log "All done!"

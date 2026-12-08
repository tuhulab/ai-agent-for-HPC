#!/usr/bin/env bash
set -euo pipefail

# ============================================================================
# UCloud Data Transfer Script with High-Speed Parallel Integrity Verification
# ============================================================================
# Purpose: Automate data transfer from local workstation / HPC to UCloud with
#          SSH ControlMaster multiplexing, smart rsync compression, and
#          parallel batched MD5 integrity verification (Linux & macOS).
# Author: tuhulab
# Usage: ./transfer_to_ucloud.sh <source_path> <destination_path> <ucloud_port> [ucloud_host]
# ============================================================================

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

log_info() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1" >&2
}

format_bytes() {
    local bytes="$1"
    awk -v b="$bytes" 'BEGIN {
        split("B KiB MiB GiB TiB PiB", u, " ")
        i = 1
        while (b >= 1024 && i < 6) { b /= 1024; i++ }
        printf "%.2f %s", b, u[i]
    }'
}

detect_cpus() {
    if [ -n "${SLURM_CPUS_PER_TASK:-}" ] && [[ "${SLURM_CPUS_PER_TASK}" =~ ^[0-9]+$ ]]; then
        echo "${SLURM_CPUS_PER_TASK}"
    elif command -v nproc >/dev/null 2>&1; then
        nproc
    elif command -v sysctl >/dev/null 2>&1; then
        sysctl -n hw.ncpu 2>/dev/null || echo 4
    else
        echo 4
    fi
}

usage() {
    cat <<EOF
Usage: $0 <source_path> <destination_path> <ucloud_port> [ucloud_host]

Arguments:
  source_path       Local path to transfer (e.g., /path/to/local/dataset)
  destination_path  Remote path on UCloud (e.g., /work/<FOLDER>/dataset)
  ucloud_port       SSH port from UCloud job interface (REQUIRED)
  ucloud_host       UCloud hostname (default: read from prompt)

Example:
    $0 /path/to/local/dataset /work/<FOLDER>/dataset 52143 ssh.cloud.sdu.dk

Note: Get the UCloud SSH port from the job details in UCloud web interface
      Recommended: Run inside 'screen' or 'tmux' for long transfers

Alias mode (ProxyJump):
    If you have an SSH config alias (e.g., 'ucloud' with ProxyJump),
    pass 'ucloud' as ucloud_host. The script will use plain ssh (no -p),
    and the port from your SSH config will be used.

Environment Variables (optional):
  UCLOUD_USER        UCloud username (default: ucloud)
  UCLOUD_SSH_KEY     Path to SSH private key (useful for batch jobs)
  SKIP_CHECKSUM      Skip MD5 verification if set to 1
  USE_SSH_ALIAS      Force using SSH alias mode ("ssh" without -p) if set to 1
  CHECKSUM_JOBS      Parallel hashing workers (default: auto-detected CPU count)
  RSYNC_COMPRESS     Compression mode: 'auto' (skip pre-compressed files, default), '1' (all), '0' (none)
  PARALLEL_STREAMS   Number of parallel rsync streams for directory transfers (default: 1)
  NONINTERACTIVE     Skip interactive screen/tmux warning prompt if set to 1
  SOURCE_SIZE_KB     Pre-computed source size in KiB (avoids duplicate du scan)

EOF
    exit 1
}

# Check arguments
if [ $# -lt 3 ]; then
    usage
fi

SOURCE_PATH="$1"
DEST_PATH="$2"
UCLOUD_PORT="$3"
UCLOUD_HOST="${4:-}"
UCLOUD_USER="${UCLOUD_USER:-ucloud}"
SKIP_CHECKSUM="${SKIP_CHECKSUM:-0}"
USE_SSH_ALIAS="${USE_SSH_ALIAS:-0}"
CHECKSUM_JOBS="${CHECKSUM_JOBS:-$(detect_cpus)}"
RSYNC_COMPRESS="${RSYNC_COMPRESS:-auto}"
PARALLEL_STREAMS="${PARALLEL_STREAMS:-1}"
NONINTERACTIVE="${NONINTERACTIVE:-0}"

# Validate source path
if [ ! -d "$SOURCE_PATH" ] && [ ! -f "$SOURCE_PATH" ]; then
    log_error "Source path does not exist: $SOURCE_PATH"
    exit 1
fi

# Strip trailing slashes (except root '/') so basename/dirname behave consistently
SOURCE_CLEAN="${SOURCE_PATH%/}"
[ -z "$SOURCE_CLEAN" ] && SOURCE_CLEAN="/"
DEST_CLEAN="${DEST_PATH%/}"
[ -z "$DEST_CLEAN" ] && DEST_CLEAN="/"

# Get UCloud connection details if not provided
if [ -z "$UCLOUD_HOST" ]; then
    echo -n "Enter UCloud hostname (e.g., ssh.cloud.sdu.dk): "
    read -r UCLOUD_HOST
fi

if [ -z "$UCLOUD_HOST" ]; then
    log_error "UCloud hostname is required"
    exit 1
fi

# Detect if running in screen/tmux/SLURM or non-interactive environment
STY_VAL="${STY:-}"
if [ -z "$STY_VAL" ] && [ -z "${TMUX:-}" ] && [ -z "${SLURM_JOB_ID:-}" ] && [ "$NONINTERACTIVE" != "1" ] && [ -t 0 ]; then
    log_warn "⚠️  Not running in screen or tmux session"
    log_warn "   For long transfers, consider using screen/tmux to prevent interruption:"
    log_warn "   screen -S transfer_$(date +%Y%m%d_%H%M%S)"
    echo ""
    read -p "Continue anyway? (y/N) " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        exit 1
    fi
fi

# Setup logging (resolve repo root when script lives in scripts/transfer/)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ "$(basename "$SCRIPT_DIR")" = "transfer" ] && [ "$(basename "$(dirname "$SCRIPT_DIR")")" = "scripts" ]; then
    PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
else
    PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
fi
LOG_DIR="${LOG_DIR:-$PROJECT_ROOT/logs}"
mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/transfer_$(date +%Y%m%d_%H%M%S).log"

# Create temporary directory for checksums and SSH ControlMaster socket
TEMP_DIR="$(mktemp -d)"
SSH_CTL="$TEMP_DIR/ssh_ctl"

ALIAS_MODE=0
SSH_BASE_OPTS=(-o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -o ServerAliveCountMax=6)
if [ -n "${UCLOUD_SSH_KEY:-}" ]; then
    SSH_BASE_OPTS+=(-i "$UCLOUD_SSH_KEY")
fi

SSH_CTL_OPTS=(-o ControlMaster=auto -o "ControlPath=$SSH_CTL" -o ControlPersist=120)

if [ "$UCLOUD_HOST" = "ucloud" ] || [ "$USE_SSH_ALIAS" = "1" ]; then
    ALIAS_MODE=1
    SSH_TARGET="$UCLOUD_HOST"
    SSH_CMD_ARR=(ssh "${SSH_BASE_OPTS[@]}" "${SSH_CTL_OPTS[@]}")
else
    SSH_TARGET="${UCLOUD_USER}@${UCLOUD_HOST}"
    SSH_CMD_ARR=(ssh -p "$UCLOUD_PORT" "${SSH_BASE_OPTS[@]}" "${SSH_CTL_OPTS[@]}")
fi

cleanup() {
    if [ -S "$SSH_CTL" ]; then
        "${SSH_CMD_ARR[@]}" -O exit "$SSH_TARGET" >/dev/null 2>&1 || true
    fi
    rm -rf "$TEMP_DIR"
}
trap cleanup EXIT

# Build rsync -e string safely with shell quoting
RSYNC_SSH_CMD=""
for arg in "${SSH_CMD_ARR[@]}"; do
    RSYNC_SSH_CMD+="$(printf '%q ' "$arg")"
done
RSYNC_SSH_CMD="${RSYNC_SSH_CMD% }"

log_both() {
    printf '%s\n' "$1" | tee -a "$LOG_FILE"
}

# Portable parallel MD5 checksum generator (outputs "<hash>\t<relpath>", sorted)
generate_local_checksums() {
    local target="$1"
    local out_file="$2"
    local raw_file="$TEMP_DIR/local_md5_raw.txt"

    if [ -d "$target" ]; then
        if command -v md5sum >/dev/null 2>&1; then
            (cd "$target" && find . -type f -print0 | xargs -0 -r -P "$CHECKSUM_JOBS" -n 64 md5sum) > "$raw_file" 2>>"$LOG_FILE"
        elif command -v md5 >/dev/null 2>&1; then
            (cd "$target" && find . -type f -print0 | xargs -0 -P "$CHECKSUM_JOBS" -n 64 md5 -r) > "$raw_file" 2>>"$LOG_FILE"
        else
            log_error "Neither md5sum nor md5 is available locally"
            return 1
        fi
    else
        local dir_part base_part
        dir_part="$(dirname "$target")"
        base_part="$(basename "$target")"
        if command -v md5sum >/dev/null 2>&1; then
            (cd "$dir_part" && md5sum "./$base_part") > "$raw_file" 2>>"$LOG_FILE"
        elif command -v md5 >/dev/null 2>&1; then
            (cd "$dir_part" && md5 -r "./$base_part") > "$raw_file" 2>>"$LOG_FILE"
        else
            log_error "Neither md5sum nor md5 is available locally"
            return 1
        fi
    fi

    # Normalize both GNU md5sum ("<hash>  <path>" / "<hash> *<path>") and BSD md5 -r ("<hash> <path>")
    # to "<hash>\t<path>" preserving filenames with spaces.
    sed -E 's/^([0-9a-fA-F]+)[[:space:]]+\*?/\1	/' "$raw_file" | LC_ALL=C sort > "$out_file"
}

FILE_COUNT="N/A"
CHECKSUM_STATUS="SKIPPED"

# Start transfer process
log_both "============================================================================"
log_both "UCloud Data Transfer - Started at $(date)"
log_both "============================================================================"
log_both "Source:      $SOURCE_CLEAN"
log_both "Destination: $SSH_TARGET:$DEST_CLEAN"
if [ "$ALIAS_MODE" = "1" ]; then
    log_both "SSH Mode:    alias (ProxyJump / SSH config)"
else
    log_both "SSH Port:    $UCLOUD_PORT"
fi
log_both "Hash Jobs:   $CHECKSUM_JOBS"
if [ -n "$STY_VAL" ]; then
    log_both "Screen:      $STY_VAL"
fi
log_both ""

# Step 1-3 (batched into 1 SSH round-trip over ControlMaster):
# Test SSH connection, ensure destination parent exists, and query available space.
log_info "Checking SSH connectivity, destination path, and remote disk space..."
DEST_PARENT="$(dirname "$DEST_CLEAN")"
DEST_PARENT_Q="$(printf '%q' "$DEST_PARENT")"
DEST_CLEAN_Q="$(printf '%q' "$DEST_CLEAN")"

if [ -d "$SOURCE_CLEAN" ]; then
    REMOTE_PREFLIGHT_CMD="mkdir -p $DEST_CLEAN_Q && df -Pk $DEST_CLEAN_Q | awk 'NR==2 {print \$4}'"
else
    REMOTE_PREFLIGHT_CMD="mkdir -p $DEST_PARENT_Q && df -Pk $DEST_PARENT_Q | awk 'NR==2 {print \$4}'"
fi

if ! DEST_AVAILABLE="$("${SSH_CMD_ARR[@]}" "$SSH_TARGET" "$REMOTE_PREFLIGHT_CMD" 2>>"$LOG_FILE")"; then
    log_error "Cannot connect to UCloud or prepare destination path. Please check:"
    log_error "  1. Job is running on UCloud"
    log_error "  2. SSH is enabled in job settings"
    log_error "  3. Hostname and port are correct"
    log_error "  4. Your SSH key is configured"
    log_error "  SSH debug output appended to log: $LOG_FILE"
    exit 1
fi
log_both "✓ SSH connection established (ControlMaster active) & destination ready"

if [ -n "${SOURCE_SIZE_KB:-}" ] && [[ "${SOURCE_SIZE_KB}" =~ ^[0-9]+$ ]]; then
    SOURCE_SIZE="$SOURCE_SIZE_KB"
else
    SOURCE_SIZE="$(du -sk "$SOURCE_CLEAN" | awk '{print $1}')"
fi

if [[ "$DEST_AVAILABLE" =~ ^[0-9]+$ ]] && [ "$SOURCE_SIZE" -gt "$DEST_AVAILABLE" ]; then
    log_error "Insufficient disk space on destination"
    log_error "  Required:  $(format_bytes $((SOURCE_SIZE * 1024)))"
    log_error "  Available: $(format_bytes $((DEST_AVAILABLE * 1024)))"
    exit 1
fi
log_both "✓ Sufficient disk space available (source: $(format_bytes $((SOURCE_SIZE * 1024))))"

# Step 4: Generate source checksums in parallel (if not skipping)
if [ "$SKIP_CHECKSUM" = "0" ]; then
    log_info "Generating MD5 checksums for source files ($CHECKSUM_JOBS parallel workers)..."
    SOURCE_CHECKSUM="$TEMP_DIR/source_sorted.txt"
    generate_local_checksums "$SOURCE_CLEAN" "$SOURCE_CHECKSUM"
    FILE_COUNT="$(wc -l < "$SOURCE_CHECKSUM" | tr -d ' ')"
    log_both "✓ Generated checksums for $FILE_COUNT files"
else
    log_warn "Skipping checksum generation (SKIP_CHECKSUM=1)"
fi

# Step 5: Transfer data with rsync
log_info "Starting rsync transfer (compression=${RSYNC_COMPRESS}, streams=${PARALLEL_STREAMS})..."
log_both ""

RSYNC_OPTS_ARR=(-a --partial --stats)
if rsync --info=progress2 --version >/dev/null 2>&1; then
    RSYNC_OPTS_ARR+=(--info=progress2)
else
    RSYNC_OPTS_ARR+=(-v --progress)
fi

case "$RSYNC_COMPRESS" in
    0|off|false|none)
        ;;
    1|on|true|all)
        RSYNC_OPTS_ARR+=(-z)
        ;;
    auto|*)
        # Skip compression on already-compressed bioinformatics & archive formats
        RSYNC_OPTS_ARR+=(-z --skip-compress=gz/tgz/zip/z/rpm/deb/iso/bz2/tbz/tbz2/xz/txz/zst/tzst/7z/rar/bam/cram/bcf/h5/h5ad/hdf5/loom/rds/rda/png/jpg/jpeg/gif/webp/mp4/mkv/mov/pdf/parquet/orc/lz4)
        ;;
esac

RSYNC_LOG="$TEMP_DIR/rsync.log"
RSYNC_SOURCE="$SOURCE_CLEAN"
RSYNC_DEST="$DEST_CLEAN"
if [ -d "$SOURCE_CLEAN" ]; then
    RSYNC_SOURCE="$SOURCE_CLEAN/"
    RSYNC_DEST="$DEST_CLEAN/"
fi

if [ -d "$SOURCE_CLEAN" ] && [ "$PARALLEL_STREAMS" -gt 1 ] 2>/dev/null; then
    # Multi-stream parallel directory transfer: create dir tree, then shard files across N rsync workers
    FILE_LIST="$TEMP_DIR/all_files.txt"
    (cd "$SOURCE_CLEAN" && find . -type f -print0) > "$FILE_LIST"
    if [ -s "$FILE_LIST" ]; then
        mkdir -p "$TEMP_DIR/shards"
        python3 - "$FILE_LIST" "$TEMP_DIR/shards" "$PARALLEL_STREAMS" << 'PY'
import os, sys
list_path, out_dir, n_streams = sys.argv[1], sys.argv[2], int(sys.argv[3])
with open(list_path, "rb") as f:
    paths = [p for p in f.read().split(b"\0") if p]
# Round-robin sharding balances file count across workers
buckets = [[] for _ in range(max(1, n_streams))]
for idx, p in enumerate(paths):
    buckets[idx % len(buckets)].append(p)
for idx, bucket in enumerate(buckets):
    if bucket:
        with open(os.path.join(out_dir, f"shard_{idx}.bin"), "wb") as out:
            out.write(b"\0".join(bucket) + b"\0")
PY
        PIDS=()
        SHARD_FAIL=0
        for shard in "$TEMP_DIR/shards"/shard_*.bin; do
            [ -f "$shard" ] || continue
            rsync "${RSYNC_OPTS_ARR[@]}" --from0 --files-from="$shard" \
                -e "$RSYNC_SSH_CMD" \
                "$RSYNC_SOURCE" \
                "$SSH_TARGET:$RSYNC_DEST" \
                >>"$RSYNC_LOG" 2>&1 &
            PIDS+=("$!")
        done
        for pid in "${PIDS[@]}"; do
            if ! wait "$pid"; then
                SHARD_FAIL=1
            fi
        done
        cat "$RSYNC_LOG" >> "$LOG_FILE"
        if [ "$SHARD_FAIL" -ne 0 ]; then
            log_error "One or more parallel rsync streams failed. Check log: $LOG_FILE"
            exit 1
        fi
        log_both ""
        log_both "✓ Parallel transfer (${PARALLEL_STREAMS} streams) completed successfully"
    else
        # Empty directory: single rsync to sync directory metadata
        rsync "${RSYNC_OPTS_ARR[@]}" -e "$RSYNC_SSH_CMD" "$RSYNC_SOURCE" "$SSH_TARGET:$RSYNC_DEST" \
            2>&1 | tee "$RSYNC_LOG" | tee -a "$LOG_FILE"
        log_both "✓ Transfer completed successfully"
    fi
else
    if rsync "${RSYNC_OPTS_ARR[@]}" \
        -e "$RSYNC_SSH_CMD" \
        "$RSYNC_SOURCE" \
        "$SSH_TARGET:$RSYNC_DEST" \
        2>&1 | tee "$RSYNC_LOG" | tee -a "$LOG_FILE"; then
        log_both ""
        log_both "✓ Transfer completed successfully"
    else
        log_error "Transfer failed. Check log: $LOG_FILE"
        exit 1
    fi
fi

# Extract rsync statistics
log_both ""
log_both "Transfer Statistics:"
grep -E "Number of files|Total file size|Total transferred file size|Literal data|Total bytes sent|Total bytes received" "$RSYNC_LOG" | tee -a "$LOG_FILE" || true

# Step 6: Verify checksums in parallel on destination (if not skipping)
if [ "$SKIP_CHECKSUM" = "0" ]; then
    log_info "Verifying data integrity with parallel remote MD5 checksums..."
    DEST_RAW="$TEMP_DIR/dest_raw.txt"
    DEST_SORTED="$TEMP_DIR/dest_sorted.txt"

    if [ -d "$SOURCE_CLEAN" ]; then
        REMOTE_MD5_CMD="cd $DEST_CLEAN_Q && P=\$(nproc 2>/dev/null || echo 4) && find . -type f -print0 | xargs -0 -r -P \"\$P\" -n 64 md5sum"
    else
        DEST_BASE="$(basename "$DEST_CLEAN")"
        DEST_BASE_Q="$(printf '%q' "$DEST_BASE")"
        # If DEST_CLEAN is a remote directory, the transferred file lands inside it with SOURCE's basename
        SRC_BASE="$(basename "$SOURCE_CLEAN")"
        SRC_BASE_Q="$(printf '%q' "$SRC_BASE")"
        REMOTE_MD5_CMD="if [ -d $DEST_CLEAN_Q ]; then cd $DEST_CLEAN_Q && md5sum ./$SRC_BASE_Q; else cd $DEST_PARENT_Q && md5sum ./$DEST_BASE_Q; fi"
    fi

    "${SSH_CMD_ARR[@]}" "$SSH_TARGET" "$REMOTE_MD5_CMD" > "$DEST_RAW" 2>>"$LOG_FILE"
    sed -E 's/^([0-9a-fA-F]+)[[:space:]]+\*?/\1	/' "$DEST_RAW" | LC_ALL=C sort > "$DEST_SORTED"

    # For single-file transfers where destination was renamed, compare hashes only
    if [ -f "$SOURCE_CLEAN" ] && [ "$(basename "$SOURCE_CLEAN")" != "$(basename "$DEST_CLEAN")" ]; then
        cut -f1 "$SOURCE_CHECKSUM" > "$TEMP_DIR/source_cmp.txt"
        cut -f1 "$DEST_SORTED" > "$TEMP_DIR/dest_cmp.txt"
    else
        cp "$SOURCE_CHECKSUM" "$TEMP_DIR/source_cmp.txt"
        cp "$DEST_SORTED" "$TEMP_DIR/dest_cmp.txt"
    fi

    if diff -u "$TEMP_DIR/source_cmp.txt" "$TEMP_DIR/dest_cmp.txt" > "$TEMP_DIR/checksum_diff.txt" 2>&1; then
        log_both "✓ All checksums match - transfer verified!"
        CHECKSUM_STATUS="PASSED"
    else
        log_error "Checksum mismatch detected!"
        cat "$TEMP_DIR/checksum_diff.txt" | tee -a "$LOG_FILE"
        CHECKSUM_STATUS="FAILED"
    fi
fi

# Step 7: Create immutable log
log_both ""
log_both "============================================================================"
log_both "Transfer Summary"
log_both "============================================================================"
log_both "Status:              $([ "$CHECKSUM_STATUS" = "FAILED" ] && echo "FAILED" || echo "SUCCESS")"
log_both "Files transferred:   $FILE_COUNT"
log_both "Checksum validation: $CHECKSUM_STATUS"
log_both "Completed at:        $(date)"
log_both "Log file:            $LOG_FILE"
log_both "============================================================================"

chmod 444 "$LOG_FILE"

log_info "Transfer complete! Log saved to: $LOG_FILE"

if [ "$CHECKSUM_STATUS" = "FAILED" ]; then
    exit 1
else
    exit 0
fi

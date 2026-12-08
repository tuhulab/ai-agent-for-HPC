#!/usr/bin/env bash
# ============================================================================
# SLURM Job Submission Script for UCloud Data Transfer
# ============================================================================
# Purpose: Submit a data transfer job from a SLURM HPC cluster to UCloud
# Author: tuhulab
# Usage: sbatch scripts/transfer/submit_transfer_ucloud.sh <source_path> <destination_path> <ucloud_port> [ucloud_host]
# Example: sbatch scripts/transfer/submit_transfer_ucloud.sh \
#            /path/to/source_data/ \
#            /work/<FOLDER>/dataset/ \
#            2631 \
#            ssh.cloud.sdu.dk
# ============================================================================

# SLURM directives
#SBATCH --job-name=ucloud-transfer
#SBATCH --partition=standard
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=4
#SBATCH --mem=8G
#SBATCH --time=12:00:00
#SBATCH --output=logs/transfer_%j.log
#SBATCH --error=logs/transfer_%j.err

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log_info() {
    echo -e "${GREEN}[INFO]${NC} $(date '+%Y-%m-%d %H:%M:%S') - $1"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $(date '+%Y-%m-%d %H:%M:%S') - $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $(date '+%Y-%m-%d %H:%M:%S') - $1" >&2
}

log_header() {
    echo -e "\n${BLUE}========================================${NC}"
    echo -e "${BLUE}$1${NC}"
    echo -e "${BLUE}========================================${NC}\n"
}

format_kib() {
    awk -v kb="$1" 'BEGIN {
        b = kb * 1024
        split("B KiB MiB GiB TiB PiB", u, " ")
        i = 1
        while (b >= 1024 && i < 6) { b /= 1024; i++ }
        printf "%.2f %s", b, u[i]
    }'
}

usage() {
    cat <<EOF
Usage: sbatch $0 <source_path> <destination_path> <ucloud_port> [ucloud_host]

Arguments:
  source_path       Local path on the SLURM cluster to transfer
  destination_path  Remote path on UCloud (e.g., /work/<FOLDER>/dataset/)
  ucloud_port       SSH port from UCloud job interface (REQUIRED)
  ucloud_host       UCloud hostname (default: ssh.cloud.sdu.dk)

Example:
    sbatch $0 \\
      /path/to/source_data/ \\
      /work/<FOLDER>/dataset/ \\
      2631 \\
      ssh.cloud.sdu.dk

Notes:
  - Data transfer happens asynchronously via SLURM
  - No 'screen' session needed (SLURM manages process continuity)
  - Check job status: squeue -u \$USER
  - Monitor transfer: tail -f logs/transfer_<jobid>.log (once job starts)
  - View completed job: sacct -j <jobid>

EOF
    exit 1
}

# ============================================================================
# Main Script
# ============================================================================

log_header "SLURM UCloud Data Transfer Job"

if [[ $# -lt 3 ]]; then
    log_error "Missing required arguments"
    usage
fi

SOURCE_PATH="${1}"
DEST_PATH="${2}"
UCLOUD_PORT="${3}"
UCLOUD_HOST="${4:-ssh.cloud.sdu.dk}"
JOB_ID_LABEL="${SLURM_JOB_ID:-local}"

log_info "SLURM Job ID: ${JOB_ID_LABEL}"
log_info "Source: ${SOURCE_PATH}"
log_info "Destination: ${DEST_PATH}"
log_info "UCloud Port: ${UCLOUD_PORT}"
log_info "UCloud Host: ${UCLOUD_HOST}"
log_info "Job submitted by: $(id -un)"
log_info "Current directory: $(pwd)"

log_info "Validating source path..."
if [[ ! -e "${SOURCE_PATH}" ]]; then
    log_error "Source path does not exist: ${SOURCE_PATH}"
    exit 1
fi
log_info "Source path validated ✓"

log_info "Validating UCloud port..."
if ! [[ "${UCLOUD_PORT}" =~ ^[0-9]+$ ]] || [ "${UCLOUD_PORT}" -lt 1 ] || [ "${UCLOUD_PORT}" -gt 65535 ]; then
    log_error "UCloud port must be a valid port number (1-65535): ${UCLOUD_PORT}"
    exit 1
fi
log_info "UCloud port validated ✓"

mkdir -p logs

# Calculate source size ONCE and export to transfer_to_ucloud.sh so it skips a second du scan
log_info "Calculating source data size..."
SOURCE_SIZE_KB="$(du -sk "${SOURCE_PATH}" | awk '{print $1}')"
export SOURCE_SIZE_KB
export NONINTERACTIVE=1
log_info "Source size: $(format_kib "${SOURCE_SIZE_KB}")"

log_header "Starting Data Transfer via transfer_to_ucloud.sh"

# Resolve transfer_to_ucloud.sh robustly (works from repo root or subdirectories; SLURM copies batch script to spool)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TRANSFER_SCRIPT=""
for candidate in \
    "${SLURM_SUBMIT_DIR:-$PWD}/scripts/transfer/transfer_to_ucloud.sh" \
    "${PWD}/scripts/transfer/transfer_to_ucloud.sh" \
    "${SCRIPT_DIR}/transfer_to_ucloud.sh"; do
    if [[ -f "${candidate}" ]]; then
        TRANSFER_SCRIPT="${candidate}"
        break
    fi
done

if [[ -z "${TRANSFER_SCRIPT}" ]]; then
    log_error "Transfer script not found (searched SLURM_SUBMIT_DIR, PWD, and script directory)"
    exit 1
fi

log_info "Running: ${TRANSFER_SCRIPT} ${SOURCE_PATH} ${DEST_PATH} ${UCLOUD_PORT} ${UCLOUD_HOST}"
log_info ""

if bash "${TRANSFER_SCRIPT}" "${SOURCE_PATH}" "${DEST_PATH}" "${UCLOUD_PORT}" "${UCLOUD_HOST}"; then
    log_header "Transfer Completed Successfully ✓"
    log_info "Data transfer completed successfully"
    log_info "Check ${DEST_PATH} on UCloud for transferred files"
    log_info "Log files are in: logs/"
    exit 0
else
    TRANSFER_EXIT_CODE=$?
    log_header "Transfer Failed ✗"
    log_error "Data transfer exited with code: ${TRANSFER_EXIT_CODE}"
    log_error "Check the log file for details: logs/transfer_${JOB_ID_LABEL}.log"
    exit ${TRANSFER_EXIT_CODE}
fi

#!/usr/bin/env bash
set -euo pipefail

# Restic Wrapper Script for UCloud Periodic Backups
# Automates setup, deduplicated backup, retention-safe cron scheduling, and restoration.
# Documentation: https://docs.cloud.sdu.dk/hands-on/periodic-backup.html

# Install Restic and cron only when missing (avoids slow apt-get on every run)
set_up_restic() {
    local need_apt=0
    command -v restic >/dev/null 2>&1 || need_apt=1
    if [[ "$ACTION" == "backup" && "$NO_CRON" != "1" ]]; then
        command -v cron >/dev/null 2>&1 || need_apt=1
    fi

    if [[ "$need_apt" -eq 1 ]]; then
        (
            sudo apt-get update -qq
            sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq cron restic
            if [[ "${RESTIC_AUTO_UPDATE:-0}" == "1" ]]; then
                sudo restic self-update || true
            fi
            if [[ -d /etc/bash_completion.d ]]; then
                sudo restic generate --bash-completion /etc/bash_completion.d/restic || true
            fi
        ) >/dev/null 2>&1
    fi

    if [[ "$ACTION" == "backup" && "$NO_CRON" != "1" ]] && command -v cron >/dev/null 2>&1; then
        if ! pgrep -x cron >/dev/null 2>&1; then
            sudo cron >/dev/null 2>&1 || true
        fi
    fi
}

# Idempotently upsert a bashrc export without duplicating lines
upsert_bashrc_export() {
    local rc_file="$1"
    local var_name="$2"
    local var_val="$3"
    local line
    line="export ${var_name}=$(printf '%q' "$var_val")"
    [[ -f "$rc_file" ]] || touch "$rc_file"
    if grep -q "^export ${var_name}=" "$rc_file" 2>/dev/null; then
        local tmp
        tmp="$(mktemp)"
        awk -v prefix="export ${var_name}=" -v repl="$line" '
            index($0, prefix) == 1 { if (!done) { print repl; done=1 }; next }
            { print }
        ' "$rc_file" > "$tmp"
        mv "$tmp" "$rc_file"
    else
        printf '%s\n' "$line" >> "$rc_file"
    fi
}

# Idempotently update crontab (replaces existing job for the same tag instead of duplicating)
update_crontab() {
    local job_line="$1"
    local tag="$2"
    local existing
    existing="$(crontab -l 2>/dev/null | grep -vF "$tag" || true)"
    if [[ -n "$existing" ]]; then
        printf '%s\n%s\n' "$existing" "$job_line" | crontab -
    else
        printf '%s\n' "$job_line" | crontab -
    fi
}

# Initialize variables
ACTION=""
RESTIC_REPOSITORY=""
RESTIC_SOURCE=""
RESTIC_TARGET=""
RESTIC_PASSWORD_FILE=""
RESTIC_SNAPSHOT="latest"
CRON_SCHEDULE="${RESTIC_CRON_SCHEDULE:-0 */2 * * *}"
LOG_FILE="${RESTIC_LOG_FILE:-/work/backup.log}"
NO_CRON="${RESTIC_NO_CRON:-0}"
SKIP_BASHRC="${RESTIC_SKIP_BASHRC:-0}"
EXTRA_ARGS=()

# Parse command-line arguments
while [[ $# -gt 0 ]]; do
    case "$1" in
        backup|restore)
            ACTION="$1"
            shift
            ;;
        -r)
            RESTIC_REPOSITORY="${2:-}"
            shift 2
            ;;
        -s)
            RESTIC_SOURCE="${2:-}"
            shift 2
            ;;
        -t)
            RESTIC_TARGET="${2:-}"
            shift 2
            ;;
        -p)
            RESTIC_PASSWORD_FILE="${2:-}"
            shift 2
            ;;
        --no-cron)
            NO_CRON=1
            shift
            ;;
        --schedule)
            CRON_SCHEDULE="${2:-}"
            shift 2
            ;;
        --log-file)
            LOG_FILE="${2:-}"
            shift 2
            ;;
        --snapshot)
            RESTIC_SNAPSHOT="${2:-latest}"
            shift 2
            ;;
        *)
            EXTRA_ARGS+=("$1")
            shift
            ;;
    esac
done

# Validate required inputs
if [[ -z "$ACTION" ]]; then
    echo "Error: No action specified (backup or restore required)." >&2
    exit 1
elif [[ -z "$RESTIC_REPOSITORY" || -z "$RESTIC_PASSWORD_FILE" ]]; then
    echo "Error: Missing required parameters. Please specify the repository (-r) and password file (-p)." >&2
    exit 1
fi

if [[ "$ACTION" == "backup" && -z "$RESTIC_SOURCE" ]]; then
    echo "Error: Source path (-s) is required for backup." >&2
    exit 1
elif [[ "$ACTION" == "restore" && -z "$RESTIC_TARGET" ]]; then
    echo "Error: Target path (-t) is required for restore." >&2
    exit 1
fi

# Ensure absolute paths are used for local paths
if [[ "$RESTIC_REPOSITORY" != *:* ]]; then
    RESTIC_REPOSITORY="$(readlink -m "$RESTIC_REPOSITORY")"
fi
RESTIC_PASSWORD_FILE="$(readlink -m "$RESTIC_PASSWORD_FILE")"
export RESTIC_REPOSITORY
export RESTIC_PASSWORD_FILE

# Keep Restic's cache on fast local storage instead of WekaFS
export RESTIC_CACHE_DIR="${RESTIC_CACHE_DIR:-${HOME}/.cache/restic}"

# Persist environment variables in ~/.bashrc idempotently
if [[ "$SKIP_BASHRC" != "1" && -n "${HOME:-}" ]]; then
    upsert_bashrc_export "${HOME}/.bashrc" "RESTIC_REPOSITORY" "$RESTIC_REPOSITORY"
    upsert_bashrc_export "${HOME}/.bashrc" "RESTIC_PASSWORD_FILE" "$RESTIC_PASSWORD_FILE"
fi

# Ensure Restic (and cron for backups) are available
set_up_restic

# Fast O(1) initialization check for local repos (avoids slow `restic snapshots` scan)
if [[ "$RESTIC_REPOSITORY" != *:* ]]; then
    if [[ ! -f "$RESTIC_REPOSITORY/config" ]]; then
        mkdir -p "$RESTIC_REPOSITORY"
        restic --retry-lock 5m init
    fi
else
    restic --retry-lock 5m cat config >/dev/null 2>&1 || restic --retry-lock 5m init
fi

# Perform backup or restoration
if [[ "$ACTION" == "backup" ]]; then
    RESTIC_SOURCE="$(readlink -m "$RESTIC_SOURCE")"
    export RESTIC_SOURCE
    restic --retry-lock 5m --password-file "$RESTIC_PASSWORD_FILE" -r "$RESTIC_REPOSITORY" \
        backup --host UCloud --verbose "$RESTIC_SOURCE" "${EXTRA_ARGS[@]}"
    echo "Backup completed successfully."

    if [[ "$NO_CRON" != "1" ]] && command -v crontab >/dev/null 2>&1; then
        # Build safely shell-quoted cron command (preserves globs like --exclude "*.tmp")
        QUOTED_EXTRA=""
        for arg in "${EXTRA_ARGS[@]}"; do
            QUOTED_EXTRA+=" $(printf '%q' "$arg")"
        done
        CRON_TAG="# restic-wrapper:${RESTIC_REPOSITORY}:${RESTIC_SOURCE}"
        BACKUP_JOB="${CRON_SCHEDULE} restic --retry-lock 5m --password-file $(printf '%q' "$RESTIC_PASSWORD_FILE") -r $(printf '%q' "$RESTIC_REPOSITORY") backup --host UCloud --verbose $(printf '%q' "$RESTIC_SOURCE")${QUOTED_EXTRA} >> $(printf '%q' "$LOG_FILE") 2>&1 ${CRON_TAG}"
        update_crontab "$BACKUP_JOB" "$CRON_TAG"
        echo "Backup scheduled successfully."
        crontab -l
    fi
elif [[ "$ACTION" == "restore" ]]; then
    RESTIC_TARGET="$(readlink -m "$RESTIC_TARGET")"
    mkdir -p "$RESTIC_TARGET"
    restic --retry-lock 5m -r "$RESTIC_REPOSITORY" \
        restore "$RESTIC_SNAPSHOT" --password-file "$RESTIC_PASSWORD_FILE" \
        --target "$RESTIC_TARGET" --host UCloud "${EXTRA_ARGS[@]}"
    echo "Data restoration completed."
fi

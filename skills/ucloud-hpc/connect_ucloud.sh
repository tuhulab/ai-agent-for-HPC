#!/usr/bin/env bash

# ============================================================================
# ucloud-connect: Utility for human users to connect to UCloud HPC
# ============================================================================
# Purpose:
#   Updates the target "Host ucloud-*" block in ~/.ssh/config with the dynamic
#   port assigned to a running UCloud job, sets up tunneling / optional
#   ProxyJump, and connects via interactive Terminal (SSH) or VSCode Remote-SSH.
#
# Supports two network environments:
#   1. Direct / unrestricted network:
#      Direct connection to ssh.cloud.sdu.dk.
#   2. Firewalled / corporate network:
#      Optional ProxyJump via a bastion/jump host (--proxyjump USER@HOST or
#      UCLOUD_PROXYJUMP env var).
#
# NOTE FOR AI AGENTS:
#   This script is intended for HUMAN interaction. Automated AI agents should
#   NOT mutate ~/.ssh/config. Instead, capture the dynamic port in memory and
#   invoke SSH directly with command-line flags:
#     - Direct:     ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -p <PORT> ucloud@ssh.cloud.sdu.dk '<cmd>'
#     - ProxyJump:  ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -J <USER>@<JUMP_HOST> -p <PORT> ucloud@ssh.cloud.sdu.dk '<cmd>'
# ============================================================================

set -euo pipefail
umask 077

CONFIG_FILE="${SSH_CONFIG_FILE:-$HOME/.ssh/config}"
BACKUP_DIR="${SSH_BACKUP_DIR:-$HOME/.ssh/config_backups}"
HOST_NAME="ucloud-vm"
REMOTE_DIR="/work"
DEFAULT_PROXYJUMP="${UCLOUD_PROXYJUMP:-}"
DEFAULT_FORWARD="8888 localhost:8888"

# Colors for output
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
CYAN='\033[0;36m'
NC='\033[0m'

show_help() {
    cat <<EOF
Usage: connect_ucloud [options] [vm|k8s] [port-number] [terminal|vscode|none]

Utility for human users to configure ~/.ssh/config for UCloud jobs and connect via Terminal or VSCode.

Arguments:
  target                 Target environment: 'vm' (default) or 'k8s'
  port-number            UCloud SSH port from the job progress page (1-65535)
  client                 Connection method: 'terminal' (default), 'vscode', or 'none'

Modes:
  -j, --proxyjump TARGET Connect via SSH ProxyJump (e.g. user@jump.example.org)
  -d, --direct           Direct connection without ProxyJump (clears existing ProxyJump)

Target Host:
  vm, --vm               Target 'Host ucloud-vm' in ~/.ssh/config (Virtual Machine, default)
  k8s, --k8s             Target 'Host ucloud-k8s' in ~/.ssh/config (Kubernetes container)
  --name HOST            Target arbitrary 'Host <HOST>' in ~/.ssh/config

Connection Client:
  -t, --terminal, --ssh  Connect via interactive Terminal SSH (default)
  -c, --vscode, --code   Connect via VSCode Remote-SSH
  -n, --no-launch        Update SSH config only; do not launch any client
      --no-code          Legacy alias for --no-launch

Options:
  -f, --forward SPEC     Port forwarding spec (default: '${DEFAULT_FORWARD}')
      --no-forward       Disable LocalForward
  -h, --help             Show this help message

Environment Variables:
  UCLOUD_PROXYJUMP       Default ProxyJump target (e.g. user@jump.example.org)

Examples:
  connect_ucloud
  connect_ucloud vm 2523
  connect_ucloud -c vm 2523
  connect_ucloud k8s 2820
  connect_ucloud -j user@jump.example.org vm 2523
  connect_ucloud --direct vm 2523
  connect_ucloud -n vm 2523
EOF
}

# Parse options
MODE=""
PORT_NUMBER=""
HOST_EXPLICIT=false
CUSTOM_PROXYJUMP=""
LOCAL_FORWARD="$DEFAULT_FORWARD"
CLIENT=""
CLIENT_EXPLICIT=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)
            show_help
            exit 0
            ;;
        -d|--direct)
            MODE="direct"
            shift
            ;;
        vm|--vm)
            HOST_NAME="ucloud-vm"
            HOST_EXPLICIT=true
            shift
            ;;
        k8s|--k8s)
            HOST_NAME="ucloud-k8s"
            HOST_EXPLICIT=true
            shift
            ;;
        --name)
            if [[ -n "${2:-}" && ! "$2" =~ ^- ]]; then
                HOST_NAME="$2"
                HOST_EXPLICIT=true
                shift 2
            else
                echo -e "${RED}Error: --name requires a host name${NC}" >&2
                exit 1
            fi
            ;;
        -j|--proxyjump)
            if [[ -n "${2:-}" && ! "$2" =~ ^- ]]; then
                MODE="proxyjump"
                CUSTOM_PROXYJUMP="$2"
                shift 2
            else
                echo -e "${RED}Error: --proxyjump requires a target${NC}" >&2
                exit 1
            fi
            ;;
        -f|--forward)
            if [[ -n "${2:-}" && ! "$2" =~ ^- ]]; then
                LOCAL_FORWARD="$2"
                shift 2
            else
                echo -e "${RED}Error: --forward requires a forwarding specification${NC}" >&2
                exit 1
            fi
            ;;
        --no-forward)
            LOCAL_FORWARD=""
            shift
            ;;
        -t|--terminal|--ssh|terminal|ssh|term)
            CLIENT="terminal"
            CLIENT_EXPLICIT=true
            shift
            ;;
        -c|--vscode|--code|vscode|code)
            CLIENT="vscode"
            CLIENT_EXPLICIT=true
            shift
            ;;
        -n|--no-launch|--no-code|none|no-launch)
            CLIENT="none"
            CLIENT_EXPLICIT=true
            shift
            ;;
        *)
            if [[ -z "$PORT_NUMBER" && "$1" =~ ^[0-9]+$ ]]; then
                PORT_NUMBER="$1"
                shift
            else
                echo -e "${RED}Error: Unknown argument '$1'${NC}" >&2
                show_help
                exit 1
            fi
            ;;
    esac
done

# Ensure SSH config directory and file exist with safe permissions
CONFIG_DIR="${CONFIG_FILE%/*}"
[[ "$CONFIG_DIR" == "$CONFIG_FILE" ]] && CONFIG_DIR="."
[[ -d "$CONFIG_DIR" ]] || mkdir -p "$CONFIG_DIR"
if [[ ! -f "$CONFIG_FILE" ]]; then
    : > "$CONFIG_FILE"
fi

# Resolve target HOST_NAME BEFORE inspecting ProxyJump or modifying config
if [[ "$HOST_EXPLICIT" = false ]]; then
    echo -e "${YELLOW}Select target environment:${NC}"
    echo -e "  ${CYAN}1)${NC} Virtual Machine (ucloud-vm) [default]"
    echo -e "  ${CYAN}2)${NC} Kubernetes Container (ucloud-k8s)"
    read -r -p "Enter choice [1/2, default=1]: " HOST_CHOICE
    case "$HOST_CHOICE" in
        2|k8s|container) HOST_NAME="ucloud-k8s" ;;
        *) HOST_NAME="ucloud-vm" ;;
    esac
fi

if [[ -z "$PORT_NUMBER" ]]; then
    echo -e "${YELLOW}Enter UCloud SSH port for $HOST_NAME (from job progress view):${NC}"
    read -r PORT_NUMBER
fi

# Validate port number BEFORE mutating files or creating backups
if ! [[ "$PORT_NUMBER" =~ ^[0-9]+$ ]] || [ "$PORT_NUMBER" -lt 1 ] || [ "$PORT_NUMBER" -gt 65535 ]; then
    echo -e "${RED}Error: Invalid port number '$PORT_NUMBER'. Must be between 1 and 65535.${NC}" >&2
    exit 1
fi

# Determine ProxyJump mode:
#   "direct"    -> clear ProxyJump
#   "set"       -> force PROXY_JUMP value
#   "preserve"  -> keep existing ProxyJump inside target Host block (handled in the single awk pass)
if [[ "$MODE" = "direct" ]]; then
    PJ_MODE="direct"
    PROXY_JUMP=""
elif [[ -n "$CUSTOM_PROXYJUMP" ]]; then
    PJ_MODE="set"
    PROXY_JUMP="$CUSTOM_PROXYJUMP"
elif [[ -n "$DEFAULT_PROXYJUMP" ]]; then
    PJ_MODE="set"
    PROXY_JUMP="$DEFAULT_PROXYJUMP"
else
    PJ_MODE="preserve"
    PROXY_JUMP=""
fi

# Single-pass awk update: rewrites ~/.ssh/config atomically AND emits the updated block
# (with line 1 carrying resolved ProxyJump) to a single temp file.
TMP_CFG="${CONFIG_DIR}/.config.tmp.$$"
TMP_BLK="${CONFIG_DIR}/.config.blk.$$"
trap 'rm -f "$TMP_CFG" "$TMP_BLK"' EXIT

awk -v hostname="ssh.cloud.sdu.dk" \
    -v user="ucloud" \
    -v port="$PORT_NUMBER" \
    -v pj_mode="$PJ_MODE" \
    -v proxyjump="$PROXY_JUMP" \
    -v localforward="$LOCAL_FORWARD" \
    -v stricts="no" \
    -v knownhosts="/dev/null" \
    -v target_host="$HOST_NAME" \
    -v blk_out="$TMP_BLK" '
BEGIN {
    order[1]="HostName";              val["HostName"]=hostname
    order[2]="User";                  val["User"]=user
    order[3]="Port";                  val["Port"]=port
    order[4]="ProxyJump";             val["ProxyJump"]=proxyjump
    order[5]="LocalForward";          val["LocalForward"]=localforward
    order[6]="StrictHostKeyChecking"; val["StrictHostKeyChecking"]=stricts
    order[7]="UserKnownHostsFile";    val["UserKnownHostsFile"]=knownhosts
    n=7; in_ucloud=0; ucloud_found=0; resolved_pj=proxyjump; bn=0
}
function emit_blk(s) {
    blk[++bn] = s
}
function flush_missing() {
    for (i=1; i<=n; i++) {
        k = order[i]
        if (!(k in seen) && val[k] != "") {
            out = "  " k " " val[k]
            print out
            emit_blk(out)
        }
    }
}
/^[ \t]*Host[ \t]+/ {
    t=$0; sub(/^[ \t]*Host[ \t]+/, "", t)
    split(t, pats, /[ \t]+/)
    if (pats[1] == target_host) {
        in_ucloud=1; ucloud_found=1
        print
        emit_blk($0)
        next
    }
    if (in_ucloud) { flush_missing(); in_ucloud=0 }
    print
    next
}
in_ucloud {
    line=$0
    sub(/^[ \t]+/, "", line)
    if (line ~ /^[A-Za-z][A-Za-z0-9]*[ \t]/) {
        split(line, parts, /[ \t]+/)
        d=parts[1]
        if (d in val) {
            if (d in seen) next
            seen[d]=1
            if (d == "ProxyJump" && pj_mode == "preserve") {
                pj_val = line
                sub(/^ProxyJump[ \t]+/, "", pj_val)
                resolved_pj = pj_val
                out = "  ProxyJump " pj_val
                print out
                emit_blk(out)
            } else if (val[d] != "") {
                out = "  " d " " val[d]
                print out
                emit_blk(out)
            }
            next
        }
    }
    print
    emit_blk($0)
    next
}
{ print }
END {
    if (in_ucloud) flush_missing()
    if (!ucloud_found) {
        print ""
        print "Host " target_host
        emit_blk("Host " target_host)
        for (i=1; i<=n; i++) {
            k = order[i]
            if (val[k] != "") {
                out = "  " k " " val[k]
                print out
                emit_blk(out)
            }
        }
    }
    print resolved_pj > blk_out
    for (i=1; i<=bn; i++) print blk[i] > blk_out
}
' "$CONFIG_FILE" > "$TMP_CFG"

{
    IFS= read -r RESOLVED_PJ || true
    UPDATED_BLOCK="$(</dev/stdin)"
} < "$TMP_BLK"

if [[ -n "$RESOLVED_PJ" ]]; then
    echo -e "${CYAN}[Mode: ProxyJump via ${RESOLVED_PJ}]${NC}"
else
    echo -e "${CYAN}[Mode: Direct connection to ssh.cloud.sdu.dk]${NC}"
fi

# Only create a backup and replace if the config actually changed
if cmp -s "$CONFIG_FILE" "$TMP_CFG"; then
    echo -e "${GREEN}✓ SSH config already up to date (port $PORT_NUMBER)${NC}"
else
    [[ -d "$BACKUP_DIR" ]] || mkdir -p "$BACKUP_DIR"
    printf -v TIMESTAMP '%(%Y%m%d_%H%M%S)T' -1
    BACKUP_FILE="$BACKUP_DIR/config_${TIMESTAMP}"
    cp "$CONFIG_FILE" "$BACKUP_FILE"
    echo -e "${GREEN}✓ Backup created: $BACKUP_FILE${NC}"
    mv "$TMP_CFG" "$CONFIG_FILE"
    echo -e "${GREEN}✓ SSH config updated (port $PORT_NUMBER)${NC}"
fi

# Display the exact updated host block (never prints the following Host header)
echo -e "\n${YELLOW}Updated $HOST_NAME configuration in ${CONFIG_FILE}:${NC}"
printf '%s\n' "$UPDATED_BLOCK"

# Determine connection client if not explicitly specified
if [[ "$CLIENT_EXPLICIT" = false ]]; then
    if [[ -t 0 ]]; then
        echo -e "\n${YELLOW}Select connection client:${NC}"
        echo -e "  ${CYAN}1)${NC} Terminal (SSH) [default]"
        echo -e "  ${CYAN}2)${NC} VSCode Remote-SSH"
        echo -e "  ${CYAN}3)${NC} None (update ~/.ssh/config only)"
        read -r -p "Enter choice [1/2/3, default=1]: " CLIENT_CHOICE
        case "$CLIENT_CHOICE" in
            2|vscode|code) CLIENT="vscode" ;;
            3|none|no|n) CLIENT="none" ;;
            *) CLIENT="terminal" ;;
        esac
    else
        CLIENT="none"
    fi
fi

if [[ -n "$LOCAL_FORWARD" ]]; then
    FWD_LOCAL_PORT="${LOCAL_FORWARD%% *}"
    echo -e "${YELLOW}Tip: with tunnel active, forwarded port is available at ${GREEN}http://localhost:${FWD_LOCAL_PORT}${NC}"
fi

# Connect via selected client
case "$CLIENT" in
    vscode)
        if command -v code >/dev/null 2>&1; then
            echo -e "\n${GREEN}Connecting to $HOST_NAME via VSCode...${NC}"
            code --folder-uri "vscode-remote://ssh-remote+$HOST_NAME$REMOTE_DIR"
            echo -e "${GREEN}✓ VSCode connection initiated!${NC}"
        else
            echo -e "\n${YELLOW}VSCode CLI ('code') not found in PATH.${NC}"
            echo -e "Falling back to Terminal (ssh)..."
            echo -e "${GREEN}Connecting to $HOST_NAME via Terminal (ssh)...${NC}\n"
            exec ssh "$HOST_NAME"
        fi
        ;;
    terminal)
        echo -e "\n${GREEN}Connecting to $HOST_NAME via Terminal (ssh)...${NC}\n"
        exec ssh "$HOST_NAME"
        ;;
    none)
        echo -e "\n${GREEN}SSH config ready. Connect manually via:${NC} ${CYAN}ssh $HOST_NAME${NC}"
        ;;
esac

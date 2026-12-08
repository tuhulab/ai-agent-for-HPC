#!/usr/bin/env bash
# ==============================================================================
# UCloud VM Bootstrap Script (vm-ubuntu)
# ==============================================================================
# Purpose:
#   Turns a freshly launched UCloud Ubuntu VM into a fully configured,
#   high-performance agentic and developer workstation in under 2 minutes.
#
# Key Features:
#   1. Installs modern CLI tools: starship, fastfetch, eza, bat, git, tmux, uv.
#   2. Installs Docker engine, bubblewrap/socat, and configures non-root Docker permissions.
#   3. Installs Node.js 22, agent CLIs (Claude Code, Grok Build, Pi, OMP, Herdr)
#      on local ext4, the `agy-ide` Remote-SSH CLI wrapper, and targeted AppArmor
#      userns profiles for coding-agent sandboxes.
#   4. Installs Ghostty terminfo to eliminate "unknown terminal type" errors.
#   5. Wires shared Git credentials and AI tokens from the persistent drive (/work/*)
#      without compromising local SSD execution speeds (Option B clean separation).
#   6. Configures Oh My Tmux with native touchpad/mouse wheel scrolling.
#   7. Completely idempotent — safe to re-run anytime.
#
# Pi and OMP are installed in this script, not via omp-vm-launcher.sh / omp-heal.sh.
# Those wrappers existed for ephemeral HPC homes and virtiofs SQLite. On a VM the
# home disk is ext4, so each tool gets a real data directory and the shell
# functions below keep their environment variables from leaking into each other.
# ==============================================================================

set -euo pipefail

# Colors
GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

echo -e "${CYAN}======================================================${NC}"
echo -e "${CYAN}       UCloud VM Automatic Workstation Bootstrap      ${NC}"
echo -e "${CYAN}======================================================${NC}"

# Target user resolution (works whether run as ucloud, sudo, or root during cloud-init)
TARGET_USER="${SUDO_USER:-$(id -un)}"
if [ "$TARGET_USER" = "root" ] && id "ucloud" >/dev/null 2>&1; then
    TARGET_USER="ucloud"
fi
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
[ -z "$TARGET_HOME" ] && TARGET_HOME="$HOME"

# ------------------------------------------------------------------------------
# 1. Discover Persistent Mounted Folder under /work
# ------------------------------------------------------------------------------
echo -e "\n${YELLOW}[1/7] Discovering persistent storage...${NC}"
# Prefer the /work drive that contains this script (it hosts the shared Git/SSH
# credentials and the agent bin/ trees: omp.real, herdr.real, etc.). On VMs with
# multiple project drives (/work/project-a, /work/project-b, /work/personal), the
# alphabetical-first heuristic picks the wrong one, silently skipping agent installs.
# Resolve symlinks. `bash /work/<FOLDER>/bootstrap_vm.sh` may be a symlink into this
# repo; dirname of the symlink would miss the sibling backup script.
SOURCE="${BASH_SOURCE[0]}"
while [ -L "$SOURCE" ]; do
    DIR="$(cd -P "$(dirname "$SOURCE")" && pwd)"
    SOURCE="$(readlink "$SOURCE")"
    [[ "$SOURCE" != /* ]] && SOURCE="$DIR/$SOURCE"
done
SCRIPT_DIR="$(cd -P "$(dirname "$SOURCE")" && pwd)"
MOUNTED_DIR=""
if [[ "$SCRIPT_DIR" == /work/* ]]; then
    MOUNTED_DIR="$(echo "$SCRIPT_DIR" | sed -E 's|^(/work/[^/]+).*|\1|')"
fi
# Fallback: pick a drive that actually carries the agent artifacts/credentials.
if [ -z "$MOUNTED_DIR" ] || [ ! -d "$MOUNTED_DIR" ]; then
    for cand in /work/*/; do
        [ "$cand" = "/work/lost+found/" ] && continue
        if [ -f "${cand}bin/omp.real" ] || [ -f "${cand}bin/herdr.real" ] || [ -f "${cand}.gitconfig" ]; then
            MOUNTED_DIR="${cand%/}"
            break
        fi
    done
fi
[ -z "$MOUNTED_DIR" ] && MOUNTED_DIR="$(ls -d /work/*/ 2>/dev/null | grep -v 'lost+found' | head -n 1 | sed 's/\/$//' || true)"

if [ -n "$MOUNTED_DIR" ] && [ -d "$MOUNTED_DIR" ]; then
    echo -e "${GREEN}✓ Found persistent volume: ${CYAN}${MOUNTED_DIR}${NC}"
else
    echo -e "${RED}Warning: No attached project drive found in /work/. Proceeding with standalone setup.${NC}"
    MOUNTED_DIR=""
fi

# ------------------------------------------------------------------------------
# 2. System Packages & Modern CLI Utilities
# ------------------------------------------------------------------------------
echo -e "\n${YELLOW}[2/7] Installing system packages, Docker, and runtimes...${NC}"
sudo apt-get update -qq

sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    starship \
    fastfetch \
    eza \
    bat \
    zsh \
    git \
    tmux \
    curl \
    jq \
    glow \
    build-essential \
    docker.io \
    docker-compose-v2 \
    nodejs \
    neovim \
    gh \
    restic \
    rsync \
    unzip \
    xz-utils \
    ca-certificates \
    bubblewrap \
    socat
# Configure Docker permissions for target user
if id -nG "$TARGET_USER" | grep -qw "docker"; then
    echo -e "${GREEN}✓ User $TARGET_USER already in docker group${NC}"
else
    sudo usermod -aG docker "$TARGET_USER"
    echo -e "${GREEN}✓ Added $TARGET_USER to docker group (active in new subshells)${NC}"
fi
sudo systemctl enable --now docker

# Ubuntu names the bat binary batcat. Link it only when that name is the one installed.
if [ -x /usr/bin/batcat ] && [ ! -e /usr/local/bin/bat ]; then
    sudo ln -sf /usr/bin/batcat /usr/local/bin/bat
fi

# Ensure ~/.local/bin and ~/.config exist
mkdir -p "$TARGET_HOME/.local/bin" "$TARGET_HOME/.config"

# Install uv (blazing-fast Python package and venv runner)
if ! command -v uv >/dev/null 2>&1 && [ ! -f "$TARGET_HOME/.local/bin/uv" ]; then
    echo -e "${CYAN}Installing Astral uv...${NC}"
    curl -LsSf https://astral.sh/uv/install.sh | env HOME="$TARGET_HOME" sh
fi

# ------------------------------------------------------------------------------
# 3. Agent CLIs (Claude Code, Grok Build, OMP, Pi, Herdr) on Local SSD
# ------------------------------------------------------------------------------
echo -e "\n${YELLOW}[3/7] Setting up native Agent CLIs on local SSD...${NC}"

# Claude Code (native installer — avoids a root-owned npm-global install that
# later blocks `claude update`/uninstall with EACCES once Claude self-migrates
# to a native build; CLAUDE_INSTALL_ALLOW_SUDO is needed since this script may
# run as root/via sudo during cloud-init, and HOME keeps it in $TARGET_HOME
# instead of root's home)
if ! command -v claude >/dev/null 2>&1 && [ ! -f "$TARGET_HOME/.local/bin/claude" ]; then
    echo -e "${CYAN}Installing Claude Code CLI (native)...${NC}"
    curl -fsSL https://claude.ai/install.sh | env HOME="$TARGET_HOME" CLAUDE_INSTALL_ALLOW_SUDO=1 bash
fi

# Grok Build CLI (xAI native binary in ~/.grok/bin, symlinked into ~/.local/bin;
# SHELL="" skips the installer's rc-file mutation since step 6 regenerates
# ~/.bashrc and ~/.zshrc with ~/.grok/bin and completions wired in)
if ! command -v grok >/dev/null 2>&1 \
    && [ ! -x "$TARGET_HOME/.grok/bin/grok" ] \
    && [ ! -x "$TARGET_HOME/.local/bin/grok" ]; then
    echo -e "${CYAN}Installing Grok Build CLI (native)...${NC}"
    curl -fsSL https://x.ai/cli/install.sh \
        | env HOME="$TARGET_HOME" PATH="$TARGET_HOME/.local/bin:$PATH" SHELL="" bash
fi

# Node.js 22 with the npm that ships in the official tarball. Ubuntu's separate
# `npm` package is npm 9, and Ubuntu's corepack shim currently activates npm 12,
# which refuses this Node 22. Download one archive and extract it on the local
# SSD. Copying the unpacked tree from /work is tens of thousands of virtiofs
# metadata ops and stalls for many minutes.
install_node_prefix() {
    local dest="$TARGET_HOME/.local"
    local ver="v22.23.2"
    if [ -x "$dest/bin/node" ] && "$dest/bin/npm" -v >/dev/null 2>&1; then
        return 0
    fi
    local tmp src
    tmp="$(mktemp -d)"
    echo -e "${CYAN}Downloading Node.js ${ver} and extracting to ${dest} (local SSD)...${NC}"
    curl -fL --retry 3 -o "$tmp/node.tar.xz" \
        "https://nodejs.org/dist/${ver}/node-${ver}-linux-x64.tar.xz"
    tar -xJf "$tmp/node.tar.xz" -C "$tmp"
    src="$tmp/node-${ver}-linux-x64"
    mkdir -p "$dest/bin" "$dest/lib"
    rm -rf "$dest/lib/node_modules"
    cp -a "$src/bin/." "$dest/bin/"
    cp -a "$src/lib/node_modules" "$dest/lib/"
    rm -rf "$tmp"
}
install_node_prefix
export PATH="$TARGET_HOME/.bun/bin:$TARGET_HOME/.grok/bin:$TARGET_HOME/.local/bin:$PATH"

# Fold a SQLite file (including its WAL) into a standalone database on ext4.
copy_sqlite() {
    local src="$1" dst="$2"
    [ -f "$src" ] && [ ! -L "$src" ] || return 0
    # Stage on local disk first. Opening a WAL database directly on virtiofs
    # fails with SQLITE_IOERR_SHMMAP; /tmp is tmpfs and accepts the mmap.
    local tmp base
    tmp="$(mktemp -d)"
    base="$(basename "$src")"
    cp -p "$src" "$tmp/$base"
    if [ -f "${src}-wal" ] && [ ! -L "${src}-wal" ]; then
        cp -p "${src}-wal" "$tmp/${base}-wal"
    fi
    mkdir -p "$(dirname "$dst")"
    if ! python3 - "$tmp/$base" "$dst" << 'PY'
import os, sqlite3, sys
src, dst = sys.argv[1], sys.argv[2]
os.makedirs(os.path.dirname(dst), exist_ok=True)
temporary = dst + ".tmp"
if os.path.exists(temporary):
    os.remove(temporary)
source = sqlite3.connect(f"file:{src}?mode=ro", uri=True, timeout=60)
destination = sqlite3.connect(temporary)
try:
    source.backup(destination)
    row = destination.execute("PRAGMA quick_check").fetchone()
    if row != ("ok",):
        raise SystemExit(f"quick_check failed for {src}: {row!r}")
finally:
    destination.close()
    source.close()
os.chmod(temporary, 0o600)
os.replace(temporary, dst)
PY
    then
        cp -p "$tmp/$base" "$dst"
        chmod 600 "$dst"
    fi
    rm -rf "$tmp"
}

# Replace a virtiofs symlink with a real directory. Live SQLite stays on ext4.
materialize_home() {
    local path="$1"
    if [ -L "$path" ]; then
        rm -f "$path"
    fi
    install -d -m 700 "$path"
}

# Pi and OMP share PI_CODING_AGENT_DIR. Exporting it for Pi makes OMP open
# Pi's databases. Keep each tree on ext4 and let the shell functions in the
# profile point each command at its own directory.
materialize_home "$TARGET_HOME/.pi"
materialize_home "$TARGET_HOME/.omp"
install -d -m 700 "$TARGET_HOME/.local/state" "$TARGET_HOME/.pi/agent" "$TARGET_HOME/.omp/agent"

if [ -n "$MOUNTED_DIR" ] && [ -d "$MOUNTED_DIR/.pi" ] && [ ! -f "$TARGET_HOME/.pi/agent/auth.json" ]; then
    echo -e "${CYAN}Seeding Pi state onto local ext4...${NC}"
    rsync -a --exclude '*.db' --exclude '*.db-wal' --exclude '*.db-shm' \
        --exclude 'backup-pre-*' \
        "$MOUNTED_DIR/.pi/" "$TARGET_HOME/.pi/"
    while IFS= read -r db; do
        copy_sqlite "$db" "$TARGET_HOME/.pi/${db#"$MOUNTED_DIR/.pi/"}"
    done < <(find "$MOUNTED_DIR/.pi" -type f -name '*.db' ! -path '*/backup-pre-*')
fi

if [ -n "$MOUNTED_DIR" ] && [ -d "$MOUNTED_DIR/.omp" ] && [ ! -f "$TARGET_HOME/.omp/agent/config.yml" ]; then
    echo -e "${CYAN}Seeding OMP state onto local ext4...${NC}"
    # plugins/ and puppeteer/ are recreated by OMP. Copying them is hundreds of
    # megabytes of tiny files over virtiofs and stalls the bootstrap.
    rsync -a \
        --exclude '/omp-launcher.sh' --exclude '/db' \
        --exclude '/backup' --exclude '/logs' \
        --exclude '/plugins' --exclude '/puppeteer' \
        "$MOUNTED_DIR/.omp/" "$TARGET_HOME/.omp/"
fi
for db in agent.db history.db models.db; do
    dest="$TARGET_HOME/.omp/agent/$db"
    if [ -L "$dest" ] || [ ! -f "$dest" ]; then
        rm -f "$dest" "${dest}-wal" "${dest}-shm"
        if [ -n "$MOUNTED_DIR" ] && [ -f "$MOUNTED_DIR/.omp/db/$db" ] && [ ! -L "$MOUNTED_DIR/.omp/db/$db" ]; then
            copy_sqlite "$MOUNTED_DIR/.omp/db/$db" "$dest"
        elif [ -n "$MOUNTED_DIR" ] && [ -f "$MOUNTED_DIR/.omp/agent/$db" ] && [ ! -L "$MOUNTED_DIR/.omp/agent/$db" ]; then
            copy_sqlite "$MOUNTED_DIR/.omp/agent/$db" "$dest"
        fi
    fi
done

# Pi CLI, user-owned under ~/.local (a root-owned npm -g install breaks later updates).
if ! command -v pi >/dev/null 2>&1 && [ ! -x "$TARGET_HOME/.local/bin/pi" ]; then
    echo -e "${CYAN}Installing Pi Coding Agent...${NC}"
    "$TARGET_HOME/.local/bin/npm" install -g --prefix "$TARGET_HOME/.local" @earendil-works/pi-coding-agent
fi

# Bun is what OMP uses to install plugins. The official installer lands in ~/.bun.
if ! command -v bun >/dev/null 2>&1 && [ ! -x "$TARGET_HOME/.bun/bin/bun" ]; then
    echo -e "${CYAN}Installing Bun...${NC}"
    curl -fsSL https://bun.sh/install | env HOME="$TARGET_HOME" BUN_INSTALL="$TARGET_HOME/.bun" bash
fi

# OMP's real executable. `omp update` replaces this ELF in place. Isolation
# lives in the shell function, which an update cannot overwrite.
OMP_BIN="$TARGET_HOME/.local/bin/omp"
OMP_SRC=""
if [ -n "$MOUNTED_DIR" ] && [ -f "$MOUNTED_DIR/bin/omp.real" ]; then
    OMP_SRC="$MOUNTED_DIR/bin/omp.real"
elif [ -x "$OMP_BIN.real" ]; then
    OMP_SRC="$OMP_BIN.real"
fi
if [ -f "$OMP_BIN" ] && [ "$(head -c 4 "$OMP_BIN" 2>/dev/null)" = "$(printf '\177ELF')" ]; then
    echo -e "${GREEN}✓ OMP binary already installed${NC}"
elif [ -n "$OMP_SRC" ]; then
    echo -e "${CYAN}Installing OMP binary onto local ext4...${NC}"
    install -m 700 "$OMP_SRC" "$OMP_BIN"
else
    echo -e "${RED}Warning: OMP binary not found at ${MOUNTED_DIR}/bin/omp.real.${NC}"
fi
rm -f "$OMP_BIN.launcher" "$TARGET_HOME/.local/libexec/omp-heal.sh"

# Hourly Restic snapshots protect the local Pi and OMP trees if the VM is deleted.
OMP_BACKUP_SRC="$SCRIPT_DIR/backup_omp_vm.py"
if [ -f "$OMP_BACKUP_SRC" ]; then
    install -m 700 "$OMP_BACKUP_SRC" "$TARGET_HOME/.local/bin/omp-backup"
fi
if [ -n "$MOUNTED_DIR" ] && [ -x "$TARGET_HOME/.local/bin/omp-backup" ] \
    && [ ! -L "$TARGET_HOME/.omp" ] && [ ! -L "$TARGET_HOME/.pi" ]; then
    sudo tee /etc/systemd/system/omp-backup.service >/dev/null << OMP_SERVICE_EOF
[Unit]
Description=Back up VM-local Pi and OMP state
After=local-fs.target
RequiresMountsFor=${MOUNTED_DIR}
ConditionPathIsDirectory=${MOUNTED_DIR}

[Service]
Type=oneshot
User=${TARGET_USER}
UMask=0077
Environment="HOME=${TARGET_HOME}"
Environment="OMP_HOME=${TARGET_HOME}/.omp"
Environment="PI_HOME=${TARGET_HOME}/.pi"
Environment="OMP_BACKUP_STATE=${TARGET_HOME}/.local/state/omp-backup"
Environment="RESTIC_REPOSITORY=${MOUNTED_DIR}/.omp-vm-restic"
Environment="RESTIC_PASSWORD_FILE=${MOUNTED_DIR}/.omp-vm-restic.key"
ExecStart="${TARGET_HOME}/.local/bin/omp-backup"
Nice=10
IOSchedulingClass=idle
TimeoutStartSec=infinity
OMP_SERVICE_EOF
    sudo tee /etc/systemd/system/omp-backup.timer >/dev/null << 'OMP_TIMER_EOF'
[Unit]
Description=Hourly VM-local Pi and OMP backup

[Timer]
OnBootSec=10min
OnUnitActiveSec=1h
Persistent=true
RandomizedDelaySec=5min

[Install]
WantedBy=timers.target
OMP_TIMER_EOF
    sudo systemctl daemon-reload
    sudo systemctl enable --now omp-backup.timer
fi

# Herdr (terminal workspace manager)
if ! command -v herdr >/dev/null 2>&1 && [ ! -f "$TARGET_HOME/.local/bin/herdr" ]; then
    if [ -n "$MOUNTED_DIR" ] && [ -f "$MOUNTED_DIR/bin/herdr.real" ]; then
        echo -e "${CYAN}Setting up Herdr from persistent storage...${NC}"
        cp "$MOUNTED_DIR/bin/herdr" "$TARGET_HOME/.local/bin/herdr"
        cp "$MOUNTED_DIR/bin/herdr.real" "$TARGET_HOME/.local/bin/herdr.real"
        chmod +x "$TARGET_HOME/.local/bin/herdr"*
    else
        echo -e "${CYAN}Installing Herdr via installer...${NC}"
        curl -fsSL https://herdr.dev/install.sh | env HOME="$TARGET_HOME" sh
    fi
fi

# Oh My Tmux (clone into persistent storage if missing)
if [ -n "$MOUNTED_DIR" ] && [ ! -d "$MOUNTED_DIR/.tmux" ]; then
    echo -e "${CYAN}Cloning Oh My Tmux into persistent storage...${NC}"
    git clone -q https://github.com/gpakosz/.tmux.git "$MOUNTED_DIR/.tmux"
fi

# Antigravity IDE Remote-SSH CLI wrapper (~/.local/bin/agy-ide).
# Exposes ~/.antigravity-ide-server/bin/<ver>/bin/remote-cli/agy-ide on PATH so
# `agy-ide <path>` works from any terminal (SSH, Ghostty, tmux, Herdr) by
# dynamically resolving the newest active Antigravity IDE IPC socket without
# colliding with VS Code or Cursor sockets.
cat << 'AGY_IDE_EOF' > "$TARGET_HOME/.local/bin/agy-ide"
#!/usr/bin/env bash
set -euo pipefail

SERVER_ROOT="${HOME}/.antigravity-ide-server/bin"

find_latest_cli() {
  local latest=""
  local latest_mtime=0
  local cli mtime
  for cli in "${SERVER_ROOT}"/*/bin/remote-cli/agy-ide; do
    [[ -x "$cli" ]] || continue
    mtime=$(stat -c %Y "$cli" 2>/dev/null || echo 0)
    if (( mtime >= latest_mtime )); then
      latest_mtime=$mtime
      latest=$cli
    fi
  done
  printf '%s' "$latest"
}

# Given a PID, print the matching remote-cli/agy-ide path if the PID belongs to
# ~/.antigravity-ide-server; otherwise return 1.
pid_to_agy_cli() {
  local pid="$1"
  local cmdline root cli
  [[ -r "/proc/${pid}/cmdline" ]] || return 1
  cmdline=$(tr '\0' '\n' < "/proc/${pid}/cmdline" 2>/dev/null || true)
  root=$(printf '%s\n' "$cmdline" | sed -n "s#^\(${SERVER_ROOT}/[^/]*\)/.*#\1#p" | head -n 1)
  [[ -n "$root" ]] || return 1
  cli="${root}/bin/remote-cli/agy-ide"
  if [[ -x "$cli" ]]; then
    printf '%s' "$cli"
    return 0
  fi
  return 1
}

best_sock=""
best_cli=""
best_mtime=-1
current_hook="${VSCODE_IPC_HOOK_CLI:-}"
current_hook_cli=""

while IFS= read -r line; do
  [[ "$line" == *"vscode-ipc-"*".sock"* ]] || continue
  sock=$(awk '{print $5}' <<< "$line")
  [[ -S "$sock" ]] || continue

  while IFS= read -r pid; do
    [[ -n "$pid" ]] || continue
    if cli=$(pid_to_agy_cli "$pid"); then
      if [[ -n "$current_hook" && "$sock" == "$current_hook" ]]; then
        current_hook_cli="$cli"
        break 2
      fi
      mtime=$(stat -c %Y "$sock" 2>/dev/null || echo 0)
      if (( mtime >= best_mtime )); then
        best_mtime=$mtime
        best_sock="$sock"
        best_cli="$cli"
      fi
      break
    fi
  done < <(grep -oE 'pid=[0-9]+' <<< "$line" | cut -d= -f2 || true)
done < <(ss -Hxlpn 2>/dev/null || true)

if [[ -n "$current_hook_cli" ]]; then
  exec "$current_hook_cli" "$@"
fi

if [[ -n "$best_sock" ]]; then
  export VSCODE_IPC_HOOK_CLI="$best_sock"
  cli="${best_cli:-$(find_latest_cli)}"
  exec "$cli" "$@"
fi

latest_cli=$(find_latest_cli)
if [[ -z "$latest_cli" ]]; then
  echo "agy-ide: Antigravity IDE remote server not found under ${SERVER_ROOT}." >&2
  echo "Connect to this VM via Antigravity IDE Remote-SSH first." >&2
else
  echo "agy-ide: no active Antigravity IDE Remote-SSH session found on this VM." >&2
  echo "Connect to this VM from Antigravity IDE first, then re-run 'agy-ide'." >&2
fi
exit 1
AGY_IDE_EOF
chmod +x "$TARGET_HOME/.local/bin/agy-ide"
echo -e "${GREEN}✓ Installed agy-ide Remote-SSH wrapper at ~/.local/bin/agy-ide${NC}"

# AppArmor user-namespace profiles for coding-agent sandboxes (Ubuntu 24.04+/26.04).
# Ubuntu sets kernel.apparmor_restrict_unprivileged_userns=1 by default, which blocks
# unprivileged user namespaces unless the binary has an AppArmor profile granting userns.
if command -v apparmor_parser >/dev/null 2>&1 && [ -d /etc/apparmor.d ]; then
    AA_ABI=""
    AA_EXEC_RULE=""
    if [ -f /etc/apparmor.d/abi/5.0 ]; then
        AA_ABI="abi/5.0"
        AA_EXEC_RULE="  @{exec_path} mr,"
    elif [ -f /etc/apparmor.d/abi/4.0 ]; then
        AA_ABI="abi/4.0"
    fi
    if [ -n "$AA_ABI" ]; then
        # Antigravity CLI (agy) & language_server create userns directly
        sudo tee /etc/apparmor.d/agy >/dev/null << AGY_AA_EOF
abi <${AA_ABI}>,
include <tunables/global>

profile agy ${TARGET_HOME}/{.local/bin/agy,.gemini/bin/agy,.antigravity-hub-server/bin/*/language_server} flags=(unconfined) {
  userns,
${AA_EXEC_RULE}
}
AGY_AA_EOF
        if sudo apparmor_parser -r /etc/apparmor.d/agy 2>/dev/null; then
            echo -e "${GREEN}✓ AppArmor userns profile loaded for agy${NC}"
        else
            echo -e "${YELLOW}Warning: could not load /etc/apparmor.d/agy (AppArmor may be inactive)${NC}"
        fi

        # Bubblewrap (Claude Code / Codex / pi-sandbox) if the distro didn't ship a profile
        if [ -x /usr/bin/bwrap ] && [ ! -f /etc/apparmor.d/bwrap-userns-restrict ] && [ ! -f /etc/apparmor.d/bwrap ]; then
            sudo tee /etc/apparmor.d/bwrap >/dev/null << BWRAP_AA_EOF
abi <${AA_ABI}>,
include <tunables/global>

profile bwrap /usr/bin/bwrap flags=(unconfined) {
  userns,
${AA_EXEC_RULE}
}
BWRAP_AA_EOF
            if sudo apparmor_parser -r /etc/apparmor.d/bwrap 2>/dev/null; then
                echo -e "${GREEN}✓ AppArmor userns profile loaded for bwrap${NC}"
            fi
        fi
    fi
fi

# ------------------------------------------------------------------------------
# 4. Ghostty Terminfo (Eliminate "unknown terminal type" error)
# ------------------------------------------------------------------------------
echo -e "\n${YELLOW}[4/7] Verifying Ghostty terminfo definitions...${NC}"
if ! infocmp xterm-ghostty >/dev/null 2>&1; then
    if command -v infocmp >/dev/null 2>&1 && command -v tic >/dev/null 2>&1; then
        # A full xterm-256color entry under the Ghostty name. The three-line
        # `use=` stub does not compile into a usable description on its own.
        infocmp -x xterm-256color | sed 's/^xterm-256color|xterm with 256 colors,/xterm-ghostty|ghostty terminal,/' \
            | sudo tic -x -o /usr/share/terminfo - >/dev/null 2>&1 || true
    fi
fi
echo -e "${GREEN}✓ Terminfo database configured${NC}"

# ------------------------------------------------------------------------------
# 5. Starship Prompt Configuration
# ------------------------------------------------------------------------------
echo -e "\n${YELLOW}[5/7] Configuring Starship prompt theme...${NC}"
cat << 'STARSHIP_EOF' > "$TARGET_HOME/.config/starship.toml"
add_newline = false

format = """
$username\
$hostname\
$directory\
$git_branch\
$git_status\
$python\
$nodejs\
$rust\
$docker_context\
$cmd_duration\
$line_break\
$character"""

[username]
show_always = false
style_user = "bold cyan"
format = "[$user]($style)@"

[hostname]
ssh_only = true
style = "bold green"
format = "[$hostname]($style) in "

[directory]
truncation_length = 3
truncation_symbol = "…/"
style = "bold blue"
read_only = " 🔒"

[git_branch]
symbol = " "
style = "bold purple"
format = "on [$symbol$branch]($style) "

[git_status]
# Disabled by default: on network/shared filesystems (WekaFS/virtiofs), git status takes >1s on large repos, causing Starship command_timeout warnings and terminal lag
disabled = true
style = "bold red"
format = "([$all_status$ahead_behind]($style) )"

[python]
symbol = "🐍 "
style = "bold yellow"
format = "via [$symbol($version )(\\($virtualenv\\) )]($style)"

[nodejs]
symbol = "⬢ "
style = "bold green"
format = "via [$symbol($version )]($style)"

[rust]
symbol = "🦀 "
style = "bold red"
format = "via [$symbol($version )]($style)"

[docker_context]
symbol = " "
style = "bold blue"
format = "via [$symbol$context]($style) "

[cmd_duration]
min_time = 2_000
style = "bold yellow"
format = "took [$duration]($style) "

[character]
success_symbol = "[➜](bold green)"
error_symbol = "[✗](bold red)"
STARSHIP_EOF
echo -e "${GREEN}✓ ~/.config/starship.toml created${NC}"

# ------------------------------------------------------------------------------
# Neovim & In-Buffer Markdown Live-Preview Setup
# ------------------------------------------------------------------------------
echo -e "\n${YELLOW}Configuring Neovim with in-buffer Markdown rendering and auto-reload...${NC}"
NVIM_PACK_DIR="$TARGET_HOME/.local/share/nvim/site/pack/plugins/start"
mkdir -p "$NVIM_PACK_DIR" "$TARGET_HOME/.config/nvim"

if [ ! -d "$NVIM_PACK_DIR/render-markdown.nvim" ]; then
    git clone -q --depth 1 https://github.com/MeanderingProgrammer/render-markdown.nvim "$NVIM_PACK_DIR/render-markdown.nvim" 2>/dev/null || true
fi
if [ ! -d "$NVIM_PACK_DIR/mini.nvim" ]; then
    git clone -q --depth 1 https://github.com/echasnovski/mini.nvim "$NVIM_PACK_DIR/mini.nvim" 2>/dev/null || true
fi

if [ ! -f "$TARGET_HOME/.config/nvim/init.lua" ]; then
cat << 'NVIM_EOF' > "$TARGET_HOME/.config/nvim/init.lua"
-- ~/.config/nvim/init.lua

-- 1. General editor & reading settings
vim.opt.number = true
vim.opt.relativenumber = false
vim.opt.termguicolors = true
vim.opt.signcolumn = "yes"
vim.opt.updatetime = 300
vim.opt.timeoutlen = 500

-- Comfortable prose & markdown wrapping
vim.opt.wrap = true
vim.opt.linebreak = true
vim.opt.breakindent = true

-- Conceal syntax markup for rendered view
vim.opt.conceallevel = 2
vim.opt.concealcursor = "nc"

-- 2. Plugins
pcall(function()
  require("mini.icons").setup()
end)

pcall(function()
  require("render-markdown").setup({
    heading = { enabled = true, sign = true },
    bullet = { enabled = true, icons = { "●", "○", "◆", "◇" } },
    table = { enabled = true, style = "full", cell = "padded" },
    code = { enabled = true, sign = false, style = "full", width = "full" },
  })
end)

-- 3. Live Auto-Refresh (reloads buffer immediately on disk edits)
vim.opt.autoread = true

local autoread_group = vim.api.nvim_create_augroup("AutoReload", { clear = true })
vim.api.nvim_create_autocmd({ "FocusGained", "BufEnter", "CursorHold", "CursorHoldI" }, {
  group = autoread_group,
  pattern = "*",
  callback = function()
    if vim.fn.mode() ~= "c" then
      vim.cmd("silent! checktime")
    end
  end,
})

local timer = vim.uv.new_timer()
if timer then
  timer:start(1000, 1000, vim.schedule_wrap(function()
    if vim.fn.mode() ~= "c" then
      vim.cmd("silent! checktime")
    end
  end))
end

-- 4. Helpful Keymaps & Commands
vim.keymap.set("n", "<leader>m", "<cmd>RenderMarkdown toggle<cr>", { desc = "Toggle Markdown Render" })
vim.api.nvim_create_user_command("Glow", function()
  vim.cmd("botright split | terminal glow " .. vim.fn.fnameescape(vim.fn.expand("%")))
end, { desc = "View current file in glow" })
NVIM_EOF
fi

if [ -n "$MOUNTED_DIR" ] && [ -d "$MOUNTED_DIR" ]; then
    mkdir -p "$MOUNTED_DIR/.config/nvim"
    if [ ! -f "$MOUNTED_DIR/.config/nvim/init.lua" ] && [ -f "$TARGET_HOME/.config/nvim/init.lua" ]; then
        cp "$TARGET_HOME/.config/nvim/init.lua" "$MOUNTED_DIR/.config/nvim/init.lua"
    fi
fi

# ------------------------------------------------------------------------------
# 6. Configure Shell Profiles (~/.bashrc & ~/.zshrc)
# ------------------------------------------------------------------------------
echo -e "\n${YELLOW}[6/7] Configuring shell profiles (~/.bashrc & ~/.zshrc)...${NC}"

# Configure ~/.inputrc for readline Shift+Enter multiline support
cat << 'INPUTRC_EOF' > "$TARGET_HOME/.inputrc"
\$include /etc/inputrc

# Shift+Enter inserts a literal newline in readline (bash, python REPL, etc.)
"\\e[13;2u": "\\C-v\\C-j"
INPUTRC_EOF

configure_profile() {
    local rc_file="$1"
    local shell_name="$2"

    if [ -f "$rc_file" ] && ! grep -q "UCloud VM bootstrap" "$rc_file" 2>/dev/null; then
        cp -a "$rc_file" "${rc_file}.pre-bootstrap"
    fi

    cat << RC_EOF > "$rc_file"
# UCloud VM bootstrap — regenerated by scripts/setup/bootstrap_vm.sh
# Executed by ${shell_name} for interactive shells.
case \$- in
    *i*) ;;
      *) return;;
esac

HISTCONTROL=ignoreboth
shopt -s histappend 2>/dev/null || true
HISTSIZE=5000
HISTFILESIZE=10000

# Local high-speed paths (ahead of any network mounts)
export PATH="\$HOME/.bun/bin:\$HOME/.grok/bin:\$HOME/.local/bin:/usr/local/bin:\$PATH"
# Keep Ghostty's identity only when the client actually is Ghostty.
if [ "\$TERM" = "xterm-ghostty" ]; then
    export TERM_PROGRAM="\${TERM_PROGRAM:-ghostty}"
fi

# --- Shared Credentials from Persistent Storage (Option B Clean Separation) ---
if [ -n "${MOUNTED_DIR}" ]; then
    [ -f "${MOUNTED_DIR}/.gitconfig" ] && export GIT_CONFIG_GLOBAL="${MOUNTED_DIR}/.gitconfig"
    [ -f "${MOUNTED_DIR}/.ssh/id_ed25519" ] && export GIT_SSH_COMMAND="ssh -i ${MOUNTED_DIR}/.ssh/id_ed25519 -o IdentitiesOnly=yes 2>/dev/null"

    # Symlink persistent credential directories. OMP is intentionally excluded:
    # its SQLite databases and plugin state require the VM's local ext4 disk.
    mkdir -p "\$HOME/.config"
    [ -d "${MOUNTED_DIR}/.config/gh" ] && [ ! -L "\$HOME/.config/gh" ] && ln -sf "${MOUNTED_DIR}/.config/gh" "\$HOME/.config/gh"
    [ -d "${MOUNTED_DIR}/.claude" ] && [ ! -L "\$HOME/.claude" ] && ln -sf "${MOUNTED_DIR}/.claude" "\$HOME/.claude"
    [ -f "${MOUNTED_DIR}/.claude.json" ] && [ ! -L "\$HOME/.claude.json" ] && ln -sf "${MOUNTED_DIR}/.claude.json" "\$HOME/.claude.json"

    # Pi and OMP state live on this VM's ext4 home (~/.pi and ~/.omp).
    # Do not export PI_CODING_AGENT_DIR here: OMP reads the same variable and
    # would open Pi's databases. The functions below set it per command.
    # Do not source ${MOUNTED_DIR}/env.sh on this VM; that file is the HPC
    # container profile and points both tools back at virtiofs.

    # Tmux / Oh My Tmux: persist config from mounted drive
    if [ -d "${MOUNTED_DIR}/.tmux" ]; then
        mkdir -p "\$HOME/.config/tmux" "${MOUNTED_DIR}/.config/tmux"
        ln -snf "${MOUNTED_DIR}/.tmux/.tmux.conf" "\$HOME/.tmux.conf"
        ln -snf "${MOUNTED_DIR}/.tmux.conf.local" "\$HOME/.tmux.conf.local"
        ln -snf "${MOUNTED_DIR}/.tmux/.tmux.conf" "\$HOME/.config/tmux/tmux.conf"
        ln -snf "${MOUNTED_DIR}/.tmux.conf.local" "\$HOME/.config/tmux/tmux.conf.local"
    fi

    # Neovim: persist configuration from mounted drive
    if [ -d "${MOUNTED_DIR}/.config/nvim" ]; then
        mkdir -p "\$HOME/.config"
        [ ! -L "\$HOME/.config/nvim" ] && [ ! -d "\$HOME/.config/nvim" ] && ln -sf "${MOUNTED_DIR}/.config/nvim" "\$HOME/.config/nvim"
    fi
fi

# Pi and OMP. \`command\` skips these functions and runs the binaries in
# ~/.local/bin. \`omp update\` may replace the OMP ELF; it cannot replace this function.
pi() {
    PI_CODING_AGENT_DIR="\$HOME/.pi/agent" \\
    PI_CODING_AGENT_SESSION_DIR="\$HOME/.pi/agent/sessions" \\
    command pi "\$@"
}

omp() {
    (
        unset PI_CODING_AGENT_DIR PI_CODING_AGENT_SESSION_DIR
        export XDG_STATE_HOME="\$HOME/.local/state"
        export CONTEXT_MODE_DATA_DIR="\$HOME/.omp"
        export OMP_AUTH_BROKER_ACCOUNT_POOL_FILE="\$HOME/.omp/account-pool.json"
        if [ -z "\${OPENROUTER_API_KEY:-}" ] && [ -r "\$HOME/.omp/openrouter.key" ]; then
            OPENROUTER_API_KEY="\$(cat "\$HOME/.omp/openrouter.key")"
            export OPENROUTER_API_KEY
        fi
        command omp "\$@"
    )
}

# Modern Color CLI Aliases
alias ls="eza --icons --group-directories-first"
alias ll="eza -lh --icons --group-directories-first --git"
alias la="eza -lha --icons --group-directories-first --git"
alias tree="eza --tree --icons"
if command -v batcat >/dev/null 2>&1; then
    alias cat="batcat --paging=never"
elif command -v bat >/dev/null 2>&1; then
    alias cat="bat --paging=never"
fi

# Fast system info on a real terminal, not inside Cursor or VS Code.
if [ -t 1 ] && [ -z "\${CURSOR_AGENT:-}" ] && [ "\${TERM_PROGRAM:-}" != "vscode" ]; then
    command -v fastfetch >/dev/null 2>&1 && fastfetch
fi

# Starship Prompt initialization
eval "\$(starship init ${shell_name})"
RC_EOF

    if [ "$shell_name" = "bash" ]; then
        cat << 'BASH_EOF' >> "$rc_file"

# Grok Build CLI completions
[[ -r "$HOME/.grok/completions/bash/grok.bash" ]] && source "$HOME/.grok/completions/bash/grok.bash"
[[ -r "$HOME/.grok/completions/bash/gork.bash" ]] && source "$HOME/.grok/completions/bash/gork.bash"
BASH_EOF
    fi

    if [ "$shell_name" = "zsh" ]; then
        cat << 'ZSH_EOF' >> "$rc_file"

# Grok Build CLI completions
if [ -d "$HOME/.grok/completions/zsh" ]; then
    fpath=("$HOME/.grok/completions/zsh" $fpath)
    autoload -Uz compinit && compinit -C
    if [[ -s "$HOME/.grok/completions/zsh/_gork" ]] && (( ${+functions[compdef]} )); then
        autoload -Uz _gork && compdef _gork gork
    fi
fi

# Shift+Enter inserts a newline without submitting in zsh
bindkey '^[[13;2u' self-insert-unmeta 2>/dev/null || true
ZSH_EOF
    fi
    echo -e "${GREEN}✓ $rc_file configured${NC}"
}

configure_profile "$TARGET_HOME/.bashrc" "bash"
configure_profile "$TARGET_HOME/.zshrc" "zsh"

# Fix ownership of target home files if run with sudo
if [ "$(id -u)" -eq 0 ] && [ "$TARGET_USER" != "root" ]; then
    chown -R "$TARGET_USER:$(id -gn "$TARGET_USER")" \
        "$TARGET_HOME/.local" \
        "$TARGET_HOME/.config" \
        "$TARGET_HOME/.omp" \
        "$TARGET_HOME/.pi" \
        "$TARGET_HOME/.bun" \
        "$TARGET_HOME/.grok" \
        "$TARGET_HOME/.bashrc" \
        "$TARGET_HOME/.zshrc" \
        "$TARGET_HOME/.inputrc" 2>/dev/null || true
fi

# ------------------------------------------------------------------------------
# 7. Verification Summary
# ------------------------------------------------------------------------------
echo -e "\n${YELLOW}[7/7] Verifying installed stack...${NC}"
echo -e "  • ${CYAN}OS${NC}:       $(cat /etc/os-release | grep PRETTY_NAME | cut -d= -f2 | tr -d '\"')"
echo -e "  • ${CYAN}Kernel${NC}:   $(uname -r)"
echo -e "  • ${CYAN}Node.js${NC}:  $(node -v 2>/dev/null || echo 'N/A')"
echo -e "  • ${CYAN}npm${NC}:      $(npm -v 2>/dev/null || echo 'N/A')"
echo -e "  • ${CYAN}uv${NC}:       $(uv --version 2>/dev/null || "$TARGET_HOME/.local/bin/uv" --version 2>/dev/null || echo 'N/A')"
echo -e "  • ${CYAN}Docker${NC}:   $(docker --version 2>/dev/null || echo 'N/A')"
echo -e "  • ${CYAN}Claude${NC}:   $(claude --version 2>/dev/null || "$TARGET_HOME/.local/bin/claude" --version 2>/dev/null || echo 'N/A')"
echo -e "  • ${CYAN}Grok${NC}:     $(grok --version 2>/dev/null || "$TARGET_HOME/.grok/bin/grok" --version 2>/dev/null || "$TARGET_HOME/.local/bin/grok" --version 2>/dev/null || echo 'N/A')"
echo -e "  • ${CYAN}OMP${NC}:      $(omp --version 2>/dev/null || "$TARGET_HOME/.local/bin/omp" --version 2>/dev/null || echo 'N/A')"
echo -e "  • ${CYAN}Herdr${NC}:     $(herdr --version 2>/dev/null || "$TARGET_HOME/.local/bin/herdr" --version 2>/dev/null || echo 'N/A')"
echo -e "  • ${CYAN}agy-ide${NC}:  $([ -x "$TARGET_HOME/.local/bin/agy-ide" ] && echo "$TARGET_HOME/.local/bin/agy-ide (Remote-SSH wrapper)" || echo 'N/A')"
echo -e "  • ${CYAN}Starship${NC}: $(starship --version | head -n 1 2>/dev/null || echo 'N/A')"
echo -e "  • ${CYAN}Neovim${NC}:    $(nvim --version | head -n 1 2>/dev/null || echo 'N/A')"

echo -e "\n${GREEN}======================================================${NC}"
echo -e "${GREEN}      Bootstrap Complete! Workstation is Ready.       ${NC}"
echo -e "${GREEN}======================================================${NC}"
echo -e "Run: ${CYAN}source ~/.bashrc${NC} (or reconnect) to activate your new shell."

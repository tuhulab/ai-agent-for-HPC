# UCloud HPC & AI Agent Cheatsheet

## 1. VM Launch & Sizing

### Launching via `ucloud-monitor` / Portal
* **8 vCPUs (21 GB RAM)**: Daily coding, agent orchestration (`omp`, `claude`, `pi`), general data tasks. (8 core-hrs/hr)
* **32 vCPUs (84 GB RAM)**: Heavy single-cell pipelines (Scanpy, Seurat v5, CellChat, Harmony). (32 core-hrs/hr)
* **Folder Mount**: Always attach your persistent drive (e.g. `/work/<FOLDER>`) and any project data drives.

### Cost Rule
* **Stepping away**: Click **Power off** (Pause). Billing stops immediately; root disk, Docker, and packages stay intact.
* **Resume**: Resume in seconds. Note the newly assigned dynamic SSH port.

---

## 2. Connect from Mac (Ghostty)

### One-Command Connect
```bash
# Connects directly or via ProxyJump when --proxyjump / UCLOUD_PROXYJUMP is configured
connect_ucloud <PORT>

# Explicit target (if managing multiple jobs)
connect_ucloud vm <PORT>
```

### One-Click Ghostty Launch
```bash
ghostty -e "connect_ucloud <PORT>"
# Or once configured:
ssh ucloud-vm
```

### Built-in Tunnels
* **JupyterLab / Web UI**: `http://localhost:8888` (forwarded by default)
* **Remote Desktop (XRDP)**: `ssh -p <PORT> -L 3389:localhost:3389 ucloud@ssh.cloud.sdu.dk` (add `-J <JUMP_USER>@<JUMP_HOST>` if behind a firewall)

---

## 3. Herdr Shortcuts (Prefix: `Ctrl+B`)

> Press `Ctrl+B`, release, then press the action key.

### Panes & Splits
| Shortcut | Action |
| :--- | :--- |
| `Ctrl+B` then `v` | **Vertical split** (side-by-side) |
| `Ctrl+B` then `-` | **Horizontal split** (top/bottom) |
| `Ctrl+B` then `x` | **Close active pane** |
| `Ctrl+B` then `z` | **Zoom / Fullscreen toggle** |
| `Ctrl+B` then `r` | **Resize mode** (arrow keys to adjust, `Enter` to exit) |
| `Ctrl+B` then `h` / `j` / `k` / `l` | **Focus pane** Left / Down / Up / Right |
| `Ctrl+B` then `Tab` | **Cycle next pane** (`Shift+Tab` for previous) |
| `Ctrl+B` then `Shift+P` | **Rename pane** |
| `Ctrl+B` then `e` | **Inspect / search scrollback buffer** |

### Workspaces & Git Worktrees
| Shortcut | Action |
| :--- | :--- |
| `Ctrl+B` then `Shift+N` | **New workspace** |
| `Ctrl+B` then `w` | **Workspace picker** (fuzzy search) |
| `Ctrl+B` then `g` | **Goto workspace** |
| `Ctrl+B` then `Shift+G` | **New Git worktree workspace** |
| `Ctrl+B` then `Shift+W` | **Rename workspace** |
| `Ctrl+B` then `Shift+D` | **Close workspace** |

### Tabs
| Shortcut | Action |
| :--- | :--- |
| `Ctrl+B` then `c` | **New tab** |
| `Ctrl+B` then `1` .. `9` | **Switch directly to tab 1-9** |
| `Ctrl+B` then `n` / `p` | **Next / Previous tab** |
| `Ctrl+B` then `Shift+T` | **Rename tab** |
| `Ctrl+B` then `Shift+X` | **Close tab** |

### Session & Sidebar
| Shortcut | Action |
| :--- | :--- |
| `Ctrl+B` then `b` | **Toggle sidebar** (agent statuses & workspace tree) |
| `Ctrl+B` then `q` | **Detach session** (processes keep running in background) |
| `Ctrl+B` then `?` | **In-app keybinding overlay** |
| `Ctrl+B` then `Shift+R` | **Reload config** (`~/.config/herdr/config.toml`) |

### Herdr CLI Commands
```bash
herdr                      # Attach or launch default session
herdr --session <name>     # Attach or create named session
herdr status               # Check server/client status
herdr server stop          # Graceful shutdown of daemon
```

---

## 4. AI Coding Agents

```bash
omp                        # Oh My Pi autonomous coding agent
claude                     # Claude Code CLI (persistent login & settings)
pi                         # Pi coding agent

# Bootstrap fresh VM in <2 minutes (if needed)
bash scripts/setup/bootstrap_vm.sh
```

---

## 5. Conda & Scientific Environments

```bash
# Python single-cell stack (Scanpy, LIANA, CellChat, PyDESeq2, scrublet)
conda activate scverse

# R 4.4 single-cell stack (Seurat v5, CellChat v2.2, ComplexHeatmap)
conda activate r_env

# Quarto reporting / Beamer slides
quarto render slides.qmd --to beamer
```

---

## 6. Data Transfer & Backup Workflows

```bash
# Transfer dataset to UCloud with MD5 verification
bash scripts/transfer/transfer_to_ucloud.sh <SRC_DIR> <DEST_DIR> <UCLOUD_PORT> ssh.cloud.sdu.dk

# Download from Filemail (resumable)
python3 scripts/transfer/download_from_filemail.py "<URL>" --dir "/work/<FOLDER>/incoming"

# Run incremental Restic snapshot backup
bash scripts/backup/restic_wrapper.sh backup -r /work/<BACKUP_DRIVE>/repo -s /work/<PROJECT_DRIVE> -p /work/<BACKUP_DRIVE>/restic_pw.txt
```

---

## 7. CLI Utilities & Viewing Cheatsheet

### Live-Rendered Markdown Viewing (Auto-Reloads on Edits)
```bash
# Read-only viewer in Neovim (renders Markdown headings, tables, bullets, and auto-refreshes on agent edits):
nvim -R docs/cheatsheet.md
nvim -R paper/preprint.md

# Inside Neovim:
#   \m     Toggle between rendered Markdown and raw Markdown
#   :Glow  Open split terminal running glow pager
```

### Fast Terminal Inspection
```bash
glow docs/cheatsheet.md                # Terminal rendered Markdown (with pager)
bat docs/cheatsheet.md                 # Syntax-highlighted cat with Git changes

# Shell aliases
ll                                     # eza with file sizes, git flags, and icons
tree                                   # directory tree view
fastfetch                              # quick system resource overview
```

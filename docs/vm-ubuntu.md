# UCloud Virtual Machine (`vm-ubuntu`)
## AI Agent & Developer Architecture Reference

**Platform**: SDU eScience Center UCloud  
**Document Version**: 1.0  
**Last Updated**: September 2026  
**Author**: [Tu Hu](https://github.com/tuhulab)

---

> **⚠️ Disclaimer**
>
> This document is provided solely in a personal capacity for researchers, engineers, and autonomous AI agents working in UCloud HPC environments. The content is provided "AS IS" without warranties or guarantees.

---

## Table of Contents

1. [Executive Summary](#executive-summary)
2. [Architecture Comparison: VM vs Container](#architecture-comparison-vm-vs-container)
3. [System & Hardware Specifications](#system--hardware-specifications)
4. [Storage Topology & Persistence](#storage-topology--persistence)
5. [Network & SSH Access](#network--ssh-access)
6. [Agent & Developer Environment Setup](#agent--developer-environment-setup)
7. [Scientific & Single-Cell Transcriptomics Stack](#scientific--single-cell-transcriptomics-stack)
8. [Lifecycle & Credit Management](#lifecycle--credit-management)
9. [Common Pitfalls & Solutions](#common-pitfalls--solutions)
10. [Remote Desktop Access (GUI)](#remote-desktop-access-gui)
11. [Quick Reference Cheatsheet](#quick-reference-cheatsheet)

---

## Executive Summary

`vm-ubuntu` on UCloud is a **true KVM hardware virtual machine** running on dedicated hypervisors, fundamentally different from standard UCloud containerized applications (such as `terminal-ubuntu` or `coder` which run in Kubernetes pods).

### Key Characteristics:
- **Virtualization**: Hardware KVM (`systemd-detect-virt` $\rightarrow$ `kvm`), dedicated guest kernel.
- **Init System**: Native **systemd** running as PID 1 (`systemctl` and daemon services work normally).
- **Docker Support**: **Full Docker and container daemon support** (`docker.io`, `docker-compose`).
- **Storage**: Dedicated **200 GB native ext4 virtual block disk** for the root OS (`/dev/vda1`), combined with high-speed **`virtiofs` mounts** for UCloud project drives (`/work/<FOLDER>`).
- **User Privileges**: Full **passwordless `sudo`** for the default `ucloud` user.
- **Credit Suspension**: Supports **"Power off" (Pause)**—compute core-hour billing halts immediately while the entire OS, installed packages, and Docker state remain 100% preserved.

---

## Architecture Comparison: VM vs Container

| Feature | Container (`terminal-ubuntu`) | Virtual Machine (`vm-ubuntu`) |
| :--- | :--- | :--- |
| **Virtualization Layer** | Kubernetes Pod (OCI container) | KVM Hypervisor (Full VM) |
| **Guest Kernel** | Shared host Linux kernel | Independent dedicated Linux kernel |
| **Init System (PID 1)** | `/bin/bash` (no systemd) | `systemd` (services, timers, daemons work) |
| **Docker / Containers** | ❌ Blocked (no docker daemon) | ✅ **Full Docker & Podman engine support** |
| **Root Disk (`/`)** | Ephemeral overlayfs (wiped on exit) | **Persistent 200 GB ext4 block storage** |
| **Pause / Resume** | ❌ No pause (Stop terminates container) | ✅ **"Power off" suspends compute billing** |
| **Scientific Modules** | Pre-loaded Lmod + EasyBuild (4,000+ pkgs)| Vanilla Linux (install via apt/pip/cargo) |
| **Multi-Node Cluster** | Supported (multi-node Slurm) | Single VM instance only |
| **I/O Characteristics** | Network filesystem (WekaFS) | Local virtual block I/O (low latency) |

---

## System & Hardware Specifications

Observed production hardware profile on UCloud:

### 1. Compute & Kernel
* **Processor**: AMD EPYC-Genoa Processor (x86_64).
* **vCPUs**: 4 to 8+ dedicated virtual cores (single socket, 1 NUMA node).
* **RAM**: 21 GiB physical RAM allocated.
* **Operating System**: Ubuntu 26.04 LTS.
* **Kernel**: `Linux 7.0.0-30-generic #30-Ubuntu SMP PREEMPT_DYNAMIC`.

### 2. User & Sudo
* **Default User**: `ucloud` (UID `11042`, GID `11042`).
* **Sudoers**: Unrestricted passwordless sudo (`sudo -n true` succeeds).
* **Pre-installed System Binaries**: Python 3.14+, Git 2.53+, Tmux 3.6+.

---

## Storage Topology & Persistence

The VM utilizes a dual-tier storage model combining high-speed local virtual block storage with petabyte-scale shared storage:

```
/ (Root OS: /dev/vda1)                Native ext4 virtual block disk (200 GB) — PERSISTENT across Pauses
  ├── /home/ucloud                    User home directory — PERSISTENT across Pauses
  ├── /var/lib/docker                 Docker containers and images — PERSISTENT across Pauses
  └── /tmp                            RAM/Local scratch disk (tmpfs) — Ephemeral
/work/                                Virtiofs mount root
  └── /work/<MOUNTED_FOLDER>/         Permanent WekaFS project volume (virtiofs, 5.4 PB) — PERSISTENT PERMANENTLY
```

### Storage Persistence Rules:
1. **The Root Virtual Disk (`/dev/vda1`, 200 GB)**:
   * Retains all packages installed via `apt`, Python packages in `~/.local`, Docker images, system configurations, and files in `/home/ucloud`.
   * **Survives VM Power off (Pause)** and reboots.
   * **Destroyed only if the job is explicitly deleted** ("Stop and delete").
2. **The Attached Project Drive (`/work/<MOUNTED_FOLDER>`)**:
   * Mounted using **`virtiofs`**, providing direct memory-mapped host-to-guest file sharing.
   * **Permanent storage** that lives independently of the VM lifecycle.
   * **Golden Rule**: Always keep your Git repositories, large datasets, and secret `.env` files inside `/work/<MOUNTED_FOLDER>` so they are completely immune to VM recreation or deletion.

---

## Network & SSH Access

### Why VM SSH Differs from Container Apps
On container applications (`terminal-ubuntu`), UCloud injects a container SSH proxy daemon exposed as an "SSH access: Enabled/Disabled" toggle at submission. 

In `vm-ubuntu`, the guest is an independent KVM instance. External connectivity is managed as a modular resource through the **Access Panel**.

### Enabling External SSH on `vm-ubuntu`:
1. **Pre-requisite**: Ensure your public key is added under **Resources** $\rightarrow$ **SSH keys** (`https://cloud.sdu.dk/app/ssh-keys`) in the UCloud portal.
2. **Attach Key in Job View**:
   * Open your running VM's **Job Progress View** (`/app/jobs/properties/<job-id>`).
   * In the **Access Panel** on the right side, click the **`+`** icon next to **SSH access**.
   * Select your imported SSH key and confirm.
   * Click the orange **Restart** button in the Access Panel to apply the network injection to the VM.
3. **Retrieve Endpoint**: The panel displays the exact SSH command and assigned high port (e.g. `ssh ucloud@ssh.cloud.sdu.dk -p 2479`).

### Connecting via SSH

#### 1. Unrestricted Network (Direct Connection)
```bash
ssh -o StrictHostKeyChecking=no -p <PORT> ucloud@ssh.cloud.sdu.dk
```

#### 2. Firewalled / Corporate Network (via SSH ProxyJump)
On restricted networks where outbound high ports (e.g., port 2479) are blocked by firewalls, connect via `ProxyJump` through an accessible bastion/jump host:
```bash
ssh -o StrictHostKeyChecking=no -J <JUMP_USER>@<JUMP_HOST> -p <PORT> ucloud@ssh.cloud.sdu.dk
```

### In-Browser Fallbacks
If external SSH is unavailable, access the VM via the UCloud web interface:
* **Open terminal**: In-browser web tty directly into the VM.
* **Server console**: VNC/serial console. Requires setting a password first in the web terminal:
  ```bash
  sudo passwd ucloud
  ```

### Advanced Networking: Public IPs, Public Links & Private Networks

UCloud provides three networking resources that can be attached to `vm-ubuntu` (configured via **Resources** in the left navigation menu or the VM's **Access Panel**):

#### 1. Public IP (Static Ingress — Eliminates the Changing Port)
* **Mechanism**: Binds a dedicated, static public IP address to your VM with user-defined ingress ports (e.g. TCP 22 for SSH, 80/443 for web).
* **Solves the rotating port problem**: Instead of connecting to `ssh.cloud.sdu.dk -p <DYNAMIC_PORT>`, you connect directly to your static IP on standard port 22:
  ```bash
  ssh -o StrictHostKeyChecking=no ucloud@<YOUR_STATIC_PUBLIC_IP>
  ```
* **Setup**: Go to **Resources** $\rightarrow$ **IP addresses** $\rightarrow$ **Create public IP** (specify allowed ports: 22, 80, 443, etc.), then attach it to your VM in the **Access Panel** and restart.
* **Allocation Requirement**: Public IPv4 addresses are a metered product requiring an explicit project grant. If your project lacks a `public-ip` allocation, the portal returns *"Failed to activate public IP. You do not have any valid allocations for 'public-ip'"*.
* **Zero-Allocation Workaround (SSH Port Forwarding)**: Standard SSH gateway access (`ssh.cloud.sdu.dk -p <PORT>`) requires **no public IP allocation** and incurs zero extra cost. For web dashboards (e.g. Streamlit or FastAPI), forward the port locally through SSH:
  ```bash
  ssh -p <PORT> -L 8000:localhost:8000 ucloud@ssh.cloud.sdu.dk
  # Or behind a firewall via a jump host:
  ssh -J <JUMP_USER>@<JUMP_HOST> -p <PORT> -L 8000:localhost:8000 ucloud@ssh.cloud.sdu.dk
  ```
  Then open `http://localhost:8000` directly in your local workstation browser.
#### 2. Public Links (Automatic HTTPS for Agent Web UIs)
* **Mechanism**: Maps a secure SSL/TLS subdomain (`https://app-<name>.cloud.sdu.dk`) directly to any listening TCP port inside your VM (e.g. port 8000, 8080, 8501).
* **Agentic Use Cases**:
  * **Web Dashboards**: Accessing Streamlit, Gradio, OpenHands, Flowise, or Chainlit UIs directly from your browser.
  * **API & Webhooks**: Exposing LiteLLM proxies, FastAPI servers, or agent webhook endpoints with trusted HTTPS certificates.
* **Setup**: Go to **Resources** $\rightarrow$ **Public links** $\rightarrow$ **Create public link** (specify the port your service listens on, e.g. 8501).

#### 3. Connected Networks (Private Subnets for Multi-Job Architectures)
* **Mechanism**: Attaches the VM to an isolated internal virtual network (VPC/subnet) shared with other concurrent UCloud jobs.
* **Architectural Power Pattern (CPU Agent + GPU Server)**:
  * Run your agentic orchestrator on an inexpensive CPU VM (`vm-ubuntu`, 4–8 vCPUs).
  * Run heavy model serving on a separate GPU job (e.g. `triton` with vLLM on a B200 GPU or a persistent `postgresql`/`minio` job).
  * Connect both jobs to the same **Private Network**.
  * Your agent queries the GPU model server or database over fast, unmetered internal network traffic (`http://model-server:8000/v1`) without routing over the public internet.

---

## Agent & Developer Environment Setup

Because `vm-ubuntu` provides full root privileges, you can configure a persistent, production-grade developer and agent environment in minutes.

### 1. Automated One-Liner Bootstrap (`bootstrap_vm.sh`)
A complete, idempotent bootstrap script is provided in this repository at [`scripts/setup/bootstrap_vm.sh`](../scripts/setup/bootstrap_vm.sh). You can optionally place a copy or symlink on your persistent drive (e.g. `/work/<FOLDER>/bootstrap_vm.sh`).

Whenever you or a colleague launch a fresh `vm-ubuntu` instance with your project drive attached, run this single command:

```bash
bash scripts/setup/bootstrap_vm.sh
```
*(Or `bash /work/<FOLDER>/bootstrap_vm.sh` if placed on your persistent drive).*

#### What the Bootstrap Script Does (in <2 minutes):
1. **Discovers `/work/*`**: Dynamically detects your attached permanent storage folder.
2. **Installs System Stack**: `docker.io`, `docker-compose-v2`, `nodejs`, `neovim`, `gh` (GitHub CLI), `git`, `tmux`, `curl`, `jq`, `glow`, `restic`, `rsync`, `build-essential`, `bubblewrap`, `socat`. Node.js 22 and its matching npm are downloaded as one archive and extracted into `~/.local` (Ubuntu's separate `npm` package is npm 9 and is not installed). Copying the unpacked tree from `/work` stalls on virtiofs.
3. **Configures Docker**: Adds `ucloud` to the `docker` group for rootless docker execution.
4. **Installs Python Runtimes**: Installs Astral `uv` for fast virtualenv creation.
5. **Installs Native Agent CLIs, `agy-ide` Wrapper & Sandbox Profiles**: Installs `claude`, `grok` (Grok Build), `omp` (Oh My Pi), and `pi` on the local ext4 SSD in one pass, installs the `~/.local/bin/agy-ide` Remote-SSH CLI wrapper (so `agy-ide <path>` opens files/folders in an active Antigravity IDE Remote-SSH window from any terminal), and loads targeted AppArmor `userns` profiles (`/etc/apparmor.d/agy`, plus `/etc/apparmor.d/bwrap` if the distro did not ship `bwrap-userns-restrict`) so coding-agent Linux sandboxes work without disabling AppArmor globally. Pi state lives in `~/.pi` and OMP state lives in `~/.omp`. Neither directory is a virtiofs symlink, and `PI_CODING_AGENT_DIR` is set only for the `pi` command so OMP cannot open Pi's databases.
6. **Fixes Ghostty Terminfo**: Installs `xterm-ghostty` terminfo to eliminate `'xterm-ghostty': unknown terminal type` errors.
7. **Sets Up Neovim with Live Markdown Rendering**: Configures `render-markdown.nvim` and `mini.icons` with continuous 1-second auto-reload so editing markdown files (`preprint.md`, cheatsheets) live-refreshes seamlessly in read-only Neovim (`nvim -R`).
8. **Configures Starship & Shell Profiles**: Generates `~/.config/starship.toml` and configures `~/.bashrc` and `~/.zshrc` with:
   - High-speed local SSD paths (`~/.bun/bin`, `~/.grok/bin`, `~/.local/bin`, `/usr/local/bin`).
   - Persistent Git identity (`.gitconfig`, `.ssh`).
   - Persistent GitHub token (`XDG_CONFIG_HOME="/work/<FOLDER>/.config"`).
   - Persistent Claude credentials from the mounted drive.
   - VM-local Pi and OMP state on ext4, seeded once from the mounted drive and protected by hourly Restic snapshots.
   - Persistent Neovim configuration (`~/.config/nvim`).
   - Modern colorful aliases (`eza`, `bat`, `glow`, `fastfetch`).
   - Disables `git_status` by default to eliminate prompt lag and command timeouts on network-mounted filesystems (`/work/*`).

#### Pi, OMP, and Backups

Pi and OMP are installed once by the bootstrap. There is no launcher script and no heal step. `omp update` replaces the ELF at `~/.local/bin/omp` in place; the shell functions in `~/.bashrc` and `~/.zshrc` keep the two tools apart, and an update cannot overwrite those functions.

| Purpose | Location |
|---|---|
| Live Pi state, including SQLite databases | `~/.pi` on the VM's ext4 home disk |
| Live OMP state, SQLite databases, and plugin indexes | `~/.omp` on the VM's ext4 home disk |
| OMP executable | `~/.local/bin/omp` (the ELF itself) |
| Encrypted Restic repository | `/work/<FOLDER>/.omp-vm-restic` |
| Restic password file | `/work/<FOLDER>/.omp-vm-restic.key` |

The first bootstrap copies an existing `/work/<FOLDER>/.pi` and `/work/<FOLDER>/.omp` onto ext4, folding SQLite WAL files into real database files. OMP's `plugins/` and `puppeteer/` caches are not copied; OMP recreates them. It does not symlink either directory back to virtiofs. Do not source `/work/<FOLDER>/env.sh` on a VM: that file is the container profile, and it points both tools at the shared drive.

`omp-backup.timer` runs ten minutes after boot and then hourly, with up to five minutes of randomized delay. Each run:

1. Copies non-database state for `~/.omp` and `~/.pi` into a private local staging directory.
2. Copies each SQLite database with SQLite's online backup API and validates it with `PRAGMA quick_check`.
3. Writes an encrypted, tagged `omp-vm` snapshot to the mounted drive. Pi state is stored under `pi/` inside the snapshot.
4. Retains 24 hourly, 7 daily, and 4 weekly snapshots.

The bootstrap does not enable this timer while `~/.omp` or `~/.pi` is a symlink. The repository and its password file are both required for recovery.

Useful operational commands:

```bash
# Check the schedule and the latest backup result.
systemctl status omp-backup.timer
systemctl status omp-backup.service

# Create a snapshot immediately.
sudo systemctl start omp-backup.service

# List available OMP snapshots.
RESTIC_REPOSITORY=/work/<FOLDER>/.omp-vm-restic \
RESTIC_PASSWORD_FILE=/work/<FOLDER>/.omp-vm-restic.key \
restic snapshots --tag omp-vm
```

### 2. Manual Customization & Sourcing
After running the bootstrap, activate the new environment immediately:
```bash
source ~/.bashrc
```
### 3. Outbound API Connectivity
Outbound HTTPS connections to external AI APIs are fully operational:
* **Anthropic Claude API**: `https://api.anthropic.com` ✅
* **OpenAI API**: `https://api.openai.com` ✅
* **HuggingFace**: `https://huggingface.co` ✅

Store API tokens in your persistent drive (e.g., `/work/<FOLDER>/.env`) and source them inside your `tmux` agent sessions.

---

## Scientific & Single-Cell Transcriptomics Stack

Single-cell transcriptomics (Scanpy, Seurat, LIANA, CellChat, PyDESeq2) and reporting workflows (Quarto, Beamer LaTeX) have heavy dependency graphs with thousands of small files.

### Architectural Rationale: Local SSD (`/opt`) vs WekaFS (`/work`)

On `vm-ubuntu`, installing large conda environments or thousands of Python/R packages directly on the attached WekaFS storage (`/work/miniconda3`) incurs severe network filesystem metadata latency.

| Factor | WekaFS Mount (`/work/miniconda3`) | Local ext4 Block Disk (`/opt/`) |
| :--- | :--- | :--- |
| **Storage Technology** | Network virtiofs over WekaFS cluster | Dedicated KVM virtual block device (`/dev/vda1`, 200 GB) |
| **Package Resolution & Install** | Minutes to tens of minutes | **Seconds** (e.g. 240 packages in 14s via `uv`) |
| **Library Import Latency** | High (random small-file network I/O) | **Near-zero** (local NVMe cached block I/O) |
| **Persistence Across Pause** | Persistent permanently | **Persistent across VM Power off (Pause)** |
| **Storage Quota Impact** | Consumes project storage allocation | Uses dedicated VM 200 GB root disk quota |

### 1. Python `scverse` Analytical Stack
* **Location**: `/opt/conda/envs/scverse` (Conda environment managed via Miniforge).
* **Python Version**: CPython 3.12 (with pinned conda-forge toolchain).
* **Specification**: Built from `analysis_python/environment.yml`.
* **Packages (240 installed)**: `scanpy`, `anndata`, `harmonypy`, `celltypist`, `scrublet`, `liana` (with `mouseconsensus` resource), `omnipath`, `cellphonedb`, `decoupler`, `pydeseq2`, `gseapy`, `mousipy`, `scvi-tools`, `bbknn`, `scib`, `leidenalg`, `igraph`, `matplotlib`, `seaborn`, `jupyterlab`, `ipykernel`.
* **Jupyter Kernel**: Registered as `Python (scverse)` for JupyterLab/Notebooks.

### 2. R 4.4.1 Single-Cell Environment (`r_env`)
* **Location**: `/opt/conda/envs/r_env`
* **R Version**: R 4.4.1 (managed via Miniforge to ensure strict compatibility with Bioconductor 3.19/3.20 and Posit Package Manager binaries, avoiding Ubuntu 26.04's default R 4.5.2 toolchain collisions).
* **Core Packages Installed**: All 34 required single-cell packages including:
  - `Seurat` (v5), `harmony`, `Matrix`, `data.table`
  - `CellChat` (v2.2, compiled with conda toolchain and `NMF >= 0.28`)
  - `ComplexHeatmap`, `SingleCellExperiment`, `scater`, `BiocParallel`
  - `ggplot2`, `patchwork`, `cowplot`, `ggpubr`, `ggsci`, `circlize`, `openxlsx`, `janitor`, `runonce`
* **System PATH**: Symlinked to `/usr/local/bin/R` and `/usr/local/bin/Rscript`.

### 3. Reporting & Publication Toolchain (Quarto + TinyTeX)
* **Quarto CLI**: Installed natively via `.deb` to `/opt/quarto/bin/quarto` (symlinked to `/usr/local/bin/quarto`).
* **LaTeX Engine**: TinyTeX (TeX Live 2026) installed to `~/.TinyTeX` (symlinked to `/usr/local/bin/pdflatex`). Enables seamless compilation of Beamer slide decks (`slides/render.sh` $\rightarrow$ `slides.pdf`).

### 4. Zero-Storage Compatibility Symlinks
To maintain 100% backward compatibility with repository scripts, notebooks, and pipelines written for container workflows, lightweight pointer symlinks are placed under `/work`:
* `/work/miniconda3/envs/scverse` $\rightarrow$ `/opt/conda/envs/scverse`
* `/work/miniconda3/envs/r_env` $\rightarrow$ `/opt/conda/envs/r_env`
* `/work/miniconda3/envs/qmd/bin/quarto` $\rightarrow$ `/opt/quarto/bin/quarto`
* `/work/miniconda3/bin` $\rightarrow$ `/opt/conda/bin`
* `/work/R_libs` $\rightarrow$ `/opt/R_libs` ($\rightarrow$ `/opt/conda/envs/r_env/lib/R/library`)

These links consume **zero storage on `/work`**, but allow legacy invocations like `/work/miniconda3/envs/scverse/bin/python` or `R_LIBS_USER=/work/R_libs` to execute seamlessly on the high-speed local disk.
---

## Lifecycle & Credit Management

> ⚠️ **CRITICAL COST INVARIANT**:  
> Running virtual machines continuously consume project compute allocations (e.g., an 8 vCPU VM consumes **8 Core-hours per clock hour**).

### Pausing vs Deleting

```
                ┌──────────────────────────────────────────────┐
                │          UCloud VM Lifecycle Options         │
                └──────────────────────┬───────────────────────┘
                                       │
                ┌──────────────────────┴───────────────────────┐
                ▼                                              ▼
        [ Power Off (Pause) ]                         [ Stop and Delete ]
  ─────────────────────────────────            ───────────────────────────────────
  • Compute core-hour billing STOPS            • Compute core-hour billing STOPS
  • Root disk (200 GB) KEPT INTACT             • Root disk (200 GB) DESTROYED
  • Docker images & packages PRESERVED         • All uncommitted OS files LOST
  • Small hourly storage quota applies         • Storage quota released
  • Resume in seconds anytime                  • Cannot be undone
```

### Best Practices:
1. **When stepping away or finishing a work session**:
   * Click **Power off** in the top-right progress view.
   * Compute billing stops immediately.
   * You can resume days later without re-installing tools.
2. **Primary Disk Sizing**:
   * Do not allocate unnecessary disk space during job creation (e.g., avoid 1–2 TB virtual disks unless strictly required). A 50–200 GB primary disk is optimal for OS + Docker layers. Keep datasets on the attached `/work/` drive.
3. **Dynamic Port on Resume**:
   * When resuming a paused VM, UCloud dynamically reassigns the internal IP and external SSH port. Check the Job Progress View after resume to retrieve the new port number.

4. **Resource Immutability (vCPU, RAM, and Disk are Fixed)**:
   * Once created, a VM's **vCPU count, RAM, and primary disk size cannot be modified**, even when the VM is powered off (paused).
   * Powering off halts compute core-hour consumption, but the underlying hypervisor hardware reservation and virtual block device are locked to that job ID.
   * **How to scale resources**: To upgrade (e.g. from 8 vCPUs to 32 vCPUs, or to resize disk), you must launch a new VM instance.
   * **Seamless migration**: Because all repositories, datasets, and configurations are kept on the persistent drive (`/work/<MOUNTED_FOLDER>`), a new VM immediately accesses all your work as soon as the drive is attached.
---

## Common Pitfalls & Solutions

### 1. SSH Connection Times Out from Workstation
* **Cause**: Corporate or institutional firewalls often block outbound connections to high ports (e.g., 2479).
* **Fix**: Use `ProxyJump` via an accessible jump host:
  ```bash
  ssh -J <JUMP_USER>@<JUMP_HOST> -p <PORT> ucloud@ssh.cloud.sdu.dk
  ```

### 2. Missing Scientific Modules (`module: command not found`)
* **Cause**: `vm-ubuntu` is vanilla Ubuntu; it does not automatically mount the Lmod/EasyBuild cluster directory (`/opt/easybuild/`).
* **Fix**: If your agent workflow requires specific bioinformatics binaries (e.g., Samtools, Bedtools, FastQC), install them directly via `sudo apt install` or `uv`/`conda`, or use container jobs (`terminal-ubuntu`) for native module access.

### 3. Accidental Loss of Files after Deleting Job
* **Cause**: Files saved in `/home/ucloud` or `/tmp` exist only on the virtual block disk; clicking "Stop and delete" destroys the disk.
* **Fix**: Always keep source repositories, datasets, and scripts in `/work/<MOUNTED_FOLDER>/`.

### 4. `'xterm-ghostty': unknown terminal type`
* **Cause**: Modern Mac terminals like **Ghostty** export `TERM=xterm-ghostty`. Ubuntu does not include Ghostty's terminfo definitions in its default package base, breaking commands like `clear`, `nano`, and `tmux`.
* **Fix**: Compile and install the terminfo entry on the VM directly from your Mac:
  ```bash
  infocmp -x xterm-ghostty | ssh -p <PORT> ucloud@ssh.cloud.sdu.dk 'tic -x -'
  # (Add -J <JUMP_USER>@<JUMP_HOST> if behind a firewall)
  ```
  Or set a fallback in `~/.bashrc`:
  ```bash
  [ "$TERM" = "xterm-ghostty" ] && export TERM=xterm-256color
  ```

### 5. Coding-Agent Sandboxes Blocked by AppArmor (`apparmor_restrict_unprivileged_userns = 1`)
* **Cause**: Ubuntu 24.04+/26.04 sets `kernel.apparmor_restrict_unprivileged_userns = 1` by default, which blocks unprivileged processes from creating Linux user namespaces unless matched by an AppArmor profile granting `userns`. This affects coding-agent Linux sandboxes differently depending on which binary creates the namespace:
  * **Antigravity CLI (`agy`)**: Creates user namespaces directly from `~/.local/bin/agy` / `language_server`, which have no distro profile—causing `agy --sandbox` / `--mode=auto` to fail or fall back to `default` mode.
  * **Claude Code / Codex CLI / `pi` with a sandbox wrapper**: Delegate to Bubblewrap (`bwrap`, plus `socat` for Claude Code). Ubuntu 26.04 already ships `/etc/apparmor.d/bwrap-userns-restrict` for `/usr/bin/bwrap`, so installing `bubblewrap` and `socat` is usually sufficient on 26.04 (Ubuntu 24.04 or agents using a vendored `bwrap` binary still need a profile).
* **Fix (Recommended — keep the kernel restriction enabled)**: Run `bootstrap_vm.sh` (which installs `bubblewrap`/`socat` and loads `/etc/apparmor.d/agy`), or create the targeted `flags=(unconfined)` profile manually:
  ```bash
  sudo tee /etc/apparmor.d/agy >/dev/null <<'EOF'
  abi <abi/5.0>,
  include <tunables/global>

  profile agy /home/ucloud/{.local/bin/agy,.gemini/bin/agy,.antigravity-hub-server/bin/*/language_server} flags=(unconfined) {
    userns,
    @{exec_path} mr,
  }
  EOF
  sudo apparmor_parser -r /etc/apparmor.d/agy
  ```
  *(On Ubuntu 24.04, use `abi <abi/4.0>,` and omit `@{exec_path} mr,`. Restart `agy` after loading so running processes pick up the profile.)*
* **Note on `agy --mode=auto`**: Even with the AppArmor profile loaded and `agy --sandbox` working cleanly, `auto` mode itself is restricted to personal accounts. On managed/Workspace accounts, the closest equivalent unlocked by the working sandbox is setting `"enableTerminalSandbox": true`, `"toolPermission": "proceed-in-sandbox"`, and `"agentMode": "accept-edits"` in `/config`.
* **Alternative (dev-VM fallback)**: If another tool hits user-namespace denials and you don't want to maintain per-binary profiles, `sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0` lifts only the user-namespace restriction while keeping all other AppArmor profiles active.

---

---

## Remote Desktop Access (GUI)

`vm-ubuntu` runs with systemd's `graphical.target` enabled by default. You can easily install a full graphical desktop and connect using standard **Remote Desktop Protocol (RDP)** or **VNC**.

### Recommended: XRDP + XFCE4 (Fast, Lightweight Desktop)

#### Step 1: Install XFCE and XRDP inside the VM
Run these commands inside your VM terminal:
```bash
# Install lightweight XFCE desktop and XRDP server
sudo apt update && sudo apt install -y xfce4 xfce4-goodies xrdp dbus-x11

# Set XFCE as the default desktop session for ucloud
echo "xfce4-session" > ~/.xsession

# Set a password for the ucloud account (required for RDP login)
sudo passwd ucloud

# Enable and restart xrdp
sudo adduser xrdp ssl-cert
sudo systemctl restart xrdp
```

#### Step 2: Forward RDP Port (3389) via SSH Tunnel
On your local laptop terminal, open an SSH tunnel mapping port 3389:
```bash
ssh -p <PORT> -L 3389:localhost:3389 ucloud@ssh.cloud.sdu.dk
# Or via a jump host if high ports are firewalled:
ssh -J <JUMP_USER>@<JUMP_HOST> -p <PORT> -L 3389:localhost:3389 ucloud@ssh.cloud.sdu.dk
```

#### Step 3: Connect via Microsoft Remote Desktop
1. Open **Microsoft Remote Desktop** (or any RDP client) on your Mac or PC.
2. Add a new PC with PC name: **`localhost:3389`** (or `127.0.0.1:3389`).
3. Connect and enter username **`ucloud`** and the password you set in Step 1.
4. You now have a full, high-resolution graphical Linux desktop with clipboard integration.

### In-Browser Alternative: UCloud Server Console
In the UCloud **Job Progress View**, the **Server console** dropdown connects to the VM's native virtual display. Once `sudo passwd ucloud` is set, you can log in directly in your web browser without installing any local client software.

## Quick Reference Cheatsheet

```bash
# === Hardware & OS Verification ===
uname -a                           # Linux kernel version
systemd-detect-virt                # Displays 'kvm'
nproc                              # Virtual core count (e.g. 8)
free -h                            # Memory allocation (e.g. 21 GiB)
df -hT / /work/*                   # Root block disk vs virtiofs drive mounts

# === Docker Engine Verification ===
sudo systemctl status docker       # Check docker daemon status
docker run --rm hello-world        # Test container isolation

# === Persistent Environment Loading ===
source ~/.bashrc                   # Pi, OMP, git, and Claude paths from the VM profile

# === Unattended Agent Execution ===
tmux new -s agent-run              # Start multiplexer
# ... run agent workflow ...
# Press Ctrl+B then D to detach safely
```

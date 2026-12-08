#!/usr/bin/env bash
# ==============================================================================
# Setup Scientific & Single-Cell Transcriptomics Stack on UCloud VM (vm-ubuntu)
# ==============================================================================
# Runtimes configured:
#   1. System Dev Libraries & Native Quarto CLI (v1.6.42)
#   2. Miniforge Core (/opt/conda on fast local SSD)
#   3. Conda Python 3.12 scverse Environment (/opt/conda/envs/scverse)
#   4. Isolated R 4.4.1 Environment (/opt/conda/envs/r_env) in a single mamba solve
#   5. All 34 required R packages (Seurat, harmony, CellChat, ComplexHeatmap, etc.)
#   6. TinyTeX (pdflatex) for Beamer presentation rendering
#   7. Zero-storage backward-compatibility symlinks under /work/miniconda3 & /work/R_libs
# ==============================================================================

set -euo pipefail

GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

echo -e "${CYAN}======================================================${NC}"
echo -e "${CYAN}   Setting up Scientific & Single-Cell Stack (VM)    ${NC}"
echo -e "${CYAN}======================================================${NC}"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# Start downloading Quarto & Miniforge in parallel with apt checks/installs
DL_PIDS=()
NEED_QUARTO=0
NEED_MINIFORGE=0
if ! command -v quarto >/dev/null 2>&1; then
  NEED_QUARTO=1
  curl -fsSL --retry 3 https://github.com/quarto-dev/quarto-cli/releases/download/v1.6.42/quarto-1.6.42-linux-amd64.deb -o "$TMP_DIR/quarto.deb" &
  DL_PIDS+=("$!")
fi
if [ ! -x "/opt/conda/bin/mamba" ]; then
  NEED_MINIFORGE=1
  curl -fsSL --retry 3 https://github.com/conda-forge/miniforge/releases/latest/download/Miniforge3-Linux-x86_64.sh -o "$TMP_DIR/miniforge.sh" &
  DL_PIDS+=("$!")
fi

# 1. System Development Libraries (skip apt entirely if already installed)
echo -e "\n${YELLOW}[1/6] Checking system build libraries...${NC}"
BUILD_PKGS=(
  build-essential gfortran libcurl4-openssl-dev libxml2-dev
  libpng-dev libjpeg-dev libfreetype6-dev libfontconfig1-dev
  libharfbuzz-dev libfribidi-dev libglpk-dev libgit2-dev libhdf5-dev
)
MISSING_PKGS=()
for p in "${BUILD_PKGS[@]}"; do
  st="$(dpkg-query -W -f='${Status}' "$p" 2>/dev/null || echo 'missing')"
  if [ "$st" != "install ok installed" ]; then
    MISSING_PKGS+=("$p")
  fi
done
if [ "${#MISSING_PKGS[@]}" -gt 0 ]; then
  sudo apt-get update -qq
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${MISSING_PKGS[@]}"
else
  echo -e "${GREEN}✓ All ${#BUILD_PKGS[@]} build libraries already installed (skipped apt)${NC}"
fi

# Wait for background downloads before installing Quarto & Miniforge
for pid in "${DL_PIDS[@]}"; do
  wait "$pid"
done

# 2. Native Quarto CLI
echo -e "\n${YELLOW}[2/6] Installing Quarto CLI...${NC}"
if [ "$NEED_QUARTO" -eq 1 ]; then
  sudo dpkg -i "$TMP_DIR/quarto.deb"
fi
echo -e "${GREEN}✓ Quarto $(quarto --version) installed${NC}"

# 3. Miniforge Core on Local SSD (/opt/conda)
echo -e "\n${YELLOW}[3/6] Setting up Miniforge on local SSD (/opt/conda)...${NC}"
if [ "$NEED_MINIFORGE" -eq 1 ]; then
  sudo /bin/bash "$TMP_DIR/miniforge.sh" -b -p /opt/conda
  sudo chown -R "$(id -u):$(id -g)" /opt/conda
fi
echo -e "${GREEN}✓ Miniforge core ready${NC}"

# 4. Conda Python 3.12 scverse Environment
echo -e "\n${YELLOW}[4/6] Setting up Conda scverse environment at /opt/conda/envs/scverse...${NC}"
ENV_YML="${ENV_YML:-${1:-}}"
if [ -n "$ENV_YML" ] && [ -f "$ENV_YML" ] && [ ! -d "/opt/conda/envs/scverse" ]; then
  /opt/conda/bin/mamba env create -f "$ENV_YML" -p /opt/conda/envs/scverse
elif [ ! -d "/opt/conda/envs/scverse" ]; then
  /opt/conda/bin/mamba create -y -p /opt/conda/envs/scverse -c conda-forge -c bioconda python=3.12 pip jupyterlab
fi
if [ ! -f "$HOME/.local/share/jupyter/kernels/scverse/kernel.json" ]; then
  /opt/conda/envs/scverse/bin/python -m ipykernel install --user --name scverse --display-name "Python (scverse)"
fi
echo -e "${GREEN}✓ Conda scverse environment ready ($(/opt/conda/envs/scverse/bin/python --version))${NC}"

# 5. Isolated R 4.4.1 Environment via Miniforge (single consolidated mamba solve)
echo -e "\n${YELLOW}[5/6] Setting up isolated R 4.4.1 at /opt/conda/envs/r_env...${NC}"
R_CONDA_PKGS=(
  r-base=4.4.1 r-biocmanager
  gxx_linux-64 gcc_linux-64 r-seurat r-harmony r-matrix r-data.table r-dplyr
  r-readr r-tidyr r-purrr r-ggplot2 r-stringr r-patchwork r-scales r-cowplot
  r-circlize r-nmf r-rcolorbrewer r-igraph r-openxlsx r-janitor r-ggpubr
  r-ggsci r-magrittr r-tibble r-forcats r-pheatmap r-future r-kableextra
  r-gprofiler2 r-urltools r-triebeard r-coda r-collapse r-ggalluvial
  r-ggnetwork r-network r-sna r-statnet.common bioconductor-biocparallel
  bioconductor-complexheatmap bioconductor-singlecellexperiment bioconductor-scater
)
R_ENV_MARKER="/opt/conda/envs/r_env/.stack-ready"
if [ ! -d "/opt/conda/envs/r_env" ]; then
  /opt/conda/bin/mamba create -y -p /opt/conda/envs/r_env -c conda-forge -c bioconda "${R_CONDA_PKGS[@]}"
  touch "$R_ENV_MARKER"
elif [ ! -f "$R_ENV_MARKER" ]; then
  /opt/conda/bin/mamba install -y -p /opt/conda/envs/r_env -c conda-forge -c bioconda "${R_CONDA_PKGS[@]}"
  touch "$R_ENV_MARKER"
else
  echo -e "${GREEN}✓ R conda packages already installed (skipped mamba solve)${NC}"
fi

sudo ln -sf /opt/conda/envs/r_env/bin/R /usr/local/bin/R
sudo ln -sf /opt/conda/envs/r_env/bin/Rscript /usr/local/bin/Rscript

# Install runonce, NMF >= 0.28 from CRAN, and CellChat using parallel compilation (Ncpus)
export PATH="/opt/conda/envs/r_env/bin:$PATH"
Rscript -e '
ncpus <- max(1L, parallel::detectCores(logical = TRUE), na.rm = TRUE)
options(Ncpus = ncpus)
if (!requireNamespace("runonce", quietly=TRUE)) install.packages("runonce", repos="https://cloud.r-project.org", Ncpus=ncpus)
if (!requireNamespace("NMF", quietly=TRUE) || packageVersion("NMF") < "0.28") install.packages("NMF", repos="https://cloud.r-project.org", Ncpus=ncpus)
if (!requireNamespace("remotes", quietly=TRUE)) install.packages("remotes", repos="https://cloud.r-project.org", Ncpus=ncpus)
if (!requireNamespace("CellChat", quietly=TRUE)) remotes::install_github("jinworks/CellChat", upgrade="never", Ncpus=ncpus)
'

sudo ln -sfn /opt/conda/envs/r_env/lib/R/library /opt/R_libs
echo -e "${GREEN}✓ R 4.4.1 environment and packages ready${NC}"

# 6. TinyTeX & LaTeX Toolchain
echo -e "\n${YELLOW}[6/6] Setting up TinyTeX for PDF/Beamer slide rendering...${NC}"
if ! command -v pdflatex >/dev/null 2>&1; then
  quarto install tinytex --update-path
  sudo ln -sf "$HOME"/.TinyTeX/bin/*-linux/* /usr/local/bin/ 2>/dev/null || true
fi
PDFLATEX_VER="$(pdflatex --version 2>/dev/null || true)"
echo -e "${GREEN}✓ LaTeX engine ready (${PDFLATEX_VER%%$'\n'*:-installed})${NC}"

# 7. Backward Compatibility Symlinks under /work
echo -e "\n${YELLOW}Configuring zero-storage compatibility symlinks under /work...${NC}"
sudo mkdir -p /work/miniconda3/envs/qmd/bin
sudo ln -sfn /opt/quarto/bin/quarto /work/miniconda3/envs/qmd/bin/quarto
sudo ln -sfn /opt/conda/bin /work/miniconda3/bin
sudo ln -sfn /opt/conda/envs/scverse /work/miniconda3/envs/scverse
sudo ln -sfn /opt/conda/envs/r_env /work/miniconda3/envs/r_env
sudo ln -sfn /opt/R_libs /work/R_libs

echo -e "\n${GREEN}======================================================${NC}"
echo -e "${GREEN}  Stack Installation Complete & Fully Operational!    ${NC}"
echo -e "${GREEN}======================================================${NC}"

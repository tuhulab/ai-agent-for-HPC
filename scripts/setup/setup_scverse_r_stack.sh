#!/usr/bin/env bash
# ==============================================================================
# Setup Scientific & Single-Cell Transcriptomics Stack on UCloud VM (vm-ubuntu)
# ==============================================================================
# Runtimes configured:
#   1. System Dev Libraries & Native Quarto CLI (v1.6.42)
#   2. Miniforge Core (/opt/conda on fast local SSD)
#   3. Conda Python 3.12 scverse Environment (/opt/conda/envs/scverse)
#   4. Isolated R 4.4.1 Environment (/opt/conda/envs/r_env)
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

# 1. System Development Libraries
echo -e "\n${YELLOW}[1/6] Installing system build libraries...${NC}"
sudo apt-get update -qq
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
  build-essential gfortran libcurl4-openssl-dev libxml2-dev \
  libpng-dev libjpeg-dev libfreetype6-dev libfontconfig1-dev \
  libharfbuzz-dev libfribidi-dev libglpk-dev libgit2-dev libhdf5-dev

# 2. Native Quarto CLI
echo -e "\n${YELLOW}[2/6] Installing Quarto CLI...${NC}"
if ! command -v quarto >/dev/null 2>&1; then
  curl -sL https://github.com/quarto-dev/quarto-cli/releases/download/v1.6.42/quarto-1.6.42-linux-amd64.deb -o /tmp/quarto.deb
  sudo dpkg -i /tmp/quarto.deb
  rm -f /tmp/quarto.deb
fi
echo -e "${GREEN}✓ Quarto $(quarto --version) installed${NC}"

# 3. Miniforge Core on Local SSD (/opt/conda)
echo -e "\n${YELLOW}[3/6] Setting up Miniforge on local SSD (/opt/conda)...${NC}"
if [ ! -x "/opt/conda/bin/mamba" ]; then
  curl -sL https://github.com/conda-forge/miniforge/releases/latest/download/Miniforge3-Linux-x86_64.sh -o /tmp/miniforge.sh
  sudo /bin/bash /tmp/miniforge.sh -b -p /opt/conda
  sudo chown -R "$(id -u):$(id -g)" /opt/conda
  rm -f /tmp/miniforge.sh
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
/opt/conda/envs/scverse/bin/python -m ipykernel install --user --name scverse --display-name "Python (scverse)"
echo -e "${GREEN}✓ Conda scverse environment ready ($(/opt/conda/envs/scverse/bin/python --version))${NC}"

# 5. Isolated R 4.4.1 Environment via Miniforge
echo -e "\n${YELLOW}[5/6] Setting up isolated R 4.4.1 at /opt/conda/envs/r_env...${NC}"
if [ ! -d "/opt/conda/envs/r_env" ]; then
  /opt/conda/bin/mamba create -y -p /opt/conda/envs/r_env -c conda-forge r-base=4.4.1 r-biocmanager
fi

sudo ln -sf /opt/conda/envs/r_env/bin/R /usr/local/bin/R
sudo ln -sf /opt/conda/envs/r_env/bin/Rscript /usr/local/bin/Rscript

# Install pre-compiled R dependencies via conda-forge & bioconda
/opt/conda/bin/mamba install -y -p /opt/conda/envs/r_env -c conda-forge -c bioconda \
  gxx_linux-64 gcc_linux-64 r-seurat r-harmony r-matrix r-data.table r-dplyr \
  r-readr r-tidyr r-purrr r-ggplot2 r-stringr r-patchwork r-scales r-cowplot \
  r-circlize r-nmf r-rcolorbrewer r-igraph r-openxlsx r-janitor r-ggpubr \
  r-ggsci r-magrittr r-tibble r-forcats r-pheatmap r-future r-kableextra \
  r-gprofiler2 r-urltools r-triebeard r-coda r-collapse r-ggalluvial \
  r-ggnetwork r-network r-sna r-statnet.common bioconductor-biocparallel \
  bioconductor-complexheatmap bioconductor-singlecellexperiment bioconductor-scater

# Install runonce and update NMF >= 0.28 from CRAN, then CellChat
export PATH="/opt/conda/envs/r_env/bin:$PATH"
Rscript -e '
if (!requireNamespace("runonce", quietly=TRUE)) install.packages("runonce", repos="https://cloud.r-project.org")
if (packageVersion("NMF") < "0.23.0") install.packages("NMF", repos="https://cloud.r-project.org")
if (!requireNamespace("remotes", quietly=TRUE)) install.packages("remotes", repos="https://cloud.r-project.org")
if (!requireNamespace("CellChat", quietly=TRUE)) remotes::install_github("jinworks/CellChat", upgrade="never")
'

sudo ln -sfn /opt/conda/envs/r_env/lib/R/library /opt/R_libs
echo -e "${GREEN}✓ R 4.4.1 environment and packages ready${NC}"

# 6. TinyTeX & LaTeX Toolchain
echo -e "\n${YELLOW}[6/6] Setting up TinyTeX for PDF/Beamer slide rendering...${NC}"
if ! command -v pdflatex >/dev/null 2>&1; then
  quarto install tinytex --update-path
  sudo ln -sf "$HOME/.TinyTeX/bin/x86_64-linux/"* /usr/local/bin/ 2>/dev/null || true
fi
echo -e "${GREEN}✓ LaTeX engine ready ($(pdflatex --version | head -n 1))${NC}"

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

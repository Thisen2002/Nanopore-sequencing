#!/usr/bin/env bash
# =============================================================================
# setup.sh — one-time setup of the benchmark pipeline on a Linux device.
#
#   1. System packages: GNU time, sysstat, stress-ng, perf     (apt, needs sudo)
#   2. Conda (Miniforge) and the "nanopore-bench" environment  (environment.yml)
#   3. Dorado: download (--with-dorado, x86-64) or link an existing copy
#      (--dorado-path); Dorado models are kept in models/ inside this folder
#   4. Readiness report: PSI, cgroup v2, perf access, GPU, tool versions
#
# Usage: bash scripts/setup.sh [--no-apt] [--no-conda] [--with-dorado]
#                              [--dorado-path DIR] [--check]
#   --no-apt            skip apt packages (no sudo)
#   --no-conda          skip conda install / environment creation
#   --with-dorado       download Dorado into software/ (x86-64 only)
#   --dorado-path DIR   use a Dorado you already have (its folder, its bin/
#                       folder, or the dorado program itself)
#   --check             only print the readiness report
# Safe to run again: existing installs are kept and the environment is updated.
# =============================================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ENV_NAME="nanopore-bench"
MINIFORGE_DIR="${MINIFORGE_DIR:-$HOME/miniforge3}"
DORADO_VERSION="${DORADO_VERSION:-2.1.2}"
ARCH="$(uname -m)"

DO_APT=true; DO_CONDA=true; DO_DORADO=false; DORADO_PATH=""; CHECK_ONLY=false
while [ $# -gt 0 ]; do
    case $1 in
        --no-apt) DO_APT=false ;;
        --no-conda) DO_CONDA=false ;;
        --with-dorado) DO_DORADO=true ;;
        --dorado-path) [ $# -ge 2 ] || { echo "--dorado-path needs a folder"; exit 1; }; DORADO_PATH="$2"; shift ;;
        --check) DO_APT=false; DO_CONDA=false; CHECK_ONLY=true ;;
        -h|--help) sed -n '2,21p' "$0"; exit 0 ;;
        *) echo "Unknown option: $1"; exit 1 ;;
    esac
    shift
done

info() { printf '\n\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '  \033[32m[ok]\033[0m   %s\n' "$*"; }
bad()  { printf '  \033[31m[no]\033[0m   %s\n' "$*"; }
note() { printf '  \033[33m[note]\033[0m %s\n' "$*"; }

[ "$(uname -s)" = "Linux" ] || { echo "This pipeline needs Linux (cgroups and PSI). macOS can only be used for measurement by hand."; exit 1; }
case "$REPO_ROOT" in
    *" "*) printf '\n\033[33mWARNING:\033[0m the folder path contains spaces:\n  %s\nSome tools break on such paths. Move the folder (e.g. to ~/fyp/nanopore_pipeline) and run setup again.\n' "$REPO_ROOT" ;;
esac

IS_PI=false
grep -qi 'raspberry pi' /proc/device-tree/model 2> /dev/null && IS_PI=true
IS_JETSON=false
[ -f /etc/nv_tegra_release ] && IS_JETSON=true

# ── 1. System packages ──────────────────────────────────────────────────────
if $DO_APT; then
    info "Installing system packages (sudo)"
    if command -v apt-get > /dev/null; then
        pkgs="time sysstat stress-ng curl"
        if grep -qi ubuntu /etc/os-release; then
            pkgs="$pkgs linux-tools-common linux-tools-$(uname -r)"
        else
            pkgs="$pkgs linux-perf"          # Debian and Raspberry Pi OS
        fi
        sudo apt-get update -qq
        # shellcheck disable=SC2086
        sudo apt-get install -y $pkgs || note "some packages failed; perf is optional, the rest are required"
    else
        note "apt-get not found: install GNU time, sysstat, stress-ng and perf with your package manager"
    fi
fi

# ── 2. Conda environment ────────────────────────────────────────────────────
find_conda() {
    if [ -x "$MINIFORGE_DIR/bin/conda" ]; then echo "$MINIFORGE_DIR/bin/conda"
    elif command -v conda > /dev/null; then command -v conda
    fi
}
if $DO_CONDA; then
    CONDA="$(find_conda)"
    if [ -z "$CONDA" ]; then
        info "Installing Miniforge into $MINIFORGE_DIR"
        case $ARCH in x86_64|aarch64) ;; *) echo "Unsupported architecture $ARCH"; exit 1 ;; esac
        curl -fsSL "https://github.com/conda-forge/miniforge/releases/latest/download/Miniforge3-Linux-$ARCH.sh" \
            -o /tmp/miniforge.sh || { echo "Download failed"; exit 1; }
        bash /tmp/miniforge.sh -b -p "$MINIFORGE_DIR" && rm -f /tmp/miniforge.sh
        "$MINIFORGE_DIR/bin/conda" init bash > /dev/null
        CONDA="$MINIFORGE_DIR/bin/conda"
    fi
    info "Creating/updating conda environment '$ENV_NAME'"
    if "$CONDA" env list | awk '{print $1}' | grep -qx "$ENV_NAME"; then
        "$CONDA" env update -n "$ENV_NAME" -f "$REPO_ROOT/environment.yml" --prune
    else
        "$CONDA" env create -f "$REPO_ROOT/environment.yml"
    fi || { echo "Environment creation failed"; exit 1; }
    "$CONDA" env export -n "$ENV_NAME" --no-builds > "$REPO_ROOT/environment.lock.$ARCH.yml"
    ok "Exact versions written to environment.lock.$ARCH.yml (commit this file)"
fi

# ── 3. Dorado and the model folder ──────────────────────────────────────────
DORADO_BIN=""
if $DO_DORADO; then
    info "Installing Dorado $DORADO_VERSION"
    if [ "$ARCH" != "x86_64" ]; then
        note "Dorado's ARM builds are only for NVIDIA Jetson Orin/Thor and DGX Spark."
        note "On a Raspberry Pi, basecall on another machine and run the pipeline with -q (FASTQ input)."
        note "On a Jetson, download the linux-arm64 build from https://github.com/nanoporetech/dorado#installation,"
        note "unpack it, then run: bash scripts/setup.sh --no-apt --no-conda --dorado-path <its folder>"
    else
        mkdir -p "$REPO_ROOT/software"
        tarball="dorado-$DORADO_VERSION-linux-x64.tar.gz"
        if [ -x "$REPO_ROOT/software/dorado-$DORADO_VERSION-linux-x64/bin/dorado" ]; then
            ok "Dorado $DORADO_VERSION already in software/"
        else
            ( cd "$REPO_ROOT/software" && curl -fL "https://cdn.oxfordnanoportal.com/software/analysis/$tarball" -o "$tarball" \
                && tar -xzf "$tarball" && rm -f "$tarball" ) \
                || note "Download failed: get it from https://github.com/nanoporetech/dorado#installation and use --dorado-path"
        fi
        [ -x "$REPO_ROOT/software/dorado-$DORADO_VERSION-linux-x64/bin/dorado" ] \
            && DORADO_BIN="$REPO_ROOT/software/dorado-$DORADO_VERSION-linux-x64/bin"
    fi
fi
if [ -n "$DORADO_PATH" ]; then
    d="${DORADO_PATH%/}"
    if [ -x "$d/bin/dorado" ]; then DORADO_BIN="$(cd "$d/bin" && pwd)"
    elif [ -x "$d/dorado" ]; then DORADO_BIN="$(cd "$d" && pwd)"
    elif [ -f "$d" ] && [ -x "$d" ]; then DORADO_BIN="$(cd "$(dirname "$d")" && pwd)"
    else echo "No dorado program found in: $DORADO_PATH"; exit 1
    fi
    ok "Using Dorado in $DORADO_BIN"
fi

# Activation script of the environment: Dorado on PATH and a fixed model folder, so
# models are downloaded once into models/ (not into whatever folder a run starts in)
if ! $CHECK_ONLY; then
    CONDA="$(find_conda)"
    ENV_PREFIX=""
    [ -n "$CONDA" ] && ENV_PREFIX="$("$CONDA" env list | awk -v e="$ENV_NAME" '$1 == e {print $NF}')"
    if [ -n "$ENV_PREFIX" ] && [ -d "$ENV_PREFIX" ]; then
        act="$ENV_PREFIX/etc/conda/activate.d/dorado.sh"
        mkdir -p "$(dirname "$act")" "$REPO_ROOT/models"
        if [ -z "$DORADO_BIN" ] && [ -f "$act" ]; then
            # keep a Dorado linked earlier if it still exists
            old=$(sed -n 's/^export PATH="\(.*\):\$PATH"$/\1/p' "$act" | head -1)
            [ -n "$old" ] && [ -x "$old/dorado" ] && DORADO_BIN="$old"
        fi
        {
            echo "# written by nanopore_pipeline/scripts/setup.sh"
            [ -n "$DORADO_BIN" ] && echo "export PATH=\"$DORADO_BIN:\$PATH\""
            echo "export DORADO_MODELS_DIR=\"$REPO_ROOT/models\""
        } > "$act"
        [ -n "$DORADO_BIN" ] && ok "Dorado added to PATH when '$ENV_NAME' is activated"
        ok "Dorado models will be kept in $REPO_ROOT/models"
    else
        note "Environment '$ENV_NAME' not found: run setup without --no-conda first"
    fi
fi

# ── 4. Readiness report ─────────────────────────────────────────────────────
CONDA="$(find_conda)"
if [ -n "$CONDA" ]; then
    # shellcheck disable=SC1091
    source "$(dirname "$(dirname "$CONDA")")/etc/profile.d/conda.sh" 2> /dev/null && conda activate "$ENV_NAME" 2> /dev/null
fi

info "Readiness report for $(hostname) ($ARCH$($IS_PI && echo ", Raspberry Pi")$($IS_JETSON && echo ", Jetson"))"
need_ok=true
chk() {  # <required:yes|no> <label> <test command...>
    local req=$1 label=$2; shift 2
    if "$@" > /dev/null 2>&1; then ok "$label"
    elif [ "$req" = yes ]; then bad "$label   (required)"; need_ok=false
    else bad "$label   (optional)"; fi
}
chk yes "GNU time at /usr/bin/time" sh -c '/usr/bin/time --version 2>&1 | grep -q GNU'
chk yes "seqkit"   seqkit version
chk yes "minimap2" minimap2 --version
chk yes "samtools" samtools --version
chk yes "kraken2"  kraken2 --version
chk no  "pod5 tools (split_pod5.sh)" pod5 --version
chk no  "dorado (not needed with -q FASTQ input)" dorado --version
chk no  "Dorado model folder set (DORADO_MODELS_DIR)" test -n "${DORADO_MODELS_DIR:-}"
chk no  "mpstat / iostat (sysstat)" sh -c 'command -v mpstat && command -v iostat'
chk no  "stress-ng (background load)" stress-ng --version
chk no  "perf (-p)" sh -c 'command -v perf'
chk no  "NVIDIA GPU" nvidia-smi -L
chk yes "PSI (/proc/pressure)" test -r /proc/pressure/cpu
chk no  "cgroup v2 at /sys/fs/cgroup (-g)" test -f /sys/fs/cgroup/cgroup.controllers
if [ -r /proc/sys/kernel/perf_event_paranoid ]; then
    p=$(cat /proc/sys/kernel/perf_event_paranoid)
    [ "$p" -le 1 ] && ok "perf_event_paranoid=$p" \
        || note "perf_event_paranoid=$p: run with sudo, or 'sudo sysctl kernel.perf_event_paranoid=1' for perf counters"
fi
[ -f /sys/fs/cgroup/cgroup.controllers ] && note "cgroup controllers available: $(cat /sys/fs/cgroup/cgroup.controllers)"
if [ ! -r /proc/pressure/cpu ] && $IS_PI; then
    note "Raspberry Pi: add ' psi=1' to the end of /boot/firmware/cmdline.txt and reboot"
fi
[ "$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2> /dev/null)" ] \
    && note "CPU governor: $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor) (keep it the same across runs)"

echo
if $need_ok; then
    echo "Ready. Next:  conda activate $ENV_NAME  &&  bash scripts/run_benchmark.sh -h"
else
    echo "Fix the required items above, then run: bash scripts/setup.sh --check"
    exit 1
fi

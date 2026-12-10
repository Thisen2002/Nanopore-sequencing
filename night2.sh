#!/usr/bin/env bash
# night2.sh: last profiling runs + first CPU-pinning (cgroup) tests on the laptop.
#
# Laptop: i5-12500H. CPUs 0-7 = 4 performance cores (2 threads each, 4.5 GHz)
#                    CPUs 8-15 = 8 efficiency cores (3.3 GHz)
# Basecalling runs on the RTX 3050 GPU (cuda:all), its host threads on the CPU.
#
# Needs root for the cgroup runs, so start the whole script like this:
#   cd ~/fyp/nanopore_pipeline
#   sudo env "PATH=$PATH" systemd-inhibit --what=sleep:idle bash night2.sh
# Dry run (prints the commands only):
#   DRY_RUN=1 bash night2.sh
set -u
cd "$(dirname "$0")"

COOLDOWN="${COOLDOWN:-300}"          # 5 min between runs
DRY_RUN="${DRY_RUN:-0}"
DATA=input/pod5/kvar_100
LOGDIR=logs_night2
PROGRESS="$LOGDIR/night2_progress.txt"
P_CORES="0-7"
E_CORES="8-15"
export KEEP_DATA=0                   # delete FASTQ/BAM after each batch (results are kept)
# sudo drops the conda environment variables, so point Dorado at the saved models again
# (otherwise it downloads the model at every basecall and the download gets timed)
export DORADO_MODELS_DIR="${DORADO_MODELS_DIR:-$PWD/models}"

if [ "$DRY_RUN" != "1" ] && [ "$(id -u)" -ne 0 ]; then
    echo "Run with: sudo env \"PATH=\$PATH\" systemd-inhibit --what=sleep:idle bash night2.sh"
    exit 1
fi
command -v dorado > /dev/null || { echo "dorado not on PATH (use sudo env \"PATH=\$PATH\" ...)"; exit 1; }
ls "$DORADO_MODELS_DIR"/*fast* "$DORADO_MODELS_DIR"/*hac* > /dev/null 2>&1 \
    || { echo "fast and hac models not found in $DORADO_MODELS_DIR"; exit 1; }

mkdir -p "$LOGDIR"
N=0; TOTAL=13

note() { echo "$(date '+%F %T')  $*" | tee -a "$PROGRESS"; }

pause() {
    [ "$DRY_RUN" = "1" ] && return
    note "cool-down ${COOLDOWN}s"
    sleep "$COOLDOWN"
}

# run <label> [env VAR=val ...] -- <run_benchmark args>
run() {
    local label=$1; shift
    local envs=()
    while [ "$1" != "--" ]; do envs+=("$1"); shift; done
    shift
    N=$((N + 1))
    local cmd=(env "${envs[@]}" bash scripts/run_benchmark.sh "$@" -l "$label")
    note "[$N/$TOTAL] start $label"
    note "        ${cmd[*]}"
    if [ "$DRY_RUN" = "1" ]; then return; fi
    if "${cmd[@]}" > "$LOGDIR/$label.log" 2>&1; then
        note "[$N/$TOTAL] ok    $label"
    else
        note "[$N/$TOTAL] FAILED $label (exit $?), see $LOGDIR/$label.log"
    fi
    grep -E 'makespan|keeps up|latency|finished' "$LOGDIR/$label.log" | tail -n 6 >> "$PROGRESS"
}

# alone <label> <seconds> <stress-ng args>: background program with nothing else running
alone() {
    local label=$1 secs=$2; shift 2
    N=$((N + 1))
    note "[$N/$TOTAL] start $label: stress-ng $* -t ${secs}s --metrics-brief"
    if [ "$DRY_RUN" = "1" ]; then return; fi
    stress-ng "$@" -t "${secs}s" --metrics-brief > "$LOGDIR/$label.log" 2>&1
    note "[$N/$TOTAL] done  $label"
    grep -E 'bogo|cpu |vm ' "$LOGDIR/$label.log" | tail -n 3 >> "$PROGRESS"
}

note "night2 started on $(hostname), dorado $(dorado --version 2>&1 | tail -n 1)"

# ── Part A: finish profiling ─────────────────────────────────────────────────
# A1. hac warm-up (not analysed), then hac streaming at a comfortable rate and at its limit
run warmup_hac_kvar2 -- -i input/pod5/warmup_kvar -b 1 -m hac
pause
run laptop_kvar_stream_a22_hac -- -i "$DATA" -b 1 -A 22 -P -m hac
pause
run laptop_kvar_stream_a14.5_hac -- -i "$DATA" -b 1 -A 14.5 -P -m hac
pause

# A2. Same data rate that failed with 1 file every 6.5 s, sent in bigger batches
run laptop_kvar_stream_b2_a13 -- -i "$DATA" -b 2 -A 13 -P
pause
run laptop_kvar_stream_b5_a32.5 -- -i "$DATA" -b 5 -A 32.5 -P
pause

# A3. Background programs alone (compare their bogo ops/s with the night-1 runs)
alone stress_cpu8_alone 600 --cpu 8
pause
alone stress_vm40_alone 600 --vm 1 --vm-bytes 40%
pause

# ── Part B: first OS-mechanism tests (cgroups, -g) ───────────────────────────
# B1. The failing 6.5 s rate: no limits vs basecall and analysis on separate cores
run laptop_kvar_stream_a6.5_cg -- -i "$DATA" -b 1 -A 6.5 -P -g
pause
run laptop_kvar_stream_a6.5_cg_bcE_anP \
    LIMIT_basecall_CPUS=$E_CORES LIMIT_qc_CPUS=$P_CORES LIMIT_align_CPUS=$P_CORES \
    LIMIT_classify_CPUS=$P_CORES LIMIT_index_CPUS=$P_CORES \
    -- -i "$DATA" -b 1 -A 6.5 -P -g
pause
run laptop_kvar_stream_a6.5_cg_bcP_anE \
    LIMIT_basecall_CPUS=$P_CORES LIMIT_qc_CPUS=$E_CORES LIMIT_align_CPUS=$E_CORES \
    LIMIT_classify_CPUS=$E_CORES LIMIT_index_CPUS=$E_CORES \
    -- -i "$DATA" -b 1 -A 6.5 -P -g
pause

# B2. 10 s rate with a CPU-heavy background program: no limits vs contained background
BG="stress-ng --cpu 8 --metrics-brief"
run laptop_kvar_stream_a10_bgcpu8_cg -- -i "$DATA" -b 1 -A 10 -P -g -B "$BG"
pause
run laptop_kvar_stream_a10_bgcpu8_cg_bgE \
    LIMIT_background_CPUS=$E_CORES \
    LIMIT_basecall_CPUS=$P_CORES LIMIT_qc_CPUS=$P_CORES LIMIT_align_CPUS=$P_CORES \
    LIMIT_classify_CPUS=$P_CORES LIMIT_index_CPUS=$P_CORES \
    -- -i "$DATA" -b 1 -A 10 -P -g -B "$BG"
pause
run laptop_kvar_stream_a10_bgcpu8_cg_bgcap4 \
    "LIMIT_background_CPU_MAX=400000 100000" \
    -- -i "$DATA" -b 1 -A 10 -P -g -B "$BG"

note "night2 finished"

# Give the results back to the normal user (the script ran as root)
if [ "$DRY_RUN" != "1" ] && [ -n "${SUDO_USER:-}" ]; then
    chown -R "$SUDO_USER": output "$LOGDIR" models 2> /dev/null
fi

#!/usr/bin/env bash
# night3.sh: repeat the core laptop tests with Dorado's saved GPU benchmark
# (no batch-size benchmarking at every basecall), then the background and cgroup tests.
# Night 1 and 2 are the "without a saved benchmark" baseline.
#
# Laptop: i5-12500H. CPUs 0-7 = 4 performance cores (2 threads each, 4.5 GHz)
#                    CPUs 8-15 = 8 efficiency cores (3.3 GHz)
# Basecalling on the RTX 3050 GPU (cuda:all); its helper threads on the CPU.
#
# Start (needs root for the cgroup runs):
#   cd ~/fyp/nanopore_pipeline
#   sudo env "PATH=$PATH" systemd-inhibit --what=sleep:idle bash night3.sh
# Dry run (prints the commands only):
#   DRY_RUN=1 bash night3.sh
set -u
cd "$(dirname "$0")"

COOLDOWN="${COOLDOWN:-300}"          # 5 min between runs
DRY_RUN="${DRY_RUN:-0}"
DATA=input/pod5/kvar_100
LOGDIR=logs_night3
PROGRESS="$LOGDIR/night3_progress.txt"
P_CORES="0-7"
E_CORES="8-15"
BENCH_FAST="$PWD/dorado_bench/rtx3050_fast.csv"
BENCH_HAC="$PWD/dorado_bench/rtx3050_hac.csv"
export KEEP_DATA=0                   # delete FASTQ/BAM after each batch (results are kept)
export DORADO_MODELS_DIR="${DORADO_MODELS_DIR:-$PWD/models}"   # sudo drops conda variables

if [ "$DRY_RUN" != "1" ] && [ "$(id -u)" -ne 0 ]; then
    echo "Run with: sudo env \"PATH=\$PATH\" systemd-inhibit --what=sleep:idle bash night3.sh"
    exit 1
fi
command -v dorado > /dev/null || { echo "dorado not on PATH (use sudo env \"PATH=\$PATH\" ...)"; exit 1; }
for f in "$BENCH_FAST" "$BENCH_HAC"; do
    [ -s "$f" ] || { echo "saved Dorado benchmark missing: $f"; exit 1; }
done
ls "$DORADO_MODELS_DIR"/*fast* "$DORADO_MODELS_DIR"/*hac* > /dev/null 2>&1 \
    || { echo "fast and hac models not found in $DORADO_MODELS_DIR"; exit 1; }
FREE_GB=$(df -BG --output=avail . | tail -n 1 | tr -dc '0-9')
[ "${FREE_GB:-0}" -ge 10 ] || { echo "less than 10 GB free on this disk, stopping"; exit 1; }

mkdir -p "$LOGDIR"
N=0; TOTAL=21

note() { echo "$(date '+%F %T')  $*" | tee -a "$PROGRESS"; }

pause() {
    [ "$DRY_RUN" = "1" ] && return
    note "cool-down ${COOLDOWN}s"
    sleep "$COOLDOWN"
}

# run <label> [VAR=val ...] -- <run_benchmark args>
# Adds the saved Dorado benchmark for the model in use (hac if "-m hac" is given, else fast).
run() {
    local label=$1; shift
    local envs=()
    while [ "$1" != "--" ]; do envs+=("$1"); shift; done
    shift
    local bench=$BENCH_FAST a
    for a in "$@"; do [ "$a" = "hac" ] && bench=$BENCH_HAC; done
    envs+=("DORADO_EXTRA=--batchsize-benchmarks-file $bench")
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
    grep -E 'Makespan|Keeps up|Latency arrival|finished per minute' "$LOGDIR/$label.log" | tail -n 4 >> "$PROGRESS"
}

note "night3 started on $(hostname), dorado $(dorado --version 2>&1 | tail -n 1), ${FREE_GB} GB free"

PIN_BC_P="LIMIT_basecall_CPUS=$P_CORES LIMIT_qc_CPUS=$E_CORES LIMIT_align_CPUS=$E_CORES LIMIT_classify_CPUS=$E_CORES LIMIT_index_CPUS=$E_CORES"
PIN_BC_E="LIMIT_basecall_CPUS=$E_CORES LIMIT_qc_CPUS=$P_CORES LIMIT_align_CPUS=$P_CORES LIMIT_classify_CPUS=$P_CORES LIMIT_index_CPUS=$P_CORES"
PIPE_ON_P="LIMIT_basecall_CPUS=$P_CORES LIMIT_qc_CPUS=$P_CORES LIMIT_align_CPUS=$P_CORES LIMIT_classify_CPUS=$P_CORES LIMIT_index_CPUS=$P_CORES"
BG="stress-ng --cpu 8 --metrics-brief"
BGMEM="stress-ng --vm 1 --vm-bytes 40% --metrics-brief"

# ── A. Capacity with the saved benchmark (compare with night 1) ──────────────
run warmup_fast_benchfile -- -i input/pod5/warmup_kvar -b 1
pause
for r in 1 2 3; do
    run laptop_bf_seq_fast_r$r -- -i "$DATA" -b 1
    pause
done
run laptop_bf_seq_fast_b2 -- -i "$DATA" -b 2
pause
run laptop_bf_seq_fast_b5 -- -i "$DATA" -b 5
pause
run laptop_bf_seq_hac -- -i "$DATA" -b 1 -m hac
pause

# ── B. Streaming rates (6.5 s and 4 s failed on night 1) ─────────────────────
for r in 1 2; do
    run laptop_bf_stream_a6.5_r$r -- -i "$DATA" -b 1 -A 6.5 -P
    pause
done
for r in 1 2; do
    run laptop_bf_stream_a4_r$r -- -i "$DATA" -b 1 -A 4 -P
    pause
done
run laptop_bf_stream_a3 -- -i "$DATA" -b 1 -A 3 -P
pause
run laptop_bf_stream_a12_hac -- -i "$DATA" -b 1 -A 12 -P -m hac
pause

# ── C. Background programs at 4 s (no cgroups) ───────────────────────────────
run laptop_bf_stream_a4_bgcpu8 -- -i "$DATA" -b 1 -A 4 -P -B "$BG"
pause
run laptop_bf_stream_a4_bgmem -- -i "$DATA" -b 1 -A 4 -P -B "$BGMEM"
pause

# ── D. Core placement at 4 s (cgroups; pinned runs use 8 threads for 8 CPUs) ─
run laptop_bf_stream_a4_cg -- -i "$DATA" -b 1 -A 4 -P -g
pause
# shellcheck disable=SC2086
run laptop_bf_stream_a4_cg_bcP_anE $PIN_BC_P -- -i "$DATA" -b 1 -A 4 -P -g -t 8
pause
# shellcheck disable=SC2086
run laptop_bf_stream_a4_cg_bcE_anP $PIN_BC_E -- -i "$DATA" -b 1 -A 4 -P -g -t 8
pause

# ── E. Containing the CPU-heavy background program at 4 s ────────────────────
run laptop_bf_stream_a4_bgcpu8_cg -- -i "$DATA" -b 1 -A 4 -P -g -B "$BG"
pause
# shellcheck disable=SC2086
run laptop_bf_stream_a4_bgcpu8_cg_bgE LIMIT_background_CPUS=$E_CORES $PIPE_ON_P \
    -- -i "$DATA" -b 1 -A 4 -P -g -t 8 -B "$BG"
pause
run laptop_bf_stream_a4_bgcpu8_cg_bgcap4 "LIMIT_background_CPU_MAX=400000 100000" \
    -- -i "$DATA" -b 1 -A 4 -P -g -B "$BG"

note "night3 finished, $(df -BG --output=avail . | tail -n 1 | tr -dc '0-9') GB free"

# Give the results back to the normal user (the script ran as root)
if [ "$DRY_RUN" != "1" ] && [ -n "${SUDO_USER:-}" ]; then
    chown -R "$SUDO_USER": output "$LOGDIR" models dorado_bench 2> /dev/null
fi

#!/usr/bin/env bash
# night4.sh: stage-level tests on the laptop (pipeline v3.2, saved Dorado benchmark).
#
# Night 3 showed that every queue builds up before basecalling, even at 4 s, and that
# basecalling (a GPU stage) slows down when the CPU is busy. Night 4 asks which stage
# causes what:
#   A. the analysis stages alone (FASTQ input, no basecalling)
#   B. the 4 s rate with stages removed (-S) or run side by side (-C)
#   C. repeats of night 3's core-placement runs
#   D. the best fixed settings combined (placement + cap + 2-file batches)
#   E. hardware counters per stage (perf): with and without a CPU-heavy neighbour
#
# Laptop: i5-12500H. CPUs 0-7 = 4 performance cores (2 threads each), 8-15 = 8 efficiency cores.
# Needs root (cgroups, perf). Start:
#   cd ~/fyp/nanopore_pipeline
#   sudo env "PATH=$PATH" systemd-inhibit --what=sleep:idle bash night4.sh
# Dry run: DRY_RUN=1 bash night4.sh
set -u
cd "$(dirname "$0")"

COOLDOWN="${COOLDOWN:-300}"
DRY_RUN="${DRY_RUN:-0}"
DATA=input/pod5/kvar_100
FQ=input/fastq/kvar_100_fast          # made for the Pi runs (fast model, 1 FASTQ per POD5)
LOGDIR=logs_night4
PROGRESS="$LOGDIR/night4_progress.txt"
P_CORES="0-7"
E_CORES="8-15"
export KEEP_DATA=0
export DORADO_MODELS_DIR="${DORADO_MODELS_DIR:-$PWD/models}"   # sudo drops conda variables
# run_benchmark.sh v3.2 finds the saved Dorado benchmark in dorado_bench/ by itself

if [ "$DRY_RUN" != "1" ] && [ "$(id -u)" -ne 0 ]; then
    echo "Run with: sudo env \"PATH=\$PATH\" systemd-inhibit --what=sleep:idle bash night4.sh"
    exit 1
fi
grep -q 'make_dorado_benchmark' scripts/run_benchmark.sh \
    || { echo "scripts/run_benchmark.sh is older than v3.2: update the pipeline first"; exit 1; }
command -v dorado > /dev/null || { echo "dorado not on PATH (use sudo env \"PATH=\$PATH\" ...)"; exit 1; }
ls dorado_bench/*.csv > /dev/null 2>&1 || { echo "no saved Dorado benchmark in dorado_bench/ (scripts/make_dorado_benchmark.sh)"; exit 1; }
FREE_GB=$(df -BG --output=avail . | tail -n 1 | tr -dc '0-9')
[ "${FREE_GB:-0}" -ge 10 ] || { echo "less than 10 GB free on this disk, stopping"; exit 1; }
HAVE_FQ=true
[ "$(ls "$FQ"/*.fastq 2> /dev/null | wc -l)" -eq 100 ] || HAVE_FQ=false

mkdir -p "$LOGDIR"
N=0; TOTAL=16; $HAVE_FQ || TOTAL=13

note() { echo "$(date '+%F %T')  $*" | tee -a "$PROGRESS"; }
pause() { [ "$DRY_RUN" = "1" ] && return; note "cool-down ${COOLDOWN}s"; sleep "$COOLDOWN"; }

# run <label> [VAR=val ...] -- <run_benchmark args>
run() {
    local label=$1; shift
    local envs=()
    while [ "$1" != "--" ]; do envs+=("$1"); shift; done
    shift
    N=$((N + 1))
    local cmd=(env ${envs[@]+"${envs[@]}"} bash scripts/run_benchmark.sh "$@" -l "$label")
    note "[$N/$TOTAL] start $label"
    note "        ${cmd[*]}"
    [ "$DRY_RUN" = "1" ] && return
    if "${cmd[@]}" > "$LOGDIR/$label.log" 2>&1; then
        note "[$N/$TOTAL] ok    $label"
    else
        note "[$N/$TOTAL] FAILED $label (exit $?), see $LOGDIR/$label.log"
    fi
    grep -E 'Makespan|Keeps up|Latency arrival|finished per minute' "$LOGDIR/$label.log" | tail -n 4 >> "$PROGRESS"
}

BC_P="LIMIT_basecall_CPUS=$P_CORES LIMIT_qc_CPUS=$E_CORES LIMIT_align_CPUS=$E_CORES LIMIT_classify_CPUS=$E_CORES LIMIT_index_CPUS=$E_CORES"
BC_E="LIMIT_basecall_CPUS=$E_CORES LIMIT_qc_CPUS=$P_CORES LIMIT_align_CPUS=$P_CORES LIMIT_classify_CPUS=$P_CORES LIMIT_index_CPUS=$P_CORES"
BG="stress-ng --cpu 8 --metrics-brief"
CAP4="LIMIT_background_CPU_MAX=400000 100000"

note "night4 started on $(hostname), dorado $(dorado --version 2>&1 | tail -n 1), ${FREE_GB} GB free"

# ── A. Analysis stages alone (no basecalling; same input as the Pi) ──────────
if $HAVE_FQ; then
    run laptop_s4_fq_seq -- -q "$FQ" -b 1
    pause
    run laptop_s4_fq_stream_a1 -- -q "$FQ" -b 1 -A 1
    pause
    run laptop_s4_fq_stream_a1_bgcpu8 -- -q "$FQ" -b 1 -A 1 -B "$BG"
    pause
else
    note "skipping part A: $FQ does not hold the 100 FASTQ files"
fi

# ── B. Which stage slows basecalling? 4 s rate (compare night 3 a4: 14.55-14.59/min) ──
run laptop_s4_a4_noalign_noclassify -- -i "$DATA" -b 1 -A 4 -P -S align,classify
pause
run laptop_s4_a4_noclassify -- -i "$DATA" -b 1 -A 4 -P -S classify
pause
run laptop_s4_a4_noalign -- -i "$DATA" -b 1 -A 4 -P -S align
pause
run laptop_s4_a4_conc -- -i "$DATA" -b 1 -A 4 -P -C
pause

# ── C. Repeats of night 3's placement runs (cgroups) ─────────────────────────
run laptop_s4_a4_cg_r2 -- -i "$DATA" -b 1 -A 4 -P -g
pause
# shellcheck disable=SC2086
run laptop_s4_a4_cg_bcP_anE_r2 $BC_P -- -i "$DATA" -b 1 -A 4 -P -g -t 8
pause
# shellcheck disable=SC2086
run laptop_s4_a4_cg_bcE_anP_r2 $BC_E -- -i "$DATA" -b 1 -A 4 -P -g -t 8
pause

# ── D. Best fixed settings combined ──────────────────────────────────────────
# D1: 4 s + CPU stress, basecalling on performance cores AND the stress capped at 4 CPUs
# shellcheck disable=SC2086
run laptop_s4_a4_bgcpu8_cg_bcP_cap4 $BC_P "$CAP4" -- -i "$DATA" -b 1 -A 4 -P -g -t 8 -B "$BG"
pause
# D2-D4: same data rate as 4 s, sent as 2 files every 8 s
run laptop_s4_b2_a8_cg -- -i "$DATA" -b 2 -A 8 -P -g
pause
# shellcheck disable=SC2086
run laptop_s4_b2_a8_cg_bcP $BC_P -- -i "$DATA" -b 2 -A 8 -P -g -t 8
pause
# shellcheck disable=SC2086
run laptop_s4_b2_a8_bgcpu8_cg_bcP_cap4 $BC_P "$CAP4" -- -i "$DATA" -b 2 -A 8 -P -g -t 8 -B "$BG"
pause

# ── E. Hardware counters per stage (IPC, cache misses) ───────────────────────
run laptop_s4_a6.5_perf -- -i "$DATA" -b 1 -A 6.5 -P -p
pause
run laptop_s4_a4_bgcpu8_perf -- -i "$DATA" -b 1 -A 4 -P -p -B "$BG"

note "night4 finished, $(df -BG --output=avail . | tail -n 1 | tr -dc '0-9') GB free"
if [ "$DRY_RUN" != "1" ]; then
    bash scripts/summarize_runs.sh 'laptop_s4_' > "$LOGDIR/night4_results.tsv"
    note "results table: $LOGDIR/night4_results.tsv"
    [ -n "${SUDO_USER:-}" ] && chown -R "$SUDO_USER": output "$LOGDIR" models dorado_bench 2> /dev/null
fi

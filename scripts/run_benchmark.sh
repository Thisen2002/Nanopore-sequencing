#!/usr/bin/env bash
# =============================================================================
# run_benchmark.sh — Nanopore pipeline benchmark for workload-aware Linux
# resource allocation (Group 13 FYP). Pipeline version 3.
#
# Version 3 adds streaming: batches can arrive over time like a sequencer's
# output (-A), finished basecalls wait in a real queue for analysis workers
# (-P, -W), and every batch's arrival, start, finish, queue wait and latency
# are recorded (events.tsv, queue_timeline.tsv). Monitors can be switched off
# (-M) to measure their overhead (scripts/measure_overhead.sh).
#
# Pipeline (each stage is timed and profiled separately, per batch):
#
#   POD5 ─► 1 basecall (Dorado) ─► 2 qc (seqkit filter) ─┬─► 3 align (minimap2 + samtools)
#                                                         └─► 4 classify (Kraken2)
#   FASTQ mode (-q) starts at stage 2, for devices Dorado does not support
#   (e.g. Raspberry Pi: Dorado's Linux ARM builds target NVIDIA Jetson/DGX only).
#
#   Every run is the full pipeline: a reference and a Kraken2 database are
#   required (found automatically in input/reference/ and db/ if -r/-k are not
#   given). A stage is left out only on purpose with -S, and that is recorded.
#
# What changed from the NanoGO version:
#   * No NanoGO wrapper or patches: tools are called directly, nothing is interactive.
#   * Dorado device and model (fast/hac/sup or a model path) are arguments.
#   * Alignment (minimap2) and classification (Kraken2) stages added; BLAST,
#     NanoPlot and Porechop removed (Dorado trims adapters itself).
#   * Batches + pipelined mode (-P): basecalling of batch n+1 overlaps with the
#     analysis of batch n, so stage interference can actually be measured.
#   * Every input file is processed (the old script only used the first FASTQ).
#   * Per-stage PSI, disk I/O and page faults come from counters read at the
#     start and end of each stage, not from whole-run logs (the old iostat and
#     vmstat numbers were identical for every stage, and gawk-only awk code
#     returned NA on Raspberry Pi OS, which ships mawk).
#   * Optional: each stage in its own cgroup v2 (-g) for per-stage PSI, memory
#     peak and I/O, plus fixed limits per stage (the "fixed allocation" baseline).
#   * Optional: perf counters (-p), background load (-B), energy via RAPL (x86).
#   * Quality/accuracy per batch (reads kept, mean Q, % mapped, % classified).
#
# Requirements: bash 4.4+, GNU time (/usr/bin/time), seqkit, minimap2, samtools,
#   kraken2, and dorado in POD5 mode.
#   Optional: perf, sysstat (mpstat/iostat), nvidia-smi.
#   conda install -c conda-forge -c bioconda seqkit minimap2 samtools kraken2
#   sudo apt install time sysstat linux-perf   (Pi OS: linux-perf; Ubuntu: linux-tools-generic)
#
# Run ./run_benchmark.sh -h for options. Examples are at the end of the help text.
# =============================================================================

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PIPELINE_VERSION="$(cat "$REPO_ROOT/VERSION" 2> /dev/null || echo 3)"

# ── Defaults ─────────────────────────────────────────────────────────────────
POD5_DIR="$REPO_ROOT/input/pod5"
FASTQ_DIR=""
REFERENCE=""
KRAKEN_DB=""
SKIP_STAGES=""
MODEL="fast"
DEVICE="auto"
THREADS="$(nproc)"
BATCH_FILES=0
PIPELINED=false
ARRIVAL=0
WORKERS=1
MONITORS=true
CONCURRENT_DOWNSTREAM=false
USE_CGROUPS=false
USE_PERF=false
BG_CMD=""
OUT_ROOT="$REPO_ROOT/output"
LABEL=""

# Tunables via environment variables
QC_MIN_LEN="${QC_MIN_LEN:-200}"            # minimum read length kept by QC
QC_MIN_Q="${QC_MIN_Q:-10}"                 # minimum mean read quality kept by QC
MINIMAP2_PRESET="${MINIMAP2_PRESET:-map-ont}"
SAMPLE_INTERVAL="${SAMPLE_INTERVAL:-1}"    # seconds between monitor samples
KEEP_DATA="${KEEP_DATA:-1}"                # 0 = delete FASTQ/BAM after each batch (saves SD-card space)
DROP_CACHES="${DROP_CACHES:-0}"            # 1 = drop the page cache before the run (root)
DORADO_MODELS_DIR="${DORADO_MODELS_DIR:-}" # pre-downloaded models, so downloads are not timed
DORADO_EXTRA="${DORADO_EXTRA:-}"           # extra dorado basecaller arguments
BG_FREEZE="${BG_FREEZE:-}"                  # freeze the -B program: always | queue:N | cycle:ON:OFF (needs -g)
DORADO_BENCH_DIR="${DORADO_BENCH_DIR:-$REPO_ROOT/dorado_bench}"  # saved GPU batch-size benchmarks (*.csv)
KRAKEN_EXTRA="${KRAKEN_EXTRA:-}"           # e.g. "--memory-mapping" on low-RAM devices
PERF_EVENTS="${PERF_EVENTS:-task-clock,cycles,instructions,cache-references,cache-misses}"
CG_ROOT="${CG_ROOT:-/sys/fs/cgroup}"      # cgroup v2 mount point
QUEUE_MIN_WAIT="${QUEUE_MIN_WAIT:-0.25}"  # shorter waits are not counted as queueing

usage() {
    cat <<EOF
Usage: $0 [options]

Input (choose one):
  -i DIR     POD5 directory, searched recursively (default: input/pod5)
  -q DIR     FASTQ directory (.fastq/.fq, optionally .gz): skip basecalling

Stages (the full pipeline runs by default):
  -r FILE    Reference FASTA (.fa/.fasta/.fna, optionally .gz) or minimap2 index (.mmi)
             default: the only reference in input/reference/
  -k DIR     Kraken2 database folder (hash.k2d, opts.k2d, taxo.k2d)
             default: the only database folder in db/
  -S LIST    Skip stages on purpose: align | classify | align,classify
             (for debugging or stage-contribution experiments; recorded in the run)
  -m MODEL   Dorado model: fast | hac | sup | path to a model (default: fast)
  -d DEV     Dorado device: auto | cpu | cuda:all | cuda:0 ... (default: auto)
  -t N       Threads for each CPU stage (default: all cores, $THREADS)

Workload shape:
  -b N       Files per batch; 0 = all files in one batch (default: 0)
  -A SEC     Streaming: a new batch arrives every SEC seconds, like a sequencer
             writing files during a run (default 0 = all batches available at the start)
  -P         Overlap stages: basecalling never waits for analysis; basecalled batches
             wait in a queue that analysis workers take from (without -P, each batch
             goes through every stage before the next one starts)
  -W N       Analysis workers taking batches from the queue at once (default 1; with -P)
  -C         Run alignment and classification of a batch at the same time
  -B "CMD"   Background load for the whole run, e.g. "stress-ng --cpu 2 --metrics-brief"

Measurement:
  -g         Run each stage in its own cgroup v2 (needs root). Adds per-stage
             PSI, memory peak, CPU and I/O, and applies LIMIT_* variables:
               LIMIT_<stage>_CPUS="0-1"   LIMIT_<stage>_CPU_MAX="200000 100000"
               LIMIT_<stage>_MEM_MAX="2G" LIMIT_<stage>_IO_WEIGHT="100"
               LIMIT_<stage>_CPU_WEIGHT="10" (1-10000, default 100: share, not cap)
               LIMIT_<stage>_MEM_HIGH="1G" (memory.high: reclaim and slow down above it)
             BG_FREEZE (with -g and -B) freezes the background program (cgroup.freeze):
               always = for the whole run; queue:N = while N or more batches wait
               (unfrozen when none wait); cycle:ON:OFF = frozen ON s, then running OFF s
               LIMIT_<stage>_IO_MAX="259:0 rbps=50000000 wbps=50000000" (whole disk MAJ:MIN)
             <stage> = basecall | qc | align | classify | index | background
             Without cgroups, WRAP_<stage>="<command prefix>" runs a stage under
             any launcher, e.g. WRAP_basecall="taskset -c 0-7",
             WRAP_align="nice -n 10", WRAP_classify="chrt -b 0", "ionice -c 3"
             (background: put the prefix in -B instead)
  -p         Record perf counters (IPC, cache-miss %) per stage
  -M         Monitors off (no per-second sampler, mpstat, iostat, nvidia-smi):
             only for measuring monitoring overhead (scripts/measure_overhead.sh)
  -o DIR     Output root (default: output)
  -l LABEL   Label stored with the run, e.g. pi5_fast_pipelined_bg2

Environment: QC_MIN_LEN QC_MIN_Q MINIMAP2_PRESET SAMPLE_INTERVAL KEEP_DATA DATA_ROOT BG_FREEZE
             DROP_CACHES DORADO_MODELS_DIR DORADO_EXTRA DORADO_BENCH_DIR KRAKEN_EXTRA PERF_EVENTS CG_ROOT
             QUEUE_MIN_WAIT

Examples:
  # GPU server: 2 POD5 files per batch, pipelined, hac model (reference and DB from the repo folders)
  $0 -i input/pod5/split_8 -b 2 -P -m hac -l server_hac

  # Streaming: one batch (1 file) arrives every 60 s, overlapped stages, 1 analysis worker
  $0 -i input/pod5/split_24 -b 1 -A 60 -P -C -l server_stream60

  # Jetson: same, GPU basecalling
  $0 -i input/pod5/split_8 -b 2 -P -m fast -d cuda:all -l jetson_fast

  # Raspberry Pi from FASTQ, each stage in a cgroup, 2 cores for alignment, background load
  sudo env "PATH=\$PATH" LIMIT_align_CPUS=2-3 $0 -q input/fastq/server_fast -b 2 -C -g \\
       -B "stress-ng --cpu 1 --metrics-brief" -l pi5_fixed

  # Explicit files, and a deliberate run without classification
  $0 -i input/pod5/split_8 -b 2 -r input/reference/NC_001474.2.fasta -S classify -l no_classify
EOF
    exit "${1:-0}"
}

while getopts "i:q:r:k:S:m:d:t:b:A:W:B:o:l:PCgpMh" opt; do
    case $opt in
        i) POD5_DIR="$OPTARG" ;;
        q) FASTQ_DIR="$OPTARG" ;;
        r) REFERENCE="$OPTARG" ;;
        k) KRAKEN_DB="$OPTARG" ;;
        S) SKIP_STAGES="$OPTARG" ;;
        m) MODEL="$OPTARG" ;;
        d) DEVICE="$OPTARG" ;;
        t) THREADS="$OPTARG" ;;
        b) BATCH_FILES="$OPTARG" ;;
        A) ARRIVAL="$OPTARG" ;;
        W) WORKERS="$OPTARG" ;;
        M) MONITORS=false ;;
        B) BG_CMD="$OPTARG" ;;
        o) OUT_ROOT="$OPTARG" ;;
        l) LABEL="$OPTARG" ;;
        P) PIPELINED=true ;;
        C) CONCURRENT_DOWNSTREAM=true ;;
        g) USE_CGROUPS=true ;;
        p) USE_PERF=true ;;
        h) usage 0 ;;
        *) usage 1 ;;
    esac
done

# ── Helpers ──────────────────────────────────────────────────────────────────
log()  { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
warn() { printf '[%s] WARN: %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$(date +%H:%M:%S)" "$*" >&2; exit 1; }
now()  { date +%s.%N; }
q()    { printf '%q' "$1"; }
need() { command -v "$1" > /dev/null || die "$1 not found in PATH ($2)"; }
abspath() { (cd "$(dirname "$1")" && printf '%s/%s\n' "$(pwd)" "$(basename "$1")"); }

# ── Validate options and tools ───────────────────────────────────────────────
[[ "$THREADS" =~ ^[1-9][0-9]*$ ]]   || die "-t must be a positive integer"
[[ "$BATCH_FILES" =~ ^[0-9]+$ ]]    || die "-b must be 0 or a positive integer"
[[ "$ARRIVAL" =~ ^[0-9]+([.][0-9]+)?$ ]] || die "-A must be a number of seconds (e.g. 60 or 2.5)"
[[ "$WORKERS" =~ ^[1-9][0-9]*$ ]]   || die "-W must be a positive integer"
[ -x /usr/bin/time ] && /usr/bin/time --version 2>&1 | grep -q GNU \
    || die "GNU time is required at /usr/bin/time (sudo apt install time)"
need seqkit "QC stage"

if [ -n "$FASTQ_DIR" ]; then
    INPUT_MODE="fastq"
    [ -d "$FASTQ_DIR" ] || die "FASTQ directory not found: $FASTQ_DIR"
    INPUT_DIR="$(cd "$FASTQ_DIR" && pwd)"
    if $PIPELINED && [ "$WORKERS" -eq 1 ]; then
        warn "In FASTQ mode there is no basecalling to overlap: -P only matters with -W 2 or more"
    fi
else
    INPUT_MODE="pod5"
    [ -d "$POD5_DIR" ] || die "POD5 directory not found: $POD5_DIR"
    INPUT_DIR="$(cd "$POD5_DIR" && pwd)"
    need dorado "basecalling; on unsupported devices use -q with FASTQ input"
fi
# Stages skipped on purpose (-S)
SKIP_ALIGN=false; SKIP_CLASSIFY=false
IFS=',' read -r -a _skip <<< "$SKIP_STAGES"
for s in ${_skip[@]+"${_skip[@]}"}; do
    case $s in
        align) SKIP_ALIGN=true ;;
        classify) SKIP_CLASSIFY=true ;;
        *) die "-S accepts align and/or classify (comma-separated), not '$s'" ;;
    esac
done
SKIPPED="none"
$SKIP_ALIGN && SKIPPED="align"
$SKIP_CLASSIFY && SKIPPED="$([ "$SKIPPED" = none ] && echo classify || echo "$SKIPPED,classify")"

# Reference: given with -r, or the only one in input/reference/
if $SKIP_ALIGN; then
    [ -n "$REFERENCE" ] && warn "-S align: ignoring -r $REFERENCE"
    REFERENCE=""
else
    if [ -z "$REFERENCE" ]; then
        mapfile -t _cands < <(find "$REPO_ROOT/input/reference" -maxdepth 1 -type f \( -name '*.fa' -o -name '*.fasta' \
            -o -name '*.fna' -o -name '*.fa.gz' -o -name '*.fasta.gz' -o -name '*.fna.gz' -o -name '*.mmi' \) 2> /dev/null | sort)
        case ${#_cands[@]} in
            0) die "No reference found in input/reference/. Run: bash scripts/get_reference.sh (or pass -r FILE)" ;;
            1) REFERENCE="${_cands[0]}" ;;
            *) die "Several references in input/reference/; choose one with -r: $(printf '\n  %s' "${_cands[@]}")" ;;
        esac
    fi
    [ -f "$REFERENCE" ] || die "Reference not found: $REFERENCE"
    REFERENCE="$(abspath "$REFERENCE")"
    if [[ "$REFERENCE" != *.mmi ]]; then
        first=$( { [[ "$REFERENCE" == *.gz ]] && gzip -cd "$REFERENCE" || cat "$REFERENCE"; } 2> /dev/null | head -c 1)
        [ "$first" = ">" ] || die "Reference is not a FASTA file (it must start with '>'): $REFERENCE"
    fi
    need minimap2 "alignment stage"; need samtools "alignment stage"
fi

# Kraken2 database: given with -k, or the only one in db/
if $SKIP_CLASSIFY; then
    [ -n "$KRAKEN_DB" ] && warn "-S classify: ignoring -k $KRAKEN_DB"
    KRAKEN_DB=""
else
    if [ -z "$KRAKEN_DB" ]; then
        mapfile -t _cands < <(find "$REPO_ROOT/db" -maxdepth 2 -name hash.k2d -exec dirname {} \; 2> /dev/null | sort)
        case ${#_cands[@]} in
            0) die "No Kraken2 database found in db/. Run: bash scripts/get_reference.sh --kraken <URL> (or pass -k DIR)" ;;
            1) KRAKEN_DB="${_cands[0]}" ;;
            *) die "Several Kraken2 databases in db/; choose one with -k: $(printf '\n  %s' "${_cands[@]}")" ;;
        esac
    fi
    [ -d "$KRAKEN_DB" ] || die "Kraken2 database folder not found: $KRAKEN_DB"
    for f in hash.k2d opts.k2d taxo.k2d; do
        [ -f "$KRAKEN_DB/$f" ] || die "Kraken2 database is missing $f: $KRAKEN_DB"
    done
    KRAKEN_DB="$(cd "$KRAKEN_DB" && pwd)"
    need kraken2 "classification stage"
fi
if $CONCURRENT_DOWNSTREAM && { $SKIP_ALIGN || $SKIP_CLASSIFY; }; then
    warn "-C needs both alignment and classification; ignored because -S skips one"
    CONCURRENT_DOWNSTREAM=false
fi
if $USE_PERF; then
    need perf "-p"
    perf stat -e cycles -- true > /dev/null 2>&1 \
        || warn "perf cannot count cycles here (check /proc/sys/kernel/perf_event_paranoid); IPC may be NA"
fi
[ -d /proc/pressure ] || warn "/proc/pressure missing: PSI will be NA (Raspberry Pi OS: add psi=1 to /boot/firmware/cmdline.txt)"

HAS_GPU=false
if command -v nvidia-smi > /dev/null && nvidia-smi -L > /dev/null 2>&1; then HAS_GPU=true; fi
IS_JETSON=false
[ -f /etc/nv_tegra_release ] && IS_JETSON=true
if [ "$DEVICE" = "auto" ]; then
    # Jetson boards have an integrated CUDA GPU even where nvidia-smi is missing
    if $HAS_GPU || $IS_JETSON; then DEVICE="cuda:all"; else DEVICE="cpu"; fi
fi

# ── Saved Dorado batch-size benchmark ────────────────────────────────────────
# Without one, Dorado benchmarks the GPU at the start of EVERY basecall (each batch is a
# new Dorado process): ~2.5 s per batch on an RTX 3050 laptop GPU, minutes on some server
# GPUs. That time would be measured as basecalling. scripts/make_dorado_benchmark.sh saves
# the benchmark once per GPU and model; here it is picked up automatically.
DORADO_BENCH_FILE="none"
if [ "$INPUT_MODE" = "pod5" ] && [[ "$DEVICE" == cuda* ]]; then
    if [[ "$DORADO_EXTRA" == *batchsize-benchmarks-file* ]]; then
        DORADO_BENCH_FILE="given in DORADO_EXTRA"
    else
        gpu_name=""
        $HAS_GPU && gpu_name=$(nvidia-smi --query-gpu=name --format=csv,noheader 2> /dev/null | head -n 1)
        model_key="$(basename "$MODEL")"
        case $model_key in fast|hac|sup) model_key="_${model_key}@" ;; esac
        for f in "$DORADO_BENCH_DIR"/*.csv; do
            [ -s "$f" ] || continue
            if awk -F, -v g="$gpu_name" -v m="$model_key" \
                   '(g == "" || $1 == g) && index($2, m) {found = 1} END {exit !found}' "$f"; then
                DORADO_BENCH_FILE="$f"; break
            fi
        done
        if [ "$DORADO_BENCH_FILE" != "none" ]; then
            DORADO_EXTRA="${DORADO_EXTRA:+$DORADO_EXTRA }--batchsize-benchmarks-file $(q "$DORADO_BENCH_FILE")"
        else
            warn "No saved Dorado benchmark for GPU '${gpu_name:-unknown}' and model '$MODEL' in $DORADO_BENCH_DIR:"
            warn "  Dorado will benchmark the GPU at every basecall and that time counts as basecalling."
            warn "  Make one first: bash scripts/make_dorado_benchmark.sh -m $MODEL"
        fi
    fi
fi

# ── Collect inputs and build batches ─────────────────────────────────────────
if [ "$INPUT_MODE" = "pod5" ]; then
    mapfile -t FILES < <(find "$INPUT_DIR" -type f -name '*.pod5' | sort)
else
    mapfile -t FILES < <(find "$INPUT_DIR" -type f \( -name '*.fastq' -o -name '*.fq' \
                          -o -name '*.fastq.gz' -o -name '*.fq.gz' \) | sort)
fi
[ "${#FILES[@]}" -gt 0 ] || die "No $INPUT_MODE files found in $INPUT_DIR"
per_batch=$BATCH_FILES
[ "$per_batch" -eq 0 ] && per_batch=${#FILES[@]}
N_BATCHES=$(( (${#FILES[@]} + per_batch - 1) / per_batch ))
if $PIPELINED && [ "$N_BATCHES" -lt 2 ]; then
    warn "-P needs at least 2 batches (use -b, or split the input into more files); running sequentially"
    PIPELINED=false
fi
if ! $PIPELINED && [ "$WORKERS" -gt 1 ]; then
    warn "-W only applies with -P; using 1 analysis worker"
    WORKERS=1
fi
STREAMING=false
awk -v a="$ARRIVAL" 'BEGIN {exit !(a > 0)}' && STREAMING=true
if $STREAMING && [ "$N_BATCHES" -lt 20 ]; then
    warn "Only $N_BATCHES batches: latency percentiles (p95) need about 20 or more (use more files or a smaller -b)"
fi

# ── Run directories ──────────────────────────────────────────────────────────
mkdir -p "$OUT_ROOT"
OUT_ROOT="$(cd "$OUT_ROOT" && pwd)"
LABEL="$(printf '%s' "$LABEL" | tr -c 'A-Za-z0-9_.-' '_')"
RUN_ID="run_$(date +%Y%m%d_%H%M%S)${LABEL:+_$LABEL}"
RUNS_DIR="$OUT_ROOT/runs"
RUN_DIR="$RUNS_DIR/$RUN_ID"
DATA_DIR="$RUN_DIR/data"
[ -n "${DATA_ROOT:-}" ] && DATA_DIR="$DATA_ROOT/$RUN_ID"   # e.g. DATA_ROOT=/dev/shm/nanopore: working files in RAM
LOG_DIR="$RUN_DIR/logs"
MON_DIR="$RUN_DIR/monitor"
STAGES_TSV="$RUN_DIR/stages.tsv"
QUALITY_TSV="$RUN_DIR/quality.tsv"
EVENTS_TSV="$RUN_DIR/events.tsv"
QUEUE_TSV="$RUN_DIR/queue_timeline.tsv"
SUMMARY="$RUN_DIR/summary.txt"
RUN_INDEX="$RUNS_DIR/run_index.tsv"
mkdir -p "$DATA_DIR" "$LOG_DIR" "$MON_DIR"

BATCHES=()
for ((i = 0; i < N_BATCHES; i++)); do
    b=$(printf 'b%03d' $((i + 1)))
    BATCHES+=("$b")
    mkdir -p "$DATA_DIR/$b/input"
    for f in "${FILES[@]:i*per_batch:per_batch}"; do
        # Hard link (no copy, real file for Dorado); symlink if on another filesystem
        ln "$f" "$DATA_DIR/$b/input/" 2> /dev/null || ln -s "$f" "$DATA_DIR/$b/input/"
    done
done

STAGE_COLS="run_id batch stage start_s end_s wall_s exit cpu_s cpu_pct max_rss_mb vol_ctx invol_ctx major_faults minor_faults fs_read_mb fs_write_mb sys_psi_cpu_some sys_psi_mem_some sys_psi_mem_full sys_psi_io_some sys_psi_io_full cg_cpu_s cg_mem_peak_mb cg_io_read_mb cg_io_write_mb cg_psi_cpu_some cg_psi_mem_some cg_psi_mem_full cg_psi_io_some cg_psi_io_full ipc cache_miss_pct temp_max_c freq_avg_mhz swap_max_mb mem_avail_min_mb gpu_util_avg gpu_mem_max_mb energy_j"
echo "$STAGE_COLS" | tr ' ' '\t' > "$STAGES_TSV"
printf 'run_id\tbatch\traw_reads\traw_bases\tpass_reads\tpass_bases\tpass_avg_qual\tpass_n50\tpct_mapped\tpct_classified\n' > "$QUALITY_TSV"

# ── Run configuration (everything needed to reproduce or compare runs) ───────
tool_version() { command -v "$1" > /dev/null && { "$@" 2>&1 | grep -m1 -E '[0-9]+\.[0-9]+' ; } || echo "not installed"; }
{
    echo "run_id            $RUN_ID"
    echo "date              $(date '+%Y-%m-%d %H:%M:%S %z')"
    echo "host              $(hostname)"
    echo "kernel            $(uname -r) ($(uname -m))"
    echo "cpu               $(lscpu 2> /dev/null | awk -F: '/Model name/ {sub(/^ +/, "", $2); print $2; exit}')"
    echo "cores             $(nproc)"
    echo "ram               $(free -m | awk '/^Mem:/ {print $2 " MB"}')"
    echo "governor          $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2> /dev/null || echo NA)"
    echo "gpu               $($HAS_GPU && nvidia-smi --query-gpu=name,memory.total --format=csv,noheader | paste -sd ';' || echo none)"
    echo "psi               $([ -d /proc/pressure ] && echo yes || echo no)"
    echo "perf_paranoid     $(cat /proc/sys/kernel/perf_event_paranoid 2> /dev/null || echo NA)"
    echo "input_mode        $INPUT_MODE"
    echo "input_dir         $INPUT_DIR (${#FILES[@]} files)"
    echo "batches           $N_BATCHES x up to $per_batch files"
    echo "pipeline_version  $PIPELINE_VERSION"
    echo "pipelined         $PIPELINED (analysis workers: $WORKERS)"
    echo "arrival_interval  $($STREAMING && echo "$ARRIVAL s per batch (streaming)" || echo "0 (all batches available at start)")"
    echo "monitors          $MONITORS"
    echo "concurrent_down   $CONCURRENT_DOWNSTREAM"
    echo "model / device    $MODEL / $DEVICE"
    echo "threads           $THREADS"
    echo "reference         ${REFERENCE:-none}"
    echo "kraken_db         ${KRAKEN_DB:-none}"
    echo "skipped_stages    $SKIPPED"
    echo "qc                min_len=$QC_MIN_LEN min_q=$QC_MIN_Q"
    echo "background        ${BG_CMD:-none}"
    echo "cgroups / perf    $USE_CGROUPS / $USE_PERF"
    echo "dorado            $(tool_version dorado --version)"
    echo "dorado_benchmark  $DORADO_BENCH_FILE"
    echo "seqkit            $(tool_version seqkit version)"
    echo "minimap2          $(tool_version minimap2 --version)"
    echo "samtools          $(tool_version samtools --version)"
    echo "kraken2           $(tool_version kraken2 --version)"
    env | grep -E '^(LIMIT_|WRAP_|DATA_ROOT|BG_FREEZE|QC_|MINIMAP2_|KEEP_DATA|DROP_CACHES|DORADO_|KRAKEN_|PERF_EVENTS|SAMPLE_INTERVAL)' | sort | sed 's/^/env               /'
} > "$RUN_DIR/config.txt"

# ── cgroup v2 setup ──────────────────────────────────────────────────────────
CG_RUN=""
if $USE_CGROUPS; then
    [ -f "$CG_ROOT/cgroup.controllers" ] || die "-g needs cgroup v2 mounted at $CG_ROOT (set CG_ROOT)"
    [ "$(id -u)" -eq 0 ] || die "-g needs root: sudo env \"PATH=\$PATH\" $0 ..."
    CG_PARENT="$CG_ROOT/nanobench"
    CG_RUN="$CG_PARENT/$RUN_ID"
    mkdir -p "$CG_RUN" || die "cannot create $CG_RUN"
    for dir in "$CG_ROOT" "$CG_PARENT" "$CG_RUN"; do
        for c in cpu cpuset memory io; do
            echo "+$c" > "$dir/cgroup.subtree_control" 2> /dev/null || true
        done
    done
    echo "cgroup_ctrl       $(cat "$CG_RUN/cgroup.subtree_control")" >> "$RUN_DIR/config.txt"
fi

cg_apply_limits() {  # <cgroup dir> <stage>
    local cg=$1 stage=$2 var val file
    for pair in CPUS:cpuset.cpus CPU_MAX:cpu.max CPU_WEIGHT:cpu.weight MEM_MAX:memory.max MEM_HIGH:memory.high IO_WEIGHT:io.weight IO_MAX:io.max; do
        var="LIMIT_${stage}_${pair%%:*}"; file="${pair#*:}"
        val="${!var:-}"
        [ -n "$val" ] || continue
        echo "$val" > "$cg/$file" 2> /dev/null || warn "could not set $file=$val for $stage"
    done
}

psi_totals() {  # <cpu file> <mem file> <io file> -> cpu_some mem_some mem_full io_some io_full (µs)
    if [ -r "$1" ] && [ -r "$2" ] && [ -r "$3" ]; then
        awk 'FNR == 1 {f++}
             {for (i = 2; i <= NF; i++) if ($i ~ /^total=/) t[f ":" $1] = substr($i, 7)}
             END {printf "%s %s %s %s %s\n", v(t["1:some"]), v(t["2:some"]), v(t["2:full"]), v(t["3:some"]), v(t["3:full"])}
             function v(x) {return x == "" ? "NA" : x}' "$1" "$2" "$3"
    else
        echo "NA NA NA NA NA"
    fi
}
sys_psi() { psi_totals /proc/pressure/cpu /proc/pressure/memory /proc/pressure/io; }

psi_pct() {  # "<start totals>" "<end totals>" <wall_s> -> five stall percentages
    awk -v a="$1" -v b="$2" -v w="$3" 'BEGIN {
        n = split(a, s, " "); split(b, e, " "); out = ""
        for (i = 1; i <= 5; i++) {
            if (s[i] == "NA" || e[i] == "NA" || w <= 0) x = "NA"
            else x = sprintf("%.2f", (e[i] - s[i]) / (w * 1e6) * 100)
            out = out (i > 1 ? " " : "") x
        }
        print out }'
}

cg_read() {  # <cgroup dir> <wall_s> -> cpu_s mem_peak_mb io_read_mb io_write_mb + five PSI %
    local cg=$1 w=$2 cpu peak io
    cpu=$(awk '/^usage_usec/ {printf "%.2f", $2 / 1e6}' "$cg/cpu.stat" 2> /dev/null)
    peak=$(awk '{printf "%.0f", $1 / 1048576}' "$cg/memory.peak" 2> /dev/null)
    io=$(awk '{for (i = 2; i <= NF; i++) {split($i, kv, "="); if (kv[1] == "rbytes") r += kv[2]; if (kv[1] == "wbytes") wr += kv[2]}}
              END {printf "%.1f %.1f", r / 1048576, wr / 1048576}' "$cg/io.stat" 2> /dev/null)
    echo "${cpu:-NA} ${peak:-NA} ${io:-NA NA} $(psi_pct "0 0 0 0 0" "$(psi_totals "$cg/cpu.pressure" "$cg/memory.pressure" "$cg/io.pressure")" "$w")"
}

rapl_uj() { cat /sys/class/powercap/intel-rapl:0/energy_uj 2> /dev/null || echo NA; }

# ── Monitors ─────────────────────────────────────────────────────────────────
SAMPLES="$MON_DIR/samples.tsv"
MON_PIDS=()
start_monitors() {
    echo -e "ts\ttemp_max_c\tfreq_avg_mhz\tswap_used_mb\tmem_avail_mb\tgpu_util_pct\tgpu_mem_mb" > "$SAMPLES"
    (
        trap 'exit 0' TERM
        while :; do
            temp=$(cat /sys/class/thermal/thermal_zone*/temp 2> /dev/null \
                   | awk '{v = $1; if (v > 1000) v /= 1000; if (v > m) m = v} END {if (NR) printf "%.1f", m; else printf "NA"}')
            freq=$(cat /sys/devices/system/cpu/cpu*/cpufreq/scaling_cur_freq 2> /dev/null \
                   | awk '{s += $1; n++} END {if (n) printf "%.0f", s / n / 1000; else printf "NA"}')
            mem=$(awk '/^SwapTotal:/ {t = $2} /^SwapFree:/ {f = $2} /^MemAvailable:/ {a = $2}
                       END {printf "%.0f\t%.0f", (t - f) / 1024, a / 1024}' /proc/meminfo)
            gpu="NA	NA"
            if $HAS_GPU; then
                gpu=$(nvidia-smi --query-gpu=utilization.gpu,memory.used --format=csv,noheader,nounits 2> /dev/null \
                      | awk -F', *' '{u += $1; m += $2} END {if (NR) printf "%.0f\t%.0f", u / NR, m; else printf "NA\tNA"}')
            fi
            printf '%s\t%s\t%s\t%s\t%s\n' "$(date +%s)" "$temp" "$freq" "$mem" "$gpu"
            sleep "$SAMPLE_INTERVAL"
        done
    ) >> "$SAMPLES" 2> /dev/null &
    MON_PIDS+=($!)
    # Raw per-core CPU and per-device I/O logs, kept for later analysis
    if command -v mpstat > /dev/null; then
        S_TIME_FORMAT=ISO mpstat -P ALL "$SAMPLE_INTERVAL" > "$MON_DIR/mpstat.log" 2>&1 & MON_PIDS+=($!)
    fi
    if command -v iostat > /dev/null; then
        S_TIME_FORMAT=ISO iostat -x -t "$SAMPLE_INTERVAL" > "$MON_DIR/iostat.log" 2>&1 & MON_PIDS+=($!)
    fi
}

window_stats() {  # <t_start> <t_end> -> temp_max freq_avg swap_max mem_avail_min gpu_util_avg gpu_mem_max
    [ -s "$SAMPLES" ] || { echo "NA NA NA NA NA NA"; return; }
    awk -F'\t' -v a="$1" -v b="$2" '
        BEGIN {lo = int(a); hi = int(b) + 1}
        NR == 1 || $1 < lo || $1 > hi {next}
        $2 != "NA" {if ($2 > t) t = $2; tn++}
        $3 != "NA" {fs += $3; fn++}
        $4 != "NA" {if ($4 > sw) sw = $4; sn++}
        $5 != "NA" {if (mn == "" || $5 < mn) mn = $5}
        $6 != "NA" {gu += $6; gn++}
        $7 != "NA" {if ($7 > gm) gm = $7; gmn++}
        END {
            printf "%s %s %s %s %s %s\n", tn ? t + 0 : "NA", fn ? sprintf("%.0f", fs / fn) : "NA",
                   sn ? sw + 0 : "NA", mn != "" ? mn : "NA", gn ? sprintf("%.1f", gu / gn) : "NA", gmn ? gm + 0 : "NA"
        }' "$SAMPLES"
}

# ── Background load ──────────────────────────────────────────────────────────
BG_PID=""; BG_T0=""; BG_CG=""
start_background() {
    [ -n "$BG_CMD" ] || return 0
    local enter=""
    if $USE_CGROUPS; then
        BG_CG="$CG_RUN/background"; mkdir -p "$BG_CG"; cg_apply_limits "$BG_CG" background
        enter="echo \$\$ > $(q "$BG_CG/cgroup.procs") || exit 125; "
    fi
    BG_T0=$(now)
    setsid bash -c "${enter}exec $BG_CMD" > "$MON_DIR/background.log" 2>&1 &
    BG_PID=$!
    log "Background load started (pid $BG_PID): $BG_CMD"
}

backlog() {  # batches waiting right now (for basecalling + for analysis)
    local arrived started ready an
    if $STREAMING; then
        arrived=$(awk -v t0="$STREAM_T0" -v a="$ARRIVAL" -v n="$(now)" -v N="$N_BATCHES" \
                  'BEGIN {k = int((n - t0) / a) + 1; if (k > N) k = N; if (k < 0) k = 0; print k}')
    else
        arrived=$N_BATCHES
    fi
    started=$(ls "$DATA_DIR"/*/.t_bc_start 2> /dev/null | wc -l)
    ready=$(ls "$DATA_DIR"/*/.t_ready 2> /dev/null | wc -l)
    an=$(ls "$DATA_DIR"/*/.t_an_start 2> /dev/null | wc -l)
    if [ "$INPUT_MODE" = "pod5" ]; then echo $(( arrived - started + ready - an )); else echo $(( arrived - an )); fi
}

FREEZER_PID=""
start_freezer() {
    [ -n "$BG_FREEZE" ] || return 0
    [ -n "${BG_CG:-}" ] || { warn "BG_FREEZE needs -g and -B: ignored"; return 0; }
    local f="$BG_CG/cgroup.freeze" flog="$MON_DIR/freeze.log"
    [ -w "$f" ] || { warn "cgroup.freeze not available: BG_FREEZE ignored"; return 0; }
    (
        st=0
        printf '%s\t0\n' "$(now)" > "$flog"
        setst() { [ "$1" = "$st" ] && return 0; echo "$1" > "$f"; st=$1; printf '%s\t%s\n' "$(now)" "$1" >> "$flog"; }
        trap 'echo 0 > "$f"; printf "%s\t0\n" "$(now)" >> "$flog"; exit 0' TERM
        case $BG_FREEZE in
            always)  setst 1; while :; do sleep 0.5; done ;;
            cycle:*) IFS=: read -r _ on off <<< "$BG_FREEZE"
                     while :; do setst 1; sleep "$on"; setst 0; sleep "$off"; done ;;
            queue:*) th=${BG_FREEZE#queue:}
                     while :; do
                         q=$(backlog)
                         if [ "$q" -ge "$th" ]; then setst 1; elif [ "$q" -le 0 ]; then setst 0; fi
                         sleep 0.5
                     done ;;
            *) echo "unknown BG_FREEZE=$BG_FREEZE" >&2 ;;
        esac
    ) &
    FREEZER_PID=$!
    log "Background freezing: $BG_FREEZE"
}
stop_freezer() {  # unfreeze first: a frozen program cannot react to the stop signal
    [ -n "$FREEZER_PID" ] || return 0
    kill -TERM "$FREEZER_PID" 2> /dev/null; wait "$FREEZER_PID" 2> /dev/null
    [ -n "${BG_CG:-}" ] && echo 0 > "$BG_CG/cgroup.freeze" 2> /dev/null
    FREEZER_PID=""
}
freeze_line() {
    [ -s "$MON_DIR/freeze.log" ] || return 0
    awk -F'\t' -v t1="$PIPE_T1" '
        NR == 1 {t0 = $1; last = $1; s = $2; next}
        {x = ($1 > t1 ? t1 : $1); if (s == 1) fr += x - last; if ($2 == 1 && s == 0) n++; last = x; s = $2}
        END {if (s == 1) fr += t1 - last; tot = t1 - t0
             printf "  Background frozen (BG_FREEZE):                   %.0f s of %.0f s (%.0f%%), %d times\n", fr, tot, (tot > 0 ? 100 * fr / tot : 0), n}' "$MON_DIR/freeze.log"
}

stop_background() {
    [ -n "$BG_PID" ] || return 0
    local t1 w cg="NA NA NA NA NA NA NA NA NA"
    t1=$(now); w=$(awk -v a="$BG_T0" -v b="$t1" 'BEGIN {printf "%.2f", b - a}')
    [ -n "$BG_CG" ] && cg=$(cg_read "$BG_CG" "$w")
    # SIGINT first: stress-ng and similar tools print their throughput metrics on SIGINT.
    # (Plain shell loops ignore SIGINT when started in the background, so SIGTERM follows.)
    kill -INT -- "-$BG_PID" 2> /dev/null
    for _ in 1 2 3 4; do kill -0 "$BG_PID" 2> /dev/null || break; sleep 0.5; done
    kill -TERM -- "-$BG_PID" 2> /dev/null
    wait "$BG_PID" 2> /dev/null
    emit_row "all" "background" "$BG_T0" "$t1" "$w" "NA" \
        "NA NA NA NA NA NA NA NA NA" "NA NA NA NA NA" "$cg" "NA NA" "$(window_stats "$BG_T0" "$t1")" "NA"
    [ -n "$BG_CG" ] && rmdir "$BG_CG" 2> /dev/null
    BG_PID=""
}

# ── Stage runner ─────────────────────────────────────────────────────────────
PIPE_T0=""
emit_row() {  # batch stage t0 t1 wall exit "time fields" "sys psi" "cg fields" "perf" "window" energy
    local rel0 rel1
    rel0=$(awk -v a="$3" -v z="$PIPE_T0" 'BEGIN {printf "%.2f", a - z}')
    rel1=$(awk -v a="$4" -v z="$PIPE_T0" 'BEGIN {printf "%.2f", a - z}')
    local row="$RUN_ID $1 $2 $rel0 $rel1 $5 $6 $7 $8 $9 ${10} ${11} ${12}"
    printf '%s\n' "$(echo "$row" | tr -s ' ' '\t')" >> "$STAGES_TSV"
}

fail_run() { touch "$RUN_DIR/FAILED"; }
failed()   { [ -f "$RUN_DIR/FAILED" ]; }

run_stage() {  # <batch> <stage> <shell command>
    local batch=$1 stage=$2 cmd=$3
    local name="${batch}_${stage}"
    local tfile="$LOG_DIR/$name.time" pfile="$LOG_DIR/$name.perf" lfile="$LOG_DIR/$name.log"
    local pre=() cg=""
    failed && return 1

    if $USE_CGROUPS; then
        cg="$CG_RUN/$name"; mkdir -p "$cg"; cg_apply_limits "$cg" "$stage"
        pre+=(bash -c 'echo $$ > "$1/cgroup.procs" || exit 125; shift; exec "$@"' cgwrap "$cg")
    fi
    local wvar="WRAP_${stage}" wrap=()
    if [ -n "${!wvar:-}" ]; then read -r -a wrap <<< "${!wvar}"; pre+=("${wrap[@]}"); fi
    $USE_PERF && pre+=(perf stat -x ',' -o "$pfile" -e "$PERF_EVENTS" --)

    log "start  $name"
    local psi0 e0 t0 t1 rc
    psi0=$(sys_psi); e0=$(rapl_uj); t0=$(now)
    /usr/bin/time -v -o "$tfile" ${pre[@]+"${pre[@]}"} bash -c "set -o pipefail; $cmd" > "$lfile" 2>&1
    rc=$?
    t1=$(now)
    local psi1 e1 wall
    psi1=$(sys_psi); e1=$(rapl_uj)
    wall=$(awk -v a="$t0" -v b="$t1" 'BEGIN {printf "%.2f", b - a}')

    local tf sp cgf pf energy
    tf=$(awk -F': ' '/User time/ {u = $2} /System time/ {s = $2} /Percent of CPU/ {p = $2; sub(/%/, "", p)}
                     /Maximum resident/ {r = $2 / 1024} /Major \(/ {ma = $2} /Minor \(/ {mi = $2}
                     /^\tVoluntary context/ {vc = $2} /Involuntary context/ {ic = $2}
                     /File system inputs/ {fi = $2 * 512 / 1048576} /File system outputs/ {fo = $2 * 512 / 1048576}
                     END {if (p == "" || p ~ /\?/) p = "NA"
                          printf "%.2f %s %.0f %d %d %d %d %.1f %.1f", u + s, p, r, vc, ic, ma, mi, fi, fo}' "$tfile" 2> /dev/null)
    [ -n "$tf" ] || tf="NA NA NA NA NA NA NA NA NA"
    sp=$(psi_pct "$psi0" "$psi1" "$wall")
    cgf="NA NA NA NA NA NA NA NA NA"
    if [ -n "$cg" ]; then cgf=$(cg_read "$cg" "$wall"); rmdir "$cg" 2> /dev/null; fi
    pf="NA NA"
    if $USE_PERF && [ -s "$pfile" ]; then
        pf=$(awk -F, 'function num(x) {return x ~ /^[0-9.]+$/}
                      $3 ~ /^cycles/ && num($1) {c = $1} $3 ~ /^instructions/ && num($1) {i = $1}
                      $3 ~ /^cache-references/ && num($1) {r = $1} $3 ~ /^cache-misses/ && num($1) {m = $1}
                      END {printf "%s %s", (c > 0 && i != "") ? sprintf("%.2f", i / c) : "NA",
                                           (r > 0 && m != "") ? sprintf("%.2f", m / r * 100) : "NA"}' "$pfile")
    fi
    energy=$(awk -v a="$e0" -v b="$e1" 'BEGIN {if (a == "NA" || b == "NA" || b < a) print "NA"; else printf "%.1f", (b - a) / 1e6}')

    emit_row "$batch" "$stage" "$t0" "$t1" "$wall" "$rc" "$tf" "$sp" "$cgf" "$pf" "$(window_stats "$t0" "$t1")" "$energy"
    if [ "$rc" -ne 0 ]; then
        log "FAILED $name (exit $rc) — see $lfile"
        fail_run
        return "$rc"
    fi
    log "done   $name  ${wall}s"
}

# ── Pipeline stages ──────────────────────────────────────────────────────────
basecall_batch() {
    local b=$1 d="$DATA_DIR/$1"
    local cmd="dorado basecaller $(q "$MODEL") $(q "$d/input") --device $(q "$DEVICE") --emit-fastq"
    [ -n "$DORADO_MODELS_DIR" ] && cmd+=" --models-directory $(q "$DORADO_MODELS_DIR")"
    [ -n "$DORADO_EXTRA" ] && cmd+=" $DORADO_EXTRA"
    run_stage "$b" basecall "$cmd > $(q "$d/reads.fastq")"
}

raw_reads() {  # shell-quoted raw read files for a batch
    if [ "$INPUT_MODE" = "pod5" ]; then q "$DATA_DIR/$1/reads.fastq"; else echo "$(q "$DATA_DIR/$1/input")/*"; fi
}

record_quality() {
    local b=$1 d="$DATA_DIR/$1" raw pass mapped="NA" classified="NA"
    local stats_awk='NR == 1 {for (i = 1; i <= NF; i++) h[$i] = i; next}
                     {n += $(h["num_seqs"]); s += $(h["sum_len"]); if ("AvgQual" in h) q = $(h["AvgQual"]); if ("N50" in h) n50 = $(h["N50"])}
                     END {printf "%d %d %s %s", n, s, q == "" ? "NA" : q, n50 == "" ? "NA" : n50}'
    raw=$(eval "seqkit stats -T -j $THREADS $(raw_reads "$b")" 2> /dev/null | awk -F'\t' "$stats_awk" | cut -d' ' -f1-2)
    pass=$(seqkit stats -T -a -j "$THREADS" "$d/filtered.fastq" 2> /dev/null | awk -F'\t' "$stats_awk")
    if [ -s "$d/aligned.bam" ]; then
        mapped=$(samtools flagstat "$d/aligned.bam" 2> /dev/null | awk '
            / primary mapped \(/ {split($0, a, "("); split(a[2], c, "%"); p = c[1]}
            / mapped \(/ && m == "" {split($0, a, "("); split(a[2], c, "%"); m = c[1]}
            END {v = (p != "" ? p : m); print (v ~ /^[0-9.]+$/ ? v : "NA")}')
    fi
    if [ -s "$d/kraken_report.txt" ]; then
        classified=$(awk -F'\t' '$4 == "U" {u = $1} END {printf "%.2f", 100 - u}' "$d/kraken_report.txt")
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$RUN_ID" "$b" "$(echo "${raw:-NA NA}" | tr ' ' '\t')" \
        "$(echo "${pass:-NA NA NA NA}" | tr ' ' '\t')" "$mapped" "$classified" >> "$QUALITY_TSV"
}

analyse_batch() {
    local b=$1 d="$DATA_DIR/$1"
    run_stage "$b" qc "seqkit seq -j $THREADS -m $QC_MIN_LEN -Q $QC_MIN_Q $(raw_reads "$b") -o $(q "$d/filtered.fastq")" || return 1

    local align_cmd="" classify_cmd=""
    [ -n "$REFERENCE" ] && align_cmd="minimap2 -ax $(q "$MINIMAP2_PRESET") -t $THREADS $(q "$REF_INDEX") $(q "$d/filtered.fastq") \
        | samtools sort -@ $THREADS -o $(q "$d/aligned.bam") - && samtools index $(q "$d/aligned.bam")"
    [ -n "$KRAKEN_DB" ] && classify_cmd="kraken2 --db $(q "$KRAKEN_DB") --threads $THREADS $KRAKEN_EXTRA \
        --report $(q "$d/kraken_report.txt") --output $(q "$d/kraken_out.tsv") $(q "$d/filtered.fastq")"

    if $CONCURRENT_DOWNSTREAM; then
        run_stage "$b" align "$align_cmd" & local pa=$!
        run_stage "$b" classify "$classify_cmd" & local pc=$!
        wait "$pa"; local ra=$?
        wait "$pc"; local rc=$?
        { [ $ra -eq 0 ] && [ $rc -eq 0 ]; } || return 1
    else
        if [ -n "$align_cmd" ]; then run_stage "$b" align "$align_cmd" || return 1; fi
        if [ -n "$classify_cmd" ]; then run_stage "$b" classify "$classify_cmd" || return 1; fi
    fi

    record_quality "$b"
    if [ "$KEEP_DATA" = "0" ]; then
        rm -f "$d"/reads.fastq "$d"/filtered.fastq "$d"/aligned.bam* "$d"/kraken_out.tsv
    fi
}

# ── Streaming: arrival schedule, queue and per-batch events ──────────────────
# Each batch records the absolute times of its events in small files:
#   .t_arrival  .t_bc_start  .t_bc_end  .t_ready  .t_an_start  .t_an_end
# "ready" = basecalled (POD5 mode) or arrived (FASTQ mode): from then on the batch
# waits in the analysis queue until a worker starts it.
mark() {  # <batch> <event> [time]: written atomically so readers never see a partial file
    local f="$DATA_DIR/$1/.t_$2"
    printf '%s\n' "${3:-$(now)}" > "$f.tmp" && mv "$f.tmp" "$f"
}
wait_until() {  # <absolute time>: sleep until then
    local rem
    rem=$(awk -v t="$1" -v n="$(now)" 'BEGIN {r = t - n; if (r > 0) printf "%.3f", r; else print 0}')
    [ "$rem" = "0" ] || sleep "$rem"
}
arrival_time() {  # <batch index from 0> -> absolute arrival time
    awk -v t0="$STREAM_T0" -v i="$1" -v a="$ARRIVAL" 'BEGIN {printf "%.6f", t0 + i * a}'
}

# Producer: releases batches on the arrival schedule and basecalls them in order.
# It never waits for analysis, so a backlog builds up when analysis is too slow.
producer() {
    local i b
    for i in "${!BATCHES[@]}"; do
        b="${BATCHES[$i]}"
        failed && break
        wait_until "$(arrival_time "$i")"
        mark "$b" arrival "$(arrival_time "$i")"
        if [ "$INPUT_MODE" = "pod5" ]; then
            mark "$b" bc_start
            basecall_batch "$b" || break
            mark "$b" bc_end
        fi
        mark "$b" ready
    done
    touch "$RUN_DIR/.producer_done"
}

# Analysis worker: takes the oldest unclaimed batch, waits until it is ready,
# analyses it, and repeats. Several workers (-W) take batches concurrently.
analysis_worker() {
    local b d
    for b in "${BATCHES[@]}"; do
        d="$DATA_DIR/$b"
        mkdir "$d/.claim" 2> /dev/null || continue        # atomic claim
        until [ -f "$d/.t_ready" ]; do
            failed && return 1
            # producer finished without making this batch ready (it failed)
            [ -f "$RUN_DIR/.producer_done" ] && [ ! -f "$d/.t_ready" ] && return 0
            sleep 0.2
        done
        failed && return 1
        mark "$b" an_start
        analyse_batch "$b" || return 1
        mark "$b" an_end
    done
}

# Without -P: one batch at a time through every stage (still on the arrival schedule)
run_sequential() {
    local i b
    for i in "${!BATCHES[@]}"; do
        b="${BATCHES[$i]}"
        failed && break
        wait_until "$(arrival_time "$i")"
        mark "$b" arrival "$(arrival_time "$i")"
        if [ "$INPUT_MODE" = "pod5" ]; then
            mark "$b" bc_start
            basecall_batch "$b" || break
            mark "$b" bc_end
        fi
        local t; t=$(now)
        mark "$b" ready "$t"
        mark "$b" an_start "$t"
        analyse_batch "$b" || break
        mark "$b" an_end
    done
}

write_events() {  # events.tsv (one row per batch) and queue_timeline.tsv
    local b d ev vals
    printf 'run_id\tbatch\tarrival_s\tbasecall_start_s\tbasecall_end_s\tready_s\tanalysis_start_s\tanalysis_end_s\tbasecall_wait_s\tqueue_wait_s\tlatency_s\n' > "$EVENTS_TSV"
    : > "$RUN_DIR/.queue_events"
    for b in "${BATCHES[@]}"; do
        d="$DATA_DIR/$b"; vals=""
        for ev in arrival bc_start bc_end ready an_start an_end; do
            vals+=" $(cat "$d/.t_$ev" 2> /dev/null || echo NA)"
        done
        # shellcheck disable=SC2086
        set -- $vals
        awk -v run="$RUN_ID" -v b="$b" -v z="$PIPE_T0" -v ar="$1" -v bs="$2" -v be="$3" -v rd="$4" -v as="$5" -v ae="$6" '
            function rel(x) {return x == "NA" ? "NA" : sprintf("%.2f", x - z)}
            function dif(x, y) {return (x == "NA" || y == "NA") ? "NA" : sprintf("%.2f", x - y)}
            BEGIN {printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", run, b, rel(ar), rel(bs), rel(be), rel(rd), rel(as), rel(ae),
                          dif(bs, ar), dif(as, rd), dif(ae, ar)}' >> "$EVENTS_TSV"
        # Queue changes: basecall queue (arrived, not yet basecalling) and analysis queue
        # (ready, not yet analysed). Waits shorter than QUEUE_MIN_WAIT (default 0.25 s, just
        # above the workers' 0.2 s polling interval) are timing jitter, not queueing.
        awk -v mode="$INPUT_MODE" -v ar="$1" -v bs="$2" -v rd="$4" -v as="$5" -v eps="$QUEUE_MIN_WAIT" 'BEGIN {
            if (mode == "pod5" && ar != "NA") {
                if (bs == "NA") print ar, "bq", "+1"
                else if (bs - ar >= eps) {print ar, "bq", "+1"; print bs, "bq", "-1"}
            }
            if (rd != "NA") {
                if (as == "NA") print rd, "aq", "+1"
                else if (as - rd >= eps) {print rd, "aq", "+1"; print as, "aq", "-1"}
            }}' >> "$RUN_DIR/.queue_events"
    done
    # Sweep the events in time order (at the same instant, removals are applied first)
    sort -k1,1g -k3,3r "$RUN_DIR/.queue_events" | awk -v z="$PIPE_T0" '
        BEGIN {print "time_s\tbasecall_queue\tanalysis_queue"}
        {if ($2 == "bq") bq += $3; else aq += $3; printf "%.2f\t%d\t%d\n", $1 - z, bq, aq}' > "$QUEUE_TSV"
    rm -f "$RUN_DIR/.queue_events"
}

# ── Cleanup on exit or Ctrl-C ────────────────────────────────────────────────
cleanup() {
    trap - EXIT INT TERM
    stop_freezer
    stop_background
    for p in "${MON_PIDS[@]}"; do kill "$p" 2> /dev/null; done
    local jobs_left; jobs_left=$(jobs -p)
    [ -n "$jobs_left" ] && kill $jobs_left 2> /dev/null
    wait 2> /dev/null
    if [ -n "$CG_RUN" ] && [ -d "$CG_RUN" ]; then
        for cg in "$CG_RUN"/*/; do [ -d "$cg" ] && rmdir "$cg" 2> /dev/null; done
        rmdir "$CG_RUN" 2> /dev/null
    fi
}
trap cleanup EXIT
trap 'log "Interrupted"; fail_run; exit 130' INT TERM

# =============================================================================
# RUN
# =============================================================================
log "Run $RUN_ID: $INPUT_MODE mode, ${#FILES[@]} files in $N_BATCHES batch(es), device=$DEVICE model=$MODEL"
log "Results: $RUN_DIR"

if [ "$DROP_CACHES" = "1" ]; then
    if [ "$(id -u)" -eq 0 ]; then sync; echo 3 > /proc/sys/vm/drop_caches; log "Page cache dropped"
    else warn "DROP_CACHES=1 needs root; skipped"; fi
fi

if $MONITORS; then
    start_monitors
    sleep "$SAMPLE_INTERVAL"        # one idle sample before the first stage
else
    log "Monitors off (-M): no per-second sampling"
fi
PIPE_T0=$(now)
RUN_E0=$(rapl_uj)
if $HAS_GPU && [ "$MONITORS" = true ]; then
    nvidia-smi --query-gpu=power.draw --format=csv,noheader,nounits -l 1 > "$MON_DIR/gpu_power.log" 2> /dev/null &
    GPU_POWER_PID=$!
fi
start_background

# Build the minimap2 index once (a real pipeline reuses it across batches)
REF_INDEX="$REFERENCE"
if [ -n "$REFERENCE" ] && [[ "$REFERENCE" != *.mmi ]]; then
    REF_INDEX="$DATA_DIR/reference.mmi"
    run_stage all index "minimap2 -x $(q "$MINIMAP2_PRESET") -t $THREADS -d $(q "$REF_INDEX") $(q "$REFERENCE")"
fi

# The arrival schedule starts once setup (the index) is done: batch i arrives at i x ARRIVAL
STREAM_T0=$(now)
start_freezer
$STREAMING && log "Streaming: a batch arrives every ${ARRIVAL}s (${N_BATCHES} batches over $(awk -v a="$ARRIVAL" -v n="$N_BATCHES" 'BEGIN {printf "%.0f", a * (n - 1)}')s)"
if $PIPELINED; then
    WORKER_PIDS=()
    for ((w = 1; w <= WORKERS; w++)); do analysis_worker & WORKER_PIDS+=($!); done
    producer
    for p in "${WORKER_PIDS[@]}"; do wait "$p"; done
else
    run_sequential
fi
rm -f "$RUN_DIR/.producer_done"

PIPE_T1=$(now)
RUN_E1=$(rapl_uj)
[ -n "${GPU_POWER_PID:-}" ] && kill "$GPU_POWER_PID" 2> /dev/null
stop_freezer
stop_background
for p in "${MON_PIDS[@]}"; do kill "$p" 2> /dev/null; done
wait 2> /dev/null
MON_PIDS=()
if [ -n "${DATA_ROOT:-}" ] && [ -d "$DATA_DIR" ]; then   # working files were outside the run folder
    if [ "$KEEP_DATA" = "0" ]; then rm -rf "$DATA_DIR"; else mkdir -p "$RUN_DIR/data" && mv "$DATA_DIR"/* "$RUN_DIR/data/" 2> /dev/null; rmdir "$DATA_DIR" 2> /dev/null; fi
fi

STATUS="ok"; failed && STATUS="FAILED"
write_events

# Align tab-separated columns (no dependency on util-linux "column")
table() {
    awk -F'\t' '{for (i = 1; i <= NF; i++) {c[NR, i] = $i; if (length($i) > w[i]) w[i] = length($i)}; if (NF > nf) nf = NF}
         END {for (r = 1; r <= NR; r++) {l = ""; for (i = 1; i <= nf; i++) l = l sprintf("%-" w[i] "s  ", c[r, i]); print "  " l}}'
}

# =============================================================================
# SUMMARY
# =============================================================================
energy_line() {  # whole-run energy: CPU package (RAPL counter) and GPU (nvidia-smi power samples)
    local wrap cpu_j gpu_w
    wrap=$(cat /sys/class/powercap/intel-rapl:0/max_energy_range_uj 2> /dev/null || echo 0)
    cpu_j=$(awk -v a="$RUN_E0" -v b="$RUN_E1" -v w="$wrap" 'BEGIN {if (a == "NA" || b == "NA") print "NA"; else {d = b - a; if (d < 0) d += w; printf "%.0f", d / 1e6}}')
    gpu_w=NA
    if [ -s "$MON_DIR/gpu_power.log" ]; then   # one line per GPU per second: total watts = sum / samples
        local ngpu; ngpu=$(nvidia-smi -L 2> /dev/null | wc -l); [ "$ngpu" -ge 1 ] || ngpu=1
        gpu_w=$(awk -v g="$ngpu" '$1 ~ /^[0-9.]+$/ {t += $1; n++} END {if (n >= g) printf "%.1f", t / (n / g); else print "NA"}' "$MON_DIR/gpu_power.log")
    fi
    awk -v c="$cpu_j" -v g="$gpu_w" -v m="$MAKESPAN" -v rb="$RAW_BASES" 'BEGIN {
        printf "  Energy, CPU package (RAPL):                     %s\n", (c == "NA" ? "not available" : sprintf("%s J (average %.1f W)", c, c / m))
        printf "  Energy, GPU (nvidia-smi samples):               %s\n", (g == "NA" ? "not available" : sprintf("%.0f J (average %s W)", g * m, g))
        if (c != "NA" && rb > 0) printf "  CPU package energy per million bases:           %.1f J\n", c / (rb / 1e6)
    }'
}

MAKESPAN=$(awk -v a="$PIPE_T0" -v b="$PIPE_T1" 'BEGIN {printf "%.2f", b - a}')

# Per-batch latency (arrival -> result), queues, and whether the device keeps up.
# keeps_up = yes when batches finish about as fast as they arrive (completion rate >= 95% of
# the arrival rate) and latency does not grow during the run (last third <= 1.25 x first third).
read -r LAT_P50 LAT_P95 LAT_MAX LAT_MEAN <<< "$(awk -F'\t' '
    NR > 1 && $11 != "NA" {n++; l[n] = $11; s += $11}
    END {
        if (n == 0) {print "NA NA NA NA"; exit}
        for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++) if (l[j] < l[i]) {t = l[i]; l[i] = l[j]; l[j] = t}
        r50 = int(0.50 * n + 0.999999); r95 = int(0.95 * n + 0.999999)   # nearest-rank percentiles
        printf "%.2f %.2f %.2f %.2f\n", l[r50], l[r95], l[n], s / n
    }' "$EVENTS_TSV")"
# trend and completion rate need batch order (the file is in batch order)
read -r LAT_TREND DONE_RATE <<< "$(awk -F'\t' '
    NR > 1 && $11 != "NA" {n++; l[n] = $11; e[n] = $8}
    END {
        tr = "NA"; rt = "NA"
        if (n >= 3) {k = int(n / 3); for (i = 1; i <= k; i++) {a += l[i]; b += l[n - k + i]}
                     if (a > 0) tr = sprintf("%.2f", b / a)}
        if (n >= 2) {mn = e[1]; mx = e[1]; for (i = 2; i <= n; i++) {if (e[i] < mn) mn = e[i]; if (e[i] > mx) mx = e[i]}
                     if (mx > mn) rt = sprintf("%.6f", (n - 1) / (mx - mn))}
        print tr, rt}' "$EVENTS_TSV")"
read -r MAX_BQ MAX_AQ MEAN_AQ <<< "$(awk -F'\t' 'NR > 1 {
        if ($2 > mb) mb = $2; if ($3 > ma) ma = $3
        if (NR > 2) area += pq * ($1 - pt); pt = $1; pq = $3; if (NR == 2) t0 = $1
    } END {printf "%d %d %s\n", mb, ma, (pt > t0 ? sprintf("%.2f", area / (pt - t0)) : "0.00")}' "$QUEUE_TSV")"
KEEPS_UP="NA"
if $STREAMING && [ "$LAT_TREND" != NA ] && [ "$DONE_RATE" != NA ]; then
    KEEPS_UP=$(awk -v tr="$LAT_TREND" -v r="$DONE_RATE" -v a="$ARRIVAL" 'BEGIN {print (r >= 0.95 / a && tr <= 1.25) ? "yes" : "no"}')
fi
read -r RAW_READS RAW_BASES <<< "$(awk -F'\t' 'NR > 1 && $3 != "NA" {r += $3; b += $4} END {printf "%d %d", r, b}' "$QUALITY_TSV")"

{
    echo "Nanopore pipeline benchmark — $RUN_ID   [status: $STATUS]"
    echo
    sed 's/^/  /' "$RUN_DIR/config.txt"
    echo
    echo "--- Totals"
    awk -F'\t' -v m="$MAKESPAN" -v rr="$RAW_READS" -v rb="$RAW_BASES" '
        NR > 1 && $3 != "background" {w += $6}
        END {
            printf "  Makespan (first stage start to last stage end): %.1f s\n", m
            printf "  Sum of stage wall times:                       %.1f s\n", w
            printf "  Overlap factor (sum / makespan):               %.2f\n", (m > 0 ? w / m : 0)
            printf "  Reads in / bases in:                           %d / %d\n", rr, rb
            if (m > 0) printf "  Throughput:                                    %.1f reads/s, %.0f bases/s\n", rr / m, rb / m
        }' "$STAGES_TSV"
    energy_line
    freeze_line
    echo "  Compare bases/s with the sequencer output rate for the run to see whether analysis keeps pace."
    echo
    echo "--- Per-batch latency and queues (events.tsv, queue_timeline.tsv)"
    if $STREAMING; then
        echo "  Streaming: one batch every ${ARRIVAL}s = $(awk -v a="$ARRIVAL" 'BEGIN {printf "%.2f", 60 / a}') batches/min arriving"
        awk -v r="$DONE_RATE" 'BEGIN {if (r != "NA") printf "  Batches finished per minute (steady part):     %.2f\n", r * 60}'
    else
        echo "  All batches available at the start (no -A): latency is measured from the start of the run"
    fi
    echo "  Latency arrival -> result:  p50 ${LAT_P50}s   p95 ${LAT_P95}s   max ${LAT_MAX}s   mean ${LAT_MEAN}s"
    $STREAMING && echo "  Latency trend (last third / first third):     $LAT_TREND"
    echo "  Max queue: basecalling $MAX_BQ, analysis $MAX_AQ   (time-weighted mean analysis queue: $MEAN_AQ)"
    $STREAMING && echo "  Keeps up with arrivals: $KEEPS_UP   (finish rate >= 95% of arrival rate and latency trend <= 1.25)"
    [ "$N_BATCHES" -lt 20 ] && echo "  Note: only $N_BATCHES batches; p95 is not meaningful below about 20."
    cut -f2- "$EVENTS_TSV" | table
    echo
    echo "--- Per stage type (summed over batches)"
    awk -F'\t' 'NR > 1 {
            s = $3; if (!(s in seen)) {seen[s] = 1; order[++k] = s}
            n[s]++; w[s] += $6; c[s] += ($8 == "NA" ? 0 : $8); if ($10 != "NA" && $10 > r[s]) r[s] = $10
            if ($18 != "NA") {pm[s] += $18; pmn[s]++}; if ($20 != "NA") {pi[s] += $20; pin[s]++}
            if ($26 != "NA") {cp[s] += $26; cpn[s]++}
        }
        END {
            printf "  %-11s %4s %10s %10s %11s %13s %12s %14s\n", "stage", "runs", "wall_s", "cpu_s", "max_rss_mb", "sys_psi_mem%", "sys_psi_io%", "cg_psi_cpu%"
            for (i = 1; i <= k; i++) {s = order[i]
                printf "  %-11s %4d %10.1f %10.1f %11s %13s %12s %14s\n", s, n[s], w[s], c[s], (r[s] == "" ? "NA" : r[s]),
                    pmn[s] ? sprintf("%.2f", pm[s] / pmn[s]) : "NA", pin[s] ? sprintf("%.2f", pi[s] / pin[s]) : "NA",
                    cpn[s] ? sprintf("%.2f", cp[s] / cpn[s]) : "NA"}
        }' "$STAGES_TSV"
    echo
    echo "--- Every stage (full metrics in stages.tsv)"
    cut -f2-10,33,34,37 "$STAGES_TSV" | table
    echo
    echo "--- Quality per batch"
    cut -f2- "$QUALITY_TSV" | table
    if [ -s "$MON_DIR/background.log" ]; then
        echo
        echo "--- Background load output (tail)"
        tail -n 8 "$MON_DIR/background.log" | sed 's/^/  /'
    fi
    echo
    echo "Notes: system-wide PSI, temperature, frequency, GPU and energy are shared by all stages"
    echo "running at the same time; with -P or -C use the cg_* columns (-g) for per-stage pressure."
    echo "cache-miss % uses the CPU's generic cache event, so compare it only within one device."
} > "$SUMMARY"

INDEX_HEADER=$'run_id\tdate\tlabel\thost\tversion\tinput_mode\tdevice\tmodel\tbatches\tthreads\tpipelined\tworkers\tarrival_s\tconcurrent\tcgroups\tmonitors\tbackground\tskipped\tmakespan_s\traw_bases\tbases_per_s\tlatency_p50_s\tlatency_p95_s\tmax_analysis_queue\tkeeps_up\tstatus'
if [ -f "$RUN_INDEX" ] && [ "$(head -1 "$RUN_INDEX")" != "$INDEX_HEADER" ]; then
    old="$RUNS_DIR/run_index.old_$(date +%Y%m%d_%H%M%S).tsv"
    mv "$RUN_INDEX" "$old"
    warn "run_index.tsv had older columns: moved to $(basename "$old")"
fi
[ -f "$RUN_INDEX" ] || echo "$INDEX_HEADER" > "$RUN_INDEX"
printf '%s\n' "$(printf '%s\t' "$RUN_ID" "$(date '+%Y-%m-%d %H:%M:%S')" "${LABEL:-none}" "$(hostname)" "$PIPELINE_VERSION" \
    "$INPUT_MODE" "$DEVICE" "$([ "$INPUT_MODE" = pod5 ] && echo "$MODEL" || echo NA)" "$N_BATCHES" "$THREADS" \
    "$PIPELINED" "$WORKERS" "$ARRIVAL" "$CONCURRENT_DOWNSTREAM" "$USE_CGROUPS" "$MONITORS" "${BG_CMD:-none}" "$SKIPPED" \
    "$MAKESPAN" "$RAW_BASES" "$(awk -v b="$RAW_BASES" -v m="$MAKESPAN" 'BEGIN {printf "%.0f", (m > 0 ? b / m : 0)}')" \
    "$LAT_P50" "$LAT_P95" "$MAX_AQ" "$KEEPS_UP" "$STATUS" | sed 's/\t$//')" >> "$RUN_INDEX"

cat "$SUMMARY"
echo
log "Stage metrics : $STAGES_TSV"
log "Quality       : $QUALITY_TSV"
log "Batch events  : $EVENTS_TSV"
log "Run index     : $RUN_INDEX"
[ "$STATUS" = "ok" ] || exit 1

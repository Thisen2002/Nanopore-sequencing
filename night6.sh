#!/usr/bin/env bash
# night6.sh: repeats for statistics, fixing the disk-heavy neighbour, CPU-only basecalling,
# power vs energy (pipeline v3.3.1). Labels laptop_s6_...
#
#   A. Repeats (10 runs) so each key comparison has 3 runs with nights 3-5:
#      4 s + CPU-heavy neighbour: no control / neighbour moved (taskset) / neighbour capped;
#      basecalling on performance vs efficiency cores; 2 files every 8 s + neighbour (keeps up);
#      4 CPUs by hotplug
#   B. Disk-heavy neighbour at 4 s (4 runs): no control / memory.high / memory.high + io.max /
#      pipeline working files in RAM (tmpfs)
#   C. CPU-only basecalling, 20 files, a file every 65 s (3 runs): alone / with a CPU-heavy
#      neighbour / Dorado on performance cores and analysis on efficiency cores
#   D. Power vs energy at 4 s (3 runs): no cap / RAPL 25 W / RAPL 15 W (whole-run energy recorded)
#
# Laptop: i5-12500H. CPUs 0-7 = 4 performance cores (2 threads each), 8-15 = 8 efficiency cores.
# Needs root; hotplug and power caps are restored at the end, also after Ctrl-C. Start:
#   cd ~/fyp/nanopore_pipeline
#   sudo env "PATH=$PATH" systemd-inhibit --what=sleep:idle bash night6.sh
# Dry run: DRY_RUN=1 bash night6.sh
set -u
cd "$(dirname "$0")"

COOLDOWN="${COOLDOWN:-300}"
DRY_RUN="${DRY_RUN:-0}"
DATA=input/pod5/kvar_100
LOGDIR=logs_night6
PROGRESS="$LOGDIR/night6_progress.txt"
P_CORES="0-7"
E_CORES="8-15"
export KEEP_DATA=0
export DORADO_MODELS_DIR="${DORADO_MODELS_DIR:-$PWD/models}"   # sudo drops conda variables

if [ "$DRY_RUN" != "1" ] && [ "$(id -u)" -ne 0 ]; then
    echo "Run with: sudo env \"PATH=\$PATH\" systemd-inhibit --what=sleep:idle bash night6.sh"
    exit 1
fi
grep -q 'MEM_HIGH:memory.high' scripts/run_benchmark.sh && grep -q 'energy_line' scripts/run_benchmark.sh \
    || { echo "scripts/run_benchmark.sh is older than v3.3.1: update first"; exit 1; }
command -v dorado > /dev/null || { echo "dorado not on PATH: conda activate nanopore-bench first"; exit 1; }
command -v stress-ng > /dev/null || { echo "stress-ng not found"; exit 1; }
ls dorado_bench/*.csv > /dev/null 2>&1 || { echo "no saved Dorado benchmark in dorado_bench/"; exit 1; }
FREE_GB=$(df -BG --output=avail . | tail -n 1 | tr -dc '0-9')
[ "${FREE_GB:-0}" -ge 15 ] || { echo "less than 15 GB free on this disk, stopping"; exit 1; }

mkdir -p "$LOGDIR" output/hddtmp
N=0; TOTAL=20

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
    grep -E 'Makespan|Keeps up|Latency arrival|finished per minute|Energy, CPU' "$LOGDIR/$label.log" | tail -n 5 >> "$PROGRESS"
}
skip() { N=$((N + 1)); note "[$N/$TOTAL] skipped $1: $2"; }

# ── Restore everything we change, whatever happens ───────────────────────────
RAPL=/sys/class/powercap/intel-rapl:0/constraint_0_power_limit_uw
RAPL0=$(cat "$RAPL" 2> /dev/null || true)
TMPFS_ROOT=/dev/shm/nanopore_s6
restore() {
    [ "$DRY_RUN" = "1" ] && return
    for i in $(seq 1 15); do echo 1 > /sys/devices/system/cpu/cpu$i/online 2> /dev/null; done
    [ -n "$RAPL0" ] && echo "$RAPL0" > "$RAPL" 2> /dev/null
    rm -rf output/hddtmp "$TMPFS_ROOT"
}
trap restore EXIT
trap 'note "stopped"; exit 130' INT TERM
hotplug_off() { for i in "$@"; do echo 0 > /sys/devices/system/cpu/cpu$i/online; done; }
hotplug_on()  { for i in $(seq 1 15); do echo 1 > /sys/devices/system/cpu/cpu$i/online 2> /dev/null; done; }
rapl_set()    { [ -n "$RAPL0" ] && echo "$1" > "$RAPL" 2> /dev/null; }

BC_P="LIMIT_basecall_CPUS=$P_CORES LIMIT_qc_CPUS=$E_CORES LIMIT_align_CPUS=$E_CORES LIMIT_classify_CPUS=$E_CORES LIMIT_index_CPUS=$E_CORES"
BC_E="LIMIT_basecall_CPUS=$E_CORES LIMIT_qc_CPUS=$P_CORES LIMIT_align_CPUS=$P_CORES LIMIT_classify_CPUS=$P_CORES LIMIT_index_CPUS=$P_CORES"
BG="stress-ng --cpu 8 --metrics-brief"
CAP4="LIMIT_background_CPU_MAX=400000 100000"
HDD="stress-ng --hdd 2 --hdd-bytes 1G --temp-path $PWD/output/hddtmp --metrics-brief"
DISK_MM=$(lsblk -dno MAJ:MIN "/dev/$(lsblk -no PKNAME "$(findmnt -no SOURCE -T .)" 2> /dev/null | head -n 1)" 2> /dev/null | tr -d ' ')

note "night6 started on $(hostname), dorado $(dorado --version 2>&1 | tail -n 1), ${FREE_GB} GB free, disk ${DISK_MM:-unknown}, RAPL ${RAPL0:-none} uW"

# ── A. Repeats ───────────────────────────────────────────────────────────────
for r in 2 3; do
    run laptop_s6_a4_bgcpu8_r$r -- -i "$DATA" -b 1 -A 4 -P -B "$BG"
    pause
    run laptop_s6_a4_bgcpu8_taskset_bgE_r$r -- -i "$DATA" -b 1 -A 4 -P -B "taskset -c $E_CORES $BG"
    pause
    run laptop_s6_a4_bgcpu8_cg_bgcap4_r$r "$CAP4" -- -i "$DATA" -b 1 -A 4 -P -g -B "$BG"
    pause
done
# shellcheck disable=SC2086
run laptop_s6_a4_cg_bcP_anE_r3 $BC_P -- -i "$DATA" -b 1 -A 4 -P -g -t 8
pause
# shellcheck disable=SC2086
run laptop_s6_a4_cg_bcE_anP_r3 $BC_E -- -i "$DATA" -b 1 -A 4 -P -g -t 8
pause
# shellcheck disable=SC2086
run laptop_s6_b2_a8_bgcpu8_cg_bcP_cap4_r2 $BC_P "$CAP4" -- -i "$DATA" -b 2 -A 8 -P -g -t 8 -B "$BG"
pause
if [ "$DRY_RUN" = "1" ] || [ -w /sys/devices/system/cpu/cpu15/online ]; then
    [ "$DRY_RUN" = "1" ] || hotplug_off $(seq 4 15)
    run laptop_s6_seq_cpu4_hotplug_r2 -- -i "$DATA" -b 1 -t 4
    [ "$DRY_RUN" = "1" ] || hotplug_on
else
    skip laptop_s6_seq_cpu4_hotplug_r2 "CPU hotplug not available"
fi
pause

# ── B. Disk-heavy neighbour at 4 s ───────────────────────────────────────────
run laptop_s6_a4_bghdd_r2 -- -i "$DATA" -b 1 -A 4 -P -B "$HDD"
pause
run laptop_s6_a4_bghdd_cg_memhigh1G LIMIT_background_MEM_HIGH=1G -- -i "$DATA" -b 1 -A 4 -P -g -B "$HDD"
pause
if [ -n "$DISK_MM" ]; then
    run laptop_s6_a4_bghdd_cg_memhigh1G_iomax50 LIMIT_background_MEM_HIGH=1G \
        "LIMIT_background_IO_MAX=$DISK_MM rbps=50000000 wbps=50000000" -- -i "$DATA" -b 1 -A 4 -P -g -B "$HDD"
else
    skip laptop_s6_a4_bghdd_cg_memhigh1G_iomax50 "could not find the disk's MAJ:MIN"
fi
pause
[ "$DRY_RUN" = "1" ] || mkdir -p "$TMPFS_ROOT"
run laptop_s6_a4_bghdd_tmpfs "DATA_ROOT=$TMPFS_ROOT" -- -i "$DATA" -b 1 -A 4 -P -B "$HDD"
pause

# ── C. CPU-only basecalling: 20 files, a file every 65 s ─────────────────────
if [ "$DRY_RUN" != "1" ]; then
    mkdir -p input/pod5/kvar_20
    [ "$(ls input/pod5/kvar_20/*.pod5 2> /dev/null | wc -l)" -eq 20 ] \
        || for f in $(ls "$DATA"/*.pod5 | head -n 20); do ln -f "$f" input/pod5/kvar_20/; done
fi
run laptop_s6_cpubc_a65 -- -i input/pod5/kvar_20 -b 1 -A 65 -P -d cpu
pause
run laptop_s6_cpubc_a65_bgcpu8 -- -i input/pod5/kvar_20 -b 1 -A 65 -P -d cpu -B "$BG"
pause
# shellcheck disable=SC2086
run laptop_s6_cpubc_a65_cg_bcP_anE $BC_P -- -i input/pod5/kvar_20 -b 1 -A 65 -P -d cpu -g -t 8
pause

# ── D. Power vs energy at 4 s ────────────────────────────────────────────────
run laptop_s6_a4_nocap -- -i "$DATA" -b 1 -A 4 -P
pause
if [ "$DRY_RUN" = "1" ] || rapl_set 25000000; then
    run laptop_s6_a4_rapl25W -- -i "$DATA" -b 1 -A 4 -P
    [ "$DRY_RUN" = "1" ] || rapl_set "$RAPL0"
else
    skip laptop_s6_a4_rapl25W "RAPL power limit not writable"
fi
pause
if [ "$DRY_RUN" = "1" ] || rapl_set 15000000; then
    run laptop_s6_a4_rapl15W_r2 -- -i "$DATA" -b 1 -A 4 -P
    [ "$DRY_RUN" = "1" ] || rapl_set "$RAPL0"
else
    skip laptop_s6_a4_rapl15W_r2 "RAPL power limit not writable"
fi

note "night6 finished, $(df -BG --output=avail . | tail -n 1 | tr -dc '0-9') GB free"
if [ "$DRY_RUN" != "1" ]; then
    bash scripts/summarize_runs.sh 'laptop_s6_' > "$LOGDIR/night6_results.tsv"
    note "results table: $LOGDIR/night6_results.tsv"
    [ -n "${SUDO_USER:-}" ] && chown -R "$SUDO_USER": output "$LOGDIR" models dorado_bench input/pod5/kvar_20 2> /dev/null
fi

#!/usr/bin/env bash
# night5.sh: Linux mechanisms on the laptop, cgroup and non-cgroup (pipeline v3.3).
#
#   A. Fewer cores and threads: the same 4-CPU limit made three ways (cgroup cpuset,
#      taskset affinity, CPU hotplug), plus 2 CPUs, efficiency cores only, too many threads,
#      and streaming on 4 CPUs
#   B. Containing a CPU-heavy neighbour at 4 s without hard caps: cgroup cpu.weight,
#      nice 19, SCHED_IDLE, taskset, and a no-cgroup best combination
#   C. A disk-heavy neighbour at 4 s: none, ionice idle class, cgroup io.max
#   D. Power: CPU frequency cap (and a RAPL power cap if the laptop allows it)
#   E. Reference: basecalling on the CPU (10 files)
#
# Laptop: i5-12500H. CPUs 0-7 = 4 performance cores (2 threads each), 8-15 = 8 efficiency cores.
# Needs root (cgroups, hotplug, frequency and power caps); everything is restored at the end,
# also if the script is stopped with Ctrl-C. Start:
#   cd ~/fyp/nanopore_pipeline
#   sudo env "PATH=$PATH" systemd-inhibit --what=sleep:idle bash night5.sh
# Dry run: DRY_RUN=1 bash night5.sh
set -u
cd "$(dirname "$0")"

COOLDOWN="${COOLDOWN:-300}"
DRY_RUN="${DRY_RUN:-0}"
DATA=input/pod5/kvar_100
LOGDIR=logs_night5
PROGRESS="$LOGDIR/night5_progress.txt"
export KEEP_DATA=0
export DORADO_MODELS_DIR="${DORADO_MODELS_DIR:-$PWD/models}"   # sudo drops conda variables

if [ "$DRY_RUN" != "1" ] && [ "$(id -u)" -ne 0 ]; then
    echo "Run with: sudo env \"PATH=\$PATH\" systemd-inhibit --what=sleep:idle bash night5.sh"
    exit 1
fi
grep -q 'CPU_WEIGHT:cpu.weight' scripts/run_benchmark.sh && grep -q 'WRAP_' scripts/run_benchmark.sh \
    || { echo "scripts/run_benchmark.sh is older than v3.3: git pull first"; exit 1; }
command -v dorado > /dev/null || { echo "dorado not on PATH (use sudo env \"PATH=\$PATH\" ...)"; exit 1; }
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
    grep -E 'Makespan|Keeps up|Latency arrival|finished per minute' "$LOGDIR/$label.log" | tail -n 4 >> "$PROGRESS"
}
skip() { N=$((N + 1)); note "[$N/$TOTAL] skipped $1: $2"; }

# ── Restore everything we change, whatever happens ───────────────────────────
declare -A MAXF
for f in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_max_freq; do MAXF[$f]=$(cat "$f" 2> /dev/null); done
RAPL=/sys/class/powercap/intel-rapl:0/constraint_0_power_limit_uw
RAPL0=$(cat "$RAPL" 2> /dev/null || true)
restore() {
    [ "$DRY_RUN" = "1" ] && return
    for i in $(seq 1 15); do echo 1 > /sys/devices/system/cpu/cpu$i/online 2> /dev/null; done
    for f in "${!MAXF[@]}"; do [ -n "${MAXF[$f]}" ] && echo "${MAXF[$f]}" > "$f" 2> /dev/null; done
    [ -n "$RAPL0" ] && echo "$RAPL0" > "$RAPL" 2> /dev/null
    rm -rf output/hddtmp
}
trap restore EXIT
trap 'note "stopped"; exit 130' INT TERM

hotplug_off() { for i in "$@"; do echo 0 > /sys/devices/system/cpu/cpu$i/online; done; }
hotplug_on()  { for i in $(seq 1 15); do echo 1 > /sys/devices/system/cpu/cpu$i/online 2> /dev/null; done; }
freq_cap()    { for f in "${!MAXF[@]}"; do echo "$1" > "$f" 2> /dev/null; done; }
freq_restore(){ for f in "${!MAXF[@]}"; do [ -n "${MAXF[$f]}" ] && echo "${MAXF[$f]}" > "$f" 2> /dev/null; done; }

# helpers: put every pipeline stage on the same CPUs, by cgroup or by taskset
all_cpuset()  { local s; for s in basecall qc align classify index; do printf 'LIMIT_%s_CPUS=%s ' "$s" "$1"; done; }
all_taskset() { local s; for s in basecall qc align classify index; do printf 'WRAP_%s=taskset -c %s\n' "$s" "$1"; done; }

BG="stress-ng --cpu 8 --metrics-brief"
HDD="stress-ng --hdd 2 --hdd-bytes 1G --temp-path $PWD/output/hddtmp --metrics-brief"
DISK_MM=$(lsblk -dno MAJ:MIN "/dev/$(lsblk -no PKNAME "$(findmnt -no SOURCE -T .)" 2> /dev/null | head -n 1)" 2> /dev/null | tr -d ' ')

note "night5 started on $(hostname), dorado $(dorado --version 2>&1 | tail -n 1), ${FREE_GB} GB free, disk ${DISK_MM:-unknown}"

# ── A. Fewer cores, three ways (sequential, threads = CPUs) ──────────────────
# shellcheck disable=SC2046
run laptop_s5_seq_cpu4_cpuset $(all_cpuset 0-3) -- -i "$DATA" -b 1 -g -t 4
pause
mapfile -t TS4 < <(all_taskset 0-3)
run laptop_s5_seq_cpu4_taskset "${TS4[@]}" -- -i "$DATA" -b 1 -t 4
pause
if [ "$DRY_RUN" = "1" ] || [ -w /sys/devices/system/cpu/cpu15/online ]; then
    [ "$DRY_RUN" = "1" ] || hotplug_off $(seq 4 15)
    run laptop_s5_seq_cpu4_hotplug -- -i "$DATA" -b 1 -t 4
    [ "$DRY_RUN" = "1" ] || hotplug_on
else
    skip laptop_s5_seq_cpu4_hotplug "CPU hotplug not available"
fi
pause
# shellcheck disable=SC2046
run laptop_s5_seq_cpu2_cpuset $(all_cpuset 0-1) -- -i "$DATA" -b 1 -g -t 2
pause
# shellcheck disable=SC2046
run laptop_s5_seq_cpu8E_cpuset $(all_cpuset 8-15) -- -i "$DATA" -b 1 -g -t 8
pause
# shellcheck disable=SC2046
run laptop_s5_seq_cpu4_t16_cpuset $(all_cpuset 0-3) -- -i "$DATA" -b 1 -g -t 16
pause
# shellcheck disable=SC2046
run laptop_s5_a6.5_cpu4_cpuset $(all_cpuset 0-3) -- -i "$DATA" -b 1 -A 6.5 -P -g -t 4
pause

# ── B. CPU-heavy neighbour at 4 s: shares and priorities instead of caps ─────
run laptop_s5_a4_bgcpu8 -- -i "$DATA" -b 1 -A 4 -P -B "$BG"
pause
run laptop_s5_a4_bgcpu8_cg_weight10 LIMIT_background_CPU_WEIGHT=10 -- -i "$DATA" -b 1 -A 4 -P -g -B "$BG"
pause
run laptop_s5_a4_bgcpu8_nice19 -- -i "$DATA" -b 1 -A 4 -P -B "nice -n 19 $BG"
pause
run laptop_s5_a4_bgcpu8_schedidle -- -i "$DATA" -b 1 -A 4 -P -B "chrt -i 0 $BG"
pause
run laptop_s5_a4_bgcpu8_taskset_bgE -- -i "$DATA" -b 1 -A 4 -P -B "taskset -c 8-15 $BG"
pause
run laptop_s5_a4_bgcpu8_nocg_best "WRAP_basecall=taskset -c 0-7" "WRAP_qc=taskset -c 8-15" \
    "WRAP_align=taskset -c 8-15" "WRAP_classify=taskset -c 8-15" "WRAP_index=taskset -c 8-15" \
    -- -i "$DATA" -b 1 -A 4 -P -t 8 -B "chrt -i 0 $BG"
pause

# ── C. Disk-heavy neighbour at 4 s ───────────────────────────────────────────
run laptop_s5_a4_bghdd -- -i "$DATA" -b 1 -A 4 -P -B "$HDD"
pause
run laptop_s5_a4_bghdd_ionice3 -- -i "$DATA" -b 1 -A 4 -P -B "ionice -c 3 $HDD"
pause
if [ -n "$DISK_MM" ]; then
    run laptop_s5_a4_bghdd_cg_iomax50 "LIMIT_background_IO_MAX=$DISK_MM rbps=50000000 wbps=50000000" \
        -- -i "$DATA" -b 1 -A 4 -P -g -B "$HDD"
else
    skip laptop_s5_a4_bghdd_cg_iomax50 "could not find the disk's MAJ:MIN"
fi
pause

# ── D. Power: CPU frequency cap 2.0 GHz, RAPL package power cap 15 W ─────────
[ "$DRY_RUN" = "1" ] || freq_cap 2000000
run laptop_s5_a6.5_freq2GHz -- -i "$DATA" -b 1 -A 6.5 -P
pause
run laptop_s5_a4_freq2GHz -- -i "$DATA" -b 1 -A 4 -P
[ "$DRY_RUN" = "1" ] || freq_restore
pause
if [ "$DRY_RUN" = "1" ] || { [ -n "$RAPL0" ] && echo 15000000 > "$RAPL" 2> /dev/null; }; then
    run laptop_s5_a4_rapl15W -- -i "$DATA" -b 1 -A 4 -P
    [ "$DRY_RUN" = "1" ] || echo "$RAPL0" > "$RAPL" 2> /dev/null
else
    skip laptop_s5_a4_rapl15W "RAPL power limit not writable on this laptop"
fi
pause

# ── E. Reference: basecalling on the CPU, 10 files ───────────────────────────
if [ "$DRY_RUN" != "1" ]; then
    mkdir -p input/pod5/kvar_10
    [ "$(ls input/pod5/kvar_10/*.pod5 2> /dev/null | wc -l)" -eq 10 ] \
        || for f in $(ls "$DATA"/*.pod5 | head -n 10); do ln -f "$f" input/pod5/kvar_10/; done
fi
run laptop_s5_seq_cpubasecall_10 -- -i input/pod5/kvar_10 -b 1 -d cpu

note "night5 finished, $(df -BG --output=avail . | tail -n 1 | tr -dc '0-9') GB free"
if [ "$DRY_RUN" != "1" ]; then
    bash scripts/summarize_runs.sh 'laptop_s5_' > "$LOGDIR/night5_results.tsv"
    note "results table: $LOGDIR/night5_results.tsv"
    [ -n "${SUDO_USER:-}" ] && chown -R "$SUDO_USER": output "$LOGDIR" models dorado_bench input/pod5/kvar_10 2> /dev/null
fi

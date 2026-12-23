#!/usr/bin/env bash
# night7.sh: extreme allocation and a headless test (pipeline v3.3.2). Labels laptop_s7_...
#
#   A. Give everything to the pipeline (4 s + CPU-heavy neighbour, cgroups):
#      no control / neighbour frozen for the whole run / neighbour frozen only while
#      2 or more batches wait (x2) -- the first working piece of the manager
#   B. How little the neighbour can get: cpu.max of 0.16, 0.8 and 2 CPUs
#      (nights 3 and 6 have 4 CPUs; no cap uses 8)
#   C. Classification limited to 1.5 GB of memory (the Kraken database is about 1.2 GB)
#   D. Desktop on vs off: sequential and every 4 s, twice each (desktop runs first,
#      then the desktop is stopped once and started again at the very end)
#
# The desktop part stops the graphical session (systemctl isolate multi-user.target) and
# starts it again afterwards, so this script must NOT run from a terminal inside the desktop.
# Save your work, press Ctrl+Alt+F3, log in, then:
#   cd ~/fyp/nanopore_pipeline && conda activate nanopore-bench
#   tmux new -s night7
#   sudo env "PATH=$PATH" systemd-inhibit --what=sleep:idle bash night7.sh
# Leave your normal desktop logged in (with your usual apps open) before switching to the
# console: the desktop-on runs measure it. The desktop comes back at the end (or after
# Ctrl-C) as a login screen; log in again with Ctrl+Alt+F1 or F2.
# Skip the desktop part (and run from anywhere): GUI_TESTS=0. Dry run: DRY_RUN=1.
set -u
cd "$(dirname "$0")"

COOLDOWN="${COOLDOWN:-210}"          # 3.5 min between runs
DRY_RUN="${DRY_RUN:-0}"
GUI_TESTS="${GUI_TESTS:-1}"
DATA=input/pod5/kvar_100
LOGDIR=logs_night7
PROGRESS="$LOGDIR/night7_progress.txt"
export KEEP_DATA=0
export DORADO_MODELS_DIR="${DORADO_MODELS_DIR:-$PWD/models}"   # sudo drops conda variables

if [ "$DRY_RUN" != "1" ] && [ "$(id -u)" -ne 0 ]; then
    echo "Run with: sudo env \"PATH=\$PATH\" systemd-inhibit --what=sleep:idle bash night7.sh   (from a text console, see the top of this file)"
    exit 1
fi
grep -q 'start_freezer' scripts/run_benchmark.sh || { echo "scripts/run_benchmark.sh is older than v3.3.2: update first"; exit 1; }
command -v dorado > /dev/null || { echo "dorado not on PATH: conda activate nanopore-bench first"; exit 1; }
command -v stress-ng > /dev/null || { echo "stress-ng not found"; exit 1; }
ls dorado_bench/*.csv > /dev/null 2>&1 || { echo "no saved Dorado benchmark in dorado_bench/"; exit 1; }
FREE_GB=$(df -BG --output=avail . | tail -n 1 | tr -dc '0-9')
[ "${FREE_GB:-0}" -ge 15 ] || { echo "less than 15 GB free on this disk, stopping"; exit 1; }

# Refuse the desktop part when started from a terminal window inside the desktop
in_desktop_terminal() {
    local p=$$ c
    while [ "$p" -gt 1 ]; do
        c=$(ps -o comm= -p "$p" 2> /dev/null)
        case $c in gnome-terminal*|kgx|konsole|xterm|tilix|terminator|xfce4-terminal|kitty|alacritty|code|wezterm*|ptyxis*) return 0 ;; esac
        p=$(ps -o ppid= -p "$p" 2> /dev/null | tr -d ' '); [ -n "$p" ] || break
    done
    return 1
}
if [ "$GUI_TESTS" = "1" ] && [ "$DRY_RUN" != "1" ] && in_desktop_terminal; then
    echo "This is a terminal inside the desktop: stopping the desktop would stop this script too."
    echo "Press Ctrl+Alt+F3, log in and start it there (see the top of this file), or use GUI_TESTS=0."
    exit 1
fi

mkdir -p "$LOGDIR"
N=0; TOTAL=16; [ "$GUI_TESTS" = "1" ] || TOTAL=8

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
    grep -E 'Makespan|Keeps up|Latency arrival|finished per minute|Energy, CPU|Background frozen' "$LOGDIR/$label.log" | tail -n 6 >> "$PROGRESS"
}

# ── Desktop control; the desktop always comes back ───────────────────────────
GUI_STOPPED=0
gui_off() {
    [ "$DRY_RUN" = "1" ] && { note "desktop off (dry run)"; return 0; }
    note "stopping the desktop (multi-user.target)"
    systemctl isolate multi-user.target && GUI_STOPPED=1 && sleep 20
    note "desktop stopped; display manager: $(systemctl is-active display-manager 2> /dev/null)"
}
gui_on() {
    [ "$DRY_RUN" = "1" ] && { note "desktop on (dry run)"; return 0; }
    note "starting the desktop (graphical.target)"
    systemctl isolate graphical.target; GUI_STOPPED=0; sleep 45     # let the desktop finish starting
    note "desktop started; display manager: $(systemctl is-active display-manager 2> /dev/null)"
}
restore() {
    [ "$DRY_RUN" = "1" ] && return
    [ "$GUI_STOPPED" = "1" ] && systemctl isolate graphical.target
}
trap restore EXIT
trap 'note "stopped"; exit 130' INT TERM

BG="stress-ng --cpu 8 --metrics-brief"

note "night7 started on $(hostname), dorado $(dorado --version 2>&1 | tail -n 1), ${FREE_GB} GB free, cool-down ${COOLDOWN}s"
command -v nvidia-smi > /dev/null && note "processes on the NVIDIA GPU: $(nvidia-smi --query-compute-apps=process_name --format=csv,noheader 2> /dev/null | paste -sd ' ') / $(nvidia-smi 2> /dev/null | grep -oE '(Xorg|Xwayland|gnome-shell|kwin[^ ]*)' | sort -u | paste -sd ' ')"

# ── A. Everything for the pipeline ───────────────────────────────────────────
run laptop_s7_a4_bgcpu8_cg -- -i "$DATA" -b 1 -A 4 -P -g -B "$BG"
pause
run laptop_s7_a4_bgcpu8_cg_freeze_always BG_FREEZE=always -- -i "$DATA" -b 1 -A 4 -P -g -B "$BG"
pause
for r in 1 2; do
    run laptop_s7_a4_bgcpu8_cg_freeze_queue2_r$r BG_FREEZE=queue:2 -- -i "$DATA" -b 1 -A 4 -P -g -B "$BG"
    pause
done

# ── B. Neighbour capped hard: 0.16, 0.8 and 2 CPUs ───────────────────────────
run laptop_s7_a4_bgcpu8_cg_cap0.16 "LIMIT_background_CPU_MAX=16000 100000" -- -i "$DATA" -b 1 -A 4 -P -g -B "$BG"
pause
run laptop_s7_a4_bgcpu8_cg_cap0.8 "LIMIT_background_CPU_MAX=80000 100000" -- -i "$DATA" -b 1 -A 4 -P -g -B "$BG"
pause
run laptop_s7_a4_bgcpu8_cg_cap2 "LIMIT_background_CPU_MAX=200000 100000" -- -i "$DATA" -b 1 -A 4 -P -g -B "$BG"
pause

# ── C. Classification with 1.5 GB of memory ──────────────────────────────────
run laptop_s7_a4_cg_classify_mem1.5G LIMIT_classify_MEM_MAX=1536M -- -i "$DATA" -b 1 -A 4 -P -g

# ── D. Desktop on vs off ─────────────────────────────────────────────────────
# Desktop-on runs first, with your normal logged-in desktop still running on its own
# console; restarting the desktop later would only bring back the login screen, so it is
# switched off once and only comes back at the end.
if [ "$GUI_TESTS" = "1" ]; then
    for r in 1 2; do
        pause
        run laptop_s7_seq_gui_r$r -- -i "$DATA" -b 1
        pause
        run laptop_s7_a4_gui_r$r -- -i "$DATA" -b 1 -A 4 -P
    done
    gui_off
    for r in 1 2; do
        pause
        run laptop_s7_seq_nogui_r$r -- -i "$DATA" -b 1
        pause
        run laptop_s7_a4_nogui_r$r -- -i "$DATA" -b 1 -A 4 -P
    done
    gui_on
fi

note "night7 finished, $(df -BG --output=avail . | tail -n 1 | tr -dc '0-9') GB free"
if [ "$DRY_RUN" != "1" ]; then
    bash scripts/summarize_runs.sh 'laptop_s7_' > "$LOGDIR/night7_results.tsv"
    note "results table: $LOGDIR/night7_results.tsv"
    [ -n "${SUDO_USER:-}" ] && chown -R "$SUDO_USER": output "$LOGDIR" models dorado_bench 2> /dev/null
fi

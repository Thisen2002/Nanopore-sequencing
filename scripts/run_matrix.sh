#!/usr/bin/env bash
# =============================================================================
# run_matrix.sh — run the experiment matrix on one device.
#
# Every combination of MODELS x MODES (x ARRIVALS for streaming modes) x
# BACKGROUNDS is run REPEATS times, in a shuffled order (so slow drift, e.g.
# heat, does not line up with one setting), with a cool-down pause between runs.
# Each run is labelled
#   <device>_<model>_<mode>[-a<seconds>]_<background>_r<repeat>
# so output/runs/run_index.tsv can be grouped later.
#
# Modes:
#   seq          one batch at a time through every stage, all data at the start
#                (each stage measured on its own: the "alone" baseline)
#   pipe         -P: stages overlap, all data at the start (maximum throughput)
#   pipe_conc    -P -C: also alignment and classification at the same time
#   stream_seq   -A: batches arrive every ARRIVAL s, processed one at a time
#   stream       -A -P: batches arrive over time, stages overlap, real queue
#   stream_conc  -A -P -C: as stream, plus alignment and classification together
#
# Usage: bash scripts/run_matrix.sh <device_name> [run_benchmark.sh options...]
#   e.g. bash scripts/run_matrix.sh server -i input/pod5/split_24 -b 1
#        ARRIVALS="120 60 30" bash scripts/run_matrix.sh server -i input/pod5/split_24 -b 1
#        bash scripts/run_matrix.sh jetson -i input/pod5/split_24 -b 1 -d cuda:all
#        ARRIVALS="60" bash scripts/run_matrix.sh pi5 -q input/fastq/server_fast -b 1
#   The reference and Kraken2 database come from input/reference/ and db/ unless
#   you pass -r / -k. Other options (-b, -t, -W, -d, -g, -p ...) are passed to
#   run_benchmark.sh unchanged; do not pass -m, -P, -C, -A, -B or -l.
#
# Settings (environment variables):
#   MODELS="fast hac sup"   basecaller models (ignored with -q FASTQ input)
#   ARRIVALS="60 30"        seconds between batch arrivals for the stream modes;
#                           test a slow, a realistic and an overloading rate
#   MODES="..."             default: "seq stream_seq stream_conc" when ARRIVALS
#                           is set, otherwise "seq pipe pipe_conc"
#   BACKGROUND_NAMES="none cpu"   subset of: none cpu mem io
#   REPEATS=3  COOLDOWN=60  DRY_RUN=1 (print the commands only)
# =============================================================================
set -uo pipefail

[ $# -ge 1 ] || { sed -n '2,42p' "$0"; exit 1; }
DEVICE_NAME=$(printf '%s' "$1" | tr -c 'A-Za-z0-9.-' '-'); shift
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
for a in "$@"; do
    case $a in -m|-P|-C|-A|-B|-l) echo "Do not pass $a: the matrix sets it (see the header of this script)"; exit 1 ;; esac
done

read -r -a MODELS <<< "${MODELS:-fast hac sup}"
read -r -a ARRIVALS <<< "${ARRIVALS:-}"
if [ ${#ARRIVALS[@]} -gt 0 ]; then
    read -r -a MODES <<< "${MODES:-seq stream_seq stream_conc}"
else
    read -r -a MODES <<< "${MODES:-seq pipe pipe_conc}"
fi
for m in "${MODES[@]}"; do
    case $m in
        seq|pipe|pipe_conc) ;;
        stream_seq|stream|stream_conc) [ ${#ARRIVALS[@]} -gt 0 ] || { echo "Mode $m needs ARRIVALS, e.g. ARRIVALS=\"60 30\""; exit 1; } ;;
        *) echo "Unknown mode: $m"; exit 1 ;;
    esac
done
# Background programs: name=command ("none" = no background load)
BACKGROUNDS=(
    "none="
    "cpu=stress-ng --cpu 2 --metrics-brief"
    "mem=stress-ng --vm 1 --vm-bytes 40% --metrics-brief"
    "io=stress-ng --hdd 1 --metrics-brief"
)
if [ -n "${BACKGROUND_NAMES:-}" ]; then
    keep=(); for b in "${BACKGROUNDS[@]}"; do [[ " $BACKGROUND_NAMES " == *" ${b%%=*} "* ]] && keep+=("$b"); done
    BACKGROUNDS=("${keep[@]}")
fi
REPEATS="${REPEATS:-3}"
COOLDOWN="${COOLDOWN:-60}"      # seconds between runs, lets the device cool down

# FASTQ mode: no basecaller model, and with one analysis worker there is nothing
# to overlap, so pipe = seq and stream = stream_seq (only the -C variants differ)
fastq_mode=false
for a in "$@"; do [ "$a" = "-q" ] && fastq_mode=true; done
if $fastq_mode; then
    MODELS=(na)
    modes=()
    for m in "${MODES[@]}"; do
        case $m in
            pipe|stream) ;;
            pipe_conc) modes+=(conc) ;;
            *) modes+=("$m") ;;
        esac
    done
    MODES=("${modes[@]}")
fi

# Build and shuffle the run list
runs=()
for r in $(seq 1 "$REPEATS"); do
    for m in "${MODELS[@]}"; do
        for mode in "${MODES[@]}"; do
            if [[ $mode == stream* ]]; then arr_list=("${ARRIVALS[@]}"); else arr_list=(0); fi
            for arr in "${arr_list[@]}"; do
                for i in "${!BACKGROUNDS[@]}"; do runs+=("$m|$mode|$arr|$i|$r"); done
            done
        done
    done
done
mapfile -t runs < <(printf '%s\n' "${runs[@]}" | shuf)

echo "Device $DEVICE_NAME: ${#runs[@]} runs (models: ${MODELS[*]}; modes: ${MODES[*]}; arrivals: ${ARRIVALS[*]:-none}; backgrounds: ${#BACKGROUNDS[@]}; repeats: $REPEATS)"
n=0; failed=0
for run in "${runs[@]}"; do
    IFS='|' read -r model mode arr bi rep <<< "$run"
    bg="${BACKGROUNDS[$bi]}"; bg_name="${bg%%=*}"; bg_cmd="${bg#*=}"
    args=("$@")
    [ "$model" != na ] && args+=(-m "$model")
    case $mode in
        pipe) args+=(-P) ;;
        pipe_conc) args+=(-P -C) ;;
        conc) args+=(-C) ;;
        stream_seq) args+=(-A "$arr") ;;
        stream) args+=(-A "$arr" -P) ;;
        stream_conc) if $fastq_mode; then args+=(-A "$arr" -C); else args+=(-A "$arr" -P -C); fi ;;
    esac
    [ -n "$bg_cmd" ] && args+=(-B "$bg_cmd")
    mode_label="$mode"; [[ $mode == stream* ]] && mode_label="${mode}-a${arr}"
    label="${DEVICE_NAME}_${model}_${mode_label}_${bg_name}_r${rep}"
    args+=(-l "$label")
    n=$((n + 1))
    echo
    echo "[$n/${#runs[@]}] $label"
    if [ "${DRY_RUN:-0}" = 1 ]; then
        printf '  run_benchmark.sh'; printf ' %q' "${args[@]}"; echo
        continue
    fi
    bash "$SCRIPT_DIR/run_benchmark.sh" "${args[@]}" > /dev/null 2>&1 \
        && echo "  ok" || { echo "  FAILED (see output/runs/*_$label/logs)"; failed=$((failed + 1)); }
    [ "$n" -lt "${#runs[@]}" ] && sleep "$COOLDOWN"
done
echo
echo "Finished: $n runs, $failed failed. Index: output/runs/run_index.tsv"

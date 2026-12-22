#!/usr/bin/env bash
# make_dorado_benchmark.sh: save Dorado's GPU batch-size benchmark once per GPU and model.
#
# Why: every batch in run_benchmark.sh starts a new Dorado. On a GPU without a built-in
# batch size, each new Dorado first benchmarks the GPU (~2.5 s per batch on an RTX 3050
# laptop GPU, minutes on some server GPUs) and that time is counted as basecalling.
# With a saved file, Dorado reads the answer instead. run_benchmark.sh finds the file
# in dorado_bench/ automatically (matching GPU name and model inside the file).
#
# Usage:
#   bash scripts/make_dorado_benchmark.sh                  # fast and hac, input/pod5/kvar_100
#   bash scripts/make_dorado_benchmark.sh -m "fast hac sup" -i input/pod5/<dir> -d cuda:0
# Needs an NVIDIA GPU and a POD5 folder of at least a few hundred MB
# (Dorado stops with "Ran out of data while benchmarking" if the input is too small).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODELS="fast hac"
INPUT="$REPO_ROOT/input/pod5/kvar_100"
DEVICE="cuda:all"
OUT_DIR="${DORADO_BENCH_DIR:-$REPO_ROOT/dorado_bench}"
MODELS_DIR="${DORADO_MODELS_DIR:-$REPO_ROOT/models}"

while getopts "m:i:d:o:h" opt; do
    case $opt in
        m) MODELS="$OPTARG" ;;
        i) INPUT="$OPTARG" ;;
        d) DEVICE="$OPTARG" ;;
        o) OUT_DIR="$OPTARG" ;;
        h) sed -n '2,16p' "$0"; exit 0 ;;
        *) exit 1 ;;
    esac
done

command -v dorado > /dev/null || { echo "dorado not found in PATH (conda activate nanopore-bench)"; exit 1; }
[ -d "$INPUT" ] || { echo "POD5 folder not found: $INPUT"; exit 1; }
INPUT="$(cd "$INPUT" && pwd)"
mkdir -p "$OUT_DIR"; OUT_DIR="$(cd "$OUT_DIR" && pwd)"

gpu="gpu"
if command -v nvidia-smi > /dev/null; then
    gpu=$(nvidia-smi --query-gpu=name --format=csv,noheader 2> /dev/null | head -n 1)
elif [ -r /proc/device-tree/model ]; then
    gpu=$(tr -d '\0' < /proc/device-tree/model)
fi
slug=$(echo "${gpu:-gpu}" | tr '[:upper:]' '[:lower:]' | sed -E 's/(nvidia|geforce)//g; s/[^a-z0-9]+/_/g; s/^_+|_+$//g')

for m in $MODELS; do
    out="$OUT_DIR/${slug}_${m}.csv"
    work=$(mktemp -d)
    echo "==> $m on '$gpu' -> $out"
    if ( cd "$work" && dorado basecaller "$m" "$INPUT" --device "$DEVICE" \
            --models-directory "$MODELS_DIR" \
            --run-batchsize-benchmarks break --batchsize-benchmarks-file "$out" \
            -v > /dev/null 2> "$OUT_DIR/${slug}_${m}.log" ); then :; fi
    rm -rf "$work"
    if [ -s "$out" ]; then
        best=$(awk -F, '$4 > b {b = $4; s = $3} END {print s}' "$out")
        echo "    saved ($(wc -l < "$out") batch sizes tested, fastest: $best)"
    else
        echo "    FAILED, last lines of $OUT_DIR/${slug}_${m}.log:"
        tail -n 5 "$OUT_DIR/${slug}_${m}.log" | sed 's/^/    /'
    fi
done
echo "run_benchmark.sh uses these automatically (config.txt shows 'dorado_benchmark')."

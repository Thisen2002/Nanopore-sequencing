#!/usr/bin/env bash
# =============================================================================
# split_pod5.sh — split POD5 data into N files so the benchmark can run batches.
#
# MinKNOW usually writes many POD5 files already; use this when you have one big
# file (or a converted FAST5). Reads are dealt round-robin, so every part has a
# similar mix of read lengths.
#
# Usage: bash scripts/split_pod5.sh <input.pod5 | input_dir> <n_parts> [output_dir]
#   default output_dir: input/pod5/split_<n_parts>
# Convert FAST5 first if needed:  pod5 convert fast5 fast5_dir/ --output input/pod5/ --one-to-one fast5_dir/
# =============================================================================
set -euo pipefail

[ $# -ge 2 ] || { sed -n '2,12p' "$0"; exit 1; }
IN=$1; N=$2
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT=${3:-"$(cd "$SCRIPT_DIR/.." && pwd)/input/pod5/split_$N"}
[[ "$N" =~ ^[1-9][0-9]*$ ]] || { echo "n_parts must be a positive integer"; exit 1; }
command -v pod5 > /dev/null || { echo "pod5 not found: conda activate nanopore-bench"; exit 1; }

recursive=()
[ -d "$IN" ] && recursive=(-r)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

pod5 view "${recursive[@]}" -I -H "$IN" -o "$tmp/ids.txt"
total=$(wc -l < "$tmp/ids.txt")
[ "$total" -ge "$N" ] || { echo "Only $total reads: cannot make $N parts"; exit 1; }
awk -v n="$N" '{printf "part_%03d.pod5,%s\n", (NR - 1) % n + 1, $1}' "$tmp/ids.txt" > "$tmp/map.csv"

mkdir -p "$OUT"
pod5 subset "${recursive[@]}" "$IN" --csv "$tmp/map.csv" -o "$OUT" -t "$(nproc)" -f > /dev/null
echo "Split $total reads into $N files in $OUT"
ls -lh "$OUT"

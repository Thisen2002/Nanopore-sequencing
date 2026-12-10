#!/usr/bin/env bash
# =============================================================================
# get_test_data.sh — download the team's test POD5 data and split it into batches.
#
# Source: Zenodo record 17855622 (Dynamont, CC0 licence): DNA R10.4.1, 5 kHz raw
# signal, 10,000 randomly selected reads per file. Current chemistry, so Dorado
# 2.x can basecall it. Not dengue: use it for basecalling and harness tests.
#
#   dna_r10.4.1_5kHz_5mC_rep1_r10k.pod5   29.7 MB   very short reads -> smoke test
#       split into input/pod5/smoke_20      (20 files)
#   dna_r10.4.1_5kHz_s_aureus_r10k.pod5  459.6 MB   S. aureus -> capacity/streaming
#       split into input/pod5/saureus_40    (40 files of 250 reads)
#
# Usage: bash scripts/get_test_data.sh [--small-only]
# Files already downloaded (with the right checksum) are not downloaded again.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
RAW="$REPO_ROOT/input/pod5/raw"
BASE="https://zenodo.org/records/17855622/files"
SMALL_ONLY=false
case "${1:-}" in
    --small-only) SMALL_ONLY=true ;;
    -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
    "") ;;
    *) echo "Unknown option: $1"; exit 1 ;;
esac
command -v pod5 > /dev/null || { echo "pod5 not found: run 'conda activate nanopore-bench' first"; exit 1; }
command -v md5sum > /dev/null || { echo "md5sum not found"; exit 1; }
mkdir -p "$RAW"

fetch() {  # <zenodo file name> <local name> <md5>
    local remote=$1 local_name=$2 md5=$3 f="$RAW/$2"
    if [ -f "$f" ] && [ "$(md5sum "$f" | cut -d' ' -f1)" = "$md5" ]; then
        echo "Already downloaded: $local_name"
        return
    fi
    echo "Downloading $remote ..."
    curl -fL -o "$f.part" "$BASE/$remote?download=1"
    mv "$f.part" "$f"
    if [ "$(md5sum "$f" | cut -d' ' -f1)" != "$md5" ]; then
        echo "Checksum mismatch for $local_name: the download is damaged. Delete it and run again."
        exit 1
    fi
    echo "  checksum ok"
}

split_once() {  # <file> <parts> <output folder>
    local out="$REPO_ROOT/input/pod5/$3"
    if [ -d "$out" ] && [ "$(find "$out" -name '*.pod5' | wc -l)" -eq "$2" ]; then
        echo "Already split: input/pod5/$3 ($2 files)"
        return
    fi
    rm -rf "$out"
    bash "$SCRIPT_DIR/split_pod5.sh" "$RAW/$1" "$2" "$out" | head -1
}

fetch dna_r10.4.1_5kHz_5mC_rep1_r10k.pod5 5mC_rep1_r10k.pod5 3256b99abb84ab1685601719b3adca03
split_once 5mC_rep1_r10k.pod5 20 smoke_20

if ! $SMALL_ONLY; then
    fetch dna_r10.4.1_5kHz_s_aureus_r10k.pod5 s_aureus_r10k.pod5 2f283ecde85bac74e19376586bcb964c
    split_once s_aureus_r10k.pod5 40 saureus_40
fi

echo
echo "Test data ready:"
echo "  smoke test : input/pod5/smoke_20"
$SMALL_ONLY || echo "  capacity / streaming : input/pod5/saureus_40"

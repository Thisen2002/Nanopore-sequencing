#!/usr/bin/env bash
# =============================================================================
# get_reference.sh — download the alignment reference and a Kraken2 database.
#
# Usage:
#   bash scripts/get_reference.sh                     # DENV-2 reference only
#   bash scripts/get_reference.sh --kraken-viral      # + the team's Kraken2 viral DB
#   bash scripts/get_reference.sh --kraken URL        # + another prebuilt Kraken2 DB
#   bash scripts/get_reference.sh --accession ID ...  # another NCBI sequence
# Files that are already present are not downloaded again.
#
# Default reference: NC_001474.2, the NCBI RefSeq complete genome of
# Dengue virus 2 (~10.7 kb). Change it if your dataset is another serotype.
#
# Kraken2 database: --kraken-viral downloads the team's agreed database,
# k2_viral_20261022 (RefSeq viral index, 0.5 GB download, fits a Raspberry Pi).
# Everyone should use this same one so results are comparable. Other prebuilt
# databases: https://benlangmead.github.io/aws-indexes/k2 (pass the .tar.gz
# link with --kraken). Record the database name in your report.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ACCESSIONS=()
KRAKEN_URL=""
VIRAL_URL="https://genome-idx.s3.amazonaws.com/kraken/k2_viral_20261022.tar.gz"
while [ $# -gt 0 ]; do
    case $1 in
        --accession) ACCESSIONS+=("$2"); shift 2 ;;
        --kraken) KRAKEN_URL="$2"; shift 2 ;;
        --kraken-viral) KRAKEN_URL="$VIRAL_URL"; shift ;;
        -h|--help) sed -n '2,21p' "$0"; exit 0 ;;
        *) echo "Unknown option $1"; exit 1 ;;
    esac
done
[ ${#ACCESSIONS[@]} -gt 0 ] || ACCESSIONS=(NC_001474.2)

mkdir -p "$REPO_ROOT/input/reference" "$REPO_ROOT/db"
for acc in "${ACCESSIONS[@]}"; do
    out="$REPO_ROOT/input/reference/$acc.fasta"
    if [ -s "$out" ] && grep -q '^>' "$out"; then
        echo "Reference already present: $out ($(head -1 "$out"))"
        continue
    fi
    echo "Downloading $acc from NCBI..."
    curl -fsSL "https://eutils.ncbi.nlm.nih.gov/entrez/eutils/efetch.fcgi?db=nuccore&id=$acc&rettype=fasta&retmode=text" -o "$out"
    grep -q '^>' "$out" || { echo "Download of $acc did not return FASTA"; rm -f "$out"; exit 1; }
    echo "  $out  ($(grep -v '^>' "$out" | tr -d '\n' | wc -c) bases): $(head -1 "$out")"
done

if [ -n "$KRAKEN_URL" ]; then
    name=$(basename "$KRAKEN_URL" .tar.gz)
    dest="$REPO_ROOT/db/$name"
    if [ -f "$dest/hash.k2d" ] && [ -f "$dest/opts.k2d" ] && [ -f "$dest/taxo.k2d" ]; then
        echo "Kraken2 database already present: $dest"
        exit 0
    fi
    mkdir -p "$dest"
    echo "Downloading Kraken2 database $name ..."
    curl -fL "$KRAKEN_URL" | tar -xz -C "$dest"
    [ -f "$dest/hash.k2d" ] || { echo "No hash.k2d after extracting: check the URL"; exit 1; }
    echo "  Kraken2 database: $dest  ($(du -sh "$dest" | cut -f1)); use it with -k $dest"
fi

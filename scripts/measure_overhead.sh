#!/usr/bin/env bash
# =============================================================================
# measure_overhead.sh — check that the measurement tools barely affect results.
#
# Runs the same pipeline run REPEATS times with monitors on and REPEATS times
# with monitors off (-M), in alternating order (on/off, off/on, ...) so slow
# drift such as heat affects both equally. It then compares the makespans:
#   overhead % = (mean_on - mean_off) / mean_off x 100
# with a 95% confidence interval (Welch's t). The overhead is confirmed below
# the limit (default 2%) only when the whole interval is below it.
#
# Usage: bash scripts/measure_overhead.sh <device_name> [run_benchmark.sh options...]
#   e.g. bash scripts/measure_overhead.sh server -i input/pod5/split_8 -b 2
#        bash scripts/measure_overhead.sh pi5 -q input/fastq/server_fast -b 2
# Use a fixed, simple setup: no -P, -A, -B, -M or -l (the script sets those).
#
# Environment:
#   REPEATS=5       runs per condition (more repeats give a narrower interval)
#   COOLDOWN=30     seconds between runs
#   ON_EXTRA="-p"   extra options for the "on" runs only, to include perf (-p)
#                   or cgroups (-g, needs root) in the overhead being measured
#   LIMIT_PCT=2     overhead limit from the run protocol
# =============================================================================
set -uo pipefail

[ $# -ge 1 ] || { sed -n '2,24p' "$0"; exit 1; }
DEVICE_NAME=$(printf '%s' "$1" | tr -c 'A-Za-z0-9.-' '-'); shift
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
REPEATS="${REPEATS:-5}"
COOLDOWN="${COOLDOWN:-30}"
ON_EXTRA="${ON_EXTRA:-}"
LIMIT_PCT="${LIMIT_PCT:-2}"
[[ "$REPEATS" =~ ^[2-9]$|^[1-9][0-9]+$ ]] || { echo "REPEATS must be at least 2"; exit 1; }
for a in "$@"; do
    case $a in -P|-A|-B|-M|-l) echo "Do not pass $a: this script controls it"; exit 1 ;; esac
done

TAG="ovh_${DEVICE_NAME}_$(date +%Y%m%d_%H%M%S)"
INDEX="$REPO_ROOT/output/runs/run_index.tsv"
OUT="$REPO_ROOT/output/overhead_$TAG.txt"

run_one() {  # <on|off> <repeat>
    local cond=$1 r=$2 args=("$@")
    args=("${args[@]:2}")
    local extra=()
    if [ "$cond" = on ]; then
        # shellcheck disable=SC2206
        [ -n "$ON_EXTRA" ] && extra=($ON_EXTRA)
    else
        extra=(-M)
    fi
    echo "  [$cond, repeat $r]"
    bash "$SCRIPT_DIR/run_benchmark.sh" "${args[@]}" ${extra[@]+"${extra[@]}"} -l "${TAG}_${cond}_r$r" > /dev/null 2>&1 \
        || echo "    run failed (see output/runs/*_${TAG}_${cond}_r$r/logs)"
}

echo "Overhead test $TAG: $REPEATS runs with monitors on${ON_EXTRA:+ ($ON_EXTRA)} and $REPEATS off"
total=$((REPEATS * 2)); n=0
for r in $(seq 1 "$REPEATS"); do
    if [ $((r % 2)) -eq 1 ]; then order=(on off); else order=(off on); fi
    for cond in "${order[@]}"; do
        run_one "$cond" "$r" "$@"
        n=$((n + 1))
        [ "$n" -lt "$total" ] && sleep "$COOLDOWN"
    done
done

[ -f "$INDEX" ] || { echo "No run index found"; exit 1; }
awk -F'\t' -v tag="$TAG" -v lim="$LIMIT_PCT" '
    # two-sided 95% t critical values for small degrees of freedom
    function tcrit(df) {
        split("12.71 4.30 3.18 2.78 2.57 2.45 2.36 2.31 2.26 2.23 2.20 2.18 2.16 2.14 2.13 2.12 2.11 2.10 2.09 2.09 2.08 2.07 2.07 2.06 2.06 2.06 2.05 2.05 2.05 2.04", t, " ")
        df = int(df); if (df < 1) df = 1; return df <= 30 ? t[df] : 1.96
    }
    NR == 1 {for (i = 1; i <= NF; i++) h[$i] = i; next}
    index($(h["label"]), tag "_") == 1 && $(h["status"]) == "ok" {
        c = ($(h["label"]) ~ /_on_r[0-9]+$/) ? "on" : "off"
        x = $(h["makespan_s"]); n[c]++; s[c] += x; ss[c] += x * x; v[c] = v[c] " " x
    }
    END {
        if (n["on"] < 2 || n["off"] < 2) {print "Not enough successful runs to compare"; exit 1}
        for (c in n) {m[c] = s[c] / n[c]; var[c] = (ss[c] - n[c] * m[c] * m[c]) / (n[c] - 1); if (var[c] < 0) var[c] = 0}
        d = m["on"] - m["off"]
        se2 = var["on"] / n["on"] + var["off"] / n["off"]; se = sqrt(se2)
        df = (se2 > 0) ? se2 * se2 / ((var["on"] / n["on"]) ^ 2 / (n["on"] - 1) + (var["off"] / n["off"]) ^ 2 / (n["off"] - 1)) : 1
        tc = tcrit(df)
        pct = d / m["off"] * 100; lo = (d - tc * se) / m["off"] * 100; hi = (d + tc * se) / m["off"] * 100
        printf "Makespan with monitors on : mean %.2f s, sd %.2f s, n=%d  (%s )\n", m["on"], sqrt(var["on"]), n["on"], v["on"]
        printf "Makespan with monitors off: mean %.2f s, sd %.2f s, n=%d  (%s )\n", m["off"], sqrt(var["off"]), n["off"], v["off"]
        printf "Overhead: %.2f%%   95%% CI [%.2f%%, %.2f%%]   (Welch df %.1f)\n", pct, lo, hi, df
        if (hi < lim) printf "Result: overhead is below %s%% (the whole interval is below the limit).\n", lim
        else if (lo >= lim) printf "Result: overhead is above %s%%: reduce monitoring (e.g. SAMPLE_INTERVAL=2, or leave out -p/-g).\n", lim
        else printf "Result: inconclusive: the interval includes %s%%. Run more repeats (REPEATS=10) or reduce run-to-run noise.\n", lim
    }' "$INDEX" | tee "$OUT"
echo "Saved: $OUT  (runs are labelled ${TAG}_on_r* / ${TAG}_off_r* in run_index.tsv)"

#!/usr/bin/env bash
# summarize_runs.sh: one row per run with the numbers used in the team run log.
#
# Usage:
#   bash scripts/summarize_runs.sh                 # all runs in output/runs
#   bash scripts/summarize_runs.sh 'laptop_s4_'    # runs whose label matches a regex
#   bash scripts/summarize_runs.sh 'pi_' output    # other output root
#
# Columns: label, batches, makespan_s, finished_per_min (streaming), latency p50/p95/max,
# keeps_up, max queue before basecalling and before analysis, mean wall time per stage,
# background program speed (stress-ng bogo ops per second, real time), whole-run energy
# (CPU package and GPU, joules; v3.3.1+).
set -u
PATTERN="${1:-.}"
OUT_ROOT="${2:-output}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 1

printf 'label\tbatches\tmakespan_s\tfinished_per_min\tp50_s\tp95_s\tmax_s\tkeeps_up\tq_basecall\tq_analysis\tbasecall_s\tqc_s\talign_s\tclassify_s\tbg_bogo_ops_s\tcpu_energy_j\tgpu_energy_j\n'
for d in "$OUT_ROOT"/runs/run_*; do
    [ -f "$d/summary.txt" ] || continue
    label=$(basename "$d" | sed -E 's/^run_[0-9]{8}_[0-9]{6}_//')
    [[ "$label" =~ $PATTERN ]] || continue
    s="$d/summary.txt"
    batches=$(awk -F'\t' 'NR > 1 && $2 != "all" {b[$2] = 1} END {print length(b)}' "$d/stages.tsv")
    mk=$(awk '/^  Makespan/ {print $(NF-1); exit}' "$s")
    fpm=$(awk -F: '/finished per minute/ {gsub(/ /, "", $2); print $2; exit}' "$s")
    lat=$(awk '/Latency arrival -> result/ {for (i = 1; i <= NF; i++) {if ($i == "p50") a = $(i+1); if ($i == "p95") b = $(i+1); if ($i == "max") c = $(i+1)}; print a "\t" b "\t" c; exit}' "$s" | tr -d 's')
    keeps=$(awk -F': *' '/Keeps up with arrivals/ {split($2, x, " "); print x[1]; exit}' "$s")
    q=$(awk '/Max queue:/ {gsub(/,/, ""); for (i = 1; i <= NF; i++) {if ($i == "basecalling") a = $(i+1); if ($i == "analysis" && b == "") b = $(i+1)}; print a "\t" b; exit}' "$s")
    stg=$(awk -F'\t' 'NR > 1 && $2 != "all" {w[$3] += $6; n[$3]++}
          END {for (k = 1; k <= 4; k++) {st = (k == 1 ? "basecall" : k == 2 ? "qc" : k == 3 ? "align" : "classify");
                   printf "%s%s", (k > 1 ? "\t" : ""), (n[st] ? sprintf("%.2f", w[st] / n[st]) : "NA")}}' "$d/stages.tsv")
    bg=NA
    if [ -f "$d/monitor/background.log" ]; then
        bg=$(awk '/metrc:/ && $5 ~ /^[0-9]+$/ {print $(NF-1); exit}' "$d/monitor/background.log")
        [ -n "$bg" ] || bg=NA
    fi
    ecpu=$(awk '/Energy, CPU package/ {print ($5 ~ /^[0-9]+$/ ? $5 : "NA"); exit}' "$s"); egpu=$(awk '/Energy, GPU/ {print ($5 ~ /^[0-9]+$/ ? $5 : "NA"); exit}' "$s")
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$label" "$batches" "${mk:-NA}" "${fpm:-NA}" \
        "${lat:-NA	NA	NA}" "${keeps:-NA}" "${q:-NA	NA}" "$stg" "$bg" "${ecpu:-NA}" "${egpu:-NA}"
done

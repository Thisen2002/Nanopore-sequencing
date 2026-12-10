#!/usr/bin/env bash
cd ~/fyp/nanopore_pipeline
REF=input/reference/kvariicola_GCA_000828055.2.fasta
KV=input/pod5/kvar_100
run() {   # run <label> <input folder> <other options...>
  local label=$1 input=$2; shift 2
  echo "=== $(date +%H:%M) start $label"
  if bash scripts/run_benchmark.sh -i "$input" -r "$REF" "$@" -l "$label" > "logs_night1/$label.log" 2>&1
  then echo "    $(date +%H:%M) ok"; else echo "    $(date +%H:%M) FAILED (see logs_night1/$label.log)"; fi
  echo "    cooling down 5 min"; sleep 300
}

# 1. Background interference at the comfortable rate
run laptop_kvar_stream_a10_bgcpu8  $KV -b 1 -A 10 -P -C -m fast -B "stress-ng --cpu 8 --metrics-brief"
run laptop_kvar_stream_a10_bgmem   $KV -b 1 -A 10 -P -C -m fast -B "stress-ng --vm 1 --vm-bytes 40% --metrics-brief"

# 2. Batch size (Dorado startup cost); -b 1 already done
run laptop_kvar_seq_fast_b2        $KV -b 2 -m fast
run laptop_kvar_seq_fast_b5        $KV -b 5 -m fast

# 3. hac model (warm-up first, then measure)
run warmup_hac_kvar                input/pod5/warmup_kvar -b 1 -m hac
run laptop_kvar_seq_hac            $KV -b 1 -m hac
run laptop_kvar_stream_a12_hac     $KV -b 1 -A 12 -P -C -m hac

# 4. Repeats 2 and 3 of the main fast configurations
run laptop_kvar_seq_fast_r2        $KV -b 1 -m fast
run laptop_kvar_stream_a10_r2      $KV -b 1 -A 10 -P -C -m fast
run laptop_kvar_stream_a6.5_r2     $KV -b 1 -A 6.5 -P -C -m fast
run laptop_kvar_seq_fast_r3        $KV -b 1 -m fast
run laptop_kvar_stream_a10_r3      $KV -b 1 -A 10 -P -C -m fast
run laptop_kvar_stream_a6.5_r3     $KV -b 1 -A 6.5 -P -C -m fast

echo "=== $(date +%H:%M) ALL DONE"

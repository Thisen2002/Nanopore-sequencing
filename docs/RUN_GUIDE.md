# Nanopore pipeline v3.2 — quick run guide

The full team guide (explanations, expected results, troubleshooting) is the shared
doc "Nanopore pipeline v3.1 — team run guide" (updated for v3.2). This file is the command sheet for
running offline, e.g. on the server. Replace everything in `< >` with a real value;
`<device>` is your label, e.g. `laptopB` or `server`.

## 1. Set up (once per device)

```bash
mkdir -p ~/fyp && cd ~/fyp                     # a folder path WITHOUT spaces
git clone -b pipeline-v3.2 https://github.com/Thisen2002/Nanopore-sequencing.git nanopore_pipeline
cd nanopore_pipeline

bash scripts/setup.sh --with-dorado            # x86-64 laptop/server: downloads Dorado 2.1.2
# or: bash scripts/setup.sh --dorado-path </path/to/dorado-2.1.2-linux-x64>   (Dorado already downloaded)
# or: bash scripts/setup.sh                    (Jetson: install Dorado by hand; Raspberry Pi: no Dorado)
# add --no-apt if system packages are already installed / no sudo
```

Close the terminal, open a new one:

```bash
cd ~/fyp/nanopore_pipeline
conda activate nanopore-bench                  # in EVERY new terminal
bash scripts/setup.sh --check                  # all required items [ok]
dorado --version                               # 2.1.2
echo $DORADO_MODELS_DIR                        # .../nanopore_pipeline/models
```

On a machine with an NVIDIA GPU, save Dorado's GPU benchmark once (after step 2,
needs a few hundred MB of POD5, e.g. the main dataset):

```bash
bash scripts/make_dorado_benchmark.sh -i input/pod5/<big folder>   # writes dorado_bench/<gpu>_fast.csv, _hac.csv
```

Every run then shows `dorado_benchmark  .../dorado_bench/...csv` in `config.txt`.
Without it, each batch spends seconds (laptop) to minutes (some servers) benchmarking.

## 2. Reference, Kraken2 database, test data

```bash
bash scripts/get_reference.sh --kraken-viral   # NC_001474.2 + k2_viral_20261022
bash scripts/get_test_data.sh                  # input/pod5/smoke_20 and input/pod5/saureus_40
# slow connection: bash scripts/get_test_data.sh --small-only
```

## 3. Smoke test (about 30 s on a GPU)

```bash
bash scripts/run_benchmark.sh -i input/pod5/smoke_20 -b 4 -m fast -l <device>_smoke
```

Check: `[status: ok]`, stages basecall/qc/align/classify present, `model / device`
shows `cuda:all` on an NVIDIA machine. Few reads pass QC with this file: expected.

## 4. Capacity (one batch at a time)

```bash
bash scripts/run_benchmark.sh -i input/pod5/saureus_40 -b 1 -m fast -l <device>_saureus_seq_fast
```

Write down: makespan ÷ 40 (seconds per batch, T) and basecall wall_s ÷ 40 (B).
First laptop: T ≈ 5.3 s, B ≈ 4.8 s, ≈ 199,000 bases/s.

Other models — warm up first (model download), then measure:

```bash
mkdir -p input/pod5/warmup && cp input/pod5/saureus_40/part_001.pod5 input/pod5/warmup/
bash scripts/run_benchmark.sh -i input/pod5/warmup -b 1 -m hac -l warmup_hac
bash scripts/run_benchmark.sh -i input/pod5/saureus_40 -b 1 -m hac -l <device>_saureus_seq_hac
```

## 5. Streaming (three rates from your B; cool down between runs)

```bash
bash scripts/run_benchmark.sh -i input/pod5/saureus_40 -b 1 -A <1.6×B> -P -C -m fast -l <device>_stream_slow
bash scripts/run_benchmark.sh -i input/pod5/saureus_40 -b 1 -A <1.0×B> -P -C -m fast -l <device>_stream_limit
bash scripts/run_benchmark.sh -i input/pod5/saureus_40 -b 1 -A <0.6×B> -P -C -m fast -l <device>_stream_fast
```

First laptop used `-A 8`, `-A 5`, `-A 3`. Read "Per-batch latency and queues" and
"Keeps up" in each summary. Interference: repeat the slow rate with
`-B "stress-ng --cpu 8 --metrics-brief"`.

## 6. Monitoring overhead (before collecting experiment data)

```bash
bash scripts/measure_overhead.sh <device> -i input/pod5/saureus_40 -b 2 -m fast
```

About 30 minutes. Needs "overhead is below 2%"; if inconclusive, `REPEATS=10` in front.

## 7. Full matrix

```bash
DRY_RUN=1 ARRIVALS="<slow> <limit> <fast>" bash scripts/run_matrix.sh <device> -i input/pod5/saureus_40 -b 1
MODELS=fast REPEATS=1 BACKGROUND_NAMES="none cpu" ARRIVALS="<slow> <limit> <fast>" bash scripts/run_matrix.sh <device> -i input/pod5/saureus_40 -b 1
```

Jetson: add `-d cuda:all`. Raspberry Pi: `-q <fastq folder>` instead of `-i ...`.

## Rules

Plugged in · same cooling and position · same governor / Jetson power mode · nothing
else running · discard the first run per model · same zip, Dorado 2.1.2, reference
and database · at least 3 repeats · always `-l <device>_<what>`.

## Common problems

| Problem | Fix |
|---|---|
| `lib-pod5` / pip fails during setup | `environment.yml` must say `python=3.12`; `conda env remove -n nanopore-bench -y`; run setup again |
| `dorado [no]` | `bash scripts/setup.sh --no-apt --no-conda --dorado-path <dorado folder>`; new terminal |
| `syntax error near unexpected token 'newline'` | a `< >` placeholder was pasted as-is |
| No / several reference(s) or database(s) | `bash scripts/get_reference.sh --kraken-viral`; keep one of each, or pass `-r` / `-k` |
| `WARN: No saved Dorado benchmark` | `bash scripts/make_dorado_benchmark.sh -m <model> -i <big POD5 folder>` |
| `Ran out of data while benchmarking` | give `make_dorado_benchmark.sh` a bigger POD5 folder (`-i`) |
| `sudo: ... '-E' is ignored` | use `sudo env "PATH=$PATH" DORADO_MODELS_DIR="$PWD/models" ...` |
| Results table for many runs | `bash scripts/summarize_runs.sh '<label regex>'` |
| CUDA / out-of-memory in basecalling | see `output/runs/<run_id>/logs/b001_basecall.log`; try `DORADO_EXTRA="--batchsize 64"` |
| Data is R9.4.1 or 4 kHz (e.g. seaweed set) | cannot be basecalled by Dorado ≥ 1.0; use R10.4.1 5 kHz data |

# Nanopore pipeline benchmark — workload-aware Linux resource allocation

Group 13 FYP · pipeline **version 3.1** (streaming). Step-by-step team guide: `docs/RUN_GUIDE.md`.

This repository runs a realistic Nanopore analysis pipeline as a **workload** and
records how each stage uses the machine (CPU, memory, I/O, pressure stalls,
temperature, frequency, GPU, energy), alone and under interference, and whether
the device **keeps up with the sequencer** when data arrives during a run. It is
the measurement base for the Observe and Understand steps and the test harness
for the allocator (Design, Implement and test).

The genomics tools are used unchanged with standard settings; the research
contribution is on the operating-system side.

```
POD5 ─► basecall ─► qc ─┬─► align     (minimap2 + samtools)
       (Dorado)  (seqkit)└─► classify  (Kraken2)
FASTQ ────────────►  (-q: start here — Raspberry Pi and other devices without Dorado)
```

| Stage | Tool | What it stresses |
|---|---|---|
| basecall | Dorado (`fast` / `hac` / `sup` models, GPU or CPU) | GPU, CPU, POD5 reads |
| qc | seqkit (length ≥ 200, mean Q ≥ 10) | storage I/O |
| align | minimap2 `map-ont` → samtools sort/index | CPU, memory |
| classify | Kraken2 | memory (database), CPU |

## Repository layout

```
VERSION                    pipeline version (recorded with every run)
environment.yml            conda environment (seqkit, minimap2, samtools, kraken2, pod5)
scripts/
  setup.sh                 one-time setup + readiness check for a device
  get_reference.sh         DENV-2 reference (NCBI NC_001474.2) + Kraken2 viral DB (--kraken-viral)
  get_test_data.sh         team test POD5 data (Zenodo, R10.4.1 5 kHz) + split into batches
  split_pod5.sh            split POD5 data into N files for batching
  make_dorado_benchmark.sh save Dorado's GPU batch-size benchmark once per GPU and model
  run_benchmark.sh         run the pipeline once and record all metrics
  summarize_runs.sh        one row per run (times, latency, queues, per-stage means)
  run_matrix.sh            run the full experiment matrix on one device
  measure_overhead.sh      check that monitoring costs less than 2% of run time
night1.sh … night4.sh      the laptop night runs (see the team run log)
dorado_bench/                                          saved Dorado benchmarks (not in git)
input/pod5/  input/fastq/  input/reference/  db/      data (not in git)
output/runs/<run_id>/                                  results (not in git)
```

## 1. Set up a device (once)

```bash
bash scripts/setup.sh                 # apt packages (sudo), conda env, readiness report
bash scripts/setup.sh --with-dorado   # x86-64 machines that will basecall (downloads Dorado 2.1.2)
bash scripts/setup.sh --dorado-path /path/to/dorado-2.1.2-linux-x64   # use a Dorado you already have
conda activate nanopore-bench         # in a NEW terminal
bash scripts/setup.sh --check         # re-check at any time
```

Setup also sets `DORADO_MODELS_DIR` to `models/` in this folder, so Dorado downloads
each model once instead of in every run. Discard the first run with each model anyway.

**Save Dorado's GPU benchmark (every GPU device, once per model).** Each batch starts
a new Dorado. On a GPU without a built-in batch size, every new Dorado first benchmarks
the GPU: about 2.5 s per batch on an RTX 3050 laptop GPU (half of all basecalling time),
minutes on some server GPUs. That time is counted as basecalling unless a saved
benchmark is used:

```bash
bash scripts/make_dorado_benchmark.sh            # fast and hac; -m "fast hac sup", -i <big POD5 folder>
```

The input must be a few hundred MB or more (Dorado stops with "Ran out of data while
benchmarking" otherwise). `run_benchmark.sh` then finds the file in `dorado_bench/` by
itself (it matches the GPU name and model written inside the file), adds it to the
Dorado command and records it in `config.txt` as `dorado_benchmark`. It warns when no
file matches.

**Running as root (cgroups `-g`, perf `-p`):** some systems' `sudo` ignores `-E`, which
drops the conda variables. Use `sudo env "PATH=$PATH" DORADO_MODELS_DIR="$PWD/models" …`,
or start a night script that sets them itself.

Commit the `environment.lock.<arch>.yml` file that setup writes, so every device
runs the same tool versions. Avoid spaces in the folder path.

**Jetson:** Dorado's Linux ARM builds support Jetson Orin and Thor (JetPack 6.2+);
install the linux-arm64 build by hand from https://github.com/nanoporetech/dorado.
Older Jetsons (Nano, TX2, Xavier) are not supported. Fix the power mode
(`nvpmodel`) for each experiment and record it.

**Raspberry Pi:** Dorado has no Raspberry Pi build (its Linux ARM builds are for
NVIDIA Jetson/DGX only). Basecall on the server, a laptop or the Jetson, copy the
FASTQ to the Pi, and run with `-q`. Enable PSI by adding ` psi=1` to the end of
`/boot/firmware/cmdline.txt` and rebooting.

## 2. Get the data

```bash
bash scripts/get_reference.sh --kraken-viral        # reference + team Kraken2 DB (k2_viral_20261022)
bash scripts/get_test_data.sh                       # test POD5: input/pod5/smoke_20 and input/pod5/saureus_40
cp /path/to/run/*.pod5 input/pod5/                  # your own data, if any
bash scripts/split_pod5.sh input/pod5/run.pod5 24   # only if you have one big file
```

The test data is R10.4.1 5 kHz signal from Zenodo record 17855622 (CC0): fine for
basecalling and harness tests, but not dengue, so alignment maps ~0%. R9.4.1 or
4 kHz data (e.g. the in-house seaweed set) cannot be basecalled by Dorado 1.0 or later.

Streaming runs need **many batches** (about 20 or more, so latency percentiles mean
something): use many POD5 files and a small `-b` (e.g. `-b 1`). MinKNOW output
already has many files. Record where every dataset, reference and database came from.

## 3. Run once

Every run is the **full pipeline**: basecall (POD5 mode) → QC → alignment and
classification. A reference and a Kraken2 database are required. If you don't pass
`-r` / `-k`, the script uses the only reference in `input/reference/` and the only
database folder in `db/`, and stops with a clear message if one is missing or there
are several to choose from.

```bash
# GPU server: streaming, one file arrives every 60 s, stages overlap
bash scripts/run_benchmark.sh -i input/pod5/split_24 -b 1 -A 60 -P -C -m fast -l smoke

# Jetson (Orin/Thor): same, GPU basecalling on ARM
bash scripts/run_benchmark.sh -i input/pod5/split_24 -b 1 -A 60 -P -C -d cuda:all -l jetson_smoke

# Raspberry Pi, from FASTQ basecalled elsewhere, one batch every 60 s
bash scripts/run_benchmark.sh -q input/fastq/server_fast -b 1 -A 60 -C -l pi_smoke
```

### Processing modes

| Mode | Options | What happens | Use it for |
|---|---|---|---|
| Sequential | (none) | One batch at a time through every stage; all data available at the start | Each stage measured **alone** (baseline) |
| Pipelined | `-P` | Basecalling never waits for analysis; basecalled batches queue for analysis | Maximum throughput with overlapping stages |
| Streaming | `-A SEC` (+ `-P`) | A new batch **arrives every SEC seconds**, like files written by a sequencer during a run; a real queue builds up if the device falls behind | **Keeping pace with the sequencer**, latency, queues; testing the allocator |

Add `-C` to run alignment and classification of a batch at the same time, and
`-W N` (with `-P`) to let N analysis workers take batches from the queue at once.
How many batches or stages run at once is one of the things the allocator controls.

**Choosing the arrival interval (`-A`).** Base it on a real run: the time between
POD5 files written by MinKNOW for the reads per batch you use (or total run time ÷
number of files). Then also test a slower and a faster rate, so you see the
device comfortably keeping up, at its limit, and overloaded.

### Other options

`-h` shows all: `-m` model, `-d` device (`auto`/`cpu`/`cuda:all`; `auto` uses the GPU
on NVIDIA machines and Jetsons), `-t` threads per stage, `-b` files per batch,
`-B "cmd"` background load, `-g` per-stage cgroups (root), `-p` perf counters,
`-M` monitors off (overhead test only), `-S` skip a stage on purpose (recorded),
`-l` label.

Fixed allocations (the baseline for the allocator) use per-stage cgroup limits:

```bash
sudo env "PATH=$PATH" LIMIT_align_CPUS=2-3 LIMIT_classify_MEM_MAX=1G \
     bash scripts/run_benchmark.sh -q input/fastq/server_fast -b 1 -A 60 -C -g -l pi_fixed
```

## 4. Results

Each run writes `output/runs/<run_id>/`:

| File | Contents |
|---|---|
| `config.txt` | pipeline version, device, kernel, governor, GPU, tool versions, every option |
| `stages.tsv` | one row per stage and batch: start/end, wall and CPU time, peak memory, context switches, page faults, disk I/O, PSI (system and per cgroup), IPC, cache misses, temperature, frequency, swap, free memory, GPU, energy |
| `events.tsv` | one row per batch: arrival, basecall start/end, ready, analysis start/end, **basecall wait, queue wait, latency** (arrival → result) |
| `queue_timeline.tsv` | how many batches wait for basecalling and for analysis, over time (for plots) |
| `quality.tsv` | per batch: reads/bases in and after QC, mean quality, N50, % mapped, % classified |
| `summary.txt` | totals, latency p50/p95/max, queues, keeps-up verdict, per-stage tables |
| `logs/`, `monitor/` | tool logs, raw per-second samples, mpstat, iostat, background output |

`output/runs/run_index.tsv` has one line per run, including latency p50/p95, the
largest analysis queue and `keeps_up`. (If an index from an older version exists,
it is renamed `run_index.old_<date>.tsv` and a new one is started.)

**Keeps up** (streaming runs only) = `yes` when batches finish about as fast as they
arrive (finish rate ≥ 95% of the arrival rate) **and** latency does not grow during
the run (mean latency of the last third of batches ≤ 1.25 × the first third). The
raw times in `events.tsv` let you apply a different rule in the analysis.
Queue counts ignore waits shorter than 0.25 s (timing jitter; `QUEUE_MIN_WAIT`).

## 5. Experiment workflow

**Step 0 — monitoring overhead (once per device, before any data collection).**
Runs the same configuration repeatedly with monitors on and off (alternating) and
reports the overhead with a 95% confidence interval; it is confirmed below 2% only
when the whole interval is below 2%:

```bash
bash scripts/measure_overhead.sh server -i input/pod5/split_24 -b 2
ON_EXTRA="-p" bash scripts/measure_overhead.sh server -i input/pod5/split_24 -b 2   # include perf
```

| Step (methodology) | What to run | Gap |
|---|---|---|
| 1 Observe | `run_matrix.sh` on every device: models × sequential / streaming (several arrival rates) × background load × repeats | G1 |
| 2 Understand | Each stage alone (sequential) vs. together (streaming) and with background load: slowdown, per-stage PSI, queues, latency | G2, G4 |
| 3 Design | Allocator reads cgroup PSI and sets cpuset, cpu.max, memory.high, batch concurrency (`-W`), model | G3, G5 |
| 4 Implement and test | Allocator vs. default Linux and fixed `LIMIT_*` allocations on the Pi/Jetson, streaming with background load | G6 |

```bash
# preview, then run
DRY_RUN=1 ARRIVALS="120 60 30" bash scripts/run_matrix.sh server -i input/pod5/split_24 -b 1
ARRIVALS="120 60 30" bash scripts/run_matrix.sh server -i input/pod5/split_24 -b 1
ARRIVALS="120 60 30" bash scripts/run_matrix.sh jetson -i input/pod5/split_24 -b 1 -d cuda:all
ARRIVALS="120 60 30" bash scripts/run_matrix.sh pi5 -q input/fastq/server_fast -b 1
```

With `ARRIVALS` set, the default modes are `seq` (stage-alone baseline),
`stream_seq` (arrivals, one batch at a time) and `stream_conc` (arrivals, stages
overlapping, align + classify together). Without it: `seq pipe pipe_conc`.
`MODELS`, `MODES`, `BACKGROUND_NAMES`, `REPEATS`, `COOLDOWN` can be changed; see
the header of `run_matrix.sh`. Start small (`MODELS=fast REPEATS=1`) to check timing.

To measure how much the pipeline slows other programs (the "other programs keep
their performance" criterion), also run each background command alone for the same
time, e.g. `timeout -s INT 600 stress-ng --cpu 2 --metrics-brief`, and compare its
`bogo ops/s` with the value in the run's `summary.txt`.

Good practice for comparable numbers: same CPU governor (or Jetson power mode) on
every run, nothing else running, the device plugged in, `DROP_CACHES=1` (as root)
for cold-cache runs, and at least 3 repeats.

## Scope

In scope: measuring the pipeline, interference, keeping pace with the sequencer,
and allocation through existing Linux mechanisms (cgroups, CPU affinity/cpuset,
frequency, PSI), including how many batches or stages run at once and choosing
between existing models/tools.
Out of scope: CPU scheduling algorithms, priorities and time slices (the other
part of the project), read-level real-time (adaptive) sequencing, new biological
methods, kernel or hardware changes, and tuning the genomics tools for better
biological results.

## Version history

- **v3.3.2** — `BG_FREEZE` freezes the `-B` background program with cgroup `cgroup.freeze` (needs `-g`): `always`, `queue:N` (frozen while N or more batches wait, released when none wait: a first feedback controller), or `cycle:ON:OFF`; the summary reports how long it was frozen. `night7.sh` (freezing, very hard caps, a memory limit on classification, desktop on vs off).
- **v3.3.1** — Whole-run energy in `summary.txt` (CPU package from RAPL, GPU from `nvidia-smi` power samples, CPU joules per million bases) and in `summarize_runs.sh` (`cpu_energy_j`, `gpu_energy_j`); `LIMIT_<stage>_MEM_HIGH` (cgroup `memory.high`); `DATA_ROOT` to keep a run's working files elsewhere, e.g. in RAM (`/dev/shm`); `night6.sh`. The analysis itself (tools, models, settings) is unchanged.
- **v3.3** — `LIMIT_<stage>_CPU_WEIGHT` (cgroup `cpu.weight`, a share instead of a cap) and `LIMIT_<stage>_IO_MAX` (cgroup `io.max`, disk bandwidth limit); `WRAP_<stage>` to run a stage under `taskset`, `nice`, `chrt`, `ionice` or any launcher without cgroups; `night5.sh` (core scaling with cpusets, `taskset` and CPU hotplug, threads, cgroup and non-cgroup scheduling mechanisms, disk-heavy neighbour, CPU frequency and power caps, CPU basecalling reference).
- **v3.2.1** — `summarize_runs.sh`: background speed column fixed (it showed `(usr+sys` instead of the stress-ng `bogo ops/s` value).
- **v3.2** — Saved Dorado batch-size benchmark: `scripts/make_dorado_benchmark.sh` and
  automatic use in `run_benchmark.sh` (`dorado_benchmark` in `config.txt`, warning when
  missing); without it every batch re-benchmarks the GPU. `scripts/summarize_runs.sh`
  (one results row per run, including background `bogo ops/s`); `night3.sh` and
  `night4.sh`; `sudo env` instead of `sudo -E` in examples.
- **v3.1** — `setup.sh --dorado-path` (link an existing Dorado) and a fixed Dorado model
  folder (`models/`); warning for folder paths with spaces; `get_reference.sh --kraken-viral`
  and no re-downloads; `get_test_data.sh` (Zenodo POD5 with checksum check + split);
  summary fixes (`NA` instead of `N/A : N/A)` for empty alignments, latency trend only
  for streaming runs); team guide in `docs/RUN_GUIDE.md`.
- **v3** — Streaming: batches arrive on a schedule (`-A`), basecalling feeds a real
  queue that analysis workers (`-W`) take from, per-batch events, latency p50/p95,
  queue timeline and a keeps-up verdict; monitors-off switch (`-M`) and
  `measure_overhead.sh`; streaming modes in `run_matrix.sh`; Python pinned to 3.12.
- **v2** — Full pipeline required (reference and Kraken2 database found
  automatically, `-S` to skip on purpose); Jetson detection; setup, reference,
  split and matrix scripts.
- **v1** — Replaced the NanoGO wrapper: tools called directly, nothing interactive,
  alignment and classification added, BLAST/NanoPlot/Porechop removed (Dorado
  trims adapters), all input files processed, per-stage metrics over each stage's
  own time window.

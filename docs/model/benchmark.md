# TLC heap benchmark

[`benchmark.py`](benchmark.py) measures how much CPU, memory, GC and scratch
disk one positive [`check.py`](check.py) case uses in a fixed time window, at
one or more `-Xmx` values. It is a measurement of TLC on this machine, not a
model check: the stopped search is incomplete.

## Method

For each heap, in the order given, the harness:

1. runs `check.py <case>` with
   `JAVA_TOOL_OPTIONS="-Xmx<heap> -Xlog:gc:file=<run>/gc.log:uptime,level,tags"`
   and a private `TMPDIR` for TLC's state directory, so `check.py` keeps its
   usual `-fpmem 0.05` command and the Nix JDK's `-XX:+UseParallelGC`, with
   `--workers <n>` (TLC `-workers`, default 1);
2. samples the TLC JVM each second by default with `ps` (CPU time, RSS) and
   libproc `proc_pid_rusage` (physical footprint, disk read/written,
   pageins), plus load average, scratch size (`du`, every 2 s by default)
   and `memory_pressure`/swap (every 5 s);
3. attaches [`BenchmarkProbe.java`](BenchmarkProbe.java) to the JVM, which
   records generated/distinct/queued states, depth, heap and per-collector GC
   counters at the sampling interval, and calls `stop()` on TLC's
   `tlc2.tool:type=ModelChecker` MBean at `--stop-seconds` after launch.
   If the connection drops before the stop, the harness reattaches to the
   same child JVM and appends the new samples;
4. records the JVM identity (binary, architecture, Rosetta flag), `pmset`
   thermal/battery/low-power state, broker status and the top CPU processes
   before and after the run, then deletes the scratch directory.

A run passes only if `check.py` exits 0, no safety guard or backstop fired,
the probe invoked `stop()` and TLC printed final state counts.

The harness refuses to start below its 30 GiB free-disk reserve, at critical
macOS memory pressure, or off AC when `--require-ac` is set. It checks these
conditions during the run, requests a JMX stop if one is breached, and marks
the measurement unsuccessful even if final counts are available. The
`kern.memorystatus_vm_pressure_level` values 3 and 4 are critical; 0–2 are
not. `--min-disk-gib` changes the reserve. If TLC is still running 30 seconds
after a safety stop request, the harness sends SIGTERM to its isolated
process group even if the JMX probe is unresponsive.

The wall-clock backstop is checked independently of TLC's monotonic timeout.
If it fires, the harness sends SIGTERM only to its own isolated `check.py`/
TLC process group and reports a failed run. Sampling commands have bounded
timeouts; the backstop may be delayed by an in-flight sample or host sleep.
If the benchmark process receives SIGTERM, it also terminates that process
group and its probe rather than leaving TLC running. It also stops remaining
group members if the wrapper exits first. If group ownership cannot be
verified or the group does not stop, the harness reports an error rather
than signaling an unverified process. Normally finished runs delete scratch,
including TLC checkpoints; interruption may leave scratch, but the harness
does not support recovery of interrupted searches.

### Why JMX `stop()`

TLC 2.18's `-Dtlc2.TLC.stopAfter` arms a termination timer only for
simulation; the breadth-first `ModelChecker` uses it just to choose a final
checkpoint, so it does not stop the search. The always-registered
`ModelChecker` MBean's `stop()` stops processing the state queue, after which TLC
prints its normal summary (`N states generated, N distinct states found, N
states left on queue.`, depth and `Finished in`) and exits 0. That log also
says "Model checking completed. No error has been found." even though the
search was cut short; read it as "no error in the explored states". A
`--timeout` kill instead leaves only TLC's periodic progress lines, which
appear roughly once a minute after the first few seconds, so earlier
timeout-based samples have no comparable final counts.
The stable v1.7.4 jar (TLC 2.19) also produced final counts after `stop()`
in a short brokered smoke test.

## Reproduction

macOS only. Run inside the Nix shell and through the shared broker; write
evidence outside the checkout:

```bash
"$HOME/.local/bin/tuna" --port 49783 -- /usr/bin/caffeinate -s \
  nix develop -c python3 \
  docs/model/benchmark.py \
  --heaps 512m,1024m,2048m,2048m,1024m,512m \
  --require-ac \
  --out /tmp/tuna-tlc-benchmark
```

`--workers` takes comma-separated TLC worker counts paired with `--heaps`;
a single value of either applies to every run (default `1`).

TLC workers and broker weight are independent. Weight is a share of the
broker's concurrency slots, not a processor count. Capacity is
`min(processors/3, memoryGiB/4)` clamped to 2–8, or `tuna service
--capacity N` ([usage](../usage.md)). A multi-worker run should usually
reserve the whole broker (`--weight` equal to the capacity, 2 on the
Mac17,5) so it does not share cores with another heavy job. The default
heavy weight is already 2. The broker clamps a weight above capacity to
the capacity, so it also reserves the whole broker
([design](../design.md), #177).

Defaults: `--case Safety`, `--stop-seconds 60`, `--backstop-seconds 150`,
`--pause-seconds 10` between runs. Each invocation creates
`<out>/tlc-benchmark-<case>-<UTC stamp>/` with `context.json` (host, TLC
wrapper, git commit and worktree state), a combined `summary.json` and
`results.csv`, and one directory per run (`samples.csv`, `jmx.csv`, `gc.log`, `logs/`,
`summary.json`, conditions and memory snapshots). The probe is compiled with
the `javac` beside the JDK that the `tlc` wrapper executes. The stop deadline
is measured from the `check.py` process launch, including JVM startup.
The reported JMX state rates average successive pre-stop samples, rather than
dividing the final state count by 60 seconds; the last-ten rate uses the last
ten sample intervals, not necessarily ten seconds. CPU averages likewise
cover the observed pre-stop sampling interval; scratch is the last sample
before stop, up to approximately two seconds earlier at the default sampling
interval. The harness requires a clean worktree for attributable results;
`--allow-dirty` is only for diagnostic runs and records that fact.

For long runs, select and approve each duration before launching it. Run on
AC under `caffeinate -s`, use `--require-ac`, increase `--sample-seconds`
to reduce sampling overhead, and set `--backstop-seconds` beyond the
approved stop time with sufficient time for TLC to print its final counts.
Safety checks are scheduled every five seconds; in-flight sampling calls or
host sleep can delay them.

For a user-requested early stop, write a reason to `stop-request.txt` in the
active `runN-<heap>` evidence directory. The probe requests JMX `stop()`,
which can produce final counts. The harness currently classifies every such
request as a safety stop and exits nonzero, even when it was intentional;
record the actual reason. Ordinary SIGTERM cancellation may not produce final
counts. A generous but finite approved deadline leaves time for an earlier
cooperative stop while retaining the resource guards and backstop. The
harness does not support extending a running deadline or its backstops.

## Worker count: TLC 2.19 `Safety`, 2026-12-10

These runs measured TLC `-workers` (#132) at clean commit
[`ed7b562`](https://github.com/boumenot/tuna/commit/ed7b5626c2b0c9d750b640f6d7ac52b11d18afaf),
the head of #173 (squash-merged as `a6e7ab6`). The setup was:

- Mac17,5: 6 CPUs (2 performance + 4 efficiency), 8 GiB, macOS 26.7.3
  arm64, on AC under `caffeinate -s`.
- Zulu JDK 21.0.11, TLC 2.19 rev `5a47802`, `-Xmx2048m`, `-fpmem 0.05`,
  `--require-ac`.
- Each invocation was one shared-broker admission at weight 2, which is
  the whole broker (capacity 2).

The original plan was to reserve weight equal to the worker count. That is
impossible at the time, because weights above capacity were rejected
(they are now clamped, #177). The user accepted weight 2 for these runs.

### Pilot: 60 s, workers 1, 2, 4, 6

Workers 1, 2, 4 and 6 ran interleaved three times, 12 runs in total. Each
run used the default `--stop-seconds 60` and 10 s pauses. All runs stopped
on the JMX deadline without a violation or safety stop. All runs ended
with incomplete searches.

| Workers | Distinct states/s mean [range] | Speedup over 1 | Distinct at stop | JVM CPU avg (peak 5 s) | Peak RSS / footprint MiB | Peak heap used MiB | GC ms (max pause) |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | 22.5k [18.9k–27.1k] | 1.00× | 1.33M | 102% (121%) | 866 / 1065 | 840 | 931 (365) |
| 2 | 32.6k [28.2k–41.2k] | 1.45× | 1.92M | 194% (229%) | 948 / 1163 | 1030 | 1218 (149) |
| 4 | 49.1k [42.6k–56.3k] | 2.18× | 2.89M | 356% (410%) | 963 / 1294 | 1098 | 1434 (102) |
| 6 | 55.7k [48.8k–60.3k] | 2.48× | 3.27M | 425% (533%) | 955 / 1320 | 1175 | 1948 (207) |

The 4- and 6-worker ranges do not overlap the 1-worker range. Six workers
beat four in each round, by 3%, 15% and 25%, but their ranges overlap.
Scaling is sublinear, because four of the six cores are efficiency cores.
There were no full GCs. Host free memory stayed at or above 28%.

### 5 minutes: 6 workers

One run used `--stop-seconds 300`, `--backstop-seconds 420` and
`--sample-seconds 2`. It stopped at 300.0 s without a violation or safety
stop.

| Metric | Value |
| --- | --- |
| Distinct states/s, first 60 s | 57.8k (inside the pilot's 6-worker range) |
| Distinct states/s, by minute 2–5 | 44.7k, 36.7k, 46.5k, 36.1k |
| Distinct states/s, whole run | 44.5k |
| Distinct at stop (depth) | 13.28M (19) |
| JVM CPU avg (peak 5 s) | 443% (525%) |
| Peak RSS / footprint MiB | 1196 / 2121 |
| Peak heap used MiB | 1880 of 2048 |
| GC | 13.3 s (4.4%); one full GC at 186 s, 2022M → 92M in 146 ms |
| Host | free memory ≥ 28%; swap 6.7 → 7.4 GiB (host-wide); load avg ~9 |

The rate fell as the search deepened. One worker probably slows too, but
the 300 s 1- and 4-worker baselines were not run. As a result, the
speedup at 300 s is unmeasured, and this is a single run.

### Recommendation

- **Gate and CI runs keep `WORKERS = 1`** (the `check.py` default). With one
  worker, exploration order is deterministic, so counterexample traces and
  counts at a timed stop are reproducible. They are also comparable with
  every earlier record. Gate cases are small, so extra workers save little.
- **Exploratory and long runs on this Mac use 4–6 workers** with
  `--weight` equal to the capacity (2). That gives about 2.2–2.5× the
  1-worker rate in the first minute, using about 3.6–4.4 cores. Expect the
  machine to be busy, and do not compare their counts with 1-worker
  records.
- **Memory is bounded by the heap, not the worker count.** `-Xmx` caps the
  JVM heap whatever the worker count. Peak heap and footprint grew with
  the states explored. A full GC showed that the live data was small.
  Choose the heap for the run length, as before.
- **Long-run limitation.** The [long-run](long-runs.md) harness was a
  session-local wrapper and was never committed, so it has no `--workers`
  pass-through. Use `check.py --workers N`, or `benchmark.py --workers N`
  with a long `--stop-seconds`.

## Results: TLC 2.19 (v1.7.4) `Safety`, 2026-12-04

The six v1.7.4 runs in [`benchmark-results.csv`](benchmark-results.csv)
used clean commit
[`cfdf31e`](https://github.com/boumenot/tuna/commit/cfdf31ef2f1421ee618bc4ed7e1bf83a70425429)
and one shared-broker admission. Each used one worker, `-fpmem 0.05` and
the same counterbalanced heap order as the earlier runs. The Mac17,5
(6 CPUs, 8 GiB, macOS 26.7.3 arm64) was on AC; Zulu JDK 21.0.11 ran
natively. TLC reported version 2.19 rev `5a47802`. Every JMX stop occurred
at 60.00–60.01 s and produced final counts without a violation or safety
stop. All six searches were incomplete, with nonempty queues.

Values below are means; brackets show both runs' ranges.

| Metric | 512m | 1024m | 2048m |
| --- | --- | --- | --- |
| Distinct states at stop | 1,280,193 [1,132,247–1,428,138] | 1,129,294 [802,278–1,456,309] | 1,220,319 [1,087,296–1,353,342] |
| Distinct states/s (JMX mean) | 21,607 [19,119–24,095] | 19,155 [13,719–24,592] | 20,761 [18,470–23,052] |
| Average JVM CPU | 106.2% | 103.0% | 104.9% |
| Peak JVM RSS (MiB) | 492.7 | 548.0 | 814.4 |
| Load average (1 min, per-run mean range) | 4.14–9.02 | 4.59–16.94 | 6.47–11.85 |

Depth reached 13 in the first three runs and 14 in the last three. The
minimum sampled system-free percentage was 27–34%; host-wide swap use was
about 2.7 GiB.

Compared with the TLC 2.18 means below, the v1.7.4 distinct-state means were
about 5.6%, 15.6% and 3.7% lower for 512m, 1024m and 2048m respectively.
That is not a controlled estimate of a TLC-version effect: there were only
two runs per heap, fingerprint choices differed, and background load was
substantially higher in the first three v1.7.4 runs. In particular, the
1024m results ranged from 802,278 to 1,456,309 distinct states while their
mean load averages were 16.94 and 4.59. The runs are independent; their
counts must not be added across heaps or TLC versions.

## Results: TLC 2.18 `Safety`, 2026-12-01

[`benchmark-results.csv`](benchmark-results.csv) also holds the six runs below:
one admission, heaps in counterbalanced order 512m, 1024m, 2048m, 2048m,
1024m, 512m, each stopped at 60.0 s. The model was run from commit
[`e526bc4`](https://github.com/boumenot/tuna/commit/e526bc4fab099b2a4091c7f2403abe86b636c764).
Host: Mac17,5 (6 CPUs, 8 GiB, macOS 26.7.3 arm64). Before/after snapshots
reported AC power, no `pmset` thermal warning and low-power mode off. TLC 2.18
(rev 5b3286b) from Nix `tlaplus-1.8.0` on native arm64 Zulu JDK 21.0.11,
not Rosetta-translated;
TLC's banner says "x86_64" for its data model. TLC reported 455/910/1820 MB
heap with 64 MB off-heap in every case.

Values are means; brackets show the range of the two runs where listed:

| Metric | 512m | 1024m | 2048m |
| --- | --- | --- | --- |
| Distinct states at stop | 1,355,793 [1,316,084–1,395,501] | 1,338,136 [1,315,740–1,360,531] | 1,267,696 [1,227,050–1,308,342] |
| States generated | 7,230,627 | 7,127,114 | 6,733,612 |
| States left on queue | 770,768 | 761,192 | 721,170 |
| Distinct states/s (JMX, 1 s mean) | 22,974 [22,237–23,711] | 22,623 [22,258–22,988] | 21,540 [20,922–22,158] |
| Average JVM CPU | 108.1% [106.9–109.2] | 105.7% [105.6–105.8] | 104.9% [104.8–105.1] |
| Peak JVM RSS (MiB) | 432.2 [418.9–445.6] | 585.1 [571.9–598.4] | 833.1 [809.1–857.1] |
| Peak physical footprint (MiB) | 597.9 | 858.8 | 978.4 |
| Peak heap used / committed (MiB) | 455.5 / 495.0 | 724.9 / 762.0 | 810.4 / 871.5 |
| Young GCs (total ms) | 232 (902) | 121 (771) | 75.5 (712.5) |
| Full GCs (total ms) | 2 (97) | 0 | 0 |
| GC pause max (ms) | 53.5 [50.9–56.2] | 43.7 [39.9–47.5] | 75.6 [52.4–98.8] |
| Scratch last sampled before stop (MiB) | 245.8 [237.7–253.8] | 234.1 [229.8–238.3] | 221.6 [213.5–229.7] |
| Load average (1 min) | 3.9 | 4.1 | 3.7 [2.97–4.40] |

Depth reached 14 in every run. The minimum system-free percentage was 28–30%
per run; sampled system swap usage ranged from about 5.4 to 5.8 GiB. Both are
host-wide measures, not usage attributable to TLC alone.

Findings:

- Observed peak RSS increased from about 430 MiB to 585 MiB to 830 MiB as
  the heap limit increased. Sampled peak heap use also increased, but did
  not fill the configured maximum in these runs.
- Young GC counts decreased across the tested heap sizes; both 512m runs
  had two full GCs, while the other four had none. Logged total pause time
  was 652–1,020 ms per run (less than 2% of the 60-second target).
- The 512m and 1024m throughput ranges overlap. Both 2048m samples were
  below both smaller-heap ranges, and the 2048m mean was about 6.2% below
  512m and 4.8% below 1024m. Two samples per size cannot establish whether
  the heap caused these differences or rule out a heap effect. Each run
  used one TLC worker, and JVM CPU averaged roughly one core.
- Mean last-sampled scratch size and mean final distinct-state count both
  decreased as the tested heap limit increased. These observations do not
  establish what caused the scratch difference.

Treat these as unreliable or context only: two runs per heap; desktop
background load (WindowServer near 43% CPU, the monitor, Terminal) with
load average 3–5; different TLC fingerprint selections and seeds in each
run; disk reads and pageins, which depend on the page cache; and GC pause
maxima, which are single events. JVM disk bytes written and sampled scratch
allocation were similar in magnitude, but measure different things.

# Windows job-object resource controls for Tuna jobs

Research for worklog #79, 2026-11-29 through 2026-12-02. This is not
authorization to change Tuna's behavior. The proposed follow-ups need user
review, further workload measurements and any necessary contract/version
decisions.

On 2026-12-02 the user deferred actual GUI responsiveness and
background-priority build measurements to possible future follow-ups;
#79 closes without them. Paths written as session-relative
(`files\resource79-20261130\…`) refer to raw evidence retained in the
research session's workspace. They are not committed to this repository.

## Summary

- Keep the existing default: admission plus kill-on-close containment, without
  a CPU, memory, process-count, network or other resource limit.
- Consider job-wide accounting and opt-in notifications first. They have
  different semantics from the existing per-process CPU and working-set
  metrics; notification handling and recovery still have costs.
- Investigate an opt-in background mode or CPU hard cap, but do not infer a
  default or a responsiveness benefit. In five paired Go build blocks, a
  25% hard cap substantially increased build time; smaller differences
  were inconclusive under the observed background variability. In five
  paired WPF monitor build blocks, a 50% hard cap added a median 8.74%
  (95% interval 5.88% to 11.09%). Windows CPU
  weights are relative scheduling controls, not Tuna admission weights or a
  guaranteed ceiling.
- A commit limit can fail allocations and crash or stall tools. Leave it
  unset by default; a future opt-in design must explicitly address failure
  reporting, containment and recovery without relying solely on delivery of
  a hard-limit completion-port message.
- Actual UI responsiveness remains unmeasured. Neither the isolated synthetic
  rerun nor the broker-admitted build experiment establishes a UI tradeoff.
- All four randomized matrices (Go CPU, Go memory, WPF CPU, WPF memory)
  completed five blocks each, and the final synthetic reference ran. The Go
  memory matrix initially stopped on an instrumentation failure; a reviewed
  safety-guard correction let it resume (see *Instrumentation correction
  and continuation*).
- Commit caps near or below a workload's uncapped peak failed it in every
  block: Go at 817 MiB (90% of its 907 MiB reference) and 635 MiB, and WPF
  at 161 MiB (70% of 229 MiB). Go mostly stalled until the 600 s timeout
  instead of failing quickly. Generous caps and notification thresholds
  showed no detectable build-time change.

## Follow-up measurement preflight, 2026-11-30

The user approved the measurement plan and exclusive-machine window. The
coordinator subsequently selected its shared-runner alternative: every
measured build would be admitted by the installed Tuna runner, with the
experimental control applied only to a disposable inner job. Ordinary broker
admission records were permitted; direct broker-state or configuration edits
were not. This superseded the earlier prohibition on brokered experiments
for this bounded attempt.

The predeclared start gate required a roughly one-minute mean host CPU below
5%, at least 6,144 MiB each of available RAM and commit headroom, and low
disk activity. An initial 60-sample preflight averaged **43.8% CPU**. The
coordinator directed a further bounded wait and no measurement load if the
gate remained unmet. From 20:42:51 to 21:37:37 local time, 40 separate
62-sample windows averaged **29.2% CPU** across their window means, ranging
from **22.9% to 47.9%**; none met the CPU gate. The gaps between windows
were not sampled. During these 40 windows, the minima were 6,364 MiB
available RAM and 8,811 MiB commit headroom; the disk thresholds passed.
Monitoring stopped at 21:38 as directed.

Read-only process snapshots identified two `msedgewebview2` children of the
GitHub Copilot app among the highest accessible consumers. Across the 40
windows, their average CPU shares were 7.6% and 7.0% of the four-logical-
processor host. Process Explorer averaged 2.3% and WizTree 0.9%. These
figures cover sampled windows only: many process counters were inaccessible,
short-lived processes can be missed, and attribution is incomplete. No
unrelated process was stopped or changed to manufacture an idle baseline.

Two preliminary harness-test compilations were submitted through the shared
runner **before the start gate cleared**, rather than waiting for preflight
to finish. Job `70b7a1e8-fdda-4a6a-aa14-f8819a6c03cf` failed as expected
on missing functions; job `41b532a3-04d9-4c75-bb63-b405fb6bedbb` passed on
the then-current scratch source. The first overlapped an earlier 61.3% CPU
window and contributed to its load. These were preparation, not benchmark
conditions; they finished before the 40-window period above. The later
scratch watchdog test and supervisor remain incomplete and unverified.

The desktop preflight reported a user-input interruption. A 677 ms
Computer Use round trip includes tool overhead and is **not** application
input, acknowledgement or presentation latency. The synthetic Notepad
document was saved and its window closed. No reliable actual-GUI latency
measurement was established.

An unscoped `dotnet restore --help` during preparation unintentionally
created five .NET 10.0.404 first-use sentinel/cache files under the user's
`.dotnet` directory. Its generic output claimed a development certificate
was installed; read-only inspection found three `CN=localhost` certificates
in the current user's personal store, all predating the command, and none
in the current user's root store. That message alone does not establish a
new certificate. No markers or certificates were removed or altered.

**Outcome at this preflight:** no pilot, randomized CPU build matrix, build
memory-cap or notification matrix, or actual interactive responsiveness
measurement was started. The earlier synthetic observations remain separate.
The preflight Notepad and experiment-owned processes exited; no resource-control
implementation, default change or worklog closure occurred.

Session-relative evidence is under `files\resource79-20261130\`:
`inventory-draft.json`, `preflight-idle.json`, `idle-gate-windows.jsonl`,
`idle-gate-continued.jsonl`, `idle-host-samples.jsonl`, `idle-summary.json`,
`preparation-jobs.json`, `process-ancestry.json`,
`dotnet-first-use-inspection.json`, `foreground-preflight.json`,
`preflight-notepad.txt`, `approved-plan.md`, `evidence-manifest.json`,
`idle-watch.ps1` and `analyze-idle.ps1`. The analysis script recomputes the
window summaries; the continued watcher recorded one-second host counters and
accessible process CPU deltas.

## Resumed preflight, 2026-12-01

The user accepted the machine's existing CPU load as the baseline and extended
the first measurement window to 14:00 local, including cleanup. The original
6,144 MiB available-RAM and commit-headroom start thresholds, disk checks and
other safety gates still applied when the resumed watcher started.

From 08:03:12 to 12:43:52 local, 204 separate windows recorded 12,648
one-second samples. Their mean CPU levels averaged **24.2%** and ranged from
**8.6% to 65.1%**. The lowest available-RAM sample was **5,005 MiB**; the
highest window minimum was **5,852 MiB**, so no window passed the original
RAM start threshold. The lowest commit headroom was **7,828 MiB**. Nine
windows failed the disk-average gate and four had sustained disk activity.
Gaps between windows were not sampled. WizTree had the largest accessible
working set observed, about 1,455 MiB; process attribution was incomplete.
No unrelated process was stopped or changed.

The watcher stopped at 12:45, before the deadline. The coordinator reports
answering the memory-gate request
`c1ade4f5-96e2-4f63-af38-b9f7fe47de0c` with `answer_session_input` and
receiving "Answered session"; the exact answer time is not recorded here.
Local events show that request starting at 08:15:50 and completing at
20:37:56 local. The ordering and cause of the gap are unresolved. The
3,072 MiB start threshold in that answer was not applied to this resumed
attempt. Final documentation and cleanup verification occurred after 14:00;
the known watcher and preflight Notepad processes had exited.

No pilot, benchmark build, memory experiment or actual GUI responsiveness
measurement was started in this attempt. Its session-relative evidence is
under `files\resource79-20261130\`: `resume-preflight.json`,
`resume-gate-windows.jsonl`, `resume-host-samples.jsonl`,
`resume-summary.json`, `resume-decisions.json`, `resume-watch.ps1` and
`analyze-resume.ps1`. The watcher sampled only accessible process counters
and had gaps.

## Broker-admitted build experiment, 2026-12-01 to 2026-12-02

The user extended machine access to 14:00 local on December 2, including
cleanup, accepted the existing CPU load as the baseline, and authorized a
3,072 MiB available-RAM floor. The approved 12-hour protocol's more
conservative restart window ends at 08:41:27; no new load is admitted after
07:41:27, and an independent load watchdog expires at 08:26:27.

Every compile is admitted by the installed shared Tuna runner. Each measured
build runs in a disposable inner job; the separately contained, normal-priority
synthetic competitor runs outside the Tuna job. For each pilot, the supervisor
queried the immediate Tuna job's kill-on-close setting and absence of CPU or
memory caps, and found no ancestor job around the runner. Ordinary broker job
records are permitted; no broker configuration, service, lock or database was
directly changed.

The Go workload builds source snapshot `f5f0c1a057f3a47c37a5eaaa778fd174c29177d3`
with pinned Go 1.27.3, `go build -trimpath -mod=readonly -p=4 -o <artifact> .`
and a fresh private compiler cache.
The secondary workload publishes the WPF monitor with .NET 10.0.404, fresh
run-local intermediates, locked offline-restored packages and build-server
reuse disabled. Both prewarm fixed inputs; neither is a cold-boot or
incremental-build benchmark. The monitor artifact was checked structurally
without launching its GUI.

| Calibration pilot | Build time | Peak job commit | Broker job |
|---|---:|---:|---|
| Go, no CPU control | 107.10 s | 871.4 MiB | `cab9ff87-5448-493a-a652-e489c6112a76` |
| Go, 50% hard cap | 111.75 s | 848.9 MiB | `ad49c1c0-fe1b-4c6b-9542-5674fad720e6` |
| Go, 25% hard cap | 191.15 s | 886.9 MiB | `4312e8c4-398c-4d80-b03d-4d83a58b1da1` |
| WPF monitor, no CPU control | 21.85 s | 220.7 MiB | `12bb615e-a12e-4e3f-9e8e-833c87f12c2f` |

These are individual calibration runs, not paired estimates. Their Go
start-gate mean host CPU ranged from 44.1% to 45.8%; background processes
were not stopped. GUI injection and foreground manipulation were prohibited,
so no real application acknowledgement, presentation or responsiveness
latency was measured. The fixed synthetic competitor is not a GUI proxy.

The initially attempted no-restore monitor build failed on missing assets.
An offline locked restore then failed because the repository's source map
did not include the local cache; a session-private source map fixed that
without changing the repository or machine configuration. Raw pilot,
restore and randomized-run evidence is under the session-relative path
`files\resource79-20261130\`; `main-manifest.json` records the frozen
conditions and safety rules. The completed and incomplete matrices are
described below.

The original CPU matrix stopped during block 2 when Windows returned
`PDH_CALC_NEGATIVE_DENOMINATOR` (`0x800007d6`) for the processor-performance
counter. The guard cancelled job `a2acbcab-9822-4903-a744-2730c3e8b94e`;
the broker reported it finished and disconnected, the synthetic competitor
reported zero remaining processes, and all 174 sampled job process
identities were gone. Five subsequent read-only counter snapshots succeeded.
The interrupted block is invalid, not a slow-build result. A recovery
controller repeated whole invalid blocks under the unchanged guard and fresh
safety gates; unknown failures or failed cleanup still stopped the study.
The original partial records and cancellation evidence remain intact.

The same performance-counter error later cancelled block 5's initial
baseline, job `47da0672-46b5-4325-b8c6-b5f1d0ae7f54`; its 156 sampled
process identities were verified gone. During the full-block retry, user
input was detected at the next run's start gate, before its build or
competitor started. That partial block is also invalid. The recovery
controller reported a missing guard-summary file rather than the underlying
gate error; the matrix status and gate logs preserve the actual reason.
No experiment load continued during the activity stop. A read-only observer
required ten uninterrupted minutes without input before another restart was
considered, in addition to the original fresh start gates. It observed more
input while waiting, then recorded 609 seconds of inactivity at 00:04:19
local on December 2. The whole block was restarted with a new input baseline;
subsequent activity remained a stop condition.

### Randomized Go CPU results

The five complete blocks contain 25 successful, artifact-validated builds.
The seed was `20261201`; the randomized order and all job IDs are in the
schedule and final analysis. Six completed builds from invalid partial
attempts were excluded, along with interrupted runs. The outer Tuna job was
verified to have kill-on-close and no CPU or memory cap; the controls below
were applied only to the disposable inner job.

| Condition | Block 1 | Block 2 | Block 3 | Block 4 | Block 5 | Median | Paired median change vs A (95% interval) |
|---|---:|---:|---:|---:|---:|---:|---:|
| A: uncapped | 103.84 s | 103.91 s | 96.42 s | 97.52 s | 110.67 s | 103.84 s | reference |
| B: CPU weight 5 | 103.98 s | 94.82 s | 95.98 s | 91.55 s | 100.24 s | 95.98 s | -6.12% (-9.43% to +0.13%) |
| C: CPU weight 1 | 107.10 s | 93.58 s | 94.20 s | 93.62 s | 103.32 s | 94.20 s | -3.99% (-9.94% to +3.13%) |
| D: 50% hard cap | 119.15 s | 100.94 s | 108.86 s | 99.25 s | 118.52 s | 108.86 s | +7.09% (-2.86% to +14.74%) |
| E: 25% hard cap | 201.68 s | 161.62 s | 161.49 s | 160.35 s | 199.07 s | 161.62 s | +67.48% (+55.54% to +94.21%) |

Changes are medians of the five within-block percentage differences, not
differences between the displayed medians. Intervals are exact percentile
bootstrap intervals over those five paired blocks, not guarantees of
coverage. Directly comparing C with B gives +2.26% (-1.85% to +3.07%).
The 25% cap slowed every selected build substantially, but the precise
effect is uncertain; the weight and 50% comparisons do not resolve a
consistent effect at the planned precision.

The uncapped build's IQR was 6.16% of its median, above the plan's 5%
reliability threshold. Start-gate mean host CPU ranged from 11.3% to 44.38%;
mean host CPU during selected runs ranged from 68.0% to 95.6%. Process
attribution was partial, so the absence of a flagged external surge in
these runs does not establish isolation. Mean processor-performance
percentage ranged from 95.6% to 101.7% across runs; WMI thermal access was
denied, so temperature and thermal stability are unknown.

The independent synthetic competitor's median CPU seconds per elapsed
second were 0.394, 0.401, 0.409, 0.423 and 0.455 for A through E,
respectively. This is CPU consumption, not GUI latency, completed work or
proof that a user-facing application would be more responsive.

### Randomized Go memory results

The reference was the highest observed Go pilot or completed uncapped
CPU-baseline job-commit peak, rounded up to 907 MiB. The memory schedule used
seed `20261202`. The first two blocks completed in the original run; blocks
3 to 5 completed after the instrumentation correction described below.
Failure and timeout are outcomes, not successful timing samples.

| Condition | Block 1 | Block 2 | Block 3 | Block 4 | Block 5 | Outcome |
|---|---|---|---|---|---|---|
| M0: uncapped | 102.50 s | 110.33 s | 93.81 s | 97.18 s | 96.92 s | 5/5 succeeded; median 97.18 s |
| M1: 681 MiB notification, no cap | 106.54 s | 108.89 s | 93.81 s | 97.74 s | 95.92 s | 5/5 succeeded and crossed the threshold; paired median 0.0% (−1.31% to 3.93%) |
| M2: 1,134 MiB commit cap | 101.76 s | 108.39 s | 93.68 s | 98.28 s | 96.33 s | 5/5 succeeded; paired median −0.61% (−1.76% to 1.14%) |
| M3: 817 MiB commit cap | 95.84 s, exit 1 | 600 s timeout | 600 s timeout | 600 s timeout | 600 s timeout | 0/5; one allocation failure, four timeouts |
| M4: 635 MiB commit cap | 600 s timeout | 600 s timeout | 77.13 s, exit 2, descendants remained | 600 s timeout | 600 s timeout | 0/5; one crash, four timeouts |

Block 3 is the reconciled run described below. Paired intervals are 95%
bootstrap intervals of the per-block percentage difference from M0.

The M3 failure logged Go `VirtualAlloc` error 1455 and out-of-memory
diagnostics. One M4 timeout, `go-memory-b02-M4`, had a predeclared possible
external CPU-surge flag for `RuntimeBroker.exe`; it is retained and marked
as potentially contaminated. Job-commit peaks reached the cap and some were
slightly above it (817.0 MiB at 817 MiB; 635.3 to 639.4 MiB at 635 MiB).
The sampled/accounted values do not establish the precise instantaneous
enforcement semantics. Five blocks of one workload cannot establish a safe
universal cap or a failure probability.

For M1, the completion port recorded 932, 904, 377, 364 and 393
memory-violation messages
while the supervisor queried and re-armed the violation during sustained
threshold crossing. All five builds completed, but this observer behavior may
affect timing; notification overhead is unresolved. In blocks 1 and 2, the
first sampled crossing occurred after the first receipt, so one-second samples
cannot establish crossing-to-delivery delay. Notifications are alerts, not
limits or termination.

In the original third block, uncapped timeout-recovery job
`67cc2e29-c46b-49dd-93db-28f16a43d2c8` succeeded with a valid artifact,
but its broker record was observed in `FINISHING`. A later live query showed
it `FINISHED` and disconnected, and its processes were gone; the whole
block was retried rather than treating that transition as a build failure.
The next attempt was interrupted by the same PDH counter error. In the
final allowed retry, an additional 635 MiB build,
`69640d61-515b-4e26-9fed-46c9c7077a60`, exited its root with code 2
after 77.13 s and logged `VirtualAlloc` error 1455 and Go out-of-memory
diagnostics. Descendants remained, so the supervisor terminated its owned
job and verified zero active processes. This incomplete block is excluded
from the paired summary.

The subsequent uncapped recovery,
`3ddef8e2-0824-4d03-a2cc-4e3ae9bcbe75`, was cancelled at 02:32 local on
`PDH_CALC_NEGATIVE_DENOMINATOR` (`0x800007d6`). It was stopped by
instrumentation, not shown to be a memory-induced uncapped build failure.
The established recovery policy therefore stopped the experiment. No
further measurement load was started at that time.

### Instrumentation correction and continuation

At the coordinator's request, the PDH failure was investigated before any
further load. Four of 8,859 guarded samples had failed with
`PDH_CALC_NEGATIVE_DENOMINATOR`, all on the informational
`% Processor Performance` counter, and the next read-only samples succeeded.
No safety decision depends on that counter. Rather than edit the frozen
guard, a wrapper (`safety_guard_pdh.py`) tolerates only an isolated failure
of that one counter with that one status, records it, and omits only that
value. Every safety gate, every other counter, every other status and any
consecutive repeat still stops the experiment. Analysis reports omissions as
`processor_performance_samples_omitted`; one Go memory sample was omitted.
The correction's files and hashes are recorded in `pdh-correction-manifest.json`
(SHA-256 `3e72bdb094b3e96d3ec986b1a94c21c0dc1d100e59153283b2d11130b03acd34`).
Its route and fallback tests were written after the code, so they were not
observed failing first. A WMI creation-time fallback distinguishes reused
protected PIDs during cleanup checks.

The cancelled recovery was preserved. A new uncapped recovery,
`go-memory-b03-M4-r2-recovery-pdh1` (`972e5612-44e1-4134-9ca7-867d88ea37ab`),
succeeded, and the existing gates passed before the rest of the schedule
ran. Block 3 was then reconciled from its preserved rows and completed in
scheduled order (`go-memory-b03-r2-pdh-reconciled`). The two earlier
interrupted attempts remain recorded as invalid, and the original block-3
M3/M4 attempts are excluded. All nine uncapped recoveries after Go cap
failures exited 0 with valid artifacts. Load ran from 02:55 to 05:39:59
local on December 2, inside the load-admission and watchdog cutoffs.

### WPF monitor CPU results

The monitor workload publishes the WPF monitor, as in the calibration pilot
above (reference uncapped
job-commit peak 229 MiB). Seed `20261203`; conditions A (uncapped),
C (CPU weight 1) and D (50% hard cap); five blocks, none excluded and no
predeclared surge flag.

| Condition | Block 1 | Block 2 | Block 3 | Block 4 | Block 5 | Summary |
|---|---|---|---|---|---|---|
| A: uncapped | 19.95 s | 19.88 s | 19.47 s | 19.53 s | 19.60 s | median 19.60 s, IQR 1.8% |
| C: weight 1 | 20.47 s | 25.99 s | 20.88 s | 19.53 s | 19.79 s | median 20.47 s; paired +2.58% (0.01% to 30.71%) |
| D: 50% hard cap | 21.13 s | 21.62 s | 21.63 s | 21.03 s | 21.33 s | median 21.33 s; paired +8.74% (5.88% to 11.09%) |

A 50% cap cost the WPF build less than a 25% cap cost Go; the two
workloads and cap levels differ, so this is not a workload-independent
cap cost. The weight-1 interval is wide, driven by
block 2; it does not establish a consistent slowdown. Synthetic competitor
CPU-seconds per second were 0.49, 0.50 and 0.52 for A, C and D: CPU
consumption, not responsiveness.

### WPF monitor memory results

Levels were relative to the 229 MiB reference: M1 a 172 MiB notification
threshold with no cap, and commit caps M2 287 MiB, M3 207 MiB and M4
161 MiB.

| Condition | Block 1 | Block 2 | Block 3 | Block 4 | Block 5 | Summary |
|---|---|---|---|---|---|---|
| M0: uncapped | 20.32 s | 19.92 s | 19.65 s | 20.05 s | 20.04 s | median 20.04 s |
| M1: 172 MiB notification | 20.00 s | 20.15 s | 20.38 s | 19.76 s | 20.10 s | 5/5; paired +0.29% (−1.54% to 3.74%); 339/266/319/301/333 messages |
| M2: 287 MiB cap | 19.89 s | 19.47 s | 20.16 s | 21.88 s | 19.92 s | 5/5; paired −0.60% (−2.28% to 9.10%) |
| M3: 207 MiB cap | 19.37 s | 20.30 s | 20.25 s | 23.19 s | 19.55 s | 5/5; paired +1.88% (−4.67% to 15.64%); peaks 198.8–209.8 MiB |
| M4: 161 MiB cap | 7.46 s, exit 1 | 7.64 s, exit 1 | 7.86 s, descendants remained | 7.73 s, exit 1 | 8.74 s, exit 1 | 0/5 |

Every M4 build failed within about 9 s at a ~161 MiB commit peak. The
compiler failure differed by block: `csc.exe` exit codes `0xC00000FD`
(stack overflow) and `0xC0000005` (access violation), and in block 4 a
`System.OutOfMemoryException`. A memory cap can therefore surface as an
unrelated-looking crash rather than a clear out-of-memory error. Unlike
Go's stalls, these failed quickly.

In block 3 (`16176750-6388-478c-9c0a-e41a0bfb176b`) the root exited while
descendants remained; the supervisor terminated its owned job, verified
cleanup and recorded `JOB_MEMORY_LIMIT`. Following the Go cap-exit
precedent, the crash was retained as an outcome, an uncapped recovery ran
(`monitor-memory-b03-M4-recovery`, `b9b33233-5ad0-4982-81ba-76318d15418e`)
and the block's remaining rows ran as fragments in scheduled order. That
recovery built successfully, but the frozen controller saw the broker job
in `FINISHING` and stopped, the same race seen earlier in Go. It reached
`FINISHED` at 05:13:10 local. Instead of retrying the block, which would
only repeat the deterministic M4 crash, the recovery record was
reconstructed from live broker state, exit code, artifact and process
cleanup verification, and marked `reconstruction`
(`monitor-cap-recovery-finishing-verification.json`).

Guard CPU at gates was 13.0–51.1% for Go memory, 13.4–28.5% for WPF CPU
and 13.2–18.4% for WPF memory. Host CPU during runs, which includes the
build itself, ranged from 38% to 98%. Minimum available memory was
6,336 MiB. Synthetic 30-second references averaged 36.3% host CPU mid-way
and 26.9% after the experiment (competitor 11.56 and 14.03 CPU-seconds).
Background load varied, so small differences should not be treated as
repeatable.

### Cleanup and evidence

At 02:35 local on December 2, live verification found all 61 recorded
broker jobs finished and disconnected, all 63 synthetic competitors stopped
with zero active processes, and no matching experiment processes remaining.
All 125 sampled identities from the last cancelled recovery were verified
gone; one reused inaccessible PID was distinguished by a newer WMI creation
time. The seven identified interrupted-run private compiler caches were
removed after this verification; raw logs, results and artifacts were kept.
No installed-broker settings, service, lock or database were directly
changed. Broker status is a snapshot at verification, not a live claim.

After the continuation finished at 05:39:59, live verification at about
05:41 local found all 56 continuation broker jobs `FINISHED` and
disconnected, all 56 synthetic competitors stopped with zero active
processes, and no experiment harness, supervisor, competitor or compiler
processes remaining (`continuation-cleanup-verification.json`). Recovery
private caches were removed by the frozen cleanup; raw logs, results and
artifacts were kept.

Actual GUI input/presentation latency was not measured: no GUI behavior,
latency or presentation timing was measured. No product implementation, new
default, commit, pull request or worklog closure was authorized.

Session-relative evidence is under `files\resource79-20261130\`:

- `main-manifest.json`, `schedule-go-cpu.json` and
  `schedule-go-memory.json` record the conditions, safety rules, seeds and
  hashes. The manifest SHA-256 is
  `d9282649fa65e701192beba4c1e467f12a39a809d066f62a9e2baba95631d35f`;
  the source archive SHA-256 is
  `6ad3deebf84156f0ffef5bec1ab3372dd609b8375121988e5bf76f08a3f7fa0e`;
  the supervisor SHA-256 is
  `43f8b60083da9955ab40b12f4d96bd992590705979d9aef41a6719bd7e66705b`.
- `final-analysis\analysis.json` indexes the selected and excluded runs,
  per-run broker IDs, individual observations, contamination flags and paired
  intervals. `final-analysis-controller.json` is the derived stopped state;
  original controller histories and fragment ledgers remain intact.
- `supplemental-analysis.json` and `supplemental_analysis.py` reproduce the
  direct weight comparison and notification counts. `analysis_recovery.py`
  and `analysis_experiment.py` reproduce the main analysis from the preserved
  raw evidence.
- `finishing-stop-verification.json`, `cap-exit-verification.json` and
  `final-stop-verification.json` document the recovery transition, excluded
  crash, counter stop, broker job IDs and process cleanup. `runs\` retains
  run-level gates, samples, completion-port events, results and logs.
- `final-analysis-complete\analysis.json` (SHA-256
  `cff35a921103f6d7cbfc224f04cebff016d2ee5857d5ebe844d0a7ac664b0b5b`) and
  `summary.txt` are the authoritative results for all four matrices;
  `post-monitor-cap-controller-status.json` is the final controller state.
- `pdh-correction-manifest.json`, `safety_guard_pdh.py`, `pdh_route.py`,
  `resume_after_pdh.py` and `resume_after_monitor_cap.py` (with their
  tests) are the correction layer; frozen experiment files were not edited.
  `monitor-cap-*.json` document the WPF cap exit and FINISHING-race
  reconstruction.

## Current Tuna behavior

The Windows runner creates a fresh job object with
`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` and starts the command suspended using
`PROC_THREAD_ATTRIBUTE_JOB_LIST`. The broker adopts a duplicate handle only
after verifying that the root is in the job, the runner is outside it,
kill-on-close is set and breakaway is not allowed
(`apps/tuna/procid/jobs_windows.go`, `apps/tuna/runner/platform_windows.go`).
No resource cap or priority policy is set by this containment code.

A nested `tuna` command runs directly rather than seeking a second admission,
and its Windows command has another job object inside the enclosing command's
job. An enclosing shell or CI environment can add further job nesting.
Ordinary child processes created with `CreateProcess` join the parent's job
chain by default, subject to Windows' documented exceptions; do not assume
every possible process creation mechanism is contained.

Admission weights, capacity and sharing checks are distinct from Windows
resource controls. Once admitted, a job can still saturate the machine.
Windows job metrics currently sample individual processes
(`apps/tuna/jobmetrics/source_windows.go`), including their CPU time and
working set. Worklog #70 is closed; any job-wide accounting change would be a
separately scoped follow-up, not unfinished work in #70.

## Method and limitations

The target was Windows 10 Pro 22H2 build 19045 on an i7-6600U with two
physical cores, four logical processors and about 15.9 GiB RAM. The harness
ran non-elevated and did not hold `SeIncreaseBasePriorityPrivilege`.

The user authorized an isolated rerun. A disposable Go `jobprobe` supervisor
launched each synthetic scenario in its own nested job, without submitting
experiments to the shared broker or changing broker settings. Its outer
workload job had kill-on-close, no breakaway, a 50% host CPU hard cap and a
512 MiB job commit cap; the supervisor queried those settings before starting.
A separate kill-on-close observer job, outside the workload job, had a
256 MiB commit cap. The observer ran a low-duty-cycle, normal-priority
synthetic task; it is not a GUI responsiveness test. Closing a disposable
job reaped all three owned processes in the cleanup smoke test.

Before each run, the harness required three samples averaging below 75% host
CPU and at least 2 GiB available physical memory. The larger original
memory group required 4 GiB; it was not run because available memory
fluctuated and the smaller cases were safer. Successful runs began at
30.0-64.2% host CPU and 2,173.7-5,251.4 MiB available memory; host load
during individual CPU scenarios reached 99.9%. Admission to a run was
refused when CPU or memory failed the guard. These are isolated process
trees, **not an otherwise idle machine**.

The CPU observer uses `QueryPerformanceCounter`: calibration was positive
and it collected 3,010 samples during the CPU group. In a separate
short-work check, four of 20 Go `time.Since` durations were zero; the QPC
minimum was 0.351 ms at a 10 MHz counter frequency. Observer percentiles
below use QPC durations and timestamps matched to each workload interval.
The per-scenario probe embedded in the workload is itself inside the outer
cap, so it is not treated as an independent foreground measurement.

The harness was compiled through the installed shared Tuna runner, as the
repository requires for compiles; these measurements themselves ran only in
disposable jobs. Real build/build-responsiveness scenarios were not rerun at
that time: repository policy required compiles through the shared runner,
while the coordinator then prohibited experiments through that broker. No
unlocked or alternate-checkout build was used to evade either constraint.
The coordinator later permitted broker admission for the separate build
experiment described above.

**Earlier provenance correction:** the 2026-11-28 experiment runs were
submitted through the shared broker as jobs `eb2cacc3`, `8a25b1da` and
`94eb0297`, contrary to the required experiment isolation. Their scenarios
used separate jobs but their measurements remain provisional. Two real
builds took 563 s at baseline and 365 s with weight 1 under heavy and varying
external load; those times are not a valid weight comparison. The hard-cap,
commit-cap and build-plus-responsiveness scenarios were cancelled for #72's
broker window and were unmeasured in that earlier experiment.

## Isolated synthetic results

All CPU shares below are job CPU time divided by wall time and four logical
processors. The outer 50% cap applies to every workload, including the
uncontrolled baseline. Microsoft specifies that a nested job's rate is
relative to its ancestor's rate: an inner hard cap of 50% or 25% therefore
has a nominal ceiling of about 25% or 12.5% of the host respectively here,
not 50% or 25% of the host. Contention and the probe's own overhead can
reduce observed shares further.

| CPU scenario | Observed host CPU share | Host busy during scenario |
|---|---:|---:|
| No inner control | 28.1% | 73.7% |
| Inner hard cap 50% | 17.8% | 82.0% |
| Inner hard cap 25% | 7.3% | 69.4% |
| Inner 50% rate without hard-cap flag | 30.6% | 69.6% |
| Inner min/max rate 10%/50% | 14.3% | 62.1% |
| Inner job priority BELOW_NORMAL | 34.5% | 63.2% |
| Inner root priority BELOW_NORMAL | 36.8% | 63.0% |

These are individual, sequential runs, not controlled comparisons. Applying
an inner 25% hard cap during a separate run coincided with job CPU share
changing from 34.9% to 8.6%. A second test added two nested 50% caps under
the safety cap and observed 7.1% host share; both nested jobs accounted for
2.5 s of CPU. The observed direction is consistent with the documented
ancestor-relative limits, not a measurement of idle-machine throughput.

In concurrent sibling tests, weight 1 versus weight 9 obtained 4.7% versus
33.1% host CPU; weight 1 versus an uncontrolled sibling obtained 19.0%
versus 19.4%. Host CPU was 94-98% busy during those pairs. This suggests a
strong sibling-weight effect in the first case, but the second case is not
proof that weights only affect weighted jobs or never affect other workloads.
Microsoft describes weight relative to other workloads.

The independent observer's short-task latency gives a sense of the noise,
not a validated UI metric:

| Interval | Samples | Median | 95th percentile | Host busy |
|---|---:|---:|---:|---:|
| No burner; embedded probe active | 249 | 2.99 ms | 3.54 ms | 44.8% |
| No inner control | 211 | 2.90 ms | 3.76 ms | 73.7% |
| Inner hard cap 50% | 164 | 3.03 ms | 8.86 ms | 82.0% |
| Inner hard cap 25% | 207 | 3.08 ms | 6.25 ms | 69.4% |
| Inner job priority BELOW_NORMAL | 239 | 2.92 ms | 3.41 ms | 63.2% |

These are single intervals with changing external load and different
workloads under an artificial parent cap. They cannot establish that a
setting improved or worsened the user's responsiveness.

| Control | Isolated observation and qualification |
|---|---|
| CPU-rate notification | A 20% notification configuration was accepted; a completion-port notification with rate violation `0x40000` arrived after about 9 s. The burner exited normally; this was not a hard-cap test. |
| CPU time | A 2 s job user-time limit and a 1 s per-process user-time limit terminated the burners with `0xC0000044`, after 7.4 s and 6.8 s wall time respectively. In the first run the queried job user time was 9.5 s. These single observations show termination and potentially coarse enforcement, not a precise timing guarantee. |
| Job/process commit | With a 128 MiB inner limit, both direct allocators failed their next 32 MiB commit after 96 MiB of requested allocations, reporting Windows error 1455 and emitting job- or process-memory-limit messages. The 128 MiB Go-runtime case printed `fatal error: out of memory` and exited 2; it did **not** wedge in this rerun. A prior, non-isolated 512 MiB Go test did wedge until `TerminateJobObject`; treat that as a provisional failure mode, not a universal outcome. |
| Memory notification | A 64 MiB job notification threshold produced two notifications after re-querying the violation; the allocator committed 192 MiB and exited normally. This is notification, not enforcement. |
| Working set | Setting a 64 MiB maximum failed with a privilege error for this user. Working-set limits are per process, not a job-wide physical-RAM cap. |
| Process count | A three-process job admitted the root and two children; two more child starts failed with a quota error and generated active-process-limit messages. |
| Priority and QoS | BELOW_NORMAL process priority, very-low I/O priority, low memory priority and EcoQoS setters were accepted. The first three values were observed on the root and one child. This does not prove inheritance for every descendant or measure EcoQoS, throughput or energy. The I/O priority probe used `NtSetInformationProcess`, so support and a suitable product API need further investigation. |
| Scheduling class and affinity | Class 1 was accepted; class 9 failed for lack of privilege. A one-logical-processor affinity job used 19.3% host CPU in one run. These controls can restrict capacity and are not proposed defaults. |
| UI restrictions | A clipboard restriction was accepted on a nested job and its child ran successfully on build 19045. Clipboard enforcement itself was not tested; Microsoft documents nesting restrictions, so this is not a general compatibility or sandbox claim. |
| Network | A 1 MiB/s job rate was accepted, but loopback sent roughly 571 MiB/s versus 534 MiB/s without it. A second setter in a nested chain failed as unsupported. Non-loopback traffic and DSCP were not tested. |
| Disk I/O | Microsoft documents `SetIoRateControlInformationJobObject` as unsupported on Windows 10 1607 and newer. It returned the raw value `1` here; that number matches `ERROR_INVALID_FUNCTION`, but the same Microsoft page describes nonzero as success. The return is therefore not sufficient evidence of enforcement or failure. A separate 32 MiB write notification arrived while a very-low-I/O-priority writer completed 128 MiB; no comparable disk baseline was measured. |

Job accounting provided CPU, process counts and I/O bytes in these tests;
the nested parent and child both reflected their member's CPU. Microsoft
documents aggregation through nested job chains. The job commit peak is not
equivalent to the current sum of sampled process working sets; adding it
requires explicit metric semantics and tests rather than replacing an
existing metric by name.

## Recommendations for review

1. **Keep defaults unchanged.** Admission remains the first control, but it
   does not impose a running-job resource ceiling.
2. **Investigate job accounting and opt-in notifications** in separately
   scoped work informed by #70. Associate the completion port before work
   begins, query violation information to re-arm notifications, and account
   for missed events and broker recovery. Microsoft guarantees delivery for
   `JobObjectNotificationLimitInformation` notifications, not for general
   job events such as hard memory-limit messages.
3. **Explore optional background priority and CPU hard caps**, with
   representative build duration and actual interactive responsiveness
   measured on a suitable machine. Distinguish ancestor-relative CPU rates
   from percentages of the whole machine, and report when a parent job or
   platform cannot provide the requested behavior. Do not equate CPU weight
   with Tuna's queue weight.
4. **Do not default to memory, process-count, CPU-time, affinity, network,
   disk or UI limits.** If a memory cap is later requested, design explicit
   allocation-failure reporting and a separate recovery/termination path;
   a single completion-port message is not a reliable liveness mechanism.
5. **Preserve the containment invariants** and surface a failed or unsupported
   explicitly requested control rather than silently running without it.
   Any flags, environment variables, stored job attributes or monitor
   changes need a separately approved scope and coordinated contract/version
   decision. Existing #56 is relevant to versioning, not authorization for
   these controls.

### Possible future follow-ups

The user has expressed interest in these areas as possible separately
scoped follow-ups. None is authorized for implementation.

- **Job-wide accounting:** job CPU time, memory peaks, I/O and active
  process counts, building on #70.
- **Background priority:** an opt-in lower CPU, I/O and memory priority mode.
  Its build-duration comparison was deferred and has not been measured.
- **Interactive responsiveness measurement:** actual GUI input and
  presentation latency under each candidate control (deferred, unmeasured).
- **CPU hard caps:** an optional per-job ceiling, reported relative to any
  ancestor job's rate.
- **Memory caps:** an optional committed-memory ceiling with explicit
  allocation-failure reporting and a recovery/termination path.
- **Resource notifications:** alerts when a job crosses a threshold, for
  example a memory-commit threshold. They do not cap or stop the job. Tuna
  would need to record or display them and recover if an event is missed.

### Candidate future interface, not a decision

A future per-job interface could distinguish a default normal mode from an
opt-in background mode, and separately accept an optional CPU hard cap.
Names, units and defaults are not decided here. Windows' effective ancestor
limits take precedence: a nested job cannot use a requested setting to relax
an enclosing hard cap, and a child rate may be relative to that ancestor.
If an explicitly requested policy cannot be applied, fail visibly instead of
silently substituting normal execution.

If these settings are exposed, a monitor could show the requested mode and
cap, the effective value when verifiable, and an explicit unknown or error
when it is not. Job commit and current process working set should remain
separately labeled. Such presentation and persisted fields may change the
contract; their behavior during recovery also needs design. Other platforms
have different primitives, so no cross-platform equivalence is assumed or
decided by this Windows investigation.

## Sources and evidence

- Microsoft Learn: [Job Objects](https://learn.microsoft.com/en-us/windows/win32/procthread/job-objects),
  [Nested Jobs](https://learn.microsoft.com/en-us/windows/win32/procthread/nested-jobs),
  [CPU rate control](https://learn.microsoft.com/en-us/windows/win32/api/winnt/ns-winnt-jobobject_cpu_rate_control_information),
  [basic limits](https://learn.microsoft.com/en-us/windows/win32/api/winnt/ns-winnt-jobobject_basic_limit_information),
  [extended limits](https://learn.microsoft.com/en-us/windows/win32/api/winnt/ns-winnt-jobobject_extended_limit_information),
  [notification limits](https://learn.microsoft.com/en-us/windows/win32/api/winnt/ns-winnt-jobobject_notification_limit_information),
  [completion-port messages](https://learn.microsoft.com/en-us/windows/win32/api/winnt/ns-winnt-jobobject_associate_completion_port),
  [network rate control](https://learn.microsoft.com/en-us/windows/win32/api/winnt/ns-winnt-jobobject_net_rate_control_information),
  [I/O-rate API support](https://learn.microsoft.com/en-us/windows/win32/api/jobapi2/nf-jobapi2-setioratecontrolinformationjobobject),
  [high-resolution timestamps](https://learn.microsoft.com/en-us/windows/win32/sysinfo/acquiring-high-resolution-time-stamps).
- Disposable `jobprobe` source, machine snapshots, JSON results and observer
  samples are in this session's workspace. The earlier brokered results are
  retained separately and are not represented as isolated measurements.

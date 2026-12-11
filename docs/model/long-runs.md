# Long BrokerRunner model runs

The [source audit](source-audit.md) stopped the wide BrokerRunner `Safety`,
`Recovery` and `Stress` searches after 120 seconds. This record covers seven
longer, deliberately bounded reruns of the same three configurations from
2026-12-01 to 2026-12-03. **None of them completed its state space.** None
found an invariant violation in the states it explored. They are bounded
evidence, not a proof that the invariants hold.

The [stable v1.7.4 runs](#stable-v174-runs-tlc-219) below are recorded
separately. They also stopped with nonempty queues.

Per-run values are in [long-runs-results.csv](long-runs-results.csv).

All of these runs used one TLC worker. The benchmark record has
[multi-worker measurements](benchmark.md#worker-count-tlc-219-safety-2026-12-10).
The run harness described below has no `--workers` pass-through.

## What was run

| Item | Value |
|---|---|
| Repository commit | [`e526bc4fab099b2a4091c7f2403abe86b636c764`](https://github.com/boumenot/tuna/commit/e526bc4fab099b2a4091c7f2403abe86b636c764) for all seven runs (recorded as `git_head` at each launch from a clean worktree) |
| Specification | [`BrokerRunner.tla`](BrokerRunner.tla) `Spec` with [`Safety.cfg`](Safety.cfg), [`Recovery.cfg`](Recovery.cfg) and [`Stress.cfg`](Stress.cfg), run by [`check.py`](check.py) at that commit |
| TLC | 2.18 (rev `5b3286b`) from the then-pinned Nix `tlaplus18` package (TLA+ 1.8.0) |
| JDK | Azul Zulu 21.0.11, native macOS aarch64. TLC's banner says `x86_64`, but that is a data-model label, not Rosetta. |
| Host | macOS 26.7.3 aarch64, 6 cores, 8 GiB RAM, shared with other work |
| JVM / TLC options | `JAVA_TOOL_OPTIONS=-Xmx1024m` (TLC reported 910 MB heap and 64 MB off-heap). `check.py` adds `-workers 1 -fpmem 0.05 -noGenerateSpecTE` and a temporary `-metadir`. |
| Admission | Each run was admitted alone through the shared Tuna broker (`~/.local/bin/tuna --port 49783 --worklog 118`) |

The model files and `check.py` are unchanged between `e526bc4` and the commit
that adds this record. The 120 s audit baselines were measured at
[`afd9aa17`](https://github.com/boumenot/tuna/commit/afd9aa17abbc0548d07bd4441babe02184a607e6),
with the same `.cfg` files and `BrokerRunner.tla`.

The run harness itself was not committed; it was a session-local wrapper
adapted from the benchmark harness. It ran `check.py <case>` with an
isolated `TMPDIR` and a long `--timeout` backstop, and sampled every 30 s:

- TLC's JMX `tlc2.tool:type=ModelChecker` counters (generated, distinct,
  queued, depth);
- process RSS and scratch-directory size;
- free memory, memory pressure, swap and free disk.

At the deadline it called the MBean's `stop()`. TLC 2.18's
`-Dtlc2.TLC.stopAfter` does not stop breadth-first model checking.
The harness also stopped the run cleanly on critical memory pressure or low
free disk; neither guard ever fired. Scratch, including TLC's metadir and its
periodic checkpoints, was deleted after each run. Recovery from those
checkpoints (`-recover`) was never tested.

### Configurations and invariants

| Case | Constants that differ |
|---|---|
| `Safety` | `Jobs = {a, b}`, `MixedWeights`, capacity 2, no broker crashes, runner crashes or disconnects |
| `Recovery` | `Jobs = {a}`, `UnitWeights`, capacity 1, at most 1 broker crash, 1 runner crash and 1 disconnect |
| `Stress` | `Jobs = {a, b}`, `MixedWeights`, capacity 2, at most 1 broker crash, 1 runner crash and 1 disconnect |

All three cases share these settings:

- Constants: `GraceLimit = 1`, `DurableFence = TRUE`, `SafeAbsence = TRUE`,
  `CompleteTracking = FALSE`, `ForceWhilePaused = TRUE`,
  `RecoveryRPCs = TRUE`, `BackfillLimit = 0`, `CHECK_DEADLOCK FALSE`.
- Invariants checked:
  `TypeOK`, `QueueConsistent`, `ReservationsConsistent`,
  `DurableBeforeDelivery`, `NoDuplicateLaunch`, `ClaimBeforeSpawn`,
  `ClaimBoundToRunner`, `NoClaimWhenNotReady`, `NoLiveRootUnreserved`,
  `NoKnownChildUnreserved`, `NoPrematureRelease`, `NoFutureProof`,
  `NoFalseNoLaunch`, `NoConflictingReportsAccepted`, `UnknownOutcomeHeld`,
  `NormalCapacity`, `NormalFIFO`, `NoReservationWhenNotReady`,
  `StartedBeforeFinishing` and `NoWaitResultConsistency`.

The [README](README.md#invariants-and-profiles) explains what each invariant
means.

## Results

Times are UTC; PST is UTC−8. Duration is the time until TLC was stopped.

| Run | Case | Start | End | Duration | Stop reason | Generated | Distinct | Queued | Depth | Completed | Violation |
|---|---|---|---|---:|---|---:|---:|---:|---:|---|---|
| r1 | `Safety` | 12-01 04:48:14 | 12-01 05:48:44 | 1 h 00 m | deadline, JMX `stop()` | 281,558,385 | 39,252,642 | 20,697,206 | 18 | no | none found |
| r1 | `Recovery` | 12-01 06:00:18 | 12-01 07:00:48 | 1 h 00 m | deadline, JMX `stop()` | 567,649,420 | 79,018,834 | 33,164,639 | 22 | no | none found |
| r1 | `Stress` | 12-01 07:07:33 | 12-01 08:08:04 | 1 h 00 m | deadline, JMX `stop()` | 433,188,122 | 74,523,346 | 42,932,255 | 16 | no | none found |
| r2 | `Safety` | 12-01 15:59:58 | 12-01 19:06:28 | 3 h 06 m | deadline, JMX `stop()` | 1,068,574,504 | 134,349,476 | 68,935,355 | 20 | no | none found |
| r2 | `Recovery` | 12-01 19:06:30 | 12-01 22:14:44 | 3 h 08 m | deadline, JMX `stop()` | 1,159,734,111 | 153,503,118 | 62,531,019 | 23 | no | none found |
| r2 | `Stress` | 12-01 22:14:45 | 12-02 01:26:30 | 3 h 11 m | deadline, JMX `stop()` | 1,058,075,555 | 170,670,600 | 96,642,768 | 17 | no | none found |
| r3 | `Stress` | 12-02 03:09:17 | 12-03 06:40:23 | 27 h 31 m elapsed, about 22 h 45 m awake | **killed by backstop** (see below) | 3,232,594,823 | 484,506,651 | 268,069,213 | 18 | no | none found |

Notes on the table:

- For r1 and r2, the final counts are TLC's own report after `stop()`.
- For r3, TLC was killed and printed no final report. Its counts are the
  last TLC progress line (`2026-12-03 06:39:58Z`).
- Because each run was stopped, the queues were still large. "No violation"
  means only that none was found in the states explored before the stop.
- After `stop()`, TLC still prints "Model checking completed. No error has
  been found." That line does not mean the search completed.

For comparison, the 120 s audit baselines reached 956,967 distinct states
(`Safety`), 1,808,730 (`Recovery`) and 1,389,439 (`Stress`).

### Progress over time

Distinct states, queue size and depth at selected elapsed times:

| Run | 30 min | 60 min | 2 h | 3 h | 6 h | 12 h | 18 h |
|---|---|---|---|---|---|---|---|
| r1 `Safety` | 15.2M / 8.2M / 17 | 39.3M / 20.7M / 18 | | | | | |
| r2 `Safety` | 32.1M / 17.0M / 18 | 61.8M / 32.2M / 19 | 105.6M / 54.5M / 19 | 132.1M / 67.8M / 20 | | | |
| r1 `Recovery` | 42.7M / 18.2M / 21 | 78.5M / 33.0M / 22 | | | | | |
| r2 `Recovery` | 43.0M / 18.3M / 21 | 80.1M / 33.6M / 22 | 123.2M / 50.9M / 23 | 150.6M / 61.5M / 23 | | | |
| r1 `Stress` | 41.3M / 24.1M / 15 | 74.2M / 42.7M / 16 | | | | | |
| r2 `Stress` | 42.2M / 24.6M / 15 | 77.6M / 44.7M / 16 | 133.7M / 76.0M / 16 | 166.6M / 94.2M / 17 | | | |
| r3 `Stress` | 27.9M / 16.4M / 15 | 59.4M / 34.3M / 15 | 106.2M / 60.8M / 16 | 148.1M / 83.9M / 16 | 219.0M / 123.3M / 17 | 323.7M / 180.8M / 17 | 417.3M / 232.2M / 18 |

r3 shared the machine with another heavy job early on, so its first hours
are slower than r2's.

In every run the queue was still growing when the run stopped. Each new
breadth-first level took about two to three times longer than the previous
one. After about 100 minutes, throughput fell three- to sevenfold, because
the fingerprint set and the state queue are disk-backed. In r3, `Stress`
spent about the last 10 hours at depth 18 and was still finding about 4,000
new distinct states per second.

Peak usage, by run:

| Run | RSS | Scratch |
|---|---:|---:|
| r1 | 0.6–0.9 GiB | 6–11 GiB |
| r2 | 0.6–0.8 GiB | 15–21 GiB |
| r3 | 0.7 GiB | 58.3 GiB |

The JVM heap reached about 0.95 GiB, and memory pressure never went above
`warn`.

## Round 3: sleep, backstop and post-deadline counts

The r3 `Stress` run was meant to stop by JMX `stop()` at 2026-12-02 17:45 PST
(2026-12-03 01:45Z). It did not, for three reasons:

1. **The host slept.** At 2026-12-02 14:16:49 PST, the unattended Mac was on
   battery at 1% charge and entered `Low Power Sleep`, then hibernated. The
   GitHub app's and `powerd` sleep assertions do not prevent sleep at
   critical battery. It woke on AC power at 19:02:23 PST. TLC was suspended
   for those 4 h 46 m. At the deadline, its counts were frozen at the last
   pre-sleep sample: 2,884,347,937 generated, 433,618,802 distinct,
   240,759,066 queued, depth 18.
2. **The stop probe was gone.** On wake, the probe's JMX connection failed
   (`Host is down`) and the probe exited without calling `stop()`.
3. **The backstop measured awake time only.** `check.py --timeout` uses
   Python's monotonic clock, which does not advance while macOS sleeps. The
   backstop therefore fired only after 81,942 s of awake time, killing TLC at
   22:40 PST (2026-12-03 06:40Z).

As a result, the final r3 counts include 3 h 37 m of exploration after the
intended deadline (19:02:55 to 22:39:58 PST, after wake). 433.6M distinct states is the count as of the deadline;
484.5M is everything the run explored. Cleanup succeeded: scratch was
deleted, no TLC or harness process remained, and the broker returned to idle.
Free disk never fell below 123 GiB, so the 30 GiB disk guard did not fire.
TLC wrote checkpoints every 30 minutes, but they were deleted with scratch,
so the run cannot be resumed.

For future long runs:

- keep the host on AC power and hold an assertion such as `caffeinate -s`;
- base the backstop on wall-clock time;
- make the probe reconnect, or have the harness stop TLC directly;
- if resuming matters, keep the metadir outside the deleted scratch and
  test `-recover` on a small case first.

## Stable v1.7.4 runs (TLC 2.19)

The following sequential runs used clean commit
[`a580f1f35fa3bbb45865ad2ad249b05588d26a00`](https://github.com/boumenot/tuna/commit/a580f1f35fa3bbb45865ad2ad249b05588d26a00)
and the stable v1.7.4 jar (TLC 2.19 rev `5a47802`). `BrokerRunner.tla` and
the three configurations match the earlier runs. The stable `check.py`
omits the unsupported `-noGenerateSpecTE` option.

Each run had its own shared-broker admission, native macOS arm64 Zulu JDK
21.0.11, `-Xmx1024m`, one worker and `-fpmem 0.05`. The Mac was on AC under
`caffeinate -s`; the harness used a 30 GiB disk reserve, critical-memory
and AC guards, JMX reconnection, and wall-clock and safety backstops.
Times are UTC; end times are the host snapshots immediately after the runs.
Durations are to the JMX stop request, not completion of the state space.

| Case | Start | End | Stop after | Stop reason | Generated | Distinct | Queued | Depth |
|---|---|---|---:|---|---:|---:|---:|---:|
| `Safety` | 12-04 03:10:20 | 12-04 04:10:23 | 1 h | deadline | 318,712,575 | 43,931,074 | 23,160,167 | 18 |
| `Recovery` attempt | 12-04 04:22:30 | 12-04 04:34:45 | 12 m 7 s | critical memory pressure | 77,644,048 | 12,205,976 | 5,336,407 | 18 |
| `Recovery` retry | 12-04 05:06:21 | 12-04 06:06:24 | 1 h | deadline | 469,594,885 | 66,152,274 | 27,927,565 | 22 |
| `Stress` | 12-04 06:16:27 | 12-05 01:47:54 | 19 h 30 m 52 s | user-requested early stop | 3,331,358,989 | 498,951,947 | 276,192,477 | 18 |

TLC printed final counts after every JMX stop and reported no invariant
violation. **All four searches were incomplete.** The first `Recovery`
attempt stopped on critical memory pressure and did not satisfy its one-hour
target; the retry did. Another workload overlapped that attempt, and the
broker snapshot at the stop reported four occupied units against capacity two.
The coordinator identified force-started jobs that bypassed capacity.

The user originally selected a 24-hour `Stress` run, then requested that it
stop at the recorded time and accepted that shorter run for this worklog.
The harness classified the stop-request file as `safety: user-requested early
stop` and exited 1, so the sequence driver reported failure; `check.py`
and TLC themselves exited 0 after the JMX stop. Neither the memory, disk or
AC guard nor either backstop caused the `Stress` stop. Scratch and checkpoints
were deleted; a longer future run must start afresh. The separate multi-day
soak remains excluded.

Selected `Stress` JMX samples, rounded to millions and taken within about
15 seconds of the indicated elapsed time:

| Elapsed | 30 min | 1 h | 2 h | 3 h | 6 h | 12 h | 18 h |
|---|---|---|---|---|---|---|---|
| Distinct / queued / depth | 34.1 / 20.0 / 15 | 57.2 / 33.1 / 15 | 110.8 / 63.3 / 16 | 170.5 / 96.5 / 17 | 264.9 / 148.3 / 17 | 379.7 / 211.3 / 18 | 476.1 / 263.5 / 18 |

For the one-hour `Safety` and `Recovery` runs, the stable jar reached
43.9M and 66.2M distinct states versus 39.3M and 79.0M in the earlier r1
runs. The stable `Stress` run reached 499.0M at 19 h 31 m; the earlier r3
reached 484.5M after about 22 h 45 m awake, including post-deadline work.
Different durations, fingerprint choices and shared-machine load prevent
attributing these differences to the TLC version.

TLC reported `Stress` fingerprint-collision estimates of 0.077
(`calculated (optimistic)`) and 0.014 (`based on the actual fingerprints`).
These are additional limits on the explored evidence, not estimates of an
implementation defect. The `Stress` peak sampled scratch was 62.1 GiB and
peak JVM RSS was 924.4 MiB; host-wide free memory reached 25% and swap
reached about 6.9 GiB.

## Caveats

- **The runs are independent.** Each one started from the initial state and
  repeated most of the earlier runs' work. Their distinct counts overlap and
  must not be added together. The largest single count for a case is that
  run's lower bound on the case's reachable states; for `Stress` that is
  499.0M.
- **A stopped search is not a completed search.** No run reached an empty
  queue. All three state spaces remain unbounded by these runs and much
  larger than explored.
- **No violation found is not a pass.** It means no violation was found in
  the explored prefix, which is breadth-first up to the reported depth and
  partly into the next level. Violations reachable only at greater depths
  are not excluded.
- These results do not change the [limitations](README.md#limitations) of
  the model itself.

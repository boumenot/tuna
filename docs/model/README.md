# Broker/runner TLA+ review

This is a finite design model for [Tuna](../design.md), not
broker code or a proof of an implementation. The design record distinguishes
user decisions from the model's simplifying assumptions and proposed RPC and
storage layouts.

The [source and model audit](source-audit.md) inventories all model families,
maps them to current code, and records the reviewed bounds and limitations.
The [long model runs](long-runs.md) record what was explored when the wide
`Safety`, `Recovery` and `Stress` profiles ran under TLC 2.18 and stable
v1.7.4 (TLC 2.19): the commit, duration, settings and final counts. None of
those searches completed.

The separate [monitor freshness model](MonitorFreshness.md) covers the
broker-to-monitor stream, observed health, replay and stale presentation.
The [SSE replay model](SSEReplay.md) covers listener-incarnation fencing,
reconnect, retention gaps and delivery of the HTTP event feed.

## Storage initialization

`StorageInitialization.tla` models two concurrent openers and the bounded
WAL-configuration retry in `storage.enableWAL`. `ReadWAL`, `Reserve`,
`EnableWAL` and `Busy` abstract SQLite's journal-mode lock acquisition and
upgrade: a conflicting upgrade may return `SQLITE_BUSY` without invoking
the busy handler. `Busy` releases the statement's locks before `Retry`;
the implementation finalizes `QueryRow.Scan` before waiting and retrying.
`BeginBootstrap` and `CommitBootstrap` abstract the existing immediate
transaction and its under-lock schema recheck. SQLite's transaction
atomicity is assumed, not reimplemented or proved by this model.

`Stop` models cancellation, non-busy errors and deadline expiry; `Tick`
abstracts elapsed time, not the real five-second duration or retry interval.
With two actors and two ticks, the safe profile checks types, lock ownership,
durable WAL/schema state before success, and that a transient busy result
alone is not returned as failure. Weak fairness for clock ticks and actor
steps gives eventual completion (success or an explicit error), not
guaranteed success under arbitrary contention. TLC explored 474 distinct
states (1,485 generated). Removing the retry violates `NoTransientFailure`;
the separate reachability witness reaches the retry state. All three
profiles run in the Tuna test target.

`TestOpenWaitsForJournalModeWriter` holds a real rollback-journal reserved
writer lock while opening empty and current-schema databases. It reproduces
immediate busy errors in both bootstrap WAL setup and final WAL setup
without the fix, then checks lock release and cancellation. The original
two-opener flake did not recur in 1,000 pre-fix repetitions; the exact
original failing statement remains unconfirmed. This bounded model does
not establish that every possible startup busy error originates in WAL
configuration, or model SQLite internals, actual scheduling or larger loads.

## Finished-history synchronization

`FinishedHistory.tla` checks the bounded last-X projection when a list
response and the event stream observe different broker sequences. `Finish`
and `Delete` abstract committed job events; `StartRead` captures the page and
sequence in the same transaction, as `storage.Reader.ListJobs` does.
`FinishRead` models delivery of that response to
`MonitorSession.refreshRecent`; `Deliver` corresponds to
`MonitorState.apply`, with the page's sequence fencing already-reflected
events. A displayed deletion triggers a refill. `FailRead` models a failed
request, retried by the monitor on heartbeat, and `Resnapshot` models a
gap or expired replay. The real consumer processes stream events serially
with a history request. The model abstracts timestamp ordering as a fixed
rank, the database implementation, transport, metadata-only updates and UI.

The safe configuration checks types, the window bound, the projection at the
page/stream sequence and the visible projection. With weak fairness for
reads and delivery, bounded failures and no indefinitely arriving jobs, it
also checks eventual synchronization. With three jobs, a two-job window,
four events, one failed read and one resnapshot, TLC explored 30,599 distinct
states (97,679 generated) without a violation; all modeled actions were
enabled. Removing the fence produces a concrete stale resurrection: a job
finishes, is deleted, the query observes the deletion, and an older buffered
finish reintroduces it. The Swift
`historySnapshotDoesNotResurrectAnAlreadyDeletedJob` regression exercises
that trace. A separate reachability witness confirms a page can be ahead of
the stream. All three profiles run in the regular Tuna test target.
These checks do not prove the implementation, arbitrary history sizes,
actual transport delivery or unmodeled wall-clock behavior.

## Queue priority model

`QueuePriority.tla` models serialized submissions, no-wait decisions,
admissions, reprioritization, reorder, cancellation, release, disconnects
and a crash/restart. Its `Submit`, `NoWait`, `Admit`, `SetPriority` and
`Move` actions correspond respectively to `storage.Tx.Submit`,
`scheduler.TrySubmitAndWatch`, `scheduler.admitLocked`,
`scheduler.SetPriority`/`storage.Tx.SetPriority`, and
`scheduler.move`/`storage.Tx.MoveBefore`. Priorities and queue sequences are
durable across restart; registrations are volatile. Process launch,
resource sharing, pause and forced admission are abstracted
here and covered separately by `BrokerRunner.tla` and implementation tests.

The safety profiles check capacity, bounded bypass, unique sequences,
non-preemption, priority/FIFO order, exact no-wait placement, reorder and
restart persistence. No unconditional starvation-freedom is asserted:
strict priority permits an infinite stream of higher-priority arrivals.
Progress requires jobs to finish and higher-priority arrivals to cease, plus
connected runners and a ready, unpaused broker with passing resource checks.

With three jobs, two priorities, capacity 2, bypass limit 1 and one crash,
`QueuePrioritySafety` completed at 339,765 distinct states (1,961,801
generated); every action was enabled. `QueuePriorityStrictSafety` used no
backfill or crash and completed at 113,147 distinct states. Deliberate
sequence-only ordering, omitted reorder clamp, and no-wait placement at the
global back or front of the priority level each violated its expected
invariant. Reachability witnesses exercised priority overtaking, a
lower-numbered job waiting behind a held job, clamping, and overtaking after
restart. `QueuePriorityQuick` and the mutation/witness profiles run in the
regular Tuna test target. `QueuePriorityBadHistory`, `QueuePriorityBadJob`
and `QueuePriorityBadTarget` corrupt the previous snapshot and the job and
target in `last`, respectively; each must violate `TypeOK`. These are bounded
design checks, not proof of the implementation, real timing or larger workloads.

The remaining sections describe the separate `BrokerRunner.tla` model,
which abstracts priority and uses sequence-only queue order.

## Live capacity

[`LiveCapacity.tla`](LiveCapacity.tla) checks the serialized boundary
between runtime limits and admission. `Resize` and `Retune` leave held weights
alone; `Admit` abstracts one `admitLocked` or no-wait reservation of an
otherwise eligible job; `Release` represents a verified release.
`Restart` restores the startup limits without releasing held work.
Pause and maintenance are separate barriers, and readiness after restart
is explicit. The model omits queue order, memory and settling checks, force-start,
publication delivery, and the timing of the increase-triggered admission
loop; those remain in other models or implementation tests. It checks safety
and reachability, not fairness or liveness.

With weights 3 and 1, capacities 1 through 3, and two CPU limits (only the
higher one admits sharing at the modeled sample), TLC 2.19 generated
34,313 states (5,602 distinct; depth 13).
`LiveCapacityNoGuard` drops the capacity guard and violates `ValidAdmission`.
`LiveCapacityDrainReached` witnesses that a decrease can leave occupancy
above the limit and that a waiting job can then be admitted after release,
without an intervening increase or restart.

```sh
nix develop -c python3 docs/model/check.py LiveCapacitySafe \
  LiveCapacityNoGuard LiveCapacityDrainReached --coverage --timeout 30 \
  --logs build/tuna-model
```

## Automatic weights

[`AutoWeight.tla`](AutoWeight.tla) checks the #205 design for resolving
`--weight auto` once, at acceptance. `Send` and `Lose` model a runner's
submission, its lost reply and a retransmission with the same idempotency
key; `Accept` is one storage write transaction that returns a stored
decision for an existing key, keeps a no-wait busy refusal key-only, or
resolves the weight from the durable history and per-key estimate and
commits it with the job (and, for no-wait, its reservation). `Observe`
records a finished run (usable or not) under the next durable observation
sequence, concurrently with submissions; `Load` changes the free capacity
the no-wait decision sees; `Crash` and `Restart` lose only replies. One
match key, three submissions (one no-wait), capacity 3, default 2, a
two-run minimum, a two-run lowering step and a three-run window keep the
search small; with at most nine runs the nearest-rank p90 is the window's
maximum target. The real constants are 5, 5 and 20.

It checks that every reply and committed weight equals the first committed
decision whatever history arrived since (`StableDecision`), that raising is
immediate and lowering is one step after `Step` new usable runs
(`LowerSlowly`), that only usable observations are used (`OnlyUsable`), that
the estimate changes only with a committed job (`EstimateWithJob`) and that a
no-wait reservation holds the resolved weight clamped to capacity
(`HeldMatches`). `AutoWeightQuick` (four observations) runs in the Tuna test
target; `AutoWeightSafe` allows five. Mutations recompute on retransmission
(`AutoWeightRecompute`), lower straight to the target (`AutoWeightNoStep`),
learn from unusable runs (`AutoWeightUnusable`) and update the estimate on a
busy refusal (`AutoWeightEarly`); each violates its property. Witnesses reach
a lowered and a raised estimate and a pending retransmission whose fresh
resolution would differ from the stored one. The model abstracts percentile
arithmetic, capacity changes, queue order and event delivery.

```sh
nix develop -c python3 docs/model/check.py AutoWeightQuick AutoWeightRecompute \
  AutoWeightNoStep AutoWeightUnusable AutoWeightEarly AutoWeightLowered \
  AutoWeightRaised AutoWeightStale --timeout 180 --logs build/tuna-model
```

## Tooling and reproduction

The harness requires the expected exit code and violation diagnostic for
negative cases. `RunnerFinishBlocking` accepts TLC's named
`AckWhileFinishBlocked` temporal violation and the older aggregate temporal
diagnostic; a different named property is not an expected counterexample.

The pinned Nix shell includes the stable TLA+ 1.7.4 jar and Java 21.
The jar reports TLC 2.19 (rev `5a47802`, 8 August 2024); the earlier
prerelease results below used TLC 2.18 (rev `5b3286b`). Windows uses the
same jar and SHA-256. The 1.8.0 prerelease is continually republished
upstream and cannot serve as a reproducible pin. `tlc` and
`tlasany` resolve from the shell without a global install. The wrappers use
their Nix JDK; no system `java` is required.

Existing state counts in this guide are historical, not v1.7.4 results,
unless explicitly identified otherwise. The
[heap benchmark](benchmark.md#results-tlc-219-v174-safety-2026-12-04)
records six new, incomplete v1.7.4 searches separately from the TLC 2.18
measurements. The [long-run record](long-runs.md#stable-v174-runs-tlc-219)
also separates the v1.7.4 results from the earlier runs.

The stable jar accepts `-fpmem` and `-metadir`, but not the prerelease's
`-noGenerateSpecTE` option. Its trace-spec generation is opt-in via
`-generateSpecTE`, which the harness does not pass.

```bash
nix develop -c tlc -help
nix develop -c bash -c 'cd docs/model && tlasany BrokerRunner.tla'
```

These deliberately tiny focused scenarios each explore at most ten distinct
states at the bounds below; they are not a proof of the combined system.
They run directly because they are short, non-heavy checks:

```bash
nix develop -c bash -c \
  'export JAVA_TOOL_OPTIONS=-Xmx256m
   python3 docs/model/check.py \
     BackfillScenarioSafety RecoveryAdmissionSafety \
     BackfillDisconnected RecoveryAdmission \
     NoWaitBackfillSafety NoWaitOrderSafety \
     NoWaitHeadSafety NoWaitDisconnectedSafety NoWaitStrictSafety \
     NoWaitPausedSafety NoWaitRegistrationSafety NoWaitLaunchSafety \
     NoWaitBackfill NoWaitOrder NoWaitLaunch \
     --logs /tmp/tuna-tlc-witnesses'
```

Each committed `.cfg` describes its bounds. `check.py` uses one worker by
default (`--workers N` overrides it; see the
[worker-count results](benchmark.md#worker-count-tlc-219-safety-2026-12-10)) and a
temporary state directory, records the complete TLC log, and rejects parse
errors, incomplete runs, wrong exit codes or unexpected properties. On
Windows it allows up to 30 seconds of retry delays when a file remains locked
after TLC exits; a lock that persists still fails the run. Pass `--coverage`
to enable TLC action coverage for every requested case;
some families already enable it by default. Coverage can increase checking
time and memory. Positive cases require TLC exit 0 and a completed search.
Negative witnesses require
exit 12 and the named deliberately violated invariant; the blocking-runner
mutation requires exit 13 and a temporal violation. A successful wrapper exit
means the intended trace was found, **not** that the property is true.

Run CPU- or memory-heavy checks, full suites, and any command that may load
the machine for more than a minute through the shared heavy-work gate.
Larger focused checks, batches, and the wider `Safety`, `Recovery` and
`Stress` profiles can be costly; do not assume that a previous quick run
will remain quick after a model change. For example:

```bash
"$HOME/.local/bin/tuna" --port 49783 -- nix develop -c bash -c \
  'export JAVA_TOOL_OPTIONS=-Xmx768m
   python3 docs/model/check.py Safety Recovery \
     --logs /tmp/tuna-tlc-full'
```

Run `Stress` separately through the same gate when deliberately checking its
larger bound. If the compatible installed runner or shared broker is
unavailable, report heavy checks as unrun; do not bootstrap another runner,
bypass contention, or run heavy checks unlocked. In particular,
`RecoveryReportSafety` and `RunnerDeathCleanup` have previously taken more
than a minute in this session and require the gate.

[`benchmark.md`](benchmark.md) measures fixed-duration TLC resource use
across JVM heap sizes and records the latest `Safety` comparison.

### Time budget in `test tuna`

`dart tool/dev.dart test tuna` (and so `check all`) passes `--timeout 180`
to `check.py` (`modelCaseTimeoutSeconds` in `tool/lib/dev.dart`). The
budget is per case and measured as wall-clock time around the whole TLC
process, including JVM start-up, so it exceeds TLC's own `Finished in` time;
`check.py` prints each case's `wall` time. The budget is a backstop that
turns a hung or runaway search into a failure, not a performance gate.

Rule: at least four times the slowest case's measured wall time while the
broker ran nothing else, so a loaded machine cannot fail a correct search.
Measured on Windows x64 on 2026-12-06 (TLC 2.19, one worker,
`-Xmx256m`), the 101 cases took 1,106 s in total. The slowest were
`ReleasePublicationSafe` 33.6 s, `QueuePriorityRestart` 28.0 s,
`FinishedHistorySafe` 25.9 s and `VolatileFence` 24.7 s. During a brokered
`check all` alongside another job, the same cases took up to about twice as long:
`ReleasePublicationSafe` and `VolatileFence` exceeded the previous 45 s
budget although TLC reported 44 s and 42 s. 180 s is 5.4 times the slowest
case. Re-measure and revise the budget when a model change makes a case
slower than 45 s.

## Modeled boundaries and choices

`db` and `queue` represent committed SQLite rows and explicit queue order.
Every submit, reservation, claim, report, cancellation, release or move is a
separate serialized transaction. Committing a reservation or claim, sending
its message, actually spawning, reporting the result and verifying exit are
distinct actions. Broker crashes occur between transactions and committed
state survives. The model assumes the requested `FULL`/macOS `fullfsync`
durability works; it does not model OS, filesystem or hardware failures.

Each job represents one logical submission and one grant. The assigned runner
incarnation is abstractly a unique number: it represents the chosen UUIDv4
plus OS process identity, not UUID generation or the mechanics of verifying
PID/start-time and boot identity. Reconnection preserves it; a restarted
runner gets a different one. A claim is recorded before its reply may let the
original runner spawn. Claim replies and grant snapshots can be lost,
duplicated or delayed, and the runner serializes spawn with sealing. A
replacement cannot reuse the durable claim. A crash before spawn can leave a
claimed grant without a root identity or outcome.

The selected no-future-launch fence is either the original runner's serialized
seal or verified death of that exact incarnation. The additional no-launch
case is an atomic broker prevention of an unclaimed grant, or an original
runner's seal confirming no spawn. Process exit and no-future-launch are
separate facts. A root and one child are independently modeled; a runner
crash does not kill them. `BrokerForceStop` models the delegated policy of
force-stopping verified job processes after **OS-verified** death of the
assigned runner incarnation (`proof = "runner_dead"`) and a recorded root
identity: it stops the root and a known child, but never an untracked child,
and it changes no reservation. Disconnects and timeouts cannot enable it. Start and finish messages may arrive in either order. The
finish-first transition records the root and outcome atomically; matching
retries do not change state and conflicting subsequent reports cannot
replace those values. First-report authenticity and exact RPC responses are
not modeled.

Before release, the model requires fencing and either confirmed no launch or
an identified exited root plus no live known child. It invalidates an
absence observation if a live child is discovered before release. It permits
an **untracked** child to survive, reflecting the user's best-effort choice;
it does not model later discovery after release. Timeout, disconnect, an
empty scan, an unknown outcome and ordinary reports do not by themselves
free the reservation. There is no unsafe override for an unknown root.

Normal admission requires a ready broker, an unpaused queue, capacity and
the abstract live resource check, and either the connected head or bounded
backfill. Backfill applies only when the connected head is blocked solely by
capacity; it admits the earliest later job whose runner is up and connected
and whose weight fits. An earlier disconnected or unavailable follower
retains its position but does not block a later eligible follower. A
disconnected head still blocks all normal admission. Backfill increments the
head's durable bypass count, which `BackfillLimit` bounds (0 is strict
FIFO; the delegated default is 1). Weights are within `1..Capacity`: the
broker clamps a larger weight to its capacity, so the model treats clamping
as an input restriction rather than a separate state.

`TryNoWait` makes one atomic normal-admission decision for a connected
candidate treated as if appended to the queue. It records either an issued,
held reservation without a queue entry or a durable `busy` result with no
job, queue entry or reservation. A busy key cannot be reused by modeled
ordinary submission. A capacity-blocked head can be bypassed only within its
limit and after any earlier eligible follower. The model's connection flag
is the broker's observation, not proof the physical stream remains open.
It does not model actual RPC responses, payload equivalence, history
deletion, lookup, network races or no-wait retry eligibility.

Manual reorder and force are explicit exceptions; a forced job counts toward
occupied capacity and may be admitted while paused, but not during recovery.
Cancellation removes queued work or records a request for granted work; it
does not prove termination. The user chose runner-first termination with a
broker fallback on verified identities after either a configurable
acknowledgment deadline or completion deadline expires, or after verified
runner death. Acknowledgment
does not mean completion, and neither deadline expiry is release evidence.
Configurable, unmeasured starting defaults are 5 seconds for acknowledgment
and 30 seconds for completion after acknowledgment. Explicit cancellation
immediately force-stops verified job processes, with no graceful phase
(superseding graceful-then-force). The delegated clock rules (acknowledgment
from the cancel commit, completion from the acknowledgment commit, full
restart once a restarted broker is ready, recorded sticky takeover and an
explicit failure report) are timing refinements; platform handling and
coordination remain open.
The model abstracts who terminates: root and child
exits are nondeterministic, so release safety is checked whichever party
causes them. It does not model either deadline, acknowledgments, the
failure report, the takeover record, coordination of two termination attempts, signal
delivery or escalation, and it never cancels on runner crash or disconnect.
The user's blocked-takeover rule (on deadline expiry, the broker may kill a
live runner that blocks safe coordination, taking over only after that exact
incarnation is verified dead) maps onto the existing nondeterministic runner
crash: release still requires the verified-death or seal fence plus the
release checks, so a broker-induced runner kill cannot free capacity by
itself. Stopped descendants, lost reports and failed kills are not modeled.
Recovery permits existing-job reports/rejoin but blocks new
submissions, claims and admissions. The user explicitly permits an original
runner to spawn under a previously committed claim even while recovery is
underway or storage has failed; the reservation stays held. Under the
delegated scoped-recovery policy, the `recovering` state abstracts storage
that has been reopened and trusted with complete durable accounting:
`RecoveryDone` no longer waits for every held reservation to be reconciled.
Unreconciled reservations (including an unfenced pre-crash claim) stay held
and counted in `Occupied`, so they constrain later admissions but no longer
block unrelated ones. `Reconcile` remains an observation, not a release.

`StorageFailure` moves the broker to a non-ready mode where it cannot commit
new reservations or claims; `StorageRestored` re-enters recovery rather
than immediately becoming ready. A crash while storage is failed does not
silently repair it. The model assumes already committed database state
survives and does not model corrupt bytes, hardware behavior, error responses
or acknowledgements, so it cannot prove the database-failure implementation.

Grace advances only while the broker is ready and the queued runner is
disconnected; successful reconnect resets it. Reconnect and expiry are
serialized actions. This model does not count time during recovery even
when rejoin is already available; the exact reconnect-ready point remains
open. The model keeps pause across restart, matching the user's decision;
this models persistence but does not prove an implementation commits and
reloads it correctly. `GraceSafety` uses 30 abstract eligible-time ticks to
check the chosen grace threshold, but neither a tick nor a timeout probe models
real elapsed time. The checks do not prove wall-clock behavior or the
heartbeat and launch-timeout intervals.
The model starts each runner connected. Under the delegated registration
rule, a submission is queued unregistered with grace running until its first
`WatchJob`, which is handled exactly like the modeled reconnect from a
disconnected queued state. Starting connected therefore skips only that
prefix; an unregistered submission behaves like a modeled disconnect and is
never reserved before it registers.

## Descendant scan barrier

`DescendantScan.tla` isolates one already-fenced job, its root and one possible
child. It checks that a known live child or a captured stable live child cannot
be unreserved, that an unsuccessful scan cannot authorize release, that an
unstable identity cannot become known, and that committed identities survive
a broker crash. Exit verification is sound by assumption. A successful scan
may omit a live child; a crash or storage reopen may discard an uncommitted
observation. These are explicit best-effort limits, not exit evidence.

`StartScan` models the in-flight state in `scheduler/discovery.go`; snapshot
steps model stable, unstable or omitted results. `FinishScan` corresponds to
the `TrackProcess` transaction before opening the barrier. `FailScan`,
`RejectUnstable`, `Crash`, `Restart`, `StorageFailure` and `ReopenStorage`
model loss, errors and volatile-state reset. `VerifyRoot`, `VerifyChild` and
`Release` correspond to `scheduler/launch.go` and the storage release
recheck. The existing no-future-launch fence and outcome checks are assumed
already satisfied; the no-launch exception is outside this focused model.
Process identity primitives, multiple jobs, full ancestry traversal and
signal delivery are abstracted away. Termination signals only stop or kill,
so they appear as nondeterministic exits; no runner/broker termination
interlock exists (design section 3).

The liveness property requires eventual release once both processes have
exited. It assumes bounded crashes and scan/storage failures, weak fairness
for recovery, sampling and verification, and strong fairness for release;
it does not assume that a live process eventually exits.
`DescendantScanQuick` has no crashes or failures. `DescendantScanSafety`
allows one broker crash, one scan failure and one storage failure, and is
part of `dart tool/dev.dart test tuna` along with mutation and reachability
witnesses.

On macOS on 2026-11-26, the quick safety/liveness check explored 367 generated
and 153 distinct states with no error. The crash/failure safety and liveness
check explored 6,289 generated and 2,038 distinct states with no error.
Removing the in-flight release guard produced the expected
`NoCapturedLiveUnreserved` counterexample (1,618
generated / 668 distinct states): an earlier scan omits a child, a later
scan captures it, and root-exit evidence releases before the capture is
committed. Allowing an unstable child into tracking produced the expected
`NoUnstableDescendants` counterexample (36 / 27 states). These are checks of
the bounded model, not proofs of the implementation; deterministic Go tests
exercise the corresponding release race and unstable identities. Separate
witnesses reached stable capture, a restart with a committed child and scan
failure; TLC coverage showed every modeled action enabled.

## Finish-report cancellation

`RunnerFinish.tla` starts after an eligible command exits, with its finish RPC
pending. It separates the broker's finish commit, cancellation commit and
release event from delivery of the finish reply and event. The runner can
handle cancellation while the reply is withheld, acknowledge it independently,
and retain an early finished event until it can decide whether to retry.
`HandleFinishReply` also models a cancellation found in the returned job.
These actions map to `runner/attempt.go`; the deterministic runner regressions
cover a blocked reply, cancellation in the reply and a finished event arriving
first. An additional runner test covers cancellation first observed in a
different lifecycle reply while pending reports are drained.

The model checks that acknowledgment requires a request, the runner does not
return while its modeled finish RPC remains pending, and retry requires a
finished event and no committed cancellation. Under weak fairness for
cancellation handling and acknowledgment, a withheld finish reply cannot
indefinitely block the acknowledgment. This assumes the cancellation event
reaches a live runner and the acknowledgment can commit; it does not model
actual deadlines, failed RPCs, runner signals, other lifecycle reports,
recovery's `UNKNOWN` outcome, process termination, broker crashes or multiple
jobs. In the implementation, a signal bounds finish delivery to a one-second
grace, after which an undelivered report can return without a committed
outcome; the reservation stays held until the broker verifies exit. The
runner's signal-before/during-report regressions exercise that behavior, but
the model does not establish it.

The bounded check explored 128 generated / 81 distinct states with no error.
Blocking the event loop produced the expected temporal counterexample:
cancellation commits while the finish reply is withheld and remains
unacknowledged. Dropping an early finished event violated
`NoDroppedEarlyFinal` (12 / 12 states). Separate witnesses reached an
acknowledgment and a finished event while the reply was pending; coverage
showed every modeled action enabled. These are model results, not proof of
the implementation. The cases run in `dart tool/dev.dart test tuna`; run
them alone with:

```bash
nix develop -c env JAVA_TOOL_OPTIONS=-Xmx256m \
  python3 docs/model/check.py RunnerFinishSafety RunnerFinishBlocking \
  RunnerFinishDropped RunnerFinishEarlyAck RunnerFinishEarlyFinal \
  --logs /tmp/tuna-runner-finish
```

## Runner exit and takeover

`RunnerExit.tla` follows one claimed, sealed job with a recorded root from
`ReportStarted` until release. It models the race between the runner's finish
report, the runner's own exit, the root and one child exiting, discovery
passes (which may miss a just-started job, or fail) and the reconciliation
that decides a runner-death takeover. The service's maintenance tick runs a
discovery pass and then `Reconcile` in order; runner reports and process
exits interleave anywhere.

| Spec | Code |
|---|---|
| `ReportFinish` | `Scheduler.ReportFinished` (`scheduler/launch.go`), releasing in the same transaction via `reconcile` |
| `RunnerExit`, `Reconcile` `dead` | runner probe, `TrackProcess`/`VerifyProcessExited`/`FenceRunnerTerminated` and `markUnknown` in `Scheduler.Reconcile` |
| `BarrierOK`, `ok` | the discovery-barrier and tracked-exit checks of `Scheduler.reconcile` |
| `needs` (`LiveTracked`) | `Scheduler.cleanupNeeded`: a tracked non-runner process not verified exited |
| `record` | `takeoverReason` + `RecordTermination(RUNNER_DEAD)` |
| `DiscoverStart`/`Commit`/`Missed`/`Fail` | `Scheduler.Discover` (`scheduler/discovery.go`) |
| `Terminate` | `Scheduler.Terminate` (`scheduler/terminate.go`) |

`OldTakeoverRule` restores the previous rule, which recorded a takeover
whenever release was not yet possible. Its counterexample (74 distinct
states, depth 5) is the observed spurious `RUNNER_DEAD`: the root exits, the
runner exits, a discovery pass has not yet covered the root, and `Reconcile`
records a takeover although nothing is alive. The same holds after a
committed finish report. Go regressions
`TestRunnerExitAfterFinishBeforeDiscoveryIsNotATakeover` (no pass yet, and
a failed pass) and `TestUnreportedRunnerDeathWithExitedRootIsNotATakeover`
reproduce it against the scheduler; `TestRunnerDeathBeforeDiscoveryTakesOverLiveRoot`
and the existing runner-death tests keep real takeovers.

With the fix, `RunnerExitSafety` (fair spec, no discovery failure) checked
`NoSpuriousTakeover`, `TakeoverNeedsDeadRunner`, `NoTrackedLiveUnreserved`,
`NoCapturedLiveUnreserved` and `ReleaseNeedsOutcome`, plus
`CleanupEventually` (a live tracked child after runner exit is taken over or
gone) and `ReleaseEventually`: 750 generated / 335 distinct states, depth 12.
`RunnerExitFailureSafety` checked the safety invariants with failing
discovery passes: 1,222 / 497 states, depth 13. Liveness is not claimed when
discovery can fail indefinitely. Removing the barrier (`RunnerExitNoBarrier`)
violated `NoCapturedLiveUnreserved` (69 distinct states): a finish report
releases while an in-flight pass has captured a live child. Witnesses reached
a clean release after runner exit with no takeover and a takeover of a
tracked child. Coverage showed every action enabled where its constant
allows it.

Abstracted: probe errors (the code treats them as live), launch
investigation and unknown roots, cancellation reasons and deadlines (not
gated by the cleanup check; `TestCancelDeadlineReleasesSilentRunnerAfterRootExit`
covers their release role), Terminate's freeze rounds, PID reuse, broker
restart and multiple jobs. These are bounded model results, not proof of the
implementation. Run them alone with:

```bash
nix develop -c env JAVA_TOOL_OPTIONS=-Xmx256m \
  python3 docs/model/check.py RunnerExitSafety RunnerExitFailureSafety \
  RunnerExitOldRule RunnerExitNoBarrier RunnerExitCleanRelease \
  RunnerExitDeathTakeover --logs /tmp/tuna-runner-exit
```

## Windows process identity and termination

`WindowsProcess.tla` checks the Windows x64 mechanism approved in design
section 3 ([#68](https://github.com/boumenot/tuna/issues/68)); native API
validation remains required.
It follows one claimed job: the runner creates a kill-on-close job object,
starts the root inside it, and holds the job handle and the root's process
handle until it exits. One child can fork; the broker can crash (at most
`MaxBrokerCrashes` times) and restart, open its own job handle by
duplicating the runner's, cancel, terminate and release. A PID can be reused
by an unrelated process only after the root exited and every handle to it
closed. `"dying"` means termination was requested but the kernel has not
finished it: `TerminateProcess`/`TerminateJobObject` are not exit proof.
The launch fence and outcome checks are abstracted as in `DescendantScan.tla`.

| Spec | Approved design mechanism |
|---|---|
| `CreateJob`, `Spawn` | unnamed job with kill-on-close and no breakaway; `CreateProcess` with `PROC_THREAD_ATTRIBUTE_JOB_LIST` |
| `Fork` | descendants inherit job membership |
| `OpenJob` | `DuplicateHandle` from the identity-verified runner (`Acquirable`) |
| `RunnerDies`, `BrokerCrash` | closing the last job handle terminates every member |
| `RunnerTerminate`, `BrokerTerminate` | `TerminateJobObject` plus identity-bound `TerminateProcess` (open, compare creation time, terminate through that handle) |
| `Release` | root and tracked processes verified exited; with an acquired job it must also be empty, otherwise it falls back to identities only when the job cannot be acquired |

Invariants: `NoForeignKill` (no reused PID or squatter's job is killed),
`NoKillWhileRunnerLive` (a broker crash alone never kills a live job),
`NoTrackedLiveUnreserved` (the existing release rule) and
`NoLiveDescendantUnreserved` (no descendant is left running and unkilled
after release; stronger than the macOS best-effort rule).

| Case | Changed constant | Result |
|---|---|---|
| `WindowsSafety` | none | passes: 3,389 generated / 1,092 distinct states, depth 17 |
| `WindowsReopenKill` | `KillMode = "reopen"` | `NoForeignKill` (734 distinct, depth 10): verify, root exits, PID reused, kill by reopened PID |
| `WindowsUncheckedKill` | `KillMode = "nocheck"` | `NoForeignKill` (307, depth 8): terminate a reused PID without the creation-time check |
| `WindowsLateAssign` | `AtomicAssign = FALSE` | `NoLiveDescendantUnreserved` (484, depth 8): a child forked before assignment is outside the empty job |
| `WindowsNoKillOnClose` | `KillOnClose = FALSE` | `NoLiveDescendantUnreserved` (245, depth 8): an untracked child outlives its runner and release |
| `WindowsBrokerOnlyHandle` | `RunnerHoldsHandle = FALSE` | `NoKillWhileRunnerLive` (113, depth 6): a broker crash closes the last handle of a live job |
| `WindowsByName` | `AcquireByName = TRUE` | `NoForeignKill` (127, depth 6): a squatter's job under a freed name is terminated |
| `WindowsSkipJob` | `ConsultJob = FALSE` | `NoLiveDescendantUnreserved` (135, depth 7): release on identities while the job still holds a child |
| `WindowsDeniedExit` | `DeniedIsExited = TRUE` | `NoTrackedLiveUnreserved` (103, depth 6): access denied counted as exit |
| `WindowsDyingFork` | `DyingCanFork = TRUE` | `NoLiveDescendantUnreserved` (348, depth 8): a member being killed creates a live child after kill-on-close |
| `WindowsJobRelease` | none | witness `NeverJobRelease` reached (177, depth 7) |
| `WindowsFallbackRelease` | none | witness `NeverFallbackRelease` reached (181, depth 7) |

Coverage of `WindowsSafety` showed every action enabled except the
mutation-only `LateAssign`, `Squat`, `RunnerDropHandle`, `BrokerVerify` and
`BrokerKillByPid`. `WindowsDyingFork` is an assumption about Windows, not a
design choice: #69 must confirm that a terminating process cannot create a
live job member before relying on the identity fallback.

The original results were produced on Windows with TLC 2026.11.27
(`tla2tools.jar`) and Java 21. The
[source audit](source-audit.md) reran these bounded model cases with pinned
TLC 2.18 through the shared macOS broker; that is not native Windows API
validation. Abstracted: Windows
API failures other than access denied, nested jobs, multiple jobs, outcome
reporting, console events and broker handle duplication across logon
sessions. Run them with:

```bash
nix develop -c env JAVA_TOOL_OPTIONS=-Xmx256m \
  python3 docs/model/check.py WindowsSafety WindowsReopenKill \
  WindowsUncheckedKill WindowsLateAssign WindowsNoKillOnClose \
  WindowsBrokerOnlyHandle WindowsByName WindowsSkipJob WindowsDeniedExit \
  WindowsDyingFork WindowsJobRelease WindowsFallbackRelease \
  --logs /tmp/tuna-windows-process
```

## Linux process identity and termination

`LinuxProcess.tla` checks the Linux (Ubuntu 26.04 LTS x64) design proposed in
design section 3 for [#102](https://github.com/boumenot/tuna/issues/102).
It is a design model of the behavior #103 implements; the Ubuntu CI job's
containment tests check the kernel behavior it assumes on a hosted runner.
It follows one claimed job. The run starts either inside a delegated cgroup
subtree (`delegated`, chosen nondeterministically at `Init`) or outside one.
When delegated, the runner creates a job cgroup and starts the root inside
it; otherwise the job is uncontained. One child can fork; the runner can
die; the broker can crash (at most `MaxBrokerCrashes` times), restart,
reopen the cgroup, cancel, terminate and release. Unlike Windows, there is
no kill-on-close, and a pidfd does not pin a PID number: once the exited
root is reaped, the PID can be reused even while pidfds remain open.
`"dying"` means `SIGKILL` or `cgroup.kill` was delivered but the task has not
exited; a task with a pending fatal signal cannot fork, so `Fork` requires a
live root. The launch fence and outcome checks are abstracted as in
`WindowsProcess.tla`.

| Spec | Proposed design mechanism |
|---|---|
| `MakeCgroup`, `Spawn` | `mkdir` of a job leaf in the delegated subtree; `clone3` with `CLONE_INTO_CGROUP` (Go `SysProcAttr.UseCgroupFD`); the runner is not a member |
| `Fork` | descendants inherit the cgroup, including through double fork and `setsid` |
| `RemoveCgroup` | `rmdir` succeeds only for an empty cgroup |
| `OpenCgroup` | open the recorded path and compare its cgroup id (`name_to_handle_at`/inode) with the recorded id; no runner cooperation |
| `RunnerDies`, `BrokerCrash` | no effect on members: Linux has no kill-on-close |
| `TickPasses`, `ReportStarted` | the runner certifies the root identity (a later `CLOCK_BOOTTIME` tick than the start key while the unreaped root holds its PID) before reporting it, and reaps the root only after reporting |
| `PidReuse` | after the root is reaped its PID can be reused; a reuser within the root's start tick has the same 10 ms start key |
| `RunnerTerminate`, `BrokerTerminate` | `cgroup.kill` plus identity-bound `pidfd_send_signal` (open a pidfd, compare the start key, signal through that pidfd) |
| `Release` | root and tracked processes verified exited; with recorded containment the cgroup must also be unpopulated through an acquired fd, or no longer exist at the recorded path; uncontained jobs use identities only |

Invariants: `NoForeignKill` (no reused PID or squatter's cgroup is killed),
`NoRunnerKill` (the broker never kills a live runner),
`NoTrackedLiveUnreserved` (the existing release rule) and
`NoLiveContainedDescendant` (with recorded containment, no descendant is
left running and unkilled after release). Uncontained jobs keep the macOS
best-effort rule; `LinuxFallbackSurvivor` shows that accepted consequence.

| Case | Changed constant | Result |
|---|---|---|
| `LinuxSafety` | none | passes: 9,796 generated / 2,888 distinct states, depth 19 |
| `LinuxReopenKill` | `KillMode = "reopen"` | `NoForeignKill` (951 distinct, depth 9): verify via `/proc`, root exits and is reaped, PID reused, `kill(2)` by number |
| `LinuxUncheckedKill` | `KillMode = "nocheck"` | `NoForeignKill` (570, depth 8): signal a reused PID's pidfd without the start-key check |
| `LinuxSameTick` | `CertifyIdentity = FALSE` | `NoForeignKill` (502, depth 7): an uncertified root identity is reported, the root is reaped, its PID is reused in the same tick, the runner dies and the broker's bound pidfd signals the reuser |
| `LinuxLatePlace` | `AtomicPlace = FALSE` | `NoLiveContainedDescendant` (1,502, depth 9): a child forked before `cgroup.procs` placement is outside the empty cgroup |
| `LinuxRunnerInCgroup` | `RunnerInCgroup = TRUE` | `NoRunnerKill` (712, depth 8): cancellation's `cgroup.kill` kills the live runner |
| `LinuxUnverifiedPath` | `VerifyCgroupId = FALSE` | `NoForeignKill` (1,922, depth 11): a cgroup recreated at the freed path is killed after runner death |
| `LinuxSkipCgroup` | `ConsultCgroup = FALSE` | `NoLiveContainedDescendant` (632, depth 8): release on identities while the cgroup still holds a child |
| `LinuxFalseExit` | `FalseExit = TRUE` | `NoTrackedLiveUnreserved` (97, depth 5): `EPERM`, a hidden `/proc` entry or an unstable start key read as exit |
| `LinuxMemberEscape` | `MemberEscape = TRUE` | `NoLiveContainedDescendant` (1,439, depth 10): known limitation; a member moves itself out of the cgroup |
| `LinuxCgroupRelease` | none | witness `NeverCgroupRelease` reached (692, depth 8) |
| `LinuxFallbackRelease` | none | witness `NeverFallbackRelease` reached (182, depth 6) |
| `LinuxFallbackSurvivor` | none | witness `NeverFallbackSurvivor` reached (286, depth 7): an untracked uncontained child outlives release, as on macOS |

Coverage of `LinuxSafety` showed every action enabled except the
mutation-only `LatePlace`, `Escape`, `Squat`, `BrokerVerify` and
`BrokerKillByPid`. `LinuxSafety` also reaches a same-key reuse (`fKey =
"same"`) of a root whose identity was never recorded; nothing signals it.
`LinuxMemberEscape` is not a rejected design: delegation
gives the user write access to every `cgroup.procs` in the subtree, and the
kernel cannot forbid a same-user member from moving itself out. The design
accepts it as a limitation, like work handed to another service manager.

These results were produced on Windows with TLC 2026.11.27 (`tla2tools.jar`)
and Java 21 by running `check.py` directly; small TLC checks are focused
tests. Hosted CI reruns them through `dart tool/dev.dart test tuna`.
Abstracted: start-key derivation and the per-boot anchor (modelled only as
`FalseExit`; tick boundaries only as `TickPasses` and `aged`), PID and
cgroup namespaces, certification of the runner's own and discovered
descendants' identities (the same rule as the root's), nested or multiple
cgroups, `cgroup.freeze`, subreaper reparenting and discovery completeness,
systemd scope lifecycle beyond `rmdir`, outcome reporting and signal
forwarding. Run them with:

```bash
nix develop -c env JAVA_TOOL_OPTIONS=-Xmx256m \
  python3 docs/model/check.py LinuxSafety LinuxReopenKill \
  LinuxUncheckedKill LinuxSameTick LinuxLatePlace LinuxRunnerInCgroup \
  LinuxUnverifiedPath LinuxSkipCgroup LinuxFalseExit LinuxMemberEscape \
  LinuxCgroupRelease LinuxFallbackRelease LinuxFallbackSurvivor \
  --logs /tmp/tuna-linux-process
```

## Process boot identity

`ProcessBoot.tla` models the #5 design against source revision `5d1af12`:
one durable PID/start identity, either recorded on the original boot or
unknown after migration, and at most one reboot. `Open`, `Verify` and
`Signal` represent the separate handle acquisition, identity observation
and bound signaling steps in `procid.Signal` and `OpenIdentity`.
`OriginalExit`, `Reuse`, `Reboot` and `BrokerCrash` are environment actions;
`Probe`, `ProbeDenied` and `Release` abstract process observation and the
existing reservation-release checks. The model assumes certified start keys
cannot repeat within one boot, while a later boot may repeat them. It does
not model the accepted macOS numeric-PID signal race, full process trees,
containment, kernel implementation, clock changes, multiple jobs or
unbounded reboots. It asserts no liveness or fairness: an unknown or
unobservable identity can keep capacity held.

The implementation requires boot equality for signaling and is more
conservative than the model when a live PID has the recorded start key:
unknown or different boot is inconclusive, not independent exit evidence.
Linux cgroup boot fencing and native boot-ID assumptions, including the
Windows counter's reset/wrap and hibernation limitations, are outside this
model; see [the design](../design.md).

The safety invariants prohibit a foreign signal, treating a live original as
exited or released, and signaling an unknown-boot identity. SANY and TLC
2.19 (the pinned 1.7.4 package), one worker and a 256 MiB heap, gave:

| Case | Result |
|---|---|
| `ProcessBootSafety` | 932 generated / 304 distinct states, depth 15; passes |
| `ProcessBootUnknown` | `NoForeignSignal` violation: assuming an unknown boot is current can signal a same-key replacement after reboot |
| `ProcessBootDenied` | `NoFalseExit` violation: interpreting a denied observation as exit |
| `ProcessBootRebootWitness` | reaches a same-key replacement after reboot |
| `ProcessBootStaleWitness` | reaches a signal attempt through an old handle after the PID was reused |

Coverage enabled every action; the bounded mutation and reachability cases
run in the Tuna test target. Run them with:

```bash
nix develop -c env JAVA_TOOL_OPTIONS=-Xmx256m python3 docs/model/check.py \
  ProcessBootSafety ProcessBootUnknown ProcessBootDenied \
  ProcessBootRebootWitness ProcessBootStaleWitness --timeout 30 \
  --logs /tmp/tuna-process-boot
```

These are checks of a finite abstraction, not proof of OS behavior or the
implementation; focused process and migration tests cover the code paths.

## Release publication

`ReleasePublication.tla` checks how `release stage`
(`stageRelease` in `tool/lib/release.dart`) turns one tag's assets into a
reviewable GitHub draft ([#65](https://github.com/boumenot/tuna/issues/65)).
Up to three runs for one tag (first run, reruns, new runs) follow each other,
because the workflow's concurrency group serializes them; each may build
different bytes, crash after any API call, and see any asset upload arrive
corrupted. Meanwhile the user may publish or delete any draft at any time.
Release IDs are never reused, and `Delete` is unconditional, as GitHub's
`DELETE` is.

| Spec | `stageRelease` step |
|---|---|
| `Start` | a workflow run of the tag with its build output |
| `List` | `api.list()` for the tag: any published release fails the run (`RefusePublished`); a reviewable draft (titled `v<V>`) ends it, successfully only when its digests equal the local assets (`ReplaceOnlyStaging` forbids replacing it); otherwise a staging draft is deleted |
| `Delete` | `api.delete` of a staging-titled draft, then `List` again |
| `Create`, `Upload` | `api.createDraft` with the staging title, then `api.upload` per asset |
| `Verify` | `api.get` and compare each asset's GitHub `sha256:` digest with the local bytes (`VerifyBeforeFinalize`); a missing digest fails |
| `Finalize` | `api.rename` to `v<V>` while still a draft |
| `Crash` | the modeled run stops before `Finalize`; its draft keeps the staging title |
| `UserPublish`, `UserDeleteDraft` | the maintainer, who publishes only a draft titled `v<V>` (`UserPublishesOnlyFinal`) |

The implementation refuses drafts with unrecognized titles and duplicate
reviewable drafts, re-reads a staging draft before deleting it, and checks
that the tag still names the built commit before creating and before
finalizing. Unlike the model's atomic `Finalize`, it also rechecks the draft
and tag after retitling. A detected failure attempts to mark a still-owned
draft incomplete, but a crash, API error or concurrent edit may leave the
final title in place. Maintainers must confirm that the latest tag-push
workflow and its staging job succeeded for the tag's commit, and not edit
or publish while staging runs; a title alone is not proof of success.

Invariants: `NoPartialPublication` (a published release holds every asset,
all from one build), `NoOverwrite` (a published release is never deleted and
its assets never change), `SinglePublication` (at most one published release
per tag) and `SuccessMeansComplete` (a run reports success only for a
reviewable draft holding exactly its assets).

| Case | Changed constant | Result |
|---|---|---|
| `ReleasePublicationSafe` | none | passes: 443,633 generated / 278,005 distinct states, depth 28; every action enabled |
| `ReleasePublicationNoVerify` | `VerifyBeforeFinalize = FALSE` | `NoPartialPublication` (752 distinct): a corrupted upload is retitled and published |
| `ReleasePublicationReplaceFinal` | `ReplaceOnlyStaging = FALSE` | `NoOverwrite` (6,954): a rerun lists a reviewable draft, the user publishes it, and the unconditional delete removes the published release |
| `ReleasePublicationNoPublishedCheck` | `RefusePublished = FALSE` | `SinglePublication` (107,766): a rerun stages and the user publishes a second release |
| `ReleasePublicationStagingPublished` | `UserPublishesOnlyFinal = FALSE` | `NoPartialPublication` (21): publishing an incomplete staging draft; this is the user assumption the staging title enforces |
| `ReleasePublicationPublishedReached` | none | witness `NeverPublished` reached (1,300) |
| `ReleasePublicationReplacedReached` | none | witness `NeverReplaced` reached (416) |

These historical results used Nix `tlaplus18` (TLC 2.18), run directly
(about five seconds). `tool/test/release_test.dart` turns each branch into a
deterministic test against `stageRelease` with a fake API. Residual risk: GitHub offers no conditional delete or update, so a concurrent
edit or publication can race a re-read and mutation; for example, a staging
draft retitled and published between the re-read and `DELETE` would be
deleted. `ReleasePublicationStagingPublished` shows that publication still
depends on the maintainer not publishing a draft titled as incomplete.
Post-finalization checks and failures, concurrent asset edits, prerelease and
tag changes, the GitHub REST client itself, pagination, upload retries and
the attestation step are not modeled. Run with:

```bash
cd docs/model && nix develop ../.. -c env JAVA_TOOL_OPTIONS=-Xmx256m \
  python3 check.py ReleasePublicationSafe ReleasePublicationNoVerify \
  ReleasePublicationReplaceFinal ReleasePublicationNoPublishedCheck \
  ReleasePublicationStagingPublished ReleasePublicationPublishedReached \
  ReleasePublicationReplacedReached --logs ../../build/tuna-model
```

`MaintenanceUpgrade.tla` checks pause-and-swap broker upgrades (#89). A
durable `maintenance` queue mode blocks normal, no-wait and forced admission
and ordinary resume; the installer reads quiescence (maintenance with no
running reservation) from broker status, stops the broker, swaps the
executables and starts the new broker, which migrates storage. A graceful
stop announces shutdown to some connected runners; queued runners that saw a
maintenance or shutdown announcement keep the long reconnect window, others
only the short one. Activation can fail before or after the migration
commits; the rollback guard compares the executables' schema versions and
keeps the new executable stopped when they differ. `BeginMaintenance` may arm
a drain deadline, but only when it enters maintenance; `DrainExpire` is the
broker restoring the previous mode when an armed deadline passes while a
reservation is still held, and `Disarm` drops the deadline once the broker is
quiescent. `ExpiryGuard` is the same-transaction quiescence check that keeps a
restore from happening after the installer may have seen quiescence.

| Configuration | Mutation | Result |
|---|---|---|
| `MaintenanceUpgradeSafe` | none | passes: 12,483 generated / 3,904 distinct states, depth 17 |
| `MaintenanceUpgradeSameSchema` | `SchemaChange = FALSE` | passes: 19,977 / 5,388, depth 18; rollback restores the previous executable |
| `MaintenanceUpgradeForceStart` | `ForceInMaintenance = TRUE` | `QuiescentSwap` (125 distinct): a forced start after the quiescence check runs while the broker is replaced |
| `MaintenanceUpgradeRollbackRestart` | `RollbackGuard = FALSE` | `NoOldOnNewSchema` (414): activation migrates, fails, and the restored old broker opens the new schema |
| `MaintenanceUpgradeSwapReached` | none | witness `NeverWaitingRunnerResumes` reached (419): an announced runner reconnects to the new broker |
| `MaintenanceUpgradeExpiryNoGuard` | `ExpiryGuard = FALSE` | `QuiescentSwap` (376): the installer sees quiescence, the drain deadline then restores admission, and a job starts before the broker stops |
| `MaintenanceUpgradeExpiryReached` | none | witness `NeverReadmittedAfterExpiry` reached (132): an expired drain restores the previous mode and a queued job is admitted |

Timing is abstract: the long window is assumed to outlast the swap, and the
operator is assumed not to end maintenance between the installer's
quiescence check and activation (the installer re-probes before stopping).
`Stop` is atomic: `broker = "down"` means the old broker process has exited.
On macOS the installer establishes this only after the broker stops
answering, no `tuna service` process remains and launchd has unloaded the
job, never from the closed port alone; it also waits for that before any
bootstrap, including the rollback restart (#188, covered by
`tool/test/dev_test.dart`). The Windows and Linux installers wait for the
broker process to exit.
Backup creation, protocol negotiation and the first drain-only upgrade off
v6 are covered by tests, not the model. Run with:

```bash
cd docs/model && nix develop ../.. -c python3 check.py MaintenanceUpgradeSafe \
  MaintenanceUpgradeSameSchema MaintenanceUpgradeForceStart \
  MaintenanceUpgradeRollbackRestart MaintenanceUpgradeSwapReached \
  MaintenanceUpgradeExpiryNoGuard MaintenanceUpgradeExpiryReached \
  --logs ../../build/tuna-model
```

## Invariants and profiles

The positive profiles check relevant subsets of:

- `QueueConsistent`, `ReservationsConsistent`, `DurableBeforeDelivery`:
  no duplicate queue entries, held-state consistency and durable grants.
- `NoDuplicateLaunch`, `ClaimBeforeSpawn`, `ClaimBoundToRunner`,
  `NoClaimWhenNotReady`: one spawn per grant, after the correct durable
  claim, with no new claim transaction while recovering or storage has failed.
- `NoLiveRootUnreserved`, `NoKnownChildUnreserved`,
  `NoPrematureRelease`, `NoFutureProof`, `NoFalseNoLaunch`:
  root/known-child and launch-fence conditions. `NoLiveUnreserved` is
  intentionally **not** a general invariant under best-effort tracking.
- `NoConflictingReportsAccepted`, `StartedBeforeFinishing`,
  `UnknownOutcomeHeld`: persisted report consistency and uncertainty.
- `NormalCapacity`, `NormalFIFO`, `NoReservationWhenNotReady`:
  normal scheduling guards, accounting for forced reservations, and no new
  reservation while recovering or storage has failed. `NormalFIFO` (name
  kept for continuity) checks that each normal admission was either the
  connected head or a bounded backfill within `BackfillLimit`. It records the
  scheduler's own predicate, not an independent scheduling specification;
  the case-specific invariants provide narrower independent checks.
- `GraceResetWhenConnected`, `ExpiredJobNotRevived`: reconnect/expiry ordering.

`ClaimSpec` omits child creation, lifecycle report receivers, pause, force,
reorder and live-work reconciliation. `TimeoutSpec` adds an abstract timeout
probe to this claim subset; `StorageSpec` adds failed-storage and
restore/recovery transitions. `FinishSpec` focuses on
start/finish delivery and conflicts without crashes, cancellation, seal or
release. `RecoveryReportSpec` combines report ordering, cancellation, seal,
release and one broker crash but omits runner crashes, children and force.
`ObservationSpec` covers discovery versus release for one child but omits
crashes and controls. `RunnerDeathSpec` adds roots, children, start reports
and broker force-stop to the claim subset with one runner crash, but omits
finish reports and broker crashes. `RecoverySchedulingSpec` covers broker
crash/restart, readiness, claims and admission of two jobs, but omits
release, cancellation and runner crashes. The smaller
`RecoveryAdmissionSpec` reserves one unit job, queues another, crashes,
recovers, and permits the second reservation only after the crash; it omits
claims, releases and reconciliation. `BackfillScenarioSpec` fixes the roles
of one occupied slot, a blocked heavy head, an earlier fitting follower and
a later fitting follower; it omits reconnect, grace expiry, reorder, force
and crashes.
The `NoWait*Spec` profiles isolate a no-wait decision and selected scheduler
transitions: an occupied slot and capacity-blocked head with or without an
earlier fitting follower, an eligible head, a disconnected head, pause and
resume, registration, or a reservation followed by the ordinary claim and
spawn sequence. `NoWaitStrictSafety` uses the backfill scenario with limit
zero. They do not model crashes, release, actual stream delivery, or the
full interaction of independent controls. `GraceSpec` omits
admission; `SchedulingSpec` and `StorageSchedulingSpec` omit launch and
release, and the latter does not reconcile held work. Their combined results
are not a compositional proof. The full `Spec` includes the modeled crash,
release and control interactions, but not actual stream delivery or the
other limitations below.

## Outcomes and actionable gaps

The following checks used TLC 2.18, one worker and `-Xmx256m` on macOS on
2026-11-25. Each completed in under a second of reported TLC time.

| Current focused case | Bounds and scope | Generated / distinct states | Result |
|---|---|---:|---|
| `BackfillScenarioSafety` | 4 jobs, capacity 2, limit 1; disconnected follower may be skipped, connected fitting follower may not | 24 / 9 | complete |
| `RecoveryAdmissionSafety` | 2 unit jobs, capacity 2, one crash; held pre-crash reservation and later normal admission | 17 / 10 | complete |
| `NoWaitBackfillSafety` | 4 jobs, capacity 2, limit 1; no-wait backfill and head bypass count | 11 / 5 | complete |
| `NoWaitOrderSafety` | 4 jobs, capacity 2; earlier eligible follower wins and busy key is not reused | 17 / 7 | complete |
| `NoWaitHeadSafety` | 2 unit jobs, capacity 2; earlier eligible head wins and busy key is not reused | 9 / 4 | complete |
| `NoWaitDisconnectedSafety` | 4 jobs, capacity 2; disconnected effective head blocks no-wait | 11 / 6 | complete |
| `NoWaitStrictSafety` | 4 jobs, capacity 2, limit 0; blocked head cannot be backfilled | 11 / 5 | complete |
| `NoWaitPausedSafety` | 1 job; a busy key stays rejected after resume | 4 / 4 | complete |
| `NoWaitRegistrationSafety` | 1 job; candidate must be observed connected at decision | 5 / 4 | complete |
| `NoWaitLaunchSafety` | 1 job; no-wait reservation, grant, claim and spawn | 25 / 8 | complete |

| Current witness | Deliberately violated invariant | Meaning |
|---|---|---|
| `BackfillDisconnected` | `NeverBackfillPastDisconnected` | After a fitting earlier follower disconnects, a later connected fitting follower is backfilled and the head's count increments. |
| `RecoveryAdmission` | `NeverAdmissionBesideUncertain` | After a crash and readiness, a second job is normally admitted while the first pre-crash reservation remains unreconciled and held; both weights count toward capacity. |
| `NoWaitBackfill` | `NeverNoWaitBackfill` | A fitting registered candidate is reserved past a capacity-blocked head, incrementing its bypass count. |
| `NoWaitOrder` | `NeverNoWaitCandidateBusy` | An earlier eligible fitting follower makes the no-wait candidate busy; the follower can subsequently be reserved. |
| `NoWaitLaunch` | `NeverNoWaitLaunched` | A no-wait reservation can lead to one spawn through the existing durable claim. |

The positive recovery scenario checks `PreexistingUncertainHeld`,
`NormalCapacity`, `NeverForcedOverload` and `NoReservationWhenNotReady`
throughout its bounded search. Its witness starts with one pre-crash
reservation and forbids the second reservation until after the crash; the
last state has both unit reservations held at capacity two. The backfill
scenario checks `NoSkippedConnectedFollower` and the same relevant capacity
and readiness invariants. These constrained scenarios exclude many other
interleavings.

The no-wait cases check `NoWaitResultConsistency`, queue/reservation
consistency and relevant capacity and readiness invariants. They also check
the case-specific head, follower, pause, registration and one-shot claim
rules; the witnesses show backfill, refusal and launch. Busy-key
exclusivity under competing SQLite transactions is separately exercised by
the schema tests. None of these checks proves response delivery or physical
stream liveness.

### Historical checks

The following runs used TLC 2.18, one worker and `-Xmx512m` on macOS on
2026-11-25, against the earlier revision adding bounded backfill, scoped
recovery and runner-death cleanup. They have not been rerun against the
current backfill logic. Positive searches finished with no queued states;
witness counts stop at the first deliberately violated invariant.

| Focused case | Bounds and scope | Generated / distinct states | Result |
|---|---|---:|---|
| `Scheduling` | 3 jobs, weights 2/1/1, capacity 2, backfill limit 1; queue/controls only | 10,287 / 1,628 | complete |
| `StorageSchedulingSafety` | 3 jobs, backfill limit 1; force, normal scheduling and storage failure/restore | 16,799 / 4,884 | complete |
| `GraceSafety` | 1 job; 1 broker crash, 2 disconnects, 30 grace ticks | 949 / 488 | complete |
| `ClaimSafety` | 1 job; 1 runner crash; claim/fence/cancel actions | 326,701 / 40,556 | complete |
| `TimeoutSafety` | 1 job; 1 runner crash; timeout, claim and sealing actions | 773,669 / 84,116 | complete |
| `RecoveryClaimSafety` | 1 job; 1 broker and 1 runner crash; claim/fence actions | 1,449,063 / 176,153 | complete |
| `StorageRecoverySafety` | 1 job; 1 broker and 1 runner crash; storage failure/restore and claim/fence actions | 3,209,665 / 393,163 | complete |
| `CompletionSafety` | 1 job; reordered/lost/conflicting start and finish | 7,589 / 778 | complete |
| `RecoveryReportSafety` | 1 job; 1 broker crash; report ordering, cancellation, seal and release | 13,846,466 / 994,324 | complete |
| `RecoverySchedulingSafety` | Historical configuration: 2 unit jobs, capacity 1; 1 broker crash; readiness beside an unreconciled reservation | 1,533 / 362 | complete at old bound |
| `RunnerDeathCleanup` | 1 job; 1 runner crash; child, start report and broker force-stop after verified death | 2,141,613 / 234,684 | complete |
| `KnownChildRace` | 1 job; discovery between scan and release | 523 / 93 | complete |

| Witness | Violated diagnostic invariant | Meaning |
|---|---|---|
| `VolatileFence` | `NoDuplicateLaunch` | Losing grant consumption on runner restart permits a second spawn. |
| `UnfencedAbsence` | `NoLiveUnreserved` | A scan before a delayed spawn cannot justify release. |
| `IncompleteTracking` | `NoLiveUnreserved` | A fenced, exited root can leave an untracked child after release: accepted oversubscription risk. |
| `RecoveryBlocked` | `RecoveryAcceptsPendingIdentity` | Refusing every recovery report can prevent persistence of a needed root identity. |
| `RecoverySpawn` | `NeverSpawnWhileRecovering` | A delayed pre-crash claim reply can start its original runner during recovery. |
| `StorageFailureSpawn` | `NeverSpawnWhileStorageFailed` | A previously delivered claim can start its original runner after storage becomes untrusted. |
| `ForcedOverload` | `NeverForcedOverload` | Force intentionally permits occupied weight above capacity. |
| `HeadBlocked` | `NeverHeadBlocked` | A capacity-blocked head can still block a smaller fitting follower once its bypass limit is used (or with limit 0, strict FIFO). |
| `Backfill` | `NeverBackfill` | With limit 1, a later fitting job can be admitted past a capacity-blocked head. |
| `ReadyWithUncertain` | `NeverReadyWithUnreconciled` | After a broker crash, the broker can become ready while a held reservation is still unreconciled (and counted). |
| `CrashBeforeLaunch` | `NeverCrashBeforeLaunchUnknown` | A committed claim followed by runner death before spawn can remain held with unknown outcome. |
| `PreventedClaim` | `NeverReleasePreventedClaim` | Atomic prevention of an unclaimed grant can lead to release. |
| `SealNoSpawn` | `NeverReleaseSealedNoSpawn` | A claimed grant can be released after a seal confirms no spawn. |
| `FinishFirst` | `NeverFinishBeforeStart` | A finish can atomically establish a missing start. |
| `RecoveryReports` | `NeverRecoveryReport` | An existing-job report can be persisted during recovery. |
| `ForcePaused` | `NeverForcedWhilePaused` | A forced reservation can be made while normal admission is paused. |
| `GraceReset` | `NeverGraceReset` | A reconnect after a partial grace period resets it. |

The model initially admitted `ObserveAbsent -> TrackChild -> Release`,
leaving a known live child unreserved. It now invalidates the observation on
discovery; `KnownChildRace` checks that bounded race. The implementation must
similarly synchronize child discovery and release, or recheck all newly known
processes before committing. This does not eliminate the accepted risk of a
child never discovered before release.

The two spawn witnesses retain the counterexamples to a rejected
absolute no-start rule. They are expected under the approved in-flight-claim
exception, not violations of the current policy. Preventing them would need
a different launch/recovery synchronization protocol; blocking new RPCs
alone is insufficient.

Retries are not modeled: a retry is a fresh submission, so the model's
finite job set would represent it as another job. The bypass count's
interaction with crashes is not checked beyond its durable storage in `db`.

The current `RecoverySchedulingSafety` configuration increases capacity to
two and adds capacity invariants. The earlier `Safety` and `Recovery` results
belonged to a prior model revision, and the old `Stress` run was incomplete.
See the [source audit](source-audit.md) for the later bounded runs and
remaining uncompleted profiles, and the [long model runs](long-runs.md) for
1–27 hour partial searches of those profiles. The tiny focused passes above
are not substitutes for the wider checks.

Previously, `RecoveryReportSafety` and an earlier, larger
`RunnerDeathCleanup` variant ran for over a minute without the required
shared gate. They are not compliant gated validation and must not be repeated
unlocked.

## Limitations

The model assumes one correctly enforced OS-backed broker lock, durable
transactions, cooperative truthful clients, unique IDs, fixed capacity and
weights, accurate verification of modeled known processes, and at most one
root and one child per job. It does not check the OS lock, actual process
containment or enumeration, PID reuse/boot precision, UUID collisions,
first-report validation, detached grandchildren, database corruption,
disk-full behavior, clock precision, actual gRPC transport/event resume or
power-loss guarantees. An unauthenticated local client can impersonate an
identity; UUIDs are not credentials.

TLC uses fingerprints, so a completed bounded search is not a mathematical
proof for arbitrary job counts. There are no fairness or eventual-completion
claims. Packets may be lost forever, jobs may run forever, and an unknown
root can hold capacity indefinitely. Deadlock checking is disabled because
terminal and fail-closed states are intentional; this does not establish
deadlock freedom. Verify real platform mechanisms and the implementation
separately before relying on these properties.

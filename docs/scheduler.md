# Scheduler

`apps/tuna/scheduler` builds on the [transactional storage](storage.md)
to commit admissions, force-starts, queue controls, launch/recovery
transitions, cancellation deadlines and positive descendant discovery. The
broker exposes the control and runner RPCs and performs broker-side
termination after takeover; the scheduler does not predict load from history. Policy rules are those of
[design section 2](design.md#2-queue-and-admission-policy) and the registration
and grace rules of [section 4](design.md#4-runner-and-service-lifecycle).

## Policy

`Decide(State) Decision` is a pure function of capacity, the backfill limit
K, readiness, pause, occupied weight, the durable queue order and a lazy
sharing check:

- Queue order is `(priority, queue_seq)`, ascending. Priority is a signed
  32-bit queue-admission value, default 1337; it does not change OS priority
  or preempt a reservation. Sequence preserves FIFO within a priority level.
  There is no aging, so higher numbers can starve under sustained lower
  priorities. Priority change, reorder and force-start are manual remedies.
- A job's **effective weight** is `min(weight, capacity)` for the current
  broker run: a weight above capacity takes every slot. The requested weight
  is kept on the job; the reservation (`Grant.weight`) records the effective
  weight it was admitted with. A restart that lowers capacity re-evaluates
  queued jobs but never changes or releases an existing reservation.
- A `WEIGHT_MODE_AUTO` submission's weight is resolved from its match key's
  usable runs inside the transaction that accepts it, before the no-wait
  decision, and stored with the job and its decision; a duplicate returns
  the stored weight and a busy refusal stores no estimate. See
  [automatic job weights](technical-decisions.md#automatic-job-weights).
- The **head** is the first queued job. Admission and backfill compare
  effective weights with free capacity.
- Head reasons, in order: not ready (`RECOVERING`), paused (`PAUSED`),
  head runner not registered (`RUNNER_DISCONNECTED`, no backfill), head
  fits but sharing fails (`RESOURCE_CHECK`, no backfill), head does not fit
  (`INSUFFICIENT_SLOTS`).
- The derived **queue state** is the first match of: storage failed
  (`ERROR`), not ready (`RECOVERING`), mode paused (`PAUSED`), queued work
  but nothing admissible now, even by backfill (`BLOCKED`), capacity held or
  a job admissible (`RUNNING`), else `IDLE`. It is projected with every
  status and queue event; the durable `QueueMode` is only changed by pause
  and resume.
- Free capacity is `max(0, capacity - occupied)`; occupied includes forced
  and unreconciled reservations and may exceed capacity.
- Only a capacity-blocked, registered head is bypassed, at most K times
  (default 1; 0 disables backfill). The earliest registered follower whose
  effective weight fits is chosen; unregistered followers are skipped and keep
  their place. If that follower fails sharing, no later follower is tried.
  The head's durable bypass count increments in the reserving transaction;
  reorder never transfers or resets it.
- Sharing checks, in order and with these defaults: settle 60 s since the
  previous admission, then a live sample (unavailable means wait to run
  alone), then at least 25% free memory and at most 100% CPU load by default.
  CPU load is the one-minute load average as a percentage of the logical
  processor count. A job that would run alone (occupied 0) is exempt.

`DefaultCapacity` is `min(processors/3, memoryGiB/4)` clamped to
2..8. `DarwinSampler` reads `sysctl -n hw.memsize vm.loadavg
kern.memorystatus_level`; `LinuxSampler` reads `MemTotal` and
`MemAvailable` from `/proc/meminfo` and the load averages from
`/proc/loadavg`, with CPU load as the 1-minute load relative to the
processor count, as on macOS. Windows samples CPU load in the background
about every five seconds, including while idle. It estimates runnable work
as busy CPU fraction times the system-wide logical processor count plus the
system processor queue length (zero if unavailable). It seeds the 1m, 5m,
and 15m averages from the first valid reading and updates them using
elapsed-time exponential smoothing. The CPU load fields are unavailable
while the CPU counter warms up or fails. Windows still reads live available
physical memory when making an admission decision. Platforms without a
sampler wait to run alone.

## Serialization and durability

One `Scheduler` per broker run is the serialized authority: every operation
holds its mutex across a single `Store.Write`, and each admission decision
is made inside the transaction that commits it. Normal admission repeats one
transaction per reservation until the policy admits nothing. The returned
events are committed; an operation can return events with an error when an
earlier transaction committed and a later one failed.

The admission sample is read at most once per decision, inside the write
transaction and only when needed (sharing or the recorded free memory at
admission). It is a bounded read-only probe (5 s timeout), not an external
effect. Writes and samples ignore caller cancellation: a cancelled write would
roll back the decision, and a closing runner
stream must not become a resource refusal for other jobs. Event projection
never samples: head reasons and status readings use
the last sample and the settle clock. The Windows background sampler also
refreshes that cache when there is no admission probe; it emits a status
event when load becomes available or unavailable, not on every idle sample.

## Controls

- **Set capacity** changes only this broker run and publishes both status
  and queue changes. The scheduler serializes resize with reservation
  decisions; an increase runs normal admission immediately, while a
  decrease leaves existing grants unchanged. Above or at the new limit,
  normal and no-wait admissions hold until a reservation releases enough
  weight. Pause, maintenance, recovery and explicit force-start rules are
  unchanged.
- **Set load limit** changes the CPU sharing threshold for this run, emits
  status and queue events, and rechecks admission immediately when the
  threshold increases. It does not change the memory floor, settle delay,
  active reservations or queue mode. `BrokerStatus.load_limit_percent`
  reports the threshold; it is absent on older brokers.
- **Pause/resume** set the durable `QueueMode` (survives restarts and
  recovery), are idempotent, emit status and queue events, and resume runs
  admission.
  Running and reserved work is unaffected.
- **Reorder** (`MoveBefore`, `MoveToFront`, `MoveBefore(id, "")` for the
  back) applies only to queued jobs and then runs admission. It clamps the
  moved job's priority to the closest neighbour when its old value would
  contradict the requested position; it renumbers queue sequences in that
  order without resetting bypass counts.
- **Set priority** changes a queued job's priority while keeping its queue
  sequence and bypass count; the same value is a no-op. It then runs
  admission and cannot affect a reserved or running job.
- **Force-start** requires readiness and a queued job whose submitting
  incarnation's stream is registered. It bypasses pause, capacity and
  sharing; it counts its effective weight, is not a backfill bypass, and
  resets the settle clock.

## Registration and grace

`Submit` commits an unregistered queue entry; grace starts at its commit and
a retransmitted submission does not reset it. `Watch` by the submitting
incarnation registers (or reconnects) a queued job, resets grace and
supersedes any older stream; other incarnations get `CLAIM_MISMATCH`. Only
the latest registration is current: a superseded stream's `Disconnect` is
ignored. A finished job returns its snapshot without registration, so an
expired job is never revived. Disconnect never releases a reservation.

Grace is measured with an in-process monotonic clock and checkpointed on
each `Tick` and at `Stop`. `Start` records a new service run: queued entries
connected at shutdown become disconnected with a fresh grace period, and
unregistered entries resume from their checkpoint, so broker downtime is
never charged. Grace counts from `Start` because existing jobs may reconnect
while the broker is recovering. Expiry rechecks durable connection state in
the same transaction, so a reconnect that commits first prevents removal
(`REMOVED_DISCONNECTED`). `Disconnect` ignores its (usually cancelled)
stream context; if its commit still fails, the next `Tick` disconnects any
durably connected queued job without a live stream.

The broker owns the `Tick` cadence (`NextGraceDeadline` gives the earliest
expiry) and must call `Schedule` after releasing a reservation. The settle
clock starts at `Start`, because the previous run's last admission time is
unknown.

## No-wait

`TrySubmitAndWatch` must receive the stream's context. In one transaction it
checks existing records first (an equivalent duplicate returns the existing
job to its own incarnation, a rejected key stays busy for any payload, a
deleted key or mode change is an error), then rejects a fresh weight above
capacity, then evaluates the candidate as a registered job inserted after
the existing jobs of equal priority. It reserves the candidate only when it is
the next normal choice, including as the bounded backfill follower; otherwise it commits a
key-only rejection and returns `ErrAdmissionBusy`. A stream found closed
once the decision is made aborts the transaction without any record. Recovery, validation and storage or
commit failures are errors, never busy. `ContractError` maps scheduler and
storage errors to the contract's structured error reasons.

## Launch lifecycle

`Claim`, `Seal`, `ReportStarted`, `ReportFinished`, `ReportLaunchFailed`,
`AcknowledgeCancel` and `ReportCancelFailed` wrap the storage transitions
under the scheduler mutex. Each is bound to the grant and the exact runner
incarnation (UUID plus observed PID, start time and boot identity); a replacement runner
gets `CLAIM_MISMATCH`. A claim is one-shot: a retransmission by the same
incarnation is acknowledged without a second allowance, a fenced or
cancelled grant gets `GRANT_FENCED`, and claims are refused until
`MarkReady`. Duplicate reports are idempotent.

Grants advertise the configurable launch-investigation timeout (default
30 seconds). Its monotonic clock starts at reservation commit; delivery,
claim and reconnect do not reset it. If the deadline expires without a root,
no-launch proof or definite outcome, the job is marked `UNKNOWN` and remains
held. On broker restart, unresolved clocks start a full new interval when
`MarkReady` commits; downtime is not charged. A timeout neither fences a
grant nor proves release.

Every transition checks, in the same transaction, whether the fenced
reservation can be released: every tracked command process must be verified
exited by the platform `ProcessProbe`, with a matching outcome or no-spawn
proof. A claimed launch without a root or
no-launch proof stays held, even when its runner is verified dead. A missing
probe, a probe error or a live process keeps the reservation held. A known
root also needs a successful descendant scan in the current broker run.
The confirmed-no-launch path does not need a scan.

The service scans every second, separately from historical resource sampling.
It anchors traversal at matching, stable root and previously tracked
descendant PID/start/boot identities, including reparented known descendants, and
persists newly observed stable descendants. A child that started before its
parent is skipped: it names a reused PID of an exited parent (Windows keeps
orphans' stale parent PIDs). Metrics-only gaps do not make an
identity unstable. A source failure, global identity-verification failure,
or an invalid, duplicate or unstable reachable identity prevents release for
the affected jobs and is logged. Stable siblings are still persisted. A later
successful scan permits another release check; omissions never establish exit.
Each scan marks its existing root identities in flight under the scheduler
mutex, samples outside that mutex, and commits positive observations before
opening the barrier. A root reported after the scan starts needs a later scan.
Clean shutdown waits for a scan to finish; a crash can lose observations not
yet committed. A short-lived or reparented descendant never observed by the
broker can still be missed, as allowed by the best-effort design.

`Reconcile`, run every second by the service, independently probes the
assigned runner for death and retries inconclusive release checks. It does
not use a disconnect or an empty observation as exit evidence. Observation
errors are logged with the job, process role and identity, without replacing
a native outcome; repeated identical errors are logged again only after
the probe recovers or its error changes. A release runs admission.

`Cancel` finishes a queued job at once, fences and releases a reserved,
unclaimed grant, and records the request for a claimed job. The runner
can process cancellation while a claim response is pending: it prevents
local spawn, discards late claim replies, acknowledges receipt and seals with
no-spawn proof. For a running command it force-stops its owned root before
asynchronously reporting acknowledgment or failure. After root exit, a
delayed finish report does not block cancellation; a cancellation included
in a lifecycle report's reply is also handled, including while pending reports
are drained. A finished event received before the finish reply is retained
for retry eligibility. Separate monotonic
acknowledgment and completion clocks default to 5 and 30 seconds;
acknowledgment alone is not completion. An explicit
failure, either expired deadline or verified runner death records a sticky
takeover reason after cleanup is rechecked. For runner death, cleanup is
needed only for an unresolved launch or a tracked non-runner process the OS
probe has not verified exited (a probe error counts as live). A cancellation
takeover is still recorded with nothing left to stop: its unknown outcome is
what releases a job whose runner stays alive but silent. A reservation held only by
the descendant-scan barrier, for example after a runner reports a finished
root and exits before the next discovery pass, is released by that pass
without a takeover; a pass that tracks a live descendant makes cleanup
needed and takes over in the same tick. Restart reconstructs a full
interval for the current phase after readiness; recovery and storage
failure do not start a takeover. Late valid reports can still enrich the
outcome without replacing the reason.

**Termination.** On macOS and uncontained Linux, the runner freezes its
unreaped root through the child/reap fence, enumerates descendants for up to
10 rounds, stops them, then kills the stopped descendants and the root.
Linux uses a cgroup kill for contained jobs; Windows uses its retained job
object and root process handles. Failures are reported with
`ReportCancelFailed`.

`Scheduler.Terminate`, run after `Reconcile`, handles unreleased jobs with
a recorded takeover and never targets the runner. On macOS and uncontained
Linux it first freezes tracked non-runner processes, waits for a discovery
scan after the freeze (or `MaxFreezeRounds` passes), then kills remaining
targets. A contained Linux job is killed through its cgroup as well as by
identity for tracked escapees. Windows terminates its retained job object
and tracked processes through verified handles. A cgroup reference is
usable only on the runner's recorded boot: an unknown or unreadable boot
fails closed; a different known boot cannot contain the old job.
Termination never releases a reservation; Reconcile still requires
verified exit and the existing discovery and containment checks.

Linux opens a pidfd before checking the process fingerprint and sends the
signal through that same pidfd. If pidfd support or access is unavailable,
the operation fails closed; there is no numeric-PID fallback. Windows opens
a process handle, verifies creation time and user, and terminates through
that handle. Both reject an unknown or different boot before signaling.
macOS checks boot identity, PID start time, zombie state and user before
numeric `kill`, but a PID can still be reused between the check and signal.
This accepted race applies to broker targets and runner-discovered
descendants, not the runner's own unreaped child; it has no claimed timing
bound. A mismatch, read failure or signal attempt is never exit evidence.
An independent observation of absence, zombie state or a different start
time can establish exit; a live matching PID with unknown or different boot
remains inconclusive. Descendants the broker never discovered, such as
those reparented before a scan, are not signalled by it.
`unreconciled_reservations` is conservative: it counts unreleased
reservations from earlier runs and current reservations with outcome,
cancellation or takeover evidence.

Every committed write goes through one
path that publishes its events exactly once, in commit order, to
`Options.Publish`; `Registration.Seq` and `EventSeq` let a stream skip
events already reflected by its snapshot.

## Verification

```bash
"$HOME/.local/bin/tuna" --port 49783 -- nix develop -c go -C apps/tuna test -race ./scheduler ./storage -count=1
"$HOME/.local/bin/tuna" --port 49783 -- nix develop -c dart tool/dev.dart check tuna
```

Tests cover the policy table, resource parsing and thresholds, backfill,
disconnected heads and followers, settling and sampling, durable pause,
force-start beyond capacity, weights clamped to capacity (including after a
capacity decrease, by force-start and by no-wait),
reorder, grace expiry, reconnect and downtime, superseded streams, no-wait
admission/busy/backfill/closed streams/storage failure, and races between
same-key no-wait calls, concurrent admissions and reconnect versus expiry.
Launch tests cover one-shot claims, replacement-incarnation fencing,
duplicate reports, fail-closed release without or with an inconclusive
probe, launch failure, cancellation by state, ordered publication and claims
refused while recovering. End-to-end runner tests are in `apps/tuna/service`.
The thresholds are initial, unmeasured defaults; broad validation is #7.

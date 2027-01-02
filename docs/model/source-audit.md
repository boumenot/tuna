# TLA+ source and model audit

## Scope and method

Reviewed against implementation baseline
[`afd9aa17abbc0548d07bd4441babe02184a607e6`](https://github.com/boumenot/tuna/commit/afd9aa17abbc0548d07bd4441babe02184a607e6)
on 2026-12-01 UTC. The baseline has 12 `.tla` modules and 140 `.cfg` files:
49 expected passes and 91 deliberate violations or reachability witnesses.
Every configuration is registered in [`check.py`](check.py); the regular
Tuna test target and its [orchestration test](../../tool/test/dev_test.dart)
previously selected 11 of the 12 families. The changes from this audit add
three type mutations and a small BrokerRunner selection, so all 12 families
have focused CI coverage. The complete per-case results are in
[source-audit-results.csv](source-audit-results.csv); each named `.cfg` is
the authoritative list of constants, specification, checked invariants and
properties.

Before integration, the audit was reconciled with
[`8f8ac514c043e35b5ccd2cbd0ba0598cbdece5cc`](https://github.com/boumenot/tuna/commit/8f8ac514c043e35b5ccd2cbd0ba0598cbdece5cc)
([#119](https://github.com/boumenot/tuna/pull/119)), which changed the
runner's finish-report behavior after a signal. The model configurations
were unchanged, so the recorded baseline counts remain those measured at
`afd9aa17`; the new signal/deadline limitation is noted below.

[`tool/lib/dev.dart`](../../tool/lib/dev.dart) runs the selected cases after
the Tuna Go tests, with a 45-second per-case limit. The macOS, Windows and
Linux [CI workflow](../../.github/workflows/ci.yml) calls the corresponding
`tool/ci-*` script, which runs the orchestrator's `check all` through its
CI-local broker; [model harness tests](../../tool/test/model_command_test.py)
also exercise command selection, cleanup and expected diagnostics. The
wide profiles are intentionally not part of this fast selection.

The review compared `Init`, types, actions, `Next`, stuttering, properties,
fairness, deadlocks and finite bounds with the cited code and model guides.
All modules use `Init /\ [][Next]_vars` or a restricted/fair specification
built on that form; stuttering is permitted. No committed configuration uses
TLC symmetry or state/action constraints. A scenario-specific `Spec` can
still restrict actions or initialization: the focused BrokerRunner profiles
are not a compositional proof of its full `Spec`. `TypeOK` cannot establish
that a modeled transaction, observation, or environment assumption matches
the implementation.

Severity below describes **model-assurance risk**, not a finding of a new
production defect: **M** means an important conditional assumption or
uncovered interaction; **L** means a bounded documentation or maintenance
issue. Existing deterministic regressions remain valuable independently of
these model checks. No intended production behavior or guarantee was changed.

## Sources and dispositions

| Source | Used here | Limits and rejected shortcuts |
|---|---|---|
| Upstream [`tlaplus-from-source`](https://github.com/tlaplus/AgentSkills/blob/f2adb5e4e2c6250661d1aff8bcc0b9f92d5442ec/skills/tlaplus-from-source/SKILL.md), commit `f2adb5e4e2c6250661d1aff8bcc0b9f92d5442ec` | Primary rubric: purpose and functions, mutable state and concurrency, abstraction and atomicity, `Init`/actions/`Next`/types, SANY, safety and liveness. | Read from the named repository; it was not installed or registered globally. Its generic advice to collapse statements or omit error handling is unsafe when it erases Tuna's transaction, RPC, crash, or failure interleavings. |
| Upstream [`tlaplus-add-variable`](https://github.com/tlaplus/AgentSkills/blob/f2adb5e4e2c6250661d1aff8bcc0b9f92d5442ec/skills/tlaplus-add-variable/SKILL.md) and [`tlaplus-split-action`](https://github.com/tlaplus/AgentSkills/blob/f2adb5e4e2c6250661d1aff8bcc0b9f92d5442ec/skills/tlaplus-split-action/SKILL.md) | Check initialization, variable tuples, frame conditions, action membership and types when editing. | Do not mechanically add `UNCHANGED` to composed actions or fairness to newly split actions: both can change allowed behavior. Review the real atomic boundary and progress assumption. |
| [Hillel Wayne, “AI is a gamechanger for TLA+ users”](https://buttondown.com/hillelwayne/archive/ai-is-a-gamechanger-for-tla-users/) and linked [MongoDB conformance article](https://www.mongodb.com/blog/post/engineering/conformance-checking-at-mongodb-testing-our-code-matches-our-tla-specs) | Use SANY and trace interpretation as aids, inspect counterexamples, and reproduce real bugs as deterministic code tests. Consider trace checking or generated tests when event boundaries and abstraction are stable. | Do not “fix” a race by excluding it or weakening a property. A passing model is not code conformance; a general trace/refinement framework would be separate work, not an asserted result of this audit. |
| [Reasonable tutorial](https://reasonable.io/blog/tla-tutorial/) and its [leader-election playground](https://reasonable.io/figures/tla-playground) | Distinguish safety, liveness and fairness; use a deliberately false reachability claim or mutation to expose vacuity. The example's double vote yields two leaders, and the tutorial explains stalling and split-vote loops. | Read the article and the playground's served example text; the interactive browser runtime was not connected, so the interactive exercise was not performed. Finite TLC exploration is not an unbounded implementation proof. No Lean/Verus replacement or new proof infrastructure was introduced. |
| [Boris Cherny's original post and attached video](https://x.com/bcherny/status/2102543349102338309) | The public post and sampled frames of its attached video describe an example using multiple Lean models, source-to-transition mappings, replayed real traces and failing-before/passing-after regressions. Those are useful techniques for reducing drift. | The video presents its own claims; its private source artifacts and results were not independently verified, and audio was not inspected. Lean proof of another model is not evidence that Tuna's implementation is proved. |

These dispositions are incorporated into the repository-local
[`tuna-modeling` skill](../../.github/skills/tuna-modeling/SKILL.md), which
references the shared `model-check` workflow and repository gates rather than
replacing them.

## Per-model findings

| Model and classification | Code and checked behavior | Finding and disposition |
|---|---|---|
| [`BrokerRunner`](BrokerRunner.tla): design abstraction compared with current implementation | [scheduler](../../apps/tuna/scheduler/scheduler.go), [launch/reconcile](../../apps/tuna/scheduler/launch.go), [storage lifecycle](../../apps/tuna/storage/lifecycle.go), and [runner](../../apps/tuna/runner/attempt.go). Transactions, grant/claim/delivery, spawn, crash, discovery and release are separate actions. | **M.** `NormalFIFO` and some readiness checks record the scheduler's own decision rather than independently deriving it. Small independent backfill, recovery and no-wait scenarios now run in CI, but do not cover the full cross-product. Untracked descendants, uncertain outcomes and lost replies remain explicit; wider profiles and no unconditional liveness are not replaced by the small scenarios. |
| [`DescendantScan`](DescendantScan.tla): implementation-informed focused model | [discovery](../../apps/tuna/scheduler/discovery.go) and [release recheck](../../apps/tuna/scheduler/launch.go); scan barrier, stable identities, persistence and a captured live child. | **M.** A scan may omit a live child and exit evidence is assumed sound; the launch fence is an input. Fair release assumes bounded failures and does not make live processes exit. Existing deterministic discovery/barrier regressions complement the model. |
| [`RunnerFinish`](RunnerFinish.tla): implementation-informed focused model | [runner finish/cancellation loop](../../apps/tuna/runner/attempt.go) and [signal handling](../../apps/tuna/runner/runner.go), including withheld finish replies and early final events. | **M.** Weak fairness assumes cancellation delivery and an available acknowledgment; failed RPCs, signals, the one-second signalled finish grace, process termination and broker crash are omitted. A failed report may return without a committed outcome. Existing signal-before/during-report tests cover implementation paths, not model conformance. Retain the temporal blocking mutation and early-final witness. |
| [`RunnerExit`](RunnerExit.tla): implementation-informed focused model | [discovery](../../apps/tuna/scheduler/discovery.go), [reconcile](../../apps/tuna/scheduler/launch.go) and [termination](../../apps/tuna/scheduler/terminate.go); report/exit/discovery races. | **L.** Discovery failures, probe behavior and multiple jobs need separate tests; liveness is only asserted in the fair no-permanent-failure profile. The old takeover rule and missing barrier have concrete counterexamples and Go regressions. |
| [`MonitorFreshness`](MonitorFreshness.tla): implementation-informed abstraction | [broker health/watch](../../apps/tuna/broker/control.go), [monitor session](../../apps/tuna-monitor-macos/Sources/TunaMonitorCore/MonitorSession.swift) and [state](../../apps/tuna-monitor-macos/Sources/TunaMonitorCore/MonitorState.swift); stale, replay, loss and recovery. | **M.** The model makes snapshot application and Live one step, while Swift awaits a recent-history request between them. Bounded messages, abstract ticks and fairness do not prove immediate failure detection or permanent-partition recovery. Corrected broken code links in [its guide](MonitorFreshness.md); no semantics changed. |
| [`QueuePriority`](QueuePriority.tla): implementation-informed queue abstraction | [submit](../../apps/tuna/storage/jobs.go), [queue edits](../../apps/tuna/storage/queue.go), [decision](../../apps/tuna/scheduler/policy.go) and [scheduler](../../apps/tuna/scheduler/scheduler.go); transactions, ordering, no-wait, reconnect and restart. | **L, fixed.** `TypeOK` omitted the `prev` snapshot and `last.job`/`last.target`; they are now typed, with three mutations. Launch, sharing and forced admission remain outside this model; strict priority does not imply starvation freedom. |
| [`SSEReplay`](SSEReplay.tla): implementation-informed transport abstraction | [SSE adapter](../../apps/tuna/transport/sse.go), [event storage](../../apps/tuna/storage/events.go) and [hub](../../apps/tuna/broker/hub.go); incarnation-fenced replay and delivered cursor. | **L.** Snapshot send/delivery is atomic, heartbeat is stuttering, and client processing is outside the model. Fair convergence assumes a stable period; epoch mutation and resume witness remain, with an adapter regression. |
| [`FinishedHistory`](FinishedHistory.tla): implementation-informed projection abstraction | [atomic page/sequence read](../../apps/tuna/storage/queries.go), [refresh](../../apps/tuna-monitor-macos/Sources/TunaMonitorCore/MonitorSession.swift) and [state](../../apps/tuna-monitor-macos/Sources/TunaMonitorCore/MonitorState.swift). | **L.** Fixed-rank ordering, finite events, serial read/delivery and eventual quiet are abstractions. The missing-fence mutation has a Swift regression; the ahead-of-stream witness guards non-vacuity. |
| [`WindowsProcess`](WindowsProcess.tla): approved design abstraction, subsequently implemented | [Windows containment](../../apps/tuna/runner/platform_windows.go) and [job registry](../../apps/tuna/procid/jobs_windows.go); identity-bound termination and job membership. | **M.** `DyingCanFork = FALSE` is a kernel assumption, not a proven design decision; the opposite mutation finds a live descendant after release. Native checks in [#69](https://github.com/boumenot/tuna/issues/69) do not by themselves prove that precise fork/termination interleaving. Other API failures and nested jobs are abstracted. |
| [`LinuxProcess`](LinuxProcess.tla): approved design abstraction, subsequently implemented | [Linux containment](../../apps/tuna/runner/containment_linux.go) and [cgroup registry](../../apps/tuna/procid/jobs_linux.go); pidfd identity, atomic placement and cgroup release. | **M.** Member escape and uncontained survivors are accepted limitations with witnesses. Boot anchor, namespaces, full discovery and systemd lifecycle are omitted; hosted CI and WSL are not native-hardware acceptance. Corrected the stale source header that said runtime support did not exist. |
| [`ProcessBoot`](ProcessBoot.tla): bounded #5 identity design | [identity probes](../../apps/tuna/procid/procid.go), platform-bound signals, and [durable process records](../../apps/tuna/storage/recovery.go). | **M.** One process, one reboot and a certified same-boot start key; excludes the macOS numeric-PID race and Linux cgroup boot fencing. The implementation conservatively retains a live matching PID on unknown/different boot rather than treating boot mismatch alone as exit. Unknown-boot and denied-observation mutations demonstrate why both must fail closed; the model proves neither native APIs nor implementation conformance. |
| [`ReleasePublication`](ReleasePublication.tla): implementation-informed release workflow | [stageRelease](../../tool/lib/release.dart) and its [fake-API tests](../../tool/test/release_test.dart); staging, digest verification, finalization and publication. | **M.** Safety assumes a maintainer does not publish an incomplete staging draft; its mutation violates `NoPartialPublication`. The documented re-read/delete race remains because GitHub offers no conditional delete. This audit does not change release behavior. |
| [`MaintenanceUpgrade`](MaintenanceUpgrade.tla): implementation-informed upgrade abstraction | [maintenance barrier](../../apps/tuna/scheduler/policy.go), the [drain deadline](../../apps/tuna/storage/queue.go) (`BeginMaintenance`, `ExpireMaintenanceDrain`, run from the service's periodic `maintain` loop), runner [reconnect windows](../../apps/tuna/runner/attempt.go) and the [installer live swap](../../tool/lib/install.dart). | **M.** Time is abstract: the long reconnect window is assumed to outlast the swap and the operator is assumed not to end maintenance mid-install (the installer re-checks quiescence before stopping). The drain deadline is untimed: an armed, non-quiescent drain may expire at any step. Migration atomicity and backups are covered by storage tests, not the model. |
| [`LiveCapacity`](LiveCapacity.tla): runtime limits and admission serialization | [`Scheduler.SetCapacity`, `SetLoadLimit`, `admitLocked` and `TrySubmitAndWatch`](../../apps/tuna/scheduler/scheduler.go); [`Reserve`](../../apps/tuna/storage/queue.go). | **M.** One setting change or reservation per step. A fixed sample exercises two CPU limits. Queue selection, other resource checks, event delivery and process verification are abstracted; mode changes and crash/restart are explicit. |
| [`AutoWeight`](AutoWeight.tla): #205 design, implemented with it | [`Scheduler.Submit` and `TrySubmitAndWatch`](../../apps/tuna/scheduler/scheduler.go) resolution, [`Tx.Submit`](../../apps/tuna/storage/jobs.go) and the [estimator](../../apps/tuna/weights/estimate.go); retransmission, concurrent history, no-wait and crash. | **M.** One key and tiny constants; percentile arithmetic is covered by Go unit tests, not the model. Capacity changes, queue order and delivery are abstracted. Four mutations and three witnesses guard non-vacuity. |
| [`StorageInitialization`](StorageInitialization.tla): implementation-informed startup abstraction | [enableWAL](../../apps/tuna/storage/store.go), concurrent openers and bounded busy retry. | **L.** SQLite transaction atomicity and abstract time are assumptions; bounded fairness proves termination with success **or error**, not successful startup under arbitrary contention. The no-retry mutation and retry witness complement real SQLite lock tests. |

The guides linked above retain per-action mappings and the exact excluded
behaviors. Shortening a model by coalescing relevant actions, omitting
failures, or replacing independent properties with the modeled decision
would lose evidence; no such simplification was justified.

## Bounded baseline and revised checks

The historical runs used then-pinned Nix `tlaplus18` 1.8.0, TLC 2.18
(`5b3286b`), one worker,
`JAVA_TOOL_OPTIONS=-Xmx512m`, `-fpmem 0.05`, and 120 seconds per baseline
case on macOS arm64. TLC reported a 455 MiB heap. The revised queue batch
used a 180-second per-case limit. Reported times are TLC's rounded times,
not end-to-end wall-clock benchmarks. Positive rows require a completed
search and exit 0; a negative row requires the documented named violation
and exit 12 (or the expected temporal diagnostic and exit 13). A witness
stops on its first counterexample and its count is not a complete search.
No simulation or unbounded proof was run.

| Baseline positive configuration | Generated / distinct | TLC time | Main checked behavior |
|---|---:|---:|---|
| [`StorageInitializationSafe`](StorageInitializationSafe.cfg) | 1,485 / 474 | 00s | types, durable readiness, transient failure, lock ownership, fair termination |
| [`ClaimSafety`](ClaimSafety.cfg) | 326,701 / 40,556 | 02s | claims, durable delivery, launch fencing and known-process release |
| [`DescendantScanSafety`](DescendantScanSafety.cfg) | 6,289 / 2,038 | 00s | scan/release barriers, crash persistence, fair eventual release |
| [`RunnerFinishSafety`](RunnerFinishSafety.cfg) | 128 / 81 | 00s | acknowledgment, retry and early-final safety; fair acknowledgment |
| [`RunnerExitSafety`](RunnerExitSafety.cfg) | 750 / 335 | 00s | takeover, known-process release and fair cleanup |
| [`MonitorFair`](MonitorFair.cfg) | 594,083 / 207,550 | 12s | freshness safety and fair stable synchronization |
| [`QueuePrioritySafety`](QueuePrioritySafety.cfg) | 1,961,801 / 339,765 | 57s | ordering, capacity, no-wait, no preemption and restart |
| [`SSEReplaySafety`](SSEReplaySafety.cfg) | 6,696 / 1,757 | 00s | epoch fence and delivered cursor |
| [`FinishedHistorySafe`](FinishedHistorySafe.cfg) | 97,679 / 30,599 | 01s | history projection and fair synchronization |
| [`WindowsSafety`](WindowsSafety.cfg) | 3,389 / 1,092 | 00s | foreign-kill, handle and descendant safety |
| [`LinuxSafety`](LinuxSafety.cfg) | 9,796 / 2,888 | 00s | identity, runner and contained-descendant safety |
| [`ReleasePublicationSafe`](ReleasePublicationSafe.cfg) | 443,633 / 278,005 | 02s | publication completeness, overwrite and uniqueness |
| [`MaintenanceUpgradeSafe`](MaintenanceUpgradeSafe.cfg) | 12,483 / 3,904 | 00s | quiescent swap, schema-guarded rollback, drain-deadline restore and announced-runner survival |
| [`LiveCapacitySafe`](LiveCapacitySafe.cfg) | 34,313 / 5,602 | 01s | held weights unchanged on setting changes or restart; normal admissions fit and respect barriers |
| [`AutoWeightQuick`](AutoWeightQuick.cfg) | 5,437,830 / 771,120 | 53s | stored decisions survive retransmission and crash; slow lowering; usable-only estimate; no-wait holds the resolved weight |
| [`AutoWeightSafe`](AutoWeightSafe.cfg) | 32,903,498 / 4,646,112 | 06min 01s | as `AutoWeightQuick` with five observations (not in the test target) |

The revised `QueuePriorityQuick`, `QueuePrioritySafety` and
`QueuePriorityStrictSafety` searches retain the same state counts as their
baseline configurations. The three invalid-history/metadata mutations now
produce the named `TypeOK` violation; before the corresponding type checks,
each completed without a violation. Ordering/clamp/no-wait mutations and
overtake/held/clamp/restart witnesses still produce their named violations.
All safety actions in `QueuePrioritySafety` generated transitions, including
crash and restart. The result CSV records the individual counts and times.
Each red run explored 23 generated / 12 distinct states before the
corresponding type clause was added; with the clause present, the mutation
violated `TypeOK` after 2 generated / 2 distinct states. The red runs used
the same focused command below with each case in turn; reproducing them
requires removing the corresponding type clause temporarily. The wrapper
exited nonzero because the expected violation was absent.

```bash
nix develop -c env JAVA_TOOL_OPTIONS=-Xmx512m python3 docs/model/check.py \
  QueuePriorityBadHistory --timeout 120 --logs /tmp/tuna-model-red
```

The wide BrokerRunner `Safety`, `Recovery` and `Stress` searches each
exceeded 120 seconds without completing. Their last progress reports
recorded 4,929,336 / 956,967, 9,806,041 / 1,808,730 and
5,768,258 / 1,389,439 generated / distinct states respectively, with
substantial work still queued. Those are partial counts, not passes or final
state-space sizes. Later 1–27 hour reruns, also incomplete, are recorded in
[long-runs.md](long-runs.md). The other 137 baseline configurations completed with their
expected outcomes.

Most model families enabled TLC coverage by default. This audit adds the
opt-in `check.py --coverage` for the previously uninstrumented BrokerRunner,
DescendantScan and RunnerFinish cases without increasing default CI cost.
TLC's action header reports *new distinct states* and *generated
transitions*: a zero first count alone does not mean an action is unreachable
(for example, `Idle` and `Heartbeat` are stuttering actions).
The CSV's coverage fraction counts generated action headers, excluding
`Init` and keeping separate source locations distinct; a blank means coverage
was not enabled. Witnesses stop early, so their coverage is not exhaustive.
The revised `QueuePrioritySafety`, `DescendantScanSafety` and
`RunnerFinishSafety` searches generated transitions for 11/11, 16/16 and
8/8 action headers respectively. The restricted `BackfillScenarioSafety`
generated transitions for 7/7 reported action headers; it is not the full
BrokerRunner specification.
`CHECK_DEADLOCK` is false in profiles that intentionally allow terminal or
fail-closed states; that is not a proof of deadlock freedom. Monitor, SSE and
finished-history positive profiles enable deadlock checking. See the model
guides and CSV for profile-specific faults, fairness and remaining gaps.

The checks used the installed shared runner and never changed its settings.
For the baseline batches, `AUDIT_LOGS` was the session's `baseline-models`
directory; the successful invocations were:

```bash
export AUDIT_LOGS=/tmp/tuna-model-baseline
"$HOME/.local/bin/tuna" --port 49783 --worklog 118 -- nix develop -c \
  env JAVA_TOOL_OPTIONS=-Xmx512m python3 docs/model/check.py \
  StorageInitializationSafe StorageInitializationNoRetry StorageInitializationRetryReached \
  BackfillScenarioSafety RecoveryAdmissionSafety \
  NoWaitBackfillSafety NoWaitOrderSafety NoWaitHeadSafety NoWaitDisconnectedSafety \
  NoWaitStrictSafety NoWaitPausedSafety NoWaitRegistrationSafety NoWaitLaunchSafety \
  BackfillDisconnected RecoveryAdmission NoWaitBackfill NoWaitOrder \
  NoWaitLaunch Scheduling ClaimSafety CompletionSafety KnownChildRace \
  DescendantScanQuick DescendantScanSafety DescendantScanNoBarrier DescendantScanUnstable \
  DescendantScanStable DescendantScanRestart DescendantScanFailure \
  RunnerFinishSafety RunnerFinishBlocking RunnerFinishDropped RunnerFinishEarlyAck \
  RunnerFinishEarlyFinal RunnerExitSafety RunnerExitFailureSafety RunnerExitOldRule \
  RunnerExitNoBarrier RunnerExitCleanRelease RunnerExitDeathTakeover \
  MonitorDelivery MonitorLoss MonitorRestart MonitorStorage MonitorGap MonitorFair \
  MonitorUnknownSafe MonitorEmptySafe MonitorStaleLive MonitorStaleMode MonitorUnknownMode \
  MonitorBlindReplay MonitorUnknownEvent MonitorEmptyFirst MonitorReplayReached \
  MonitorGapReached MonitorStorageReached MonitorRecoveryReached MonitorEpochWitness \
  MonitorLagWitness QueuePriorityQuick QueuePrioritySafety QueuePriorityStrictSafety \
  QueuePrioritySeqOnly QueuePriorityNoClamp QueuePriorityNoWaitAppend \
  QueuePriorityNoWaitFront QueuePriorityOvertake QueuePriorityHeld QueuePriorityClamp \
  QueuePriorityRestart SSEReplaySafety SSEReplayFair SSEReplayOldEpoch SSEReplayReached \
  FinishedHistorySafe FinishedHistoryNoFence FinishedHistoryAhead WindowsSafety \
  WindowsReopenKill WindowsUncheckedKill WindowsLateAssign WindowsNoKillOnClose \
  WindowsBrokerOnlyHandle WindowsByName WindowsSkipJob WindowsDeniedExit WindowsDyingFork \
  WindowsJobRelease WindowsFallbackRelease LinuxSafety LinuxReopenKill LinuxUncheckedKill \
  LinuxSameTick LinuxLatePlace LinuxRunnerInCgroup LinuxUnverifiedPath LinuxSkipCgroup \
  LinuxFalseExit LinuxMemberEscape LinuxCgroupRelease LinuxFallbackRelease \
  LinuxFallbackSurvivor ReleasePublicationSafe ReleasePublicationNoVerify \
  ReleasePublicationReplaceFinal ReleasePublicationNoPublishedCheck \
  ReleasePublicationStagingPublished ReleasePublicationPublishedReached \
  ReleasePublicationReplacedReached MaintenanceUpgradeSafe MaintenanceUpgradeSameSchema \
  MaintenanceUpgradeForceStart MaintenanceUpgradeRollbackRestart \
  MaintenanceUpgradeSwapReached MaintenanceUpgradeExpiryNoGuard \
  MaintenanceUpgradeExpiryReached --timeout 120 --logs "$AUDIT_LOGS"

"$HOME/.local/bin/tuna" --port 49783 --worklog 118 -- nix develop -c \
  env JAVA_TOOL_OPTIONS=-Xmx512m python3 docs/model/check.py --timeout 120 \
  --logs "$AUDIT_LOGS" VolatileFence NoWaitLaunch RunnerDeathCleanup CrashBeforeLaunch \
  PreventedClaim SealNoSpawn FinishFirst RecoveryReports RecoverySpawn \
  StorageFailureSpawn ForcePaused GraceSafety GraceReset UnfencedAbsence \
  IncompleteTracking ForcedOverload RecoveryBlocked HeadBlocked Backfill ReadyWithUncertain

"$HOME/.local/bin/tuna" --port 49783 --worklog 118 -- nix develop -c bash -c '
  export JAVA_TOOL_OPTIONS=-Xmx512m
  failed=0
  for case in StorageSchedulingSafety TimeoutSafety RecoveryClaimSafety \
    StorageRecoverySafety RecoverySchedulingSafety RecoveryReportSafety; do
    python3 docs/model/check.py "$case" --timeout 120 --logs "$AUDIT_LOGS" || failed=1
  done
  exit "$failed"
'
```

The three wide BrokerRunner profiles were attempted separately, with the
same runner, heap and 120-second limit. This command exited nonzero because
all three timed out:

```bash
"$HOME/.local/bin/tuna" --port 49783 --worklog 118 -- nix develop -c bash -c '
  export JAVA_TOOL_OPTIONS=-Xmx512m
  failed=0
  for case in Safety Recovery Stress; do
    output="$AUDIT_LOGS/$case.stdout"
    python3 docs/model/check.py "$case" --timeout 120 --logs "$AUDIT_LOGS" > "$output" 2>&1
    code=$?
    echo "=== $case: wrapper exit $code ==="
    tail -12 "$output"
    if [ "$code" -ne 0 ]; then failed=1; fi
  done
  exit "$failed"
'
```

The revised bounded case selection can be reproduced with:

```bash
"$HOME/.local/bin/tuna" --port 49783 --worklog 118 -- nix develop -c \
  env JAVA_TOOL_OPTIONS=-Xmx512m python3 docs/model/check.py \
  QueuePriorityQuick QueuePrioritySafety QueuePriorityStrictSafety \
  QueuePriorityBadHistory QueuePriorityBadJob QueuePriorityBadTarget \
  QueuePrioritySeqOnly QueuePriorityNoClamp QueuePriorityNoWaitAppend \
  QueuePriorityNoWaitFront QueuePriorityOvertake QueuePriorityHeld \
  QueuePriorityClamp QueuePriorityRestart BackfillScenarioSafety \
  RecoveryAdmissionSafety NoWaitLaunchSafety NoWaitLaunch VolatileFence \
  DescendantScanSafety RunnerFinishSafety --coverage --timeout 180 \
  --logs /tmp/tuna-model-audit
```

SANY was run over all 12 modules inside the same brokered Nix environment:

```bash
"$HOME/.local/bin/tuna" --port 49783 --worklog 118 -- nix develop -c \
  bash -c 'set -o pipefail; cd docs/model && tlasany *.tla'
```

The detailed result table distinguishes completed, timed-out and unrun
cases; a timeout or missing result is not a pass.

## Skill exercise and remaining work

The new local skill's checklist was manually applied to the
`QueuePriority` maintenance task: mapped serialized queue operations to
Go, retained crash/reconnect and admission interleavings, identified
untyped history, added failing mutations before strengthening `TypeOK`, and
ran SANY plus bounded positive, mutation, witness and coverage checks. It
produced a parseable, checkable revised model with explicit assumptions and
mapping, not a new implementation proof. The skill file was not globally
installed or dynamically registered in this session.

The matrix's medium-severity assumptions and the incomplete wide profiles
remain limitations. A broader independent BrokerRunner ordering specification,
signal-limited finish-report delivery, the monitor's in-flight history request,
Windows termination/fork evidence, and optional implementation-trace
conformance would each need a separately scoped investigation before being
claimed as covered. Preserve the existing platform acceptance work, including
native Linux gaps, separately from model checking.

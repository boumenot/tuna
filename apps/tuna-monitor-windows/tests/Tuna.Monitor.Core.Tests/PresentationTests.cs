using System.Globalization;
using static Tuna.Monitor.Tests.Fixtures;

namespace Tuna.Monitor.Tests;

[TestClass]
public sealed class MonitorStateTests
{
    [TestMethod]
    public void SnapshotReplacesStateAndContiguousEventsApply()
    {
        var state = new MonitorState();
        Assert.AreEqual(ApplyResult.Applied, state.Apply(Snapshot(5, [Job("q1", JobState.Queued)], [Job("r1", JobState.Running)]), Now));
        Assert.AreEqual(5, state.LastEventSeq);
        CollectionAssert.AreEqual(new[] { "q1" }, Ids(state.Queue));
        CollectionAssert.AreEqual(new[] { "r1" }, Ids(state.Active));

        Assert.AreEqual(ApplyResult.Applied, state.Apply(JobEvent(6, Job("q1", JobState.Running)), Now));
        Assert.IsEmpty(state.Queue);
        CollectionAssert.AreEquivalent(new[] { "q1", "r1" }, Ids(state.Active));

        Assert.AreEqual(ApplyResult.Applied, state.Apply(JobEvent(7, Job("r1", JobState.Finished, forced: true)), Now));
        CollectionAssert.AreEqual(new[] { "q1" }, Ids(state.Active));
        CollectionAssert.AreEqual(new[] { "r1" }, Ids(state.Recent));
        Assert.IsTrue(state.Recent[0].Forced);
    }

    [TestMethod]
    public void QueueEventPreservesBrokerPriorityOrder()
    {
        var state = new MonitorState();
        var older = Job("older", JobState.Queued, position: 0);
        older.Priority = 1337;
        state.Apply(Snapshot(1, [older]), Now);
        var urgent = Job("urgent", JobState.Queued, position: 0);
        urgent.Priority = -5;
        older = older.Clone();
        older.QueuePosition = 1;
        var queue = new Queue();
        queue.Jobs.Add([urgent, older]);
        Assert.AreEqual(ApplyResult.Applied, state.Apply(new BrokerEvent { EventSeq = 2, QueueChanged = queue }, Now));
        CollectionAssert.AreEqual(new[] { "urgent", "older" }, Ids(state.Queue));
        CollectionAssert.AreEqual(new[] { -5, 1337 }, state.Queue.Select(job => job.Priority).ToArray());
    }

    [TestMethod]
    public void DuplicatesAreIgnoredAndGapsDetected()
    {
        var state = new MonitorState();
        state.Apply(Snapshot(5), Now);
        Assert.AreEqual(ApplyResult.Duplicate, state.Apply(JobEvent(5, Job("x", JobState.Queued)), Now));
        Assert.IsEmpty(state.Queue);
        Assert.AreEqual(ApplyResult.Gap, state.Apply(JobEvent(7, Job("x", JobState.Queued)), Now));
        Assert.IsEmpty(state.Queue);
        Assert.AreEqual(5, state.LastEventSeq);
        Assert.AreEqual(ApplyResult.Gap, state.Apply(Heartbeat(6), Now));
        Assert.AreEqual(ApplyResult.Applied, state.Apply(Heartbeat(5), Now));
    }

    [TestMethod]
    public void EventsBeforeSnapshotAreAGap()
    {
        var state = new MonitorState();
        Assert.AreEqual(ApplyResult.Gap, state.Apply(JobEvent(1, Job("x", JobState.Queued)), Now));
        Assert.AreEqual(ApplyResult.Gap, state.Apply(Heartbeat(0), Now));
    }

    [TestMethod]
    public void EmptyEventIsUnrecognized()
    {
        var state = new MonitorState();
        state.Apply(Snapshot(1), Now);
        Assert.AreEqual(ApplyResult.Unrecognized, state.Apply(new BrokerEvent { EventSeq = 2 }, Now));
        Assert.AreEqual(1, state.LastEventSeq);
    }

    [TestMethod]
    public void RequireSnapshotKeepsDataButRestartsFromZero()
    {
        var state = new MonitorState();
        state.Apply(Snapshot(9, [Job("q1", JobState.Queued)]), Now);
        state.RequireSnapshot("refreshed");
        Assert.AreEqual(0, state.LastEventSeq);
        Assert.IsFalse(state.HasSnapshot);
        CollectionAssert.AreEqual(new[] { "q1" }, Ids(state.Queue));
        Assert.AreEqual(ApplyResult.Gap, state.Apply(JobEvent(10, Job("q2", JobState.Queued)), Now));
    }

    [TestMethod]
    public void ActiveJobsSortByTimestampIncludingNanoseconds()
    {
        var first = Job("a", JobState.Running);
        first.AdmittedAt = new Google.Protobuf.WellKnownTypes.Timestamp { Seconds = 100, Nanos = 2 };
        var second = Job("b", JobState.Running);
        second.AdmittedAt = new Google.Protobuf.WellKnownTypes.Timestamp { Seconds = 100, Nanos = 1 };
        var state = new MonitorState();
        state.Apply(Snapshot(1, active: [first, Job("missing", JobState.Running), second]), Now);
        CollectionAssert.AreEqual(new[] { "b", "a", "missing" }, Ids(state.Active));
    }

    [TestMethod]
    public void RecentHistoryIsCappedNewestFirst()
    {
        var state = new MonitorState();
        state.Apply(Snapshot(1), Now);
        for (var index = 0; index < MonitorState.RecentFetchLimit + 5; index++)
        {
            var job = Job($"f{index}", JobState.Finished);
            job.FinishedAt = Google.Protobuf.WellKnownTypes.Timestamp.FromDateTimeOffset(Now.AddSeconds(index));
            state.Apply(JobEvent(index + 2, job), Now);
        }
        Assert.HasCount(MonitorState.RecentFetchLimit, state.Recent);
        Assert.AreEqual($"f{MonitorState.RecentFetchLimit + 4}", state.Recent[0].JobId);
    }

    [TestMethod]
    public void QueueStateIsUnknownUnlessLive()
    {
        var state = new MonitorState();
        state.Apply(Snapshot(1), Now);
        state.QueueState = QueueState.Paused;
        Assert.AreEqual(QueueState.Unspecified, state.CurrentQueueState);
        state.Connection = Connection.Live;
        Assert.AreEqual(QueueState.Paused, state.CurrentQueueState);
        state.Connection = Connection.Unavailable("refused");
        Assert.AreEqual(QueueState.Unspecified, state.CurrentQueueState);
        state.Connection = Connection.BrokerError("disk I/O error");
        Assert.AreEqual(QueueState.Error, state.CurrentQueueState);
    }

    internal static string[] Ids(IEnumerable<Job> jobs) => [.. jobs.Select(job => job.JobId)];
}

[TestClass]
public sealed class PresentationTests
{
    [TestMethod]
    public void ForcedJobsAreMarkedInRowsIncludingHistory()
    {
        Assert.IsTrue(Presentation.Row(Job("a", JobState.Running, forced: true), 2, Now, "").Forced);
        Assert.IsTrue(Presentation.Row(Job("b", JobState.Finished, forced: true), 2, Now, "").Forced);
        Assert.IsFalse(Presentation.Row(Job("c", JobState.Running), 2, Now, "").Forced);
    }

    [TestMethod]
    public void QueuedRowShowsAdmissionPriority()
    {
        var queued = Job("q", JobState.Queued);
        queued.Priority = -12;
        queued.QueuePosition = 1;
        var row = Presentation.Row(queued, 2, Now, "");
        Assert.Contains("Queued #2", row.Summary);
        Assert.Contains("priority -12", row.Summary);
    }

    [TestMethod]
    public void WeightAboveCapacityShowsTheClampedSlots()
    {
        var queued = Presentation.Row(Job("big", JobState.Queued, weight: 5), 4, Now, "");
        Assert.Contains("weight 5 (uses 4)", queued.Summary);
        Assert.IsEmpty(queued.Warnings);
        Assert.Contains("weight 4 ·", Presentation.Row(Job("ok", JobState.Queued, weight: 4), 4, Now, "").Summary);
        var running = Job("big", JobState.Running, weight: 5);
        running.Grant = new Grant { Weight = 4 };
        Assert.Contains("weight 5 (uses 4)", Presentation.Row(running, 4, Now, "").Summary);
        Assert.AreEqual(4u, Presentation.HeldWeight(running));
    }

    [TestMethod]
    public void RunnerConnectivityIsWarnedOnlyWhileQueued()
    {
        var queued = Job("q", JobState.Queued);
        queued.RunnerConnected = false;
        CollectionAssert.AreEqual(new[] { "Runner disconnected" }, Presentation.Row(queued, 2, Now, "").Warnings.ToList());
        foreach (var state in new[] { JobState.Reserved, JobState.Running, JobState.Finishing, JobState.Finished })
        {
            var active = Job("a", state);
            active.RunnerConnected = false;
            Assert.IsEmpty(Presentation.Row(active, 2, Now, "").Warnings);
        }
    }

    [TestMethod]
    public void BrokerTerminationIsActiveOnlyUntilFinished()
    {
        var running = Job("r", JobState.Running);
        running.BrokerTermination = new BrokerTermination { Reason = BrokerTermination.Types.Reason.RunnerDead };
        CollectionAssert.AreEqual(
            new[] { "Broker is terminating the job's processes: runner died" },
            Presentation.Row(running, 2, Now, "").Warnings.ToList());
        var finished = Job("f", JobState.Finished);
        finished.BrokerTermination = new BrokerTermination { Reason = BrokerTermination.Types.Reason.CancelAckDeadline };
        finished.Outcome = new Outcome { Kind = OutcomeKind.Unknown };
        var row = Presentation.Row(finished, 2, Now, "");
        CollectionAssert.AreEqual(new[] { "Outcome unknown" }, row.Warnings.ToList());
        CollectionAssert.Contains(row.Details.ToList(), "Broker took over termination: cancellation not acknowledged in time");
    }

    private static string? MaintenanceLine(
        string[]? blocking = null, DateTimeOffset? deadline = null, List<Job>? active = null, bool quiescent = false,
        QueueMode mode = QueueMode.Maintenance)
    {
        var maintenance = Status(capacity: 4, occupied: 2);
        maintenance.QueueMode = mode;
        maintenance.UnreleasedReservations = 2;
        maintenance.MaintenanceBlockingJobIds.Add(blocking ?? []);
        maintenance.MaintenanceQuiescent = quiescent;
        if (deadline is { } at)
        {
            maintenance.MaintenanceDrainDeadline = Google.Protobuf.WellKnownTypes.Timestamp.FromDateTimeOffset(at);
        }
        var state = new MonitorState { Status = maintenance, Active = active ?? [] };
        return Presentation.MaintenanceText(state, Now, TimeZoneInfo.Utc);
    }

    [TestMethod]
    public void MaintenanceLineFromBrokerWithoutJobIdsCountsReservations() =>
        Assert.AreEqual("Maintenance: draining, waiting on 2 jobs", MaintenanceLine());

    [TestMethod]
    public void MaintenanceLineNamesJobMissingFromSnapshotByShortIdWithoutDuration() =>
        Assert.AreEqual(
            "Maintenance: draining, waiting on 1 job (01234567)",
            MaintenanceLine(blocking: ["0123456789abcdef"]));

    [TestMethod]
    public void MaintenanceLineDatesDeadlineOnAnotherDay() =>
        Assert.AreEqual(
            "Maintenance: draining, waiting on 1 job (01234567); gives up at Jan 2 00:16",
            MaintenanceLine(blocking: ["0123456789abcdef"], deadline: Now.AddDays(1)));

    [TestMethod]
    public void MaintenanceLineNamesRepositoryWithoutWorklogByShortName()
    {
        var holder = Attributed("0123456789abcdef", JobState.Running, repository: "acme/storefront");
        holder.StartedAt = Google.Protobuf.WellKnownTypes.Timestamp.FromDateTimeOffset(Now.AddSeconds(-45));
        Assert.AreEqual(
            "Maintenance: draining, waiting on 1 job (storefront, 45s)",
            MaintenanceLine(blocking: ["0123456789abcdef"], active: [holder]));
    }

    [TestMethod]
    public void MaintenanceLineReportsQuiescentDrainAsReady() =>
        Assert.AreEqual("Maintenance: drained, ready to upgrade", MaintenanceLine(quiescent: true));

    [TestMethod]
    public void MaintenanceLineIsAbsentOutsideMaintenance() =>
        Assert.IsNull(MaintenanceLine(mode: QueueMode.Enabled));

    [TestMethod]
    public void OverCapacityIsExplained()
    {
        var state = new MonitorState
        {
            Status = Status(capacity: 2),
            Active = [Job("a", JobState.Running, weight: 2, forced: true), Job("b", JobState.Running, weight: 1)],
        };
        Assert.StartsWith("Capacity 3/2 · over capacity ·", Presentation.StatusLine(state, DateTimeOffset.UtcNow)!);
    }

    [TestMethod]
    public void CountsFollowJobEventsWithoutStatusChanged()
    {
        var state = new MonitorState();
        state.Apply(Snapshot(1, [Job("q", JobState.Queued, weight: 2)], status: Status(capacity: 2)), Now);
        Assert.StartsWith("Capacity 0/2 · 0 running · 1 queued", Presentation.StatusLine(state, DateTimeOffset.UtcNow)!);
        state.Apply(JobEvent(2, Job("q", JobState.Running, weight: 2)), Now);
        Assert.StartsWith("Capacity 2/2 · 1 running · 0 queued", Presentation.StatusLine(state, DateTimeOffset.UtcNow)!);
    }

    [TestMethod]
    public void DisplaysPresentLoadsAndLocalJobTime()
    {
        var sample = Status();
        sample.LoadAverage1M = 0;
        sample.LoadAverage15M = 2.5;
        var state = new MonitorState { Status = sample };
        var line = Presentation.StatusLine(state, DateTimeOffset.UtcNow)!;
        Assert.Contains("load 1m 0.00 / 15m 2.50", line);
        Assert.DoesNotContain(" / 5m ", line);

        var running = Job("r", JobState.Running);
        running.StartedAt = new Google.Protobuf.WellKnownTypes.Timestamp { Seconds = 900 };
        var row = Presentation.Row(running, 2, Now, "");
        var local = DateTimeOffset.FromUnixTimeSeconds(900).ToLocalTime();
        Assert.Contains("1m 40s", row.Summary);
        CollectionAssert.Contains(
            row.Details.ToList(),
            $"Started {local.ToString("d", CultureInfo.CurrentCulture)} {local.ToString("T", CultureInfo.CurrentCulture)}");

        var finished = Job("f", JobState.Finished);
        finished.Resources = new ResourceSummary { Elapsed = new Google.Protobuf.WellKnownTypes.Duration { Seconds = 90 } };
        CollectionAssert.Contains(Presentation.Row(finished, 2, Now, "").Details.ToList(), "Ran 1m 30s");
    }

    [TestMethod]
    public void RuntimeAndWaitFreezeAtLastObservationAndReservedHasNoRuntime()
    {
        var queued = Job("q", JobState.Queued);
        queued.QueuedAt = Google.Protobuf.WellKnownTypes.Timestamp.FromDateTimeOffset(Now.AddSeconds(-20));
        var reserved = Job("r", JobState.Reserved);
        reserved.AdmittedAt = Google.Protobuf.WellKnownTypes.Timestamp.FromDateTimeOffset(Now.AddSeconds(-10));
        var state = new MonitorState { Connection = Connection.Unavailable("disconnected"), LastUpdate = Now };

        var observed = Presentation.ObservationTime(state, Now.AddMinutes(2));
        Assert.AreEqual(20d, Presentation.RuntimeOrWaitSeconds(queued, observed));
        Assert.IsNull(Presentation.RuntimeOrWaitSeconds(reserved, observed));
        Assert.Contains("queued 20s ago", Presentation.Row(queued, 2, observed, "").Summary);
        Assert.IsNull(Presentation.ObservationTime(new MonitorState(), Now));

        state.Connection = Connection.Live;
        Assert.AreEqual(140d, Presentation.RuntimeOrWaitSeconds(queued, Presentation.ObservationTime(state, Now.AddMinutes(2))));
    }

    [TestMethod]
    public void WindowsBrokerWithoutLoadAveragesOmitsLoad()
    {
        // A Windows broker reports free memory but no load averages.
        var sample = Status(capacity: 4);
        sample.FreeMemoryBytes = 8L * 1024 * 1024 * 1024;
        var state = new MonitorState { Status = sample, Connection = Connection.Live, QueueState = QueueState.Idle };
        Assert.AreEqual("Capacity 0/4 · 0 running · 0 queued · queue idle · 8 GB free", Presentation.StatusLine(state, DateTimeOffset.UtcNow));
    }

    [TestMethod]
    public void UnavailableBannerLabelsLastKnownStateAsNotLive()
    {
        var state = new MonitorState { LastUpdate = Now.AddSeconds(-30), Connection = Connection.Unavailable("connection refused") };
        var banner = Presentation.Banner(state, 49783, Now);
        Assert.AreEqual(Tone.Error, banner.Tone);
        Assert.AreEqual("Broker unavailable: connection refused", banner.Title);
        Assert.Contains("it is not live", banner.Detail!);
        Assert.Contains("30s ago", banner.Detail!);

        state.Connection = Connection.Incompatible("the service on this port is not a Tuna broker");
        Assert.AreEqual("Incompatible service on 127.0.0.1:1234", Presentation.Banner(state, 1234, Now).Title);

        state.Connection = Connection.BrokerError("disk I/O error");
        var error = Presentation.Banner(state, 1234, Now);
        Assert.AreEqual(Tone.Error, error.Tone);
        Assert.StartsWith("disk I/O error", error.Detail!);
    }

    [TestMethod]
    public void LiveBannerNamesBrokerVersionAndWarnings()
    {
        var state = new MonitorState { Connection = Connection.Live, Health = FakeBroker.LiveHealth() };
        Assert.AreEqual(new Banner($"Live · broker {TunaContract.ServiceVersion}", null, Tone.Normal), Presentation.Banner(state, 1, Now));
        state.Status = new BrokerStatus { Recovering = true };
        var banner = Presentation.Banner(state, 1, Now);
        Assert.AreEqual(Tone.Warning, banner.Tone);
        Assert.AreEqual("Recovering; admissions are held.", banner.Detail);
    }

    [TestMethod]
    public void ResourceBlockFollowsLatestEventAndClearsWhenOmitted()
    {
        var state = new MonitorState();
        var initial = Status();
        initial.CpuLoadPercent = 91.4;
        initial.LoadLimitPercent = 80;
        state.Apply(Snapshot(1, status: initial), Now);
        Assert.IsFalse(Presentation.StatusLine(state, DateTimeOffset.UtcNow)!.Contains('%'));

        var queue = new Queue
        {
            HeadBlockedReason = BlockedReason.ResourceCheck,
            HeadResourceBlock = new ResourceBlock
            {
                Check = ResourceBlock.Types.Check.CpuLoad,
                ObservedPercent = 91.4,
                ThresholdPercent = 80,
            },
        };
        state.Apply(new BrokerEvent { EventSeq = 2, QueueChanged = queue }, Now);
        Assert.Contains("Queue head: Waiting for CPU utilization: 91% (limit 80%)", Presentation.StatusLine(state, DateTimeOffset.UtcNow)!);

        initial.HeadBlockedReason = BlockedReason.ResourceCheck;
        state.Apply(new BrokerEvent { EventSeq = 3, StatusChanged = initial }, Now);
        Assert.Contains("Queue head: Waiting for memory/load checks", Presentation.StatusLine(state, DateTimeOffset.UtcNow)!);
    }

    [TestMethod]
    public void QueueStateFollowsLatestStatusOrQueueEvent()
    {
        var state = new MonitorState { Connection = Connection.Live };
        var initial = Status();
        initial.QueueState = QueueState.Idle;
        var snapshot = Snapshot(1, status: initial);
        snapshot.Snapshot.Queue.QueueState = QueueState.Idle;
        state.Apply(snapshot, Now);
        Assert.AreEqual(QueueState.Idle, state.QueueState);
        Assert.Contains("queue idle", Presentation.StatusLine(state, DateTimeOffset.UtcNow)!);

        var blocked = new Queue { QueueState = QueueState.Blocked, HeadBlockedReason = BlockedReason.InsufficientSlots };
        state.Apply(new BrokerEvent { EventSeq = 2, QueueChanged = blocked }, Now);
        Assert.AreEqual(QueueState.Blocked, state.QueueState);
        Assert.Contains("queue blocked", Presentation.StatusLine(state, DateTimeOffset.UtcNow)!);
        Assert.Contains("Queue head: Waiting for capacity", Presentation.StatusLine(state, DateTimeOffset.UtcNow)!);

        var paused = Status(paused: true);
        paused.QueueMode = QueueMode.Paused;
        paused.QueueState = QueueState.Paused;
        paused.HeadBlockedReason = BlockedReason.Paused;
        state.Apply(new BrokerEvent { EventSeq = 3, StatusChanged = paused }, Now);
        Assert.AreEqual(QueueState.Paused, state.QueueState);
        Assert.AreEqual(BlockedReason.Paused, state.HeadBlockedReason);
    }

    [TestMethod]
    public void ControlsConfirmOnlyCancelAndForceStart()
    {
        var queued = JobReference.From(Job("q", JobState.Queued));
        var running = JobReference.From(Job("r", JobState.Running));
        Assert.IsNull(ControlAction.Pause.Confirmation);
        Assert.IsNull(ControlAction.Resume.Confirmation);
        Assert.IsNull(ControlAction.MoveToFront(queued).Confirmation);
        Assert.IsNull(ControlAction.MoveToBack(queued).Confirmation);
        Assert.IsNotNull(ControlAction.ForceStart(queued).Confirmation);
        Assert.Contains("queue position", ControlAction.Cancel(queued).Confirmation!.Message);
        Assert.Contains("cannot be undone", ControlAction.Cancel(running).Confirmation!.Message);
        Assert.AreEqual("Cancel this running job?", ControlAction.Cancel(running).Confirmation!.Title);
        Assert.IsEmpty(ControlAction.JobActions(Job("f", JobState.Finished), []));
        CollectionAssert.AreEqual(new[] { ControlAction.Cancel(running) }, ControlAction.JobActions(Job("r", JobState.Running), []).ToList());
    }

    [TestMethod]
    public void MovesThatWouldNotReorderAreOmitted()
    {
        Job[] queue = [Job("a", JobState.Queued), Job("b", JobState.Queued), Job("c", JobState.Queued)];
        var (a, b, c) = (JobReference.From(queue[0]), JobReference.From(queue[1]), JobReference.From(queue[2]));
        CollectionAssert.AreEqual(
            new[] { ControlAction.MoveToBack(a), ControlAction.ForceStart(a), ControlAction.Cancel(a) },
            ControlAction.JobActions(queue[0], queue).ToList());
        CollectionAssert.AreEqual(
            new[] { ControlAction.MoveToFront(b), ControlAction.MoveToBack(b), ControlAction.ForceStart(b), ControlAction.Cancel(b) },
            ControlAction.JobActions(queue[1], queue).ToList());
        CollectionAssert.AreEqual(
            new[] { ControlAction.MoveToFront(c), ControlAction.ForceStart(c), ControlAction.Cancel(c) },
            ControlAction.JobActions(queue[2], queue).ToList());
        CollectionAssert.AreEqual(
            new[] { ControlAction.ForceStart(a), ControlAction.Cancel(a) },
            ControlAction.JobActions(queue[0], [queue[0]]).ToList());
    }

    [TestMethod]
    public void AvailableJobActionGlyphsAreDistinct()
    {
        Job[] queue = [Job("a", JobState.Queued), Job("b", JobState.Queued), Job("c", JobState.Queued)];
        var actions = ControlAction.JobActions(queue[1], queue);
        Assert.HasCount(actions.Count, actions.Select(action => action.Glyph).Distinct().ToList());
        Assert.AreNotEqual(ControlAction.Pause.Glyph, ControlAction.Resume.Glyph);
    }

    [TestMethod]
    public void MemoryUsesBinaryUnits()
    {
        Assert.AreEqual("512 bytes", Presentation.Bytes(512));
        Assert.AreEqual("1.5 KB", Presentation.Bytes(1536));
        Assert.AreEqual("12.3 GB", Presentation.Bytes((long)(12.3 * 1024 * 1024 * 1024)));
    }

    [TestMethod]
    public void PortComesFromArgumentsThenEnvironmentThenDefault()
    {
        Assert.AreEqual(1234, MonitorOptions.Port(["--port", "1234"], _ => "5678"));
        Assert.AreEqual(5678, MonitorOptions.Port(["--port", "0"], _ => "5678"));
        Assert.AreEqual(5678, MonitorOptions.Port([], _ => "5678"));
        Assert.AreEqual(GrpcBrokerClient.DefaultPort, MonitorOptions.Port([], _ => "70000"));
        Assert.AreEqual(GrpcBrokerClient.DefaultPort, MonitorOptions.Port([], _ => null));
    }
}

[TestClass]
public sealed class IndicatorAndLinkTests
{
    [TestMethod]
    public void IndicatorShowsLongestRunningWorklogOthersAndQueuedBadge()
    {
        var state = new MonitorState { Connection = Connection.Live };
        Assert.AreEqual(new Indicator(TileStyle.Idle, "—", 0, null, QueueLight.Unknown), Presentation.Indicator(state));

        state.Active = [Attributed("a", JobState.Running, worklog: "18"), Attributed("b", JobState.Running), Attributed("c", JobState.Reserved)];
        state.Queue = [Job("q1", JobState.Queued), Job("q2", JobState.Queued)];
        Assert.AreEqual(new Indicator(TileStyle.Running, "#18", 1, "2", QueueLight.Unknown), Presentation.Indicator(state));

        state.Active = [Attributed("b", JobState.Running), Attributed("a", JobState.Running, worklog: "owner/repo#7")];
        Assert.AreEqual("#?", Presentation.Indicator(state).Label);
        state.Active.Reverse();
        Assert.AreEqual("#7", Presentation.Indicator(state).Label);

        state.Connection = Connection.Unavailable("refused");
        Assert.AreEqual(new Indicator(TileStyle.NotLive, "#7", 1, null, QueueLight.Unknown), Presentation.Indicator(state));
        state.Active = [];
        Assert.AreEqual("!", Presentation.Indicator(state).Label);
    }

    [TestMethod]
    public void QueueActionHidesPauseAndResumeDuringMaintenance()
    {
        Assert.IsNull(Presentation.QueueAction(null));
        Assert.AreEqual(ControlAction.Pause, Presentation.QueueAction(new BrokerStatus { QueueMode = QueueMode.Enabled }));
        Assert.AreEqual(ControlAction.Resume, Presentation.QueueAction(new BrokerStatus { QueueMode = QueueMode.Paused }));
        Assert.IsNull(Presentation.QueueAction(new BrokerStatus { QueueMode = QueueMode.Maintenance }));
        Assert.AreEqual(ControlAction.Pause, Presentation.QueueAction(new BrokerStatus { QueueMode = (QueueMode)99 }));
    }

    [TestMethod]
    public void StopLightFollowsExplicitQueueState()
    {
        var state = new MonitorState { Connection = Connection.Live, Status = new BrokerStatus() };
        (QueueState, QueueLight)[] cases =
        [
            (QueueState.Idle, QueueLight.Go), (QueueState.Running, QueueLight.Go), (QueueState.Blocked, QueueLight.Stalled),
            (QueueState.Paused, QueueLight.Stopped), (QueueState.Recovering, QueueLight.Stalled),
            (QueueState.Error, QueueLight.Stalled), (QueueState.Unspecified, QueueLight.Unknown),
            (QueueState.Maintenance, QueueLight.Stopped), ((QueueState)99, QueueLight.Unknown),
        ];
        foreach (var (queueState, light) in cases)
        {
            state.QueueState = queueState;
            Assert.AreEqual(light, Presentation.Indicator(state).Light, queueState.ToString());
        }
        // A blocked head alone is diagnostic; the explicit state decides.
        state.QueueState = QueueState.Running;
        state.HeadBlockedReason = BlockedReason.InsufficientSlots;
        Assert.AreEqual(QueueLight.Go, Presentation.Indicator(state).Light);

        state.QueueState = QueueState.Paused;
        state.Connection = Connection.Unavailable("refused");
        Assert.AreEqual(QueueLight.Unknown, Presentation.Indicator(state).Light);
        state.Connection = Connection.BrokerError("disk I/O error");
        Assert.AreEqual(QueueState.Error, state.CurrentQueueState);
        Assert.AreEqual(QueueLight.Stalled, Presentation.Indicator(state).Light);
        Assert.AreEqual(TileStyle.NotLive, Presentation.Indicator(state).Style);
    }

    [TestMethod]
    public void PathsUnderHomeUseTilde()
    {
        Assert.AreEqual(@"~\src\x", Presentation.HomeRelative(@"C:\Users\me\src\x", @"C:\Users\me"));
        Assert.AreEqual("~", Presentation.HomeRelative(@"C:\Users\me", @"C:\Users\me\"));
        Assert.AreEqual(@"~\x", Presentation.HomeRelative(@"c:\users\ME\x", @"C:\Users\me"));
        Assert.AreEqual(@"C:\Users\meow\x", Presentation.HomeRelative(@"C:\Users\meow\x", @"C:\Users\me"));
        var row = Presentation.Row(Attributed("a", JobState.Running, worklog: "18", cwd: @"C:\Users\me\w"), 2, Now, @"C:\Users\me");
        Assert.AreEqual(@"C:\Users\me\w", row.Cwd);
        Assert.AreEqual(@"~\w", row.CwdDisplay);
        Assert.AreEqual(new WorklogReference(null, 18), row.Worklog);
        Assert.IsFalse(row.Details.Any(detail => detail.Contains(@"C:\Users\me", StringComparison.Ordinal) || detail.Contains("worklog", StringComparison.Ordinal)));
    }

    [TestMethod]
    public void WorklogReferencesAreExplicitOnly()
    {
        Assert.IsNull(WorklogReference.From(Attributed("a", JobState.Running, worklog: "18"))!.Repository);
        Assert.AreEqual(new WorklogReference("o/r", 3), WorklogReference.From(Attributed("a", JobState.Running, worklog: "o/r#3")));
        Assert.AreEqual(new WorklogReference("o/r", 5), WorklogReference.From(Attributed("a", JobState.Running, worklog: "5", repository: "o/r")));
        Assert.IsNull(WorklogReference.From(Attributed("a", JobState.Running, worklog: "release")));
        Assert.IsNull(WorklogReference.From(Attributed("a", JobState.Running)));
        Assert.IsNull(WorklogReference.From(Job("a", JobState.Running)));
        var row = Presentation.Row(Attributed("a", JobState.Running, worklog: "release"), 2, Now, "");
        Assert.IsNull(row.Worklog);
        CollectionAssert.AreEqual(new[] { "worklog release" }, row.Details.ToList());
    }

    [TestMethod]
    public void RecordedAttributionQualifiesWorklogsAndLinksSessions()
    {
        var value = Attributed("a", JobState.Running, worklog: "boumenot/tuna#33", repository: "boumenot/tuna");
        value.Attribution.Branch = "main";
        value.Attribution.CommitSha = new string('a', 40);
        value.Attribution.AgentSession = "22caf59c-ccac-4db8-96ac-9723739b61fb";
        value.Attribution.Extra.Add(AttributionKey.RepositoryHost, "github.com");
        value.Attribution.Extra.Add(AttributionKey.WorklogUrl, "https://github.com/boumenot/tuna/issues/33");
        value.Attribution.Extra.Add(AttributionKey.AiAgent, "github_copilot_app_agent");
        value.Client = new ClientInfo
        {
            Name = "tuna",
            Version = "3.0.0",
            Os = ClientOS.Windows,
            OsVersion = "10.0.26100",
            Architecture = ClientArchitecture.Amd64,
        };
        var row = Presentation.Row(value, 2, Now, "");
        var url = new Uri("https://github.com/boumenot/tuna/issues/33");
        Assert.AreEqual(new WorklogReference("github.com/boumenot/tuna", 33, url), row.Worklog);
        Assert.AreEqual("boumenot/tuna#33", row.Worklog!.QualifiedLabel);
        Assert.AreEqual("#33", row.Worklog.Label);
        CollectionAssert.Contains(row.Details.ToList(), "boumenot/tuna · main · aaaaaaa");
        CollectionAssert.Contains(row.Details.ToList(), "Windows 10.0.26100 · amd64 · tuna 3.0.0");
        Assert.AreEqual(
            new AgentSession("22caf59c-ccac-4db8-96ac-9723739b61fb", new Uri("ghapp://sessions/22caf59c-ccac-4db8-96ac-9723739b61fb")),
            row.Session);

        // A legacy bare number takes the job's repository and host.
        var legacy = Attributed("b", JobState.Running, worklog: "16", repository: "o/r");
        legacy.Attribution.Extra.Add(AttributionKey.RepositoryHost, "ghe.example");
        Assert.AreEqual(
            new WorklogReference("ghe.example/o/r", 16, new Uri("https://ghe.example/o/r/issues/16")),
            WorklogReference.From(legacy));
        // Unsafe recorded URLs and sessions from other agents are not linked.
        var other = Attributed("c", JobState.Running, worklog: "o/r#2");
        other.Attribution.Extra.Add(AttributionKey.WorklogUrl, "javascript:alert(1)");
        other.Attribution.Extra.Add(AttributionKey.AiAgent, "other");
        other.Attribution.AgentSession = "abc";
        Assert.AreEqual(new WorklogReference("o/r", 2), WorklogReference.From(other));
        Assert.AreEqual(new AgentSession("abc", null), AgentSession.From(other));
        Assert.IsNull(Presentation.ClientText(Attributed("d", JobState.Running)));
    }
}

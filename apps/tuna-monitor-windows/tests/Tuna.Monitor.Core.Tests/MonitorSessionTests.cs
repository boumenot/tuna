using System.Diagnostics;
using System.Threading.Channels;
using static Tuna.Monitor.Tests.Fixtures;

namespace Tuna.Monitor.Tests;

[TestClass]
public sealed class MonitorSessionTests
{
    private readonly List<MonitorSession> sessions = [];

    [TestCleanup]
    public async Task StopSessions()
    {
        foreach (var session in this.sessions)
        {
            await session.StopAsync();
        }
    }

    [TestMethod]
    public async Task BecomesLiveFromSnapshotAndLoadsRecentHistory()
    {
        var broker = new FakeBroker();
        broker.SetRecent(3, Job("old", JobState.Finished, forced: true));
        var (session, _) = await this.LiveSession(broker, Snapshot(3, [Job("q", JobState.Queued)]));
        Assert.IsTrue(session.State.IsLive);
        Assert.IsTrue(await Eventually(() => session.State is
        { RecentLoad: RecentHistoryLoad.Available, IsRecentCurrent: true } state
            && state.Recent.Select(job => job.JobId).SequenceEqual(["old"])));
        CollectionAssert.AreEqual(new long[] { 0 }, broker.Watches.ToList());
        Assert.AreEqual(1, broker.HealthChecks);
    }

    [TestMethod]
    public async Task HistoryQueryFailureIsVisibleAndHeartbeatRetriesIt()
    {
        var broker = new FakeBroker();
        broker.FailRecent(new BrokerFailure("unavailable", null, "history unavailable"));
        var (session, stream) = await this.LiveSession(broker, Snapshot(3));
        Assert.IsTrue(await Eventually(() => session.State.RecentLoad == RecentHistoryLoad.Unavailable));
        Assert.Contains("history unavailable", session.State.RecentLoadError!);
        Assert.IsFalse(session.State.IsRecentCurrent);

        broker.SetRecent(3, Job("old", JobState.Finished));
        await stream.WriteAsync(Heartbeat(3));

        Assert.IsTrue(await Eventually(() => session.State is
        { RecentLoad: RecentHistoryLoad.Available, IsRecentCurrent: true } state
            && state.Recent.Select(job => job.JobId).SequenceEqual(["old"])));
    }

    [TestMethod]
    public async Task FinishedEventsAfterHistoryFenceAreInsertedInCompletionOrder()
    {
        var broker = new FakeBroker();
        var old = Job("old", JobState.Finished);
        old.FinishedAt = Google.Protobuf.WellKnownTypes.Timestamp.FromDateTimeOffset(Now.AddSeconds(-1));
        broker.SetRecent(3, old);
        var (session, stream) = await this.LiveSession(broker, Snapshot(3));

        var newer = Job("new", JobState.Finished);
        newer.FinishedAt = Google.Protobuf.WellKnownTypes.Timestamp.FromDateTimeOffset(Now);
        await stream.WriteAsync(JobEvent(4, newer));

        Assert.IsTrue(await Eventually(() => session.State.Recent.Select(job => job.JobId).SequenceEqual(["new", "old"])));
        Assert.IsTrue(session.State.IsRecentCurrent);
    }

    [TestMethod]
    public async Task HistoryAheadOfSnapshotIsNotCurrentUntilStreamReachesFence()
    {
        var broker = new FakeBroker();
        broker.SetRecent(5, Job("old", JobState.Finished));
        var (session, stream) = await this.LiveSession(broker, Snapshot(3));
        Assert.IsTrue(await Eventually(() => session.State.RecentLoad == RecentHistoryLoad.Available));
        Assert.IsFalse(session.State.IsRecentCurrent);

        await stream.WriteAsync(JobEvent(4, Job("q1", JobState.Queued)));
        await stream.WriteAsync(JobEvent(5, Job("q2", JobState.Queued)));

        Assert.IsTrue(await Eventually(() => session.State.IsRecentCurrent));
        CollectionAssert.AreEqual(new[] { "old" }, session.State.Recent.Select(job => job.JobId).ToArray());
    }

    [TestMethod]
    public async Task DeletingRetainedHistoryRefillsTheBoundedPage()
    {
        var broker = new FakeBroker();
        broker.SetRecent(3, Job("old", JobState.Finished));
        var (session, stream) = await this.LiveSession(broker, Snapshot(3));
        Assert.IsTrue(await Eventually(() => session.State.IsRecentCurrent));
        broker.SetRecent(4, Job("replacement", JobState.Finished));

        await stream.WriteAsync(new BrokerEvent { EventSeq = 4, JobDeleted = "old" });

        Assert.IsTrue(await Eventually(() =>
            broker.RecentQueries == 2
            && session.State.IsRecentCurrent
            && session.State.Recent.Select(job => job.JobId).SequenceEqual(["replacement"])));
    }

    [TestMethod]
    public async Task GapRewatchesFromSnapshotWithNotice()
    {
        var broker = new FakeBroker();
        var (session, first) = await this.LiveSession(broker, Snapshot(3));
        var second = broker.OpenStream();
        await first.WriteAsync(JobEvent(5, Job("x", JobState.Queued)));
        Assert.IsTrue(await Eventually(() => broker.Watches.SequenceEqual([0L, 0L])));
        Assert.Contains("Missed broker events", session.State.Notice!);
        await second.WriteAsync(Snapshot(9, [Job("x", JobState.Queued)]));
        Assert.IsTrue(await Eventually(() => session.State is { IsLive: true, LastEventSeq: 9 }));
        Assert.AreEqual(2, broker.HealthChecks);
    }

    [TestMethod]
    public async Task GapIsNeverShownAsLive()
    {
        var broker = new FakeBroker();
        var (session, first) = await this.LiveSession(broker, Snapshot(3));
        broker.OpenStream();
        await first.WriteAsync(JobEvent(5, Job("x", JobState.Queued)));
        Assert.IsTrue(await Eventually(() => broker.Watches.Count == 2));
        Assert.IsFalse(session.State.IsLive);
        Assert.IsFalse(session.State.HasSnapshot);
        Assert.AreEqual(QueueState.Unspecified, session.State.CurrentQueueState);
    }

    [TestMethod]
    public async Task ExpiredReplayRefreshesFromSnapshot()
    {
        var broker = new FakeBroker();
        var (session, first) = await this.LiveSession(broker, Snapshot(3));
        broker.OpenStream();
        first.Complete(new BrokerFailure("outOfRange", "EVENTS_EXPIRED", "expired"));
        Assert.IsTrue(await Eventually(() => broker.Watches.SequenceEqual([0L, 0L])));
        Assert.Contains("Event replay expired", session.State.Notice!);
    }

    [TestMethod]
    public async Task DisconnectResumesAfterLastSequenceKeepingStaleData()
    {
        var broker = new FakeBroker();
        var (session, first) = await this.LiveSession(broker, Snapshot(3, [Job("q", JobState.Queued)]));
        broker.FailHealth(new BrokerFailure("unavailable", null, "connection refused"));
        first.Complete(new BrokerFailure("unavailable", null, "connection refused"));
        Assert.IsTrue(await Eventually(() =>
            session.State.Connection == Connection.Unavailable("cannot connect; is `tuna service` running?")));
        CollectionAssert.AreEqual(new[] { "q" }, MonitorStateTests.Ids(session.State.Queue));

        var resumed = broker.OpenStream();
        broker.SetHealth(FakeBroker.LiveHealth());
        Assert.IsTrue(await Eventually(() => broker.Watches.SequenceEqual([0L, 3L])));
        Assert.IsFalse(session.State.IsLive);
        await resumed.WriteAsync(Heartbeat(3));
        Assert.IsTrue(await Eventually(() => session.State.IsLive));
    }

    [TestMethod]
    public async Task UnknownReplayedEventRequiresFreshSnapshot()
    {
        var broker = new FakeBroker();
        var known = Status();
        known.QueueMode = QueueMode.Enabled;
        var (session, first) = await this.LiveSession(broker, Snapshot(3, status: known));

        var resumed = broker.OpenStream();
        first.Complete(new BrokerFailure("unavailable", null, "disconnected"));
        Assert.IsTrue(await Eventually(() => !session.State.IsLive));
        Assert.IsTrue(await Eventually(() => broker.Watches.SequenceEqual([0L, 3L])));
        Assert.IsGreaterThanOrEqualTo(2, broker.HealthChecks);

        // Field 20 represents an event oneof case unknown to these bindings.
        var future = BrokerEvent.Parser.ParseFrom([0x08, 0x04, 0xa2, 0x01, 0x00]);
        Assert.AreEqual(BrokerEvent.EventOneofCase.None, future.EventCase);
        var refreshed = broker.OpenStream();
        await resumed.WriteAsync(future);
        Assert.IsTrue(await Eventually(() => broker.Watches.SequenceEqual([0L, 3L, 0L])));
        var state = session.State;
        Assert.IsFalse(state.IsLive);
        Assert.AreEqual(0, state.LastEventSeq);
        Assert.IsFalse(state.HasSnapshot);
        Assert.AreEqual(QueueMode.Enabled, state.Status!.QueueMode);
        Assert.Contains("unrecognized", state.Notice!);
        var banner = Presentation.Banner(state, 1, DateTimeOffset.Now);
        Assert.AreEqual(Tone.Error, banner.Tone);
        Assert.Contains("it is not live", banner.Detail!);
        session.Request(ControlAction.Pause);
        Assert.IsEmpty(broker.Performed);
        Assert.IsNotNull(session.State.ControlError);
        var paused = Status();
        paused.QueueMode = QueueMode.Paused;
        await refreshed.WriteAsync(Snapshot(4, status: paused));
        Assert.IsTrue(await Eventually(() => session.State is { IsLive: true, Status.QueueMode: QueueMode.Paused }));
    }

    [TestMethod]
    public async Task UnknownLiveEventImmediatelyInvalidatesCachedState()
    {
        var broker = new FakeBroker();
        var (session, stream) = await this.LiveSession(broker, Snapshot(3));
        var refreshed = broker.OpenStream();
        await stream.WriteAsync(BrokerEvent.Parser.ParseFrom([0x08, 0x04, 0xa2, 0x01, 0x00]));
        Assert.IsTrue(await Eventually(() => broker.Watches.SequenceEqual([0L, 0L])));
        Assert.IsFalse(session.State.IsLive);
        Assert.IsFalse(session.State.HasSnapshot);
        Assert.AreEqual(0, session.State.LastEventSeq);
        await refreshed.WriteAsync(Snapshot(4));
        Assert.IsTrue(await Eventually(() => session.State is { IsLive: true, LastEventSeq: 4 }));
    }

    [TestMethod]
    public async Task EmptyFirstEventRequiresFreshSnapshot()
    {
        var broker = new FakeBroker();
        var stream = broker.OpenStream();
        var refreshed = broker.OpenStream();
        var session = this.Track(new MonitorSession(broker, TimeSpan.FromMilliseconds(20)));
        session.Start();

        await stream.WriteAsync(new BrokerEvent());
        Assert.IsTrue(await Eventually(() => broker.Watches.SequenceEqual([0L, 0L])));
        Assert.IsFalse(session.State.IsLive);
        Assert.IsFalse(session.State.HasSnapshot);
        Assert.AreEqual(0, session.State.LastEventSeq);
        Assert.Contains("unrecognized", session.State.Notice!);
        await refreshed.WriteAsync(Snapshot(1));
        Assert.IsTrue(await Eventually(() => session.State is { IsLive: true, HasSnapshot: true }));
    }

    [TestMethod]
    public async Task UnrecognizedEventRetriesWithReconnectDelay()
    {
        var broker = new FakeBroker();
        var stream = broker.OpenStream();
        broker.OpenStream();
        var session = this.Track(new MonitorSession(broker, TimeSpan.FromMilliseconds(500)));
        session.Start();

        await stream.WriteAsync(new BrokerEvent());
        Assert.IsTrue(await Eventually(() => session.State.Connection == Connection.Unavailable("unrecognized broker event; refreshing")));
        var observed = Stopwatch.StartNew();
        CollectionAssert.AreEqual(new long[] { 0 }, broker.Watches.ToList());
        Assert.IsTrue(await Eventually(() => broker.Watches.SequenceEqual([0L, 0L])));
        Assert.IsGreaterThanOrEqualTo(TimeSpan.FromMilliseconds(350), observed.Elapsed);
        Assert.IsFalse(session.State.IsLive);
    }

    [TestMethod]
    public async Task BrokerWithoutClientProtocolIsIncompatible()
    {
        var health = FakeBroker.LiveHealth();
        health.MinProtocolVersion = TunaContract.ProtocolVersion + 1;
        health.ProtocolVersion = TunaContract.ProtocolVersion + 1;
        var broker = new FakeBroker(health);
        var session = this.Track(new MonitorSession(broker, TimeSpan.FromMilliseconds(20)));
        session.Start();
        Assert.IsTrue(await Eventually(() => session.State.Connection ==
            Connection.Incompatible("the broker's protocol version is not supported by this monitor")));
        Assert.IsEmpty(broker.Watches);
    }

    [TestMethod]
    public async Task InvalidHeartbeatMarksConnectionUnavailable()
    {
        var broker = new FakeBroker();
        var (session, stream) = await this.LiveSession(broker, Snapshot(1));
        var heartbeat = Heartbeat(1, 1_000);
        heartbeat.Heartbeat.HeartbeatInterval.Nanos = 1_000_000_000;
        await stream.WriteAsync(heartbeat);
        Assert.IsTrue(await Eventually(() => session.State.Connection is { Kind: ConnectionKind.Unavailable } connection
            && connection.Message.Contains("invalid heartbeat interval", StringComparison.Ordinal)));
    }

    [TestMethod]
    public async Task FailedBrokerStorageIsAnErrorAndNotWatched()
    {
        var health = FakeBroker.LiveHealth();
        health.Ready = false;
        health.StorageDetail = "disk I/O error";
        var broker = new FakeBroker(health);
        var session = this.Track(new MonitorSession(broker, TimeSpan.FromMilliseconds(20)));
        session.Start();
        Assert.IsTrue(await Eventually(() => session.State.Connection == Connection.BrokerError("disk I/O error")));
        Assert.AreEqual(QueueState.Error, session.State.CurrentQueueState);
        Assert.AreEqual(QueueLight.Stalled, Presentation.Indicator(session.State).Light);
        Assert.IsEmpty(broker.Watches);
        broker.SetHealth(FakeBroker.LiveHealth());
        Assert.IsTrue(await Eventually(() => broker.Watches.SequenceEqual([0L])));
    }

    [TestMethod]
    public async Task IncompatibleServiceIsReportedAndNotWatched()
    {
        var health = FakeBroker.LiveHealth();
        health.ServiceIdentity = "something.else";
        var broker = new FakeBroker(health);
        var session = this.Track(new MonitorSession(broker, TimeSpan.FromMilliseconds(20)));
        session.Start();
        Assert.IsTrue(await Eventually(() => session.State.Connection ==
            Connection.Incompatible("the service on this port is not a Tuna broker")));
        Assert.IsEmpty(broker.Watches);
    }

    [TestMethod]
    public async Task MissingHeartbeatsMarkTheBrokerUnavailable()
    {
        var broker = new FakeBroker();
        var stream = broker.OpenStream();
        var session = this.Track(new MonitorSession(broker, TimeSpan.FromSeconds(60), TimeSpan.FromMilliseconds(200)));
        session.Start();
        await stream.WriteAsync(Snapshot(1));
        Assert.IsTrue(await Eventually(() => session.State.IsLive));
        Assert.IsTrue(await Eventually(() => session.State.Connection is { Kind: ConnectionKind.Unavailable } connection
            && connection.Message.Contains("no heartbeat", StringComparison.Ordinal)));
    }

    [TestMethod]
    public async Task HeartbeatsKeepTheBrokerLive()
    {
        // Session time moves only when the test advances it, so scheduling
        // delays under load cannot expire the deadline; heartbeats spanning
        // several timeouts keep the session live only if each one resets it.
        var time = new ManualTime();
        var broker = new FakeBroker();
        var stream = broker.OpenStream();
        var session = this.Track(new MonitorSession(broker, TimeSpan.FromSeconds(60), TimeSpan.FromMilliseconds(200), time));
        session.Start();
        await stream.WriteAsync(Snapshot(1));
        Assert.IsTrue(await Eventually(() => session.State.IsLive));
        for (var index = 0; index < 8; index++)
        {
            var seen = session.Heartbeats;
            await stream.WriteAsync(Heartbeat(1));
            Assert.IsTrue(await Eventually(() => session.Heartbeats > seen), $"heartbeat {index} was not received");
            time.Advance(TimeSpan.FromMilliseconds(150));
            var reads = time.Reads;
            Assert.IsTrue(await Eventually(() => time.Reads > reads || !session.State.IsLive), "the heartbeat watchdog did not check the deadline");
            Assert.IsTrue(session.State.IsLive, $"heartbeat {index} did not keep the broker live");
        }
        Assert.AreEqual(1, broker.Watches.Count);
        time.Advance(TimeSpan.FromMilliseconds(100));
        Assert.IsTrue(await Eventually(() => session.State.Connection is { Kind: ConnectionKind.Unavailable } connection
            && connection.Message.Contains("no heartbeat", StringComparison.Ordinal)));
    }

    [TestMethod]
    public async Task LiveHeartbeatsRebuildNothingButDateTheLastKnownState()
    {
        var broker = new FakeBroker();
        broker.SetRecent(3, [.. Enumerable.Range(0, MonitorState.RecentFetchLimit).Select(index => Job($"f{index}", JobState.Finished))]);
        var (session, stream) = await this.LiveSession(broker, Snapshot(3, [], [Job("r", JobState.Running)]));
        Assert.IsTrue(await Eventually(() => session.State.IsRecentCurrent));
        // Events are handled in order, so once this heartbeat is applied the
        // snapshot's redraws have all been raised.
        await stream.WriteAsync(Heartbeat(3));
        Assert.IsTrue(await Eventually(() => session.Heartbeats == 1));
        var surface = new CountingSurface(() => session.State);
        var refresh = new MonitorRefresh(surface, () => session.State, MonitorPage.Finished);
        var disconnectedRedraw = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        session.Changed += (_, _) =>
        {
            lock (surface)
            {
                refresh.Changed();
                if (session.State.Connection.Kind == ConnectionKind.Unavailable && surface.All > 0)
                {
                    disconnectedRedraw.TrySetResult();
                }
            }
        };
        var before = session.State.LastUpdate;

        for (var index = 0; index < 20; index++)
        {
            await stream.WriteAsync(Heartbeat(3));
        }
        Assert.IsTrue(await Eventually(() => session.Heartbeats == 21));
        lock (surface)
        {
            Assert.AreEqual(0, surface.All);
            Assert.AreEqual(0, surface.HistoryBuilds);
            Assert.IsEmpty(surface.Pages);
        }
        Assert.AreEqual(before, session.State.LastUpdate);

        stream.Complete();
        await disconnectedRedraw.Task.WaitAsync(TimeSpan.FromSeconds(2));
        Assert.IsGreaterThan(before!.Value, session.State.LastUpdate!.Value);
    }

    [TestMethod]
    public async Task MaintenanceLineFollowsBoundedDrainUntilHolderIsReleased()
    {
        var holder = Attributed("r", JobState.Running, worklog: "boumenot/grobid-rs#31");
        holder.StartedAt = Google.Protobuf.WellKnownTypes.Timestamp.FromDateTimeOffset(Now.AddSeconds(-45));
        var draining = new BrokerStatus
        {
            Capacity = 2,
            Occupied = 1,
            QueueMode = QueueMode.Maintenance,
            UnreleasedReservations = 1,
            MaintenanceDrainDeadline = Google.Protobuf.WellKnownTypes.Timestamp.FromDateTimeOffset(Now.AddMinutes(10)),
        };
        draining.MaintenanceBlockingJobIds.Add("r");
        var (session, stream) = await this.LiveSession(new FakeBroker(), Snapshot(3, [], [holder], draining));
        string? Line() => Presentation.StatusLine(session.State, Now, TimeZoneInfo.Utc);
        Assert.EndsWith("\nMaintenance: draining, waiting on 1 job (grobid-rs#31, 45s); gives up at 00:26", Line()!);

        var released = holder.Clone();
        released.State = JobState.Finished;
        var drained = draining.Clone();
        drained.Occupied = 0;
        drained.UnreleasedReservations = 0;
        drained.MaintenanceBlockingJobIds.Clear();
        drained.MaintenanceQuiescent = true;
        await stream.WriteAsync(JobEvent(4, released));
        await stream.WriteAsync(new BrokerEvent { EventSeq = 5, StatusChanged = drained });

        Assert.IsTrue(await Eventually(() => Line()?.EndsWith("\nMaintenance: drained, ready to upgrade", StringComparison.Ordinal) == true), Line());
        Assert.IsEmpty(session.State.Active);
    }

    [TestMethod]
    public async Task RoutineControlsAreSentImmediately()
    {
        var broker = new FakeBroker();
        var (session, _) = await this.LiveSession(broker, Snapshot(1));
        var queued = JobReference.From(Job("q", JobState.Queued));
        session.Request(ControlAction.Pause);
        session.Request(ControlAction.MoveToFront(queued));
        Assert.IsNull(session.PendingConfirmation);
        Assert.IsTrue(await Eventually(() => broker.Performed.SequenceEqual([ControlAction.Pause, ControlAction.MoveToFront(queued)])));
    }

    [TestMethod]
    public async Task CancelAndForceStartWaitForConfirmation()
    {
        var broker = new FakeBroker();
        var (session, _) = await this.LiveSession(broker, Snapshot(1));
        var queued = JobReference.From(Job("q", JobState.Queued));
        var running = JobReference.From(Job("r", JobState.Running));

        session.Request(ControlAction.ForceStart(queued));
        Assert.AreEqual(ControlAction.ForceStart(queued), session.PendingConfirmation);
        session.DismissPending();
        Assert.IsNull(session.PendingConfirmation);
        session.Request(ControlAction.ForceStart(queued));
        Assert.AreEqual(ControlAction.ForceStart(queued), session.PendingConfirmation);
        session.DismissPending();

        session.Request(ControlAction.Cancel(running));
        Assert.AreEqual(ControlAction.Cancel(running), session.PendingConfirmation);
        await Task.Delay(50);
        Assert.IsEmpty(broker.Performed);

        session.ConfirmPending();
        Assert.IsTrue(await Eventually(() => broker.Performed.SequenceEqual([ControlAction.Cancel(running)])));
    }

    [TestMethod]
    [DataRow(true)]
    [DataRow(false)]
    public async Task ConfirmedOptOutAppliesAcrossJobsOnlyForThatAction(bool forceStart)
    {
        var broker = new FakeBroker();
        var (session, _) = await this.LiveSession(broker, Snapshot(1));
        var first = JobReference.From(Job("first", JobState.Queued));
        var second = JobReference.From(Job("second", JobState.Queued));
        var third = JobReference.From(Job("third", JobState.Queued));
        var initial = forceStart ? ControlAction.ForceStart(first) : ControlAction.Cancel(first);
        var optOut = forceStart ? ControlAction.ForceStart(second) : ControlAction.Cancel(second);
        var next = forceStart ? ControlAction.ForceStart(third) : ControlAction.Cancel(third);
        var other = forceStart ? ControlAction.Cancel(third) : ControlAction.ForceStart(third);

        session.Request(initial);
        Assert.AreEqual(initial, session.PendingConfirmation);
        session.ConfirmPending();

        session.Request(optOut);
        Assert.AreEqual(optOut, session.PendingConfirmation);
        session.ConfirmPending(suppressFuturePrompts: true);

        session.Request(next);
        Assert.IsNull(session.PendingConfirmation);
        session.Request(other);
        Assert.AreEqual(other, session.PendingConfirmation);
        await session.ControlsSettledAsync();
        Assert.IsTrue(broker.Performed.SequenceEqual([initial, optOut, next]));

        var (freshSession, _) = await this.LiveSession(new FakeBroker(), Snapshot(1));
        freshSession.Request(next);
        Assert.AreEqual(next, freshSession.PendingConfirmation);
    }

    [TestMethod]
    public async Task ControlsAreRefusedWhileNotLive()
    {
        var broker = new FakeBroker();
        broker.FailHealth(new BrokerFailure("internal", null, "down"));
        var session = this.Track(new MonitorSession(broker, TimeSpan.FromSeconds(60)));
        session.Start();
        Assert.IsTrue(await Eventually(() => session.State.Connection == Connection.Unavailable("down")));
        session.Request(ControlAction.Pause);
        session.Request(ControlAction.Cancel(JobReference.From(Job("q", JobState.Queued))));
        Assert.IsNull(session.PendingConfirmation);
        Assert.Contains("not live", session.State.ControlError!);
        await Task.Delay(50);
        Assert.IsEmpty(broker.Performed);
    }

    [TestMethod]
    public async Task ConfirmationIsNotSentIfTheBrokerWentAway()
    {
        var broker = new FakeBroker();
        var (session, stream) = await this.LiveSession(broker, Snapshot(1));
        session.Request(ControlAction.Cancel(JobReference.From(Job("q", JobState.Queued))));
        broker.FailHealth(new BrokerFailure("unavailable", null, "down"));
        stream.Complete(new BrokerFailure("unavailable", null, "down"));
        Assert.IsTrue(await Eventually(() => !session.State.IsLive));
        session.ConfirmPending();
        await Task.Delay(50);
        Assert.IsEmpty(broker.Performed);
        Assert.Contains("no longer live", session.State.ControlError!);
    }

    [TestMethod]
    public async Task ControlFailuresAreShown()
    {
        var broker = new FakeBroker();
        broker.FailControls(new BrokerFailure("failedPrecondition", "JOB_NOT_QUEUED", "not queued"));
        var (session, _) = await this.LiveSession(broker, Snapshot(1));
        session.Request(ControlAction.MoveToBack(JobReference.From(Job("q", JobState.Queued))));
        Assert.IsTrue(await Eventually(() => session.State.ControlError == "Move to Back failed: JOB_NOT_QUEUED: not queued"));
        Assert.IsEmpty(session.InFlight);
    }

    [TestMethod]
    public async Task UnreachableBrokerAsksWhetherTheServiceIsRunning()
    {
        var broker = new FakeBroker();
        broker.FailHealth(BrokerFailure.From(new Grpc.Core.RpcException(new Grpc.Core.Status(Grpc.Core.StatusCode.Unavailable, "refused"))));
        var session = this.Track(new MonitorSession(broker, TimeSpan.FromSeconds(60)));
        session.Start();
        Assert.IsTrue(await Eventually(() =>
            session.State.Connection == Connection.Unavailable("cannot connect; is `tuna service` running?")));
        Assert.AreEqual(
            "Broker unavailable: cannot connect; is `tuna service` running?",
            Presentation.Banner(session.State, 49783, DateTimeOffset.Now).Title);
        Assert.AreEqual("No broker state has been received.", Presentation.Banner(session.State, 49783, DateTimeOffset.Now).Detail);
    }

    [TestMethod]
    public async Task AnalyticsRequestsWholeUtcBucketsEndingNow()
    {
        var broker = new FakeBroker();
        var session = this.Track(new MonitorSession(broker));
        var now = DateTimeOffset.FromUnixTimeSeconds((100 * 86_400) + (5 * 3_600) + 1_234);
        await session.LoadAnalyticsAsync(WorkloadWindow.Day, CancellationToken.None, now);
        await session.LoadAnalyticsAsync(WorkloadWindow.Week, CancellationToken.None, now);
        var requests = broker.AnalyticsRequests;
        CollectionAssert.AreEqual(
            new long[] { (100 * 86_400) + (5 * 3_600) - (23 * 3_600), (400 * 21_600) - (27 * 21_600) },
            requests.Select(request => request.From.Seconds).ToArray());
        CollectionAssert.AreEqual(new long[] { 8_659_234, 8_659_234 }, requests.Select(request => request.To.Seconds).ToArray());
        CollectionAssert.AreEqual(new long[] { 3_600, 21_600 }, requests.Select(request => request.Bucket.Seconds).ToArray());
        Assert.IsTrue(requests.All(request => request.IncludeHostCpu));
    }

    [TestMethod]
    public async Task AnalyticsFromAnOlderBrokerIsUnsupported()
    {
        var session = this.Track(new MonitorSession(new FakeBroker()));
        await session.LoadAnalyticsAsync(WorkloadWindow.Day, CancellationToken.None);
        Assert.AreEqual(AnalyticsLoad.Unsupported, session.State.AnalyticsLoad);
        Assert.IsNull(session.State.Analytics);
        Assert.AreEqual(Workload.UnsupportedMessage, Workload.Build(session.State, WorkloadWindow.Day).Message);
    }

    [TestMethod]
    public async Task OutputFromAnOlderBrokerIsUnsupported()
    {
        var broker = new FakeBroker();
        var session = this.Track(new MonitorSession(broker));
        await session.LoadOutputAsync("job-1", CancellationToken.None);
        Assert.AreEqual(OutputLoad.Unsupported, session.State.OutputLoad);
        CollectionAssert.AreEqual(new[] { JobOutput.TailLines }, broker.OutputRequests.Select(request => request.Tail).ToArray());
        var job = new Job { JobId = "job-1", State = JobState.Finished };
        CollectionAssert.AreEqual(
            new[] { "Output not available", "This broker does not record job output" },
            JobOutput.Panel(session.State, job)!.Status.ToArray());
    }

    [TestMethod]
    public async Task FullOutputFollowsPages()
    {
        var broker = new FakeBroker();
        var first = new GetJobOutputResponse { More = true, NextIndex = 1 };
        first.Lines.Add(new OutputLine { Index = 0, Stream = OutputStream.Stdout, Text = "a", Newline = true });
        var second = new GetJobOutputResponse { Summary = new OutputSummary() };
        second.Lines.Add(new OutputLine { Index = 1, Stream = OutputStream.Stderr, Text = "b", Newline = true });
        broker.QueueOutput(first, second);
        var session = this.Track(new MonitorSession(broker));
        var full = await session.FullOutputAsync("job-1", CancellationToken.None);
        CollectionAssert.AreEqual(new[] { "a", "b" }, full.Lines.Select(line => line.Text).ToArray());
        CollectionAssert.AreEqual(new ulong[] { 0, 1 }, broker.OutputRequests.Select(request => request.StartIndex).ToArray());
        Assert.IsTrue(broker.OutputRequests.All(request => request.Limit == JobOutput.PageLimit && request.Tail == 0));
    }

    [TestMethod]
    public async Task FailedRefreshKeepsThePreviousResultForTheSameWindowOnly()
    {
        var broker = new FakeBroker();
        var response = new GetJobAnalyticsResponse { Buckets = { new GetJobAnalyticsResponse.Types.Bucket() } };
        broker.SetAnalytics(response);
        var session = this.Track(new MonitorSession(broker));
        await session.LoadAnalyticsAsync(WorkloadWindow.Day, CancellationToken.None);
        Assert.AreEqual(AnalyticsLoad.Available, session.State.AnalyticsLoad);

        broker.FailAnalytics(new BrokerFailure("unavailable", null, "down"));
        await session.LoadAnalyticsAsync(WorkloadWindow.Day, CancellationToken.None);
        Assert.AreEqual(AnalyticsLoad.Unavailable, session.State.AnalyticsLoad);
        Assert.AreEqual("down", session.State.AnalyticsError);
        Assert.AreEqual(response, session.State.Analytics);
        var page = Workload.Build(session.State, WorkloadWindow.Day);
        Assert.IsNull(page.Message);
        Assert.AreEqual("The last refresh failed (down); showing the previous result.", page.Notes[0]);

        await session.LoadAnalyticsAsync(WorkloadWindow.Week, CancellationToken.None);
        Assert.IsNull(session.State.Analytics);
        Assert.AreEqual("Workload analytics unavailable: down", Workload.Build(session.State, WorkloadWindow.Week).Message);
    }

    private MonitorSession Track(MonitorSession session)
    {
        this.sessions.Add(session);
        return session;
    }

    private async Task<(MonitorSession Session, ChannelWriter<BrokerEvent> Stream)> LiveSession(FakeBroker broker, BrokerEvent snapshot)
    {
        var stream = broker.OpenStream();
        var session = this.Track(new MonitorSession(broker, TimeSpan.FromMilliseconds(20)));
        session.Start();
        await stream.WriteAsync(snapshot);
        Assert.IsTrue(await Eventually(() => session.State.IsLive));
        return (session, stream);
    }
}

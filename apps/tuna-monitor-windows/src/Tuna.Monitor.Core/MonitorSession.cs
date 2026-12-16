using System.Globalization;

namespace Tuna.Monitor;

/// <summary>
/// Keeps the monitor state synchronized with the broker: checks health,
/// follows <c>WatchEvents</c>, resumes after disconnects, refreshes from a
/// snapshot after a replay gap and sends controls, confirming those that
/// require it. All members are thread-safe; <see cref="Changed"/> is raised
/// on an arbitrary thread after the state changes.
/// </summary>
public sealed class MonitorSession : IDisposable
{
    private readonly object gate = new();
    private readonly IBrokerClient client;
    private readonly TimeSpan reconnectDelay;
    private readonly TimeSpan minimumHeartbeatTimeout;
    private readonly TimeProvider time;
    private readonly long started;
    private readonly MonitorState state;
    private readonly HashSet<ControlAction> inFlight = [];
    private int analyticsGeneration;
    private int outputGeneration;
    private CancellationTokenSource? cancellation;
    private Task? task;
    private Task lastControl = Task.CompletedTask;
    private ControlAction? pendingConfirmation;
    private TimeSpan lastMessage;
    private TimeSpan heartbeatInterval = TimeSpan.Zero;
    private TimeSpan? timedOut;
    private DateTimeOffset? heartbeatAt;
    private int heartbeats;

    public MonitorSession(IBrokerClient client, TimeSpan? reconnectDelay = null, TimeSpan? minimumHeartbeatTimeout = null)
        : this(client, new MonitorState(), reconnectDelay, minimumHeartbeatTimeout, TimeProvider.System)
    {
    }

    /// <summary>A session whose heartbeat deadline is measured by <paramref name="time"/>.</summary>
    internal MonitorSession(IBrokerClient client, TimeSpan? reconnectDelay, TimeSpan? minimumHeartbeatTimeout, TimeProvider time)
        : this(client, new MonitorState(), reconnectDelay, minimumHeartbeatTimeout, time)
    {
    }

    private MonitorSession(IBrokerClient client, MonitorState state, TimeSpan? reconnectDelay, TimeSpan? minimumHeartbeatTimeout, TimeProvider time)
    {
        ArgumentNullException.ThrowIfNull(client);
        ArgumentNullException.ThrowIfNull(time);
        this.client = client;
        this.state = state;
        this.reconnectDelay = reconnectDelay ?? TimeSpan.FromSeconds(2);
        this.minimumHeartbeatTimeout = minimumHeartbeatTimeout ?? TimeSpan.FromSeconds(15);
        this.time = time;
        this.started = time.GetTimestamp();
    }

    private TimeSpan Elapsed => this.time.GetElapsedTime(this.started);

    /// <summary>
    /// A session that shows <paramref name="state"/> without contacting a
    /// broker, for fixture renders; it is never started, so its state does
    /// not change.
    /// </summary>
    public static MonitorSession Showing(MonitorState state)
    {
        ArgumentNullException.ThrowIfNull(state);
        return new MonitorSession(new UnavailableBrokerClient("fixture render"), state.Clone(), null, null, TimeProvider.System);
    }

    public event EventHandler? Changed;

    /// <summary>A copy of the current state.</summary>
    public MonitorState State
    {
        get
        {
            lock (this.gate)
            {
                return this.state.Clone();
            }
        }
    }

    /// <summary>A control waiting for the user's confirmation; nothing is sent until <see cref="ConfirmPending"/>.</summary>
    public ControlAction? PendingConfirmation
    {
        get
        {
            lock (this.gate)
            {
                return this.pendingConfirmation;
            }
        }
    }

    /// <summary>Controls sent and not yet answered.</summary>
    public IReadOnlySet<ControlAction> InFlight
    {
        get
        {
            lock (this.gate)
            {
                return this.inFlight.ToHashSet();
            }
        }
    }

    public void Start()
    {
        lock (this.gate)
        {
            if (this.task is not null)
            {
                return;
            }
            this.cancellation = new CancellationTokenSource();
            var token = this.cancellation.Token;
            this.task = Task.Run(() => this.RunAsync(token), CancellationToken.None);
        }
    }

    /// <summary>Stops the connection loop and waits for it to finish.</summary>
    public async Task StopAsync()
    {
        Task? running;
        lock (this.gate)
        {
            this.cancellation?.Cancel();
            running = this.task;
            this.task = null;
        }
        if (running is not null)
        {
            await running.ConfigureAwait(false);
        }
        lock (this.gate)
        {
            this.cancellation?.Dispose();
            this.cancellation = null;
        }
    }

    public void Dispose()
    {
        lock (this.gate)
        {
            this.cancellation?.Cancel();
        }
    }

    // Controls

    /// <summary>
    /// Sends a routine control at once; a cancellation or force-start waits
    /// for <see cref="ConfirmPending"/>.
    /// </summary>
    public void Request(ControlAction action)
    {
        ArgumentNullException.ThrowIfNull(action);
        lock (this.gate)
        {
            if (!this.state.IsLive)
            {
                this.state.ControlError = $"The broker is not live; {action.Name} was not sent.";
            }
            else if (action.Confirmation is not null)
            {
                this.pendingConfirmation = action;
            }
            else
            {
                this.SendLocked(action);
            }
        }
        this.OnChanged();
    }

    public void ConfirmPending()
    {
        lock (this.gate)
        {
            if (this.pendingConfirmation is not { } action)
            {
                return;
            }
            this.pendingConfirmation = null;
            if (!this.state.IsLive)
            {
                this.state.ControlError = $"The broker is no longer live; {action.Name} was not sent.";
            }
            else
            {
                this.SendLocked(action);
            }
        }
        this.OnChanged();
    }

    public void DismissPending()
    {
        lock (this.gate)
        {
            this.pendingConfirmation = null;
        }
        this.OnChanged();
    }

    /// <summary>Waits until every control sent so far has been answered.</summary>
    public Task ControlsSettledAsync()
    {
        lock (this.gate)
        {
            return this.lastControl;
        }
    }

    // Each control waits for the previous one so the broker receives them in
    // the order they were requested.
    private void SendLocked(ControlAction action)
    {
        this.state.ControlError = null;
        this.inFlight.Add(action);
        var previous = this.lastControl;
        this.lastControl = Task.Run(async () =>
        {
            await previous.ConfigureAwait(false);
            string? error = null;
            try
            {
                await this.client.PerformAsync(action, CancellationToken.None).ConfigureAwait(false);
            }
            catch (Exception failure)
            {
                error = $"{action.Name} failed: {BrokerFailure.From(failure)}";
            }
            lock (this.gate)
            {
                this.inFlight.Remove(action);
                if (error is not null)
                {
                    this.state.ControlError = error;
                }
            }
            this.OnChanged();
        });
    }

    // Connection loop

    private enum RestartKind
    {
        Gap,
        StreamEnded,
        HeartbeatTimeout,
        InvalidHeartbeat,
        UnrecognizedEvent,
    }

    private sealed class RestartException(RestartKind kind, TimeSpan timeout = default) : Exception(kind.ToString())
    {
        public RestartKind Kind { get; } = kind;

        public TimeSpan Timeout { get; } = timeout;
    }

    private async Task RunAsync(CancellationToken cancellationToken)
    {
        while (!cancellationToken.IsCancellationRequested)
        {
            try
            {
                var health = await this.client.HealthAsync(cancellationToken).ConfigureAwait(false);
                string? incompatible = null;
                try
                {
                    TunaContract.CheckService(health);
                }
                catch (Exception error) when (error is not OperationCanceledException)
                {
                    incompatible = Describe(error);
                }
                if (incompatible is not null)
                {
                    this.Mutate(state => state.Connection = Connection.Incompatible(incompatible));
                    await Task.Delay(this.reconnectDelay, cancellationToken).ConfigureAwait(false);
                    continue;
                }
                this.Mutate(state => state.Health = health);
                if (health.HasStorageDetail)
                {
                    // Failed storage is sticky until the broker restarts and it
                    // cannot stream events, so poll health instead.
                    this.Mutate(state => state.Connection = Connection.BrokerError(health.StorageDetail));
                    await Task.Delay(this.reconnectDelay, cancellationToken).ConfigureAwait(false);
                    continue;
                }
                await this.WatchAsync(cancellationToken).ConfigureAwait(false);
                throw new RestartException(RestartKind.StreamEnded);
            }
            catch (Exception error)
            {
                if (cancellationToken.IsCancellationRequested)
                {
                    return;
                }
                if (error is RestartException restart)
                {
                    switch (restart.Kind)
                    {
                        case RestartKind.Gap:
                            this.Mutate(state =>
                            {
                                state.RequireSnapshot("Missed broker events; refreshed from a new snapshot.");
                                state.Connection = Connection.Unavailable("missed events; refreshing");
                            });
                            continue;
                        case RestartKind.StreamEnded:
                            this.MarkUnavailable("the broker closed the event stream");
                            break;
                        case RestartKind.HeartbeatTimeout:
                            this.MarkUnavailable($"no heartbeat from the broker for {Seconds(restart.Timeout)}");
                            break;
                        case RestartKind.InvalidHeartbeat:
                            this.MarkUnavailable("the broker sent an invalid heartbeat interval");
                            break;
                        case RestartKind.UnrecognizedEvent:
                            break;
                    }
                }
                else if (error is BrokerFailure { IsEventsExpired: true })
                {
                    this.Mutate(state =>
                    {
                        state.RequireSnapshot(
                            "Event replay expired; refreshed from a new snapshot. Intermediate changes are not shown.");
                        state.Connection = Connection.Unavailable("event replay expired; refreshing");
                    });
                    continue;
                }
                else
                {
                    var failure = BrokerFailure.From(error);
                    this.MarkUnavailable(failure.Code == "unavailable" && failure.Reason is null
                        ? "cannot connect; is `tuna service` running?"
                        : failure.ToString());
                }
            }
            try
            {
                await Task.Delay(this.reconnectDelay, cancellationToken).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                return;
            }
        }
    }

    private void MarkUnavailable(string message) =>
        this.Mutate(state => state.Connection = Connection.Unavailable(message));

    private async Task WatchAsync(CancellationToken cancellationToken)
    {
        long after;
        lock (this.gate)
        {
            after = this.state.LastEventSeq;
            this.lastMessage = this.Elapsed;
            this.timedOut = null;
        }
        using var watch = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        var watchdog = Task.Run(async () =>
        {
            while (!watch.IsCancellationRequested)
            {
                try
                {
                    await Task.Delay(100, watch.Token).ConfigureAwait(false);
                }
                catch (OperationCanceledException)
                {
                    return;
                }
                lock (this.gate)
                {
                    var timeout = this.HeartbeatTimeout;
                    if (this.Elapsed - this.lastMessage > timeout)
                    {
                        this.timedOut = timeout;
                    }
                }
                if (this.TimedOut is not null)
                {
                    await watch.CancelAsync().ConfigureAwait(false);
                    return;
                }
            }
        }, CancellationToken.None);
        try
        {
            await foreach (var brokerEvent in this.client.EventsAsync(after, watch.Token).WithCancellation(watch.Token).ConfigureAwait(false))
            {
                await this.ReceiveAsync(brokerEvent, watch.Token).ConfigureAwait(false);
            }
        }
        catch (Exception) when (this.TimedOut is { } timeout && !cancellationToken.IsCancellationRequested)
        {
            throw new RestartException(RestartKind.HeartbeatTimeout, timeout);
        }
        finally
        {
            await watch.CancelAsync().ConfigureAwait(false);
            await watchdog.ConfigureAwait(false);
        }
        if (this.TimedOut is { } expired && !cancellationToken.IsCancellationRequested)
        {
            throw new RestartException(RestartKind.HeartbeatTimeout, expired);
        }
        cancellationToken.ThrowIfCancellationRequested();
    }

    private TimeSpan? TimedOut
    {
        get
        {
            lock (this.gate)
            {
                return this.timedOut;
            }
        }
    }

    private async Task ReceiveAsync(BrokerEvent brokerEvent, CancellationToken cancellationToken)
    {
        lock (this.gate)
        {
            this.lastMessage = this.Elapsed;
        }
        if (brokerEvent.EventCase == BrokerEvent.EventOneofCase.Heartbeat
            && brokerEvent.Heartbeat.HeartbeatInterval is { } interval)
        {
            if (interval.Seconds < 0 || interval.Seconds > 315_576_000_000 || interval.Nanos < 0 || interval.Nanos >= 1_000_000_000)
            {
                throw new RestartException(RestartKind.InvalidHeartbeat);
            }
            if (interval.Seconds > 0 || interval.Nanos > 0)
            {
                lock (this.gate)
                {
                    this.heartbeatInterval = interval.Seconds >= TimeSpan.MaxValue.TotalSeconds / 4
                        ? TimeSpan.MaxValue / 4
                        : TimeSpan.FromSeconds(interval.Seconds) + TimeSpan.FromTicks(interval.Nanos / 100);
                }
            }
        }
        var wasSnapshot = brokerEvent.EventCase == BrokerEvent.EventOneofCase.Snapshot;
        var isHeartbeat = brokerEvent.EventCase == BrokerEvent.EventOneofCase.Heartbeat;
        bool refreshDeletedHistory;
        bool retryUnavailableHistory;
        ApplyResult result;
        lock (this.gate)
        {
            refreshDeletedHistory = brokerEvent.EventCase == BrokerEvent.EventOneofCase.JobDeleted
                && brokerEvent.EventSeq > this.state.RecentSnapshotSeq
                && this.state.Recent.Any(job => job.JobId == brokerEvent.JobDeleted);
            retryUnavailableHistory = isHeartbeat && this.state.RecentLoad == RecentHistoryLoad.Unavailable;
            var now = DateTimeOffset.Now;
            result = this.state.Apply(brokerEvent, now);
            if (isHeartbeat && result == ApplyResult.Applied)
            {
                this.heartbeatAt = now;
                this.heartbeats++;
            }
            if (result == ApplyResult.Unrecognized)
            {
                this.state.RequireSnapshot("Received an unrecognized broker event; refreshing from a new snapshot.");
                this.state.Connection = Connection.Unavailable("unrecognized broker event; refreshing");
                this.KeepHeartbeatTime();
            }
        }
        switch (result)
        {
            case ApplyResult.Gap:
                throw new RestartException(RestartKind.Gap);
            case ApplyResult.Unrecognized:
                this.OnChanged();
                throw new RestartException(RestartKind.UnrecognizedEvent);
        }
        if (wasSnapshot || refreshDeletedHistory || retryUnavailableHistory)
        {
            await this.RefreshRecentAsync(cancellationToken).ConfigureAwait(false);
        }
        else if (isHeartbeat)
        {
            // A heartbeat while live changes nothing shown, so it raises no Changed.
            lock (this.gate)
            {
                if (this.state.IsLive)
                {
                    return;
                }
            }
        }
        this.Mutate(state =>
        {
            if (!state.IsLive)
            {
                state.Connection = Connection.Live;
            }
        });
    }

    private async Task RefreshRecentAsync(CancellationToken cancellationToken)
    {
        this.Mutate(state =>
        {
            state.RecentLoad = RecentHistoryLoad.Loading;
            state.RecentLoadError = null;
        });
        try
        {
            var page = await this.client.RecentFinishedJobsAsync(MonitorState.RecentFetchLimit, cancellationToken).ConfigureAwait(false);
            this.Mutate(state => state.SetRecent(page));
        }
        catch (Exception error) when (error is not OperationCanceledException || !cancellationToken.IsCancellationRequested)
        {
            var failure = BrokerFailure.From(error);
            this.Mutate(state => state.SetRecentUnavailable(failure.ToString()));
        }
    }

    /// <summary>
    /// Queries analytics for <paramref name="window"/> ending now. A newer
    /// request supersedes an older one; a failed refresh keeps the previous
    /// result for the same window and reports the failure.
    /// </summary>
    public async Task LoadAnalyticsAsync(WorkloadWindow window, CancellationToken cancellationToken, DateTimeOffset? now = null)
    {
        int generation;
        lock (this.gate)
        {
            generation = ++this.analyticsGeneration;
        }
        this.Mutate(state =>
        {
            if (state.AnalyticsWindow != window)
            {
                state.Analytics = null;
                state.AnalyticsWindow = window;
            }
            if (state.Analytics is null)
            {
                state.AnalyticsLoad = AnalyticsLoad.Loading;
                state.AnalyticsError = null;
            }
        });
        try
        {
            var response = await this.client.JobAnalyticsAsync(Workload.Request(window, now ?? DateTimeOffset.UtcNow), cancellationToken).ConfigureAwait(false);
            this.MutateIfCurrent(generation, state =>
            {
                state.Analytics = response;
                state.AnalyticsLoad = AnalyticsLoad.Available;
                state.AnalyticsError = null;
            });
        }
        catch (Exception error) when (error is not OperationCanceledException || !cancellationToken.IsCancellationRequested)
        {
            var failure = BrokerFailure.From(error);
            this.MutateIfCurrent(generation, state =>
            {
                if (failure.Code == "unimplemented")
                {
                    state.Analytics = null;
                    state.AnalyticsLoad = AnalyticsLoad.Unsupported;
                    state.AnalyticsError = null;
                }
                else
                {
                    state.AnalyticsLoad = AnalyticsLoad.Unavailable;
                    state.AnalyticsError = failure.ToString();
                }
            });
        }
    }

    /// <summary>
    /// Loads the selected finished job's output tail. Selecting another job
    /// supersedes an older request.
    /// </summary>
    public async Task LoadOutputAsync(string jobId, CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(jobId);
        int generation;
        lock (this.gate)
        {
            generation = ++this.outputGeneration;
        }
        this.Mutate(state =>
        {
            if (state.OutputJobId != jobId)
            {
                state.OutputJobId = jobId;
                state.Output = null;
            }
            if (state.Output is null)
            {
                state.OutputLoad = OutputLoad.Loading;
                state.OutputError = null;
            }
        });
        try
        {
            var request = new GetJobOutputRequest { JobId = jobId, Tail = JobOutput.TailLines };
            var response = await this.client.JobOutputAsync(request, cancellationToken).ConfigureAwait(false);
            this.MutateIfOutputCurrent(generation, state =>
            {
                state.Output = response;
                state.OutputLoad = OutputLoad.Available;
                state.OutputError = null;
            });
        }
        catch (Exception error) when (error is not OperationCanceledException || !cancellationToken.IsCancellationRequested)
        {
            var failure = BrokerFailure.From(error);
            this.MutateIfOutputCurrent(generation, state =>
            {
                if (failure.Code == "unimplemented")
                {
                    state.Output = null;
                    state.OutputLoad = OutputLoad.Unsupported;
                    state.OutputError = null;
                }
                else
                {
                    state.OutputLoad = OutputLoad.Unavailable;
                    state.OutputError = failure.ToString();
                }
            });
        }
    }

    /// <summary>All of a job's retained output, page by page, for the viewer.</summary>
    public async Task<FullOutput> FullOutputAsync(string jobId, CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(jobId);
        var request = new GetJobOutputRequest { JobId = jobId, Limit = JobOutput.PageLimit };
        var lines = new List<OutputLine>();
        while (true)
        {
            cancellationToken.ThrowIfCancellationRequested();
            var response = await this.client.JobOutputAsync(request, cancellationToken).ConfigureAwait(false);
            lines.AddRange(response.Lines);
            if (!response.More || response.NextIndex <= request.StartIndex)
            {
                return new FullOutput(response.Summary, lines);
            }
            request = new GetJobOutputRequest { JobId = jobId, Limit = JobOutput.PageLimit, StartIndex = response.NextIndex };
        }
    }

    private void MutateIfOutputCurrent(int generation, Action<MonitorState> change)
    {
        lock (this.gate)
        {
            if (generation != this.outputGeneration)
            {
                return;
            }
            change(this.state);
        }
        this.OnChanged();
    }

    private void MutateIfCurrent(int generation, Action<MonitorState> change)
    {
        lock (this.gate)
        {
            if (generation != this.analyticsGeneration)
            {
                return;
            }
            change(this.state);
        }
        this.OnChanged();
    }

    /// <summary>Three missed broker heartbeats, but never less than the minimum.</summary>
    private TimeSpan HeartbeatTimeout =>
        this.heartbeatInterval > TimeSpan.MaxValue / 4
            ? TimeSpan.MaxValue / 4
            : TimeSpan.FromTicks(Math.Max(this.minimumHeartbeatTimeout.Ticks, this.heartbeatInterval.Ticks * 3));

    /// <summary>Heartbeats applied, for tests that must know one was received without a Changed.</summary>
    internal int Heartbeats
    {
        get
        {
            lock (this.gate)
            {
                return this.heartbeats;
            }
        }
    }

    private void Mutate(Action<MonitorState> change)
    {
        lock (this.gate)
        {
            change(this.state);
            this.KeepHeartbeatTime();
        }
        this.OnChanged();
    }

    /// <summary>
    /// Once the connection is lost, the last heartbeat becomes the last
    /// update, so the age of the last known state counts from it.
    /// </summary>
    private void KeepHeartbeatTime()
    {
        if (!this.state.IsLive && this.heartbeatAt is { } at)
        {
            if (this.state.LastUpdate is not { } last || at > last)
            {
                this.state.LastUpdate = at;
            }
            this.heartbeatAt = null;
        }
    }

    private void OnChanged() => this.Changed?.Invoke(this, EventArgs.Empty);

    private static string Seconds(TimeSpan timeout) =>
        string.Create(CultureInfo.InvariantCulture, $"{timeout.TotalSeconds:0.###}s");

    private static string Describe(Exception error) => (error as ServiceCompatibilityException)?.Error switch
    {
        ServiceCompatibilityError.IdentityMismatch => "the service on this port is not a Tuna broker",
        ServiceCompatibilityError.IncompatibleVersion => "the broker's protocol version is not supported by this monitor",
        ServiceCompatibilityError.MissingProtocolVersion => "the broker did not report its protocol version",
        ServiceCompatibilityError.NotLive => "the broker reports that it is not live",
        _ => BrokerFailure.From(error).ToString(),
    };
}

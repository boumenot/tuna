namespace Tuna.Monitor;

public enum ConnectionKind
{
    /// <summary>Establishing (or re-establishing) the connection.</summary>
    Connecting,

    /// <summary>Health was checked and the event stream is delivering updates.</summary>
    Live,

    /// <summary>The broker could not be reached or the stream failed.</summary>
    Unavailable,

    /// <summary>Something answered that is not a compatible Tuna broker.</summary>
    Incompatible,

    /// <summary>
    /// The broker is running but its durable state failed, so it holds every
    /// admission and cannot stream events until it is restarted.
    /// </summary>
    BrokerError,
}

public sealed record Connection(ConnectionKind Kind, string Message = "")
{
    public static readonly Connection Connecting = new(ConnectionKind.Connecting);
    public static readonly Connection Live = new(ConnectionKind.Live);

    public static Connection Unavailable(string message) => new(ConnectionKind.Unavailable, message);

    public static Connection Incompatible(string message) => new(ConnectionKind.Incompatible, message);

    public static Connection BrokerError(string message) => new(ConnectionKind.BrokerError, message);
}

public enum AnalyticsLoad
{
    Idle,
    Loading,
    Available,

    /// <summary>The broker predates GetJobAnalytics.</summary>
    Unsupported,
    Unavailable,
}

public enum ApplyResult
{
    Applied,

    /// <summary>Already reflected; ignored.</summary>
    Duplicate,

    /// <summary>One or more events are missing; state must be refreshed from a snapshot.</summary>
    Gap,

    /// <summary>The event is empty or uses a oneof case this monitor does not understand.</summary>
    Unrecognized,
}

/// <summary>
/// The monitor's last known broker state. Everything except
/// <see cref="Connection"/> describes past observations; only a live
/// connection means it is currently being kept up to date.
/// </summary>
public sealed class MonitorState
{
    public const int RecentFetchLimit = 50;

    public Connection Connection { get; set; } = Connection.Connecting;

    public Health? Health { get; set; }

    public BrokerStatus? Status { get; set; }

    /// <summary>Queue order, head first.</summary>
    public List<Job> Queue { get; set; } = [];

    public BlockedReason HeadBlockedReason { get; set; }
    public ResourceBlock? HeadResourceBlock { get; set; }

    /// <summary>
    /// The broker's operational queue state, from whichever status or queue
    /// event arrived last; both carry the state at their commit.
    /// </summary>
    public QueueState QueueState { get; set; }

    /// <summary>Reserved, running and finishing jobs.</summary>
    public List<Job> Active { get; set; } = [];

    /// <summary>Retained finished jobs, newest first.</summary>
    public List<Job> Recent { get; set; } = [];

    public RecentHistoryLoad RecentLoad { get; set; } = RecentHistoryLoad.Loading;

    public string? RecentLoadError { get; set; }

    /// <summary>The event sequence atomically observed with <see cref="Recent"/>.</summary>
    public long RecentSnapshotSeq { get; set; }

    /// <summary>Whether the finished-history page is caught up with the live event stream.</summary>
    public bool IsRecentCurrent =>
        this.IsLive
        && this.HasSnapshot
        && this.RecentLoad == RecentHistoryLoad.Available
        && this.LastEventSeq >= this.RecentSnapshotSeq;

    /// <summary>The last broker event sequence reflected; 0 before the first snapshot.</summary>
    public long LastEventSeq { get; set; }

    /// <summary>
    /// When the state was last known to be current: the last applied event,
    /// or, once the connection is lost, the last heartbeat if it was later.
    /// Heartbeats while live leave it unchanged so they cause no redraw.
    /// </summary>
    public DateTimeOffset? LastUpdate { get; set; }

    /// <summary>Whether a snapshot has been applied since the cursor was last reset.</summary>
    public bool HasSnapshot { get; set; }

    /// <summary>Set when the state was rebuilt after missing events.</summary>
    public string? Notice { get; set; }

    /// <summary>The most recent failed control, until the next control is sent.</summary>
    public string? ControlError { get; set; }

    /// <summary>The last workload analytics result, kept across failed refreshes.</summary>
    public GetJobAnalyticsResponse? Analytics { get; set; }

    /// <summary>The window <see cref="Analytics"/> describes.</summary>
    public WorkloadWindow? AnalyticsWindow { get; set; }

    public AnalyticsLoad AnalyticsLoad { get; set; } = AnalyticsLoad.Idle;

    public string? AnalyticsError { get; set; }

    /// <summary>The selected finished job whose output tail <see cref="Output"/> holds.</summary>
    public string? OutputJobId { get; set; }

    /// <summary>The last output tail for <see cref="OutputJobId"/>.</summary>
    public GetJobOutputResponse? Output { get; set; }

    public OutputLoad OutputLoad { get; set; } = OutputLoad.Idle;

    public string? OutputError { get; set; }

    public bool IsLive => this.Connection.Kind == ConnectionKind.Live;

    /// <summary>
    /// The queue state to show now: the broker's own while live,
    /// <see cref="QueueState.Error"/> when it reports failed storage and
    /// unspecified (unknown) otherwise.
    /// </summary>
    public QueueState CurrentQueueState => this.Connection.Kind switch
    {
        ConnectionKind.Live => this.QueueState,
        ConnectionKind.BrokerError => QueueState.Error,
        _ => QueueState.Unspecified,
    };

    // The broker does not emit status_changed for every reservation, start
    // or finish, so counts come from the event-maintained queue and active
    // jobs rather than from the last BrokerStatus.
    public int QueuedCount => this.Queue.Count;

    public int RunningCount => this.Active.Count(job => job.State == JobState.Running);

    /// <summary>Capacity held by reserved, running and finishing jobs.</summary>
    public uint Occupied => this.Active.Aggregate(0u, (sum, job) => sum + Presentation.HeldWeight(job));

    public MonitorState Clone() => new()
    {
        Connection = this.Connection,
        Health = this.Health,
        Status = this.Status,
        Queue = [.. this.Queue],
        HeadBlockedReason = this.HeadBlockedReason,
        HeadResourceBlock = this.HeadResourceBlock,
        QueueState = this.QueueState,
        Active = [.. this.Active],
        Recent = [.. this.Recent],
        RecentLoad = this.RecentLoad,
        RecentLoadError = this.RecentLoadError,
        RecentSnapshotSeq = this.RecentSnapshotSeq,
        LastEventSeq = this.LastEventSeq,
        LastUpdate = this.LastUpdate,
        HasSnapshot = this.HasSnapshot,
        Notice = this.Notice,
        ControlError = this.ControlError,
        Analytics = this.Analytics,
        AnalyticsWindow = this.AnalyticsWindow,
        AnalyticsLoad = this.AnalyticsLoad,
        AnalyticsError = this.AnalyticsError,
        OutputJobId = this.OutputJobId,
        Output = this.Output,
        OutputLoad = this.OutputLoad,
        OutputError = this.OutputError,
    };

    /// <summary>
    /// Applies one event from WatchEvents. Sequence checks are repeated here
    /// so a missing event is never silently skipped.
    /// </summary>
    public ApplyResult Apply(BrokerEvent brokerEvent, DateTimeOffset time)
    {
        ArgumentNullException.ThrowIfNull(brokerEvent);
        switch (brokerEvent.EventCase)
        {
            case BrokerEvent.EventOneofCase.Snapshot:
                var snapshot = brokerEvent.Snapshot;
                this.Status = snapshot.Status;
                this.Queue = [.. snapshot.Queue?.Jobs ?? []];
                this.HeadBlockedReason = snapshot.Queue?.HeadBlockedReason ?? BlockedReason.Unspecified;
                this.HeadResourceBlock = snapshot.Queue?.HeadResourceBlock;
                this.QueueState = snapshot.Queue?.QueueState ?? QueueState.Unspecified;
                this.Active = SortedActive(snapshot.ActiveJobs);
                this.LastEventSeq = brokerEvent.EventSeq;
                this.LastUpdate = time;
                this.HasSnapshot = true;
                this.RecentLoad = RecentHistoryLoad.Loading;
                this.RecentLoadError = null;
                return ApplyResult.Applied;
            case BrokerEvent.EventOneofCase.Heartbeat:
                if (!this.HasSnapshot || brokerEvent.EventSeq > this.LastEventSeq)
                {
                    return ApplyResult.Gap;
                }
                return ApplyResult.Applied;
            case BrokerEvent.EventOneofCase.None:
                return ApplyResult.Unrecognized;
        }
        if (!this.HasSnapshot)
        {
            return ApplyResult.Gap;
        }
        if (brokerEvent.EventSeq <= this.LastEventSeq)
        {
            return ApplyResult.Duplicate;
        }
        if (brokerEvent.EventSeq != this.LastEventSeq + 1)
        {
            return ApplyResult.Gap;
        }
        switch (brokerEvent.EventCase)
        {
            case BrokerEvent.EventOneofCase.JobChanged:
                this.Update(brokerEvent.JobChanged, brokerEvent.EventSeq);
                break;
            case BrokerEvent.EventOneofCase.QueueChanged:
                var queue = brokerEvent.QueueChanged;
                this.Queue = [.. queue.Jobs];
                this.HeadBlockedReason = queue.HeadBlockedReason;
                this.HeadResourceBlock = queue.HeadResourceBlock;
                this.QueueState = queue.QueueState;
                var queued = queue.Jobs.Select(job => job.JobId).ToHashSet();
                this.Active.RemoveAll(job => queued.Contains(job.JobId));
                break;
            case BrokerEvent.EventOneofCase.StatusChanged:
                var status = brokerEvent.StatusChanged;
                this.Status = status;
                this.HeadBlockedReason = status.HeadBlockedReason;
                this.HeadResourceBlock = status.HeadResourceBlock;
                this.QueueState = status.QueueState;
                break;
            case BrokerEvent.EventOneofCase.JobDeleted:
                this.Remove(brokerEvent.JobDeleted, brokerEvent.EventSeq);
                break;
        }
        this.LastEventSeq = brokerEvent.EventSeq;
        this.LastUpdate = time;
        return ApplyResult.Applied;
    }

    /// <summary>
    /// Forgets the event position so the next watch starts from a snapshot.
    /// The displayed data is kept, flagged by <see cref="Connection"/>, until it arrives.
    /// </summary>
    public void RequireSnapshot(string notice)
    {
        this.LastEventSeq = 0;
        this.HasSnapshot = false;
        this.RecentLoad = RecentHistoryLoad.Loading;
        this.RecentLoadError = null;
        this.Notice = notice;
    }

    public bool SetRecent(FinishedHistoryPage page)
    {
        ArgumentNullException.ThrowIfNull(page);
        if (page.EventSeq < this.LastEventSeq)
        {
            this.RecentLoad = RecentHistoryLoad.Unavailable;
            this.RecentLoadError = "Finished-history page was older than the live stream; waiting to retry.";
            return false;
        }
        this.Recent = SortedRecent(page.Jobs.Where(job => job.State == JobState.Finished));
        this.RecentSnapshotSeq = page.EventSeq;
        this.RecentLoad = RecentHistoryLoad.Available;
        this.RecentLoadError = null;
        return true;
    }

    public void SetRecentUnavailable(string error)
    {
        this.RecentLoad = RecentHistoryLoad.Unavailable;
        this.RecentLoadError = error;
    }

    private void Update(Job job, long eventSeq)
    {
        switch (job.State)
        {
            case JobState.Queued:
                this.Active.RemoveAll(other => other.JobId == job.JobId);
                var index = this.Queue.FindIndex(other => other.JobId == job.JobId);
                if (index >= 0)
                {
                    this.Queue[index] = job;
                }
                else
                {
                    var position = job.HasQueuePosition ? (int)Math.Min(job.QueuePosition, int.MaxValue) : this.Queue.Count;
                    this.Queue.Insert(Math.Min(position, this.Queue.Count), job);
                }
                break;
            case JobState.Reserved or JobState.Running or JobState.Finishing:
                this.Queue.RemoveAll(other => other.JobId == job.JobId);
                this.Active.RemoveAll(other => other.JobId == job.JobId);
                this.Active = SortedActive([.. this.Active, job]);
                break;
            case JobState.Finished:
                this.Queue.RemoveAll(other => other.JobId == job.JobId);
                this.Active.RemoveAll(other => other.JobId == job.JobId);
                if (eventSeq > this.RecentSnapshotSeq)
                {
                    this.Recent.RemoveAll(other => other.JobId == job.JobId);
                    this.Recent = SortedRecent([.. this.Recent, job]);
                }
                break;
            default:
                if (eventSeq > this.RecentSnapshotSeq)
                {
                    this.Recent.RemoveAll(other => other.JobId == job.JobId);
                }
                break;
        }
    }

    private void Remove(string id, long eventSeq)
    {
        this.Queue.RemoveAll(job => job.JobId == id);
        this.Active.RemoveAll(job => job.JobId == id);
        if (eventSeq > this.RecentSnapshotSeq)
        {
            this.Recent.RemoveAll(job => job.JobId == id);
        }
    }

    /// <summary>Newest first, keeping <see cref="RecentFetchLimit"/>.</summary>
    private static List<Job> SortedRecent(IEnumerable<Job> jobs) =>
        [.. jobs
            .OrderByDescending(other => other.FinishedAt?.Seconds ?? long.MinValue)
            .ThenByDescending(other => other.FinishedAt?.Nanos ?? int.MinValue)
            .ThenByDescending(other => other.JobId, StringComparer.Ordinal)
            .Take(RecentFetchLimit)];

    private static List<Job> SortedActive(IEnumerable<Job> jobs) =>
        [.. jobs
            .OrderBy(job => job.AdmittedAt?.Seconds ?? long.MaxValue)
            .ThenBy(job => job.AdmittedAt?.Nanos ?? int.MaxValue)
            .ThenBy(job => job.JobId, StringComparer.Ordinal)];
}

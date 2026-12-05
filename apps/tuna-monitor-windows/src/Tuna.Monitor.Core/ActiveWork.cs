namespace Tuna.Monitor;

/// <summary>The Running &amp; queued view's tabs (docs/design/monitor/README.md).</summary>
public enum ActiveTab
{
    Active,
    Running,
    Queued,
    Attention,
}

/// <summary>A job's compact Running &amp; queued row.</summary>
/// <param name="Time">When a queued job was queued, or when an active job started.</param>
/// <param name="Position">The 1-based queue position of a queued job.</param>
/// <param name="Priority">The admission priority, when not the default.</param>
/// <param name="Seconds">
/// Runtime or queue wait so far; null when there is no start to measure
/// from, such as a reserved job.
/// </param>
public sealed record CompactRow(
    string Id,
    string Command,
    DateTimeOffset? Time,
    int? Position,
    int? Priority,
    bool Forced,
    uint Weight,
    string Status,
    bool Attention,
    double? Seconds)
{
    public string? SecondsText => this.Seconds is { } seconds ? Presentation.Duration((long)seconds) : null;
}

public sealed record QueueChip(string Id, string Text, bool Head, bool Attention);

public sealed record WorklogActivity(FinishedWorklogKey? Worklog, int Running, int Queued, int Finished)
{
    public int Total => this.Running + this.Queued + this.Finished;
}

/// <summary>
/// The Running &amp; queued view's content, shared with the macOS monitor so
/// both present the same compact rows, queue order and activity matrix.
/// </summary>
public static class ActiveWork
{
    /// <summary>
    /// The broker's priority when a submission gives none; only other
    /// priorities are shown on compact rows and queue chips.
    /// </summary>
    public const int DefaultPriority = 1337;

    public static string Title(ActiveTab tab) => tab switch
    {
        ActiveTab.Active => "Active",
        ActiveTab.Running => "Running",
        ActiveTab.Queued => "Queued",
        _ => "Attention",
    };

    public static IReadOnlyList<Job> Jobs(MonitorState state, ActiveTab tab, DateTimeOffset? now)
    {
        ArgumentNullException.ThrowIfNull(state);
        return tab switch
        {
            ActiveTab.Active => [.. state.Active, .. state.Queue],
            ActiveTab.Running => state.Active,
            ActiveTab.Queued => state.Queue,
            _ => state.Active.Concat(state.Queue).Where(job => NeedsAttention(job, state, now)).ToArray(),
        };
    }

    public static IReadOnlyDictionary<ActiveTab, int> Counts(MonitorState state, DateTimeOffset? now) =>
        Enum.GetValues<ActiveTab>().ToDictionary(tab => tab, tab => Jobs(state, tab, now).Count);

    /// <summary>
    /// Whether a job needs the user: it cannot progress on its own or its
    /// state is uncertain. Routine waits (capacity, memory/load checks,
    /// pause, maintenance, recovery) are not attention.
    /// </summary>
    public static bool NeedsAttention(Job job, MonitorState state, DateTimeOffset? now)
    {
        ArgumentNullException.ThrowIfNull(job);
        ArgumentNullException.ThrowIfNull(state);
        _ = now;
        if (job.State == JobState.Queued)
        {
            if (!job.RunnerConnected
                || (state.Status?.Capacity is { } capacity && job.Weight > capacity)
                || job.BlockedReason is BlockedReason.WeightExceedsCapacity or BlockedReason.StorageUnavailable)
            {
                return true;
            }
        }
        if (job.State != JobState.Finished && (job.CancelRequestedAt is not null || job.BrokerTermination is not null))
        {
            return true;
        }
        return job.HasCancelFailureDetail || job.Outcome is { Kind: OutcomeKind.Unknown };
    }

    public static CompactRow Row(Job job, MonitorState state, DateTimeOffset? now)
    {
        ArgumentNullException.ThrowIfNull(job);
        ArgumentNullException.ThrowIfNull(state);
        var queued = job.State == JobState.Queued;
        int? position = null;
        if (queued)
        {
            var index = state.Queue.FindIndex(other => other.JobId == job.JobId);
            position = index >= 0 ? index + 1 : null;
        }
        var time = queued ? job.QueuedAt : job.StartedAt ?? job.AdmittedAt;
        var measuredFrom = queued ? job.QueuedAt : job.StartedAt;
        double? seconds = measuredFrom is not null && now is { } observedAt
            ? Math.Max(0, (observedAt - measuredFrom.ToDateTimeOffset()).TotalSeconds)
            : null;
        return new CompactRow(
            job.JobId,
            job.Command,
            time?.ToDateTimeOffset(),
            position,
            queued && job.Priority != DefaultPriority ? job.Priority : null,
            job.Forced,
            job.Weight,
            Status(job, state.Status?.Capacity),
            NeedsAttention(job, state, now),
            seconds);
    }

    /// <summary>A job's short status; full warnings are in <see cref="Presentation.Row"/>.</summary>
    public static string Status(Job job, uint? capacity)
    {
        ArgumentNullException.ThrowIfNull(job);
        if (job.State == JobState.Queued)
        {
            if (job.CancelRequestedAt is not null)
            {
                return "Cancelling";
            }
            if (!job.RunnerConnected)
            {
                return "Disconnected" + (job.GraceRemaining is { } grace ? $" · {Presentation.Duration(grace.Seconds)} grace" : "");
            }
            if (capacity is { } limit && job.Weight > limit)
            {
                return "Exceeds capacity";
            }
            return job.BlockedReason switch
            {
                BlockedReason.Paused => "Paused",
                BlockedReason.Maintenance => "Maintenance",
                BlockedReason.InsufficientSlots => "Needs capacity",
                BlockedReason.ResourceCheck => "Memory/load check",
                BlockedReason.Recovering => "Recovering",
                BlockedReason.RunnerDisconnected => "Disconnected",
                BlockedReason.StorageUnavailable => "Storage unavailable",
                BlockedReason.WeightExceedsCapacity => "Exceeds capacity",
                _ => "Waiting",
            };
        }
        if (job.BrokerTermination is not null)
        {
            return "Terminating";
        }
        if (job.CancelRequestedAt is not null)
        {
            return "Cancelling";
        }
        if (job.Outcome is { Kind: OutcomeKind.Unknown })
        {
            return "Outcome unknown";
        }
        return job.State switch
        {
            JobState.Reserved => "Awaiting launch",
            JobState.Finishing => "Finishing",
            _ => Presentation.StateName(job.State),
        };
    }

    /// <summary>Every queued job in admission order, e.g. <c>1·p100</c>, <c>2 ⚠</c>.</summary>
    public static IReadOnlyList<QueueChip> QueueChips(MonitorState state, DateTimeOffset? now)
    {
        ArgumentNullException.ThrowIfNull(state);
        return state.Queue
            .Select((job, index) =>
            {
                var attention = NeedsAttention(job, state, now);
                var priority = job.Priority == DefaultPriority ? "" : $"·p{job.Priority}";
                return new QueueChip(job.JobId, $"{index + 1}{priority}{(attention ? " ⚠" : "")}", index == 0, attention);
            })
            .ToArray();
    }

    /// <summary>Jobs per worklog: active and queued work, plus the finished window.</summary>
    public static IReadOnlyList<WorklogActivity> Activity(MonitorState state, int finishedLimit = FinishedHistory.DefaultLimit)
    {
        ArgumentNullException.ThrowIfNull(state);
        var keys = new List<FinishedWorklogKey?>();
        var rows = new Dictionary<FinishedWorklogKey, WorklogActivity>();
        WorklogActivity? none = null;
        void Add(Job job, Func<WorklogActivity, WorklogActivity> update)
        {
            var key = FinishedWorklogKey.From(job);
            if (key is null)
            {
                if (none is null)
                {
                    keys.Add(null);
                }
                none = update(none ?? new WorklogActivity(null, 0, 0, 0));
                return;
            }
            if (!rows.TryGetValue(key, out var row))
            {
                keys.Add(key);
                row = new WorklogActivity(key, 0, 0, 0);
            }
            rows[key] = update(row);
        }
        foreach (var job in state.Active)
        {
            Add(job, row => row with { Running = row.Running + 1 });
        }
        foreach (var job in state.Queue)
        {
            Add(job, row => row with { Queued = row.Queued + 1 });
        }
        foreach (var entry in FinishedHistory.Create(state.Recent, finishedLimit).Entries)
        {
            Add(entry.Job, row => row with { Finished = row.Finished + 1 });
        }
        var all = keys.Select(key => key is null ? none! : rows[key]);
        return FinishedWorklogKey.Ordered(all, row => row.Worklog, row => row.Total).ToArray();
    }
}

using System.Globalization;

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

public enum SlotKind
{
    Running,
    Attention,
    Reserved,
}

/// <summary>Capacity held by one active job, e.g. <c>w2</c>.</summary>
public sealed record Slot(string Id, uint Weight, SlotKind Kind)
{
    public string Text => $"w{this.Weight}";
}

public sealed record OverviewItem(string Label, string Value, bool Attention);

/// <summary>The inspector's "Now" panel.</summary>
/// <param name="Fraction">Held capacity as a fraction of capacity, capped at 1.</param>
public sealed record Overview(string Title, double? Fraction, IReadOnlyList<OverviewItem> Items);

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

    /// <summary>Capacity held by active work, in admission order.</summary>
    public static IReadOnlyList<Slot> Slots(MonitorState state, DateTimeOffset? now)
    {
        ArgumentNullException.ThrowIfNull(state);
        return state.Active
            .Where(job => job.Weight > 0)
            .Select(job => new Slot(
                job.JobId,
                job.Weight,
                job.State == JobState.Reserved ? SlotKind.Reserved
                    : NeedsAttention(job, state, now) ? SlotKind.Attention : SlotKind.Running))
            .ToArray();
    }

    /// <summary>e.g. <c>6/6 held · 0 free</c>.</summary>
    public static string? SlotSummary(MonitorState state)
    {
        ArgumentNullException.ThrowIfNull(state);
        if (state.Status?.Capacity is not { } capacity)
        {
            return null;
        }
        var held = state.Occupied;
        return held > capacity ? $"{held}/{capacity} held · over capacity" : $"{held}/{capacity} held · {capacity - held} free";
    }

    public static Overview Overview(MonitorState state, DateTimeOffset? now)
    {
        ArgumentNullException.ThrowIfNull(state);
        var capacity = state.Status?.Capacity;
        var held = state.Occupied;
        string Longest(IEnumerable<Job> jobs)
        {
            var seconds = jobs.Select(job => Row(job, state, now).Seconds).Where(value => value is not null).Max();
            return seconds is { } value ? Presentation.Duration((long)value) : "—";
        }
        var attention = Jobs(state, ActiveTab.Attention, now).Count;
        OverviewItem[] items =
        [
            new("Running", state.RunningCount.ToString(CultureInfo.InvariantCulture), false),
            new("Reserved", state.Active.Count(job => job.State == JobState.Reserved).ToString(CultureInfo.InvariantCulture), false),
            new("Queued", state.Queue.Count.ToString(CultureInfo.InvariantCulture), false),
            new("Attention", attention.ToString(CultureInfo.InvariantCulture), attention > 0),
            new("Longest running", Longest(state.Active), false),
            new("Oldest wait", Longest(state.Queue), false),
            new("Queued weight", state.Queue.Sum(job => (long)job.Weight).ToString(CultureInfo.InvariantCulture), false),
            new("Free slots", capacity is { } limit ? (limit > held ? limit - held : 0).ToString(CultureInfo.InvariantCulture) : "—", false),
            new("Queue head", state.Queue.Count > 0 ? Status(state.Queue[0], capacity) : "—", false),
        ];
        return new Overview(
            capacity is { } total ? $"Now · capacity {held}/{total}" : "Now",
            capacity is { } size && size > 0 ? Math.Min(1, (double)held / size) : null,
            items);
    }

    /// <summary>
    /// The inspector's headline for running or queued work, e.g.
    /// <c>Running · 24m 47s so far</c> or <c>Queued #1 · 5m 42s so far</c>.
    /// </summary>
    public static string Headline(Job job, MonitorState state, DateTimeOffset? now)
    {
        var row = Row(job, state, now);
        var lead = row.Position is { } position ? $"Queued #{position}" : row.Status;
        return row.SecondsText is { } seconds ? $"{lead} · {seconds} so far" : lead;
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

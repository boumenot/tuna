using System.Globalization;

namespace Tuna.Monitor;

public enum FinishedOutcome
{
    Succeeded,
    Failed,
    Cancelled,
    Unknown,
}

/// <summary>The outcome tabs, in their shown order.</summary>
public enum FinishedHistoryFilter
{
    All,
    Failed,
    Cancelled,
    Unknown,
    Succeeded,
}

public enum RecentHistoryLoad
{
    Loading,
    Available,
    Unavailable,
}

/// <summary>
/// An explicit worklog identity. When the repository is unknown, the job's
/// working directory keeps unrelated repositories from being combined.
/// </summary>
public sealed record FinishedWorklogKey(string? Repository, int? IssueNumber, string? RecordedValue, string? Cwd)
{
    public const string NoWorklog = "No worklog";

    /// <summary>The label without the working directory.</summary>
    public string Label => this.IssueNumber is { } number
        ? this.Repository is { Length: > 0 } repository
            ? $"{repository}#{number}"
            : $"#{number} · repository unknown"
        : this.Repository is { Length: > 0 } rawRepository
            ? $"{rawRepository} · {this.RecordedValue}"
            : $"{this.RecordedValue} · repository unknown";

    /// <summary>The worklog a job is grouped under, or null for none.</summary>
    public static FinishedWorklogKey? From(Job job)
    {
        ArgumentNullException.ThrowIfNull(job);
        var attribution = job.Attribution;
        if (attribution is null || !attribution.HasWorklog)
        {
            return null;
        }

        var reference = WorklogReference.From(job);
        if (reference is not null)
        {
            return new FinishedWorklogKey(reference.Repository, reference.Number, null, reference.Repository is null && job.HasCwd ? job.Cwd : null);
        }

        var recorded = attribution.Worklog.Trim(' ', '\t');
        return recorded.Length == 0
            ? null
            : new FinishedWorklogKey(
                attribution.HasRepository ? attribution.Repository : null,
                null,
                recorded,
                !attribution.HasRepository && job.HasCwd ? job.Cwd : null);
    }

    /// <summary>The label with the working directory that distinguishes it, if any.</summary>
    public static string DisplayLabel(FinishedWorklogKey? key, string home) =>
        key is null ? NoWorklog
            : key.Cwd is { Length: > 0 } cwd ? $"{key.Label} · {Presentation.HomeRelative(cwd, home)}"
            : key.Label;

    /// <summary>Orders groups: larger first, then by label.</summary>
    internal static IEnumerable<T> Ordered<T>(IEnumerable<T> items, Func<T, FinishedWorklogKey?> key, Func<T, int> count) =>
        items
            .OrderByDescending(count)
            .ThenBy(item => key(item)?.Label ?? NoWorklog, StringComparer.OrdinalIgnoreCase)
            .ThenBy(item => key(item)?.Cwd ?? "", StringComparer.Ordinal);
}

public sealed record FinishedHistoryEntry(
    Job Job,
    FinishedOutcome Outcome,
    double? ElapsedSeconds,
    FinishedWorklogKey? Worklog,
    FailureReason? Reason);

public sealed record FinishedHistorySummary(
    int Total,
    int Succeeded,
    int Failed,
    int Cancelled,
    int Unknown,
    int MeasuredCount,
    double? MeanSeconds,
    double? MedianSeconds,
    double? LongestSeconds);

public sealed record FinishedWorklogGroup(
    FinishedWorklogKey? Key,
    IReadOnlyList<FinishedHistoryEntry> Entries,
    FinishedHistorySummary Summary)
{
    public int Count => this.Summary.Total;
}

/// <summary>Outcome and elapsed-time summaries for a bounded recent window.</summary>
public sealed class FinishedHistory
{
    public const int DefaultLimit = 20;

    public static IReadOnlyList<int> AvailableLimits { get; } = [10, 20, 25, 50];

    private FinishedHistory(int limit, IReadOnlyList<FinishedHistoryEntry> entries)
    {
        this.Limit = limit;
        this.Entries = entries;
        this.Summary = Summarize(entries);
        this.Groups = FinishedWorklogKey.Ordered(
                entries
                    .GroupBy(entry => entry.Worklog)
                    .Select(group =>
                    {
                        var items = (IReadOnlyList<FinishedHistoryEntry>)group.ToArray();
                        return new FinishedWorklogGroup(group.Key, items, Summarize(items));
                    }),
                group => group.Key,
                group => group.Count)
            .ToArray();
    }

    public int Limit { get; }

    public IReadOnlyList<FinishedHistoryEntry> Entries { get; }

    public FinishedHistorySummary Summary { get; }

    public IReadOnlyList<FinishedWorklogGroup> Groups { get; }

    public IReadOnlyList<FinishedHistoryEntry> Filter(
        FinishedHistoryFilter filter,
        bool filterByWorklog = false,
        FinishedWorklogKey? worklog = null)
    {
        IReadOnlyList<FinishedHistoryEntry> outcomeEntries = filter switch
        {
            FinishedHistoryFilter.All => this.Entries,
            FinishedHistoryFilter.Succeeded => this.Entries.Where(entry => entry.Outcome == FinishedOutcome.Succeeded).ToArray(),
            FinishedHistoryFilter.Failed => this.Entries.Where(entry => entry.Outcome == FinishedOutcome.Failed).ToArray(),
            FinishedHistoryFilter.Cancelled => this.Entries.Where(entry => entry.Outcome == FinishedOutcome.Cancelled).ToArray(),
            FinishedHistoryFilter.Unknown => this.Entries.Where(entry => entry.Outcome == FinishedOutcome.Unknown).ToArray(),
            _ => throw new ArgumentOutOfRangeException(nameof(filter), filter, "Unknown finished-history filter."),
        };
        return filterByWorklog
            ? outcomeEntries.Where(entry => Equals(entry.Worklog, worklog)).ToArray()
            : outcomeEntries;
    }

    public static FinishedHistory Create(IEnumerable<Job> jobs, int limit = DefaultLimit)
    {
        ArgumentNullException.ThrowIfNull(jobs);
        if (!AvailableLimits.Contains(limit))
        {
            throw new ArgumentOutOfRangeException(nameof(limit), limit, "The history limit must be one of the available windows.");
        }

        var entries = jobs
            .Where(job => job.State == JobState.Finished)
            .Take(limit)
            .Select(job => new FinishedHistoryEntry(job, Classify(job), ElapsedSeconds(job), FinishedWorklogKey.From(job), FailureReason.Of(job)))
            .ToArray();
        return new FinishedHistory(limit, entries);
    }

    public static string Title(FinishedOutcome outcome) => outcome switch
    {
        FinishedOutcome.Succeeded => "Success",
        FinishedOutcome.Failed => "Failed",
        FinishedOutcome.Cancelled => "Cancelled",
        _ => "Unknown",
    };

    public static string Title(FinishedHistoryFilter filter) => filter switch
    {
        FinishedHistoryFilter.All => "All",
        FinishedHistoryFilter.Succeeded => Title(FinishedOutcome.Succeeded),
        FinishedHistoryFilter.Failed => Title(FinishedOutcome.Failed),
        FinishedHistoryFilter.Cancelled => Title(FinishedOutcome.Cancelled),
        _ => Title(FinishedOutcome.Unknown),
    };

    /// <summary>Root wall-clock elapsed time, e.g. <c>&lt;0.1s</c>, <c>12.4s</c> or <c>5m 18s</c>.</summary>
    public static string FormatElapsed(double? seconds)
    {
        if (seconds is not { } value)
        {
            return "—";
        }
        if (value > 0 && value < 0.1)
        {
            return "<0.1s";
        }
        if (value < 60 && Math.Floor(value) != value)
        {
            return string.Create(CultureInfo.InvariantCulture, $"{value:0.0}s");
        }
        return Presentation.Duration((long)Math.Floor(value));
    }

    internal static FinishedOutcome Classify(Job job)
    {
        if (job.Outcome is not { } outcome)
        {
            return FinishedOutcome.Unknown;
        }
        return outcome.Kind switch
        {
            OutcomeKind.Exited when outcome.HasExitCode && outcome.ExitCode == 0 => FinishedOutcome.Succeeded,
            OutcomeKind.Exited when outcome.HasExitCode => FinishedOutcome.Failed,
            OutcomeKind.Exited => FinishedOutcome.Unknown,
            OutcomeKind.Signaled when job.CancelRequestedAt is not null => FinishedOutcome.Cancelled,
            OutcomeKind.Signaled => FinishedOutcome.Failed,
            OutcomeKind.CancelledBeforeStart => FinishedOutcome.Cancelled,
            OutcomeKind.RemovedDisconnected or OutcomeKind.LaunchFailed => FinishedOutcome.Failed,
            _ => FinishedOutcome.Unknown,
        };
    }

    private static double? ElapsedSeconds(Job job)
    {
        if (job.Resources?.Elapsed is not { } elapsed
            || elapsed.Seconds < 0
            || elapsed.Seconds > 315_576_000_000
            || elapsed.Nanos < 0
            || elapsed.Nanos >= 1_000_000_000)
        {
            return null;
        }
        return elapsed.Seconds + elapsed.Nanos / 1_000_000_000d;
    }

    private static FinishedHistorySummary Summarize(IReadOnlyList<FinishedHistoryEntry> entries)
    {
        var durations = entries
            .Where(entry => entry.ElapsedSeconds is not null)
            .Select(entry => entry.ElapsedSeconds!.Value)
            .Order()
            .ToArray();
        double? mean = durations.Length == 0 ? null : durations.Average();
        double? median = durations.Length switch
        {
            0 => null,
            var count when count % 2 == 1 => durations[count / 2],
            var count => (durations[count / 2 - 1] + durations[count / 2]) / 2,
        };
        return new FinishedHistorySummary(
            entries.Count,
            entries.Count(entry => entry.Outcome == FinishedOutcome.Succeeded),
            entries.Count(entry => entry.Outcome == FinishedOutcome.Failed),
            entries.Count(entry => entry.Outcome == FinishedOutcome.Cancelled),
            entries.Count(entry => entry.Outcome == FinishedOutcome.Unknown),
            durations.Length,
            mean,
            median,
            durations.Length == 0 ? null : durations[^1]);
    }
}

using System.Globalization;
using Google.Protobuf.WellKnownTypes;

namespace Tuna.Monitor;

/// <summary>
/// The Workload page's time windows: each has a fixed bucket aligned to the
/// UTC epoch, as GetJobAnalytics requires.
/// </summary>
public enum WorkloadWindow
{
    Day,
    Week,
    Month,
}

/// <summary>What the Workload page shows for the last GetJobAnalytics result.</summary>
public static class Workload
{
    public const WorkloadWindow DefaultWindow = WorkloadWindow.Day;

    public const string UnsupportedMessage =
        "This broker does not provide workload analytics. Update the broker to see charts and summaries.";

    public const string Footnote =
        "Buckets are aligned to UTC and use wall-clock times, so they are approximate if the clock changed. "
        + "Elapsed is root-command wall-clock time; CPU and RSS are observed across the process tree.";

    public static IReadOnlyList<WorkloadWindow> Windows { get; } = [WorkloadWindow.Day, WorkloadWindow.Week, WorkloadWindow.Month];

    public static string Name(WorkloadWindow window) => window switch
    {
        WorkloadWindow.Week => "7d",
        WorkloadWindow.Month => "30d",
        _ => "24h",
    };

    public static WorkloadWindow? Parse(string name) => name switch
    {
        "24h" => WorkloadWindow.Day,
        "7d" => WorkloadWindow.Week,
        "30d" => WorkloadWindow.Month,
        _ => null,
    };

    public static string Title(WorkloadWindow window) => window switch
    {
        WorkloadWindow.Week => "Last 7 days",
        WorkloadWindow.Month => "Last 30 days",
        _ => "Last 24 hours",
    };

    public static string ChoiceTitle(WorkloadWindow window) => window switch
    {
        WorkloadWindow.Week => "7 days",
        WorkloadWindow.Month => "30 days",
        _ => "24 hours",
    };

    public static long BucketSeconds(WorkloadWindow window) => window switch
    {
        WorkloadWindow.Week => 21_600,
        WorkloadWindow.Month => 86_400,
        _ => 3_600,
    };

    public static long BucketCount(WorkloadWindow window) => window switch
    {
        WorkloadWindow.Week => 28,
        WorkloadWindow.Month => 30,
        _ => 24,
    };

    public static string BucketTitle(WorkloadWindow window) => window switch
    {
        WorkloadWindow.Week => "6-hour buckets",
        WorkloadWindow.Month => "1-day buckets",
        _ => "1-hour buckets",
    };

    /// <summary>Whole buckets ending with the one containing <paramref name="now"/>, which is partial.</summary>
    public static GetJobAnalyticsRequest Request(WorkloadWindow window, DateTimeOffset now)
    {
        var seconds = now.ToUnixTimeSeconds();
        var bucket = BucketSeconds(window);
        var current = seconds - (((seconds % bucket) + bucket) % bucket);
        return new GetJobAnalyticsRequest
        {
            From = new Timestamp { Seconds = current - ((BucketCount(window) - 1) * bucket) },
            To = new Timestamp { Seconds = seconds },
            Bucket = new Duration { Seconds = bucket },
            IncludeHostCpu = true,
        };
    }

    public sealed record Bucket(
        DateTimeOffset Start,
        string Label,
        int Started,
        int Finished,
        int ActivePeak,
        double Occupied,
        double? CpuAverage,
        double? CpuPeak,
        double? MemoryPercent,
        string OccupiedText,
        string CpuText,
        string MemoryText);

    public sealed record Item(string Label, string Value, string? Coverage);

    public sealed record OutcomeRow(string Title, int Count, string Elapsed, string Cpu);

    public sealed record Page(
        string Title,
        string? Range,
        string? Message,
        IReadOnlyList<Bucket> Buckets,
        uint? Capacity,
        IReadOnlyList<string> Notes,
        IReadOnlyList<string> Highlights,
        IReadOnlyList<Item> Summary,
        IReadOnlyList<OutcomeRow> Outcomes);

    /// <summary>The zone and culture times use.</summary>
    public sealed record Clock(TimeZoneInfo TimeZone, CultureInfo Culture)
    {
        public static Clock Display => new(Presentation.DisplayTimeZone, Presentation.DisplayCulture);
    }

    public static Page Build(MonitorState state, WorkloadWindow window, Clock? clock = null)
    {
        ArgumentNullException.ThrowIfNull(state);
        clock ??= Clock.Display;
        var title = $"{Title(window)} · {BucketTitle(window)}";
        var capacity = state.Status?.Capacity;
        var response = state.Analytics;
        if (response is null || state.AnalyticsWindow != window)
        {
            var message = state.AnalyticsLoad switch
            {
                AnalyticsLoad.Unsupported => UnsupportedMessage,
                AnalyticsLoad.Unavailable => $"Workload analytics unavailable: {state.AnalyticsError}",
                _ => "Loading workload analytics…",
            };
            return new Page(title, null, message, [], capacity, [], [], [], []);
        }
        var buckets = response.Buckets.Select(bucket => ToBucket(bucket, window, clock)).ToList();
        var notes = new List<string>();
        if (state.AnalyticsLoad == AnalyticsLoad.Unavailable)
        {
            notes.Add($"The last refresh failed ({state.AnalyticsError}); showing the previous result.");
        }
        notes.AddRange(CoverageNotes(response, buckets, clock));
        notes.Add(Footnote);
        return new Page(
            title,
            $"{Stamp(Date(response.From), clock)} to {Stamp(Date(response.To), clock)}",
            null,
            buckets,
            capacity,
            notes,
            Highlights(response, buckets, capacity),
            Summary(response.Summary?.All ?? new GetJobAnalyticsResponse.Types.Stats()),
            response.Summary?.ByOutcome.Select(ToOutcomeRow).ToList() ?? []);
    }

    // Buckets

    private static Bucket ToBucket(GetJobAnalyticsResponse.Types.Bucket bucket, WorkloadWindow window, Clock clock)
    {
        double? cpuAverage = bucket.HasHostCpuAvgPercent ? bucket.HostCpuAvgPercent : null;
        double? cpuPeak = bucket.HasHostCpuPeakPercent ? bucket.HostCpuPeakPercent : null;
        double? memoryPercent = null;
        var memoryText = "—";
        if (bucket.HasHostMemoryUsedAvgBytes && bucket.HasHostMemoryTotalBytes && bucket.HostMemoryTotalBytes > 0)
        {
            memoryPercent = (double)bucket.HostMemoryUsedAvgBytes / bucket.HostMemoryTotalBytes * 100;
            memoryText = $"{Presentation.Bytes((long)bucket.HostMemoryUsedAvgBytes)} of {Presentation.Bytes((long)bucket.HostMemoryTotalBytes)}";
        }
        var cpuText = "—";
        if (cpuAverage is { } average)
        {
            cpuText = $"avg {Percent(average)}" + (cpuPeak is { } peak ? $" · peak {Percent(peak)}" : "");
        }
        var start = Date(bucket.Start);
        return new Bucket(
            start,
            Label(start, window, clock),
            (int)bucket.Started,
            (int)bucket.Finished,
            (int)bucket.ActivePeak,
            bucket.OccupiedUnitsAvg,
            cpuAverage,
            cpuPeak,
            memoryPercent,
            Tenths(bucket.OccupiedUnitsAvg),
            cpuText,
            memoryText);
    }

    /// <summary>C16: a short local time, a local date and time, or the UTC date.</summary>
    public static string Label(DateTimeOffset start, WorkloadWindow window, Clock? clock = null)
    {
        clock ??= Clock.Display;
        return window switch
        {
            WorkloadWindow.Week => Stamp(start, clock),
            WorkloadWindow.Month => start.ToUniversalTime().ToString("MMM d", clock.Culture),
            _ => Time(start, clock),
        };
    }

    private static string Stamp(DateTimeOffset time, Clock clock) =>
        $"{TimeZoneInfo.ConvertTime(time, clock.TimeZone).ToString("MMM d", clock.Culture)} {Time(time, clock)}";

    /// <summary>The culture's hour and minute, e.g. <c>3:00 PM</c> or <c>15:00</c>.</summary>
    private static string Time(DateTimeOffset time, Clock clock) =>
        TimeZoneInfo.ConvertTime(time, clock.TimeZone)
            .ToString(clock.Culture.DateTimeFormat.ShortTimePattern, clock.Culture)
            .Replace('\u202F', ' ');

    // Notes and highlights

    private static List<string> CoverageNotes(GetJobAnalyticsResponse response, List<Bucket> buckets, Clock clock)
    {
        var notes = new List<string>();
        var from = Date(response.From);
        if (response.HistoryCoverageFrom is { } history && history.ToDateTimeOffset() > from)
        {
            notes.Add($"Job history before {Stamp(history.ToDateTimeOffset(), clock)} was deleted; earlier buckets may undercount.");
        }
        var missing = response.Buckets.Count(bucket => bucket.HostCpuSamples == 0 && bucket.HostMemorySamples == 0);
        if (buckets.Count > 0 && missing == buckets.Count)
        {
            notes.Add("No host CPU or memory samples in this window.");
        }
        else if (response.HostCpuCoverageFrom is { } host && host.ToDateTimeOffset() > from)
        {
            notes.Add($"Host samples begin {Stamp(host.ToDateTimeOffset(), clock)}; earlier buckets have no host data.");
        }
        else if (missing > 0)
        {
            notes.Add($"{missing} of {buckets.Count} buckets have no host samples, for example while the broker was not running.");
        }
        return notes;
    }

    private static List<string> Highlights(GetJobAnalyticsResponse response, List<Bucket> buckets, uint? capacity)
    {
        var lines = new List<string>();
        var total = buckets.Sum(bucket => bucket.Started);
        if (First(buckets, bucket => bucket.Started) is { } busiest && total > 0)
        {
            lines.Add($"Busiest: {busiest.Label} · {busiest.Started} started of {total}");
        }
        else
        {
            lines.Add("No jobs started in this window.");
        }
        if (First(buckets, bucket => bucket.ActivePeak) is { ActivePeak: > 0 } peak)
        {
            lines.Add($"Peak concurrency: {Jobs(peak.ActivePeak)} at {peak.Label}");
        }
        if (capacity is > 0 && First(buckets, bucket => bucket.Occupied) is { Occupied: > 0 } occupied)
        {
            var full = buckets.Count(bucket => bucket.Occupied >= capacity.Value);
            lines.Add(full > 0
                ? $"Capacity full on average in {full} of {buckets.Count} buckets"
                : $"Capacity never full on average (busiest {Tenths(occupied.Occupied)} of {capacity} units)");
        }
        if (First(buckets, bucket => bucket.CpuPeak) is { CpuPeak: { } cpuPeak } cpu)
        {
            var line = $"Host CPU peak: {Percent(cpuPeak)} at {cpu.Label}";
            var busy = buckets.Count(bucket => (bucket.CpuAverage ?? 0) >= 90);
            if (busy > 0)
            {
                line += $" · average ≥90% in {busy} {(busy == 1 ? "bucket" : "buckets")}";
            }
            lines.Add(line);
        }
        else
        {
            lines.Add("Host CPU: not recorded");
        }
        var memoryIndex = -1;
        for (var index = 0; index < response.Buckets.Count; index++)
        {
            var bucket = response.Buckets[index];
            if (bucket.HasHostMemoryUsedPeakBytes && bucket.HasHostMemoryTotalBytes
                && (memoryIndex < 0 || bucket.HostMemoryUsedPeakBytes > response.Buckets[memoryIndex].HostMemoryUsedPeakBytes))
            {
                memoryIndex = index;
            }
        }
        if (memoryIndex >= 0)
        {
            var bucket = response.Buckets[memoryIndex];
            lines.Add(
                $"Host memory peak: {Presentation.Bytes((long)bucket.HostMemoryUsedPeakBytes)} of "
                + $"{Presentation.Bytes((long)bucket.HostMemoryTotalBytes)} at {buckets[memoryIndex].Label}");
        }
        else
        {
            lines.Add("Host memory: not recorded");
        }
        return lines;
    }

    /// <summary>The earliest bucket with the largest value; null when none has one.</summary>
    private static Bucket? First(List<Bucket> buckets, Func<Bucket, double?> value)
    {
        Bucket? best = null;
        double bestValue = 0;
        foreach (var bucket in buckets)
        {
            if (value(bucket) is not { } current)
            {
                continue;
            }
            if (best is null || current > bestValue)
            {
                best = bucket;
                bestValue = current;
            }
        }
        return best;
    }

    // Statistics

    private static List<Item> Summary(GetJobAnalyticsResponse.Types.Stats stats)
    {
        var finished = (int)stats.Finished;
        if (finished == 0)
        {
            return [new Item("Finished", "none in this window", null)];
        }
        string Coverage(uint count) => $"{count} of {finished} measured";
        return
        [
            new Item("Finished", Jobs(finished), null),
            new Item(
                "Elapsed",
                stats.WithElapsed == 0
                    ? "not recorded"
                    : $"avg {FormatDuration(stats.ElapsedAvg)} · p50 {FormatDuration(stats.ElapsedP50)} · p90 {FormatDuration(stats.ElapsedP90)}",
                Coverage(stats.WithElapsed)),
            new Item(
                "Observed CPU",
                stats.WithCpuTime == 0
                    ? "not recorded"
                    : $"total {FormatDuration(stats.CpuTimeTotal)} · avg {FormatDuration(stats.CpuTimeAvg)}",
                Coverage(stats.WithCpuTime)),
            new Item(
                "Peak RSS",
                stats.WithPeakRss == 0
                    ? "not recorded"
                    : $"avg {(stats.HasPeakRssAvgBytes ? Presentation.Bytes((long)stats.PeakRssAvgBytes) : "—")} · "
                        + $"max {(stats.HasPeakRssMaxBytes ? Presentation.Bytes((long)stats.PeakRssMaxBytes) : "—")}",
                Coverage(stats.WithPeakRss)),
        ];
    }

    private static OutcomeRow ToOutcomeRow(GetJobAnalyticsResponse.Types.OutcomeStats outcome)
    {
        var stats = outcome.Stats ?? new GetJobAnalyticsResponse.Types.Stats();
        return new OutcomeRow(
            OutcomeTitle(outcome.Outcome),
            (int)stats.Finished,
            stats.WithElapsed == 0
                ? "elapsed not recorded"
                : $"p50 {FormatDuration(stats.ElapsedP50)} · p90 {FormatDuration(stats.ElapsedP90)}",
            stats.WithCpuTime == 0 ? "CPU not recorded" : $"avg CPU {FormatDuration(stats.CpuTimeAvg)}");
    }

    public static string OutcomeTitle(AnalyticsOutcome outcome) => outcome switch
    {
        AnalyticsOutcome.Succeeded => "Success",
        AnalyticsOutcome.Failed => "Failed (exit code)",
        AnalyticsOutcome.Signaled => "Signaled",
        AnalyticsOutcome.CancelledBeforeStart => "Cancelled before start",
        AnalyticsOutcome.RemovedDisconnected => "Runner disconnected",
        AnalyticsOutcome.LaunchFailed => "Launch failed",
        _ => "Unknown",
    };

    private static string FormatDuration(Duration? duration) =>
        duration is null
            || duration.Seconds < 0
            || duration.Seconds > 315_576_000_000
            || duration.Nanos < 0
            || duration.Nanos >= 1_000_000_000
            ? "—"
            : FinishedHistory.FormatElapsed(duration.Seconds + (duration.Nanos / 1_000_000_000d));

    // Formatting

    /// <summary>An unset timestamp is the epoch, as in the other Core.</summary>
    private static DateTimeOffset Date(Timestamp? timestamp) => (timestamp ?? new Timestamp()).ToDateTimeOffset();

    private static string Jobs(int count) => $"{count} {(count == 1 ? "job" : "jobs")}";

    /// <summary>C17: a whole percentage, rounded half away from zero.</summary>
    public static string Percent(double value) =>
        string.Create(CultureInfo.InvariantCulture, $"{(long)Math.Round(value, MidpointRounding.AwayFromZero)}%");

    /// <summary>C17: one decimal place, rounded half away from zero.</summary>
    public static string Tenths(double value)
    {
        var tenths = (long)Math.Round(Math.Max(0, value) * 10, MidpointRounding.AwayFromZero);
        return string.Create(CultureInfo.InvariantCulture, $"{tenths / 10}.{tenths % 10}");
    }
}

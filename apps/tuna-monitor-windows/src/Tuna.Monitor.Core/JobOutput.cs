using System.Globalization;
using Google.Protobuf.WellKnownTypes;

namespace Tuna.Monitor;

public enum OutputLoad
{
    Idle,
    Loading,
    Available,

    /// <summary>The broker predates GetJobOutput.</summary>
    Unsupported,
    Unavailable,
}

public enum OutputFilter
{
    All,
    Stdout,
    Stderr,
}

/// <summary>A labelled job context value.</summary>
public sealed record ContextItem(string Label, string Value);

/// <summary>One output line: consecutive records of a stream that did not end their line are joined.</summary>
public sealed record OutputText(ulong Id, bool Stderr, string Elapsed, string Text, Timestamp? At = null, Timestamp? StartedAt = null)
{
    public IReadOnlyList<AnsiSpan> Spans { get; init; } = [];
}

public enum OutputTimestampMode
{
    Off,
    Elapsed,
    Local,
    Utc,
}

public sealed record OutputTimestampLabel(string? Text, string? Tooltip);

/// <summary>A viewer row: a line, or the skipped marker when <see cref="Line"/> is null.</summary>
public sealed record OutputRow(OutputText? Line, string? Skipped);

/// <summary>The inspector's output block.</summary>
public sealed record OutputPanel(
    string? Subtitle,
    IReadOnlyList<OutputText> Lines,
    IReadOnlyList<string> Status,
    string? Button,
    bool Enabled,
    string? Note);

/// <summary>A finished job's retained output, loaded for the viewer.</summary>
public sealed record FullOutput(OutputSummary? Summary, IReadOnlyList<OutputLine> Lines);

/// <summary>
/// A finished job's context and captured output (C20), shared with the macOS
/// monitor and the CLI through <c>docs/design/monitor/output-status.json</c>.
/// </summary>
public static class JobOutput
{
    /// <summary>How many trailing records the inspector requests.</summary>
    public const uint TailLines = 20;

    /// <summary>The largest page the broker serves.</summary>
    public const uint PageLimit = 10_000;

    public const string ViewerNote =
        "Times are receive times, not program write times. Local/UTC use capture start + elapsed. "
        + "Child buffering can delay output; clock changes during capture are not reflected. Cross-stream order is approximate. "
        + "The skipped marker describes all omitted output, even when filtering.";

    public static string Title(OutputFilter filter) => filter switch
    {
        OutputFilter.Stdout => "stdout",
        OutputFilter.Stderr => "stderr",
        _ => "All output",
    };

    public static string Title(OutputTimestampMode mode) => mode == OutputTimestampMode.Utc ? "UTC" : mode.ToString();

    public static OutputTimestampLabel Timestamp(
        OutputText line, OutputTimestampMode mode, TimeZoneInfo? timeZone = null, OutputText? previous = null)
    {
        ArgumentNullException.ThrowIfNull(line);
        if (line.At is not { } at)
        {
            return new(mode == OutputTimestampMode.Off ? null : mode == OutputTimestampMode.Elapsed ? line.Elapsed : "not recorded", null);
        }
        timeZone ??= TimeZoneInfo.Local;
        static DateTimeOffset Whole(Google.Protobuf.WellKnownTypes.Timestamp value) => DateTimeOffset.FromUnixTimeSeconds(value.Seconds);
        string Format(Google.Protobuf.WellKnownTypes.Timestamp value, TimeZoneInfo zone, string pattern) =>
            TimeZoneInfo.ConvertTime(Whole(value), zone).ToString(pattern, CultureInfo.InvariantCulture);
        var fraction = "." + (at.Nanos / 1_000).ToString("D6", CultureInfo.InvariantCulture);
        var tooltip = "Local: " + Format(at, timeZone, "yyyy-MM-dd HH:mm:ss") + fraction + " " + Format(at, timeZone, "zzz")
            + "\nUTC: " + Format(at, TimeZoneInfo.Utc, "yyyy-MM-dd HH:mm:ss") + fraction + "Z";
        if (mode is OutputTimestampMode.Off or OutputTimestampMode.Elapsed)
        {
            return new(mode == OutputTimestampMode.Off ? null : line.Elapsed, tooltip);
        }
        var zone = mode == OutputTimestampMode.Utc ? TimeZoneInfo.Utc : timeZone;
        var day = Format(at, zone, "yyyy-MM-dd");
        var prior = previous?.At ?? line.StartedAt;
        var date = prior is not null && Format(prior, zone, "yyyy-MM-dd") != day ? day + " " : "";
        return new(date + Format(at, zone, "HH:mm:ss") + fraction + (mode == OutputTimestampMode.Utc ? "Z" : ""), tooltip);
    }

    public static string Name(OutputFilter filter) => filter switch
    {
        OutputFilter.Stdout => "stdout",
        OutputFilter.Stderr => "stderr",
        _ => "all",
    };

    public static OutputFilter? ParseFilter(string name) => name switch
    {
        "all" => OutputFilter.All,
        "stdout" => OutputFilter.Stdout,
        "stderr" => OutputFilter.Stderr,
        _ => null,
    };

    public static IReadOnlyList<ContextItem> Context(Job job)
    {
        ArgumentNullException.ThrowIfNull(job);
        var attribution = job.Attribution;
        var items = new List<ContextItem>();
        void Add(string label, string? value)
        {
            if (!string.IsNullOrEmpty(value))
            {
                items.Add(new ContextItem(label, value));
            }
        }
        Add("Cwd", job.HasCwd ? job.Cwd : null);
        Add("Repository", attribution is { HasRepository: true } ? attribution.Repository : null);
        Add("Branch", attribution is { HasBranch: true } ? attribution.Branch : null);
        Add(
            "Worklog",
            WorklogReference.From(job)?.QualifiedLabel ?? (attribution is { HasWorklog: true } ? attribution.Worklog : null));
        Add("Agent session", attribution is { HasAgentSession: true } ? attribution.AgentSession : null);
        Add("Commit", attribution is { HasCommitSha: true } ? attribution.CommitSha : null);
        Add("Purpose", attribution is { HasPurpose: true } ? attribution.Purpose : null);
        return items;
    }

    /// <summary>The capture status, mirroring the CLI's <c>CaptureStatus</c>.</summary>
    public static IReadOnlyList<string> Status(OutputSummary summary, bool finished)
    {
        ArgumentNullException.ThrowIfNull(summary);
        var capture = summary.Capture ?? new OutputCapture();
        var (stdout, stderr) = (capture.Stdout, capture.Stderr);
        if (summary.ExpiredAt is not null)
        {
            return ["Output expired", "30-day retention", Sizes(summary) + " (at capture)"];
        }
        if (stdout != OutputCaptureMode.Captured && stderr != OutputCaptureMode.Captured)
        {
            return [stdout == OutputCaptureMode.OptedOut || stderr == OutputCaptureMode.OptedOut
                ? "Output not captured (opted out)"
                : "Not captured (terminal)"];
        }
        var parts = new List<string>();
        if (capture.HasError || (finished && !summary.Complete))
        {
            parts.Add("Capture incomplete");
            if (capture.HasError)
            {
                parts.Add(capture.Error);
            }
        }
        else if (summary.SkippedRecords > 0)
        {
            parts.Add("Truncated");
        }
        if ((stdout == OutputCaptureMode.Captured) != (stderr == OutputCaptureMode.Captured))
        {
            var (have, missing, mode) = stderr == OutputCaptureMode.Captured
                ? ("stderr", "stdout", stdout)
                : ("stdout", "stderr", stderr);
            parts.Add($"Partial capture: {have} only");
            parts.Add($"{missing} not captured ({(mode == OutputCaptureMode.OptedOut ? "opted out" : "terminal")})");
        }
        parts.Add(Sizes(summary));
        return parts;
    }

    public static bool HasOutput(OutputSummary summary)
    {
        ArgumentNullException.ThrowIfNull(summary);
        return summary.ExpiredAt is null
            && (summary.Capture?.Stdout == OutputCaptureMode.Captured || summary.Capture?.Stderr == OutputCaptureMode.Captured);
    }

    public static bool IsIncomplete(OutputSummary summary, bool finished)
    {
        ArgumentNullException.ThrowIfNull(summary);
        return summary.Capture?.HasError == true || (finished && !summary.Complete);
    }

    public static (string Title, bool Enabled) Button(OutputSummary summary, bool finished) =>
        !HasOutput(summary)
            ? ("Show full output", false)
            : (IsIncomplete(summary, finished) ? "Show retained output" : "Show full output", true);

    public static string? Note(OutputSummary summary)
    {
        if (!HasOutput(summary))
        {
            return null;
        }
        return (summary.Capture.Stdout == OutputCaptureMode.Captured, summary.Capture.Stderr == OutputCaptureMode.Captured) switch
        {
            (true, true) => "stdout and stderr captured. Retained for 30 days. Cross-stream order is approximate.",
            (true, false) => "stdout captured. Retained for 30 days.",
            _ => "stderr captured. Retained for 30 days.",
        };
    }

    public static string SkippedMarker(OutputSummary summary)
    {
        ArgumentNullException.ThrowIfNull(summary);
        return $"··· {Bytes(summary.SkippedBytes)}, {summary.SkippedLines.ToString("N0", CultureInfo.InvariantCulture)} lines skipped ···";
    }

    public static OutputFilter AvailableFilter(OutputSummary? summary, OutputFilter filter) =>
        StreamAvailable(summary, filter) ? filter : OutputFilter.All;

    public static bool StreamAvailable(OutputSummary? summary, OutputFilter filter)
    {
        if (summary is null || !HasOutput(summary))
        {
            return false;
        }
        return filter switch
        {
            OutputFilter.Stdout => summary.Capture.Stdout == OutputCaptureMode.Captured,
            OutputFilter.Stderr => summary.Capture.Stderr == OutputCaptureMode.Captured,
            _ => true,
        };
    }

    /// <summary>The inspector's output block for a finished job, or null before a load starts.</summary>
    public static OutputPanel? Panel(MonitorState state, Job job)
    {
        ArgumentNullException.ThrowIfNull(state);
        ArgumentNullException.ThrowIfNull(job);
        if (state.OutputJobId != job.JobId)
        {
            return null;
        }
        switch (state.OutputLoad)
        {
            case OutputLoad.Loading:
                return new OutputPanel(null, [], ["Loading output…"], null, false, null);
            case OutputLoad.Unsupported:
                return new OutputPanel(null, [], ["Output not available", "This broker does not record job output"], null, false, null);
            case OutputLoad.Unavailable:
                return new OutputPanel(null, [], ["Output unavailable", state.OutputError ?? ""], null, false, null);
            case OutputLoad.Available:
                if (state.Output?.Summary is not { } summary)
                {
                    return new OutputPanel(null, [], ["No output recorded"], null, false, null);
                }
                var finished = job.State == JobState.Finished;
                var lines = HasOutput(summary) ? Lines(state.Output.Lines, summary.Capture?.StartedAt).TakeLast((int)TailLines).ToArray() : [];
                var button = Button(summary, finished);
                var subtitle = lines.Length switch
                {
                    0 => null,
                    1 => "Last line",
                    var count => $"Last {count} lines",
                };
                return new OutputPanel(subtitle, lines, Status(summary, finished), button.Title, button.Enabled && lines.Length > 0, Note(summary));
            default:
                return null;
        }
    }

    /// <summary>Joins records that continue a line into lines, in index order.</summary>
    public static IReadOnlyList<OutputText> Lines(IEnumerable<OutputLine> records, Timestamp? startedAt = null)
    {
        ArgumentNullException.ThrowIfNull(records);
        var result = new List<OutputText>();
        OutputLine? first = null;
        ulong? previous = null;
        var stdout = new AnsiStyle();
        var stderr = new AnsiStyle();
        var spans = new List<AnsiSpan>();
        void Close()
        {
            if (first is not null)
            {
                var at = first.At;
                if (startedAt is not null && first.Elapsed is { } elapsed)
                {
                    long nanos = (long)startedAt.Nanos + elapsed.Nanos;
                    at = new Timestamp
                    {
                        Seconds = startedAt.Seconds + elapsed.Seconds + nanos / 1_000_000_000,
                        Nanos = (int)(nanos % 1_000_000_000),
                    };
                }
                var joined = AnsiOutput.Coalesced(spans);
                var text = joined.Count == 1 ? joined[0].Text : string.Concat(joined.Select(span => span.Text));
                result.Add(new OutputText(first.Index, first.Stream == OutputStream.Stderr, Elapsed(first.Elapsed), text, at, startedAt)
                {
                    Spans = joined,
                });
            }
            first = null;
            spans.Clear();
        }
        foreach (var record in records)
        {
            bool consecutive = previous is { } index && index < ulong.MaxValue && record.Index == index + 1;
            if (first is not null && (first.Stream != record.Stream || !consecutive))
            {
                Close();
            }
            if (!consecutive)
            {
                stdout = default;
                stderr = default;
            }
            first ??= record;
            spans.AddRange(record.Stream == OutputStream.Stderr
                ? AnsiOutput.Parse(record.Text, ref stderr)
                : AnsiOutput.Parse(record.Text, ref stdout));
            previous = record.Index;
            if (record.Newline)
            {
                Close();
            }
        }
        Close();
        return result;
    }

    /// <summary>
    /// The viewer's rows: retained lines with the skipped marker where the
    /// evicted middle was, filtered by stream. The marker always remains.
    /// </summary>
    public static IReadOnlyList<OutputRow> Rows(FullOutput full, OutputFilter filter)
    {
        ArgumentNullException.ThrowIfNull(full);
        var rows = new List<OutputRow>();
        var summary = full.Summary;
        var gapEnd = (summary?.SkippedFromIndex ?? 0) + (summary?.SkippedRecords ?? 0);
        var marked = summary is null || summary.SkippedRecords == 0;
        foreach (var line in Lines(full.Lines, summary?.Capture?.StartedAt))
        {
            if (!marked && line.Id >= gapEnd)
            {
                rows.Add(new OutputRow(null, SkippedMarker(summary!)));
                marked = true;
            }
            var keep = filter switch
            {
                OutputFilter.Stdout => !line.Stderr,
                OutputFilter.Stderr => line.Stderr,
                _ => true,
            };
            if (keep)
            {
                rows.Add(new OutputRow(line, null));
            }
        }
        return rows;
    }

    /// <summary><c>+M:SS.ffffff</c>, or <c>+H:MM:SS.ffffff</c> from an hour; microseconds are truncated.</summary>
    public static string Elapsed(Duration? duration)
    {
        var micros = duration is null ? 0 : Math.Max(0, (duration.Seconds * 1_000_000) + (duration.Nanos / 1_000));
        var (hours, minutes, seconds, fraction) =
            (micros / 3_600_000_000, micros / 60_000_000 % 60, micros / 1_000_000 % 60, micros % 1_000_000);
        var tail = string.Create(CultureInfo.InvariantCulture, $"{seconds:00}.{fraction:000000}");
        return hours > 0
            ? string.Create(CultureInfo.InvariantCulture, $"+{hours}:{minutes:00}:{tail}")
            : string.Create(CultureInfo.InvariantCulture, $"+{minutes}:{tail}");
    }

    /// <summary>Bytes, whole KiB, or MiB and GiB to one decimal.</summary>
    public static string Bytes(long count)
    {
        double value = count;
        return count switch
        {
            < 1024 => string.Create(CultureInfo.InvariantCulture, $"{count} B"),
            < 1024 * 1024 => string.Create(CultureInfo.InvariantCulture, $"{Math.Round(value / 1024, 0, MidpointRounding.ToEven):0} KiB"),
            < 1024 * 1024 * 1024 => string.Create(CultureInfo.InvariantCulture, $"{Math.Round(value / 1_048_576, 1, MidpointRounding.ToEven):0.0} MiB"),
            _ => string.Create(CultureInfo.InvariantCulture, $"{Math.Round(value / 1_073_741_824, 1, MidpointRounding.ToEven):0.0} GiB"),
        };
    }

    private static string Sizes(OutputSummary summary)
    {
        var text = $"{Bytes(summary.RawBytes)} raw · {Bytes(summary.StoredBytes)} stored";
        if (summary.SkippedRecords > 0)
        {
            text += $" · {Bytes(summary.SkippedBytes)} skipped";
        }
        return text;
    }
}

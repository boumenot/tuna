using System.Globalization;

namespace Tuna.Monitor;

public enum Tone
{
    Normal,
    Warning,
    Error,
}

public sealed record Banner(string Title, string? Detail, Tone Tone);

public sealed record JobRow(
    string Id,
    string Command,
    string Summary,
    bool Forced,
    WorklogReference? Worklog,
    string? Cwd,
    string? CwdDisplay,
    AgentSession? Session,
    IReadOnlyList<string> Details,
    IReadOnlyList<string> Warnings);

public enum TileStyle
{
    Idle,
    Running,
    NotLive,
}

/// <summary>The indicator's stop light, from the broker's explicit queue state.</summary>
public enum QueueLight
{
    /// <summary>Idle or running: nothing queued is waiting that could not start.</summary>
    Go,

    /// <summary>Blocked, recovering or in error.</summary>
    Stalled,

    /// <summary>The queue is paused.</summary>
    Stopped,

    /// <summary>The broker is not live, so its queue state is unknown.</summary>
    Unknown,
}

/// <summary>
/// What the tray and taskbar indicator shows (the macOS Dock tile's
/// equivalent): the worklog of the longest-running job, how many other jobs
/// run beside it, the queue's stop light and the queued count as a badge.
/// </summary>
public sealed record Indicator(TileStyle Style, string Label, int OtherRunning, string? Badge, QueueLight Light);

public static class Presentation
{
    /// <summary>
    /// The zone and culture times are shown in. Tests and fixture renders pin
    /// them; the app uses the user's.
    /// </summary>
    public static TimeZoneInfo DisplayTimeZone { get; set; } = TimeZoneInfo.Local;

    public static CultureInfo DisplayCulture { get; set; } = CultureInfo.CurrentCulture;

    /// <summary>
    /// Which parts show the clock: the header only while the broker is
    /// unavailable with a last update, or while live with a maintenance line
    /// that names a job's running time, and the page only on Running &amp;
    /// queued while live with active or queued jobs.
    /// </summary>
    public static ClockParts NeedsClock(MonitorState state, MonitorPage page)
    {
        ArgumentNullException.ThrowIfNull(state);
        var parts = ClockParts.None;
        if (state.Connection.Kind == ConnectionKind.Unavailable && state.LastUpdate is not null)
        {
            parts |= ClockParts.Header;
        }
        if (state.IsLive && MaintenanceNeedsClock(state))
        {
            parts |= ClockParts.Header;
        }
        if (page == MonitorPage.Active && state.IsLive && (state.Active.Count > 0 || state.Queue.Count > 0))
        {
            parts |= ClockParts.Page;
        }
        return parts;
    }

    public static Banner Banner(MonitorState state, int port, DateTimeOffset now)
    {
        ArgumentNullException.ThrowIfNull(state);
        var connection = state.Connection;
        switch (connection.Kind)
        {
            case ConnectionKind.Connecting:
                return new Banner($"Connecting to the tuna broker on 127.0.0.1:{port}…", null, Tone.Normal);
            case ConnectionKind.Incompatible:
                return new Banner($"Incompatible service on 127.0.0.1:{port}", connection.Message, Tone.Error);
            case ConnectionKind.BrokerError:
                return new Banner(
                    "Broker error: durable state failed",
                    $"{connection.Message}\nAdmissions are held until the broker is restarted. The state shown is not live.",
                    Tone.Error);
            case ConnectionKind.Unavailable:
                var shown = state.LastUpdate is { } last
                    ? $"Showing the last known state from {Age(last, now)} ago; it is not live."
                    : "No broker state has been received.";
                return new Banner($"Broker unavailable: {connection.Message}", shown, Tone.Error);
        }
        var lines = new List<string>();
        if (state.Health is { } health)
        {
            if (!health.Ready)
            {
                lines.Add("Not ready: " + (health.HasRecoveryDetail ? health.RecoveryDetail : "recovering"));
            }
            if (health.HasStorageDetail)
            {
                lines.Add($"Storage: {health.StorageDetail}");
            }
        }
        if (state.Status is { } status)
        {
            if (status.StorageUnavailable)
            {
                lines.Add("Durable state is unavailable; admissions are held.");
            }
            if (status.Recovering)
            {
                lines.Add("Recovering; admissions are held.");
            }
            if (status.UnreconciledReservations > 0)
            {
                lines.Add($"{status.UnreconciledReservations} reservation(s) not yet reconciled since restart.");
            }
        }
        var version = state.Health is { } h ? $" · broker {h.ServiceVersion}" : "";
        return new Banner(
            $"Live{version}",
            lines.Count == 0 ? null : string.Join("\n", lines),
            lines.Count == 0 ? Tone.Normal : Tone.Warning);
    }

    /// <summary>
    /// Queue and capacity summary, or null before any status is known. Load
    /// averages and free memory are shown only when present. Its second
    /// line, when present, is the maintenance line or why the queue head
    /// waits. Times are measured at <paramref name="now"/>'s observation time
    /// and clock times shown in <paramref name="zone"/>, else
    /// <see cref="DisplayTimeZone"/>.
    /// </summary>
    public static string? StatusLine(MonitorState state, DateTimeOffset now, TimeZoneInfo? zone = null)
    {
        ArgumentNullException.ThrowIfNull(state);
        if (state.Status is not { } status)
        {
            return null;
        }
        var occupied = state.Occupied;
        var parts = new List<string> { $"Capacity {occupied}/{status.Capacity}" };
        if (occupied > status.Capacity)
        {
            parts.Add("over capacity");
        }
        parts.Add($"{state.RunningCount} running");
        parts.Add($"{state.QueuedCount} queued");
        parts.Add($"queue {QueueStateName(state.CurrentQueueState).ToLowerInvariant()}");
        if (status.HasFreeMemoryBytes)
        {
            parts.Add($"{Bytes(status.FreeMemoryBytes)} free");
        }
        if (RawLoad(status) is { } load)
        {
            parts.Add(load);
        }
        var line = string.Join(" · ", parts);
        if (MaintenanceText(state, now, zone) is { } maintenance)
        {
            line += $"\n{maintenance}";
        }
        else if ((HeadResourceText(state) ?? BlockedText(state.HeadBlockedReason, null, status.Capacity)) is { } head)
        {
            line += $"\nQueue head: {head}";
        }
        return line;
    }

    public static string? MaintenanceText(MonitorState state, DateTimeOffset now, TimeZoneInfo? zone = null)
    {
        ArgumentNullException.ThrowIfNull(state);
        if (state.Status is not { QueueMode: QueueMode.Maintenance } status)
        {
            return null;
        }
        if (status.MaintenanceQuiescent)
        {
            return "Maintenance: drained, ready to upgrade";
        }
        var at = ObservationTime(state, now) ?? now;
        var holders = status.MaintenanceBlockingJobIds
            .Select(id =>
            {
                var job = state.Active.FirstOrDefault(job => job.JobId == id);
                return (Label: JobLabel(job, id), Running: job is null ? TimeSpan.Zero : RunningFor(job, at));
            })
            .OrderByDescending(holder => holder.Running)
            .ToList();
        // A broker that does not name the blocking jobs still counts them.
        var count = holders.Count == 0 ? (long)status.UnreleasedReservations : holders.Count;
        var text = string.Create(CultureInfo.InvariantCulture, $"Maintenance: draining, waiting on {count} job")
            + (count == 1 ? "" : "s");
        if (holders.Count > 0)
        {
            var named = holders.Take(2)
                .Select(holder => holder.Running > TimeSpan.Zero
                    ? $"{holder.Label}, {CompactDuration((long)holder.Running.TotalSeconds)}"
                    : holder.Label)
                .ToList();
            if (holders.Count > named.Count)
            {
                named.Add(string.Create(CultureInfo.InvariantCulture, $"+{holders.Count - named.Count} more"));
            }
            text += " (" + string.Join("; ", named) + ")";
        }
        if (status.MaintenanceDrainDeadline is { } deadline)
        {
            text += "; gives up at " + ClockTime(deadline.ToDateTimeOffset(), at, zone ?? DisplayTimeZone);
        }
        return text;
    }

    private static bool MaintenanceNeedsClock(MonitorState state) =>
        state.Status is { QueueMode: QueueMode.Maintenance, MaintenanceQuiescent: false } status
        && status.MaintenanceBlockingJobIds.Any(id =>
            state.Active.Any(job => job.JobId == id && (job.StartedAt is not null || job.AdmittedAt is not null)));

    internal static string JobLabel(Job? job, string id)
    {
        ArgumentNullException.ThrowIfNull(id);
        if (job is not null && WorklogReference.From(job) is { Repository: { Length: > 0 } repository } worklog)
        {
            return string.Create(CultureInfo.InvariantCulture, $"{ShortName(repository)}#{worklog.Number}");
        }
        if (job?.Attribution?.Repository is { Length: > 0 } jobRepository)
        {
            return ShortName(jobRepository);
        }
        return id.Length > 8 ? id[..8] : id;
    }

    private static string ShortName(string repository) => repository[(repository.LastIndexOf('/') + 1)..];

    internal static TimeSpan RunningFor(Job job, DateTimeOffset at)
    {
        ArgumentNullException.ThrowIfNull(job);
        if ((job.StartedAt ?? job.AdmittedAt) is not { } since)
        {
            return TimeSpan.Zero;
        }
        var running = at - since.ToDateTimeOffset();
        return running > TimeSpan.Zero ? running : TimeSpan.Zero;
    }

    internal static string CompactDuration(long seconds)
    {
        if (seconds >= 3600)
        {
            var minutes = seconds % 3600 / 60;
            return minutes == 0
                ? string.Create(CultureInfo.InvariantCulture, $"{seconds / 3600}h")
                : string.Create(CultureInfo.InvariantCulture, $"{seconds / 3600}h {minutes}m");
        }
        return seconds >= 60
            ? string.Create(CultureInfo.InvariantCulture, $"{seconds / 60}m")
            : string.Create(CultureInfo.InvariantCulture, $"{seconds}s");
    }

    internal static string ClockTime(DateTimeOffset time, DateTimeOffset now, TimeZoneInfo zone)
    {
        ArgumentNullException.ThrowIfNull(zone);
        var local = TimeZoneInfo.ConvertTime(time, zone);
        var today = TimeZoneInfo.ConvertTime(now, zone);
        var format = local.Date == today.Date ? "HH:mm" : "MMM d HH:mm";
        return local.ToString(format, CultureInfo.InvariantCulture);
    }

    private static string? RawLoad(BrokerStatus status)
    {
        var loads = new List<string>();
        if (status.HasLoadAverage1M)
        {
            loads.Add(string.Create(CultureInfo.InvariantCulture, $"1m {status.LoadAverage1M:0.00}"));
        }
        if (status.HasLoadAverage5M)
        {
            loads.Add(string.Create(CultureInfo.InvariantCulture, $"5m {status.LoadAverage5M:0.00}"));
        }
        if (status.HasLoadAverage15M)
        {
            loads.Add(string.Create(CultureInfo.InvariantCulture, $"15m {status.LoadAverage15M:0.00}"));
        }
        return loads.Count > 0 ? "load " + string.Join(" / ", loads) : null;
    }

    private static string? HeadResourceText(MonitorState state)
    {
        if (state.HeadBlockedReason != BlockedReason.ResourceCheck || state.HeadResourceBlock is not { } block)
        {
            return null;
        }
        return block.Check switch
        {
            ResourceBlock.Types.Check.CpuLoad when state.Status is { HasLoadAverage1M: true, ProcessorCount: > 0 } status =>
                string.Create(CultureInfo.InvariantCulture,
                    $"Waiting for CPU load: {block.ObservedPercent:0}% of {status.ProcessorCount} cores (limit {block.ThresholdPercent:0}%)"),
            ResourceBlock.Types.Check.CpuLoad =>
                string.Create(CultureInfo.InvariantCulture,
                    $"Waiting for CPU utilization: {block.ObservedPercent:0}% (limit {block.ThresholdPercent:0}%)"),
            ResourceBlock.Types.Check.FreeMemory =>
                string.Create(CultureInfo.InvariantCulture,
                    $"Waiting for free memory: {block.ObservedPercent:0.0}% (floor {block.ThresholdPercent:G}%)"),
            ResourceBlock.Types.Check.Settling when block.SettleInterval is { } interval =>
                $"Waiting for {interval.Seconds} s between admissions",
            ResourceBlock.Types.Check.SampleUnavailable => "Waiting for resource readings",
            _ => null,
        };
    }

    public static Indicator Indicator(MonitorState state)
    {
        ArgumentNullException.ThrowIfNull(state);
        var running = state.Active.Where(job => job.State == JobState.Running).ToList();
        var label = running.Count > 0 ? WorklogReference.From(running[0])?.Label ?? "#?" : null;
        var badge = state.IsLive && state.Queue.Count > 0 ? state.Queue.Count.ToString(CultureInfo.InvariantCulture) : null;
        var light = QueueLightOf(state);
        if (!state.IsLive)
        {
            return new Indicator(TileStyle.NotLive, label ?? "!", Math.Max(0, running.Count - 1), null, light);
        }
        if (label is null)
        {
            return new Indicator(TileStyle.Idle, "—", 0, badge, light);
        }
        return new Indicator(TileStyle.Running, label, running.Count - 1, badge, light);
    }

    /// <summary>
    /// The Pause/Resume control for <paramref name="status"/>, or null when
    /// none applies: unknown status, or maintenance, which only
    /// <c>tuna maintenance end</c> leaves.
    /// </summary>
    public static ControlAction? QueueAction(BrokerStatus? status) => status?.QueueMode switch
    {
        null or QueueMode.Maintenance => null,
        QueueMode.Paused => ControlAction.Resume,
        _ => ControlAction.Pause,
    };

    public static QueueLight QueueLightOf(MonitorState state)
    {
        ArgumentNullException.ThrowIfNull(state);
        return state.CurrentQueueState switch
        {
            QueueState.Idle or QueueState.Running => QueueLight.Go,
            QueueState.Blocked or QueueState.Recovering or QueueState.Error => QueueLight.Stalled,
            QueueState.Paused or QueueState.Maintenance => QueueLight.Stopped,
            _ => QueueLight.Unknown,
        };
    }

    public static string QueueStateName(QueueState state) => state switch
    {
        QueueState.Idle => "Idle",
        QueueState.Running => "Running",
        QueueState.Blocked => "Blocked",
        QueueState.Paused => "Paused",
        QueueState.Maintenance => "Maintenance",
        QueueState.Recovering => "Recovering",
        QueueState.Error => "Error",
        _ => "Unknown",
    };

    /// <summary><paramref name="path"/> with the home directory replaced by <c>~</c>.</summary>
    public static string HomeRelative(string path, string home)
    {
        ArgumentNullException.ThrowIfNull(path);
        ArgumentNullException.ThrowIfNull(home);
        home = home.TrimEnd('\\', '/');
        if (home.Length == 0)
        {
            return path;
        }
        if (string.Equals(path, home, StringComparison.OrdinalIgnoreCase))
        {
            return "~";
        }
        if (path.Length > home.Length
            && path.StartsWith(home, StringComparison.OrdinalIgnoreCase)
            && (path[home.Length] == '\\' || path[home.Length] == '/'))
        {
            return "~" + path[home.Length..];
        }
        return path;
    }

    /// <summary>
    /// Slots a held job occupies: its reservation's weight, which the broker
    /// clamps to capacity, falling back to the requested weight.
    /// </summary>
    public static uint HeldWeight(Job job)
    {
        ArgumentNullException.ThrowIfNull(job);
        return job.Grant is { } grant ? grant.Weight : job.Weight;
    }

    public static JobRow Row(Job job, uint? capacity, DateTimeOffset? now, string home)
    {
        ArgumentNullException.ThrowIfNull(job);
        var summary = new List<string> { StateName(job.State) };
        if (job.State == JobState.Queued && job.HasQueuePosition)
        {
            summary[0] += $" #{job.QueuePosition + 1}";
        }
        var uses = job.Grant is { } grant ? grant.Weight : capacity is { } limit ? Math.Min(job.Weight, limit) : job.Weight;
        summary.Add(uses == job.Weight ? $"weight {job.Weight}" : $"weight {job.Weight} (uses {uses})");
        if (job.State == JobState.Queued)
        {
            summary.Add($"priority {job.Priority}");
        }
        if (job.Attempt > 1)
        {
            summary.Add($"attempt {job.Attempt}");
        }
        if (now is { } observedAt && EventTime(job) is { } since && job.State != JobState.Finished)
        {
            summary.Add($"{since.Label.ToLowerInvariant()} {Age(since.Time, observedAt)} ago");
        }

        var worklog = WorklogReference.From(job);
        var details = new List<string>();
        var attribution = job.Attribution;
        if (attribution is not null)
        {
            var facts = new List<string>();
            if (attribution.HasRepository)
            {
                facts.Add(attribution.Repository);
            }
            if (attribution.HasBranch)
            {
                facts.Add(attribution.Branch);
            }
            if (attribution.HasCommitSha)
            {
                facts.Add(attribution.CommitSha.Length > 7 ? attribution.CommitSha[..7] : attribution.CommitSha);
            }
            if (attribution.HasWorklog && worklog is null)
            {
                facts.Add($"worklog {attribution.Worklog}");
            }
            if (facts.Count > 0)
            {
                details.Add(string.Join(" · ", facts));
            }
        }
        if (ClientText(job) is { } client)
        {
            details.Add(client);
        }
        if (EventTime(job) is { } time)
        {
            details.Add($"{time.Label} {EventTimeText(time.Time)}");
        }
        if (job.State == JobState.Finished && job.Resources?.Elapsed is { } elapsed)
        {
            details.Add($"Ran {Duration(elapsed.Seconds)}");
        }
        details.AddRange(WeightDetails(job));
        if (job.AdmittedByBackfill)
        {
            details.Add("Admitted by backfill");
        }

        var warnings = new List<string>();
        if (job.State == JobState.Queued)
        {
            if (BlockedText(job.BlockedReason, job, capacity) is { } blocked)
            {
                warnings.Add(blocked);
            }
        }
        // The broker projects runner connectivity only for queued jobs.
        if (job.State == JobState.Queued && !job.RunnerConnected)
        {
            warnings.Add("Runner disconnected"
                + (job.GraceRemaining is { } grace ? $"; {Duration(grace.Seconds)} grace left" : ""));
        }
        if (job.CancelRequestedAt is not null && job.State != JobState.Finished)
        {
            var text = "Cancellation requested";
            if (job.CancelAcknowledgedAt is not null)
            {
                text += " and acknowledged";
            }
            warnings.Add(text + "; not yet complete");
        }
        if (job.HasCancelFailureDetail)
        {
            warnings.Add($"Cancellation failed: {job.CancelFailureDetail}");
        }
        if (job.BrokerTermination is { } termination)
        {
            var reason = TerminationReasonText(termination.Reason) is { } text ? $": {text}" : "";
            if (job.State == JobState.Finished)
            {
                details.Add("Broker took over termination" + reason);
            }
            else
            {
                warnings.Add("Broker is terminating the job's processes" + reason);
            }
        }
        if (job.Outcome is { Kind: OutcomeKind.Unknown })
        {
            warnings.Add(job.State == JobState.Finished ? "Outcome unknown" : "Outcome unknown; capacity may still be held");
        }

        return new JobRow(
            job.JobId,
            job.Command,
            string.Join(" · ", summary),
            job.Forced,
            worklog,
            job.HasCwd ? job.Cwd : null,
            job.HasCwd ? HomeRelative(job.Cwd, home) : null,
            AgentSession.From(job),
            details,
            warnings);
    }

    /// <summary>
    /// How the broker chose an automatic weight, e.g. <c>Weight auto 3 · p90 4.3 cores over 20 runs</c>,
    /// then the key it matched; empty for an explicit weight.
    /// </summary>
    public static IReadOnlyList<string> WeightDetails(Job job)
    {
        ArgumentNullException.ThrowIfNull(job);
        if (job.WeightDecision is not { } d)
        {
            return [];
        }
        string text;
        if (d.Basis == WeightDecision.Types.Basis.History)
        {
            text = string.Create(CultureInfo.InvariantCulture,
                $"Weight auto {job.Weight} · p90 {d.P90Cores:0.0} cores over {d.Runs} runs");
            if (d.Capped)
            {
                text += " · capped at capacity";
            }
            if (d.LoweringLimited)
            {
                text += string.Create(CultureInfo.InvariantCulture,
                    $" · lowering toward {d.TargetWeight}, 1 step per {d.RunsNeeded} runs");
            }
        }
        else
        {
            text = string.Create(CultureInfo.InvariantCulture,
                $"Weight auto→default {job.Weight} · {d.Runs} of {d.RunsNeeded} runs needed");
        }
        return job.HasMatchKey ? [text, $"Matched as {job.MatchKey}"] : [text];
    }

    /// <summary>
    /// The submitting client, e.g. <c>Windows 10.0.26100 · amd64 · tuna 3.0.0</c>,
    /// or null when nothing about it was recorded.
    /// </summary>
    public static string? ClientText(Job job)
    {
        ArgumentNullException.ThrowIfNull(job);
        if (job.Client is not { } client)
        {
            return null;
        }
        string? os = client.Os switch
        {
            ClientOS.Macos => "macOS",
            ClientOS.Linux => "Linux",
            ClientOS.Windows => "Windows",
            ClientOS.Other => "Other OS",
            _ => null,
        };
        string? architecture = client.Architecture switch
        {
            ClientArchitecture.Arm64 => "arm64",
            ClientArchitecture.Amd64 => "amd64",
            ClientArchitecture.Other => "other architecture",
            _ => null,
        };
        var parts = new[]
        {
            string.Join(" ", new[] { os, client.HasOsVersion ? client.OsVersion : null }.OfType<string>()),
            architecture ?? "",
            string.Join(" ", new[] { client.HasName ? client.Name : null, client.HasVersion ? client.Version : null }.OfType<string>()),
        }.Where(part => part.Length > 0).ToList();
        return parts.Count == 0 ? null : string.Join(" · ", parts);
    }

    /// <summary>Why the broker took over termination, or null when unrecorded.</summary>
    public static string? TerminationReasonText(BrokerTermination.Types.Reason reason) => reason switch
    {
        BrokerTermination.Types.Reason.RunnerDead => "runner died",
        BrokerTermination.Types.Reason.CancelAckDeadline => "cancellation not acknowledged in time",
        BrokerTermination.Types.Reason.CancelCompletionDeadline => "cancellation did not complete in time",
        BrokerTermination.Types.Reason.CancelRunnerFailed => "runner failed to cancel",
        _ => null,
    };

    public static string StateName(JobState state) => state switch
    {
        JobState.Queued => "Queued",
        JobState.Reserved => "Reserved",
        JobState.Running => "Running",
        JobState.Finishing => "Finishing",
        JobState.Finished => "Finished",
        _ => "Unknown",
    };

    /// <summary>Whether a finished job succeeded (exit 0).</summary>
    public static bool Succeeded(Job job)
    {
        ArgumentNullException.ThrowIfNull(job);
        return job.Outcome is { Kind: OutcomeKind.Exited, HasExitCode: true, ExitCode: 0 };
    }

    /// <summary>Why a queued job or the queue head is not being admitted.</summary>
    public static string? BlockedText(BlockedReason reason, Job? job, uint? capacity)
    {
        switch (reason)
        {
            case BlockedReason.Paused:
                return "Paused";
            case BlockedReason.Maintenance:
                return "Broker maintenance";
            case BlockedReason.InsufficientSlots:
                return "Waiting for capacity";
            case BlockedReason.ResourceCheck:
                return "Waiting for memory/load checks";
            case BlockedReason.Recovering:
                return "Broker recovering";
            case BlockedReason.RunnerDisconnected:
                return "Runner disconnected";
            case BlockedReason.StorageUnavailable:
                return "Durable state unavailable";
            default:
                return null;
        }
    }

    /// <summary>A short local time, e.g. <c>2:05 PM</c>.</summary>
    public static string ShortTime(DateTimeOffset time) =>
        TimeZoneInfo.ConvertTime(time, DisplayTimeZone).ToString("t", DisplayCulture);

    public static string EventTimeText(DateTimeOffset time)
    {
        var local = TimeZoneInfo.ConvertTime(time, DisplayTimeZone);
        return $"{local.ToString("d", DisplayCulture)} {local.ToString("T", DisplayCulture)}";
    }

    /// <summary>
    /// The time at which ages are measured: now while live, otherwise the
    /// last update, so last-known ages stay frozen; null before any update.
    /// </summary>
    public static DateTimeOffset? ObservationTime(MonitorState state, DateTimeOffset now) =>
        state.IsLive ? now : state.LastUpdate;

    public static double? RuntimeOrWaitSeconds(Job job, DateTimeOffset? observedAt)
    {
        var timestamp = job.State == JobState.Queued ? job.QueuedAt : job.StartedAt;
        if (timestamp is null || observedAt is null)
        {
            return null;
        }
        return Math.Max(0, (observedAt.Value - timestamp.ToDateTimeOffset()).TotalSeconds);
    }

    public static string Age(DateTimeOffset date, DateTimeOffset now) =>
        Duration((long)Math.Max(0, (now - date).TotalSeconds));

    public static string Duration(long seconds)
    {
        seconds = Math.Max(0, seconds);
        if (seconds < 60)
        {
            return $"{seconds}s";
        }
        if (seconds < 3600)
        {
            return $"{seconds / 60}m {seconds % 60}s";
        }
        return $"{seconds / 3600}h {seconds % 3600 / 60}m";
    }

    /// <summary>A memory size in binary units, e.g. <c>12.3 GB</c>.</summary>
    public static string Bytes(long bytes)
    {
        string[] units = ["bytes", "KB", "MB", "GB", "TB"];
        double value = Math.Max(0, bytes);
        var unit = 0;
        while (value >= 1024 && unit < units.Length - 1)
        {
            value /= 1024;
            unit++;
        }
        return unit == 0
            ? string.Create(CultureInfo.InvariantCulture, $"{value:0} {units[unit]}")
            : string.Create(CultureInfo.InvariantCulture, $"{value:0.#} {units[unit]}");
    }

    private static (string Label, DateTimeOffset Time)? EventTime(Job job)
    {
        if (job.State == JobState.Queued && job.QueuedAt is { } queued)
        {
            return ("Queued", queued.ToDateTimeOffset());
        }
        if (job.State == JobState.Running && job.StartedAt is { } started)
        {
            return ("Started", started.ToDateTimeOffset());
        }
        if (job.State == JobState.Finished && job.FinishedAt is { } finished)
        {
            return ("Finished", finished.ToDateTimeOffset());
        }
        if (job.AdmittedAt is { } admitted)
        {
            return ("Admitted", admitted.ToDateTimeOffset());
        }
        if (job.QueuedAt is { } fallback)
        {
            return ("Queued", fallback.ToDateTimeOffset());
        }
        return null;
    }
}

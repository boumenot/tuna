using System.Globalization;

namespace Tuna.Monitor;

/// <summary>
/// The plain-language reason a finished job did not succeed: a short
/// <see cref="Reason"/> and an optional <see cref="Detail"/>. The rules are
/// the monitor UI contract's choice C19 (<c>docs/design/monitor/README.md</c>),
/// and <c>docs/design/monitor/failure-reasons.json</c> holds the cases this,
/// the macOS monitor and the CLI must all reproduce.
/// </summary>
public sealed record FailureReason(string Reason, string? Detail)
{
    private const string Terminated = "Terminated";
    private const string Interrupted = "Interrupted";

    // Windows NTSTATUS exit codes whose meaning does not depend on the tool.
    // They cannot collide with POSIX exit codes (0-255).
    private static readonly Dictionary<long, string> NtStatus = new()
    {
        [0xC0000005] = "Access violation",
        [0xC0000017] = "Out of memory",
        [0xC000001D] = "Illegal instruction",
        [0xC0000094] = "Integer divide by zero",
        [0xC00000FD] = "Stack overflow",
        [0xC000013A] = Interrupted,
        [0xC0000135] = "Missing DLL",
        [0xC0000142] = "DLL initialization failed",
        [0xC0000409] = "Stack buffer overrun",
    };

    private static readonly Dictionary<string, string> Signals = new(StringComparer.Ordinal)
    {
        ["SIGHUP"] = "Hung up (terminal closed)",
        ["SIGINT"] = Interrupted,
        ["SIGABRT"] = "Aborted",
        ["SIGKILL"] = Terminated,
        ["SIGBUS"] = "Bus error",
        ["SIGSEGV"] = "Segmentation fault",
        ["SIGTERM"] = Terminated,
    };

    // Signal numbers that are the same on macOS and Linux.
    private static readonly Dictionary<int, string> SignalNames = new()
    {
        [1] = "SIGHUP",
        [2] = "SIGINT",
        [6] = "SIGABRT",
        [9] = "SIGKILL",
        [11] = "SIGSEGV",
        [15] = "SIGTERM",
    };

    /// <summary>The reason and its detail on one line.</summary>
    public string Text => this.Detail is { } detail ? $"{this.Reason} · {detail}" : this.Reason;

    /// <summary>The reason a finished job did not succeed, or null when it succeeded.</summary>
    public static FailureReason? Of(Job job)
    {
        ArgumentNullException.ThrowIfNull(job);
        var outcome = job.Outcome;
        var parts = new List<string>();
        void Add(string? part)
        {
            if (!string.IsNullOrEmpty(part) && !parts.Contains(part))
            {
                parts.Add(part);
            }
        }
        FailureReason Result(string reason)
        {
            if (outcome is { HasDetail: true })
            {
                Add(outcome.Detail);
            }
            return new FailureReason(reason, parts.Count == 0 ? null : string.Join(" · ", parts));
        }

        if (outcome is null)
        {
            return Result("Outcome unknown");
        }
        switch (outcome.Kind)
        {
            case OutcomeKind.CancelledBeforeStart:
                if (job.HasCancelReason)
                {
                    Add(job.CancelReason);
                }
                return Result("Cancelled before start");
            case OutcomeKind.RemovedDisconnected:
                return Result("Runner disconnected (session or terminal closed)");
            case OutcomeKind.LaunchFailed:
                return Result("Couldn't start");
            case OutcomeKind.Exited:
            case OutcomeKind.Signaled:
                break;
            default:
                return Result("Outcome unknown");
        }

        string reasonText;
        string? code = null;
        if (outcome.Kind == OutcomeKind.Exited)
        {
            if (!outcome.HasExitCode)
            {
                Add("exit code not recorded");
                return Result("Outcome unknown");
            }
            var exit = outcome.ExitCode;
            if (exit == 0)
            {
                return null;
            }
            var formatted = FormatExitCode(exit);
            code = $"exit code {formatted}";
            var posix = job.Client is not { Os: ClientOS.Windows };
            if (NtStatus.TryGetValue(exit, out var known))
            {
                reasonText = known;
            }
            else if (exit == 137)
            {
                // SIGKILL through a shell on POSIX; Tuna's own termination code on Windows.
                reasonText = Terminated;
            }
            else if (posix && exit == 126)
            {
                reasonText = "Command not executable";
            }
            else if (posix && exit == 127)
            {
                reasonText = "Command not found";
            }
            else if (posix && exit == 130)
            {
                reasonText = Interrupted;
            }
            else if (posix && exit == 143)
            {
                reasonText = Terminated;
            }
            else
            {
                reasonText = $"Exited with code {formatted}";
                code = null;
            }
        }
        else
        {
            var name = outcome.HasSignalName ? outcome.SignalName : "";
            if (name.Length == 0 && outcome.HasSignalNumber && SignalNames.TryGetValue(outcome.SignalNumber, out var mapped))
            {
                name = mapped;
            }
            if (Signals.TryGetValue(name, out var known))
            {
                reasonText = known;
                code = outcome.HasSignalName && outcome.SignalName.Length > 0
                    ? outcome.SignalName
                    : string.Create(CultureInfo.InvariantCulture, $"signal {outcome.SignalNumber}");
            }
            else if (name.Length > 0)
            {
                reasonText = $"Killed by signal {name}";
            }
            else if (outcome.HasSignalNumber)
            {
                reasonText = string.Create(CultureInfo.InvariantCulture, $"Killed by signal {outcome.SignalNumber}");
            }
            else
            {
                reasonText = "Killed by a signal";
            }
        }
        Add(code);

        var cancelled = job.CancelRequestedAt is not null;
        var cancelReason = job.HasCancelReason ? job.CancelReason : "";
        if (reasonText == Terminated && cancelled)
        {
            reasonText += " (cancelled)";
            Add(cancelReason);
        }
        else if (cancelled)
        {
            Add(cancelReason.Length == 0 ? "cancellation requested" : $"cancellation requested: {cancelReason}");
        }
        if (job.BrokerTermination is { } termination)
        {
            var text = Presentation.TerminationReasonText(termination.Reason);
            if (reasonText == Terminated)
            {
                reasonText += " by broker";
                Add(text);
            }
            else
            {
                Add(text is null ? "broker terminated" : $"broker terminated: {text}");
            }
        }
        return Result(reasonText);
    }

    // Windows error-severity codes in hexadecimal, as Windows documents them;
    // other codes in decimal.
    internal static string FormatExitCode(long code) =>
        code is >= 0x80000000 and <= 0xFFFFFFFF
            ? string.Create(CultureInfo.InvariantCulture, $"0x{code:X8}")
            : code.ToString(CultureInfo.InvariantCulture);
}
